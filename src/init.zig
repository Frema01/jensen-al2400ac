//! PID 1. Mounts the file systems, loads the settings, sets up the network
//! for the selected mode and keeps the services running. It also handles the
//! buttons, the mode switch, the LEDs, the watchdog and the control socket
//! used by the web interface and the command line.
//!
//! The kernel starts it from its own small file system first. That stage
//! (boot.zig) checks the root file system and starts init there. When that is
//! not possible, init goes on in rescue mode: a fixed address on the LAN port,
//! a Wi-Fi network of its own and the web interface for a new firmware.

const std = @import("std");
const posix = std.posix;
const linux = std.os.linux;
const util = @import("util.zig");
const config = @import("config.zig");
const ctrl = @import("ctrl.zig");
const image = @import("image.zig");
const Lockout = @import("lockout.zig").Lockout;
const boot = @import("boot.zig");
const bootlog = @import("bootlog.zig");
const modes = @import("mode.zig");
const net = @import("net.zig");
const netlink = @import("netlink.zig");
const scan = @import("scan.zig");
const ssh = @import("ssh.zig");
const stock = @import("stock.zig");

const Mode = modes.Mode;
const Band = net.Band;

pub const web_uid: u32 = 100;
const mdns_uid: u32 = 101;
pub const upload_dir = "/run/upload";
pub const upload_path = "/run/upload/firmware.bin";

const envp = [_:null]?[*:0]const u8{ "PATH=/usr/sbin:/usr/bin:/sbin:/bin", "HOME=/" };

// Services

const Id = enum { web, ssh, keygen, ap2g, ap5g, wpa, udhcpc, udhcpd, relay, mdns, testrun };

const Service = struct {
    argv: [24:null]?[*:0]const u8 = [_:null]?[*:0]const u8{null} ** 24,
    storage: [384]u8 = undefined,
    pid: posix.pid_t = 0,
    wanted: bool = false,
    once: bool = false,
    failures: u32 = 0,
    next_start: i64 = 0,
    started: i64 = 0,
    fd3: posix.fd_t = -1,
    uid: ?u32 = null,
    /// Channel an access point was started on (repeater mode).
    channel: u32 = 0,

    fn setArgs(self: *Service, args: []const []const u8) bool {
        if (args.len >= self.argv.len) return false;
        var used: usize = 0;
        for (args, 0..) |arg, i| {
            if (used + arg.len + 1 > self.storage.len) return false;
            @memcpy(self.storage[used..][0..arg.len], arg);
            self.storage[used + arg.len] = 0;
            self.argv[i] = @ptrCast(&self.storage[used]);
            used += arg.len + 1;
        }
        self.argv[args.len] = null;
        return true;
    }
};

var services: [@typeInfo(Id).@"enum".fields.len]Service = [_]Service{.{}} ** @typeInfo(Id).@"enum".fields.len;

fn service(id: Id) *Service {
    return &services[@intFromEnum(id)];
}

fn start(id: Id, args: []const []const u8) void {
    const s = service(id);
    if (s.pid != 0) stopMany(&.{id});
    if (!s.setArgs(args)) {
        util.log("{s}: arguments too long", .{@tagName(id)});
        return;
    }
    s.wanted = true;
    s.failures = 0;
    s.next_start = 0;
}

fn spawn(id: Id, now: i64) void {
    const s = service(id);
    const pid = posix.fork() catch {
        s.next_start = now + 5000;
        return;
    };
    if (pid == 0) {
        const empty = posix.sigemptyset();
        posix.sigprocmask(posix.SIG.SETMASK, &empty, null);
        _ = linux.setsid();
        if (s.fd3 >= 0) {
            if (s.fd3 == 3) {
                _ = linux.fcntl(3, posix.F.SETFD, 0);
            } else {
                _ = linux.dup2(s.fd3, 3);
            }
        }
        if (s.uid) |uid| {
            const groups = [_]linux.gid_t{};
            if (posix.errno(linux.setgroups(0, &groups)) != .SUCCESS or
                posix.errno(linux.setgid(uid)) != .SUCCESS or
                posix.errno(linux.setuid(uid)) != .SUCCESS) linux.exit_group(126);
        }
        const err = posix.execveZ(s.argv[0].?, &s.argv, &envp);
        util.log("{s}: cannot run: {s}", .{ @tagName(id), @errorName(err) });
        linux.exit_group(127);
    }
    s.pid = pid;
    s.started = now;
}

fn exited(s: *Service, id: Id, status: u32, now: i64) void {
    s.pid = 0;
    if (linux.W.IFEXITED(status)) {
        util.log("{s} exited with status {d}", .{ @tagName(id), linux.W.EXITSTATUS(status) });
    } else {
        util.log("{s} killed by signal {d}", .{ @tagName(id), linux.W.TERMSIG(status) });
    }
    if (s.once) s.wanted = false;
    if (!s.wanted) return;
    if (now - s.started > 30000) s.failures = 0;
    s.failures += 1;
    const shift: u5 = @intCast(@min(s.failures, 5));
    s.next_start = now + @min(@as(i64, 30000), @as(i64, 500) << shift);
}

fn reap(now: i64) void {
    while (true) {
        var status: u32 = 0;
        const rc = linux.waitpid(-1, &status, linux.W.NOHANG);
        if (posix.errno(rc) != .SUCCESS or rc == 0) return;
        const pid: posix.pid_t = @intCast(rc);
        for (&services, 0..) |*s, i| {
            if (s.pid == pid) exited(s, @enumFromInt(i), status, now);
        }
    }
}

fn startPending(now: i64) void {
    for (&services, 0..) |*s, i| {
        if (s.wanted and s.pid == 0 and now >= s.next_start) spawn(@enumFromInt(i), now);
    }
}

fn waitGone(s: *Service, deadline: i64) bool {
    while (true) {
        var status: u32 = 0;
        const rc = linux.waitpid(s.pid, &status, linux.W.NOHANG);
        if (posix.errno(rc) != .SUCCESS or rc != 0) {
            s.pid = 0;
            return true;
        }
        if (util.nowMs() >= deadline) return false;
        util.sleepMs(20);
    }
}

/// Stops services: SIGTERM, then SIGKILL after three seconds.
fn stopMany(ids: []const Id) void {
    for (ids) |id| {
        const s = service(id);
        s.wanted = false;
        if (s.pid != 0) posix.kill(s.pid, posix.SIG.TERM) catch {};
    }
    const deadline = util.nowMs() + 3000;
    for (ids) |id| {
        const s = service(id);
        if (s.pid == 0) continue;
        if (!waitGone(s, deadline)) {
            posix.kill(s.pid, posix.SIG.KILL) catch {};
            _ = waitGone(s, util.nowMs() + 2000);
        }
    }
}

fn stopAll() void {
    stopMany(&.{ .testrun, .ssh, .web, .mdns, .relay, .udhcpd, .udhcpc, .wpa, .ap2g, .ap5g });
}

// State

var settings: config.Config = undefined;
var storage: config.Storage = .{ .device = "" };
var storage_path: [32]u8 = undefined;
var board: net.Board = .{};
/// Set in rescue mode.
var rescue: ?boot.Reason = null;
/// Whether rescue mode has Wi-Fi.
var rescue_radio = false;
/// The whole system was started from RAM. Only an upgrade writes the flash.
var ram_only = false;
/// This start has been noted as a good one.
var start_finished = false;
/// When the web interface or command line was last used.
var last_request: i64 = 0;
/// The mode chosen with the switch, and the one the network is set up for. They
/// differ when client mode has no connection (see networkMode).
var selected_mode: Mode = .ap;
var current_mode: Mode = .ap;
/// Client mode: since when there is no connection, and whether that has
/// lasted so long that the access point is needed.
var client_waiting_since: i64 = 0;
var client_lost = false;
var mode_forced = false;
var cmdline_buffer: [1024]u8 = undefined;
var cmdline: []const u8 = "";
var version_buffer: [64]u8 = undefined;
var version: []const u8 = "unknown";
var nl: netlink.Socket = undefined;
/// Generic netlink socket for nl80211 requests.
var wl: netlink.Socket = undefined;
var nl80211: u16 = 0;
var signal_fd: posix.fd_t = -1;
var control_fd: posix.fd_t = -1;
var input_fd: posix.fd_t = -1;
var watchdog_fd: posix.fd_t = -1;
var web_fd: posix.fd_t = -1;

var fallback_active = false;
var lease_ip: ?[4]u8 = null;
var uplink_connected = false;
var uplink_lost_since: i64 = 0;
/// The router has turned the connection down, usually for a wrong password.
var uplink_refused = false;
/// Our Wi-Fi has the name and password of the router now (repeater mode).
var same_as_router = false;
var wps_until: i64 = 0;
var wps_uplink = false;
var switch_bits: u32 = 0;
var switch_changed_at: i64 = 0;
var button_down_at: i64 = 0;
var button_pressed_at: i64 = 0;
var last_slow_tick: i64 = 0;
var last_pet: i64 = 0;
var pending_image: ?[]u8 = null;
/// Actions requested over the control socket run a moment after the reply,
/// so the web interface can still send its page.
var deferred: After = .none;
var deferred_at: i64 = 0;
var test_scenario: ?[]const u8 = null;

fn lanSide() []const u8 {
    return if (current_mode == .client) board.lan.get() else net.bridge;
}

fn uplinkBand() Band {
    return if (std.mem.eql(u8, settings.get(.uplink_band), "2g")) .@"2g" else .@"5g";
}

fn apId(band: Band) Id {
    return if (band == .@"2g") .ap2g else .ap5g;
}

fn bandEnabled(band: Band) bool {
    return settings.isOn(if (band == .@"2g") .wifi_2g else .wifi_5g);
}

fn wifiReady() bool {
    return settings.get(.wifi_ssid).len > 0 and settings.get(.wifi_key).len > 0;
}

/// Client mode has no access point, so without a cable the web interface can
/// only be reached through the uplink. Until that is configured and works, the
/// device is a repeater instead.
fn networkMode() Mode {
    if (selected_mode == .client and (settings.get(.uplink_ssid).len == 0 or client_lost)) return .repeater;
    return selected_mode;
}

/// Whether our Wi-Fi should have the name and password of the router. They are
/// only used when the router has accepted them, and not for long after it is
/// gone: otherwise a wrong password would keep everyone from the web interface.
fn wantsSameAsRouter(now: i64) bool {
    if (!settings.isOn(.wifi_same) or selected_mode != .repeater or current_mode != .repeater) return false;
    // Never an open network of our own.
    if (settings.get(.uplink_ssid).len == 0 or settings.get(.uplink_key).len == 0) return false;
    if (uplink_connected) return true;
    return same_as_router and uplink_lost_since != 0 and now - uplink_lost_since <= 120000;
}

/// Without Wi-Fi settings (new installation, factory reset) the network of the
/// stock firmware is used, or else the setup network.
fn fillWifi() void {
    if (wifiReady()) return;
    if (stock.load()) |network| {
        settings.set(.wifi_ssid, network.ssid) catch {};
        settings.set(.wifi_key, network.key) catch {};
        if (wifiReady()) return util.log("Wi-Fi: name and password of the stock firmware", .{});
    }
    settings.set(.wifi_ssid, net.setup_ssid) catch {};
    settings.set(.wifi_key, net.setup_key) catch {};
    util.log("Wi-Fi: setup network {s}", .{net.setup_ssid});
}

/// Stores the settings. They stay in memory only when the system runs from
/// RAM, and when the flash cannot be written in rescue mode.
fn store(next: *const config.Config) !void {
    if (!ram_only) storage.save(next) catch |err| {
        if (rescue == null) return err;
        util.log("settings are kept in memory only: {s}", .{@errorName(err)});
    };
    settings = next.*;
    fillWifi();
    startSsh();
}

/// BusyBox. The one inside the kernel has only what rescue mode needs.
fn busybox() []const u8 {
    return if (rescue != null) "/usr/sbin/busybox" else "/bin/busybox";
}

/// Whether the SSH server was started with password login.
var ssh_with_password = false;
/// Guesses of the password over SSH. The web interface counts its own.
var ssh_lockout: Lockout = .{};

/// Starts the SSH server when a key or the password may log in, and stops it
/// when none can. It reads the list of keys at every login.
fn startSsh() void {
    std.fs.cwd().makePath(ssh.directory) catch {};
    _ = linux.chmod(ssh.directory, 0o700);
    var keys: [config.ssh_keys.len][]const u8 = undefined;
    for (config.ssh_keys, &keys) |key, *line| line.* = settings.get(key);
    const password = settings.isOn(.ssh_password) and settings.get(.admin_hash).len > 0;
    const any = ssh.writeAuthorizedKeys(&keys) catch |err| {
        util.log("SSH keys: {s}", .{@errorName(err)});
        return;
    };
    const s = service(.ssh);
    if (!any and !password) {
        if (s.wanted) stopMany(&.{.ssh});
        return;
    }
    if (s.wanted and password == ssh_with_password) return;
    writeHostKey() catch |err| {
        util.log("SSH host key: {s}", .{@errorName(err)});
        return;
    };
    ssh_with_password = password;
    const args = [_][]const u8{ ssh.program, "dropbear", "-F", "-K", "60", "-r", ssh.host_key_path, "-D", ssh.directory, "-P", "/run/dropbear.pid", "-s" };
    start(.ssh, if (password) args[0 .. args.len - 1] else &args);
}

/// The SSH server asks whether a password is right.
fn sshPassword(password: []const u8) []const u8 {
    const stored = settings.get(.admin_hash);
    if (!settings.isOn(.ssh_password) or stored.len == 0) return "fail";
    if (ssh_lockout.locked(util.nowMs())) return "locked";
    if (config.checkPassword(password, stored)) {
        ssh_lockout.succeeded();
        return "ok";
    }
    if (ssh_lockout.failed(util.nowMs())) |seconds| {
        util.log("SSH: too many wrong passwords, none are accepted for {d} seconds", .{seconds});
    }
    return "fail";
}

fn writeHostKey() !void {
    if (settings.get(.ssh_host_key).len > 0) return ssh.writeHostKey(settings.get(.ssh_host_key));
    posix.unlink(ssh.host_key_path) catch {};
    runAndWait(.keygen, &.{ ssh.program, "dropbearkey", "-t", "ed25519", "-f", ssh.host_key_path }, 30000);
    var hex: [ssh.key_hex_len]u8 = undefined;
    try ssh.readHostKey(&hex);
    try settings.set(.ssh_host_key, &hex);
    util.log("SSH: new host key", .{});
    if (!ram_only and rescue == null) storage.save(&settings) catch |err| util.log("saving the SSH host key: {s}", .{@errorName(err)});
}

fn sysctl(path: []const u8, value: []const u8) void {
    util.writeFile(path, value) catch |err| util.log("{s}: {s}", .{ path, @errorName(err) });
}

fn interfaceSysctl(interface: []const u8, comptime name: []const u8, value: []const u8) void {
    var path: [96]u8 = undefined;
    sysctl(std.fmt.bufPrint(&path, "/proc/sys/net/ipv4/conf/{s}/" ++ name, .{interface}) catch return, value);
}

// LEDs

fn ledFile(name: []const u8, file: []const u8, value: []const u8) !void {
    var path: [80]u8 = undefined;
    try util.writeFile(try std.fmt.bufPrint(&path, "/sys/class/leds/green:{s}/{s}", .{ name, file }), value);
}

/// What a light shows, read back from the kernel.
fn ledShows(name: []const u8) []const u8 {
    var path: [80]u8 = undefined;
    var buffer: [1024]u8 = undefined;
    const file = std.fmt.bufPrint(&path, "/sys/class/leds/green:{s}/trigger", .{name}) catch return "missing";
    const triggers = util.readFile(file, &buffer) catch return "missing";
    const from = std.mem.indexOfScalar(u8, triggers, '[') orelse return "missing";
    const to = std.mem.indexOfScalarPos(u8, triggers, from, ']') orelse return "missing";
    const active = triggers[from + 1 .. to];
    if (std.mem.eql(u8, active, "timer")) return "blinking";
    if (std.mem.eql(u8, active, "netdev")) return "cable";
    if (!std.mem.eql(u8, active, "none")) return "traffic";
    const brightness = std.fmt.bufPrint(&path, "/sys/class/leds/green:{s}/brightness", .{name}) catch return "missing";
    const value = util.readTrimmed(brightness, &buffer) catch return "missing";
    return if (std.mem.eql(u8, value, "0")) "off" else "on";
}

const led_count = 5;
const led_names = [led_count][]const u8{ "lan", "wlan-2ghz", "wlan-5ghz", "wlan", "wps" };
var led_state: [led_count][24]u8 = undefined;
var led_state_len: [led_count]usize = @splat(255);

/// `state` is "on", "off" or the name of a kernel trigger.
fn led(index: usize, state: []const u8) void {
    const eql = std.mem.eql;
    if (led_state_len[index] == state.len and eql(u8, led_state[index][0..state.len], state)) return;
    const off = eql(u8, state, "off");
    var steady = off or eql(u8, state, "on");
    ledFile(led_names[index], "trigger", if (steady) "none" else state) catch |err| {
        if (err == error.FileNotFound) return;
        // The kernel does not have this trigger.
        steady = true;
    };
    if (steady) ledFile(led_names[index], "brightness", if (off) "0" else "1") catch return;
    const n = @min(state.len, led_state[index].len);
    @memcpy(led_state[index][0..n], state[0..n]);
    led_state_len[index] = n;
    if (index == 0 and eql(u8, state, "netdev")) {
        util.writeFile("/sys/class/leds/green:lan/device_name", board.lan.get()) catch {};
        util.writeFile("/sys/class/leds/green:lan/link", "1") catch {};
        util.writeFile("/sys/class/leds/green:lan/tx", "1") catch {};
        util.writeFile("/sys/class/leds/green:lan/rx", "1") catch {};
    }
}

fn updateLeds(now: i64) void {
    if (rescue != null) {
        // The power LED blinks. The 2.4 GHz LED shows the rescue network.
        ledFile("power", "trigger", "timer") catch {};
        for (0..led_count) |index| led(index, if (index == 1 and service(.ap2g).wanted) "on" else "off");
        return;
    }
    led(0, "netdev");
    inline for (.{ Band.@"2g", Band.@"5g" }, 1..) |band, index| {
        var trigger: [24]u8 = undefined;
        const s = service(apId(band));
        if (s.wanted and board.phy(band).len > 0) {
            led(index, std.fmt.bufPrint(&trigger, "{s}tpt", .{board.phy(band)}) catch "on");
        } else {
            led(index, "off");
        }
    }
    if (current_mode == .ap) {
        led(3, if (service(.ap2g).wanted or service(.ap5g).wanted) "on" else "off");
    } else {
        led(3, if (uplink_connected) "on" else "timer");
    }
    led(4, if (wps_until > now) "timer" else "off");
}

// Network

fn deleteWireless(name: []const u8) void {
    if (nl80211 == 0) return;
    wl.deleteInterface(nl80211, name) catch {};
}

/// The 5 GHz radio needs a file from the root file system, which is not there
/// when the kernel starts its drivers. They get another chance here.
fn startRadios() void {
    const devices = "/sys/bus/pci/devices";
    var dir = std.fs.openDirAbsolute(devices, .{ .iterate = true }) catch return;
    defer dir.close();
    var entries = dir.iterate();
    while (entries.next() catch null) |entry| {
        var path: [96]u8 = undefined;
        const driver = std.fmt.bufPrint(&path, devices ++ "/{s}/driver", .{entry.name}) catch continue;
        if (util.exists(driver)) continue;
        util.writeFile("/sys/bus/pci/drivers_probe", entry.name) catch {};
    }
}

/// Removes the interfaces mac80211 created by itself on our radios.
fn removeDefaultInterfaces() void {
    var dir = std.fs.openDirAbsolute("/sys/class/net", .{ .iterate = true }) catch return;
    defer dir.close();
    var names: [8][16]u8 = undefined;
    var lengths: [8]usize = undefined;
    var count: usize = 0;
    var entries = dir.iterate();
    while (entries.next() catch null) |entry| {
        if (count == names.len or entry.name.len > 16) continue;
        var path: [96]u8 = undefined;
        var buffer: [32]u8 = undefined;
        const file = std.fmt.bufPrint(&path, "/sys/class/net/{s}/phy80211/name", .{entry.name}) catch continue;
        const phy = util.readTrimmed(file, &buffer) catch continue;
        if (std.mem.eql(u8, phy, board.phy2g.get()) or std.mem.eql(u8, phy, board.phy5g.get())) {
            @memcpy(names[count][0..entry.name.len], entry.name);
            lengths[count] = entry.name.len;
            count += 1;
        }
    }
    for (names[0..count], lengths[0..count]) |*name, length| deleteWireless(name[0..length]);
}

fn teardown() void {
    deleteWireless(net.apName(.@"2g"));
    deleteWireless(net.apName(.@"5g"));
    deleteWireless(net.uplink);
    stopScan();
    nl.deleteLink(net.bridge) catch {};
    nl.flushAddresses(board.lan.get()) catch {};
    nl.flushRoutes() catch {};
    sysctl("/proc/sys/net/ipv4/ip_forward", "0");
    interfaceSysctl(board.lan.get(), "proxy_arp", "0");
}

fn startAp(band: Band, channel: ?u32) !void {
    const name = net.apName(band);
    wl.newInterface(nl80211, board.phy(band), name, netlink.IFTYPE_AP) catch |err| switch (err) {
        error.Exists => {},
        else => return err,
    };
    var path_buffer: [48]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, "/run/hostapd-{s}.conf", .{name});
    var buffer: [2048]u8 = undefined;
    const mac = netlink.macAddress(board.lan.get()) catch [6]u8{ 2, 0, 0, 0, 0, 0 };
    var ap_settings = settings;
    if (rescue != null) {
        // The usual password, but a name that tells rescue mode apart.
        try ap_settings.set(.wifi_ssid, net.rescue_ssid);
        try ap_settings.set(.wps, "off");
    } else if (same_as_router) {
        try ap_settings.set(.wifi_ssid, settings.get(.uplink_ssid));
        try ap_settings.set(.wifi_key, settings.get(.uplink_key));
    }
    const text = net.hostapdConfig(&buffer, band, &ap_settings, channel, rescue == null, mac);
    try util.createFile(path, text, 0o600);
    start(apId(band), &.{ "/usr/sbin/hostapd", path });
    service(apId(band)).channel = channel orelse 0;
}

fn startUdhcpc(interface: []const u8) void {
    var hostname: [48]u8 = undefined;
    const option = std.fmt.bufPrint(&hostname, "hostname:{s}", .{settings.get(.hostname)}) catch "hostname:jensen";
    start(.udhcpc, &.{ busybox(), "udhcpc", "-f", "-R", "-i", interface, "-s", "/bin/jensen-dhcp", "-t", "3", "-T", "3", "-A", "10", "-x", option });
}

fn startFallback() void {
    if (fallback_active) return;
    const side = lanSide();
    util.log("no DHCP lease: using 192.168.1.250 on {s}", .{side});
    nl.addAddress(side, net.fallback_ip, net.fallback_prefix) catch |err| {
        util.log("fallback address: {s}", .{@errorName(err)});
        return;
    };
    var buffer: [512]u8 = undefined;
    util.createFile("/run/udhcpd.conf", net.udhcpdConfig(&buffer, side, 20, 50), 0o644) catch return;
    util.createFile("/run/udhcpd.leases", "", 0o644) catch {};
    start(.udhcpd, &.{ "/bin/busybox", "udhcpd", "-f", "/run/udhcpd.conf" });
    fallback_active = true;
}

fn stopFallback() void {
    if (!fallback_active) return;
    stopMany(&.{.udhcpd});
    nl.deleteAddress(lanSide(), net.fallback_ip, net.fallback_prefix) catch {};
    fallback_active = false;
}

/// 2.4 GHz only: that radio is part of the processor and needs no firmware.
fn startRescueWifi() !void {
    if (nl80211 == 0 or board.phy(.@"2g").len == 0) return error.NoRadio;
    try startAp(.@"2g", null);
    const name = net.apName(.@"2g");
    try nl.addAddress(name, net.fallback_ip, 32);
    var buffer: [512]u8 = undefined;
    try util.createFile("/run/udhcpd.conf", net.udhcpdConfig(&buffer, name, 65, 126), 0o644);
    try util.createFile("/run/udhcpd.leases", "", 0o644);
    start(.udhcpd, &.{ busybox(), "udhcpd", "-f", "/run/udhcpd.conf" });
}

/// The 2.4 GHz radio only answers to addresses that differ in a few bits, which
/// it lists in a mask. The kernel then gives every interface one that fits.
fn addressesFromMask(phy: []const u8) bool {
    var path: [80]u8 = undefined;
    var buffer: [32]u8 = undefined;
    const file = std.fmt.bufPrint(&path, "/sys/class/ieee80211/{s}/address_mask", .{phy}) catch return false;
    const mask = util.readTrimmed(file, &buffer) catch return false;
    return !std.mem.eql(u8, mask, "00:00:00:00:00:00");
}

fn setupNetwork() !void {
    const lan = board.lan.get();
    try nl.setUp(lan, true);
    if (rescue != null) {
        try nl.addAddress(lan, net.fallback_ip, net.fallback_prefix);
        fallback_active = true;
        util.log("rescue mode: http://192.168.1.250/", .{});
        // Also an address from the router, if there is one.
        startUdhcpc(lan);
        if (rescue_radio) startRescueWifi() catch |err| util.log("rescue Wi-Fi: {s}", .{@errorName(err)});
        return;
    }
    if (current_mode != .client) {
        try nl.createLink(net.bridge, "bridge", null);
        // Without an address of its own the bridge changes it when the access
        // points join, and the router then hands out another lease.
        if (netlink.macAddress(lan)) |mac| nl.setMac(net.bridge, mac) catch {} else |_| {}
        try nl.setMaster(lan, net.bridge);
        try nl.setUp(net.bridge, true);
    }
    const uplink_band = uplinkBand();
    if (current_mode != .client and wifiReady() and nl80211 != 0) {
        inline for (.{ Band.@"2g", Band.@"5g" }) |band| {
            const shared = current_mode == .repeater and band == uplink_band;
            if (bandEnabled(band) and board.phy(band).len > 0 and !shared) {
                startAp(band, null) catch |err| util.log("access point {s}: {s}", .{ @tagName(band), @errorName(err) });
            }
        }
    }
    if (current_mode == .ap) {
        startUdhcpc(net.bridge);
        return;
    }

    // Client and repeater: Wi-Fi uplink, relayed to the LAN side.
    const side = lanSide();
    const phy = board.phy(uplink_band);
    if (phy.len == 0 or nl80211 == 0) return error.NoUplinkRadio;
    try wl.newInterface(nl80211, phy, net.uplink, netlink.IFTYPE_STATION);
    if (!addressesFromMask(phy)) {
        const original = try netlink.macAddress(net.uplink);
        var mac = original;
        mac[0] |= 0x02;
        if (std.mem.eql(u8, &mac, &original)) mac[0] ^= 0x04;
        try nl.setMac(net.uplink, mac);
    }
    var own: [bands.len][6]u8 = undefined;
    var own_count: usize = 0;
    for (bands) |band| {
        own[own_count] = netlink.macAddress(net.apName(band)) catch continue;
        own_count += 1;
    }
    var buffer: [1024]u8 = undefined;
    try util.createFile(net.wpa_config, net.wpaConfig(&buffer, &settings, own[0..own_count]), 0o600);
    start(.wpa, &.{ "/usr/sbin/wpa_supplicant", "-i", net.uplink, "-D", "nl80211", "-c", net.wpa_config });
    startUdhcpc(net.uplink);
    sysctl("/proc/sys/net/ipv4/ip_forward", "1");
    inline for (.{ "proxy_arp", "forwarding" }) |name| {
        interfaceSysctl(net.uplink, name, "1");
        interfaceSysctl(side, name, "1");
    }
    var path: [80]u8 = undefined;
    for ([_][]const u8{ net.uplink, side }) |name| {
        const file = std.fmt.bufPrint(&path, "/proc/sys/net/ipv4/neigh/{s}/proxy_delay", .{name}) catch continue;
        sysctl(file, "0");
    }
    start(.relay, &.{ "/bin/jensen", "relay", net.uplink, side });
    if (settings.get(.uplink_ssid).len == 0) startFallback();
}

/// Answers to the name http://jensen.local/ on both sides of the device.
fn startMdns() void {
    const other = if (rescue != null) net.apName(.@"2g") else net.uplink;
    const side = if (rescue != null) board.lan.get() else lanSide();
    service(.mdns).uid = mdns_uid;
    start(.mdns, &.{ "/bin/jensen", "mdns", side, other });
}

fn applyNetwork() void {
    stopMany(&.{ .mdns, .relay, .udhcpd, .udhcpc, .wpa, .ap2g, .ap5g });
    teardown();
    current_mode = networkMode();
    util.log("network: {s} mode", .{@tagName(current_mode)});
    client_waiting_since = 0;
    fallback_active = false;
    lease_ip = null;
    uplink_connected = false;
    uplink_lost_since = 0;
    uplink_refused = false;
    same_as_router = false;
    setupNetwork() catch |err| {
        util.log("network setup failed: {s}", .{@errorName(err)});
        // Keep the web interface reachable.
        if (rescue == null) startFallback();
    };
    startMdns();
    updateLeds(util.nowMs());
}

// Uplink and WPS monitoring

fn wpaRequest(command: []const u8, buffer: []u8) ?[]const u8 {
    var path: [64]u8 = undefined;
    const socket = std.fmt.bufPrint(&path, "{s}/{s}", .{ net.wpa_dir, net.uplink }) catch return null;
    return ctrl.daemonRequest(socket, command, buffer) catch null;
}

fn hostapdRequest(band: Band, command: []const u8, buffer: []u8) ?[]const u8 {
    if (service(apId(band)).pid == 0) return null;
    var path: [64]u8 = undefined;
    const socket = std.fmt.bufPrint(&path, "{s}/{s}", .{ net.hostapd_dir, net.apName(band) }) catch return null;
    return ctrl.daemonRequest(socket, command, buffer) catch null;
}

/// Client mode: true when the access point is needed because there has been
/// no connection for two minutes, or not needed any more.
fn clientChanged(now: i64) bool {
    if (uplink_connected) {
        client_waiting_since = 0;
        client_lost = false;
    } else if (!client_lost) {
        if (client_waiting_since == 0) client_waiting_since = now;
        if (now - client_waiting_since > 120000) {
            util.log("no uplink: starting the access point", .{});
            client_lost = true;
        }
    }
    return networkMode() != current_mode;
}

fn checkUplink(now: i64) void {
    if (current_mode == .ap) return;
    var buffer: [1024]u8 = undefined;
    const status = wpaRequest("STATUS", &buffer) orelse "";
    const state = ctrl.value(status, "wpa_state") orelse "";
    uplink_connected = std.mem.eql(u8, state, "COMPLETED");
    if (uplink_connected) {
        uplink_refused = false;
    } else if (!uplink_refused) {
        // wpa_supplicant leaves a network alone for a while after a refusal.
        const networks = wpaRequest("LIST_NETWORKS", &buffer) orelse "";
        uplink_refused = std.mem.indexOf(u8, networks, "[TEMP-DISABLED]") != null;
        if (uplink_refused) util.log("the router refused the connection: is the password right?", .{});
    }
    if (wps_uplink and wps_until > now and uplink_connected) saveWpsCredentials();
    if (selected_mode == .client and settings.get(.uplink_ssid).len > 0 and clientChanged(now)) return applyNetwork();

    if (current_mode != .repeater or !wifiReady()) return;
    if (uplink_connected) {
        uplink_lost_since = 0;
    } else if (uplink_lost_since == 0) uplink_lost_since = now;
    if (wantsSameAsRouter(now) != same_as_router) {
        same_as_router = !same_as_router;
        util.log("Wi-Fi: {s} name and password", .{if (same_as_router) "the router's" else "our own"});
        for (bands) |band| {
            const running = service(apId(band));
            if (!running.wanted) continue;
            startAp(band, if (running.channel != 0) running.channel else null) catch |err| util.log("access point: {s}", .{@errorName(err)});
        }
    }
    const band = uplinkBand();
    if (!bandEnabled(band)) return;
    const ap = service(apId(band));
    if (uplink_connected) {
        const freq = std.fmt.parseInt(u32, ctrl.value(status, "freq") orelse "0", 10) catch 0;
        const channel = net.freqToChannel(freq) orelse return;
        if (!ap.wanted or ap.channel != channel) {
            util.log("uplink on channel {d}: starting the {s} access point", .{ channel, @tagName(band) });
            startAp(band, channel) catch |err| util.log("access point: {s}", .{@errorName(err)});
        }
    } else if (ap.wanted) {
        // A single radio can only use one channel: free it so the uplink
        // can reconnect, possibly on another channel.
        if (now - uplink_lost_since > 20000) {
            util.log("uplink lost: stopping the {s} access point", .{@tagName(band)});
            stopMany(&.{apId(band)});
        }
    }
}

fn saveWpsCredentials() void {
    var file_buffer: [2048]u8 = undefined;
    const text = util.readFile(net.wpa_config, &file_buffer) catch return;
    var ssid_buffer: [64]u8 = undefined;
    var key_buffer: [64]u8 = undefined;
    const found = net.wpsCredentials(text, &ssid_buffer, &key_buffer) orelse return;
    wps_until = 0;
    if (std.mem.eql(u8, found.ssid, settings.get(.uplink_ssid)) and std.mem.eql(u8, found.key, settings.get(.uplink_key))) return;
    var next = settings;
    next.set(.uplink_ssid, found.ssid) catch return;
    next.set(.uplink_key, found.key) catch return;
    store(&next) catch |err| {
        util.log("saving WPS settings: {s}", .{@errorName(err)});
        return;
    };
    util.log("WPS: uplink settings saved", .{});
    if (networkMode() != current_mode) {
        deferred = .apply;
        deferred_at = util.nowMs();
    }
}

fn checkWps(now: i64) void {
    if (wps_until == 0) return;
    if (now > wps_until) {
        wps_until = 0;
        return;
    }
    if (wps_uplink) return;
    var buffer: [512]u8 = undefined;
    inline for (.{ Band.@"2g", Band.@"5g" }) |band| {
        if (hostapdRequest(band, "WPS_GET_STATUS", &buffer)) |reply| {
            if (std.mem.indexOf(u8, reply, "Last WPS result: Success") != null and
                std.mem.indexOf(u8, reply, "PBC Status: Active") == null) wps_until = 0;
        }
    }
}

fn startWps() void {
    const now = util.nowMs();
    var buffer: [64]u8 = undefined;
    wps_uplink = current_mode == .client or (current_mode == .repeater and !uplink_connected);
    if (wps_uplink) {
        const reply = wpaRequest("WPS_PBC", &buffer) orelse "FAIL";
        util.log("WPS on the uplink: {s}", .{std.mem.trim(u8, reply, "\n")});
    } else {
        inline for (.{ Band.@"2g", Band.@"5g" }) |band| {
            if (hostapdRequest(band, "WPS_PBC", &buffer)) |reply| {
                util.log("WPS on {s}: {s}", .{ @tagName(band), std.mem.trim(u8, reply, "\n") });
            }
        }
    }
    wps_until = now + 120000;
    updateLeds(now);
}

// Networks nearby

const bands = [_]Band{ .@"2g", .@"5g" };
var scan_list: scan.List = .{};
var scan_running = false;
var scan_started: i64 = 0;
/// When the radios have been through all channels.
var scan_ready: i64 = 0;
/// When the list was made, or 0.
var scan_finished: i64 = 0;
/// Radios that have not started yet. They can be busy with a scan already.
var scan_waiting: [bands.len]bool = @splat(false);

/// An interface of its own for a radio that is not in use.
fn spareName(band: Band) []const u8 {
    return if (band == .@"2g") "scan2g" else "scan5g";
}

fn scanName(band: Band) []const u8 {
    if (current_mode != .ap and band == uplinkBand()) return net.uplink;
    return if (service(apId(band)).wanted) net.apName(band) else spareName(band);
}

fn startScan(now: i64) []const u8 {
    if (rescue != null or nl80211 == 0) return "unavailable";
    if (scan_running) return "ok";
    scan_running = true;
    scan_started = now;
    scan_ready = now;
    for (bands, &scan_waiting) |band, *waiting| waiting.* = board.phy(band).len > 0;
    return "ok";
}

fn scanBand(band: Band) !void {
    const name = scanName(band);
    if (std.mem.eql(u8, name, spareName(band))) {
        wl.newInterface(nl80211, board.phy(band), name, netlink.IFTYPE_STATION) catch |err| if (err != error.Exists) return err;
        try nl.setUp(name, true);
    }
    try wl.triggerScan(nl80211, name);
}

fn stopScan() void {
    scan_running = false;
    for (bands) |band| deleteWireless(spareName(band));
}

fn checkScan(now: i64) void {
    if (!scan_running) return;
    var waiting = false;
    for (bands, &scan_waiting) |band, *band_waiting| {
        if (!band_waiting.*) continue;
        if (scanBand(band)) {
            band_waiting.* = false;
            // Passive channels take a tenth of a second each, and more when
            // the radio has a connection to keep up at the same time.
            scan_ready = now + 7000;
        } else |err| if (now - scan_started > 5000) {
            band_waiting.* = false;
            util.log("search on {s}: {s}", .{ @tagName(band), @errorName(err) });
        } else {
            waiting = true;
        }
    }
    if (waiting or now < scan_ready) return;
    scan_list = .{};
    for (bands) |band| {
        if (board.phy(band).len == 0) continue;
        wl.scanResults(nl80211, scanName(band), &scan_list) catch |err| util.log("networks on {s}: {s}", .{ @tagName(band), @errorName(err) });
    }
    scan_list.sort();
    scan_finished = now;
    stopScan();
    util.log("search: {d} networks", .{scan_list.count});
}

fn networksReply(buffer: []u8) []const u8 {
    var text: util.Text = .{ .buffer = buffer };
    text.print("scan={s}\n", .{if (scan_running) "running" else if (scan_finished != 0) "done" else "never"});
    scan_list.write(&text);
    return text.slice();
}

// Buttons and the mode switch

fn openInput() void {
    input_fd = posix.openZ("/dev/input/event0", .{ .ACCMODE = .RDONLY, .NONBLOCK = true, .CLOEXEC = true }, 0) catch -1;
    if (input_fd >= 0) switch_bits = modes.readSwitches(input_fd) catch 0;
}

fn handleInput(now: i64) void {
    var events: [8]modes.InputEvent = undefined;
    const n = posix.read(input_fd, std.mem.sliceAsBytes(&events)) catch return;
    for (events[0 .. n / @sizeOf(modes.InputEvent)]) |event| {
        if (event.type == modes.EV_KEY and event.code == modes.KEY_RESTART) {
            if (event.value == 1) {
                button_down_at = now;
                button_pressed_at = now;
            } else if (event.value == 0 and button_down_at != 0) {
                const held = now - button_down_at;
                button_down_at = 0;
                if (held < 3000) startWps();
            }
        } else if (event.type == modes.EV_SW and event.code < 2) {
            const bit = @as(u32, 1) << @intCast(event.code);
            if (event.value != 0) switch_bits |= bit else switch_bits &= ~bit;
            switch_changed_at = now;
        }
    }
}

// Control socket

const After = enum { none, apply, reboot, reset, upgrade };

/// How the system was started: "flash", "ram" or "rescue-REASON".
fn startReply(text: *util.Text) void {
    if (rescue) |reason| {
        text.print("start=rescue-{s}\n", .{@tagName(reason)});
    } else text.print("start={s}\n", .{if (ram_only) "ram" else "flash"});
}

fn statusReply(buffer: []u8) []const u8 {
    var text: util.Text = .{ .buffer = buffer };
    const now = util.nowMs();
    const mode_name = if (rescue != null) "rescue" else @tagName(selected_mode);
    text.print("version={s}\nmode={s}\nuptime={d}\n", .{ version, mode_name, @divTrunc(now, 1000) });
    startReply(&text);
    var ip_text: [16]u8 = undefined;
    if (lease_ip) |ip| text.print("ip={s}\n", .{util.formatIp4(&ip_text, ip)});
    if (fallback_active) text.add("fallback_ip=192.168.1.250\n");
    if (netlink.macAddress(board.lan.get())) |mac| {
        text.print("mac={x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}\n", .{ mac[0], mac[1], mac[2], mac[3], mac[4], mac[5] });
    } else |_| {}
    if (rescue == null and current_mode != .ap) {
        text.print("uplink={s}\n", .{if (uplink_connected)
            "connected"
        else if (settings.get(.uplink_ssid).len == 0)
            "none"
        else if (uplink_refused) "refused" else "searching"});
        var buffer2: [1024]u8 = undefined;
        if (uplink_connected) {
            if (wpaRequest("SIGNAL_POLL", &buffer2)) |signal| {
                if (ctrl.value(signal, "RSSI")) |rssi| text.print("uplink_signal={s}\n", .{rssi});
                const freq = std.fmt.parseInt(u32, ctrl.value(signal, "FREQUENCY") orelse "", 10) catch 0;
                if (net.freqToChannel(freq)) |channel| text.print("uplink_channel={d}\n", .{channel});
            }
        }
    }
    inline for (.{ Band.@"2g", Band.@"5g" }) |band| {
        var buffer3: [2048]u8 = undefined;
        if (hostapdRequest(band, "STATUS", &buffer3)) |reply| {
            text.print("ap_{s}={s}\n", .{ @tagName(band), ctrl.value(reply, "state") orelse "unknown" });
            text.print("clients_{s}={s}\n", .{ @tagName(band), ctrl.value(reply, "num_sta[0]") orelse "0" });
            text.print("channel_{s}={s}\n", .{ @tagName(band), ctrl.value(reply, "channel") orelse "?" });
        } else {
            text.print("ap_{s}=off\n", .{@tagName(band)});
        }
    }
    text.print("same_as_router={s}\n", .{if (same_as_router) "yes" else "no"});
    text.print("wps={s}\n", .{if (wps_until > now) "active" else "off"});
    text.print("network={s}\nswitch={s}\n", .{ @tagName(current_mode), switchPosition() });
    text.print("button={s}\n", .{if (button_down_at != 0) "down" else "up"});
    if (button_pressed_at != 0) text.print("button_age={d}\n", .{@divTrunc(now - button_pressed_at, 1000)});
    text.print("lan={s}\n", .{if (cableConnected()) "connected" else "disconnected"});
    text.print("led_power={s}\n", .{ledShows("power")});
    for (led_names) |name| text.print("led_{s}={s}\n", .{ name, ledShows(name) });
    var meminfo: [1024]u8 = undefined;
    if (util.readFile("/proc/meminfo", &meminfo)) |info| {
        if (std.mem.indexOf(u8, info, "MemAvailable:")) |at| {
            const rest = info[at + "MemAvailable:".len ..];
            const end = std.mem.indexOfScalar(u8, rest, '\n') orelse rest.len;
            text.print("memory_available={s}\n", .{std.mem.trim(u8, rest[0..end], " ")});
        }
    } else |_| {}
    return text.slice();
}

fn switchPosition() []const u8 {
    if (input_fd < 0) return "missing";
    return if (modes.fromSwitchBits(switch_bits)) |mode| @tagName(mode) else "between";
}

fn cableConnected() bool {
    var path: [64]u8 = undefined;
    var buffer: [8]u8 = undefined;
    const file = std.fmt.bufPrint(&path, "/sys/class/net/{s}/carrier", .{board.lan.get()}) catch return false;
    return std.mem.eql(u8, util.readTrimmed(file, &buffer) catch "", "1");
}

/// The devices on our own networks: "client=BAND ADDRESS SIGNAL SECONDS".
fn clientsReply(buffer: []u8) []const u8 {
    var text: util.Text = .{ .buffer = buffer };
    for (bands) |band| {
        var command_buffer: [32]u8 = undefined;
        var command: []const u8 = "STA-FIRST";
        for (0..32) |_| {
            var reply_buffer: [2048]u8 = undefined;
            const reply = hostapdRequest(band, command, &reply_buffer) orelse break;
            const address = reply[0 .. std.mem.indexOfScalar(u8, reply, '\n') orelse break];
            if (address.len != 17) break;
            if (std.mem.indexOf(u8, ctrl.value(reply, "flags") orelse "", "[AUTHORIZED]") != null) {
                text.print("client={s} {s} {s} {s}\n", .{ @tagName(band), address, ctrl.value(reply, "signal") orelse "0", ctrl.value(reply, "connected_time") orelse "0" });
            }
            command = std.fmt.bufPrint(&command_buffer, "STA-NEXT {s}", .{address}) catch break;
        }
    }
    return text.slice();
}

fn configReply(buffer: []u8) []const u8 {
    var copy = settings;
    copy.lengths[@intFromEnum(config.Key.admin_hash)] = 0;
    copy.lengths[@intFromEnum(config.Key.ssh_host_key)] = 0;
    var text: util.Text = .{ .buffer = buffer };
    var serialized: [config.max_payload]u8 = undefined;
    text.add(copy.serialize(&serialized));
    text.print("admin_set={s}\n", .{if (settings.get(.admin_hash).len > 0) "yes" else "no"});
    text.print("public_key={s}\n", .{if (std.mem.eql(u8, settings.get(.wifi_key), net.setup_key)) "yes" else "no"});
    text.print("mode={s}\n", .{if (rescue != null) "rescue" else @tagName(selected_mode)});
    startReply(&text);
    return text.slice();
}

fn passwordReply(body: []const u8) []const u8 {
    var lines = std.mem.splitScalar(u8, body, '\n');
    const old = lines.next() orelse "";
    const new = lines.next() orelse "";
    const stored = settings.get(.admin_hash);
    if (stored.len > 0 and !config.checkPassword(old, stored)) return "fail";
    if (new.len < 8 or new.len > 64) return "invalid password";
    for (new) |c| if (c < 0x20 or c == 0x7f) return "invalid password";
    var hash_buffer: [128]u8 = undefined;
    const hash = config.hashPassword(new, &hash_buffer) catch return "error";
    var next = settings;
    next.set(.admin_hash, hash) catch return "error";
    store(&next) catch return "error saving";
    return "ok";
}

fn setReply(body: []const u8, buffer: []u8, after: *After) []const u8 {
    var next = settings;
    var network = false;
    var lines = std.mem.splitScalar(u8, body, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        const equals = std.mem.indexOfScalar(u8, line, '=') orelse return "invalid line";
        const key = std.meta.stringToEnum(config.Key, line[0..equals]) orelse return "invalid key";
        if (key == .admin_hash or key == .ssh_host_key) return "invalid key";
        switch (key) {
            .ssh_key, .ssh_key_2, .ssh_key_3, .ssh_key_4, .ssh_password => {},
            else => network = true,
        }
        next.set(key, line[equals + 1 ..]) catch {
            return std.fmt.bufPrint(buffer, "invalid {s}", .{@tagName(key)}) catch "invalid";
        };
    }
    var before: [config.max_payload]u8 = undefined;
    var after_text: [config.max_payload]u8 = undefined;
    if (std.mem.eql(u8, settings.serialize(&before), next.serialize(&after_text))) return "ok";
    store(&next) catch return "error saving";
    setHostname();
    if (network) after.* = .apply;
    return "ok";
}

fn upgradeReply(after: *After) []const u8 {
    const fd = posix.openZ(upload_path, .{ .ACCMODE = .RDONLY, .NOFOLLOW = true, .CLOEXEC = true }, 0) catch return "no image";
    defer posix.close(fd);
    const file: std.fs.File = .{ .handle = fd };
    const end = file.getEndPos() catch return "error";
    if (end > image.max_foreign_size) return "invalid TooLarge";
    const size: usize = @intCast(end);
    const data = std.heap.page_allocator.alloc(u8, size) catch return "out of memory";
    const n = file.readAll(data) catch 0;
    if (n != size) {
        std.heap.page_allocator.free(data);
        return "error reading";
    }
    _ = image.validate(data) catch |err| {
        std.heap.page_allocator.free(data);
        return switch (err) {
            inline else => |e| "invalid " ++ @errorName(e),
        };
    };
    if (pending_image) |old| std.heap.page_allocator.free(old);
    pending_image = data;
    after.* = .upgrade;
    return "ok";
}

fn dhcpEvent(args: []const u8) []const u8 {
    var words = std.mem.tokenizeScalar(u8, args, ' ');
    const event = words.next() orelse return "invalid";
    _ = words.next(); // interface
    if (std.mem.eql(u8, event, "bound")) {
        lease_ip = util.parseIp4(words.next() orelse "") orelse return "invalid";
        // Rescue mode keeps its fixed address.
        if (rescue == null) stopFallback();
    } else if (std.mem.eql(u8, event, "deconfig")) {
        lease_ip = null;
    } else if (std.mem.eql(u8, event, "leasefail")) {
        if (lease_ip == null and rescue == null) startFallback();
    }
    return "ok";
}

fn handleRequest(request: []const u8, uid: u32, buffer: []u8, after: *After) []const u8 {
    const newline = std.mem.indexOfScalar(u8, request, '\n') orelse request.len;
    const first = request[0..newline];
    const body = if (newline < request.len) request[newline + 1 ..] else "";
    const space = std.mem.indexOfScalar(u8, first, ' ') orelse first.len;
    const command = first[0..space];
    const args = if (space < first.len) first[space + 1 ..] else "";
    const eql = std.mem.eql;

    if (eql(u8, command, "status")) return statusReply(buffer);
    if (eql(u8, command, "config")) return configReply(buffer);
    if (eql(u8, command, "clients")) return clientsReply(buffer);
    if (eql(u8, command, "scan")) return startScan(util.nowMs());
    if (eql(u8, command, "networks")) return networksReply(buffer);
    if (eql(u8, command, "check")) {
        const stored = settings.get(.admin_hash);
        return if (stored.len > 0 and config.checkPassword(body, stored)) "ok" else "fail";
    }
    if (eql(u8, command, "password")) return passwordReply(body);
    if (eql(u8, command, "set")) return setReply(body, buffer, after);
    if (eql(u8, command, "wps")) {
        startWps();
        return "ok";
    }
    if (eql(u8, command, "reboot")) {
        after.* = .reboot;
        return "ok";
    }
    if (eql(u8, command, "reset")) {
        after.* = .reset;
        return "ok";
    }
    if (eql(u8, command, "upgrade")) return upgradeReply(after);
    if (uid != 0) return "denied";
    if (eql(u8, command, "dhcp")) return dhcpEvent(args);
    if (eql(u8, command, "ssh-check")) return sshPassword(body);
    if (eql(u8, command, "apply")) {
        after.* = .apply;
        return "ok";
    }
    return "unknown command";
}

fn handleControl() void {
    const fd = posix.accept(control_fd, null, null, posix.SOCK.CLOEXEC) catch return;
    defer posix.close(fd);
    var credentials: ctrl.Ucred = undefined;
    posix.getsockopt(fd, linux.SOL.SOCKET, linux.SO.PEERCRED, std.mem.asBytes(&credentials)) catch return;
    if (credentials.uid != 0 and credentials.uid != web_uid) return;
    var request: [8192]u8 = undefined;
    const n = ctrl.recvTimeout(fd, &request, 2000) catch return;
    var reply: [4096]u8 = undefined;
    var after: After = .none;
    last_request = util.nowMs();
    const answer = handleRequest(request[0..n], credentials.uid, &reply, &after);
    _ = posix.send(fd, answer, posix.MSG.NOSIGNAL) catch {};
    if (after != .none and @intFromEnum(after) >= @intFromEnum(deferred)) {
        deferred = after;
        deferred_at = util.nowMs() + 1500;
    }
}

fn runDeferred(now: i64) void {
    if (deferred == .none or now < deferred_at) return;
    const action = deferred;
    deferred = .none;
    switch (action) {
        .none => {},
        .apply => {
            client_lost = false;
            applyNetwork();
        },
        .reboot => shutdown(.RESTART),
        .reset => factoryReset(),
        .upgrade => runUpgrade(),
    }
}

// Shutdown, factory reset and upgrade

/// Notes in the start log that the system works.
fn finishStart() void {
    if (start_finished or ram_only) return;
    start_finished = true;
    if (bootlog.finish(storage) and rescue == null) {
        util.log("start log is full: saving the settings again", .{});
        storage.save(&settings) catch |err| util.log("saving settings: {s}", .{@errorName(err)});
    }
}

fn shutdown(command: linux.LINUX_REBOOT.CMD) noreturn {
    util.log("{s}", .{if (command == .POWER_OFF) "powering off" else "rebooting"});
    finishStart();
    stopAll();
    linux.sync();
    _ = linux.reboot(.MAGIC1, .MAGIC2, command, null);
    while (true) util.sleepMs(1000);
}

fn factoryReset() noreturn {
    util.log("factory reset", .{});
    if (!ram_only) storage.wipe() catch |err| util.log("erasing settings: {s}", .{@errorName(err)});
    // The start log was erased as well.
    start_finished = true;
    shutdown(.RESTART);
}

fn petWatchdog() void {
    if (watchdog_fd >= 0) _ = posix.write(watchdog_fd, "k") catch {};
}

fn writeImage(data: []const u8) !void {
    var path: [32]u8 = undefined;
    const device = try util.mtdDevice("firmware", &path);
    var device_z: [33]u8 = undefined;
    @memcpy(device_z[0..device.len], device);
    device_z[device.len] = 0;
    const fd = try posix.openZ(@ptrCast(&device_z), .{ .ACCMODE = .RDWR, .CLOEXEC = true }, 0);
    defer posix.close(fd);
    const info = try util.mtdInfo(fd);
    const block = info.erasesize;
    if (block == 0 or data.len <= block) return error.BadPartition;
    // The root file system first. If the power goes now, the old kernel still
    // starts, sees the wrong checksum and enters rescue mode.
    const kernel = data[0..@min(data.len, image.rootfs_offset)];
    if (data.len > kernel.len) try util.mtdWrite(fd, image.rootfs_offset, data[kernel.len..], petWatchdog);
    if (util.mtdEqual(fd, 0, kernel)) return;
    // Then the kernel. The header goes first and comes last, so a half-written
    // kernel is never started. The bootloader's own recovery (button and
    // TFTP) covers a power cut during these seconds.
    try util.mtdErase(fd, 0, block);
    try util.mtdWrite(fd, block, kernel[block..], petWatchdog);
    try util.mtdWrite(fd, 0, kernel[0..block], petWatchdog);
}

fn runUpgrade() noreturn {
    const data = pending_image orelse shutdown(.RESTART);
    util.log("upgrade: writing {d} bytes, do not switch off", .{data.len});
    finishStart();
    stopAll();
    posix.unlink(upload_path) catch {};
    ledFile("power", "trigger", "timer") catch {};
    linux.sync();
    // The root file system is overwritten below: keep every page in RAM.
    _ = linux.mlockall(.{ .CURRENT = true, .FUTURE = true });
    // As long as the power is on, the image in RAM is the best chance to end
    // up with a working device, so do not give up early.
    var attempt: u32 = 1;
    while (attempt <= 20) : (attempt += 1) {
        if (writeImage(data)) {
            util.log("upgrade written and verified", .{});
            break;
        } else |err| {
            util.log("upgrade attempt {d} failed: {s}", .{ attempt, @errorName(err) });
            petWatchdog();
            util.sleepMs(1000);
        }
    }
    linux.sync();
    _ = linux.reboot(.MAGIC1, .MAGIC2, .RESTART, null);
    while (true) util.sleepMs(1000);
}

// Start-up

fn mount(source: [*:0]const u8, target: [*:0]const u8, fstype: [*:0]const u8, flags: u32, data: [*:0]const u8) void {
    const rc = linux.mount(source, target, fstype, flags, @intFromPtr(data));
    switch (posix.errno(rc)) {
        .SUCCESS, .BUSY => {},
        else => |e| util.log("mount {s}: {s}", .{ target, @tagName(e) }),
    }
}

fn setHostname() void {
    const name = settings.get(.hostname);
    _ = linux.syscall2(.sethostname, @intFromPtr(name.ptr), name.len);
}

fn openConsole() void {
    if (posix.fcntl(0, posix.F.GETFD, 0)) |_| return else |_| {}
    const fd = posix.openZ("/dev/console", .{ .ACCMODE = .RDWR }, 0) catch return;
    for ([_]posix.fd_t{ 0, 1, 2 }) |target| {
        if (fd != target) _ = linux.dup2(fd, target);
    }
    if (fd > 2) posix.close(fd);
}

fn listenControl() !void {
    posix.unlink(ctrl.control_path) catch {};
    control_fd = try posix.socket(linux.AF.UNIX, posix.SOCK.SEQPACKET | posix.SOCK.CLOEXEC, 0);
    const address = try ctrl.unixAddress(ctrl.control_path);
    try posix.bind(control_fd, @ptrCast(&address.address), address.length);
    _ = linux.chmod(ctrl.control_path, 0o666);
    try posix.listen(control_fd, 8);
}

fn listenWeb() !void {
    web_fd = try posix.socket(linux.AF.INET, posix.SOCK.STREAM | posix.SOCK.CLOEXEC, 0);
    try posix.setsockopt(web_fd, linux.SOL.SOCKET, linux.SO.REUSEADDR, &std.mem.toBytes(@as(c_int, 1)));
    var address = std.mem.zeroes(linux.sockaddr.in);
    address.family = linux.AF.INET;
    address.port = std.mem.nativeToBig(u16, 80);
    try posix.bind(web_fd, @ptrCast(&address), @sizeOf(linux.sockaddr.in));
    try posix.listen(web_fd, 64);
}

fn openWatchdog() void {
    watchdog_fd = posix.openZ("/dev/watchdog", .{ .ACCMODE = .WRONLY, .CLOEXEC = true }, 0) catch return;
    var timeout: c_int = 30;
    util.ioctl(watchdog_fd, util.ioc(util.ioc_read | util.ioc_write, 'W', 6, @sizeOf(c_int)), @intFromPtr(&timeout)) catch {};
    petWatchdog();
}

/// Runs a command and waits for it.
fn runAndWait(id: Id, args: []const []const u8, timeout_ms: i64) void {
    start(id, args);
    const s = service(id);
    s.once = true;
    spawn(id, util.nowMs());
    if (s.pid != 0 and !waitGone(s, util.nowMs() + timeout_ms)) stopMany(&.{id});
    s.wanted = false;
}

fn setupTest() void {
    const scenario = modes.cmdlineValue(cmdline, "jensen.test") orelse return;
    test_scenario = scenario;
    var disk: [32:0]u8 = @splat(0);
    const name = modes.cmdlineValue(cmdline, "jensen.testdisk") orelse "/dev/mtdblock7";
    @memcpy(disk[0..@min(name.len, disk.len)], name[0..@min(name.len, disk.len)]);
    mount(&disk, "/test", "squashfs", linux.MS.RDONLY, "");
    util.log("test scenario {s}", .{scenario});
    runAndWait(.testrun, &.{ "/bin/sh", "/test/world.sh", scenario }, 120000);
}

fn chooseMode() void {
    if (modes.fromCmdline(cmdline)) |forced| {
        selected_mode = forced;
        mode_forced = true;
        return;
    }
    selected_mode = modes.fromSwitchBits(switch_bits) orelse .ap;
}

fn handleSignals(now: i64) void {
    var info: linux.signalfd_siginfo = undefined;
    while (true) {
        const n = posix.read(signal_fd, std.mem.asBytes(&info)) catch return;
        if (n != @sizeOf(linux.signalfd_siginfo)) return;
        switch (info.signo) {
            posix.SIG.CHLD => reap(now),
            posix.SIG.TERM, posix.SIG.INT => shutdown(.RESTART),
            posix.SIG.USR1, posix.SIG.USR2, posix.SIG.PWR => shutdown(.POWER_OFF),
            else => {},
        }
    }
}

fn slowTick(now: i64) void {
    if (rescue != null) {
        // hostapd may take the interface down when it starts, and the route
        // goes with it.
        if (service(.ap2g).pid != 0) nl.addRoute(net.rescue_net, net.rescue_prefix, null, net.apName(.@"2g")) catch {};
        return updateLeds(now);
    }
    checkUplink(now);
    checkWps(now);
    updateLeds(now);
}

fn tick(now: i64) void {
    runDeferred(now);
    checkScan(now);
    if (now - last_pet >= 5000) {
        petWatchdog();
        last_pet = now;
    }
    if (button_down_at != 0 and now - button_down_at >= 10000) factoryReset();
    if (switch_changed_at != 0 and now - switch_changed_at > 1000) {
        switch_changed_at = 0;
        const selected = modes.fromSwitchBits(switch_bits) orelse .ap;
        if (!mode_forced and selected != selected_mode) {
            selected_mode = selected;
            client_lost = false;
            applyNetwork();
        }
    }
    // Good for a minute with a working web server: this start counts.
    const web = service(.web);
    if (!start_finished and web.pid != 0) {
        // In rescue mode it only tells whether Wi-Fi keeps the system alive.
        if (rescue != null) {
            if (now - web.started > 20000) finishStart();
        } else if (now > 60000 and now - web.started > 30000) finishStart();
    }
    // Rescue mode that may have a passing cause ends by itself.
    if (rescue) |reason| {
        if ((reason == .crashes or reason == .button) and now - last_request > 10 * 60 * 1000) shutdown(.RESTART);
    }
    if (now - last_slow_tick >= 3000) {
        last_slow_tick = now;
        slowTick(now);
    }
}

pub fn main(from_kernel: bool) noreturn {
    mount("proc", "/proc", "proc", linux.MS.NOSUID | linux.MS.NODEV | linux.MS.NOEXEC, "");
    mount("sysfs", "/sys", "sysfs", linux.MS.NOSUID | linux.MS.NODEV | linux.MS.NOEXEC, "");
    mount("devtmpfs", "/dev", "devtmpfs", linux.MS.NOSUID, "mode=0755");
    posix.mkdir("/dev/pts", 0o755) catch {};
    mount("devpts", "/dev/pts", "devpts", linux.MS.NOSUID | linux.MS.NOEXEC, "mode=0620,ptmxmode=0666");
    openConsole();
    util.logToKernel();
    cmdline = util.readTrimmed("/proc/cmdline", &cmdline_buffer) catch "";
    if (from_kernel) {
        ram_only = modes.cmdlineValue(cmdline, "jensen.ram") != null;
        if (!ram_only) {
            const result = boot.start(cmdline);
            rescue = result.reason;
            rescue_radio = result.radio;
            util.log("RESCUE MODE ({s}{s})", .{ @tagName(result.reason), if (result.radio) "" else ", no Wi-Fi" });
        }
    }
    start_finished = rescue != null and !rescue_radio;
    mount("tmpfs", "/run", "tmpfs", linux.MS.NOSUID | linux.MS.NODEV, "mode=0755,size=8m");
    mount("tmpfs", "/tmp", "tmpfs", linux.MS.NOSUID | linux.MS.NODEV, "mode=1777,size=4m");
    util.log("starting", .{});

    var mask = posix.sigemptyset();
    inline for (.{ posix.SIG.CHLD, posix.SIG.TERM, posix.SIG.INT, posix.SIG.USR1, posix.SIG.USR2, posix.SIG.PWR, posix.SIG.HUP, posix.SIG.PIPE }) |sig| {
        posix.sigaddset(&mask, sig);
    }
    posix.sigprocmask(posix.SIG.BLOCK, &mask, null);
    signal_fd = posix.signalfd(-1, &mask, linux.SFD.CLOEXEC | linux.SFD.NONBLOCK) catch -1;

    version = util.readTrimmed("/etc/jensen-release", &version_buffer) catch "unknown";
    util.log("version {s}", .{version});

    if (util.mtdDevice("jensen-config", &storage_path)) |device| {
        storage = .{ .device = device };
        settings = storage.load();
    } else |_| {
        // The device path stays empty, so saving fails.
        util.log("no settings partition: using defaults", .{});
        settings = config.Config.defaults();
    }
    fillWifi();
    setHostname();
    openWatchdog();
    std.fs.cwd().makePath(upload_dir) catch {};
    _ = linux.syscall5(.fchownat, @as(usize, @bitCast(@as(isize, linux.AT.FDCWD))), @intFromPtr(upload_dir), web_uid, web_uid, 0);
    _ = linux.chmod(upload_dir, 0o700);

    nl = netlink.Socket.open(linux.NETLINK.ROUTE) catch {
        util.log("netlink unavailable", .{});
        shutdown(.RESTART);
    };
    if (netlink.Socket.open(linux.NETLINK.GENERIC)) |socket| {
        wl = socket;
        nl80211 = wl.genlFamily("nl80211") catch 0;
    } else |_| {}
    nl.setUp("lo", true) catch {};
    nl.addAddress("lo", .{ 127, 0, 0, 1 }, 8) catch {};
    startRadios();
    board = net.Board.detect(cmdline);
    util.log("radios: 2.4 GHz {s}, 5 GHz {s}", .{ board.phy2g.get(), board.phy5g.get() });
    if (nl80211 != 0 and (rescue == null or rescue_radio)) {
        wl.setRegulatoryDomain(nl80211, settings.get(.country)) catch |err| util.log("country: {s}", .{@errorName(err)});
        removeDefaultInterfaces();
    }

    setupTest();
    openInput();
    chooseMode();

    listenControl() catch |err| util.log("control socket: {s}", .{@errorName(err)});
    if (listenWeb()) {
        const web = service(.web);
        web.fd3 = web_fd;
        web.uid = web_uid;
        start(.web, &.{ "/bin/jensen", "web" });
    } else |err| util.log("web socket: {s}", .{@errorName(err)});

    applyNetwork();
    startSsh();
    if (test_scenario) |scenario| {
        start(.testrun, &.{ "/bin/sh", "/test/run.sh", scenario });
        service(.testrun).once = true;
    }

    while (true) {
        const now = util.nowMs();
        startPending(now);
        var fds = [_]posix.pollfd{
            .{ .fd = signal_fd, .events = posix.POLL.IN, .revents = 0 },
            .{ .fd = control_fd, .events = posix.POLL.IN, .revents = 0 },
            .{ .fd = input_fd, .events = posix.POLL.IN, .revents = 0 },
        };
        _ = posix.poll(&fds, 500) catch 0;
        const after = util.nowMs();
        if (fds[0].revents != 0) handleSignals(after);
        if (fds[1].revents != 0) handleControl();
        if (fds[2].revents != 0) handleInput(after);
        if (signal_fd < 0) reap(after);
        tick(after);
    }
}

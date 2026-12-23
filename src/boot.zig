//! First stage of the start-up. It runs from the small file system inside
//! the kernel, checks the root file system in flash and hands over to it.
//! If the root file system is damaged, earlier starts kept failing or the
//! button is held, it returns and the caller starts rescue mode instead.
//!
//! Nothing here depends on the root file system, so rescue mode works as long
//! as the kernel starts.

const std = @import("std");
const posix = std.posix;
const linux = std.os.linux;
const util = @import("util.zig");
const image = @import("image.zig");
const modes = @import("mode.zig");
const config = @import("config.zig");
const bootlog = @import("bootlog.zig");

pub const Reason = enum {
    /// The flash chip or its partitions were not found.
    flash,
    /// The root file system does not match its checksum.
    rootfs,
    /// Several starts in a row did not finish.
    crashes,
    /// The button was held, or rescue mode was asked for.
    button,
};

/// Starts in a row that may fail before rescue mode takes over.
const max_failures = 4;

const new_root = "/newroot";
const init_program = "/sbin/init";

fn checkRootfs() !void {
    var path: [32]u8 = undefined;
    const device = try util.mtdDevice("firmware", &path);
    const file = try std.fs.cwd().openFile(device, .{});
    defer file.close();
    var bytes: [image.record_len]u8 = undefined;
    if (try file.preadAll(&bytes, image.record_offset) != bytes.len) return error.ReadFailed;
    const record = image.parseRecord(&bytes) orelse return error.NoRecord;
    var crc = std.hash.Crc32.init();
    var buffer: [16384]u8 = undefined;
    var done: u32 = 0;
    while (done < record.size) {
        const n = @min(buffer.len, record.size - done);
        if (try file.preadAll(buffer[0..n], image.rootfs_offset + done) != n) return error.ReadFailed;
        crc.update(buffer[0..n]);
        done += n;
    }
    if (crc.final() != record.crc) return error.BadChecksum;
}

fn check(rc: usize) !void {
    switch (posix.errno(rc)) {
        .SUCCESS => {},
        else => |errno| {
            util.log("error {s}", .{@tagName(errno)});
            return error.SystemCall;
        },
    }
}

fn mountRootfs() !void {
    // /dev/mtd5 -> /dev/mtdblock5
    var path: [32]u8 = undefined;
    const device = try util.mtdDevice("rootfs", &path);
    var block: [40]u8 = undefined;
    const source = try std.fmt.bufPrintZ(&block, "/dev/mtdblock{s}", .{device["/dev/mtd".len..]});
    try check(linux.mount(source, new_root, "squashfs", linux.MS.RDONLY, 0));
    errdefer _ = linux.umount2(new_root, linux.MNT.DETACH);
    try std.fs.cwd().access(new_root ++ init_program, .{});
}

/// Makes the mounted root file system the root and starts its init.
fn switchRoot() !void {
    try check(linux.mount("/dev", new_root ++ "/dev", null, linux.MS.MOVE, 0));
    _ = linux.umount2("/proc", linux.MNT.DETACH);
    _ = linux.umount2("/sys", linux.MNT.DETACH);
    // Frees the memory of the first stage once the new init has started.
    for ([_][]const u8{ "/init", "/bin/jensen", "/usr/sbin/hostapd", "/usr/sbin/dropbearmulti", "/usr/sbin/busybox" }) |path| std.fs.cwd().deleteFile(path) catch {};
    try std.posix.chdir(new_root);
    try check(linux.mount(".", "/", null, linux.MS.MOVE, 0));
    try check(linux.chroot("."));
    try std.posix.chdir("/");
    const argv = [_:null]?[*:0]const u8{init_program};
    const envp = [_:null]?[*:0]const u8{ "PATH=/usr/sbin:/usr/bin:/sbin:/bin", "HOME=/" };
    return posix.execveZ(init_program, &argv, &envp);
}

/// True when the button is held and then let go. A button that seems to be
/// down all the time is broken, and must not keep the system from starting.
fn buttonPressed() bool {
    const fd = posix.openZ("/dev/input/event0", .{ .ACCMODE = .RDONLY, .NONBLOCK = true, .CLOEXEC = true }, 0) catch return false;
    defer posix.close(fd);
    if (!(modes.keyHeld(fd, modes.KEY_RESTART) catch false)) return false;
    util.writeFile("/sys/class/leds/green:power/trigger", "timer") catch {};
    const deadline = util.nowMs() + 30000;
    while (util.nowMs() < deadline) {
        util.sleepMs(100);
        if (!(modes.keyHeld(fd, modes.KEY_RESTART) catch false)) return true;
    }
    util.log("the button seems to be stuck", .{});
    util.writeFile("/sys/class/leds/green:power/trigger", "default-on") catch {};
    return false;
}

pub const Rescue = struct {
    reason: Reason,
    /// Whether to start Wi-Fi.
    radio: bool,
};

/// Starts the root file system. Returns only when rescue mode is needed.
pub fn start(cmdline: []const u8) Rescue {
    var path: [32]u8 = undefined;
    const settings = util.mtdDevice("jensen-config", &path) catch return .{ .reason = .flash, .radio = true };
    const storage: config.Storage = .{ .device = settings };
    const previous = bootlog.begin(storage);
    const reason = tryStart(cmdline, previous.unfinished);
    if (previous.radio) {
        // Rescue mode with Wi-Fi did not last. This time it does without, and
        // the start after this one is a normal one again.
        _ = bootlog.finish(storage);
        return .{ .reason = reason, .radio = false };
    }
    // init notes the end of this start when Wi-Fi has run for a while.
    bootlog.markRadio(storage);
    return .{ .reason = reason, .radio = true };
}

fn tryStart(cmdline: []const u8, failures: u32) Reason {
    if (buttonPressed() or modes.cmdlineValue(cmdline, "jensen.rescue") != null) return .button;
    if (failures > 0) util.log("{d} earlier starts did not finish", .{failures});
    if (failures >= max_failures) return .crashes;
    var attempt: u32 = 0;
    while (true) {
        attempt += 1;
        if (checkRootfs()) break else |err| {
            util.log("root file system: {s}", .{@errorName(err)});
            if (attempt == 3) return .rootfs;
        }
    }
    mountRootfs() catch |err| {
        util.log("mounting the root file system: {s}", .{@errorName(err)});
        return .rootfs;
    };
    switchRoot() catch |err| {
        // The old root may be gone already. A restart is the safe way out;
        // after a few of them rescue mode takes over.
        util.log("starting the root file system: {s}", .{@errorName(err)});
        util.sleepMs(2000);
        _ = linux.reboot(.MAGIC1, .MAGIC2, .RESTART, null);
    };
    while (true) util.sleepMs(1000);
}

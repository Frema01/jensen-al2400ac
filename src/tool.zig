//! jensen-tool: helpers for the QEMU tests, not part of the firmware: network namespaces, veth
//! pairs, the hostapd/wpa_supplicant control interface, questions about
//! names in .local, stand-ins for the lights, the button and the mode switch,
//! and a small HTTP client that keeps the session cookie and CSRF token in a
//! file.

const std = @import("std");
const posix = std.posix;
const linux = std.os.linux;
const util = @import("util.zig");
const ctrl = @import("ctrl.zig");
const netlink = @import("netlink.zig");
const mdns = @import("mdns.zig");
const modes = @import("mode.zig");
const scan = @import("scan.zig");

const usage =
    \\usage: jensen-tool veth NAME PEER
    \\       jensen-tool netns-link IFNAME PID
    \\       jensen-tool netns-phy PHY PID
    \\       jensen-tool ctrl SOCKET COMMAND...
    \\       jensen-tool scan IFNAME
    \\       jensen-tool mdns IFNAME HOST a|aaaa|legacy|listen|direct [IP]
    \\       jensen-tool lights NAME...
    \\       jensen-tool buttons FIFO MODE
    \\       jensen-tool http JAR GET|POST URL [NAME=VALUE | NAME=@FILE]...
    \\
;

pub fn main() !u8 {
    const all = try std.process.argsAlloc(std.heap.page_allocator);
    var storage: [32][]const u8 = undefined;
    const count = @min(all.len - 1, storage.len);
    for (storage[0..count], all[1..][0..count]) |*to, from| to.* = from;
    const args = storage[0..count];
    if (args.len < 1) {
        try std.fs.File.stderr().writeAll(usage);
        return 2;
    }
    const command = args[0];
    const eql = std.mem.eql;
    if (eql(u8, command, "veth") and args.len == 3) {
        var nl = try netlink.Socket.open(linux.NETLINK.ROUTE);
        defer nl.close();
        try nl.createLink(args[1], "veth", args[2]);
        return 0;
    }
    if (eql(u8, command, "netns-link") and args.len == 3) {
        var nl = try netlink.Socket.open(linux.NETLINK.ROUTE);
        defer nl.close();
        try nl.moveToNamespace(args[1], try std.fmt.parseInt(u32, args[2], 10));
        return 0;
    }
    if (eql(u8, command, "netns-phy") and args.len == 3) {
        var wl = try netlink.Socket.open(linux.NETLINK.GENERIC);
        defer wl.close();
        const family = try wl.genlFamily("nl80211");
        try wl.moveWiphyToNamespace(family, args[1], try std.fmt.parseInt(u32, args[2], 10));
        return 0;
    }
    if (eql(u8, command, "ctrl") and args.len >= 3) {
        var buffer: [512]u8 = undefined;
        var text: util.Text = .{ .buffer = &buffer };
        for (args[2..], 0..) |word, i| {
            if (i > 0) text.add(" ");
            text.add(word);
        }
        var reply: [4096]u8 = undefined;
        const answer = try ctrl.daemonRequest(args[1], text.slice(), &reply);
        try std.fs.File.stdout().writeAll(answer);
        if (answer.len == 0 or answer[answer.len - 1] != '\n') try std.fs.File.stdout().writeAll("\n");
        return 0;
    }
    if (eql(u8, command, "scan") and args.len == 2) {
        var wl = try netlink.Socket.open(linux.NETLINK.GENERIC);
        defer wl.close();
        const family = try wl.genlFamily("nl80211");
        try wl.triggerScan(family, args[1]);
        util.sleepMs(7000);
        var list: scan.List = .{};
        try wl.scanResults(family, args[1], &list);
        list.sort();
        var buffer: [4096]u8 = undefined;
        var text: util.Text = .{ .buffer = &buffer };
        list.write(&text);
        try std.fs.File.stdout().writeAll(text.slice());
        return 0;
    }
    if (eql(u8, command, "mdns") and (args.len == 4 or args.len == 5)) {
        const how = std.meta.stringToEnum(mdns.Ask, args[3]) orelse return error.BadArgument;
        const answer = try mdns.ask(args[1], args[2], how, if (args.len == 5) util.parseIp4(args[4]) else null, if (how == .listen) 60000 else 3000) orelse {
            util.out("silence\n", .{});
            return 1;
        };
        var text: [16]u8 = undefined;
        util.out("{s}\n", .{if (answer.ip) |ip| util.formatIp4(&text, ip) else "none"});
        return 0;
    }
    if (eql(u8, command, "lights") and args.len >= 2) return lights(args[1..]);
    if (eql(u8, command, "buttons") and args.len == 3) return buttons(args[1], args[2]);
    if (eql(u8, command, "http") and args.len >= 4) return http(args[1], args[2], args[3], args[4..]);
    try std.fs.File.stderr().writeAll(usage);
    return 2;
}

/// Makes lights with these names. They exist as long as this program runs.
fn lights(names: []const []const u8) !u8 {
    for (names) |name| {
        const Light = extern struct { name: [64]u8 = @splat(0), max_brightness: c_int = 1 };
        var light: Light = .{};
        if (name.len >= light.name.len) return error.NameTooLong;
        @memcpy(light.name[0..name.len], name);
        const fd = try posix.open("/dev/uleds", .{ .ACCMODE = .RDWR }, 0);
        _ = try posix.write(fd, std.mem.asBytes(&light));
    }
    while (true) util.sleepMs(1000000);
}

fn sendEvent(fd: posix.fd_t, kind: u16, code: u16, value: i32) !void {
    const event: modes.InputEvent = .{ .sec = 0, .usec = 0, .type = kind, .code = code, .value = value };
    _ = try posix.write(fd, std.mem.asBytes(&event));
    const end: modes.InputEvent = .{ .sec = 0, .usec = 0, .type = modes.EV_SYN, .code = 0, .value = 0 };
    _ = try posix.write(fd, std.mem.asBytes(&end));
}

fn moveSwitch(fd: posix.fd_t, position: []const u8) !void {
    const mode = std.meta.stringToEnum(modes.Mode, position) orelse return error.BadMode;
    try sendEvent(fd, modes.EV_SW, 0, @intFromBool(mode != .ap));
    try sendEvent(fd, modes.EV_SW, 1, @intFromBool(mode != .client));
}

/// The button and the mode switch as an input device. Takes the lines
/// "switch MODE" and "press MILLISECONDS" from a FIFO.
fn buttons(path: []const u8, position: []const u8) !u8 {
    const fd = try posix.open("/dev/uinput", .{ .ACCMODE = .RDWR }, 0);
    const Setup = extern struct { bus: u16 = 6, vendor: u16 = 0, product: u16 = 0, version: u16 = 0, name: [80]u8 = @splat(0), effects: u32 = 0 };
    var setup: Setup = .{};
    @memcpy(setup.name[0..7], "buttons");
    for ([_][2]u32{ .{ 100, modes.EV_KEY }, .{ 100, modes.EV_SW }, .{ 101, modes.KEY_RESTART }, .{ 109, 0 }, .{ 109, 1 } }) |bit| {
        try util.ioctl(fd, util.ioc(util.ioc_write, 'U', @intCast(bit[0]), @sizeOf(c_int)), bit[1]);
    }
    try util.ioctl(fd, util.ioc(util.ioc_write, 'U', 3, @sizeOf(Setup)), @intFromPtr(&setup));
    try util.ioctl(fd, util.ioc(util.ioc_none, 'U', 1, 0), 0);
    try moveSwitch(fd, position);

    var name: [128:0]u8 = @splat(0);
    if (path.len >= name.len) return error.NameTooLong;
    @memcpy(name[0..path.len], path);
    if (posix.errno(linux.mknod(&name, linux.S.IFIFO | 0o600, 0)) != .SUCCESS) return error.NoFifo;
    // Open for writing too, so that it does not end between two commands.
    const fifo = try posix.open(path, .{ .ACCMODE = .RDWR }, 0);
    while (true) {
        var buffer: [128]u8 = undefined;
        const n = try posix.read(fifo, &buffer);
        var lines = std.mem.tokenizeScalar(u8, buffer[0..n], '\n');
        while (lines.next()) |line| {
            var words = std.mem.tokenizeScalar(u8, line, ' ');
            const command = words.next() orelse continue;
            const argument = words.next() orelse continue;
            if (std.mem.eql(u8, command, "switch")) {
                try moveSwitch(fd, argument);
            } else if (std.mem.eql(u8, command, "press")) {
                try sendEvent(fd, modes.EV_KEY, modes.KEY_RESTART, 1);
                util.sleepMs(try std.fmt.parseInt(u32, argument, 10));
                try sendEvent(fd, modes.EV_KEY, modes.KEY_RESTART, 0);
            }
        }
    }
}

// HTTP client

const Jar = struct {
    sid: [64]u8 = undefined,
    sid_len: usize = 0,
    csrf: [64]u8 = undefined,
    csrf_len: usize = 0,

    fn load(path: []const u8) Jar {
        var jar: Jar = .{};
        var buffer: [256]u8 = undefined;
        const text = util.readFile(path, &buffer) catch return jar;
        if (ctrl.value(text, "sid")) |value| jar.sid_len = copy(&jar.sid, value);
        if (ctrl.value(text, "csrf")) |value| jar.csrf_len = copy(&jar.csrf, value);
        return jar;
    }

    fn save(self: *const Jar, path: []const u8) void {
        var buffer: [256]u8 = undefined;
        const text = std.fmt.bufPrint(&buffer, "sid={s}\ncsrf={s}\n", .{ self.sid[0..self.sid_len], self.csrf[0..self.csrf_len] }) catch return;
        util.createFile(path, text, 0o600) catch {};
    }
};

fn copy(out: []u8, value: []const u8) usize {
    const n = @min(out.len, value.len);
    @memcpy(out[0..n], value[0..n]);
    return n;
}

fn urlEncode(text: *util.Text, value: []const u8) void {
    for (value) |c| {
        if (std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.' or c == '~') {
            text.add(&.{c});
        } else {
            text.print("%{X:0>2}", .{c});
        }
    }
}

fn http(jar_path: []const u8, method: []const u8, url: []const u8, fields: []const []const u8) !u8 {
    const allocator = std.heap.page_allocator;
    if (!std.mem.startsWith(u8, url, "http://")) return error.BadUrl;
    const rest = url["http://".len..];
    const slash = std.mem.indexOfScalar(u8, rest, '/') orelse rest.len;
    const host = rest[0..slash];
    const path = if (slash < rest.len) rest[slash..] else "/";
    const colon = std.mem.indexOfScalar(u8, host, ':');
    const ip = util.parseIp4(if (colon) |c| host[0..c] else host) orelse return error.BadUrl;
    const port = if (colon) |c| try std.fmt.parseInt(u16, host[c + 1 ..], 10) else 80;

    var jar = Jar.load(jar_path);
    const boundary = "jensen-test-boundary-7d3f";
    var multipart = false;
    var has_csrf = false;
    for (fields) |field| {
        const equals = std.mem.indexOfScalar(u8, field, '=') orelse return error.BadField;
        if (field.len > equals + 1 and field[equals + 1] == '@') multipart = true;
        if (std.mem.eql(u8, field[0..equals], "csrf")) has_csrf = true;
    }

    // Body
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(allocator);
    const post = std.mem.eql(u8, method, "POST");
    if (post) {
        var all: [64][]const u8 = undefined;
        var count: usize = 0;
        var csrf_field: [80]u8 = undefined;
        if (!has_csrf and jar.csrf_len > 0) {
            all[count] = try std.fmt.bufPrint(&csrf_field, "csrf={s}", .{jar.csrf[0..jar.csrf_len]});
            count += 1;
        }
        for (fields) |field| {
            all[count] = field;
            count += 1;
        }
        for (all[0..count], 0..) |field, i| {
            const equals = std.mem.indexOfScalar(u8, field, '=').?;
            const name = field[0..equals];
            const value = field[equals + 1 ..];
            if (multipart) {
                var part: [256]u8 = undefined;
                if (value.len > 0 and value[0] == '@') {
                    const data = try std.fs.cwd().readFileAlloc(allocator, value[1..], 8 << 20);
                    defer allocator.free(data);
                    try body.appendSlice(allocator, try std.fmt.bufPrint(&part, "--{s}\r\nContent-Disposition: form-data; name=\"{s}\"; filename=\"upload.bin\"\r\nContent-Type: application/octet-stream\r\n\r\n", .{ boundary, name }));
                    try body.appendSlice(allocator, data);
                } else {
                    try body.appendSlice(allocator, try std.fmt.bufPrint(&part, "--{s}\r\nContent-Disposition: form-data; name=\"{s}\"\r\n\r\n", .{ boundary, name }));
                    try body.appendSlice(allocator, value);
                }
                try body.appendSlice(allocator, "\r\n");
            } else {
                var encoded: [1024]u8 = undefined;
                var text: util.Text = .{ .buffer = &encoded };
                if (i > 0) text.add("&");
                text.add(name);
                text.add("=");
                urlEncode(&text, value);
                try body.appendSlice(allocator, text.slice());
            }
        }
        if (multipart) {
            var end: [64]u8 = undefined;
            try body.appendSlice(allocator, try std.fmt.bufPrint(&end, "--{s}--\r\n", .{boundary}));
        }
    }

    // Request
    var head_buffer: [1024]u8 = undefined;
    var head: util.Text = .{ .buffer = &head_buffer };
    head.print("{s} {s} HTTP/1.1\r\nHost: {s}\r\nConnection: close\r\n", .{ method, path, host });
    if (jar.sid_len > 0) head.print("Cookie: sid={s}\r\n", .{jar.sid[0..jar.sid_len]});
    if (post) {
        if (multipart) {
            head.print("Content-Type: multipart/form-data; boundary={s}\r\n", .{boundary});
        } else {
            head.add("Content-Type: application/x-www-form-urlencoded\r\n");
        }
        head.print("Content-Length: {d}\r\n", .{body.items.len});
    }
    head.add("\r\n");

    const fd = try posix.socket(linux.AF.INET, posix.SOCK.STREAM | posix.SOCK.CLOEXEC, 0);
    defer posix.close(fd);
    var address = std.mem.zeroes(linux.sockaddr.in);
    address.family = linux.AF.INET;
    address.port = std.mem.nativeToBig(u16, port);
    address.addr = @bitCast(ip);
    try posix.connect(fd, @ptrCast(&address), @sizeOf(linux.sockaddr.in));
    _ = try posix.send(fd, head.slice(), posix.MSG.NOSIGNAL);
    var sent: usize = 0;
    while (sent < body.items.len) sent += try posix.send(fd, body.items[sent..], posix.MSG.NOSIGNAL);

    // Response
    const response = try allocator.alloc(u8, 256 * 1024);
    defer allocator.free(response);
    var len: usize = 0;
    while (len < response.len) {
        const n = ctrl.recvTimeout(fd, response[len..], 60000) catch break;
        if (n == 0) break;
        len += n;
    }
    const text = response[0..len];
    const header_end = std.mem.indexOf(u8, text, "\r\n\r\n") orelse return error.BadResponse;
    const headers = text[0..header_end];
    const page = text[header_end + 4 ..];
    var status: []const u8 = "000";
    if (headers.len > 12) status = headers[9..12];

    var lines = std.mem.splitSequence(u8, headers, "\r\n");
    var location: []const u8 = "";
    while (lines.next()) |line| {
        if (std.ascii.startsWithIgnoreCase(line, "Set-Cookie: sid=")) {
            const value = line["Set-Cookie: sid=".len..];
            const end = std.mem.indexOfScalar(u8, value, ';') orelse value.len;
            jar.sid_len = copy(&jar.sid, value[0..end]);
        }
        if (std.ascii.startsWithIgnoreCase(line, "Location: ")) location = line["Location: ".len..];
    }
    const marker = "name=\"csrf\" value=\"";
    if (std.mem.indexOf(u8, page, marker)) |at| {
        const value = page[at + marker.len ..];
        const end = std.mem.indexOfScalar(u8, value, '"') orelse value.len;
        jar.csrf_len = copy(&jar.csrf, value[0..end]);
    }
    jar.save(jar_path);
    util.out("HTTP {s}\n", .{status});
    if (location.len > 0) util.out("Location: {s}\n", .{location});
    util.out("\n", .{});
    try std.fs.File.stdout().writeAll(page);
    return 0;
}

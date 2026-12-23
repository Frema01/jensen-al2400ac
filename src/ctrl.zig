//! Local control sockets: the init control socket and the control
//! interfaces of hostapd and wpa_supplicant.

const std = @import("std");
const posix = std.posix;
const linux = std.os.linux;

pub const control_path = "/run/jensen.sock";

pub const Ucred = extern struct { pid: i32, uid: u32, gid: u32 };

pub const UnixAddress = struct {
    address: linux.sockaddr.un,
    length: posix.socklen_t,
};

pub fn unixAddress(path: []const u8) !UnixAddress {
    var address = std.mem.zeroes(linux.sockaddr.un);
    address.family = linux.AF.UNIX;
    if (path.len >= address.path.len) return error.NameTooLong;
    @memcpy(address.path[0..path.len], path);
    return .{ .address = address, .length = @intCast(@offsetOf(linux.sockaddr.un, "path") + path.len + 1) };
}

pub fn recvTimeout(fd: posix.fd_t, buffer: []u8, timeout_ms: i32) !usize {
    var fds = [_]posix.pollfd{.{ .fd = fd, .events = posix.POLL.IN, .revents = 0 }};
    if (try posix.poll(&fds, timeout_ms) == 0) return error.Timeout;
    return posix.recv(fd, buffer, 0);
}

/// Sends one request to init and returns its reply.
pub fn request(command: []const u8, reply: []u8) ![]const u8 {
    const fd = try posix.socket(linux.AF.UNIX, posix.SOCK.SEQPACKET | posix.SOCK.CLOEXEC, 0);
    defer posix.close(fd);
    const address = try unixAddress(control_path);
    try posix.connect(fd, @ptrCast(&address.address), address.length);
    _ = try posix.send(fd, command, 0);
    const n = try recvTimeout(fd, reply, 30000);
    return reply[0..n];
}

/// Sends a command to a hostapd or wpa_supplicant control socket.
pub fn daemonRequest(path: []const u8, command: []const u8, reply: []u8) ![]const u8 {
    const fd = try posix.socket(linux.AF.UNIX, posix.SOCK.DGRAM | posix.SOCK.CLOEXEC, 0);
    defer posix.close(fd);
    // Bind to an automatic abstract address so the daemon can answer.
    var local = std.mem.zeroes(linux.sockaddr.un);
    local.family = linux.AF.UNIX;
    try posix.bind(fd, @ptrCast(&local), @sizeOf(linux.sa_family_t));
    const address = try unixAddress(path);
    try posix.connect(fd, @ptrCast(&address.address), address.length);
    _ = try posix.send(fd, command, 0);
    while (true) {
        const n = try recvTimeout(fd, reply, 3000);
        // Skip unsolicited event messages such as "<3>CTRL-EVENT-...".
        if (n > 0 and reply[0] == '<') continue;
        return reply[0..n];
    }
}

/// Finds "key=value" in a multi-line reply.
pub fn value(text: []const u8, key: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (line.len > key.len and std.mem.startsWith(u8, line, key) and line[key.len] == '=') {
            return line[key.len + 1 ..];
        }
    }
    return null;
}

test value {
    const text = "bssid=02:00:00:00:02:00\nfreq=5180\nssid=Test\nwpa_state=COMPLETED\n";
    try std.testing.expectEqualStrings("5180", value(text, "freq").?);
    try std.testing.expectEqualStrings("COMPLETED", value(text, "wpa_state").?);
    try std.testing.expect(value(text, "ss") == null);
}

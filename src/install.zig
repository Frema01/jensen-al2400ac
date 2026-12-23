//! jensen-install: installs a firmware from a root shell on whatever system
//! runs now, for example the stock firmware. Unlike the stock web upgrade it
//! reads back what it writes. It is one static program and stays in RAM, so
//! the running system may be overwritten.
//!
//!   jensen-install check IMAGE    changes nothing
//!   jensen-install write IMAGE    stops everything, writes, verifies, restarts
//!
//! Copy the program and the image to a RAM file system (/tmp) first. When the
//! computer can reach the device but not the other way round, the program can
//! take the image itself:
//!
//!   jensen-install receive PORT IMAGE    one connection, then shows the CRC-32

const std = @import("std");
const posix = std.posix;
const linux = std.os.linux;
const image = @import("image.zig");
const util = @import("util.zig");

const watchdog_path = "/dev/watchdog";
var watchdog_fd: posix.fd_t = -1;

fn petWatchdog() void {
    if (watchdog_fd >= 0) _ = posix.write(watchdog_fd, "k") catch {};
}

fn fail(comptime fmt: []const u8, args: anytype) noreturn {
    util.out("STOPPED, nothing was written: " ++ fmt ++ "\n", args);
    linux.exit_group(1);
}

/// The image stays mapped, so its pages stay in RAM.
fn load(path: []const u8) []const u8 {
    const fd = posix.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0) catch |err| fail("{s}: {s}", .{ path, @errorName(err) });
    // Counted by reading: the usual calls for the size of a file are newer than
    // the kernel of the stock firmware.
    var buffer: [4096]u8 = undefined;
    var end: usize = 0;
    while (true) {
        const n = posix.read(fd, &buffer) catch |err| fail("{s}: {s}", .{ path, @errorName(err) });
        if (n == 0) break;
        end += n;
    }
    if (end == 0 or end > image.max_foreign_size) fail("{s}: {d} bytes is not the size of a firmware", .{ path, end });
    return posix.mmap(null, end, posix.PROT.READ, .{ .TYPE = .PRIVATE, .POPULATE = true }, fd, 0) catch |err|
        fail("{s}: {s}", .{ path, @errorName(err) });
}

/// The partition from 0x70000 to the end of the flash. Its name differs
/// between systems, but there is only one of this size, and it starts with the
/// header of a firmware for this model.
fn openTarget() posix.fd_t {
    var data: [1024]u8 = undefined;
    const text = util.readFile("/proc/mtd", &data) catch |err| fail("/proc/mtd: {s}", .{@errorName(err)});
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        var words = std.mem.tokenizeScalar(u8, line[colon + 1 ..], ' ');
        const size = std.fmt.parseInt(u32, words.next() orelse continue, 16) catch continue;
        const block = std.fmt.parseInt(u32, words.next() orelse continue, 16) catch continue;
        if (size != image.max_foreign_size) continue;
        if (block != image.block_size) fail("erase blocks of {d} bytes", .{block});
        var path: [32]u8 = undefined;
        const device = std.fmt.bufPrint(&path, "/dev/{s}", .{line[0..colon]}) catch continue;
        const fd = posix.open(device, .{ .ACCMODE = .RDWR, .CLOEXEC = true }, 0) catch |err| fail("{s}: {s}", .{ device, @errorName(err) });
        var header: [image.csys_len]u8 = undefined;
        const n = posix.pread(fd, &header, 0) catch 0;
        if (n != header.len or !std.mem.eql(u8, header[0..4], "CSYS") or
            std.mem.readInt(u32, header[8..12], .little) != image.flash_offset or
            !std.mem.eql(u8, header[12..16], image.model)) fail("{s} does not start with a firmware for this model", .{device});
        util.out("target: {s}, {s}\n", .{ device, std.mem.trim(u8, line[colon + 1 ..], " ") });
        return fd;
    }
    fail("no partition of 0x{x} bytes", .{image.max_foreign_size});
}

fn receive(port_text: []const u8, path: []const u8) !void {
    const port = try std.fmt.parseInt(u16, port_text, 10);
    const listener = try posix.socket(linux.AF.INET, posix.SOCK.STREAM | posix.SOCK.CLOEXEC, 0);
    try posix.setsockopt(listener, linux.SOL.SOCKET, linux.SO.REUSEADDR, &std.mem.toBytes(@as(c_int, 1)));
    var address = std.mem.zeroes(linux.sockaddr.in);
    address.family = linux.AF.INET;
    address.port = std.mem.nativeToBig(u16, port);
    try posix.bind(listener, @ptrCast(&address), @sizeOf(linux.sockaddr.in));
    try posix.listen(listener, 1);
    util.out("ready on port {d}\n", .{port});
    if (!try readable(listener)) return error.Timeout;
    const connection = try posix.accept(listener, null, null, posix.SOCK.CLOEXEC);
    const file = try posix.open(path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, 0o600);
    errdefer posix.unlink(path) catch {};
    var crc = std.hash.Crc32.init();
    var total: usize = 0;
    var buffer: [16384]u8 = undefined;
    while (true) {
        if (!try readable(connection)) return error.Timeout;
        const n = try posix.read(connection, &buffer);
        if (n == 0) break;
        total += n;
        if (total > image.max_foreign_size) return error.TooLarge;
        crc.update(buffer[0..n]);
        var written: usize = 0;
        while (written < n) written += try posix.write(file, buffer[written..n]);
    }
    util.out("received {d} bytes, CRC-32 {x:0>8}\n", .{ total, crc.final() });
}

fn readable(fd: posix.fd_t) !bool {
    var fds = [_]posix.pollfd{.{ .fd = fd, .events = posix.POLL.IN, .revents = 0 }};
    return try posix.poll(&fds, 60000) > 0;
}

fn checksum(fd: posix.fd_t) u32 {
    var crc = std.hash.Crc32.init();
    var buffer: [4096]u8 = undefined;
    var offset: u32 = 0;
    while (offset < image.max_foreign_size) {
        const n = posix.pread(fd, &buffer, offset) catch |err| fail("reading the flash: {s}", .{@errorName(err)});
        if (n == 0) fail("the flash ends at 0x{x}", .{offset});
        crc.update(buffer[0..n]);
        offset += @intCast(n);
    }
    return crc.final();
}

/// Ends every other program. The stock system feeds the watchdog from a
/// program in the flash, so this one has to take over.
fn takeOver() void {
    // BusyBox init stops restarting programs until SIGCONT.
    posix.kill(1, posix.SIG.TSTP) catch {};
    // The watchdog program closes the watchdog properly on SIGTERM.
    posix.kill(-1, posix.SIG.TERM) catch {};
    util.sleepMs(500);
    posix.kill(-1, posix.SIG.KILL) catch {};
    util.sleepMs(200);
    var tries: u32 = 0;
    while (watchdog_fd < 0 and tries < 20) : (tries += 1) {
        watchdog_fd = posix.open(watchdog_path, .{ .ACCMODE = .WRONLY, .CLOEXEC = true }, 0) catch |err| switch (err) {
            error.FileNotFound, error.NoDevice => return,
            else => {
                util.sleepMs(100);
                continue;
            },
        };
    }
    // Something else still has it. The old firmware is whole, so go back.
    if (watchdog_fd < 0) restart();
    var timeout: c_int = 30;
    util.ioctl(watchdog_fd, util.ioc(util.ioc_read | util.ioc_write, 'W', 6, @sizeOf(c_int)), @intFromPtr(&timeout)) catch {};
    petWatchdog();
}

fn restart() noreturn {
    linux.sync();
    _ = linux.reboot(.MAGIC1, .MAGIC2, .RESTART, null);
    while (true) util.sleepMs(1000);
}

fn write(fd: posix.fd_t, data: []const u8) !void {
    // The first block, with the header, is erased first and written last, so
    // the bootloader never starts a half-written kernel.
    const block = image.block_size;
    if (!util.mtdEqual(fd, 0, data[0..block])) try util.mtdErase(fd, 0, block);
    try util.mtdWrite(fd, block, data[block..], petWatchdog);
    try util.mtdWrite(fd, 0, data[0..block], petWatchdog);
    if (!util.mtdEqual(fd, 0, data)) return error.VerifyFailed;
}

pub fn main() u8 {
    var storage: [4][]const u8 = undefined;
    var count: usize = 0;
    var iterator = std.process.args();
    while (iterator.next()) |argument| : (count += 1) {
        if (count == storage.len) break;
        storage[count] = argument;
    }
    if (count == 4 and std.mem.eql(u8, storage[1], "receive")) {
        receive(storage[2], storage[3]) catch |err| fail("{s}", .{@errorName(err)});
        return 0;
    }
    const writing = count == 3 and std.mem.eql(u8, storage[1], "write");
    if (!writing and !(count == 3 and std.mem.eql(u8, storage[1], "check"))) {
        util.out("usage: jensen-install check|write IMAGE\n       jensen-install receive PORT IMAGE\n", .{});
        return 2;
    }

    const data = load(storage[2]);
    const info = image.validate(data) catch |err| fail("the image is not valid: {s}", .{@errorName(err)});
    util.out("image: {s}, {d} bytes, CRC-32 {x:0>8}\n", .{ if (info.kind == .own) "Jensen firmware" else "other firmware", data.len, std.hash.Crc32.hash(data) });
    const fd = openTarget();
    util.out("flash now: CRC-32 {x:0>8} of 0x{x} bytes\n", .{ checksum(fd), image.max_foreign_size });
    if (!writing) {
        util.out("OK, nothing was written\n", .{});
        return 0;
    }

    switch (posix.errno(linux.mlockall(.{ .CURRENT = true, .FUTURE = true }))) {
        .SUCCESS => {},
        else => |errno| fail("not enough memory: {s}", .{@tagName(errno)}),
    }
    const pid = posix.fork() catch |err| fail("{s}", .{@errorName(err)});
    if (pid != 0) {
        util.out("writing now, do not switch off; the device restarts by itself\n", .{});
        return 0;
    }
    // Memory locks are not inherited.
    _ = linux.setsid();
    if (posix.errno(linux.mlockall(.{ .CURRENT = true, .FUTURE = true })) != .SUCCESS) linux.exit_group(1);
    util.sleepMs(1000);
    takeOver();
    util.logToKernel();
    // From here on, the image in RAM is the best chance of a working device,
    // so it never gives up while the power is on.
    while (true) {
        if (write(fd, data)) break else |err| util.log("install: {s}, trying again", .{@errorName(err)});
        petWatchdog();
        util.sleepMs(1000);
    }
    util.log("install: written and verified", .{});
    restart();
}

//! Small helpers shared by the jensen programs.

const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;
const linux = std.os.linux;

/// Set by init, so that "dmesg" shows its messages among those of the kernel.
var kernel_log: posix.fd_t = -1;

pub fn logToKernel() void {
    // The kernel drops messages from user space above a certain rate.
    writeFile("/proc/sys/kernel/printk_devkmsg", "on") catch {};
    kernel_log = posix.openZ("/dev/kmsg", .{ .ACCMODE = .WRONLY, .CLOEXEC = true }, 0) catch -1;
}

pub fn log(comptime fmt: []const u8, args: anytype) void {
    var buffer: [1024]u8 = undefined;
    if (kernel_log >= 0) {
        // One write is one message. Level 6 also goes to the console.
        const line = std.fmt.bufPrint(&buffer, "<6>jensen: " ++ fmt ++ "\n", args) catch return;
        if (posix.write(kernel_log, line)) |_| return else |_| {}
    }
    const line = std.fmt.bufPrint(&buffer, "jensen: " ++ fmt ++ "\n", args) catch return;
    std.fs.File.stderr().writeAll(line) catch {};
}

pub fn out(comptime fmt: []const u8, args: anytype) void {
    var buffer: [4096]u8 = undefined;
    const text = std.fmt.bufPrint(&buffer, fmt, args) catch return;
    std.fs.File.stdout().writeAll(text) catch {};
}

/// Builds text in a fixed buffer. Output that does not fit is dropped and
/// `overflow` is set.
pub const Text = struct {
    buffer: []u8,
    len: usize = 0,
    overflow: bool = false,

    pub fn print(self: *Text, comptime fmt: []const u8, args: anytype) void {
        const written = std.fmt.bufPrint(self.buffer[self.len..], fmt, args) catch {
            self.overflow = true;
            return;
        };
        self.len += written.len;
    }

    pub fn add(self: *Text, data: []const u8) void {
        if (self.len + data.len > self.buffer.len) {
            self.overflow = true;
            return;
        }
        @memcpy(self.buffer[self.len..][0..data.len], data);
        self.len += data.len;
    }

    pub fn hex(self: *Text, data: []const u8) void {
        const digits = "0123456789abcdef";
        for (data) |byte| self.add(&.{ digits[byte >> 4], digits[byte & 15] });
    }

    pub fn slice(self: *const Text) []const u8 {
        return self.buffer[0..self.len];
    }
};

/// Writes to an existing file such as a sysfs or procfs entry.
pub fn writeFile(path: []const u8, data: []const u8) !void {
    const file = try std.fs.cwd().openFile(path, .{ .mode = .write_only });
    defer file.close();
    try file.writeAll(data);
}

/// Creates or replaces a file.
pub fn createFile(path: []const u8, data: []const u8, mode: posix.mode_t) !void {
    const file = try std.fs.cwd().createFile(path, .{ .truncate = true, .mode = mode });
    defer file.close();
    try file.writeAll(data);
}

pub fn readFile(path: []const u8, buffer: []u8) ![]u8 {
    const file = try std.fs.cwd().openFile(path, .{});
    defer file.close();
    const length = try file.readAll(buffer);
    return buffer[0..length];
}

pub fn readTrimmed(path: []const u8, buffer: []u8) ![]const u8 {
    return std.mem.trim(u8, try readFile(path, buffer), " \t\r\n");
}

pub fn exists(path: []const u8) bool {
    std.fs.cwd().access(path, .{}) catch return false;
    return true;
}

/// Milliseconds since boot. Not affected by changes to the wall clock.
pub fn nowMs() i64 {
    const ts = posix.clock_gettime(.MONOTONIC) catch return 0;
    return @as(i64, ts.sec) * 1000 + @divTrunc(@as(i64, ts.nsec), 1000000);
}

pub fn sleepMs(ms: u64) void {
    std.Thread.sleep(ms * std.time.ns_per_ms);
}

// Linux ioctl numbers. MIPS uses a different direction encoding.
const mips = builtin.cpu.arch.isMIPS();
pub const ioc_none: u32 = if (mips) 1 else 0;
pub const ioc_read: u32 = 2;
pub const ioc_write: u32 = if (mips) 4 else 1;
pub fn ioc(direction: u32, kind: u8, number: u8, size: u32) u32 {
    const shift: u5 = if (mips) 29 else 30;
    return (direction << shift) | (size << 16) | (@as(u32, kind) << 8) | number;
}

pub fn ioctl(fd: posix.fd_t, request: u32, argument: usize) !void {
    switch (posix.errno(linux.ioctl(fd, request, argument))) {
        .SUCCESS => {},
        .NOTTY, .INVAL => return error.Unsupported,
        .PERM, .ACCES => return error.PermissionDenied,
        .IO => return error.InputOutput,
        else => |errno| return posix.unexpectedErrno(errno),
    }
}

/// Parses "a.b.c.d".
pub fn parseIp4(text: []const u8) ?[4]u8 {
    var result: [4]u8 = undefined;
    var parts = std.mem.splitScalar(u8, text, '.');
    var i: usize = 0;
    while (parts.next()) |part| : (i += 1) {
        if (i == 4) return null;
        result[i] = std.fmt.parseInt(u8, part, 10) catch return null;
    }
    return if (i == 4) result else null;
}

pub fn formatIp4(buffer: []u8, ip: [4]u8) []const u8 {
    return std.fmt.bufPrint(buffer, "{d}.{d}.{d}.{d}", .{ ip[0], ip[1], ip[2], ip[3] }) catch "";
}

/// Netmask "255.255.255.0" to prefix length.
pub fn maskToPrefix(mask: [4]u8) u8 {
    const value = std.mem.readInt(u32, &mask, .big);
    return @intCast(@popCount(value));
}

/// Finds the /dev/mtdN device of a flash partition by its name.
pub fn mtdDevice(name: []const u8, buffer: []u8) ![]const u8 {
    var data: [1024]u8 = undefined;
    const text = try readFile("/proc/mtd", &data);
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        // mtd4: 00390000 00010000 "firmware"
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const quote = std.mem.indexOfScalar(u8, line, '"') orelse continue;
        const label = std.mem.trimRight(u8, line[quote + 1 ..], "\"");
        if (std.mem.eql(u8, label, name)) {
            return std.fmt.bufPrint(buffer, "/dev/{s}", .{line[0..colon]});
        }
    }
    return error.PartitionNotFound;
}

pub const MtdInfo = extern struct {
    type: u8,
    flags: u32,
    size: u32,
    erasesize: u32,
    writesize: u32,
    oobsize: u32,
    padding: u64,
};

const EraseInfo = extern struct { start: u32, length: u32 };

pub fn mtdInfo(fd: posix.fd_t) !MtdInfo {
    var info: MtdInfo = undefined;
    try ioctl(fd, ioc(ioc_read, 'M', 1, @sizeOf(MtdInfo)), @intFromPtr(&info));
    return info;
}

pub fn mtdErase(fd: posix.fd_t, start: u32, length: u32) !void {
    var erase: EraseInfo = .{ .start = start, .length = length };
    try ioctl(fd, ioc(ioc_write, 'M', 2, @sizeOf(EraseInfo)), @intFromPtr(&erase));
}

/// Writes to erased flash and reads it back.
pub fn mtdProgram(fd: posix.fd_t, offset: u32, data: []const u8) !void {
    var written: usize = 0;
    while (written < data.len) {
        written += try posix.pwrite(fd, data[written..], offset + written);
    }
    if (!mtdEqual(fd, offset, data)) return error.VerifyFailed;
}

/// Compares flash contents with `data`.
pub fn mtdEqual(fd: posix.fd_t, offset: u32, data: []const u8) bool {
    var buffer: [4096]u8 = undefined;
    var checked: usize = 0;
    while (checked < data.len) {
        const n = @min(buffer.len, data.len - checked);
        const got = posix.pread(fd, buffer[0..n], offset + checked) catch return false;
        if (got != n or !std.mem.eql(u8, buffer[0..n], data[checked..][0..n])) return false;
        checked += n;
    }
    return true;
}

/// Erases and writes `data` at `offset` of an MTD partition, block by block,
/// and reads it back. Blocks that already hold the data are left alone.
/// `offset` is aligned to the erase size. `tick` is called after each block
/// (the init process pets the watchdog).
pub fn mtdWrite(fd: posix.fd_t, offset: u32, data: []const u8, tick: ?*const fn () void) !void {
    const info = try mtdInfo(fd);
    const block = info.erasesize;
    if (block == 0 or offset % block != 0) return error.Unaligned;
    if (offset + data.len > info.size) return error.TooLarge;
    var done: usize = 0;
    while (done < data.len) {
        const chunk = data[done..][0..@min(block, data.len - done)];
        const position: u32 = offset + @as(u32, @intCast(done));
        if (!mtdEqual(fd, position, chunk)) {
            try mtdErase(fd, position, block);
            try mtdProgram(fd, position, chunk);
        }
        done += chunk.len;
        if (tick) |callback| callback();
    }
}

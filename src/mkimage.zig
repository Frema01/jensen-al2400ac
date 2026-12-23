//! Host tool: builds and checks firmware images.
//!
//!   jensen-mkimage --kernel K --unpacked BYTES --entry ADDR --rootfs R [--name N] -o OUT
//!   jensen-mkimage --kernel K --unpacked BYTES --entry ADDR --ram yes [--name N] -o OUT
//!   jensen-mkimage --check FILE
//!
//! --ram builds an image that the bootloader starts from RAM without writing
//! the flash.

const std = @import("std");
const image = @import("image.zig");

fn fail(comptime fmt: []const u8, args: anytype) u8 {
    var buffer: [256]u8 = undefined;
    const text = std.fmt.bufPrint(&buffer, "jensen-mkimage: " ++ fmt ++ "\n", args) catch return 1;
    std.fs.File.stderr().writeAll(text) catch {};
    return 1;
}

fn print(comptime fmt: []const u8, args: anytype) void {
    var buffer: [256]u8 = undefined;
    const text = std.fmt.bufPrint(&buffer, fmt, args) catch return;
    std.fs.File.stdout().writeAll(text) catch {};
}

pub fn main() !u8 {
    const allocator = std.heap.page_allocator;
    const args = try std.process.argsAlloc(allocator);
    defer std.process.argsFree(allocator, args);

    var kernel: ?[]const u8 = null;
    var rootfs: ?[]const u8 = null;
    var output: ?[]const u8 = null;
    var check: ?[]const u8 = null;
    var name: []const u8 = "Jensen AL2400AC";
    var entry: ?u32 = null;
    var unpacked: ?u32 = null;
    var ram = false;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (i + 1 >= args.len) return fail("missing value for {s}", .{arg});
        const value = args[i + 1];
        i += 1;
        if (std.mem.eql(u8, arg, "--kernel")) {
            kernel = value;
        } else if (std.mem.eql(u8, arg, "--rootfs")) {
            rootfs = value;
        } else if (std.mem.eql(u8, arg, "-o")) {
            output = value;
        } else if (std.mem.eql(u8, arg, "--name")) {
            name = value;
        } else if (std.mem.eql(u8, arg, "--entry")) {
            const digits = if (std.mem.startsWith(u8, value, "0x")) value[2..] else value;
            entry = std.fmt.parseInt(u32, digits, 16) catch return fail("bad entry address {s}", .{value});
        } else if (std.mem.eql(u8, arg, "--unpacked")) {
            unpacked = std.fmt.parseInt(u32, value, 10) catch return fail("bad size {s}", .{value});
        } else if (std.mem.eql(u8, arg, "--ram")) {
            ram = std.mem.eql(u8, value, "yes");
        } else if (std.mem.eql(u8, arg, "--check")) {
            check = value;
        } else return fail("unknown option {s}", .{arg});
    }

    if (check) |path| {
        const data = try std.fs.cwd().readFileAlloc(allocator, path, 16 << 20);
        defer allocator.free(data);
        const info = image.validate(data) catch |err| return fail("{s}: {s}", .{ path, @errorName(err) });
        print("{s}: valid {s} image, {d} bytes, kernel {d} bytes\n", .{ path, @tagName(info.kind), info.size, info.kernel_size });
        return 0;
    }

    const kernel_path = kernel orelse return fail("--kernel is required", .{});
    const output_path = output orelse return fail("-o is required", .{});
    if ((rootfs == null) != ram) return fail("give either --rootfs or --ram yes", .{});
    const kernel_data = try std.fs.cwd().readFileAlloc(allocator, kernel_path, 16 << 20);
    defer allocator.free(kernel_data);
    const rootfs_data: ?[]const u8 = if (rootfs) |path| try std.fs.cwd().readFileAlloc(allocator, path, 16 << 20) else null;
    defer if (rootfs_data) |data| allocator.free(data);

    if (rootfs_data) |data| {
        const kernel_room = image.record_offset - image.csys_len - image.uimage_len;
        const rootfs_room = image.max_size - image.rootfs_offset - image.block_size;
        print("kernel  {d:>8} of {d:>8} bytes ({d} free)\n", .{ kernel_data.len, kernel_room, @as(i64, kernel_room) - @as(i64, @intCast(kernel_data.len)) });
        print("rootfs  {d:>8} of {d:>8} bytes ({d} free)\n", .{ data.len, rootfs_room, @as(i64, rootfs_room) - @as(i64, @intCast(data.len)) });
    }

    const built = image.build(allocator, .{
        .kernel = kernel_data,
        .unpacked = unpacked orelse return fail("--unpacked is required", .{}),
        .rootfs = rootfs_data,
        .entry = entry orelse return fail("--entry is required", .{}),
        .name = name,
        .time = @intCast(@max(0, std.time.timestamp())),
    }) catch |err| return fail("cannot build image: {s}", .{@errorName(err)});
    defer allocator.free(built);
    if (!ram) _ = try image.validate(built);
    try std.fs.cwd().writeFile(.{ .sub_path = output_path, .data = built });
    print("image   {d:>8} of {d:>8} bytes -> {s}\n", .{ built.len, if (ram) image.max_foreign_size else image.max_size, output_path });
    return 0;
}

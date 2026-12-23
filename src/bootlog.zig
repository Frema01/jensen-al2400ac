//! Counts starts that never finished, so a firmware that crashes over and
//! over ends in rescue mode instead of restarting forever.
//!
//! The log is in the upper half of the configuration slot in use. Each start
//! programs the next free word to `started`, and to `finished` when the
//! system has run for a while. Clearing bits needs no erase, so a start costs
//! no flash wear. Saving settings erases the other slot, which then holds a
//! fresh log.

const std = @import("std");
const util = @import("util.zig");
const config = @import("config.zig");

const magic: u32 = 0x474f4c4a; // "JLOG"
const free: u32 = 0xffffffff;
const started: u32 = 0xffff0000;
/// A start that went on in rescue mode with Wi-Fi.
const radio: u32 = 0xff000000;
const finished: u32 = 0;
const offset: u32 = config.slot_size / 2;
const words = config.slot_size / 2 / 4;

const State = struct {
    /// Index of the first free word; `words` when the log is full.
    next: u32,
    /// Starts without an end right before `next`.
    unfinished: u32,
    /// The last of them was in rescue mode with Wi-Fi.
    radio: bool = false,
};

pub const Previous = struct {
    /// Starts in a row that did not finish.
    unfinished: u32 = 0,
    /// The last one was in rescue mode with Wi-Fi, so that may be the reason.
    radio: bool = false,
};

/// Reads the entries of a log. `log[0]` is the magic number.
fn scan(log: *const [words]u32) State {
    var state: State = .{ .next = words, .unfinished = 0 };
    for (log[1..], 1..) |entry, i| {
        if (entry == free) {
            state.next = @intCast(i);
            break;
        }
        state.unfinished = if (entry == finished) 0 else state.unfinished + 1;
        state.radio = entry == radio;
    }
    return state;
}

var buffer: [words]u32 = undefined;

fn read(file: std.fs.File, slot: u32) ?*const [words]u32 {
    const bytes = std.mem.sliceAsBytes(&buffer);
    const got = file.preadAll(bytes, slot * config.slot_size + offset) catch return null;
    if (got != bytes.len) return null;
    if (@import("builtin").cpu.arch.endian() == .big) {
        for (&buffer) |*word| word.* = @byteSwap(word.*);
    }
    return &buffer;
}

fn program(file: std.fs.File, slot: u32, index: u32, value: u32) !void {
    var bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &bytes, value, .little);
    try util.mtdProgram(file.handle, slot * config.slot_size + offset + index * 4, &bytes);
}

/// The slot with the settings in use, or else one that already has a log.
fn findSlot(storage: config.Storage, file: std.fs.File) ?u32 {
    if (storage.activeSlot(file)) |slot| return slot;
    for (0..2) |slot| {
        const log = read(file, @intCast(slot)) orelse continue;
        if (log[0] == magic) return @intCast(slot);
    }
    return null;
}

fn beginOn(storage: config.Storage, file: std.fs.File) !Previous {
    const slot = findSlot(storage, file) orelse blk: {
        // No settings and no log: a new installation. The slots may still
        // hold a piece of the previous firmware.
        try util.mtdErase(file.handle, 0, config.slot_size);
        break :blk 0;
    };
    const log = read(file, slot) orelse return error.ReadFailed;
    if (log[0] == free) {
        try program(file, slot, 0, magic);
    } else if (log[0] != magic) return error.NoLog;
    const state = scan(log);
    if (state.next < words) try program(file, slot, state.next, started);
    return .{ .unfinished = state.unfinished, .radio = state.radio };
}

/// Notes that a start has begun. Returns what happened to the ones before it.
pub fn begin(storage: config.Storage) Previous {
    const file = std.fs.cwd().openFile(storage.device, .{ .mode = .read_write }) catch return .{};
    defer file.close();
    return beginOn(storage, file) catch |err| {
        util.log("start log: {s}", .{@errorName(err)});
        return .{};
    };
}

/// Notes that this start goes on in rescue mode with Wi-Fi.
pub fn markRadio(storage: config.Storage) void {
    const file = std.fs.cwd().openFile(storage.device, .{ .mode = .read_write }) catch return;
    defer file.close();
    const slot = findSlot(storage, file) orelse return;
    const log = read(file, slot) orelse return;
    if (log[0] != magic) return;
    const state = scan(log);
    if (state.unfinished > 0) program(file, slot, state.next - 1, radio) catch |err| {
        util.log("start log: {s}", .{@errorName(err)});
    };
}

/// Notes that this start went well. Returns true when the log is nearly full
/// and the settings should be saved again to get a fresh one.
pub fn finish(storage: config.Storage) bool {
    const file = std.fs.cwd().openFile(storage.device, .{ .mode = .read_write }) catch return false;
    defer file.close();
    const slot = findSlot(storage, file) orelse return false;
    const log = read(file, slot) orelse return false;
    if (log[0] != magic) return false;
    const state = scan(log);
    // More than one word is left open after crashes; the last one is enough.
    if (state.unfinished > 0) program(file, slot, state.next - 1, finished) catch |err| {
        util.log("start log: {s}", .{@errorName(err)});
    };
    return state.next + 16 >= words;
}

test scan {
    var log: [words]u32 = @splat(free);
    log[0] = magic;
    try std.testing.expectEqual(State{ .next = 1, .unfinished = 0 }, scan(&log));
    log[1] = started;
    log[2] = started;
    try std.testing.expectEqual(State{ .next = 3, .unfinished = 2 }, scan(&log));
    log[2] = finished;
    log[3] = started;
    try std.testing.expectEqual(State{ .next = 4, .unfinished = 1 }, scan(&log));
    log[3] = radio;
    try std.testing.expectEqual(State{ .next = 4, .unfinished = 1, .radio = true }, scan(&log));
    log[4] = started;
    try std.testing.expectEqual(State{ .next = 5, .unfinished = 2 }, scan(&log));
    @memset(log[1..], finished);
    try std.testing.expectEqual(State{ .next = words, .unfinished = 0 }, scan(&log));
}

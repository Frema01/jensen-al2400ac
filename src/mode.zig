//! Operating mode: access point, client or repeater.
//!
//! On the device a three-position switch drives GPIO 31 and GPIO 63. The
//! board DTS exposes them as evdev switches 0 (GPIO 31) and 1 (GPIO 63):
//!
//!   GPIO 63 only -> access point   (stock value "0")
//!   GPIO 31 only -> client         (stock value "2")
//!   both         -> repeater       (stock value "6")
//!
//! In QEMU, or to override the switch, the kernel command line can carry
//! jensen.mode=ap|client|repeater.

const std = @import("std");
const util = @import("util.zig");

pub const Mode = enum { ap, client, repeater };

pub fn fromSwitches(gpio31: bool, gpio63: bool) ?Mode {
    if (gpio31 and gpio63) return .repeater;
    if (gpio31) return .client;
    if (gpio63) return .ap;
    return null;
}

/// Looks up "name=value" in a kernel command line.
pub fn cmdlineValue(cmdline: []const u8, name: []const u8) ?[]const u8 {
    var words = std.mem.tokenizeAny(u8, cmdline, " \n");
    while (words.next()) |word| {
        if (word.len > name.len and std.mem.startsWith(u8, word, name) and word[name.len] == '=') {
            return word[name.len + 1 ..];
        }
    }
    return null;
}

pub fn fromCmdline(cmdline: []const u8) ?Mode {
    const value = cmdlineValue(cmdline, "jensen.mode") orelse return null;
    return std.meta.stringToEnum(Mode, value);
}

// evdev

pub const InputEvent = extern struct {
    sec: usize,
    usec: usize,
    type: u16,
    code: u16,
    value: i32,
};

pub const EV_SYN = 0;
pub const EV_KEY = 1;
pub const EV_SW = 5;
pub const KEY_RESTART = 0x198;

/// Reads the current switch bits of an evdev device.
pub fn readSwitches(fd: std.posix.fd_t) !u32 {
    var bits: [4]u8 = @splat(0);
    try util.ioctl(fd, util.ioc(util.ioc_read, 'E', 0x1b, bits.len), @intFromPtr(&bits));
    return std.mem.readInt(u32, &bits, .little);
}

/// True while a key of an evdev device is down.
pub fn keyHeld(fd: std.posix.fd_t, key: u16) !bool {
    var bits: [96]u8 = @splat(0);
    try util.ioctl(fd, util.ioc(util.ioc_read, 'E', 0x18, bits.len), @intFromPtr(&bits));
    return bits[key / 8] >> @intCast(key % 8) & 1 != 0;
}

pub fn fromSwitchBits(bits: u32) ?Mode {
    return fromSwitches(bits & 1 != 0, bits & 2 != 0);
}

test "switch positions" {
    try std.testing.expectEqual(Mode.ap, fromSwitches(false, true).?);
    try std.testing.expectEqual(Mode.client, fromSwitches(true, false).?);
    try std.testing.expectEqual(Mode.repeater, fromSwitches(true, true).?);
    try std.testing.expectEqual(@as(?Mode, null), fromSwitches(false, false));
    try std.testing.expectEqual(Mode.client, fromCmdline("console=ttyS0 jensen.mode=client quiet").?);
    try std.testing.expectEqual(@as(?Mode, null), fromCmdline("jensen.mode=x"));
}

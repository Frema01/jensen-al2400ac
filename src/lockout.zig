//! Limits how often one can guess a password: after five wrong ones there is a
//! pause, and it doubles with every wrong one after that.

const std = @import("std");

const free_attempts = 5;
const first_pause = 30 * 1000;

pub const Lockout = struct {
    failures: u32 = 0,
    until: i64 = 0,

    pub fn locked(self: *const Lockout, now: i64) bool {
        return now < self.until;
    }

    /// Notes a wrong password. Returns the pause in seconds, if there is one.
    pub fn failed(self: *Lockout, now: i64) ?u32 {
        self.failures +|= 1;
        if (self.failures < free_attempts) return null;
        const pause = @as(u32, first_pause) << @intCast(@min(self.failures - free_attempts, 5));
        self.until = now + pause;
        return pause / 1000;
    }

    pub fn succeeded(self: *Lockout) void {
        self.* = .{};
    }
};

test "pauses get longer" {
    var lockout: Lockout = .{};
    for (0..4) |_| try std.testing.expectEqual(@as(?u32, null), lockout.failed(1000));
    try std.testing.expect(!lockout.locked(1000));
    try std.testing.expectEqual(@as(?u32, 30), lockout.failed(1000));
    try std.testing.expect(lockout.locked(30999));
    try std.testing.expect(!lockout.locked(31000));
    try std.testing.expectEqual(@as(?u32, 60), lockout.failed(31000));
    for (0..100) |_| _ = lockout.failed(31000);
    try std.testing.expectEqual(@as(?u32, 960), lockout.failed(31000));
    lockout.succeeded();
    try std.testing.expect(!lockout.locked(31000));
    try std.testing.expectEqual(@as(?u32, null), lockout.failed(31000));
}

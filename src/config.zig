//! Settings and their storage in two 64 KiB flash slots.
//!
//! Each slot holds "JCFG", a sequence number, the payload length, a CRC-32
//! and "key=value" lines. Saving writes the older slot, so a power cut while
//! saving leaves the previous settings intact. The upper half of a slot is
//! the start log (bootlog.zig).

const std = @import("std");
const util = @import("util.zig");
const sha256 = @import("sha256.zig");
const ssh = @import("ssh.zig");

pub const Key = enum {
    admin_hash,
    hostname,
    wifi_ssid,
    wifi_key,
    wifi_2g,
    wifi_5g,
    channel_2g,
    channel_5g,
    country,
    wps,
    uplink_ssid,
    uplink_key,
    uplink_band,
    /// In repeater mode: the name and password of the router for our own Wi-Fi.
    wifi_same,
    /// Public keys that may log in with SSH.
    ssh_key,
    ssh_key_2,
    ssh_key_3,
    ssh_key_4,
    /// Whether the admin password works for SSH too.
    ssh_password,
    /// The SSH host key, in hex.
    ssh_host_key,
};

const key_count = @typeInfo(Key).@"enum".fields.len;
pub const max_value = 128;
pub const ssh_keys = [_]Key{ .ssh_key, .ssh_key_2, .ssh_key_3, .ssh_key_4 };

pub const Config = struct {
    values: [key_count][max_value]u8 = undefined,
    lengths: [key_count]u8 = @splat(0),

    pub fn defaults() Config {
        var config: Config = .{};
        const pairs = .{
            .{ Key.hostname, "jensen" },
            .{ Key.wifi_2g, "on" },
            .{ Key.wifi_5g, "on" },
            .{ Key.channel_2g, "6" },
            .{ Key.channel_5g, "36" },
            .{ Key.country, "NO" },
            .{ Key.wps, "on" },
            .{ Key.uplink_band, "5g" },
            .{ Key.wifi_same, "off" },
            .{ Key.ssh_password, "off" },
        };
        inline for (pairs) |pair| config.put(pair[0], pair[1]);
        return config;
    }

    pub fn get(self: *const Config, key: Key) []const u8 {
        const i = @intFromEnum(key);
        return self.values[i][0..self.lengths[i]];
    }

    pub fn isOn(self: *const Config, key: Key) bool {
        return std.mem.eql(u8, self.get(key), "on");
    }

    fn put(self: *Config, key: Key, value: []const u8) void {
        const i = @intFromEnum(key);
        @memcpy(self.values[i][0..value.len], value);
        self.lengths[i] = @intCast(value.len);
    }

    /// Validates and stores one setting.
    pub fn set(self: *Config, key: Key, value: []const u8) error{InvalidValue}!void {
        if (!valid(key, value)) return error.InvalidValue;
        self.put(key, value);
    }

    pub fn serialize(self: *const Config, buffer: []u8) []const u8 {
        var length: usize = 0;
        inline for (@typeInfo(Key).@"enum".fields) |field| {
            const key: Key = @enumFromInt(field.value);
            const value = self.get(key);
            if (value.len > 0) {
                const line = std.fmt.bufPrint(buffer[length..], "{s}={s}\n", .{ field.name, value }) catch return buffer[0..length];
                length += line.len;
            }
        }
        return buffer[0..length];
    }

    /// Reads "key=value" lines over the defaults. Unknown keys and invalid
    /// values are skipped.
    pub fn parse(text: []const u8) Config {
        var config = defaults();
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| {
            const equals = std.mem.indexOfScalar(u8, line, '=') orelse continue;
            const key = std.meta.stringToEnum(Key, line[0..equals]) orelse continue;
            config.set(key, line[equals + 1 ..]) catch {};
        }
        return config;
    }
};

fn printable(value: []const u8, min: usize, max: usize) bool {
    if (value.len < min or value.len > max) return false;
    for (value) |c| if (c < 0x20 or c == 0x7f) return false;
    return true;
}

fn oneOf(value: []const u8, comptime options: []const []const u8) bool {
    inline for (options) |option| if (std.mem.eql(u8, value, option)) return true;
    return false;
}

pub fn validPsk(value: []const u8) bool {
    if (value.len == 64) {
        for (value) |c| if (!std.ascii.isHex(c)) return false;
        return true;
    }
    if (value.len < 8 or value.len > 63) return false;
    for (value) |c| if (c < 0x20 or c > 0x7e) return false;
    return true;
}

pub fn valid(key: Key, value: []const u8) bool {
    return switch (key) {
        .admin_hash => std.mem.startsWith(u8, value, "pbkdf2-sha256$") and printable(value, 1, max_value),
        .hostname => blk: {
            if (value.len < 1 or value.len > 32) break :blk false;
            for (value) |c| if (!std.ascii.isAlphanumeric(c) and c != '-') break :blk false;
            break :blk true;
        },
        .wifi_ssid, .uplink_ssid => printable(value, 0, 32),
        .wifi_key => value.len == 0 or validPsk(value),
        // An empty uplink key means an open upstream network.
        .uplink_key => value.len == 0 or validPsk(value),
        .wifi_2g, .wifi_5g, .wps, .wifi_same, .ssh_password => oneOf(value, &.{ "on", "off" }),
        .channel_2g => oneOf(value, &.{ "1", "2", "3", "4", "5", "6", "7", "8", "9", "10", "11", "12", "13" }),
        // UNII-1 only: no radar detection needed.
        .channel_5g => oneOf(value, &.{ "36", "40", "44", "48" }),
        .country => value.len == 2 and std.ascii.isUpper(value[0]) and std.ascii.isUpper(value[1]),
        .uplink_band => oneOf(value, &.{ "2g", "5g" }),
        .ssh_key, .ssh_key_2, .ssh_key_3, .ssh_key_4 => value.len == 0 or (value.len <= max_value and ssh.validPublicKey(value)),
        .ssh_host_key => blk: {
            if (value.len != ssh.key_hex_len) break :blk false;
            for (value) |c| if (!std.ascii.isHex(c)) break :blk false;
            break :blk true;
        },
    };
}

// Flash storage

pub const slot_size: u32 = 0x10000;
const header_len = 16;
pub const max_payload = 4096;

pub const Storage = struct {
    device: []const u8,

    fn readSlot(file: std.fs.File, slot: u32, payload: []u8) ?struct { sequence: u32, text: []const u8 } {
        var header: [header_len]u8 = undefined;
        const got = file.preadAll(&header, slot * slot_size) catch return null;
        if (got != header_len or !std.mem.eql(u8, header[0..4], "JCFG")) return null;
        const sequence = std.mem.readInt(u32, header[4..8], .little);
        const length = std.mem.readInt(u32, header[8..12], .little);
        const crc = std.mem.readInt(u32, header[12..16], .little);
        if (length > max_payload or length > payload.len) return null;
        const n = file.preadAll(payload[0..length], slot * slot_size + header_len) catch return null;
        if (n != length or std.hash.Crc32.hash(payload[0..length]) != crc) return null;
        return .{ .sequence = sequence, .text = payload[0..length] };
    }

    const Newest = struct { slot: u32, sequence: u32 };

    fn newest(self: Storage, file: std.fs.File, payloads: *[2][max_payload]u8) ?Newest {
        _ = self;
        var best: ?Newest = null;
        for (0..2) |i| {
            const slot: u32 = @intCast(i);
            if (readSlot(file, slot, &payloads[i])) |found| {
                if (best == null or found.sequence -% best.?.sequence < 0x80000000) {
                    best = .{ .slot = slot, .sequence = found.sequence };
                }
            }
        }
        return best;
    }

    /// The slot that holds the newest valid settings.
    pub fn activeSlot(self: Storage, file: std.fs.File) ?u32 {
        var payloads: [2][max_payload]u8 = undefined;
        const best = self.newest(file, &payloads) orelse return null;
        return best.slot;
    }

    /// Loads the newest valid settings, or the defaults.
    pub fn load(self: Storage) Config {
        const file = std.fs.cwd().openFile(self.device, .{}) catch return Config.defaults();
        defer file.close();
        var payloads: [2][max_payload]u8 = undefined;
        const best = self.newest(file, &payloads) orelse return Config.defaults();
        const found = readSlot(file, best.slot, &payloads[best.slot]).?;
        return Config.parse(found.text);
    }

    pub fn save(self: Storage, config: *const Config) !void {
        const file = try std.fs.cwd().openFile(self.device, .{ .mode = .read_write });
        defer file.close();
        var payloads: [2][max_payload]u8 = undefined;
        var slot: u32 = 0;
        var sequence: u32 = 1;
        if (self.newest(file, &payloads)) |best| {
            slot = 1 - best.slot;
            sequence = best.sequence +% 1;
        }
        var block: [header_len + max_payload]u8 = undefined;
        const text = config.serialize(block[header_len..]);
        @memcpy(block[0..4], "JCFG");
        std.mem.writeInt(u32, block[4..8], sequence, .little);
        std.mem.writeInt(u32, block[8..12], @intCast(text.len), .little);
        std.mem.writeInt(u32, block[12..16], std.hash.Crc32.hash(text), .little);
        // The whole slot, so that its start log is empty as well.
        try util.mtdErase(file.handle, slot * slot_size, slot_size);
        try util.mtdProgram(file.handle, slot * slot_size, block[0 .. header_len + text.len]);
    }

    /// Erases both slots (factory reset).
    pub fn wipe(self: Storage) !void {
        const file = try std.fs.cwd().openFile(self.device, .{ .mode = .read_write });
        defer file.close();
        const info = try util.mtdInfo(file.handle);
        try util.mtdErase(file.handle, 0, @min(info.size, 2 * slot_size));
    }
};

// Admin password hashing: PBKDF2-HMAC-SHA256.

const hash_rounds = 10000;

pub fn hashPassword(password: []const u8, buffer: []u8) ![]const u8 {
    var salt: [16]u8 = undefined;
    std.crypto.random.bytes(&salt);
    const derived = try sha256.pbkdf2(password, &salt, hash_rounds);
    return std.fmt.bufPrint(buffer, "pbkdf2-sha256${d}${s}${s}", .{
        hash_rounds,
        &std.fmt.bytesToHex(salt, .lower),
        &std.fmt.bytesToHex(derived, .lower),
    });
}

pub fn checkPassword(password: []const u8, stored: []const u8) bool {
    var parts = std.mem.splitScalar(u8, stored, '$');
    if (!std.mem.eql(u8, parts.next() orelse return false, "pbkdf2-sha256")) return false;
    const rounds = std.fmt.parseInt(u32, parts.next() orelse return false, 10) catch return false;
    if (rounds < 1000 or rounds > 1000000) return false;
    var salt: [16]u8 = undefined;
    var expected: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&salt, parts.next() orelse return false) catch return false;
    _ = std.fmt.hexToBytes(&expected, parts.next() orelse return false) catch return false;
    const derived = sha256.pbkdf2(password, &salt, rounds) catch return false;
    return std.crypto.timing_safe.eql([32]u8, derived, expected);
}

test "parse and serialize" {
    var config = Config.parse("wifi_ssid=Home\nwifi_key=secret-1\nchannel_5g=52\nbogus=1\n");
    try std.testing.expectEqualStrings("Home", config.get(.wifi_ssid));
    try std.testing.expectEqualStrings("36", config.get(.channel_5g));
    try std.testing.expectError(error.InvalidValue, config.set(.wifi_key, "short"));
    var buffer: [1024]u8 = undefined;
    const text = config.serialize(&buffer);
    const again = Config.parse(text);
    try std.testing.expectEqualStrings("secret-1", again.get(.wifi_key));
}

test "all settings at their longest fit" {
    var config = Config.defaults();
    for (&config.values, &config.lengths) |*value, *length| {
        @memset(value, 'x');
        length.* = max_value;
    }
    var buffer: [max_payload]u8 = undefined;
    const text = config.serialize(&buffer);
    try std.testing.expectEqual(key_count, std.mem.count(u8, text, "\n"));
}

test "password hash" {
    var buffer: [160]u8 = undefined;
    const stored = try hashPassword("korrekt hest", &buffer);
    try std.testing.expect(checkPassword("korrekt hest", stored));
    try std.testing.expect(!checkPassword("wrong", stored));
}

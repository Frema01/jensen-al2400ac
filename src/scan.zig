//! Wi-Fi networks nearby: reads what the radios have heard, keeps the
//! strongest of each name and band, and tells which ones can be joined.

const std = @import("std");
const util = @import("util.zig");
const net = @import("net.zig");

const Band = net.Band;

pub const Security = enum {
    open,
    /// WPA or WPA2 with a password. The only kind of password that is used.
    wpa,
    wpa3,
    enterprise,
    wep,

    pub fn usable(self: Security) bool {
        return self == .open or self == .wpa;
    }
};

pub const Network = struct {
    ssid_buffer: [32]u8 = undefined,
    ssid_len: u8 = 0,
    band: Band,
    /// dBm
    signal: i32,
    security: Security,

    pub fn ssid(self: *const Network) []const u8 {
        return self.ssid_buffer[0..self.ssid_len];
    }
};

/// What one beacon or probe response says.
pub const Heard = struct {
    freq: u32 = 0,
    signal: i32 = -100,
    privacy: bool = false,
    elements: []const u8 = "",
};

pub const List = struct {
    networks: [24]Network = undefined,
    count: usize = 0,

    pub fn add(self: *List, heard: Heard) void {
        const channel = net.freqToChannel(heard.freq) orelse return;
        const found = parse(heard) orelse return;
        var network: Network = .{
            .band = if (channel <= 14) .@"2g" else .@"5g",
            .signal = heard.signal,
            .security = found.security,
            .ssid_len = @intCast(found.ssid.len),
        };
        @memcpy(network.ssid_buffer[0..found.ssid.len], found.ssid);

        for (self.networks[0..self.count]) |*old| {
            if (old.band != network.band or !std.mem.eql(u8, old.ssid(), network.ssid())) continue;
            // The same network from several access points.
            const better = if (old.security.usable() == network.security.usable()) network.signal > old.signal else network.security.usable();
            if (better) old.* = network;
            return;
        }
        if (self.count < self.networks.len) {
            self.networks[self.count] = network;
            self.count += 1;
            return;
        }
        var weakest = &self.networks[0];
        for (&self.networks) |*old| {
            if (old.signal < weakest.signal) weakest = old;
        }
        if (network.signal > weakest.signal) weakest.* = network;
    }

    pub fn sort(self: *List) void {
        std.mem.sort(Network, self.networks[0..self.count], {}, struct {
            fn stronger(_: void, a: Network, b: Network) bool {
                return a.signal > b.signal;
            }
        }.stronger);
    }

    /// One line for each network: "net=BAND SECURITY SSID-IN-HEX SIGNAL".
    pub fn write(self: *const List, text: *util.Text) void {
        for (self.networks[0..self.count]) |*network| {
            text.print("net={s} {s} ", .{ @tagName(network.band), @tagName(network.security) });
            text.hex(network.ssid());
            text.print(" {d}\n", .{network.signal});
        }
    }
};

const Parsed = struct { ssid: []const u8, security: Security };

/// Reads the information elements. Null for a network that hides its name, or
/// has one that cannot be stored as a setting.
fn parse(heard: Heard) ?Parsed {
    var ssid: []const u8 = "";
    var rsn: ?Security = null;
    var wpa = false;
    var rest = heard.elements;
    while (rest.len >= 2 and rest.len >= 2 + @as(usize, rest[1])) {
        const id = rest[0];
        const data = rest[2..][0..rest[1]];
        rest = rest[2 + data.len ..];
        switch (id) {
            0 => if (ssid.len == 0) {
                ssid = data;
            },
            48 => rsn = rsnSecurity(data),
            221 => if (std.mem.startsWith(u8, data, "\x00\x50\xf2\x01")) {
                wpa = true;
            },
            else => {},
        }
    }
    if (ssid.len == 0 or ssid.len > 32) return null;
    for (ssid) |c| if (c < 0x20 or c == 0x7f) return null;
    const security: Security = rsn orelse if (wpa) .wpa else if (heard.privacy) .wep else .open;
    return .{ .ssid = ssid, .security = if (security != .wpa and wpa) .wpa else security };
}

/// The RSN element: version, group cipher, pairwise ciphers, key management
/// and capabilities.
fn rsnSecurity(data: []const u8) Security {
    var at: usize = 2 + 4;
    const ciphers = readCount(data, at) orelse return .wpa;
    at += 2 + 4 * ciphers;
    const count = readCount(data, at) orelse return .wpa;
    at += 2;
    var password = false;
    var enterprise = false;
    for (0..count) |_| {
        if (at + 4 > data.len) break;
        const suite = data[at..][0..4];
        at += 4;
        if (!std.mem.eql(u8, suite[0..3], "\x00\x0f\xac")) continue;
        switch (suite[3]) {
            2 => password = true,
            1, 3, 5, 11, 12, 13 => enterprise = true,
            else => {},
        }
    }
    // Networks that demand protected management frames are for WPA3 devices.
    const frames_required = at + 2 <= data.len and data[at] & 0x40 != 0;
    if (password and !frames_required) return .wpa;
    return if (enterprise) .enterprise else .wpa3;
}

fn readCount(data: []const u8, at: usize) ?usize {
    if (at + 2 > data.len) return null;
    return std.mem.readInt(u16, data[at..][0..2], .little);
}

const test_ssid = "\x00\x04Home";
const test_rates = "\x01\x04\x82\x84\x8b\x96";
fn testRsn(comptime key_management: u8, comptime capabilities: u8) []const u8 {
    return "\x30\x14\x01\x00\x00\x0f\xac\x04\x01\x00\x00\x0f\xac\x04\x01\x00\x00\x0f\xac" ++ [_]u8{ key_management, capabilities, 0 };
}

test "security of a network" {
    const cases = .{
        .{ test_ssid ++ test_rates, false, Security.open },
        .{ test_ssid ++ test_rates, true, Security.wep },
        .{ test_ssid ++ comptime testRsn(2, 0), true, Security.wpa },
        .{ test_ssid ++ comptime testRsn(2, 0x80), true, Security.wpa },
        .{ test_ssid ++ comptime testRsn(2, 0xc0), true, Security.wpa3 },
        .{ test_ssid ++ comptime testRsn(8, 0xc0), true, Security.wpa3 },
        .{ test_ssid ++ comptime testRsn(1, 0), true, Security.enterprise },
        .{ test_ssid ++ "\xdd\x06\x00\x50\xf2\x01\x01\x00", true, Security.wpa },
        // A WPA2 and WPA3 network lists both kinds.
        .{ test_ssid ++ "\x30\x18\x01\x00\x00\x0f\xac\x04\x01\x00\x00\x0f\xac\x04\x02\x00\x00\x0f\xac\x08\x00\x0f\xac\x02\x80\x00", true, Security.wpa },
        // Cut short.
        .{ test_ssid ++ "\x30\x02\x01\x00", true, Security.wpa },
    };
    inline for (cases) |case| {
        const found = parse(.{ .elements = case[0], .privacy = case[1] }).?;
        try std.testing.expectEqualStrings("Home", found.ssid);
        try std.testing.expectEqual(case[2], found.security);
    }
}

test "networks without a usable name are left out" {
    var list: List = .{};
    for ([_][]const u8{ "", "\x00\x00", "\x00\x03\x00\x00\x00", "\x00\x05Home", "\x00\x03a\nb" }) |elements| {
        list.add(.{ .freq = 2437, .elements = elements });
    }
    list.add(.{ .freq = 60480, .elements = test_ssid });
    try std.testing.expectEqual(@as(usize, 0), list.count);
}

test "the strongest of each name and band is kept" {
    var list: List = .{};
    list.add(.{ .freq = 2437, .signal = -70, .elements = test_ssid });
    list.add(.{ .freq = 2412, .signal = -50, .elements = test_ssid });
    list.add(.{ .freq = 5180, .signal = -40, .elements = test_ssid });
    list.add(.{ .freq = 2462, .signal = -80, .elements = "\x00\x03\xc3\x86!" });
    list.sort();
    var buffer: [512]u8 = undefined;
    var text: util.Text = .{ .buffer = &buffer };
    list.write(&text);
    try std.testing.expectEqualStrings("net=5g open 486f6d65 -40\nnet=2g open 486f6d65 -50\nnet=2g open c38621 -80\n", text.slice());

    // A full list drops the weakest.
    for (0..40) |i| {
        var elements = "\x00\x02xx".*;
        elements[2] = 'A' + @as(u8, @intCast(i / 26));
        elements[3] = 'A' + @as(u8, @intCast(i % 26));
        list.add(.{ .freq = 2437, .signal = -60 - @as(i32, @intCast(i)), .elements = &elements });
    }
    list.sort();
    try std.testing.expectEqual(list.networks.len, list.count);
    try std.testing.expectEqual(@as(i32, -40), list.networks[0].signal);
    try std.testing.expect(list.networks[list.count - 1].signal > -85);
}

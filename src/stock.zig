//! The Wi-Fi name and password of the stock firmware.
//!
//! The stock firmware keeps its settings in the "cimage" partition, which this
//! firmware never writes. A new installation takes over the network from there,
//! so phones and computers find it again without a cable. After a factory reset
//! by the stock firmware these are the values printed on the device.
//!
//! The block starts with "DS", a two-digit version and the length of the data
//! (16 bits, little endian). The bytes of the data add up to zero. The offsets
//! come from the table in the stock "flash" program.

const std = @import("std");
const util = @import("util.zig");
const config = @import("config.zig");

const block_offset = 0x10000;
const header_len = 6;
const ssid_offset = 0;
const ssid_size = 33;
const security_offset = 0x51b;
const security_wpa_psk = 2;
const key_offset = 0x5c5;
const key_size = 65;
const max_block = 0x8000;

pub const Network = struct { ssid: []const u8, key: []const u8 };

fn text(field: []const u8) ?[]const u8 {
    const end = std.mem.indexOfScalar(u8, field, 0) orelse return null;
    return field[0..end];
}

/// Finds the 2.4 GHz network in a settings block. Returns null unless
/// everything about it is as expected.
pub fn parse(block: []const u8) ?Network {
    if (block.len < header_len or !std.mem.eql(u8, block[0..2], "DS")) return null;
    const length = std.mem.readInt(u16, block[4..6], .little);
    if (length < key_offset + key_size or header_len + @as(usize, length) > block.len) return null;
    const data = block[header_len..][0..length];
    var sum: u8 = 0;
    for (data) |byte| sum +%= byte;
    if (sum != 0) return null;
    if (data[security_offset] != security_wpa_psk) return null;
    const ssid = text(data[ssid_offset..][0..ssid_size]) orelse return null;
    const key = text(data[key_offset..][0..key_size]) orelse return null;
    if (ssid.len == 0 or !config.valid(.wifi_ssid, ssid) or !config.validPsk(key)) return null;
    return .{ .ssid = ssid, .key = key };
}

var buffer: [max_block]u8 = undefined;

/// Reads the network from the flash. The result is valid until the next call.
pub fn load() ?Network {
    var path: [32]u8 = undefined;
    const device = util.mtdDevice("cimage", &path) catch return null;
    const file = std.fs.cwd().openFile(device, .{}) catch return null;
    defer file.close();
    const n = file.preadAll(&buffer, block_offset) catch return null;
    return parse(buffer[0..n]);
}

test parse {
    var block: [max_block]u8 = @splat(0);
    @memcpy(block[0..4], "DS03");
    std.mem.writeInt(u16, block[4..6], max_block - header_len, .little);
    const data = block[header_len..];
    @memcpy(data[ssid_offset..][0..13], "AirLink00AB12");
    data[security_offset] = security_wpa_psk;
    @memcpy(data[key_offset..][0..8], "label-01");
    try std.testing.expect(parse(&block) == null);
    var sum: u8 = 0;
    for (data) |byte| sum +%= byte;
    data[data.len - 1] = 0 -% sum;
    const found = parse(&block).?;
    try std.testing.expectEqualStrings("AirLink00AB12", found.ssid);
    try std.testing.expectEqualStrings("label-01", found.key);
    // A network without a password is not taken over.
    data[security_offset] = 0;
    data[data.len - 1] +%= security_wpa_psk;
    try std.testing.expect(parse(&block) == null);
    try std.testing.expect(parse(block[0..100]) == null);
    const erased: [max_block]u8 = @splat(0xff);
    try std.testing.expect(parse(&erased) == null);
}

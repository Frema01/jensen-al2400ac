//! Files for Dropbear, the SSH server: its host key and the list of keys that
//! may log in. Dropbear makes the host key at the first start, and it is kept
//! in the settings. Login with the admin password is off until it is turned on;
//! init checks it (board/dropbear).

const std = @import("std");
const util = @import("util.zig");

/// Server and key generator in one. It takes the role from its own file name if
/// that is one of the two, and otherwise from the first argument.
pub const program = "/usr/sbin/dropbearmulti";
pub const directory = "/run/ssh";
pub const host_key_path = directory ++ "/host_key";
/// A key that was built into the firmware (SSH_KEY in the Makefile).
pub const built_in_path = "/etc/ssh-key";
const authorized_keys = directory ++ "/authorized_keys";

const name = "ssh-ed25519";
/// Length of a key without its comment.
pub const key_len_text = name.len + 1 + base64_len;
/// Every Ed25519 public key starts like this: the name and length fields.
const prefix = name ++ " AAAAC3NzaC1lZDI1NTE5AAAAI";
const base64_len = 68;

/// An Ed25519 public key as in id_ed25519.pub, with or without a comment.
pub fn validPublicKey(line: []const u8) bool {
    if (!std.mem.startsWith(u8, line, prefix)) return false;
    const end = key_len_text;
    if (line.len < end) return false;
    for (line[name.len + 1 .. end]) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '+' and c != '/') return false;
    }
    if (line.len > end and line[end] != ' ') return false;
    for (line[end..]) |c| if (c < 0x20 or c == 0x7f) return false;
    return true;
}

/// Dropbear's key file: the name and the 64 bytes of the key, each with its
/// length in front.
const file_header = "\x00\x00\x00\x0b" ++ name ++ "\x00\x00\x00\x40";
const key_len = 64;
pub const key_hex_len = 2 * key_len;

pub fn writeHostKey(hex: []const u8) !void {
    var file: [file_header.len + key_len]u8 = undefined;
    @memcpy(file[0..file_header.len], file_header);
    if ((try std.fmt.hexToBytes(file[file_header.len..], hex)).len != key_len) return error.BadKey;
    try util.createFile(host_key_path, &file, 0o600);
}

/// Reads a host key that Dropbear has made.
pub fn readHostKey(out: *[key_hex_len]u8) !void {
    var file: [256]u8 = undefined;
    const data = try util.readFile(host_key_path, &file);
    out.* = try fileToHex(data);
}

fn fileToHex(data: []const u8) ![key_hex_len]u8 {
    if (data.len != file_header.len + key_len or !std.mem.startsWith(u8, data, file_header)) return error.BadKey;
    return std.fmt.bytesToHex(data[file_header.len..][0..key_len].*, .lower);
}

/// Writes the keys that may log in. Returns false when there are none.
pub fn writeAuthorizedKeys(from_settings: []const []const u8) !bool {
    var buffer: [2048]u8 = undefined;
    var text: util.Text = .{ .buffer = &buffer };
    var file: [512]u8 = undefined;
    const built_in = util.readTrimmed(built_in_path, &file) catch "";
    if (validPublicKey(built_in)) text.print("{s}\n", .{built_in});
    for (from_settings) |line| {
        if (validPublicKey(line)) text.print("{s}\n", .{line});
    }
    try util.createFile(authorized_keys, text.slice(), 0o600);
    return text.slice().len > 0;
}

test "keys" {
    // RFC 8032, test 1.
    const line = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAINdamAGCsQq31Uv+08lkBzoO4XLz2qYjJa8CGmj3B1Ea";
    try std.testing.expect(validPublicKey(line));
    try std.testing.expect(validPublicKey(line ++ " test@example"));
    try std.testing.expect(!validPublicKey(line[0 .. line.len - 1]));
    try std.testing.expect(!validPublicKey("ssh-rsa AAAAB3NzaC1yc2E"));
    try std.testing.expect(!validPublicKey("command=\"x\" " ++ line));
    const file = file_header ++ "k" ** key_len;
    try std.testing.expectEqualStrings("6b" ** key_len, &(try fileToHex(file)));
    try std.testing.expectError(error.BadKey, fileToHex(file[1..]));
}

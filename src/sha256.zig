//! PBKDF2-HMAC-SHA256 for the admin password. The SHA-256 of Zig's standard
//! library is more than a hundred times slower than this one when built for
//! MIPS (measured in QEMU), which made a login take many seconds.

const std = @import("std");

const Digest = [8]u32;

/// Fractional parts of the cube roots of the first 64 primes (FIPS 180-4).
const round_constants: [64]u32 = blk: {
    @setEvalBranchQuota(100000);
    var constants: [64]u32 = undefined;
    var count: usize = 0;
    var n: u128 = 2;
    while (count < constants.len) : (n += 1) {
        var divisor: u128 = 2;
        while (divisor * divisor <= n and n % divisor != 0) divisor += 1;
        if (divisor * divisor <= n) continue;
        // The integer part of cbrt(n) * 2^32, by bisection.
        var low: u128 = 0;
        var high: u128 = 8 << 32;
        while (high - low > 1) {
            const middle = (low + high) / 2;
            if (middle * middle * middle <= n << 96) low = middle else high = middle;
        }
        constants[count] = @truncate(low);
        count += 1;
    }
    break :blk constants;
};

const initial: Digest = .{
    0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
    0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19,
};

inline fn rotr(x: u32, comptime n: u5) u32 {
    return (x >> n) | (x << (32 - @as(u6, n)));
}

/// One block of SHA-256. The words are already in the CPU's byte order.
noinline fn compress(state: Digest, block: *const [16]u32) Digest {
    var w: [64]u32 = undefined;
    w[0..16].* = block.*;
    for (16..64) |i| {
        const x = w[i - 15];
        const y = w[i - 2];
        w[i] = w[i - 16] +% w[i - 7] +%
            (rotr(x, 7) ^ rotr(x, 18) ^ (x >> 3)) +%
            (rotr(y, 17) ^ rotr(y, 19) ^ (y >> 10));
    }
    var a, var b, var c, var d, var e, var f, var g, var h = state;
    for (&w, &round_constants) |word, constant| {
        const t1 = h +% (rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25)) +% (g ^ (e & (f ^ g))) +% constant +% word;
        const t2 = (rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22)) +% ((a & b) | (c & (a | b)));
        h = g;
        g = f;
        f = e;
        e = d +% t1;
        d = c;
        c = b;
        b = a;
        a = t1 +% t2;
    }
    const last: Digest = .{ a, b, c, d, e, f, g, h };
    var result = state;
    for (&result, last) |*word, value| word.* +%= value;
    return result;
}

/// The last block of a message whose first block was an HMAC pad.
fn lastBlock(words: []const u32) [16]u32 {
    var block: [16]u32 = @splat(0);
    @memcpy(block[0..words.len], words);
    block[words.len] = 0x80000000;
    block[15] = @intCast((64 + 4 * words.len) * 8);
    return block;
}

const Hmac = struct {
    inner: Digest,
    outer: Digest,

    fn init(key: []const u8) Hmac {
        var padded: [64]u8 = @splat(0);
        @memcpy(padded[0..key.len], key);
        var inner: [16]u32 = undefined;
        var outer: [16]u32 = undefined;
        for (&inner, &outer, 0..) |*i, *o, n| {
            const word = std.mem.readInt(u32, padded[4 * n ..][0..4], .big);
            i.* = word ^ 0x36363636;
            o.* = word ^ 0x5c5c5c5c;
        }
        return .{ .inner = compress(initial, &inner), .outer = compress(initial, &outer) };
    }

    fn hash(self: *const Hmac, message: []const u32) Digest {
        const digest = compress(self.inner, &lastBlock(message));
        return compress(self.outer, &lastBlock(&digest));
    }
};

pub const max_password = 64;

/// The first (and only) 32 bytes of PBKDF2. Longer passwords than
/// `max_password` are refused.
pub fn pbkdf2(password: []const u8, salt: *const [16]u8, rounds: u32) error{PasswordTooLong}![32]u8 {
    if (password.len > max_password) return error.PasswordTooLong;
    const hmac = Hmac.init(password);
    var first: [5]u32 = undefined;
    for (first[0..4], 0..) |*word, n| word.* = std.mem.readInt(u32, salt[4 * n ..][0..4], .big);
    first[4] = 1;
    var link = hmac.hash(&first);
    var sum = link;
    for (1..rounds) |_| {
        link = hmac.hash(&link);
        for (&sum, link) |*word, value| word.* ^= value;
    }
    var out: [32]u8 = undefined;
    for (sum, 0..) |word, n| std.mem.writeInt(u32, out[4 * n ..][0..4], word, .big);
    return out;
}

test "same result as the standard library" {
    const Standard = std.crypto.auth.hmac.sha2.HmacSha256;
    const text = "0123456789abcdefghijklmnopqrstuvwxyzæøåABCDEFGHIJKLMNOPQRSTUVWXYZ";
    var random = std.Random.DefaultPrng.init(1);
    for (0..max_password + 1) |length| {
        var salt: [16]u8 = undefined;
        random.random().bytes(&salt);
        const rounds: u32 = @intCast(1 + length % 5);
        var expected: [32]u8 = undefined;
        try std.crypto.pwhash.pbkdf2(&expected, text[0..length], &salt, rounds, Standard);
        try std.testing.expectEqualSlices(u8, &expected, &(try pbkdf2(text[0..length], &salt, rounds)));
    }
    try std.testing.expectError(error.PasswordTooLong, pbkdf2(text[0..65], &@splat(0), 1));
}

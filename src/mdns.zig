//! Answers to the name HOSTNAME.local (multicast DNS, RFC 6762), so that the
//! web page is at http://jensen.local/ whatever address the device has. Phones
//! and computers ask everyone on the network for such names. Init starts this
//! without privileges, for the interfaces on both sides of the device.

const std = @import("std");
const posix = std.posix;
const linux = std.os.linux;
const util = @import("util.zig");
const net = @import("net.zig");
const netlink = @import("netlink.zig");

const port = 5353;
const group = [4]u8{ 224, 0, 0, 251 };
/// How long the others may remember the answer, in seconds.
const lifetime = 120;
/// The same for programs that ask as if it was ordinary DNS.
const legacy_lifetime = 10;

const TYPE_A = 1;
const TYPE_AAAA = 28;
const TYPE_NSEC = 47;
const TYPE_ANY = 255;
const CLASS_IN = 1;
const CLASS_ANY = 255;
/// In a question: answer only the one who asks. In an answer: forget others.
const top_bit = 0x8000;
const flag_response = 0x8000;
const flags_answer = 0x8400;

fn read16(packet: []const u8, at: usize) u16 {
    return std.mem.readInt(u16, packet[at..][0..2], .big);
}

const FoundName = struct { end: usize, ours: bool };

/// Reads the name at `start` and compares it with HOST.local.
fn readName(packet: []const u8, start: usize, host: []const u8) ?FoundName {
    const wanted = [_][]const u8{ host, "local" };
    var at = start;
    var lowest = start;
    var end: ?usize = null;
    var labels: usize = 0;
    var ours = true;
    while (at < packet.len) {
        const length = packet[at];
        if (length == 0) return .{ .end = end orelse at + 1, .ours = ours and labels == wanted.len };
        if (length >= 0xc0) {
            // The rest is somewhere earlier. Always further back, so this ends.
            if (at + 2 > packet.len) return null;
            const target = read16(packet, at) & 0x3fff;
            if (target >= lowest) return null;
            if (end == null) end = at + 2;
            lowest = target;
            at = target;
            continue;
        }
        if (length > 63 or at + 1 + length > packet.len) return null;
        const label = packet[at + 1 ..][0..length];
        if (labels >= wanted.len or !std.ascii.eqlIgnoreCase(label, wanted[labels])) ours = false;
        labels += 1;
        at += 1 + length;
    }
    return null;
}

const Record = struct { end: usize, ours: bool, kind: u16, ttl: u32, data: []const u8 };

fn readRecord(packet: []const u8, start: usize, host: []const u8) ?Record {
    const name = readName(packet, start, host) orelse return null;
    if (name.end + 10 > packet.len) return null;
    const length = read16(packet, name.end + 8);
    if (name.end + 10 + length > packet.len) return null;
    return .{
        .end = name.end + 10 + length,
        .ours = name.ours,
        .kind = read16(packet, name.end),
        .ttl = std.mem.readInt(u32, packet[name.end + 4 ..][0..4], .big),
        .data = packet[name.end + 10 ..][0..length],
    };
}

/// What a packet asks about our name.
const Query = struct {
    id: u16,
    kind: u16 = TYPE_A,
    /// Asks for the IPv4 address, for something that we do not have, or both.
    address: bool = false,
    other: bool = false,
    unicast: bool = true,
    /// The address that the sender already has.
    known: ?[4]u8 = null,
};

fn parseQuery(packet: []const u8, host: []const u8) ?Query {
    // Only questions, with the ordinary operation code.
    if (packet.len < 12 or read16(packet, 2) & 0xf800 != 0) return null;
    var query: Query = .{ .id = read16(packet, 0) };
    var at: usize = 12;
    for (0..read16(packet, 4)) |_| {
        const name = readName(packet, at, host) orelse return null;
        if (name.end + 4 > packet.len) return null;
        const kind = read16(packet, name.end);
        const class = read16(packet, name.end + 2);
        at = name.end + 4;
        const known_class = class & ~@as(u16, top_bit);
        if (!name.ours or (known_class != CLASS_IN and known_class != CLASS_ANY)) continue;
        query.kind = kind;
        if (kind == TYPE_A or kind == TYPE_ANY) query.address = true else query.other = true;
        if (class & top_bit == 0) query.unicast = false;
    }
    if (!query.address and !query.other) return null;
    for (0..read16(packet, 6)) |_| {
        const record = readRecord(packet, at, host) orelse break;
        at = record.end;
        if (record.ours and record.kind == TYPE_A and record.data.len == 4 and record.ttl >= lifetime / 2) query.known = record.data[0..4].*;
    }
    return query;
}

const Writer = struct {
    text: util.Text,
    named: bool = false,

    fn put(self: *Writer, comptime T: type, value: T) void {
        self.text.add(&std.mem.toBytes(std.mem.nativeToBig(T, value)));
    }

    fn name(self: *Writer, host: []const u8) void {
        // The first one comes right after the header.
        if (self.named) return self.put(u16, 0xc000 | 12);
        self.named = true;
        for ([_][]const u8{ host, "local" }) |label| {
            self.put(u8, @intCast(label.len));
            self.text.add(label);
        }
        self.put(u8, 0);
    }

    fn header(self: *Writer, id: u16, flags: u16, questions: u16, answers: u16, additional: u16) void {
        for ([_]u16{ id, flags, questions, answers, 0, additional }) |value| self.put(u16, value);
    }

    fn address(self: *Writer, host: []const u8, ip: [4]u8, legacy: bool) void {
        self.name(host);
        self.put(u16, TYPE_A);
        self.put(u16, if (legacy) CLASS_IN else CLASS_IN | top_bit);
        self.put(u32, if (legacy) legacy_lifetime else lifetime);
        self.put(u16, 4);
        self.text.add(&ip);
    }

    /// Tells that the name has an IPv4 address and nothing else. Without this
    /// phones wait several seconds for an IPv6 address.
    fn nothingElse(self: *Writer, host: []const u8) void {
        self.name(host);
        self.put(u16, TYPE_NSEC);
        self.put(u16, CLASS_IN | top_bit);
        self.put(u32, lifetime);
        self.put(u16, 5);
        self.name(host);
        self.text.add(&.{ 0, 1, 0x80 >> TYPE_A });
    }
};

/// An answer to a query, or without one the news about our address.
fn buildReply(buffer: []u8, host: []const u8, ip: [4]u8, query: ?Query, legacy: bool) []const u8 {
    var writer: Writer = .{ .text = .{ .buffer = buffer } };
    if (legacy) {
        const question = query.?;
        writer.header(question.id, flags_answer, 1, @intFromBool(question.address), 0);
        writer.name(host);
        writer.put(u16, question.kind);
        writer.put(u16, CLASS_IN);
        if (question.address) writer.address(host, ip, true);
    } else if (query != null and !query.?.address) {
        writer.header(0, flags_answer, 0, 1, 1);
        writer.nothingElse(host);
        writer.address(host, ip, false);
    } else {
        const both = query != null and query.?.other;
        writer.header(0, flags_answer, 0, if (both) 2 else 1, if (both) 0 else 1);
        writer.address(host, ip, false);
        writer.nothingElse(host);
    }
    return writer.text.slice();
}

fn sameNetwork(address: netlink.Address, ip: [4]u8) bool {
    const a = std.mem.readInt(u32, &address.ip, .big);
    const b = std.mem.readInt(u32, &ip, .big);
    if (address.prefix == 0) return true;
    return (a ^ b) >> @intCast(32 - @min(address.prefix, 32)) == 0;
}

/// Whether this address is in one of our own networks.
fn neighbour(addresses: []const netlink.Address, ip: [4]u8) bool {
    for (addresses) |address| if (address.ip[0] != 127 and sameNetwork(address, ip)) return true;
    return false;
}

/// The address to tell someone at `from`, or everyone, on this interface. One
/// in their own network is best. In client and repeater mode the LAN side has
/// no address, and those there use the one from the router.
fn choose(addresses: []const netlink.Address, index: u32, from: ?[4]u8) ?[4]u8 {
    var best: ?[4]u8 = null;
    var best_rank: u8 = 0;
    for (addresses) |address| {
        if (address.ip[0] == 127) continue;
        var rank: u8 = 1;
        if (!std.mem.eql(u8, &address.ip, &net.fallback_ip)) rank += 1;
        if (address.index == index) rank += 2;
        if (from) |ip| if (sameNetwork(address, ip)) {
            rank += 4;
        };
        if (rank > best_rank) {
            best = address.ip;
            best_rank = rank;
        }
    }
    return best;
}

// The socket

const PacketInfo = extern struct { index: i32 = 0, source: [4]u8 = @splat(0), destination: [4]u8 = @splat(0) };
const Control = extern struct {
    len: usize = @offsetOf(Control, "info") + @sizeOf(PacketInfo),
    level: i32 = linux.IPPROTO.IP,
    kind: i32 = linux.IP.PKTINFO,
    info: PacketInfo = .{},
};
const Membership = extern struct { group: [4]u8, address: [4]u8 = @splat(0), index: i32 };

fn option(fd: posix.fd_t, name: u32, value: c_int) !void {
    try posix.setsockopt(fd, linux.IPPROTO.IP, name, std.mem.asBytes(&value));
}

fn openSocket(local_port: u16) !posix.fd_t {
    const fd = try posix.socket(linux.AF.INET, posix.SOCK.DGRAM | posix.SOCK.CLOEXEC, 0);
    errdefer posix.close(fd);
    try posix.setsockopt(fd, linux.SOL.SOCKET, linux.SO.REUSEADDR, &std.mem.toBytes(@as(c_int, 1)));
    try option(fd, linux.IP.PKTINFO, 1);
    try option(fd, linux.IP.TTL, 255);
    try option(fd, linux.IP.MULTICAST_TTL, 255);
    try option(fd, linux.IP.MULTICAST_LOOP, 0);
    const address = socketAddress(.{ 0, 0, 0, 0 }, local_port);
    try posix.bind(fd, @ptrCast(&address), @sizeOf(linux.sockaddr.in));
    return fd;
}

fn join(fd: posix.fd_t, index: i32) !void {
    const membership: Membership = .{ .group = group, .index = index };
    try posix.setsockopt(fd, linux.IPPROTO.IP, linux.IP.ADD_MEMBERSHIP, std.mem.asBytes(&membership));
}

/// Many routers only pass the questions on to those who say that they want
/// them. The kernel says so when we join, but the network may not be up then.
fn joinAgain(fd: posix.fd_t, index: i32) !void {
    const membership: Membership = .{ .group = group, .index = index };
    posix.setsockopt(fd, linux.IPPROTO.IP, linux.IP.DROP_MEMBERSHIP, std.mem.asBytes(&membership)) catch {};
    try join(fd, index);
}

fn socketAddress(ip: [4]u8, number: u16) linux.sockaddr.in {
    return .{ .port = std.mem.nativeToBig(u16, number), .addr = @bitCast(ip) };
}

/// Sends from the address `source` on one interface. A network that is down
/// right now is no reason to stop.
fn send(fd: posix.fd_t, index: i32, source: [4]u8, to: linux.sockaddr.in, packet: []const u8) void {
    const control: Control = .{ .info = .{ .index = index, .source = source } };
    const part = [_]posix.iovec_const{.{ .base = packet.ptr, .len = packet.len }};
    const message: linux.msghdr_const = .{
        .name = @ptrCast(&to),
        .namelen = @sizeOf(linux.sockaddr.in),
        .iov = &part,
        .iovlen = 1,
        .control = &control,
        .controllen = @sizeOf(Control),
        .flags = 0,
    };
    _ = linux.sendmsg(fd, &message, linux.MSG.DONTWAIT);
}

const Received = struct { packet: []const u8, from: linux.sockaddr.in, info: PacketInfo };

fn receive(fd: posix.fd_t, buffer: []u8) ?Received {
    var control: Control = .{ .len = 0 };
    var from: linux.sockaddr.in = undefined;
    var part = [_]posix.iovec{.{ .base = buffer.ptr, .len = buffer.len }};
    var message: linux.msghdr = .{
        .name = @ptrCast(&from),
        .namelen = @sizeOf(linux.sockaddr.in),
        .iov = &part,
        .iovlen = 1,
        .control = &control,
        .controllen = @sizeOf(Control),
        .flags = 0,
    };
    const n = linux.recvmsg(fd, &message, linux.MSG.DONTWAIT);
    if (posix.errno(n) != .SUCCESS or message.namelen != @sizeOf(linux.sockaddr.in)) return null;
    if (control.len < @offsetOf(Control, "info") + @sizeOf(PacketInfo) or control.level != linux.IPPROTO.IP or control.kind != linux.IP.PKTINFO) return null;
    return .{ .packet = buffer[0..n], .from = from, .info = control.info };
}

pub fn main(names: []const []const u8) !u8 {
    const system = posix.uname();
    const host = std.mem.sliceTo(&system.nodename, 0);
    var nl = try netlink.Socket.open(linux.NETLINK.ROUTE);
    const changes = try netlink.watchAddresses();
    const fd = try openSocket(port);
    var indexes: [4]i32 = undefined;
    var count: usize = 0;
    for (names) |name| {
        if (count == indexes.len) break;
        // An uplink without a radio does not exist.
        const index = netlink.ifindex(name) catch continue;
        try join(fd, index);
        indexes[count] = index;
        count += 1;
    }
    if (count == 0) return error.NoDevice;

    // Everybody hears about a new address, twice in case one is lost.
    var news: u8 = 2;
    var news_at = util.nowMs();
    var list = try nl.addresses();
    var buffer: [4096]u8 = undefined;
    var reply_buffer: [256]u8 = undefined;
    while (true) {
        var fds = [_]posix.pollfd{
            .{ .fd = fd, .events = posix.POLL.IN, .revents = 0 },
            .{ .fd = changes, .events = posix.POLL.IN, .revents = 0 },
        };
        const wait: i32 = if (news == 0) -1 else @intCast(std.math.clamp(news_at - util.nowMs(), 0, 1000));
        _ = try posix.poll(&fds, wait);
        const now = util.nowMs();
        if (fds[1].revents != 0) {
            _ = posix.recv(changes, &buffer, linux.MSG.DONTWAIT) catch {};
            list = try nl.addresses();
            for (indexes[0..count]) |index| try joinAgain(fd, index);
            news = 2;
            news_at = now + 200;
        }
        if (news != 0 and now >= news_at) {
            news -= 1;
            news_at = now + 1000;
            for (indexes[0..count]) |index| {
                const ip = choose(list.slice(), @intCast(index), null) orelse continue;
                send(fd, index, ip, socketAddress(group, port), buildReply(&reply_buffer, host, ip, null, false));
            }
        }
        if (fds[0].revents == 0) continue;
        const received = receive(fd, &buffer) orelse continue;
        // To everyone, or from a neighbour that already knows us and asks us
        // directly. Questions from other networks get no answer.
        if (!std.mem.eql(u8, &received.info.destination, &group) and !neighbour(list.slice(), @bitCast(received.from.addr))) continue;
        const index = received.info.index;
        if (std.mem.indexOfScalar(i32, indexes[0..count], index) == null) continue;
        const query = parseQuery(received.packet, host) orelse continue;
        const ip = choose(list.slice(), @intCast(index), @bitCast(received.from.addr)) orelse continue;
        const legacy = received.from.port != std.mem.nativeToBig(u16, port);
        if (!legacy and !query.other) if (query.known) |known| if (std.mem.eql(u8, &known, &ip)) continue;
        const direct = legacy or query.unicast or !std.mem.eql(u8, &received.info.destination, &group);
        const to = if (direct) received.from else socketAddress(group, port);
        send(fd, index, ip, to, buildReply(&reply_buffer, host, ip, query, legacy));
    }
}

// The other side, for jensen-tool

pub const Ask = enum {
    /// As phones and computers do.
    a,
    aaaa,
    /// As a program that only knows ordinary DNS.
    legacy,
    /// Straight to the address that the name had before.
    direct,
    /// Asks nothing and waits for news.
    listen,
};

/// Not from /sys as in netlink.zig: in the tests that shows the interfaces of
/// another network namespace.
fn interfaceIndex(fd: posix.fd_t, name: []const u8) !i32 {
    var request = extern struct { name: [16]u8 = @splat(0), index: i32 = 0, rest: [20]u8 = @splat(0) }{};
    if (name.len >= request.name.len) return error.NameTooLong;
    @memcpy(request.name[0..name.len], name);
    try util.ioctl(fd, linux.SIOCGIFINDEX, @intFromPtr(&request));
    return request.index;
}

/// Asks for NAME.local on an interface. Null when nobody answers; the address
/// is null when the answer is that there is none of that kind.
pub fn ask(interface: []const u8, host: []const u8, how: Ask, to: ?[4]u8, timeout: i64) !?struct { ip: ?[4]u8 } {
    const fd = try openSocket(if (how == .legacy) 0 else port);
    defer posix.close(fd);
    const index = try interfaceIndex(fd, interface);
    if (how != .legacy) try join(fd, index);
    var buffer: [4096]u8 = undefined;
    if (how != .listen) {
        var writer: Writer = .{ .text = .{ .buffer = &buffer } };
        writer.header(if (how == .legacy) 0x4a4e else 0, 0, 1, 0, 0);
        writer.name(host);
        writer.put(u16, if (how == .aaaa) TYPE_AAAA else TYPE_A);
        writer.put(u16, CLASS_IN);
        send(fd, index, .{ 0, 0, 0, 0 }, socketAddress(to orelse group, port), writer.text.slice());
    }
    const deadline = util.nowMs() + timeout;
    while (true) {
        const left = deadline - util.nowMs();
        if (left <= 0) return null;
        var fds = [_]posix.pollfd{.{ .fd = fd, .events = posix.POLL.IN, .revents = 0 }};
        _ = try posix.poll(&fds, @intCast(left));
        const packet = (receive(fd, &buffer) orelse continue).packet;
        if (packet.len < 12 or read16(packet, 2) & flag_response == 0) continue;
        if (how == .legacy and read16(packet, 0) != 0x4a4e) continue;
        var at: usize = 12;
        for (0..read16(packet, 4)) |_| at = (readName(packet, at, host) orelse break).end + 4;
        for (0..read16(packet, 6)) |_| {
            const record = readRecord(packet, at, host) orelse break;
            at = record.end;
            if (!record.ours) continue;
            if (how != .aaaa and record.kind == TYPE_A and record.data.len == 4) return .{ .ip = record.data[0..4].* };
            if (how == .aaaa and record.kind == TYPE_NSEC) return .{ .ip = null };
        }
    }
}

// Tests

/// Two questions as a phone sends them: the IPv4 and the IPv6 address, the
/// second with a pointer to the name of the first.
const phone_query = "\x00\x00\x00\x00\x00\x02\x00\x00\x00\x00\x00\x00" ++
    "\x06Jensen\x05local\x00\x00\x01\x00\x01" ++ "\xc0\x0c\x00\x1c\x00\x01";

test "query of a phone" {
    const query = parseQuery(phone_query, "jensen").?;
    try std.testing.expect(query.address and query.other and !query.unicast and query.known == null);
    try std.testing.expectEqual(null, parseQuery(phone_query, "jense"));
    try std.testing.expectEqual(null, parseQuery(phone_query, "jensen2"));
    // An answer is no question.
    var packet = phone_query.*;
    packet[2] = 0x84;
    try std.testing.expectEqual(null, parseQuery(&packet, "jensen"));
    // One label too many.
    try std.testing.expectEqual(null, parseQuery("\x00\x00\x00\x00\x00\x01\x00\x00\x00\x00\x00\x00\x01a\x06jensen\x05local\x00\x00\x01\x00\x01", "jensen"));
}

test "query with a known answer, for the sender only" {
    const packet = "\x00\x00\x00\x00\x00\x01\x00\x01\x00\x00\x00\x00" ++
        "\x06jensen\x05local\x00\x00\x01\x80\x01" ++ "\xc0\x0c\x00\x01\x00\x01\x00\x00\x00\x64\x00\x04\xc0\xa8\x01\x39";
    const query = parseQuery(packet, "jensen").?;
    try std.testing.expect(query.address and !query.other and query.unicast);
    try std.testing.expectEqual([4]u8{ 192, 168, 1, 57 }, query.known.?);
}

test "reply" {
    var buffer: [256]u8 = undefined;
    const ip = [4]u8{ 192, 168, 1, 57 };
    const address = "\x00\x01\x80\x01\x00\x00\x00\x78\x00\x04\xc0\xa8\x01\x39";
    const nothing_else = "\x00\x2f\x80\x01\x00\x00\x00\x78\x00\x05\xc0\x0c\x00\x01\x40";
    const name = "\x06jensen\x05local\x00";
    try std.testing.expectEqualStrings("\x00\x00\x84\x00\x00\x00\x00\x02\x00\x00\x00\x00" ++ name ++ address ++ "\xc0\x0c" ++ nothing_else, buildReply(&buffer, "jensen", ip, parseQuery(phone_query, "jensen"), false));
    try std.testing.expectEqualStrings("\x00\x00\x84\x00\x00\x00\x00\x01\x00\x00\x00\x01" ++ name ++ address ++ "\xc0\x0c" ++ nothing_else, buildReply(&buffer, "jensen", ip, null, false));
    const only_ipv6: Query = .{ .id = 7, .kind = TYPE_AAAA, .other = true };
    try std.testing.expectEqualStrings("\x00\x00\x84\x00\x00\x00\x00\x01\x00\x00\x00\x01" ++ name ++ nothing_else ++ "\xc0\x0c" ++ address, buildReply(&buffer, "jensen", ip, only_ipv6, false));
    try std.testing.expectEqualStrings("\x00\x07\x84\x00\x00\x01\x00\x00\x00\x00\x00\x00" ++ name ++ "\x00\x1c\x00\x01", buildReply(&buffer, "jensen", ip, only_ipv6, true));
    const legacy: Query = .{ .id = 7, .address = true };
    try std.testing.expectEqualStrings("\x00\x07\x84\x00\x00\x01\x00\x01\x00\x00\x00\x00" ++ name ++ "\x00\x01\x00\x01" ++ "\xc0\x0c\x00\x01\x00\x01\x00\x00\x00\x0a\x00\x04\xc0\xa8\x01\x39", buildReply(&buffer, "jensen", ip, legacy, true));
}

test "which address" {
    const loopback: netlink.Address = .{ .index = 1, .ip = .{ 127, 0, 0, 1 }, .prefix = 8 };
    const fallback: netlink.Address = .{ .index = 2, .ip = net.fallback_ip, .prefix = 24 };
    const lease: netlink.Address = .{ .index = 3, .ip = .{ 10, 0, 0, 5 }, .prefix = 24 };
    const wifi: netlink.Address = .{ .index = 4, .ip = net.fallback_ip, .prefix = 32 };
    try std.testing.expectEqual(null, choose(&.{loopback}, 2, null));
    try std.testing.expect(neighbour(&.{ loopback, lease }, .{ 10, 0, 0, 9 }));
    try std.testing.expect(!neighbour(&.{ loopback, lease }, .{ 10, 0, 1, 9 }));
    try std.testing.expect(!neighbour(&.{ loopback, lease }, .{ 127, 0, 0, 1 }));
    // Repeater: the lease is on the uplink, for both sides.
    try std.testing.expectEqual(lease.ip, choose(&.{ loopback, lease }, 2, .{ 10, 0, 0, 9 }).?);
    try std.testing.expectEqual(lease.ip, choose(&.{ loopback, lease }, 2, null).?);
    // Rescue mode: both addresses on the port, and Wi-Fi with only the fixed one.
    const rescue = [_]netlink.Address{ loopback, fallback, .{ .index = 2, .ip = lease.ip, .prefix = 24 }, wifi };
    try std.testing.expectEqual(lease.ip, choose(&rescue, 2, null).?);
    try std.testing.expectEqual(lease.ip, choose(&rescue, 2, .{ 10, 0, 0, 9 }).?);
    try std.testing.expectEqual(net.fallback_ip, choose(&rescue, 2, .{ 192, 168, 1, 10 }).?);
    try std.testing.expectEqual(net.fallback_ip, choose(&rescue, 4, .{ 192, 168, 1, 65 }).?);
    try std.testing.expectEqual(net.fallback_ip, choose(&rescue, 4, null).?);
}

test "nonsense from the network" {
    // A pointer to itself, one forwards, and lengths past the end.
    for ([_][]const u8{ "\xc0\x0c", "\xc0\x20", "\x3fjensen", "\x06jensen\xc0\x0c", "\x80", "\xc0" }) |name| {
        var packet: [64]u8 = undefined;
        @memcpy(packet[0..12], phone_query[0..12]);
        @memcpy(packet[12..][0..name.len], name);
        try std.testing.expectEqual(null, parseQuery(packet[0 .. 12 + name.len], "jensen"));
    }
    var random = std.Random.DefaultPrng.init(5353);
    for (0..200000) |_| {
        var packet = phone_query.* ++ [_]u8{0} ** 40;
        for (0..random.random().uintLessThan(usize, 8)) |_| packet[random.random().uintLessThan(usize, packet.len)] = random.random().int(u8);
        _ = parseQuery(packet[0..random.random().uintAtMost(usize, packet.len)], "jensen");
    }
}

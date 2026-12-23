//! Layer-3 relay between the Wi-Fi uplink and the LAN side (client and
//! repeater modes). A Wi-Fi station can only send frames with its own MAC
//! address, so the LAN cannot simply be bridged to it. Instead:
//!
//!  - the kernel forwards IPv4 and answers ARP for the other side
//!    (proxy_arp, set up by init);
//!  - every LAN host gets a /32 route towards the LAN side, learnt from ARP
//!    and from relayed DHCP acknowledgements;
//!  - DHCP broadcasts from LAN hosts are passed to the uplink with the
//!    broadcast flag set, so the upstream server answers with a broadcast
//!    that this relay can pass back. Hosts keep their own MAC address in the
//!    request and get their own lease from the upstream router.

const std = @import("std");
const posix = std.posix;
const linux = std.os.linux;
const util = @import("util.zig");
const netlink = @import("netlink.zig");
const net = @import("net.zig");

const ETH_P_IP = 0x0800;
const ETH_P_ARP = 0x0806;
const PACKET_OUTGOING = 4;
const SO_ATTACH_FILTER = 26;

const Filter = extern struct { code: u16, jt: u8, jf: u8, k: u32 };
const Program = extern struct { len: u16, filter: [*]const Filter };

fn op(code: u16, jt: u8, jf: u8, k: u32) Filter {
    return .{ .code = code, .jt = jt, .jf = jf, .k = k };
}

/// UDP to port 67 (DHCP requests from LAN hosts).
const to_server = [_]Filter{
    op(0x30, 0, 0, 23), // ldb [23]           IP protocol
    op(0x15, 0, 6, 17), // jeq #17            UDP
    op(0x28, 0, 0, 20), // ldh [20]           fragment offset
    op(0x45, 4, 0, 0x1fff), // jset #0x1fff   fragment: drop
    op(0xb1, 0, 0, 14), // ldxb 4*([14]&0xf)  IP header length
    op(0x48, 0, 0, 16), // ldh [x+16]         destination port
    op(0x15, 0, 1, 67), // jeq #67
    op(0x06, 0, 0, 0xffff),
    op(0x06, 0, 0, 0),
};

/// UDP from port 67 to port 68 (DHCP replies from the upstream server).
const to_client = [_]Filter{
    op(0x30, 0, 0, 23),
    op(0x15, 0, 8, 17),
    op(0x28, 0, 0, 20),
    op(0x45, 6, 0, 0x1fff),
    op(0xb1, 0, 0, 14),
    op(0x48, 0, 0, 14), // ldh [x+14]         source port
    op(0x15, 0, 3, 67),
    op(0x48, 0, 0, 16),
    op(0x15, 0, 1, 68),
    op(0x06, 0, 0, 0xffff),
    op(0x06, 0, 0, 0),
};

const Side = struct {
    name: []const u8,
    index: i32,
    mac: [6]u8,
};

fn packetSocket(side: Side, protocol: u16, filter: ?[]const Filter) !posix.fd_t {
    const fd = try posix.socket(linux.AF.PACKET, posix.SOCK.RAW | posix.SOCK.CLOEXEC, std.mem.nativeToBig(u16, protocol));
    errdefer posix.close(fd);
    if (filter) |code| {
        const program: Program = .{ .len = @intCast(code.len), .filter = code.ptr };
        try posix.setsockopt(fd, linux.SOL.SOCKET, SO_ATTACH_FILTER, std.mem.asBytes(&program));
    }
    var address = std.mem.zeroes(linux.sockaddr.ll);
    address.family = linux.AF.PACKET;
    address.protocol = std.mem.nativeToBig(u16, protocol);
    address.ifindex = side.index;
    try posix.bind(fd, @ptrCast(&address), @sizeOf(linux.sockaddr.ll));
    return fd;
}

fn sendBroadcast(fd: posix.fd_t, side: Side, frame: []const u8) void {
    var address = std.mem.zeroes(linux.sockaddr.ll);
    address.family = linux.AF.PACKET;
    address.protocol = std.mem.nativeToBig(u16, ETH_P_IP);
    address.ifindex = side.index;
    address.halen = 6;
    @memset(address.addr[0..6], 0xff);
    _ = posix.sendto(fd, frame, 0, @ptrCast(&address), @sizeOf(linux.sockaddr.ll)) catch |err| {
        util.log("relay: send on {s}: {s}", .{ side.name, @errorName(err) });
    };
}

fn ipChecksum(header: []const u8) u16 {
    var sum: u32 = 0;
    var i: usize = 0;
    while (i + 1 < header.len) : (i += 2) sum += std.mem.readInt(u16, header[i..][0..2], .big);
    while (sum > 0xffff) sum = (sum & 0xffff) + (sum >> 16);
    return ~@as(u16, @intCast(sum));
}

const Dhcp = struct {
    frame: []u8,
    ip: []u8,
    bootp: []u8,

    /// Parses Ethernet + IPv4 + UDP + BOOTP. The filters already checked
    /// the protocol and ports.
    fn parse(frame: []u8) ?Dhcp {
        if (frame.len < 14 + 20 + 8 + 240) return null;
        const ihl = @as(usize, frame[14] & 0x0f) * 4;
        if (ihl < 20 or frame.len < 14 + ihl + 8 + 240) return null;
        const total = std.mem.readInt(u16, frame[16..18], .big);
        if (total < ihl + 8 + 240 or 14 + total > frame.len) return null;
        const bootp = frame[14 + ihl + 8 .. 14 + total];
        if (!std.mem.eql(u8, bootp[236..240], &.{ 99, 130, 83, 99 })) return null;
        return .{ .frame = frame[0 .. 14 + total], .ip = frame[14 .. 14 + ihl], .bootp = bootp };
    }

    fn chaddr(self: Dhcp) []const u8 {
        return self.bootp[28..34];
    }

    fn messageType(self: Dhcp) u8 {
        var i: usize = 240;
        while (i < self.bootp.len) {
            const code = self.bootp[i];
            if (code == 255) break;
            if (code == 0) {
                i += 1;
                continue;
            }
            if (i + 1 >= self.bootp.len) break;
            const len = self.bootp[i + 1];
            if (code == 53 and len == 1 and i + 2 < self.bootp.len) return self.bootp[i + 2];
            i += 2 + len;
        }
        return 0;
    }

    /// Rewrites the frame for the other side: new source MAC, broadcast
    /// destination, fresh IP checksum, no UDP checksum.
    fn readdress(self: Dhcp, source: [6]u8, ip_broadcast: bool) void {
        @memset(self.frame[0..6], 0xff);
        @memcpy(self.frame[6..12], &source);
        if (ip_broadcast) @memset(self.ip[16..20], 0xff);
        @memset(self.ip[10..12], 0);
        std.mem.writeInt(u16, self.ip[10..12], ipChecksum(self.ip), .big);
        const udp = self.frame[14 + self.ip.len ..];
        @memset(udp[6..8], 0);
    }
};

const Host = struct { ip: [4]u8, seen: i64 };
const Pending = struct { mac: [6]u8, seen: i64 };

const host_lifetime = 60 * 60 * 1000;

const Relay = struct {
    up: Side,
    down: Side,
    nl: netlink.Socket,
    hosts: [64]Host = undefined,
    host_count: usize = 0,
    pending: [16]Pending = undefined,
    pending_count: usize = 0,

    fn learn(self: *Relay, ip: [4]u8, now: i64) void {
        if (ip[0] == 0 or ip[0] >= 224 or std.mem.eql(u8, &ip, &net.fallback_ip)) return;
        for (self.hosts[0..self.host_count]) |*host| {
            if (std.mem.eql(u8, &host.ip, &ip)) {
                host.seen = now;
                return;
            }
        }
        if (self.host_count == self.hosts.len) self.expire(now, true);
        if (self.host_count == self.hosts.len) return;
        self.nl.addRoute(ip, 32, null, self.down.name) catch |err| {
            util.log("relay: route: {s}", .{@errorName(err)});
            return;
        };
        self.hosts[self.host_count] = .{ .ip = ip, .seen = now };
        self.host_count += 1;
        var text: [16]u8 = undefined;
        util.log("relay: host {s} on {s}", .{ util.formatIp4(&text, ip), self.down.name });
    }

    fn expire(self: *Relay, now: i64, oldest: bool) void {
        var i: usize = 0;
        var oldest_index: usize = 0;
        while (i < self.host_count) {
            if (now - self.hosts[i].seen > host_lifetime) {
                self.nl.deleteRoute(self.hosts[i].ip, 32, self.down.name) catch {};
                self.host_count -= 1;
                self.hosts[i] = self.hosts[self.host_count];
                continue;
            }
            if (self.hosts[i].seen < self.hosts[oldest_index].seen) oldest_index = i;
            i += 1;
        }
        if (oldest and self.host_count == self.hosts.len) {
            self.nl.deleteRoute(self.hosts[oldest_index].ip, 32, self.down.name) catch {};
            self.host_count -= 1;
            self.hosts[oldest_index] = self.hosts[self.host_count];
        }
    }

    fn remember(self: *Relay, mac: []const u8, now: i64) void {
        for (self.pending[0..self.pending_count]) |*entry| {
            if (std.mem.eql(u8, &entry.mac, mac)) {
                entry.seen = now;
                return;
            }
        }
        var slot: usize = self.pending_count;
        if (slot == self.pending.len) {
            slot = 0;
            for (self.pending, 0..) |entry, i| {
                if (entry.seen < self.pending[slot].seen) slot = i;
            }
        } else self.pending_count += 1;
        @memcpy(&self.pending[slot].mac, mac);
        self.pending[slot].seen = now;
    }

    fn expected(self: *Relay, mac: []const u8, now: i64) bool {
        for (self.pending[0..self.pending_count]) |entry| {
            if (std.mem.eql(u8, &entry.mac, mac) and now - entry.seen < 120000) return true;
        }
        return false;
    }

    /// A DHCP request from a LAN host: pass broadcasts to the uplink.
    fn fromHost(self: *Relay, frame: []u8, up_fd: posix.fd_t, now: i64) void {
        const dhcp = Dhcp.parse(frame) orelse return;
        if (dhcp.bootp[0] != 1) return;
        // Unicast renewals are routed by the kernel.
        if (!std.mem.eql(u8, dhcp.ip[16..20], &.{ 255, 255, 255, 255 })) return;
        if (std.mem.eql(u8, dhcp.chaddr(), &self.up.mac)) return;
        self.remember(dhcp.chaddr(), now);
        dhcp.bootp[10] |= 0x80; // broadcast flag
        dhcp.readdress(self.up.mac, false);
        sendBroadcast(up_fd, self.up, dhcp.frame);
    }

    /// A DHCP reply on the uplink: pass it to the LAN if a LAN host asked.
    fn fromServer(self: *Relay, frame: []u8, down_fd: posix.fd_t, now: i64) void {
        const dhcp = Dhcp.parse(frame) orelse return;
        if (dhcp.bootp[0] != 2) return;
        if (!self.expected(dhcp.chaddr(), now)) return;
        if (dhcp.messageType() == 5) self.learn(dhcp.bootp[16..20].*, now);
        dhcp.readdress(self.down.mac, true);
        sendBroadcast(down_fd, self.down, dhcp.frame);
    }

    fn fromArp(self: *Relay, frame: []const u8, now: i64) void {
        if (frame.len < 42) return;
        if (std.mem.readInt(u16, frame[14..16], .big) != 1 or std.mem.readInt(u16, frame[16..18], .big) != ETH_P_IP) return;
        const sender_mac = frame[22..28];
        if (std.mem.eql(u8, sender_mac, &self.down.mac)) return;
        self.learn(frame[28..32].*, now);
    }
};

fn receive(fd: posix.fd_t, buffer: []u8) ?[]u8 {
    var address: linux.sockaddr.ll = undefined;
    var length: posix.socklen_t = @sizeOf(linux.sockaddr.ll);
    const n = posix.recvfrom(fd, buffer, posix.MSG.DONTWAIT, @ptrCast(&address), &length) catch return null;
    if (address.pkttype == PACKET_OUTGOING) return null;
    return buffer[0..n];
}

fn openSide(name: []const u8) !Side {
    return .{ .name = name, .index = try netlink.ifindex(name), .mac = try netlink.macAddress(name) };
}

pub fn main(up_name: []const u8, down_name: []const u8) !u8 {
    var relay: Relay = .{
        .up = try openSide(up_name),
        .down = try openSide(down_name),
        .nl = try netlink.Socket.open(linux.NETLINK.ROUTE),
    };
    const up_fd = try packetSocket(relay.up, ETH_P_IP, &to_client);
    const down_fd = try packetSocket(relay.down, ETH_P_IP, &to_server);
    const arp_fd = try packetSocket(relay.down, ETH_P_ARP, null);
    util.log("relay: {s} <-> {s}", .{ up_name, down_name });

    var buffer: [2048]u8 = undefined;
    var last_expire = util.nowMs();
    while (true) {
        var fds = [_]posix.pollfd{
            .{ .fd = up_fd, .events = posix.POLL.IN, .revents = 0 },
            .{ .fd = down_fd, .events = posix.POLL.IN, .revents = 0 },
            .{ .fd = arp_fd, .events = posix.POLL.IN, .revents = 0 },
        };
        _ = try posix.poll(&fds, 60000);
        const now = util.nowMs();
        if (fds[0].revents != 0) if (receive(up_fd, &buffer)) |frame| relay.fromServer(frame, down_fd, now);
        if (fds[1].revents != 0) if (receive(down_fd, &buffer)) |frame| relay.fromHost(frame, up_fd, now);
        if (fds[2].revents != 0) if (receive(arp_fd, &buffer)) |frame| relay.fromArp(frame, now);
        if (now - last_expire > 60000) {
            relay.expire(now, false);
            last_expire = now;
        }
    }
}

test "dhcp parse" {
    var frame: [14 + 20 + 8 + 300]u8 = @splat(0);
    frame[12] = 0x08;
    frame[14] = 0x45;
    std.mem.writeInt(u16, frame[16..18], 20 + 8 + 300, .big);
    frame[23] = 17;
    const bootp = frame[42..];
    bootp[0] = 2;
    @memcpy(bootp[236..240], &[_]u8{ 99, 130, 83, 99 });
    bootp[240] = 53;
    bootp[241] = 1;
    bootp[242] = 5;
    bootp[243] = 255;
    const dhcp = Dhcp.parse(&frame).?;
    try std.testing.expectEqual(@as(u8, 5), dhcp.messageType());
    dhcp.readdress(.{ 2, 0, 0, 0, 0, 1 }, true);
    try std.testing.expectEqual(@as(u16, 0), ipChecksum(dhcp.ip));
}

//! Minimal rtnetlink and nl80211 client: links, bridges, addresses, routes,
//! Wi-Fi interfaces and the regulatory domain.

const std = @import("std");
const posix = std.posix;
const linux = std.os.linux;
const util = @import("util.zig");
const scan = @import("scan.zig");

const NLMSG_ERROR = 2;
const NLMSG_DONE = 3;
const NLM_F_REQUEST = 0x1;
const NLM_F_ACK = 0x4;
const NLM_F_ROOT = 0x100;
const NLM_F_MATCH = 0x200;
const NLM_F_EXCL = 0x200;
const NLM_F_CREATE = 0x400;
const NLM_F_DUMP = NLM_F_ROOT | NLM_F_MATCH;

const RTM_NEWLINK = 16;
const RTM_DELLINK = 17;
const RTM_NEWADDR = 20;
const RTM_DELADDR = 21;
const RTM_GETADDR = 22;
const RTM_NEWROUTE = 24;
const RTM_DELROUTE = 25;
const RTM_GETROUTE = 26;
const RTMGRP_IPV4_IFADDR = 0x10;

const IFLA_ADDRESS = 1;
const IFLA_IFNAME = 3;
const IFLA_MASTER = 10;
const IFLA_LINKINFO = 18;
const IFLA_NET_NS_PID = 19;
const IFLA_INFO_KIND = 1;
const IFLA_INFO_DATA = 2;
const VETH_INFO_PEER = 1;
const IFA_ADDRESS = 1;
const IFA_LOCAL = 2;
const IFA_BROADCAST = 4;
const RTA_DST = 1;
const RTA_OIF = 4;
const RTA_GATEWAY = 5;
const RTA_TABLE = 15;
const IFF_UP = 0x1;
const RT_TABLE_MAIN = 254;
const RT_SCOPE_UNIVERSE = 0;
const RT_SCOPE_LINK = 253;
const RTN_UNICAST = 1;

const GENL_ID_CTRL = 0x10;
const CTRL_CMD_GETFAMILY = 3;
const CTRL_ATTR_FAMILY_ID = 1;
const CTRL_ATTR_FAMILY_NAME = 2;
const NL80211_CMD_NEW_INTERFACE = 7;
const NL80211_CMD_DEL_INTERFACE = 8;
const NL80211_CMD_REQ_SET_REG = 27;
const NL80211_CMD_GET_SCAN = 32;
const NL80211_CMD_TRIGGER_SCAN = 33;
const NL80211_CMD_SET_WIPHY_NETNS = 49;
const NL80211_ATTR_WIPHY = 1;
const NL80211_ATTR_IFINDEX = 3;
const NL80211_ATTR_IFNAME = 4;
const NL80211_ATTR_IFTYPE = 5;
const NL80211_ATTR_REG_ALPHA2 = 33;
const NL80211_ATTR_SCAN_SSIDS = 45;
const NL80211_ATTR_BSS = 47;
const NL80211_ATTR_PID = 82;
const NL80211_ATTR_SCAN_FLAGS = 158;
const NL80211_SCAN_FLAG_AP = 4;
const NL80211_BSS_FREQUENCY = 2;
const NL80211_BSS_CAPABILITY = 5;
const NL80211_BSS_INFORMATION_ELEMENTS = 6;
const NL80211_BSS_SIGNAL_MBM = 7;
const NL80211_BSS_BEACON_IES = 11;
const capability_privacy = 0x10;
pub const IFTYPE_STATION = 2;
pub const IFTYPE_AP = 3;

/// Routes added by jensen carry this protocol number so they can be found.
pub const proto_jensen: u8 = 99;

const Header = extern struct { len: u32, type: u16, flags: u16, seq: u32, pid: u32 };
const IfInfo = extern struct { family: u8, pad: u8 = 0, type: u16 = 0, index: i32, flags: u32, change: u32 };
const IfAddr = extern struct { family: u8, prefixlen: u8, flags: u8 = 0, scope: u8 = 0, index: u32 };
const RtMsg = extern struct { family: u8, dst_len: u8, src_len: u8 = 0, tos: u8 = 0, table: u8, protocol: u8, scope: u8, type: u8, flags: u32 = 0 };
const GenlHeader = extern struct { cmd: u8, version: u8, reserved: u16 = 0 };

fn alignUp(n: usize) usize {
    return (n + 3) & ~@as(usize, 3);
}

/// One netlink request under construction.
const Message = struct {
    buffer: [1024]u8 align(4) = undefined,
    length: usize = @sizeOf(Header),
    nests: [4]usize = undefined,
    depth: usize = 0,

    fn init(kind: u16, flags: u16) Message {
        var message: Message = .{};
        const header: *Header = @ptrCast(&message.buffer);
        header.* = .{ .len = 0, .type = kind, .flags = NLM_F_REQUEST | NLM_F_ACK | flags, .seq = 0, .pid = 0 };
        return message;
    }

    fn put(self: *Message, value: anytype) void {
        const raw = std.mem.asBytes(&value);
        @memcpy(self.buffer[self.length..][0..raw.len], raw);
        self.length = alignUp(self.length + raw.len);
    }

    fn attr(self: *Message, kind: u16, data: []const u8) void {
        const total: u16 = @intCast(4 + data.len);
        std.mem.writeInt(u16, self.buffer[self.length..][0..2], total, .little);
        std.mem.writeInt(u16, self.buffer[self.length + 2 ..][0..2], kind, .little);
        @memcpy(self.buffer[self.length + 4 ..][0..data.len], data);
        const next = alignUp(self.length + total);
        @memset(self.buffer[self.length + total .. next], 0);
        self.length = next;
    }

    fn attrU32(self: *Message, kind: u16, value: u32) void {
        self.attr(kind, std.mem.asBytes(&value));
    }

    fn attrString(self: *Message, kind: u16, value: []const u8) void {
        var data: [64]u8 = undefined;
        @memcpy(data[0..value.len], value);
        data[value.len] = 0;
        self.attr(kind, data[0 .. value.len + 1]);
    }

    fn begin(self: *Message, kind: u16) void {
        self.nests[self.depth] = self.length;
        self.depth += 1;
        std.mem.writeInt(u16, self.buffer[self.length + 2 ..][0..2], kind, .little);
        self.length += 4;
    }

    fn end(self: *Message) void {
        self.depth -= 1;
        const start = self.nests[self.depth];
        std.mem.writeInt(u16, self.buffer[start..][0..2], @intCast(self.length - start), .little);
    }

    fn bytes(self: *Message, sequence: u32) []const u8 {
        const header: *Header = @ptrCast(&self.buffer);
        header.len = @intCast(self.length);
        header.seq = sequence;
        return self.buffer[0..self.length];
    }
};

pub const Address = struct { index: u32, ip: [4]u8, prefix: u8 };

pub const AddressList = struct {
    found: [16]Address = undefined,
    count: usize = 0,

    pub fn slice(self: *const AddressList) []const Address {
        return self.found[0..self.count];
    }
};

/// A socket that gets a message when an IPv4 address comes or goes.
pub fn watchAddresses() !posix.fd_t {
    const fd = try posix.socket(linux.AF.NETLINK, posix.SOCK.RAW | posix.SOCK.CLOEXEC, linux.NETLINK.ROUTE);
    errdefer posix.close(fd);
    var local = std.mem.zeroes(linux.sockaddr.nl);
    local.family = linux.AF.NETLINK;
    local.groups = RTMGRP_IPV4_IFADDR;
    try posix.bind(fd, @ptrCast(&local), @sizeOf(linux.sockaddr.nl));
    return fd;
}

pub const Socket = struct {
    fd: posix.fd_t,
    sequence: u32 = 1,

    pub fn open(protocol: u32) !Socket {
        const fd = try posix.socket(linux.AF.NETLINK, posix.SOCK.RAW | posix.SOCK.CLOEXEC, protocol);
        var local = std.mem.zeroes(linux.sockaddr.nl);
        local.family = linux.AF.NETLINK;
        try posix.bind(fd, @ptrCast(&local), @sizeOf(linux.sockaddr.nl));
        return .{ .fd = fd };
    }

    pub fn close(self: Socket) void {
        posix.close(self.fd);
    }

    /// Sends a request and waits for its acknowledgement. Replies before the
    /// acknowledgement go to `reply`, if given.
    fn request(self: *Socket, message: *Message, reply: ?*const fn (ctx: *anyopaque, kind: u16, payload: []const u8) void, ctx: *anyopaque) !void {
        const sequence = self.sequence;
        self.sequence +%= 1;
        _ = try posix.send(self.fd, message.bytes(sequence), 0);
        var buffer: [8192]u8 align(4) = undefined;
        while (true) {
            const n = try posix.recv(self.fd, &buffer, 0);
            var offset: usize = 0;
            while (offset + @sizeOf(Header) <= n) {
                const header: *const Header = @ptrCast(@alignCast(&buffer[offset]));
                if (header.len < @sizeOf(Header) or offset + header.len > n) return error.BadReply;
                const payload = buffer[offset + @sizeOf(Header) .. offset + header.len];
                offset += alignUp(header.len);
                if (header.seq != sequence) continue;
                switch (header.type) {
                    NLMSG_DONE => return,
                    NLMSG_ERROR => {
                        const code = std.mem.readInt(i32, payload[0..4], .little);
                        if (code == 0) return;
                        return errnoError(@intCast(-code));
                    },
                    else => if (reply) |callback| callback(ctx, header.type, payload),
                }
            }
        }
    }

    fn simple(self: *Socket, message: *Message) !void {
        var nothing: u8 = 0;
        try self.request(message, null, &nothing);
    }

    // rtnetlink

    pub fn setUp(self: *Socket, name: []const u8, up: bool) !void {
        var message = Message.init(RTM_NEWLINK, 0);
        message.put(IfInfo{ .family = 0, .index = try ifindex(name), .flags = if (up) IFF_UP else 0, .change = IFF_UP });
        try self.simple(&message);
    }

    pub fn createLink(self: *Socket, name: []const u8, kind: []const u8, peer: ?[]const u8) !void {
        var message = Message.init(RTM_NEWLINK, NLM_F_CREATE | NLM_F_EXCL);
        message.put(IfInfo{ .family = 0, .index = 0, .flags = 0, .change = 0 });
        message.attrString(IFLA_IFNAME, name);
        message.begin(IFLA_LINKINFO);
        message.attrString(IFLA_INFO_KIND, kind);
        if (peer) |peer_name| {
            message.begin(IFLA_INFO_DATA);
            message.begin(VETH_INFO_PEER);
            message.put(IfInfo{ .family = 0, .index = 0, .flags = 0, .change = 0 });
            message.attrString(IFLA_IFNAME, peer_name);
            message.end();
            message.end();
        }
        message.end();
        try self.simple(&message);
    }

    pub fn deleteLink(self: *Socket, name: []const u8) !void {
        var message = Message.init(RTM_DELLINK, 0);
        message.put(IfInfo{ .family = 0, .index = try ifindex(name), .flags = 0, .change = 0 });
        try self.simple(&message);
    }

    pub fn setMaster(self: *Socket, port: []const u8, bridge: ?[]const u8) !void {
        var message = Message.init(RTM_NEWLINK, 0);
        message.put(IfInfo{ .family = 0, .index = try ifindex(port), .flags = 0, .change = 0 });
        message.attrU32(IFLA_MASTER, if (bridge) |name| @intCast(try ifindex(name)) else 0);
        try self.simple(&message);
    }

    pub fn setMac(self: *Socket, name: []const u8, mac: [6]u8) !void {
        var message = Message.init(RTM_NEWLINK, 0);
        message.put(IfInfo{ .family = 0, .index = try ifindex(name), .flags = 0, .change = 0 });
        message.attr(IFLA_ADDRESS, &mac);
        try self.simple(&message);
    }

    pub fn moveToNamespace(self: *Socket, name: []const u8, pid: u32) !void {
        var message = Message.init(RTM_NEWLINK, 0);
        message.put(IfInfo{ .family = 0, .index = try ifindex(name), .flags = 0, .change = 0 });
        message.attrU32(IFLA_NET_NS_PID, pid);
        try self.simple(&message);
    }

    fn address(self: *Socket, kind: u16, flags: u16, name: []const u8, ip: [4]u8, prefix: u8) !void {
        var message = Message.init(kind, flags);
        message.put(IfAddr{ .family = linux.AF.INET, .prefixlen = prefix, .index = @intCast(try ifindex(name)) });
        message.attr(IFA_LOCAL, &ip);
        message.attr(IFA_ADDRESS, &ip);
        if (prefix < 31) {
            const mask: u32 = if (prefix == 0) 0 else ~@as(u32, 0) << @intCast(32 - prefix);
            const broadcast = std.mem.readInt(u32, &ip, .big) | ~mask;
            var bytes: [4]u8 = undefined;
            std.mem.writeInt(u32, &bytes, broadcast, .big);
            message.attr(IFA_BROADCAST, &bytes);
        }
        try self.simple(&message);
    }

    pub fn addAddress(self: *Socket, name: []const u8, ip: [4]u8, prefix: u8) !void {
        self.address(RTM_NEWADDR, NLM_F_CREATE | NLM_F_EXCL, name, ip, prefix) catch |err| switch (err) {
            error.Exists => {},
            else => return err,
        };
    }

    pub fn deleteAddress(self: *Socket, name: []const u8, ip: [4]u8, prefix: u8) !void {
        self.address(RTM_DELADDR, 0, name, ip, prefix) catch |err| switch (err) {
            error.NotFound, error.NoDevice => {},
            else => return err,
        };
    }

    fn collectAddress(ctx: *anyopaque, kind: u16, payload: []const u8) void {
        const list: *AddressList = @ptrCast(@alignCast(ctx));
        if (kind != RTM_NEWADDR or payload.len < @sizeOf(IfAddr)) return;
        const info = std.mem.bytesToValue(IfAddr, payload[0..@sizeOf(IfAddr)]);
        if (info.family != linux.AF.INET) return;
        var attrs = Attributes{ .data = payload[alignUp(@sizeOf(IfAddr))..] };
        while (attrs.next()) |a| {
            if (a.kind != IFA_LOCAL or a.data.len != 4 or list.count == list.found.len) continue;
            list.found[list.count] = .{ .index = info.index, .ip = a.data[0..4].*, .prefix = info.prefixlen };
            list.count += 1;
        }
    }

    /// The IPv4 addresses of all interfaces.
    pub fn addresses(self: *Socket) !AddressList {
        var list: AddressList = .{};
        var message = Message.init(RTM_GETADDR, NLM_F_DUMP);
        message.put(IfAddr{ .family = linux.AF.INET, .prefixlen = 0, .index = 0 });
        try self.request(&message, collectAddress, &list);
        return list;
    }

    /// Removes every IPv4 address from an interface.
    pub fn flushAddresses(self: *Socket, name: []const u8) !void {
        const index: u32 = @intCast(try ifindex(name));
        const list = try self.addresses();
        for (list.slice()) |entry| if (entry.index == index) try self.deleteAddress(name, entry.ip, entry.prefix);
    }

    fn route(self: *Socket, kind: u16, flags: u16, destination: [4]u8, prefix: u8, gateway: ?[4]u8, device: ?[]const u8) !void {
        var message = Message.init(kind, flags);
        message.put(RtMsg{
            .family = linux.AF.INET,
            .dst_len = prefix,
            .table = RT_TABLE_MAIN,
            .protocol = proto_jensen,
            .scope = if (gateway == null) RT_SCOPE_LINK else RT_SCOPE_UNIVERSE,
            .type = RTN_UNICAST,
        });
        if (prefix > 0) message.attr(RTA_DST, &destination);
        if (gateway) |ip| message.attr(RTA_GATEWAY, &ip);
        if (device) |name| message.attrU32(RTA_OIF, @intCast(try ifindex(name)));
        try self.simple(&message);
    }

    pub fn addRoute(self: *Socket, destination: [4]u8, prefix: u8, gateway: ?[4]u8, device: ?[]const u8) !void {
        self.route(RTM_NEWROUTE, NLM_F_CREATE | NLM_F_EXCL, destination, prefix, gateway, device) catch |err| switch (err) {
            error.Exists => {},
            else => return err,
        };
    }

    pub fn deleteRoute(self: *Socket, destination: [4]u8, prefix: u8, device: ?[]const u8) !void {
        self.route(RTM_DELROUTE, 0, destination, prefix, null, device) catch |err| switch (err) {
            error.NotFound, error.NoDevice => {},
            else => return err,
        };
    }

    const RouteList = struct { found: [64][5]u8 = undefined, count: usize = 0 };

    fn collectRoute(ctx: *anyopaque, kind: u16, payload: []const u8) void {
        const list: *RouteList = @ptrCast(@alignCast(ctx));
        if (kind != RTM_NEWROUTE or payload.len < @sizeOf(RtMsg)) return;
        const info = std.mem.bytesToValue(RtMsg, payload[0..@sizeOf(RtMsg)]);
        if (info.protocol != proto_jensen or info.table != RT_TABLE_MAIN or list.count == list.found.len) return;
        var entry: [5]u8 = .{ 0, 0, 0, 0, info.dst_len };
        var attrs = Attributes{ .data = payload[alignUp(@sizeOf(RtMsg))..] };
        while (attrs.next()) |a| {
            if (a.kind == RTA_DST and a.data.len == 4) @memcpy(entry[0..4], a.data);
        }
        list.found[list.count] = entry;
        list.count += 1;
    }

    /// Removes every IPv4 route that jensen added.
    pub fn flushRoutes(self: *Socket) !void {
        var list: RouteList = .{};
        var message = Message.init(RTM_GETROUTE, NLM_F_DUMP);
        message.put(RtMsg{ .family = linux.AF.INET, .dst_len = 0, .table = 0, .protocol = 0, .scope = 0, .type = 0 });
        try self.request(&message, collectRoute, &list);
        for (list.found[0..list.count]) |entry| try self.deleteRoute(entry[0..4].*, entry[4], null);
    }

    // nl80211 (generic netlink)

    pub fn genlFamily(self: *Socket, name: []const u8) !u16 {
        var message = Message.init(GENL_ID_CTRL, 0);
        message.put(GenlHeader{ .cmd = CTRL_CMD_GETFAMILY, .version = 1 });
        message.attrString(CTRL_ATTR_FAMILY_NAME, name);
        var family: u16 = 0;
        try self.request(&message, struct {
            fn found(ctx: *anyopaque, kind: u16, payload: []const u8) void {
                _ = kind;
                const id: *u16 = @ptrCast(@alignCast(ctx));
                var attrs = Attributes{ .data = payload[@sizeOf(GenlHeader)..] };
                while (attrs.next()) |a| {
                    if (a.kind == CTRL_ATTR_FAMILY_ID and a.data.len >= 2) id.* = std.mem.readInt(u16, a.data[0..2], .little);
                }
            }
        }.found, &family);
        if (family == 0) return error.FamilyNotFound;
        return family;
    }

    pub fn newInterface(self: *Socket, family: u16, phy: []const u8, name: []const u8, iftype: u32) !void {
        var message = Message.init(family, 0);
        message.put(GenlHeader{ .cmd = NL80211_CMD_NEW_INTERFACE, .version = 0 });
        message.attrU32(NL80211_ATTR_WIPHY, try phyIndex(phy));
        message.attrString(NL80211_ATTR_IFNAME, name);
        message.attrU32(NL80211_ATTR_IFTYPE, iftype);
        try self.simple(&message);
    }

    pub fn deleteInterface(self: *Socket, family: u16, name: []const u8) !void {
        var message = Message.init(family, 0);
        message.put(GenlHeader{ .cmd = NL80211_CMD_DEL_INTERFACE, .version = 0 });
        message.attrU32(NL80211_ATTR_IFINDEX, @intCast(try ifindex(name)));
        try self.simple(&message);
    }

    pub fn setRegulatoryDomain(self: *Socket, family: u16, country: []const u8) !void {
        var message = Message.init(family, 0);
        message.put(GenlHeader{ .cmd = NL80211_CMD_REQ_SET_REG, .version = 0 });
        message.attrString(NL80211_ATTR_REG_ALPHA2, country);
        try self.simple(&message);
    }

    /// Starts a scan of every channel the radio of this interface may use. It
    /// takes a few seconds. An access point is silent during that time.
    pub fn triggerScan(self: *Socket, family: u16, name: []const u8) !void {
        var message = Message.init(family, 0);
        message.put(GenlHeader{ .cmd = NL80211_CMD_TRIGGER_SCAN, .version = 0 });
        message.attrU32(NL80211_ATTR_IFINDEX, @intCast(try ifindex(name)));
        // An empty name asks every network to answer.
        message.begin(NL80211_ATTR_SCAN_SSIDS);
        message.attr(1, "");
        message.end();
        message.attrU32(NL80211_ATTR_SCAN_FLAGS, NL80211_SCAN_FLAG_AP);
        try self.simple(&message);
    }

    fn collectNetwork(ctx: *anyopaque, kind: u16, payload: []const u8) void {
        _ = kind;
        const list: *scan.List = @ptrCast(@alignCast(ctx));
        if (payload.len < @sizeOf(GenlHeader)) return;
        var attrs = Attributes{ .data = payload[@sizeOf(GenlHeader)..] };
        while (attrs.next()) |outer| {
            if (outer.kind != NL80211_ATTR_BSS) continue;
            var heard: scan.Heard = .{};
            var inner = Attributes{ .data = outer.data };
            while (inner.next()) |a| switch (a.kind) {
                NL80211_BSS_FREQUENCY => if (a.data.len == 4) {
                    heard.freq = std.mem.readInt(u32, a.data[0..4], .little);
                },
                NL80211_BSS_CAPABILITY => if (a.data.len == 2) {
                    heard.privacy = std.mem.readInt(u16, a.data[0..2], .little) & capability_privacy != 0;
                },
                NL80211_BSS_SIGNAL_MBM => if (a.data.len == 4) {
                    heard.signal = @divTrunc(std.mem.readInt(i32, a.data[0..4], .little), 100);
                },
                NL80211_BSS_INFORMATION_ELEMENTS => heard.elements = a.data,
                NL80211_BSS_BEACON_IES => if (heard.elements.len == 0) {
                    heard.elements = a.data;
                },
                else => {},
            };
            list.add(heard);
        }
    }

    /// Adds the networks that the radio of this interface has heard lately.
    pub fn scanResults(self: *Socket, family: u16, name: []const u8, list: *scan.List) !void {
        var message = Message.init(family, NLM_F_DUMP);
        message.put(GenlHeader{ .cmd = NL80211_CMD_GET_SCAN, .version = 0 });
        message.attrU32(NL80211_ATTR_IFINDEX, @intCast(try ifindex(name)));
        try self.request(&message, collectNetwork, list);
    }

    pub fn moveWiphyToNamespace(self: *Socket, family: u16, phy: []const u8, pid: u32) !void {
        var message = Message.init(family, 0);
        message.put(GenlHeader{ .cmd = NL80211_CMD_SET_WIPHY_NETNS, .version = 0 });
        message.attrU32(NL80211_ATTR_WIPHY, try phyIndex(phy));
        message.attrU32(NL80211_ATTR_PID, pid);
        try self.simple(&message);
    }
};

const Attribute = struct { kind: u16, data: []const u8 };

const Attributes = struct {
    data: []const u8,
    offset: usize = 0,

    fn next(self: *Attributes) ?Attribute {
        if (self.offset + 4 > self.data.len) return null;
        const length = std.mem.readInt(u16, self.data[self.offset..][0..2], .little);
        const kind = std.mem.readInt(u16, self.data[self.offset + 2 ..][0..2], .little) & 0x3fff;
        if (length < 4 or self.offset + length > self.data.len) return null;
        const result: Attribute = .{ .kind = kind, .data = self.data[self.offset + 4 .. self.offset + length] };
        self.offset += alignUp(length);
        return result;
    }
};

fn errnoError(errno: u16) anyerror {
    const e: linux.E = @enumFromInt(errno);
    return switch (e) {
        // The wireless part of the kernel says NFILE when a name is taken.
        .EXIST, .NFILE => error.Exists,
        .NOENT, .SRCH, .ADDRNOTAVAIL => error.NotFound,
        .NODEV => error.NoDevice,
        .PERM, .ACCES => error.PermissionDenied,
        .BUSY => error.Busy,
        .INVAL => error.InvalidArgument,
        .OPNOTSUPP => error.NotSupported,
        else => error.NetlinkError,
    };
}

pub fn ifindex(name: []const u8) !i32 {
    var path: [64]u8 = undefined;
    var buffer: [16]u8 = undefined;
    const file = std.fmt.bufPrint(&path, "/sys/class/net/{s}/ifindex", .{name}) catch return error.NoDevice;
    const text = util.readTrimmed(file, &buffer) catch return error.NoDevice;
    return std.fmt.parseInt(i32, text, 10) catch error.NoDevice;
}

pub fn phyIndex(phy: []const u8) !u32 {
    var path: [64]u8 = undefined;
    var buffer: [16]u8 = undefined;
    const file = std.fmt.bufPrint(&path, "/sys/class/ieee80211/{s}/index", .{phy}) catch return error.NoDevice;
    const text = util.readTrimmed(file, &buffer) catch return error.NoDevice;
    return std.fmt.parseInt(u32, text, 10) catch error.NoDevice;
}

pub fn macAddress(name: []const u8) ![6]u8 {
    var path: [64]u8 = undefined;
    var buffer: [32]u8 = undefined;
    const file = std.fmt.bufPrint(&path, "/sys/class/net/{s}/address", .{name}) catch return error.NoDevice;
    const text = util.readTrimmed(file, &buffer) catch return error.NoDevice;
    var mac: [6]u8 = undefined;
    var parts = std.mem.splitScalar(u8, text, ':');
    for (&mac) |*byte| byte.* = std.fmt.parseInt(u8, parts.next() orelse return error.BadAddress, 16) catch return error.BadAddress;
    return mac;
}

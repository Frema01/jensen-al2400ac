//! udhcpc event script (installed as /bin/jensen-dhcp). Applies the lease
//! with netlink and tells init about it. Only the address this script added
//! is ever removed, so the fallback address stays untouched.

const std = @import("std");
const linux = std.os.linux;
const util = @import("util.zig");
const ctrl = @import("ctrl.zig");
const netlink = @import("netlink.zig");

fn statePath(buffer: []u8, interface: []const u8) []const u8 {
    return std.fmt.bufPrint(buffer, "/run/dhcp-{s}", .{interface}) catch "/run/dhcp";
}

fn saved(interface: []const u8) ?struct { ip: [4]u8, prefix: u8 } {
    var path: [48]u8 = undefined;
    var buffer: [32]u8 = undefined;
    const text = util.readTrimmed(statePath(&path, interface), &buffer) catch return null;
    const slash = std.mem.indexOfScalar(u8, text, '/') orelse return null;
    return .{
        .ip = util.parseIp4(text[0..slash]) orelse return null,
        .prefix = std.fmt.parseInt(u8, text[slash + 1 ..], 10) catch return null,
    };
}

fn notify(comptime fmt: []const u8, args: anytype) void {
    var message: [96]u8 = undefined;
    var reply: [64]u8 = undefined;
    const text = std.fmt.bufPrint(&message, fmt, args) catch return;
    _ = ctrl.request(text, &reply) catch {};
}

pub fn main(event: []const u8) !u8 {
    const interface = std.posix.getenv("interface") orelse return 1;
    var nl = try netlink.Socket.open(linux.NETLINK.ROUTE);
    defer nl.close();
    var path: [48]u8 = undefined;
    const eql = std.mem.eql;

    if (eql(u8, event, "deconfig")) {
        if (saved(interface)) |old| try nl.deleteAddress(interface, old.ip, old.prefix);
        std.posix.unlink(statePath(&path, interface)) catch {};
        nl.deleteRoute(.{ 0, 0, 0, 0 }, 0, interface) catch {};
        notify("dhcp deconfig {s}", .{interface});
    } else if (eql(u8, event, "bound") or eql(u8, event, "renew")) {
        const ip = util.parseIp4(std.posix.getenv("ip") orelse "") orelse return 1;
        const mask = util.parseIp4(std.posix.getenv("subnet") orelse "255.255.255.0") orelse return 1;
        const prefix = util.maskToPrefix(mask);
        const old = saved(interface);
        const changed = old == null or !eql(u8, &old.?.ip, &ip) or old.?.prefix != prefix;
        if (changed) {
            if (old) |previous| try nl.deleteAddress(interface, previous.ip, previous.prefix);
            try nl.addAddress(interface, ip, prefix);
            var text: [24]u8 = undefined;
            var ip_text: [16]u8 = undefined;
            const line = try std.fmt.bufPrint(&text, "{s}/{d}", .{ util.formatIp4(&ip_text, ip), prefix });
            try util.createFile(statePath(&path, interface), line, 0o644);
        }
        if (std.posix.getenv("router")) |routers| {
            var words = std.mem.tokenizeScalar(u8, routers, ' ');
            if (words.next()) |first| {
                if (util.parseIp4(first)) |gateway| {
                    nl.deleteRoute(.{ 0, 0, 0, 0 }, 0, interface) catch {};
                    try nl.addRoute(.{ 0, 0, 0, 0 }, 0, gateway, interface);
                }
            }
        }
        var ip_text: [16]u8 = undefined;
        notify("dhcp bound {s} {s}", .{ interface, util.formatIp4(&ip_text, ip) });
    } else if (eql(u8, event, "leasefail")) {
        // Not after "nak": there is a DHCP server, and udhcpc asks it again.
        notify("dhcp leasefail {s}", .{interface});
    }
    return 0;
}

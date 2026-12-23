//! jensen: one program for the whole firmware user space.
//!
//!   /init             -> first stage in the kernel's own file system (PID 1)
//!   /sbin/init        -> init (PID 1)
//!   /bin/jensen-dhcp  -> udhcpc event script
//!   jensen web | relay UP DOWN | mdns IFNAME... | status | config | set KEY=VALUE... |
//!          clients | scan | networks | wps | reboot | reset | apply | upgrade |
//!          image check FILE

const std = @import("std");
const util = @import("util.zig");
const ctrl = @import("ctrl.zig");
const image = @import("image.zig");
const init = @import("init.zig");
const web = @import("web.zig");
const relay = @import("relay.zig");
const dhcp = @import("dhcp.zig");
const mdns = @import("mdns.zig");

const usage =
    \\usage: jensen COMMAND
    \\  status | config          show state or settings
    \\  set KEY=VALUE...         change settings (and restart the network)
    \\  clients                  devices on the Wi-Fi network
    \\  scan | networks          search for networks nearby, show them
    \\  wps | reboot | reset     WPS push button, reboot, factory reset
    \\  image check FILE         check a firmware image
    \\  upgrade                  install the image in /run/upload/firmware.bin
    \\  web | relay UP DOWN      services started by init
    \\  mdns IFNAME...           the same: answers to the name jensen.local
    \\
;

fn request(command: []const u8) u8 {
    var reply: [4096]u8 = undefined;
    const answer = ctrl.request(command, &reply) catch |err| {
        util.log("cannot reach init: {s}", .{@errorName(err)});
        return 1;
    };
    std.fs.File.stdout().writeAll(answer) catch {};
    if (answer.len == 0 or answer[answer.len - 1] != '\n') std.fs.File.stdout().writeAll("\n") catch {};
    for ([_][]const u8{ "fail", "invalid", "error", "no image", "out of memory", "denied", "unavailable", "unknown command" }) |problem| {
        if (std.mem.startsWith(u8, answer, problem)) return 1;
    }
    return 0;
}

fn checkImage(path: []const u8) !u8 {
    const data = try std.fs.cwd().readFileAlloc(std.heap.page_allocator, path, 8 << 20);
    defer std.heap.page_allocator.free(data);
    const info = image.validate(data) catch |err| {
        util.out("invalid: {s}\n", .{@errorName(err)});
        return 1;
    };
    util.out("valid {s} image, {d} bytes, kernel {d} bytes\n", .{ @tagName(info.kind), info.size, info.kernel_size });
    return 0;
}

pub fn main() !u8 {
    if (std.os.linux.getpid() == 1) {
        var arguments = std.process.args();
        init.main(std.mem.eql(u8, arguments.next() orelse "", "/init"));
    }

    var storage: [32][]const u8 = undefined;
    var count: usize = 0;
    var iterator = std.process.args();
    while (iterator.next()) |arg| {
        if (count == storage.len) break;
        storage[count] = arg;
        count += 1;
    }
    const args = storage[0..count];
    if (args.len == 0) return 2;
    const program = std.fs.path.basename(args[0]);
    const eql = std.mem.eql;

    if (eql(u8, program, "jensen-dhcp")) return dhcp.main(if (args.len > 1) args[1] else "");
    if (args.len < 2) {
        try std.fs.File.stderr().writeAll(usage);
        return 2;
    }
    const command = args[1];
    const rest = args[2..];
    if (eql(u8, command, "web")) return web.main(rest);
    if (eql(u8, command, "relay") and rest.len == 2) return relay.main(rest[0], rest[1]);
    if (eql(u8, command, "mdns") and rest.len > 0) return mdns.main(rest);
    if (eql(u8, command, "image") and rest.len == 2 and eql(u8, rest[0], "check")) return checkImage(rest[1]);
    if (eql(u8, command, "set") and rest.len > 0) {
        var buffer: [2048]u8 = undefined;
        var text: util.Text = .{ .buffer = &buffer };
        text.add("set\n");
        for (rest) |pair| {
            text.add(pair);
            text.add("\n");
        }
        return request(text.slice());
    }
    for ([_][]const u8{ "status", "config", "wps", "reboot", "reset", "apply", "upgrade", "clients", "scan", "networks" }) |simple| {
        if (eql(u8, command, simple) and rest.len == 0) return request(simple);
    }
    try std.fs.File.stderr().writeAll(usage);
    return 2;
}

test {
    _ = @import("bootlog.zig");
    _ = @import("config.zig");
    _ = @import("http.zig");
    _ = @import("image.zig");
    _ = @import("lockout.zig");
    _ = @import("mdns.zig");
    _ = @import("mode.zig");
    _ = @import("net.zig");
    _ = @import("ctrl.zig");
    _ = @import("relay.zig");
    _ = @import("scan.zig");
    _ = @import("sha256.zig");
    _ = @import("ssh.zig");
    _ = @import("stock.zig");
    _ = @import("web.zig");
}

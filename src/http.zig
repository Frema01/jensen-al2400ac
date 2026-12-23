//! A small HTTP server for the web interface. One thread serves several
//! connections: each request is collected until it is complete and then
//! answered at once, and replies are sent as fast as the visitor takes them. So
//! nobody can keep the others waiting by being slow or silent.

const std = @import("std");
const posix = std.posix;
const linux = std.os.linux;
const util = @import("util.zig");

const max_head = 4096;
const max_form = 8192;
/// Milliseconds for the head of a request, and as much for a form.
const head_time = 10 * 1000;
const upload_time = 180 * 1000;
/// Without any progress.
const send_time = 20 * 1000;
const goodbye_time = 2 * 1000;

pub const Request = struct {
    method: []const u8 = "",
    path: []const u8 = "",
    query: []const u8 = "",
    sid: ?[]const u8 = null,
    content_length: usize = 0,
    content_type: []const u8 = "",
    body: []const u8 = "",
    /// The upload was larger than allowed, and `body` is empty.
    too_large: bool = false,
};

/// What the server needs to know about the pages.
pub const Site = struct {
    /// The only path that takes more than a form.
    upload_path: []const u8,
    max_upload: usize,
    /// Asked before memory is set aside for an upload.
    mayUpload: *const fn (request: *const Request) bool,
    answer: *const fn (output: *Output, request: *const Request) void,
};

/// The reply. What the visitor does not take right away is kept for later.
pub const Output = struct {
    fd: posix.fd_t,
    rest: ?[]u8 = null,
    sent: usize = 0,
    broken: bool = false,

    pub fn send(self: *Output, data: []const u8) void {
        var left = data;
        if (self.rest == null) left = self.push(data);
        if (left.len == 0 or self.broken) return;
        const old = if (self.rest) |rest| rest[self.sent..] else "";
        const next = std.heap.page_allocator.alloc(u8, old.len + left.len) catch {
            self.broken = true;
            return;
        };
        @memcpy(next[0..old.len], old);
        @memcpy(next[old.len..], left);
        self.free();
        self.rest = next;
    }

    /// Sends as much as possible now and returns the rest.
    fn push(self: *Output, data: []const u8) []const u8 {
        var left = data;
        while (left.len > 0 and !self.broken) {
            const n = posix.send(self.fd, left, posix.MSG.NOSIGNAL | posix.MSG.DONTWAIT) catch |err| {
                if (err != error.WouldBlock) self.broken = true;
                return left;
            };
            left = left[n..];
        }
        return left;
    }

    /// Goes on with what was kept. True when there is nothing left.
    fn flush(self: *Output) bool {
        const rest = self.rest orelse return true;
        self.sent = rest.len - self.push(rest[self.sent..]).len;
        if (self.sent < rest.len) return false;
        self.free();
        return true;
    }

    fn free(self: *Output) void {
        if (self.rest) |rest| std.heap.page_allocator.free(rest);
        self.rest = null;
        self.sent = 0;
    }
};

const State = enum { free, head, form, upload, sending, goodbye };

const Connection = struct {
    state: State,
    address: u32,
    started: i64,
    deadline: i64,
    /// The head and a form.
    buffer: [max_head + max_form]u8,
    /// Bytes in the buffer, or in the upload.
    len: usize,
    /// Length of the head with the empty line after it.
    head_len: usize,
    request: Request,
    upload: ?[]u8,
    output: Output,
    /// The visitor may still be sending something that nobody reads.
    unread: bool,

    fn open(self: *Connection, fd: posix.fd_t, address: u32, now: i64) void {
        self.state = .head;
        self.address = address;
        self.started = now;
        self.deadline = now + head_time;
        self.len = 0;
        self.request = .{};
        self.upload = null;
        self.output = .{ .fd = fd };
        self.unread = false;
    }

    fn close(self: *Connection) void {
        posix.close(self.output.fd);
        self.output.free();
        self.freeUpload();
        self.state = .free;
    }

    fn freeUpload(self: *Connection) void {
        if (self.upload) |upload| std.heap.page_allocator.free(upload);
        self.upload = null;
    }

    fn receive(self: *Connection, site: *const Site) void {
        const space: []u8 = switch (self.state) {
            .head => self.buffer[self.len..max_head],
            .form => self.buffer[self.len .. self.head_len + self.request.content_length],
            .upload => self.upload.?[self.len..],
            // Thrown away.
            .goodbye => &self.buffer,
            .free, .sending => return,
        };
        const n = posix.recv(self.output.fd, space, posix.MSG.DONTWAIT) catch |err| {
            if (err != error.WouldBlock) self.close();
            return;
        };
        if (n == 0) return self.close();
        if (self.state == .goodbye) return;
        self.len += n;
        if (self.state == .head) self.readHead(site);
        // The body may have come with the head.
        if (self.state == .form and self.len == self.head_len + self.request.content_length) {
            self.answer(site, self.buffer[self.head_len..self.len]);
        } else if (self.state == .upload and self.len == self.upload.?.len) {
            self.answer(site, self.upload.?);
        }
    }

    fn readHead(self: *Connection, site: *const Site) void {
        const text = self.buffer[0..self.len];
        if (!plausible(text)) return self.refuse("400 Bad Request");
        const end = std.mem.indexOf(u8, text, "\r\n\r\n") orelse {
            if (self.len == max_head) self.refuse("431 Request Header Fields Too Large");
            return;
        };
        self.head_len = end + 4;
        self.request = parseHead(text[0..end]) orelse return self.refuse("400 Bad Request");
        const length = self.request.content_length;
        if (std.mem.eql(u8, self.request.method, "POST") and std.mem.eql(u8, self.request.path, site.upload_path)) {
            if (!site.mayUpload(&self.request)) return self.refuse("403 Forbidden");
            if (length > site.max_upload) {
                self.request.too_large = true;
                self.unread = true;
                return self.answer(site, "");
            }
            // One at a time: there is not much memory.
            for (&connections) |*other| if (other.state == .upload) return self.refuse("503 Service Unavailable");
            const upload = std.heap.page_allocator.alloc(u8, length) catch return self.refuse("503 Service Unavailable");
            const first = text[self.head_len..][0..@min(length, self.len - self.head_len)];
            @memcpy(upload[0..first.len], first);
            self.upload = upload;
            self.len = first.len;
            self.state = .upload;
            self.deadline = util.nowMs() + upload_time;
            return;
        }
        if (length > max_form) return self.refuse("413 Payload Too Large");
        self.len = @min(self.len, self.head_len + length);
        self.state = .form;
        self.deadline = util.nowMs() + head_time;
    }

    fn answer(self: *Connection, site: *const Site, body: []const u8) void {
        self.request.body = body;
        site.answer(&self.output, &self.request);
        self.finish();
    }

    fn refuse(self: *Connection, status: []const u8) void {
        var buffer: [256]u8 = undefined;
        const text = std.fmt.bufPrint(&buffer, "HTTP/1.1 {s}\r\nContent-Type: text/plain\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}\n", .{ status, status.len + 1, status }) catch unreachable;
        self.output.send(text);
        self.unread = true;
        self.finish();
    }

    fn finish(self: *Connection) void {
        self.freeUpload();
        self.state = .sending;
        self.deadline = util.nowMs() + send_time;
        self.sendMore();
    }

    fn sendMore(self: *Connection) void {
        const before = self.output.sent;
        const done = self.output.flush();
        if (self.output.broken) return self.close();
        if (!done) {
            if (self.output.sent > before) self.deadline = util.nowMs() + send_time;
            return;
        }
        if (!self.unread) return self.close();
        // Closing now would throw the reply away while the visitor still sends.
        posix.shutdown(self.output.fd, .send) catch return self.close();
        self.state = .goodbye;
        self.deadline = util.nowMs() + goodbye_time;
    }
};

var connections: [16]Connection = undefined;

/// A free place. When all are taken, the visitor who has the most of them loses
/// the oldest one.
fn findPlace() *Connection {
    for (&connections) |*connection| if (connection.state == .free) return connection;
    var chosen: *Connection = undefined;
    var most: usize = 0;
    for (&connections) |*connection| {
        // There is never more than one of these.
        if (connection.state == .upload) continue;
        var count: usize = 0;
        for (&connections) |*other| count += @intFromBool(other.address == connection.address);
        if (count > most or (count == most and connection.started < chosen.started)) {
            chosen = connection;
            most = count;
        }
    }
    chosen.close();
    return chosen;
}

fn acceptNew(listen_fd: posix.fd_t) void {
    for (0..connections.len) |_| {
        var address: linux.sockaddr.in = undefined;
        var length: posix.socklen_t = @sizeOf(linux.sockaddr.in);
        const fd = posix.accept(listen_fd, @ptrCast(&address), &length, posix.SOCK.CLOEXEC | posix.SOCK.NONBLOCK) catch |err| {
            if (err != error.WouldBlock and err != error.ConnectionAborted) util.sleepMs(100);
            return;
        };
        findPlace().open(fd, address.addr, util.nowMs());
    }
}

/// Waits until something happens, at most until `limit`, and handles it.
fn step(listen_fd: posix.fd_t, site: *const Site, limit: ?i64) void {
    var fds: [connections.len + 1]posix.pollfd = undefined;
    fds[connections.len] = .{ .fd = listen_fd, .events = posix.POLL.IN, .revents = 0 };
    var next = limit;
    for (&connections, fds[0..connections.len]) |*connection, *entry| {
        entry.* = .{ .fd = -1, .events = 0, .revents = 0 };
        if (connection.state == .free) continue;
        entry.fd = connection.output.fd;
        entry.events = if (connection.state == .sending) posix.POLL.OUT else posix.POLL.IN;
        next = @min(next orelse connection.deadline, connection.deadline);
    }
    const wait: i32 = if (next) |time| @intCast(std.math.clamp(time - util.nowMs(), 0, 60000)) else -1;
    _ = posix.poll(&fds, wait) catch return util.sleepMs(100);
    for (&connections, fds[0..connections.len]) |*connection, entry| {
        if (entry.fd < 0) continue;
        if (entry.revents != 0) {
            if (connection.state == .sending) connection.sendMore() else connection.receive(site);
        } else if (util.nowMs() >= connection.deadline) connection.close();
    }
    if (fds[connections.len].revents != 0) acceptNew(listen_fd);
}

pub fn serve(listen_fd: posix.fd_t, site: *const Site) !noreturn {
    const flags = try posix.fcntl(listen_fd, posix.F.GETFL, 0);
    _ = try posix.fcntl(listen_fd, posix.F.SETFL, flags | @as(u32, @bitCast(posix.O{ .NONBLOCK = true })));
    for (&connections) |*connection| connection.state = .free;
    while (true) step(listen_fd, site, null);
}

// Reading requests

/// False as soon as the first bytes cannot be the start of a request.
fn plausible(text: []const u8) bool {
    const line_end = std.mem.indexOfScalar(u8, text, '\n');
    const line = text[0 .. line_end orelse text.len];
    const method = line[0 .. std.mem.indexOfScalar(u8, line, ' ') orelse line.len];
    if (method.len > 8) return false;
    for (method) |c| if (!std.ascii.isUpper(c)) return false;
    if (line_end == null) return true;
    return std.mem.endsWith(u8, line, " HTTP/1.1\r") or std.mem.endsWith(u8, line, " HTTP/1.0\r");
}

fn parseHead(text: []const u8) ?Request {
    const line_end = std.mem.indexOf(u8, text, "\r\n") orelse text.len;
    var parts = std.mem.tokenizeScalar(u8, text[0..line_end], ' ');
    var request: Request = .{};
    request.method = parts.next() orelse return null;
    const target = parts.next() orelse return null;
    if (target[0] != '/') return null;
    const question = std.mem.indexOfScalar(u8, target, '?') orelse target.len;
    request.path = target[0..question];
    request.query = if (question < target.len) target[question + 1 ..] else "";
    const headers = text[@min(line_end + 2, text.len)..];
    if (headerValue(headers, "Cookie")) |cookies| request.sid = cookieValue(cookies, "sid");
    request.content_type = headerValue(headers, "Content-Type") orelse "";
    request.content_length = std.fmt.parseInt(usize, headerValue(headers, "Content-Length") orelse "0", 10) catch return null;
    return request;
}

fn headerValue(headers: []const u8, name: []const u8) ?[]const u8 {
    var lines = std.mem.splitSequence(u8, headers, "\r\n");
    while (lines.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        if (std.ascii.eqlIgnoreCase(line[0..colon], name)) return std.mem.trim(u8, line[colon + 1 ..], " \t");
    }
    return null;
}

fn cookieValue(cookies: []const u8, name: []const u8) ?[]const u8 {
    var parts = std.mem.splitScalar(u8, cookies, ';');
    while (parts.next()) |raw| {
        const part = std.mem.trim(u8, raw, " ");
        if (part.len > name.len and std.mem.startsWith(u8, part, name) and part[name.len] == '=') return part[name.len + 1 ..];
    }
    return null;
}

fn hexDigit(c: u8) ?u8 {
    return std.fmt.charToDigit(c, 16) catch null;
}

/// Finds and decodes a field of an x-www-form-urlencoded body.
pub fn formValue(body: []const u8, name: []const u8, out: []u8) ?[]const u8 {
    var pairs = std.mem.splitScalar(u8, body, '&');
    while (pairs.next()) |pair| {
        const equals = std.mem.indexOfScalar(u8, pair, '=') orelse pair.len;
        if (!std.mem.eql(u8, pair[0..equals], name)) continue;
        const raw = if (equals < pair.len) pair[equals + 1 ..] else "";
        var n: usize = 0;
        var i: usize = 0;
        while (i < raw.len) : (i += 1) {
            if (n == out.len) return null;
            var c = raw[i];
            if (c == '+') {
                c = ' ';
            } else if (c == '%' and i + 2 < raw.len) {
                const high = hexDigit(raw[i + 1]) orelse return null;
                const low = hexDigit(raw[i + 2]) orelse return null;
                c = high * 16 + low;
                i += 2;
            }
            out[n] = c;
            n += 1;
        }
        return out[0..n];
    }
    return null;
}

/// Splits multipart/form-data and returns the named part.
pub fn multipartPart(body: []const u8, boundary: []const u8, name: []const u8) ?[]const u8 {
    var delimiter_buffer: [80]u8 = undefined;
    const delimiter = std.fmt.bufPrint(&delimiter_buffer, "\r\n--{s}", .{boundary}) catch return null;
    if (body.len < delimiter.len or !std.mem.startsWith(u8, body, delimiter[2..])) return null;
    var rest = body[delimiter.len - 2 ..];
    while (true) {
        if (std.mem.startsWith(u8, rest, "--")) return null;
        if (!std.mem.startsWith(u8, rest, "\r\n")) return null;
        rest = rest[2..];
        const header_end = std.mem.indexOf(u8, rest, "\r\n\r\n") orelse return null;
        const headers = rest[0..header_end];
        const content = rest[header_end + 4 ..];
        const end = std.mem.indexOf(u8, content, delimiter) orelse return null;
        var pattern: [80]u8 = undefined;
        const wanted = std.fmt.bufPrint(&pattern, "name=\"{s}\"", .{name}) catch return null;
        if (std.mem.indexOf(u8, headers, wanted) != null) return content[0..end];
        rest = content[end + delimiter.len ..];
    }
}

pub fn boundaryOf(content_type: []const u8) ?[]const u8 {
    const at = std.mem.indexOf(u8, content_type, "boundary=") orelse return null;
    var value = content_type[at + "boundary=".len ..];
    if (std.mem.indexOfScalar(u8, value, ';')) |end| value = value[0..end];
    value = std.mem.trim(u8, value, " \"");
    if (value.len == 0 or value.len > 70) return null;
    return value;
}

test formValue {
    var out: [64]u8 = undefined;
    try std.testing.expectEqualStrings("My network", formValue("a=1&ssid=My+network&b=2", "ssid", &out).?);
    try std.testing.expectEqualStrings("æ&=", formValue("x=%C3%A6%26%3D", "x", &out).?);
    try std.testing.expect(formValue("x=1", "y", &out) == null);
}

test multipartPart {
    const body = "--XYZ\r\nContent-Disposition: form-data; name=\"csrf\"\r\n\r\nabc\r\n--XYZ\r\nContent-Disposition: form-data; name=\"firmware\"; filename=\"f.bin\"\r\nContent-Type: application/octet-stream\r\n\r\nDATA\r\n--XYZ--\r\n";
    try std.testing.expectEqualStrings("abc", multipartPart(body, "XYZ", "csrf").?);
    try std.testing.expectEqualStrings("DATA", multipartPart(body, "XYZ", "firmware").?);
}

test "what can be a request" {
    for ([_][]const u8{ "G", "GET ", "GET / HTT", "GET / HTTP/1.1\r\nHost: x", "POST /login HTTP/1.0\r\n" }) |good| {
        try std.testing.expect(plausible(good));
    }
    for ([_][]const u8{ "\x16\x03\x01", "\r\n", "get / HTTP/1.1\r\n", "SSH-2.0-x", "GET /\r\n", "GET / HTTP/1.1\n", "ABCDEFGHIJ" }) |bad| {
        try std.testing.expect(!plausible(bad));
    }
    const request = parseHead("POST /a?b=c HTTP/1.1\r\nCookie: x=1; sid=abc\r\nContent-Length: 7").?;
    try std.testing.expectEqualStrings("/a", request.path);
    try std.testing.expectEqualStrings("b=c", request.query);
    try std.testing.expectEqualStrings("abc", request.sid.?);
    try std.testing.expectEqual(@as(usize, 7), request.content_length);
    try std.testing.expect(parseHead("GET http://x/ HTTP/1.1") == null);
    try std.testing.expect(parseHead("GET / HTTP/1.1\r\nContent-Length: -1") == null);
}

/// A server on this computer, and visitors to it.
const Trial = struct {
    listen_fd: posix.fd_t,
    address: linux.sockaddr.in,

    const site: Site = .{ .upload_path = "/upload", .max_upload = 100000, .mayUpload = mayUpload, .answer = answerTrial };
    const large = "0123456789abcdef" ** (64 * 1024);

    fn mayUpload(request: *const Request) bool {
        return request.sid != null;
    }

    fn answerTrial(output: *Output, request: *const Request) void {
        if (std.mem.eql(u8, request.path, "/large")) return output.send(large);
        var buffer: [128]u8 = undefined;
        output.send(std.fmt.bufPrint(&buffer, "{s} {d} {s}", .{ request.path, request.body.len, if (request.too_large) "too large" else "ok" }) catch unreachable);
    }

    fn init() !Trial {
        const fd = try posix.socket(linux.AF.INET, posix.SOCK.STREAM | posix.SOCK.NONBLOCK, 0);
        var self: Trial = .{ .listen_fd = fd, .address = std.mem.zeroes(linux.sockaddr.in) };
        self.address.family = linux.AF.INET;
        self.address.addr = std.mem.nativeToBig(u32, 0x7f000001);
        var length: posix.socklen_t = @sizeOf(linux.sockaddr.in);
        try posix.bind(fd, @ptrCast(&self.address), length);
        try posix.getsockname(fd, @ptrCast(&self.address), &length);
        try posix.listen(fd, 64);
        for (&connections) |*connection| connection.state = .free;
        return self;
    }

    fn deinit(self: *Trial) void {
        for (&connections) |*connection| if (connection.state != .free) connection.close();
        posix.close(self.listen_fd);
    }

    fn run(self: *Trial, ms: i64) void {
        const end = util.nowMs() + ms;
        while (util.nowMs() < end) step(self.listen_fd, &site, end);
    }

    fn visit(self: *Trial, text: []const u8) !posix.fd_t {
        const fd = try posix.socket(linux.AF.INET, posix.SOCK.STREAM, 0);
        try posix.connect(fd, @ptrCast(&self.address), @sizeOf(linux.sockaddr.in));
        if (text.len > 0) _ = try posix.send(fd, text, posix.MSG.NOSIGNAL);
        self.run(20);
        return fd;
    }

    /// Everything the server sends until it closes the connection.
    fn read(self: *Trial, fd: posix.fd_t, buffer: []u8) ![]const u8 {
        defer posix.close(fd);
        var len: usize = 0;
        const end = util.nowMs() + 3000;
        while (util.nowMs() < end) {
            const n = posix.recv(fd, buffer[len..], posix.MSG.DONTWAIT) catch |err| {
                if (err != error.WouldBlock) return err;
                self.run(5);
                continue;
            };
            if (n == 0) return buffer[0..len];
            len += n;
        }
        return error.Timeout;
    }

    fn expect(self: *Trial, request: []const u8, reply: []const u8) !void {
        var buffer: [512]u8 = undefined;
        try std.testing.expectEqualStrings(reply, try self.read(try self.visit(request), &buffer));
    }
};

test "one visitor cannot keep the others waiting" {
    var trial = try Trial.init();
    defer trial.deinit();
    const hello = "GET /hello HTTP/1.1\r\n\r\n";
    try trial.expect(hello, "/hello 0 ok");
    // Silent, slow and unfinished visitors, more than there are places.
    var slow: [40]posix.fd_t = undefined;
    for (&slow, 0..) |*fd, i| fd.* = try trial.visit(switch (i % 3) {
        0 => "",
        1 => "GET / HT",
        else => "POST /form HTTP/1.1\r\nContent-Length: 10\r\n\r\nabc",
    });
    const start = util.nowMs();
    try trial.expect(hello, "/hello 0 ok");
    try std.testing.expect(util.nowMs() - start < 1000);
    // The latest of them were not thrown out and can finish.
    _ = try posix.send(slow[38], "defghij", posix.MSG.NOSIGNAL);
    var buffer: [128]u8 = undefined;
    try std.testing.expectEqualStrings("/form 10 ok", try trial.read(slow[38], &buffer));
    for (slow, 0..) |fd, i| if (i != 38) posix.close(fd);
}

test "what is not HTTP is turned away at once" {
    var trial = try Trial.init();
    defer trial.deinit();
    var buffer: [512]u8 = undefined;
    for ([_][]const u8{ "\x16\x03\x01\x02\x00", "\r\n\r\n", "HELP\r\n", "GET / HTTP/1.1\r\nContent-Length: x\r\n\r\n" }) |bad| {
        const fd = try trial.visit(bad);
        const n = try posix.recv(fd, &buffer, posix.MSG.DONTWAIT);
        try std.testing.expect(std.mem.startsWith(u8, buffer[0..n], "HTTP/1.1 400 Bad Request\r\n"));
        posix.close(fd);
    }
    const long = try trial.read(try trial.visit("GET /" ++ "a" ** 5000), &buffer);
    try std.testing.expect(std.mem.startsWith(u8, long, "HTTP/1.1 431 "));
    const form = try trial.read(try trial.visit("POST /form HTTP/1.1\r\nContent-Length: 9000\r\n\r\n"), &buffer);
    try std.testing.expect(std.mem.startsWith(u8, form, "HTTP/1.1 413 "));
}

test "uploads and long replies" {
    var trial = try Trial.init();
    defer trial.deinit();
    var buffer: [512]u8 = undefined;
    const head = "POST /upload HTTP/1.1\r\nCookie: sid=a\r\nContent-Length: ";
    const refused = try trial.read(try trial.visit("POST /upload HTTP/1.1\r\nContent-Length: 50000\r\n\r\n"), &buffer);
    try std.testing.expect(std.mem.startsWith(u8, refused, "HTTP/1.1 403 "));
    try trial.expect(head ++ "100001\r\n\r\n", "/upload 0 too large");
    try trial.expect(head ++ "0\r\n\r\n", "/upload 0 ok");

    const upload = try trial.visit(head ++ "50000\r\n\r\n" ++ "x" ** 10000);
    // Only one at a time, and everything else goes on meanwhile.
    const second = try trial.read(try trial.visit(head ++ "50000\r\n\r\n"), &buffer);
    try std.testing.expect(std.mem.startsWith(u8, second, "HTTP/1.1 503 "));
    try trial.expect("GET /hello HTTP/1.1\r\n\r\n", "/hello 0 ok");
    _ = try posix.send(upload, "x" ** 40000, posix.MSG.NOSIGNAL);
    try std.testing.expectEqualStrings("/upload 50000 ok", try trial.read(upload, &buffer));

    const slow = try trial.visit("GET /large HTTP/1.1\r\n\r\n");
    try trial.expect("GET /hello HTTP/1.1\r\n\r\n", "/hello 0 ok");
    const all = try std.testing.allocator.alloc(u8, Trial.large.len + 1);
    defer std.testing.allocator.free(all);
    try std.testing.expect(std.mem.eql(u8, Trial.large, try trial.read(slow, all)));
}

//! Web interface on port 80. Runs as an unprivileged user; init passes the
//! listening socket as fd 3 and does everything that needs root.
//!
//! Security: no default password (the first visit sets one), PBKDF2 hashes
//! kept by init, session cookies with HttpOnly and SameSite=Strict, a CSRF
//! token in every form, login rate limiting and a strict CSP. The only script
//! is on the page that waits for a restart.

const std = @import("std");
const posix = std.posix;
const linux = std.os.linux;
const util = @import("util.zig");
const config = @import("config.zig");
const ctrl = @import("ctrl.zig");
const http = @import("http.zig");
const image = @import("image.zig");
const init = @import("init.zig");
const Lockout = @import("lockout.zig").Lockout;
const net = @import("net.zig");
const scan = @import("scan.zig");
const ssh = @import("ssh.zig");

const Text = util.Text;
const Request = http.Request;
const formValue = http.formValue;

const Session = struct {
    token: [32]u8 = undefined,
    csrf: [32]u8 = undefined,
    last: i64 = 0,
    used: bool = false,
    authed: bool = false,
};

var sessions: [8]Session = [_]Session{.{}} ** 8;
var lockout: Lockout = .{};

const session_idle_ms = 30 * 60 * 1000;

fn randomHex(out: *[32]u8) void {
    var bytes: [16]u8 = undefined;
    std.crypto.random.bytes(&bytes);
    out.* = std.fmt.bytesToHex(bytes, .lower);
}

fn findSession(token: ?[]const u8, now: i64) ?*Session {
    const value = token orelse return null;
    if (value.len != 32) return null;
    for (&sessions) |*session| {
        if (!session.used) continue;
        if (now - session.last > session_idle_ms) {
            session.used = false;
            continue;
        }
        if (std.crypto.timing_safe.eql([32]u8, session.token, value[0..32].*)) {
            session.last = now;
            return session;
        }
    }
    return null;
}

fn newSession(authed: bool, now: i64) *Session {
    var chosen: *Session = &sessions[0];
    for (&sessions) |*session| {
        if (!session.used or now - session.last > session_idle_ms) {
            chosen = session;
            break;
        }
        // Prefer replacing anonymous sessions, then the oldest one.
        if (chosen.authed and !session.authed) chosen = session else if (chosen.authed == session.authed and session.last < chosen.last) chosen = session;
    }
    chosen.* = .{ .used = true, .authed = authed, .last = now };
    randomHex(&chosen.token);
    randomHex(&chosen.csrf);
    return chosen;
}

// Replies

const Context = struct {
    output: *http.Output,
    now: i64,
    session: ?*Session = null,
    set_cookie: bool = false,
    clear_cookie: bool = false,
    /// Extra header lines of the page.
    extra: []const u8 = "",
    /// The page uses /wait.js.
    script: bool = false,
};

const security_headers =
    "Content-Security-Policy: default-src 'none'; style-src 'self'; img-src 'self'; form-action 'self'; frame-ancestors 'none'; base-uri 'none'";
const script_headers = "; script-src 'self'; connect-src 'self'";
const other_headers = "\r\n" ++
    "X-Content-Type-Options: nosniff\r\nX-Frame-Options: DENY\r\nReferrer-Policy: no-referrer\r\nCache-Control: no-store\r\n";

fn head(ctx: *Context, text: *Text, status: []const u8, content_type: []const u8, length: usize) void {
    text.print("HTTP/1.1 {s}\r\nContent-Type: {s}\r\nContent-Length: {d}\r\nConnection: close\r\n" ++ security_headers, .{ status, content_type, length });
    if (ctx.script) text.add(script_headers);
    text.add(other_headers);
    text.add(ctx.extra);
    if (ctx.clear_cookie) {
        text.add("Set-Cookie: sid=; Path=/; HttpOnly; SameSite=Strict; Max-Age=0\r\n");
    } else if (ctx.set_cookie) {
        if (ctx.session) |session| text.print("Set-Cookie: sid={s}; Path=/; HttpOnly; SameSite=Strict\r\n", .{&session.token});
    }
}

fn respond(ctx: *Context, status: []const u8, content_type: []const u8, body: []const u8) void {
    var buffer: [1024]u8 = undefined;
    var text: Text = .{ .buffer = &buffer };
    head(ctx, &text, status, content_type, body.len);
    text.add("\r\n");
    ctx.output.send(text.slice());
    ctx.output.send(body);
}

fn redirect(ctx: *Context, location: []const u8) void {
    var buffer: [1024]u8 = undefined;
    var text: Text = .{ .buffer = &buffer };
    head(ctx, &text, "303 See Other", "text/plain", 0);
    text.print("Location: {s}\r\n\r\n", .{location});
    ctx.output.send(text.slice());
}

fn escape(text: *Text, value: []const u8) void {
    for (value) |c| switch (c) {
        '&' => text.add("&amp;"),
        '<' => text.add("&lt;"),
        '>' => text.add("&gt;"),
        '"' => text.add("&quot;"),
        '\'' => text.add("&#39;"),
        else => text.add(&.{c}),
    };
}

// Talking to init

fn askInit(command: []const u8, buffer: []u8) ?[]const u8 {
    return ctrl.request(command, buffer) catch null;
}

fn initValue(reply: []const u8, key: []const u8) []const u8 {
    return ctrl.value(reply, key) orelse "";
}

/// How the system was started, from init's last reply: "flash", "ram" or
/// "rescue-REASON".
var start_buffer: [32]u8 = undefined;
var start_len: usize = 0;
/// Wi-Fi still has the public password of the setup network.
var public_key = false;

const Mode = enum { ap, repeater, client, rescue };
/// Where the switch on the device is.
var mode: Mode = .ap;

fn startState() []const u8 {
    return start_buffer[0..start_len];
}

fn noteStart(settings: []const u8) void {
    const value = initValue(settings, "start");
    start_len = @min(value.len, start_buffer.len);
    @memcpy(start_buffer[0..start_len], value[0..start_len]);
    public_key = std.mem.eql(u8, initValue(settings, "public_key"), "yes");
    mode = std.meta.stringToEnum(Mode, initValue(settings, "mode")) orelse .ap;
}

const Page = struct { path: []const u8, name: []const u8 };
const pages = [_]Page{
    .{ .path = "/", .name = "Status" },
    .{ .path = "/wifi", .name = "Wi-Fi" },
    .{ .path = "/uplink", .name = "Router" },
    .{ .path = "/ssh", .name = "SSH" },
    .{ .path = "/system", .name = "System" },
    .{ .path = "/log", .name = "Log" },
};

/// Pages for something that the device does not do in this mode. The router can
/// be chosen in every mode, to have it ready before the switch is moved.
fn hidden(path: []const u8) bool {
    return mode == .client and std.mem.eql(u8, path, "/wifi");
}

/// Explains rescue mode and a system that runs from RAM on every page.
fn startNotice() ?[]const u8 {
    const state = startState();
    const eql = std.mem.eql;
    if (eql(u8, state, "ram")) return "Running from memory. Nothing is written to the device, and settings are lost when the power is switched off. Upload the firmware under System to install it.";
    if (eql(u8, state, "rescue-rootfs")) return "Rescue mode: the firmware on the device is damaged. Upload it again under System.";
    if (eql(u8, state, "rescue-crashes")) return "Rescue mode: the device has failed to start several times. Restart it, or upload the firmware again under System.";
    if (eql(u8, state, "rescue-button")) return "Rescue mode: started with the button. Restart for normal use, or upload a firmware under System.";
    if (eql(u8, state, "rescue-flash")) return "Rescue mode: the flash chip was not found.";
    return null;
}

// Pages

const css =
    \\body{font-family:system-ui,-apple-system,"Segoe UI",sans-serif;margin:0;background:#f3f4f6;color:#1f2430}
    \\header{background:#1f2430;color:#fff;padding:14px 20px}
    \\header h1{font-size:18px;margin:0}
    \\header h1 span{font-size:14px;font-weight:400;color:#c9d1e0;margin-left:10px;white-space:nowrap}
    \\nav{margin-top:8px}
    \\nav a,nav button{color:#c9d1e0;margin-right:16px;white-space:nowrap;display:inline-block;line-height:1.7;text-decoration:none;background:none;border:0;font:inherit;cursor:pointer;padding:0}
    \\nav a:hover,nav button:hover{color:#fff}
    \\nav form{display:inline}
    \\main{max-width:640px;margin:20px auto;padding:0 16px}
    \\section{background:#fff;border-radius:8px;padding:16px 20px;margin-bottom:16px;box-shadow:0 1px 2px rgba(0,0,0,.12)}
    \\h2{font-size:16px;margin:0 0 12px}
    \\p{line-height:1.45}
    \\label{display:block;margin:12px 0 4px;font-weight:600}
    \\label.check{display:flex;gap:8px;align-items:center;font-weight:400}
    \\input[type=text],input[type=password],select{width:100%;box-sizing:border-box;padding:8px;border:1px solid #c4c9d2;border-radius:6px;font:inherit}
    \\button.primary,button.danger{margin-top:14px;color:#fff;border:0;border-radius:6px;padding:9px 16px;font:inherit;cursor:pointer}
    \\button.primary{background:#2d6bd8}button.danger{background:#c03838}button.plain{margin-top:10px;background:none;border:1px solid #c4c9d2;border-radius:6px;padding:8px 14px;font:inherit;cursor:pointer}
    \\table{border-collapse:collapse;width:100%}td{padding:7px 4px;border-bottom:1px solid #eceef1}td:first-child{color:#5a6274;width:42%}
    \\section.notice{background:#fff4d6}
    \\td b.dot{display:inline-block;width:10px;height:10px;border-radius:5px;margin-right:8px;background:#c4c9d2}
    \\td b.on{background:#2fa84f}td b.blinking{background:#2fa84f;animation:blink 1s step-end infinite}
    \\@keyframes blink{50%{background:#c4c9d2}}
    \\label.net{display:flex;gap:10px;align-items:center;font-weight:400;margin:0;padding:10px 4px;border-bottom:1px solid #eceef1}
    \\label.net b{display:block;overflow-wrap:anywhere}label.net small{display:block;color:#5a6274;font-size:14px;margin-top:2px}
    \\.bar{height:10px;border-radius:5px;background:#e3e6eb;overflow:hidden}
    \\.bar i{display:block;height:100%;width:0;background:#2d6bd8;animation:fill 8s linear forwards}
    \\.bar.restart i{animation-duration:45s}.bar.upgrade i{animation-duration:120s}
    \\@keyframes fill{to{width:97%}}
    \\pre{font-size:12px;line-height:1.5;white-space:pre-wrap;overflow-wrap:anywhere;margin:0}
    \\li{line-height:1.45;margin-bottom:6px}
    \\code{overflow-wrap:anywhere}
    \\td form{float:right}td code{line-height:30px}td button.plain{margin:0;padding:4px 10px}
    \\.ok{color:#18753a}.err{color:#c03838}.note{color:#5a6274;font-size:14px}
;

fn pageStart(text: *Text, ctx: *Context, title: []const u8) void {
    text.add("<!DOCTYPE html><html lang=\"en\"><head><meta charset=\"utf-8\"><meta name=\"viewport\" content=\"width=device-width,initial-scale=1\"><title>");
    escape(text, title);
    text.add(" – Jensen AL2400AC</title><link rel=\"stylesheet\" href=\"/style.css\"></head><body><header><h1>Jensen AL2400AC");
    const authed = if (ctx.session) |session| session.authed else false;
    if (authed) text.print("<span>{s}</span>", .{modeName(@tagName(mode))});
    text.add("</h1>");
    if (ctx.session) |session| if (authed) {
        text.add("<nav>");
        for (pages) |page| {
            if (!hidden(page.path)) text.print("<a href=\"{s}\">{s}</a>", .{ page.path, page.name });
        }
        text.print("<form method=\"post\" action=\"/logout\"><input type=\"hidden\" name=\"csrf\" value=\"{s}\"><button>Log out</button></form></nav>", .{&session.csrf});
    };
    text.add("</header><main>");
    if (startNotice()) |notice| text.print("<section class=\"notice\">{s}</section>", .{notice});
    if (public_key) {
        text.add("<section class=\"notice\">The Wi-Fi password is one that anyone can look up. Choose your own under Wi-Fi");
        text.add(if (hidden("/wifi")) " when the switch on the device is set to access point or repeater.</section>" else ".</section>");
    }
}

fn pageEnd(text: *Text) void {
    text.add("</main></body></html>");
}

fn csrfField(text: *Text, ctx: *Context) void {
    if (ctx.session) |session| text.print("<input type=\"hidden\" name=\"csrf\" value=\"{s}\">", .{&session.csrf});
}

fn message(text: *Text, ok: bool, value: []const u8) void {
    text.print("<p class=\"{s}\">", .{if (ok) "ok" else "err"});
    escape(text, value);
    text.add("</p>");
}

fn sendPage(ctx: *Context, text: *Text) void {
    pageEnd(text);
    respond(ctx, if (text.overflow) "500 Internal Server Error" else "200 OK", "text/html; charset=utf-8", text.slice());
}

fn simplePage(ctx: *Context, title: []const u8, body: []const u8, ok: bool) void {
    var buffer: [8192]u8 = undefined;
    var text: Text = .{ .buffer = &buffer };
    pageStart(&text, ctx, title);
    text.add("<section>");
    message(&text, ok, body);
    text.add("<p><a href=\"/\">Back</a></p></section>");
    sendPage(ctx, &text);
}

fn hiddenPage(ctx: *Context) void {
    simplePage(ctx, "Wi-Fi", "The switch on the device is set to client. The device then has no Wi-Fi network of its own, so there is nothing to set here. Your Wi-Fi settings are kept. Move the switch to access point or repeater to see them.", true);
}

/// Asks the device until it answers after a restart.
const wait_script =
    \\(function () {
    \\  var page = document.getElementById('wait');
    \\  var boot = page.getAttribute('data-boot');
    \\  var late = Date.now() + page.getAttribute('data-late') * 1000;
    \\  function again() {
    \\    if (Date.now() > late) document.getElementById('late').hidden = false;
    \\    setTimeout(ask, 2000);
    \\  }
    \\  function ask() {
    \\    var stop = new AbortController();
    \\    var timer = setTimeout(function () { stop.abort(); }, 4000);
    \\    fetch('/alive', { cache: 'no-store', signal: stop.signal })
    \\      .then(function (reply) { return reply.text(); })
    \\      .then(function (text) {
    \\        clearTimeout(timer);
    \\        if (text.trim() === boot) again(); else location.href = '/';
    \\      })
    \\      .catch(function () { clearTimeout(timer); again(); });
    \\  }
    \\  again();
    \\})();
    \\
;

/// Another value after every start.
fn bootId(buffer: []u8) []const u8 {
    return util.readTrimmed("/proc/sys/kernel/random/boot_id", buffer) catch "";
}

const Wait = enum { restart, upgrade };

fn waitPage(ctx: *Context, title: []const u8, body: []const u8, kind: Wait) void {
    ctx.script = true;
    var buffer: [8192]u8 = undefined;
    var text: Text = .{ .buffer = &buffer };
    pageStart(&text, ctx, title);
    text.print("<section><h2>{s}</h2>", .{title});
    message(&text, true, body);
    text.print("<div class=\"bar {s}\"><i></i></div>", .{@tagName(kind)});
    var id: [64]u8 = undefined;
    text.print("<p id=\"wait\" class=\"note\" data-boot=\"{s}\" data-late=\"{d}\">This page continues by itself when the device is ready. If you use its Wi-Fi, you may have to join it again.</p>", .{ bootId(&id), @as(u32, if (kind == .upgrade) 360 else 150) });
    text.add("<p id=\"late\" class=\"err\" hidden>The device has not answered yet. Check that you are on the same network. Your router may also have given it a new address.</p>");
    text.add("<noscript><p>Open the page again in two minutes.</p></noscript><script src=\"/wait.js\"></script></section>");
    sendPage(ctx, &text);
}

fn setupPage(ctx: *Context, error_text: ?[]const u8) void {
    var buffer: [8192]u8 = undefined;
    var text: Text = .{ .buffer = &buffer };
    pageStart(&text, ctx, "Set-up");
    text.add("<section><h2>Welcome</h2><p>Choose an admin password for this page. It needs at least 8 characters.</p>");
    if (error_text) |value| message(&text, false, value);
    text.add("<form method=\"post\" action=\"/setup\">");
    csrfField(&text, ctx);
    text.add("<label for=\"pw\">Password</label><input type=\"password\" id=\"pw\" name=\"pw\" minlength=\"8\" maxlength=\"64\" autocomplete=\"new-password\" required>");
    text.add("<label for=\"pw2\">Repeat password</label><input type=\"password\" id=\"pw2\" name=\"pw2\" minlength=\"8\" maxlength=\"64\" autocomplete=\"new-password\" required>");
    text.add("<button class=\"primary\">Save</button></form></section>");
    sendPage(ctx, &text);
}

fn loginPage(ctx: *Context, error_text: ?[]const u8) void {
    var buffer: [8192]u8 = undefined;
    var text: Text = .{ .buffer = &buffer };
    pageStart(&text, ctx, "Log in");
    text.add("<section><h2>Log in</h2>");
    if (error_text) |value| message(&text, false, value);
    text.add("<form method=\"post\" action=\"/login\">");
    csrfField(&text, ctx);
    text.add("<label for=\"pw\">Password</label><input type=\"password\" id=\"pw\" name=\"pw\" autocomplete=\"current-password\" autofocus required>");
    text.add("<button class=\"primary\">Log in</button></form></section>");
    sendPage(ctx, &text);
}

fn row(text: *Text, label: []const u8, value: []const u8) void {
    text.print("<tr><td>{s}</td><td>", .{label});
    escape(text, if (value.len == 0) "–" else value);
    text.add("</td></tr>");
}

fn modeName(value: []const u8) []const u8 {
    if (std.mem.eql(u8, value, "ap")) return "Access point";
    if (std.mem.eql(u8, value, "client")) return "Client";
    if (std.mem.eql(u8, value, "repeater")) return "Repeater";
    if (std.mem.eql(u8, value, "rescue")) return "Rescue";
    return value;
}

fn bandName(value: []const u8) []const u8 {
    return if (std.mem.eql(u8, value, "2g")) "2.4 GHz" else "5 GHz";
}

/// Adds ", good signal (-60 dBm)".
fn addSignal(text: *Text, value: []const u8) void {
    const signal = std.fmt.parseInt(i32, value, 10) catch return;
    if (signal >= 0) return;
    const word = if (signal >= -55) "strong" else if (signal >= -67) "good" else if (signal >= -75) "fair" else "weak";
    text.print(", {s} signal ({d} dBm)", .{ word, signal });
}

fn duration(buffer: []u8, seconds: u64) []const u8 {
    if (seconds < 60) return std.fmt.bufPrint(buffer, "{d} s", .{seconds}) catch "";
    if (seconds < 3600) return std.fmt.bufPrint(buffer, "{d} min", .{seconds / 60}) catch "";
    return std.fmt.bufPrint(buffer, "{d} h {d} min", .{ seconds / 3600, seconds / 60 % 60 }) catch "";
}

fn number(reply: []const u8, key: []const u8) u64 {
    return std.fmt.parseInt(u64, initValue(reply, key), 10) catch 0;
}

/// The connection to the router, for client and repeater mode.
fn uplinkText(text: *Text, status: []const u8, ssid: []const u8) void {
    const state = initValue(status, "uplink");
    if (std.mem.eql(u8, state, "connected")) {
        text.print("Connected to {s}", .{ssid});
        const channel = initValue(status, "uplink_channel");
        if (channel.len > 0) text.print(", channel {s}", .{channel});
        addSignal(text, initValue(status, "uplink_signal"));
    } else if (std.mem.eql(u8, state, "refused")) {
        text.print("{s} refused the connection. Check the password under Router.", .{ssid});
    } else if (std.mem.eql(u8, state, "none")) {
        text.add("Not chosen yet. Choose your network under Router.");
    } else text.print("Searching for {s}", .{ssid});
}

fn lightRow(text: *Text, label: []const u8, shows: []const u8, cable: bool) void {
    const eql = std.mem.eql;
    const lit = eql(u8, shows, "on") or eql(u8, shows, "traffic") or (eql(u8, shows, "cable") and cable);
    const value = if (eql(u8, shows, "missing") or shows.len == 0)
        "Not found"
    else if (eql(u8, shows, "blinking")) "Blinking" else if (lit) "On" else "Off";
    text.print("<tr><td>{s}</td><td><b class=\"dot {s}\"></b>{s}</td></tr>", .{ label, if (lit) "on" else if (eql(u8, shows, "blinking")) "blinking" else "off", value });
}

/// The address of these pages that stays the same (mdns.zig).
fn nameLink(text: *Text, host: []const u8) void {
    text.add("<a href=\"http://");
    escape(text, host);
    text.add(".local/\">http://");
    escape(text, host);
    text.add(".local/</a>");
}

/// Our own Wi-Fi network and who is on it.
fn wifiStatus(text: *Text, status: []const u8, settings: []const u8) void {
    const eql = std.mem.eql;
    var line_buffer: [256]u8 = undefined;
    var time: [48]u8 = undefined;
    text.add("<section><h2>Wi-Fi</h2><table>");
    if (eql(u8, initValue(status, "same_as_router"), "yes")) {
        text.add("<tr><td>Name</td><td>");
        escape(text, initValue(settings, "uplink_ssid"));
        text.add(", the same as the router</td></tr>");
    } else if (mode != .rescue) row(text, "Name", initValue(settings, "wifi_ssid"));
    inline for (.{ .{ "2g", "2.4 GHz" }, .{ "5g", "5 GHz" } }) |band| {
        const state = initValue(status, "ap_" ++ band[0]);
        const value = if (eql(u8, state, "off") or state.len == 0)
            "Off"
        else if (eql(u8, state, "ENABLED"))
            std.fmt.bufPrint(&line_buffer, "On, channel {s}", .{initValue(status, "channel_" ++ band[0])}) catch "On"
        else
            "Starting";
        row(text, band[1], value);
    }
    row(text, "WPS", if (eql(u8, initValue(status, "wps"), "active")) "Active" else "Off");
    text.add("</table></section>");

    text.add("<section><h2>Connected devices</h2>");
    var clients_buffer: [4096]u8 = undefined;
    var clients = std.mem.tokenizeScalar(u8, askInit("clients", &clients_buffer) orelse "", '\n');
    var count: usize = 0;
    while (clients.next()) |entry| {
        if (!std.mem.startsWith(u8, entry, "client=")) continue;
        var words = std.mem.tokenizeScalar(u8, entry["client=".len..], ' ');
        const band = words.next() orelse continue;
        const address = words.next() orelse continue;
        var line: Text = .{ .buffer = &line_buffer };
        line.add(bandName(band));
        addSignal(&line, words.next() orelse "");
        line.print(", {s}", .{duration(&time, std.fmt.parseInt(u64, words.next() orelse "", 10) catch 0)});
        text.add(if (count == 0) "<table>" else "");
        row(text, address, line.slice());
        count += 1;
    }
    text.add(if (count == 0) "<p class=\"note\">No devices are on the Wi-Fi network now.</p></section>" else "</table></section>");
}

fn statusPage(ctx: *Context) void {
    const eql = std.mem.eql;
    var reply_buffer: [4096]u8 = undefined;
    const status = askInit("status", &reply_buffer) orelse return simplePage(ctx, "Error", "The system did not answer.", false);
    var config_buffer: [4096]u8 = undefined;
    const settings = askInit("config", &config_buffer) orelse "";
    var buffer: [16384]u8 = undefined;
    var text: Text = .{ .buffer = &buffer };
    var line_buffer: [256]u8 = undefined;
    var time: [48]u8 = undefined;
    pageStart(&text, ctx, "Status");

    text.add("<section><h2>Status</h2><table>");
    const waiting = mode == .client and !eql(u8, initValue(status, "network"), "client");
    row(&text, "Mode", if (waiting) "Client. The Wi-Fi network stays on until the router is connected." else modeName(@tagName(mode)));
    if (mode == .client or mode == .repeater) {
        var line: Text = .{ .buffer = &line_buffer };
        uplinkText(&line, status, initValue(settings, "uplink_ssid"));
        row(&text, "Router", line.slice());
    }
    const ip = initValue(status, "ip");
    const fallback = initValue(status, "fallback_ip");
    const shown = if (ip.len > 0 and fallback.len > 0)
        std.fmt.bufPrint(&line_buffer, "{s} and {s}", .{ ip, fallback }) catch ip
    else if (ip.len > 0) ip else fallback;
    const host = initValue(settings, "hostname");
    if (host.len > 0) {
        text.add("<tr><td>This page</td><td>");
        nameLink(&text, host);
        text.add("</td></tr>");
    }
    row(&text, "IP address", shown);
    row(&text, "MAC address", initValue(status, "mac"));
    text.add("</table></section>");

    // A client has no Wi-Fi network of its own.
    if (mode != .client or waiting) wifiStatus(&text, status, settings);

    text.add("<section><h2>On the device</h2><table>");
    const position = initValue(status, "switch");
    row(&text, "Mode switch", if (eql(u8, position, "missing")) "Not found" else if (eql(u8, position, "between")) "Between two positions" else modeName(position));
    const age = initValue(status, "button_age");
    row(&text, "Button", if (eql(u8, initValue(status, "button"), "down"))
        "Held down"
    else if (age.len == 0)
        "Not pressed since the start"
    else
        std.fmt.bufPrint(&line_buffer, "Pressed {s} ago", .{duration(&time, number(status, "button_age"))}) catch "");
    const cable = eql(u8, initValue(status, "lan"), "connected");
    row(&text, "Network port", if (cable) "Cable connected" else "No cable");
    inline for (.{ .{ "Power light", "power" }, .{ "LAN light", "lan" }, .{ "2.4 GHz light", "wlan-2ghz" }, .{ "5 GHz light", "wlan-5ghz" }, .{ "Wi-Fi light", "wlan" }, .{ "WPS light", "wps" } }) |light| {
        lightRow(&text, light[0], initValue(status, "led_" ++ light[1]), cable);
    }
    text.add("</table><p class=\"note\">Press the button briefly for WPS. Hold it for ten seconds to erase all settings.</p></section>");

    text.add("<section><h2>System</h2><table>");
    row(&text, "Firmware", initValue(status, "version"));
    row(&text, "Running for", duration(&time, number(status, "uptime")));
    row(&text, "Free memory", initValue(status, "memory_available"));
    text.add("</table></section>");
    sendPage(ctx, &text);
}

fn checkbox(text: *Text, name: []const u8, label: []const u8, on: bool) void {
    text.print("<label class=\"check\"><input type=\"checkbox\" name=\"{s}\" value=\"on\"{s}>{s}</label>", .{ name, if (on) " checked" else "", label });
}

fn select(text: *Text, name: []const u8, label: []const u8, options: []const []const u8, current: []const u8) void {
    text.print("<label for=\"{s}\">{s}</label><select id=\"{s}\" name=\"{s}\">", .{ name, label, name, name });
    for (options) |option| {
        text.print("<option value=\"{s}\"{s}>{s}</option>", .{ option, if (std.mem.eql(u8, option, current)) " selected" else "", option });
    }
    text.add("</select>");
}

fn input(text: *Text, kind: []const u8, name: []const u8, label: []const u8, value: []const u8, extra: []const u8) void {
    text.print("<label for=\"{s}\">{s}</label><input type=\"{s}\" id=\"{s}\" name=\"{s}\" value=\"", .{ name, label, kind, name, name });
    escape(text, value);
    text.print("\" {s}>", .{extra});
}

const channels_2g = [_][]const u8{ "1", "2", "3", "4", "5", "6", "7", "8", "9", "10", "11", "12", "13" };
const channels_5g = [_][]const u8{ "36", "40", "44", "48" };

fn wifiPage(ctx: *Context, notice: ?[]const u8, ok: bool) void {
    var reply_buffer: [4096]u8 = undefined;
    const settings = askInit("config", &reply_buffer) orelse return simplePage(ctx, "Error", "The system did not answer.", false);
    var buffer: [12288]u8 = undefined;
    var text: Text = .{ .buffer = &buffer };
    pageStart(&text, ctx, "Wi-Fi");
    text.add("<section><h2>Wi-Fi network</h2>");
    if (notice) |value| message(&text, ok, value);
    if (mode == .repeater and std.mem.eql(u8, initValue(settings, "wifi_same"), "on")) {
        text.add("<p>The device uses the name and password of the router while it is connected, as chosen under <a href=\"/uplink\">Router</a>. The ones below are used the rest of the time.</p>");
    }
    text.add("<form method=\"post\" action=\"/wifi\">");
    csrfField(&text, ctx);
    input(&text, "text", "ssid", "Network name (SSID)", initValue(settings, "wifi_ssid"), "maxlength=\"32\" required");
    input(&text, "text", "key", "Password (WPA2, 8–63 characters)", initValue(settings, "wifi_key"), "minlength=\"8\" maxlength=\"64\" autocomplete=\"off\" required");
    checkbox(&text, "wifi_2g", "2.4 GHz on", std.mem.eql(u8, initValue(settings, "wifi_2g"), "on"));
    select(&text, "channel_2g", "2.4 GHz channel", &channels_2g, initValue(settings, "channel_2g"));
    checkbox(&text, "wifi_5g", "5 GHz on", std.mem.eql(u8, initValue(settings, "wifi_5g"), "on"));
    select(&text, "channel_5g", "5 GHz channel", &channels_5g, initValue(settings, "channel_5g"));
    checkbox(&text, "wps", "WPS button", std.mem.eql(u8, initValue(settings, "wps"), "on"));
    input(&text, "text", "country", "Country (two letters)", initValue(settings, "country"), "maxlength=\"2\" pattern=\"[A-Z]{2}\" required");
    if (mode == .repeater) text.add("<p class=\"note\">The band that is connected to your router uses the channel of the router.</p>");
    text.add("<button class=\"primary\">Save</button></form></section>");
    // Until the router is connected, WPS is for that. It is on the Router page.
    if (mode != .repeater or uplinkConnected()) wpsSection(&text, ctx, "Lets a phone or computer with WPS join this device for the next two minutes.");
    sendPage(ctx, &text);
}

fn uplinkConnected() bool {
    var buffer: [4096]u8 = undefined;
    return std.mem.eql(u8, initValue(askInit("status", &buffer) orelse "", "uplink"), "connected");
}

fn wpsSection(text: *Text, ctx: *Context, words: []const u8) void {
    text.print("<section><h2>WPS</h2><p>{s}</p><form method=\"post\" action=\"/wps\">", .{words});
    csrfField(text, ctx);
    text.add("<button class=\"primary\">Start WPS</button></form></section>");
}

const NearbyNetwork = struct {
    band: []const u8,
    security: scan.Security,
    ssid: []const u8,
    signal: []const u8 = "",

    /// Reads "BAND SECURITY SSID-IN-HEX SIGNAL". The form sends back the same
    /// without the signal.
    fn parse(line: []const u8, ssid_buffer: *[32]u8) ?NearbyNetwork {
        var words = std.mem.tokenizeScalar(u8, line, ' ');
        const band = words.next() orelse return null;
        if (std.meta.stringToEnum(net.Band, band) == null) return null;
        const security = std.meta.stringToEnum(scan.Security, words.next() orelse return null) orelse return null;
        const hex = words.next() orelse return null;
        if (hex.len == 0 or hex.len > 64) return null;
        const ssid = std.fmt.hexToBytes(ssid_buffer, hex) catch return null;
        return .{ .band = band, .security = security, .ssid = ssid, .signal = words.next() orelse "" };
    }
};

/// The networks of the last search, as a form. False if there was none.
fn nearbyForm(text: *Text, ctx: *Context, networks: []const u8, settings: []const u8) bool {
    if (std.mem.eql(u8, initValue(networks, "scan"), "never")) return false;
    var lines = std.mem.tokenizeScalar(u8, networks, '\n');
    var count: usize = 0;
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "net=")) continue;
        var ssid_buffer: [32]u8 = undefined;
        const network = NearbyNetwork.parse(line["net=".len..], &ssid_buffer) orelse continue;
        if (count == 0) {
            text.add("<form method=\"post\" action=\"/uplink\">");
            csrfField(text, ctx);
        }
        count += 1;
        text.add("<label class=\"net\"><input type=\"radio\" name=\"net\" ");
        if (network.security.usable()) {
            text.print("value=\"{s} {s} ", .{ network.band, @tagName(network.security) });
            text.hex(network.ssid);
            const current = std.mem.eql(u8, network.ssid, initValue(settings, "uplink_ssid")) and std.mem.eql(u8, network.band, initValue(settings, "uplink_band"));
            text.print("\" required{s}><span><b>", .{if (current) " checked" else ""});
        } else text.add("disabled><span><b>");
        escape(text, network.ssid);
        text.print("</b><small>{s}", .{bandName(network.band)});
        addSignal(text, network.signal);
        text.add(switch (network.security) {
            .wpa => "",
            .open => ", no password",
            .wpa3 => "<br>WPA3 only, cannot be used",
            .enterprise => "<br>Needs a user name, cannot be used",
            .wep => "<br>WEP, cannot be used",
        });
        text.add("</small></span></label>");
    }
    if (count == 0) {
        text.add("<p>No networks were found.</p>");
        return true;
    }
    text.add("<label for=\"netkey\">Password of the network</label><input type=\"password\" id=\"netkey\" name=\"key\" maxlength=\"64\" autocomplete=\"off\">");
    text.add("<button class=\"primary\">Connect</button></form>");
    return true;
}

fn searchingPage(ctx: *Context) void {
    ctx.extra = "Refresh: 9; url=/uplink\r\n";
    var buffer: [8192]u8 = undefined;
    var text: Text = .{ .buffer = &buffer };
    pageStart(&text, ctx, "Router");
    text.add("<section><h2>Searching for networks</h2><p>This takes a few seconds. Wi-Fi from this device pauses meanwhile.</p><div class=\"bar\"><i></i></div><p class=\"note\">The list comes up by itself. If it does not, <a href=\"/uplink\">open it here</a>.</p></section>");
    sendPage(ctx, &text);
}

fn postScan(ctx: *Context) void {
    var reply: [64]u8 = undefined;
    if (!std.mem.eql(u8, askInit("scan", &reply) orelse "", "ok")) return uplinkPage(ctx, "The search is not available now.", false);
    searchingPage(ctx);
}

fn uplinkPage(ctx: *Context, notice: ?[]const u8, ok: bool) void {
    var networks_buffer: [4096]u8 = undefined;
    const networks = askInit("networks", &networks_buffer) orelse "";
    if (notice == null and std.mem.eql(u8, initValue(networks, "scan"), "running")) return searchingPage(ctx);
    var reply_buffer: [4096]u8 = undefined;
    const settings = askInit("config", &reply_buffer) orelse return simplePage(ctx, "Error", "The system did not answer.", false);
    var status_buffer: [4096]u8 = undefined;
    const status = askInit("status", &status_buffer) orelse "";
    var buffer: [16384]u8 = undefined;
    var text: Text = .{ .buffer = &buffer };
    pageStart(&text, ctx, "Router");
    text.add("<section><h2>Connect to your router</h2>");
    if (notice) |value| message(&text, ok, value);
    if (mode == .ap) {
        text.add("<p>The switch on the device is set to access point, so the device uses the cable. You can choose a network now. It is used when you move the switch to repeater or client.</p>");
    } else {
        text.add("<p>");
        var line_buffer: [256]u8 = undefined;
        var line: Text = .{ .buffer = &line_buffer };
        uplinkText(&line, status, initValue(settings, "uplink_ssid"));
        escape(&text, line.slice());
        text.add("</p>");
    }
    const listed = nearbyForm(&text, ctx, networks, settings);
    text.add("<form method=\"post\" action=\"/scan\">");
    csrfField(&text, ctx);
    text.print("<button class=\"{s}\">{s}</button></form></section>", .{ if (listed) "plain" else "primary", if (listed) "Search again" else "Search for networks" });

    text.add("<section><h2>Type the network yourself</h2><p class=\"note\">For a network that hides its name.</p><form method=\"post\" action=\"/uplink\">");
    csrfField(&text, ctx);
    input(&text, "text", "ssid", "Network name (SSID)", initValue(settings, "uplink_ssid"), "maxlength=\"32\"");
    input(&text, "password", "key", "Password (empty for an open network)", initValue(settings, "uplink_key"), "maxlength=\"64\" autocomplete=\"off\"");
    const band = initValue(settings, "uplink_band");
    text.print("<label for=\"band\">Band</label><select id=\"band\" name=\"band\"><option value=\"5g\"{s}>5 GHz</option><option value=\"2g\"{s}>2.4 GHz</option></select>", .{
        if (std.mem.eql(u8, band, "5g")) " selected" else "",
        if (std.mem.eql(u8, band, "2g")) " selected" else "",
    });
    text.add("<button class=\"primary\">Save</button></form></section>");
    // A client has no Wi-Fi network of its own that needs a name.
    if (mode == .ap or mode == .repeater) nameForm(&text, ctx, settings);
    if ((mode == .client or mode == .repeater) and !std.mem.eql(u8, initValue(status, "uplink"), "connected")) {
        wpsSection(&text, ctx, "Connects to your router without typing the password. Press the WPS button on the router, and start it here within two minutes.");
    }
    sendPage(ctx, &text);
}

/// Repeater mode: the name of the router for our own Wi-Fi, or another one.
fn nameForm(text: *Text, ctx: *Context, settings: []const u8) void {
    const same = std.mem.eql(u8, initValue(settings, "wifi_same"), "on");
    text.add("<section><h2>Wi-Fi name in repeater mode</h2><form method=\"post\" action=\"/repeater\">");
    csrfField(text, ctx);
    text.print("<label class=\"net\"><input type=\"radio\" name=\"same\" value=\"off\"{s}><span><b>Its own name and password</b><small>", .{if (same) "" else " checked"});
    escape(text, initValue(settings, "wifi_ssid"));
    text.print("</small></span></label><label class=\"net\"><input type=\"radio\" name=\"same\" value=\"on\"{s}><span><b>The same as the router</b><small>Phones and computers move between the two by themselves</small></span></label>", .{if (same) " checked" else ""});
    if (initValue(settings, "uplink_ssid").len > 0 and initValue(settings, "uplink_key").len == 0) {
        text.add("<p class=\"note\">The network you have chosen has no password, so the device keeps its own name.</p>");
    } else {
        text.add("<p class=\"note\">If the router is gone for two minutes, the device goes back to its own name and password, so that you can always reach this page.</p>");
    }
    text.add("<button class=\"primary\">Save</button></form></section>");
}

fn postRepeater(ctx: *Context, body: []const u8) void {
    var buffer: [8]u8 = undefined;
    const same = std.mem.eql(u8, formValue(body, "same", &buffer) orelse "", "on");
    if (saveSettings(if (same) "wifi_same=on\n" else "wifi_same=off\n")) |problem| return uplinkPage(ctx, problem, false);
    uplinkPage(ctx, if (mode == .repeater) "Saved. Wi-Fi is restarting, so you may have to join it again." else "Saved.", true);
}

/// After a new router is saved. The device gets another address, so this is
/// the last page the visitor sees here.
fn connectingPage(ctx: *Context, ssid: []const u8, open: bool) void {
    var reply_buffer: [4096]u8 = undefined;
    const settings = askInit("config", &reply_buffer) orelse "";
    const own = initValue(settings, "wifi_ssid");
    var buffer: [8192]u8 = undefined;
    var text: Text = .{ .buffer = &buffer };
    pageStart(&text, ctx, "Connecting");
    text.add("<section><h2>Connecting</h2><p class=\"ok\">Saved. The device is connecting to <b>");
    escape(&text, ssid);
    text.add("</b>.</p><ol><li>Watch the Wi-Fi light. It blinks while the device connects and stays on when it is connected.</li><li>");
    if (mode == .client) {
        text.add("In client mode the device has no Wi-Fi network of its own when it is connected. Use the cable.");
    } else if (!open and std.mem.eql(u8, initValue(settings, "wifi_same"), "on")) {
        text.add("The Wi-Fi of the device then gets the name and password of the router. Your phone or computer finds it by itself.");
    } else {
        text.add("Join <b>");
        escape(&text, own);
        text.add("</b> again if your phone or computer has left it.");
    }
    text.add("</li><li>Open ");
    nameLink(&text, initValue(settings, "hostname"));
    text.add(" to see this page again. If that does not work, look for the address of <b>");
    escape(&text, initValue(settings, "hostname"));
    text.add("</b> in the list of devices on your router.</li></ol><p class=\"note\">Does the light still blink after two minutes? Then join <b>");
    escape(&text, own);
    text.add("</b>, open <a href=\"http://192.168.1.250/\">http://192.168.1.250/</a> and check the password.</p></section>");
    sendPage(ctx, &text);
}

/// A message on the System page, in the section it belongs to.
const Notice = struct {
    section: enum { firmware, password, reset },
    text: []const u8,
    ok: bool = false,

    fn show(self: ?Notice, text: *Text, section: @FieldType(Notice, "section")) void {
        const notice = self orelse return;
        if (notice.section == section) message(text, notice.ok, notice.text);
    }
};

fn sshPage(ctx: *Context, notice: ?[]const u8, ok: bool) void {
    var reply_buffer: [4096]u8 = undefined;
    const settings = askInit("config", &reply_buffer) orelse return simplePage(ctx, "Error", "The system did not answer.", false);
    const password = std.mem.eql(u8, initValue(settings, "ssh_password"), "on");
    const built_in = util.exists(ssh.built_in_path);
    var count: usize = 0;
    for (config.ssh_keys) |slot| count += @intFromBool(initValue(settings, @tagName(slot)).len > 0);

    var buffer: [12288]u8 = undefined;
    var text: Text = .{ .buffer = &buffer };
    pageStart(&text, ctx, "SSH");
    text.add("<section><h2>SSH</h2>");
    if (notice) |value| message(&text, ok, value);
    if (count > 0 or password or built_in) {
        text.add("<p>SSH is on. Log in with <code>ssh root@");
        escape(&text, initValue(settings, "hostname"));
        text.add(".local</code></p></section>");
    } else text.add("<p>SSH gives you a command line on the device. It is off now, and starts when you add a key or turn on the password.</p></section>");

    text.add("<section><h2>Keys</h2>");
    if (count > 0 or built_in) text.add("<table>");
    if (built_in) row(&text, "Built in", "Part of this firmware");
    for (config.ssh_keys) |slot| {
        const line = initValue(settings, @tagName(slot));
        if (line.len < ssh.key_len_text) continue;
        text.add("<tr><td>");
        const name = std.mem.trim(u8, line[ssh.key_len_text..], " ");
        escape(&text, if (name.len > 0) name else "No name");
        text.print("</td><td><code>…{s}</code><form method=\"post\" action=\"/ssh/remove\">", .{line[ssh.key_len_text - 8 .. ssh.key_len_text]});
        csrfField(&text, ctx);
        text.print("<input type=\"hidden\" name=\"slot\" value=\"{s}\"><button class=\"plain\">Remove</button></form></td></tr>", .{@tagName(slot)});
    }
    if (count > 0 or built_in) text.add("</table>");
    if (count < config.ssh_keys.len) {
        text.add("<p>Every computer has its own key. Make one with <code>ssh-keygen -t ed25519</code> and paste the contents of <code>id_ed25519.pub</code> here.</p><form method=\"post\" action=\"/ssh\">");
        csrfField(&text, ctx);
        input(&text, "text", "key", "Public key", "", "maxlength=\"400\" autocomplete=\"off\" required");
        input(&text, "text", "name", "Name (optional, such as Mac)", "", "maxlength=\"40\" autocomplete=\"off\"");
        text.add("<button class=\"primary\">Add key</button></form></section>");
    } else text.add("<p class=\"note\">There is room for four keys. Remove one to add another.</p></section>");

    text.add("<section><h2>Password</h2><p>");
    text.add(if (password)
        "On. The admin password of these pages also works for SSH. After five wrong passwords there is a pause."
    else
        "Off. Only the keys can log in. When it is on, the admin password of these pages works too.");
    text.add("</p><form method=\"post\" action=\"/ssh/password\">");
    csrfField(&text, ctx);
    text.print("<input type=\"hidden\" name=\"password\" value=\"{s}\"><button class=\"{s}\">{s}</button></form></section>", if (password)
        .{ "off", "plain", "Turn off" }
    else
        .{ "on", "primary", "Turn on" });
    sendPage(ctx, &text);
}

fn firmwareProblem(ctx: *Context, text: []const u8) void {
    systemPage(ctx, .{ .section = .firmware, .text = text });
}

fn systemPage(ctx: *Context, notice: ?Notice) void {
    var reply_buffer: [4096]u8 = undefined;
    const status = askInit("status", &reply_buffer) orelse "";
    var buffer: [12288]u8 = undefined;
    var text: Text = .{ .buffer = &buffer };
    pageStart(&text, ctx, "System");
    text.add("<section><h2>Firmware</h2>");
    Notice.show(notice, &text, .firmware);
    text.add("<p>Installed: ");
    escape(&text, initValue(status, "version"));
    text.add("</p><form method=\"post\" action=\"/upgrade\" enctype=\"multipart/form-data\">");
    csrfField(&text, ctx);
    text.add("<label for=\"firmware\">Firmware file (.bin)</label><input type=\"file\" id=\"firmware\" name=\"firmware\" accept=\".bin\" required>");
    text.add("<button class=\"primary\">Upload and check</button></form></section>");
    text.add("<section><h2>Admin password</h2>");
    Notice.show(notice, &text, .password);
    text.add("<form method=\"post\" action=\"/password\">");
    csrfField(&text, ctx);
    text.add("<label for=\"old\">Current password</label><input type=\"password\" id=\"old\" name=\"old\" autocomplete=\"current-password\" required>");
    text.add("<label for=\"pw\">New password</label><input type=\"password\" id=\"pw\" name=\"pw\" minlength=\"8\" maxlength=\"64\" autocomplete=\"new-password\" required>");
    text.add("<label for=\"pw2\">Repeat new password</label><input type=\"password\" id=\"pw2\" name=\"pw2\" minlength=\"8\" maxlength=\"64\" autocomplete=\"new-password\" required>");
    text.add("<button class=\"primary\">Change password</button></form></section>");
    text.add("<section><h2>Restart</h2><form method=\"post\" action=\"/reboot\">");
    csrfField(&text, ctx);
    text.add("<button class=\"primary\">Restart</button></form></section>");
    text.add("<section><h2>Factory reset</h2>");
    Notice.show(notice, &text, .reset);
    text.add("<p>Erases all settings and passwords. Holding the button for ten seconds does the same.</p><form method=\"post\" action=\"/reset\">");
    csrfField(&text, ctx);
    text.add("<label class=\"check\"><input type=\"checkbox\" name=\"confirm\" value=\"yes\" required>I understand that everything is erased</label>");
    text.add("<button class=\"danger\">Reset</button></form></section>");
    sendPage(ctx, &text);
}

// Log

/// Calls `each` for every message in the kernel log, where jensen writes too.
fn readLog(text: *Text, each: *const fn (text: *Text, level: u8, seconds: u64, message: []const u8) void) void {
    const fd = posix.openZ("/dev/kmsg", .{ .ACCMODE = .RDONLY, .NONBLOCK = true, .CLOEXEC = true }, 0) catch return;
    defer posix.close(fd);
    var record: [8192]u8 = undefined;
    while (true) {
        const n = linux.read(fd, &record, record.len);
        switch (posix.errno(n)) {
            .SUCCESS => {},
            // The oldest messages went away while they were read.
            .PIPE, .INTR => continue,
            else => return,
        }
        if (n == 0) return;
        const entry = parseRecord(record[0..n]) orelse continue;
        each(text, entry.level, entry.seconds, entry.message);
    }
}

const LogEntry = struct { level: u8, seconds: u64, message: []const u8 };

/// "LEVEL,NUMBER,MICROSECONDS,FLAGS;MESSAGE", then lines with details.
fn parseRecord(record: []const u8) ?LogEntry {
    const semicolon = std.mem.indexOfScalar(u8, record, ';') orelse return null;
    var fields = std.mem.splitScalar(u8, record[0..semicolon], ',');
    const level = std.fmt.parseInt(u32, fields.next() orelse return null, 10) catch return null;
    _ = fields.next();
    const time = std.fmt.parseInt(u64, fields.next() orelse return null, 10) catch return null;
    const rest = record[semicolon + 1 ..];
    return .{
        .level = @intCast(level & 7),
        .seconds = time / 1000000,
        .message = rest[0 .. std.mem.indexOfScalar(u8, rest, '\n') orelse rest.len],
    };
}

fn logTime(text: *Text, seconds: u64) void {
    text.print("{d}:{d:0>2}:{d:0>2}  ", .{ seconds / 3600, seconds / 60 % 60, seconds % 60 });
}

/// Messages from jensen, and warnings and errors from the kernel.
fn logImportant(text: *Text, level: u8, seconds: u64, value: []const u8) void {
    if (level <= 4 or std.mem.startsWith(u8, value, "jensen: ")) logLine(text, level, seconds, value);
}

fn logLine(text: *Text, level: u8, seconds: u64, value: []const u8) void {
    logTime(text, seconds);
    if (level <= 3) text.add("<span class=\"err\">");
    escape(text, value);
    text.add(if (level <= 3) "</span>\n" else "\n");
}

fn logPlain(text: *Text, level: u8, seconds: u64, value: []const u8) void {
    _ = level;
    logTime(text, seconds);
    text.add(value);
    text.add("\n");
}

const log_size = 256 * 1024;

fn logPage(ctx: *Context, all: bool) void {
    const buffer = std.heap.page_allocator.alloc(u8, log_size) catch return simplePage(ctx, "Error", "Not enough memory.", false);
    defer std.heap.page_allocator.free(buffer);
    var text: Text = .{ .buffer = buffer };
    pageStart(&text, ctx, "Log");
    text.add("<section><h2>Log</h2><p>What the device has done since it started, with the time since then. The log starts over when the device restarts.</p><p>");
    text.add(if (all) "<a href=\"/log\">Show the important messages</a>" else "<a href=\"/log?all\">Show everything</a>");
    text.add(" · <a href=\"/log.txt\">Save as a file</a></p><p class=\"note\">The file has no passwords. It has the addresses of the device, but not the names of your networks.</p></section><section><pre>");
    readLog(&text, if (all) logLine else logImportant);
    text.add("</pre></section>");
    sendPage(ctx, &text);
}

fn logFile(ctx: *Context) void {
    const buffer = std.heap.page_allocator.alloc(u8, log_size) catch return simplePage(ctx, "Error", "Not enough memory.", false);
    defer std.heap.page_allocator.free(buffer);
    var text: Text = .{ .buffer = buffer };
    var reply: [4096]u8 = undefined;
    text.add(askInit("status", &reply) orelse "");
    text.add("\n");
    readLog(&text, logPlain);
    ctx.extra = "Content-Disposition: attachment; filename=\"jensen-log.txt\"\r\n";
    respond(ctx, "200 OK", "text/plain; charset=utf-8", text.slice());
}

// Actions

fn loginLocked(ctx: *Context) ?[]const u8 {
    return if (lockout.locked(ctx.now)) "Too many failed attempts. Wait a little and try again." else null;
}

fn authenticate(ctx: *Context) void {
    // A new token on login prevents session fixation.
    ctx.session = newSession(true, ctx.now);
    ctx.set_cookie = true;
}

fn postSetup(ctx: *Context, body: []const u8, admin_set: bool) void {
    if (admin_set) return redirect(ctx, "/");
    var pw_buffer: [128]u8 = undefined;
    var pw2_buffer: [128]u8 = undefined;
    const pw = formValue(body, "pw", &pw_buffer) orelse "";
    const pw2 = formValue(body, "pw2", &pw2_buffer) orelse "";
    if (!std.mem.eql(u8, pw, pw2)) return setupPage(ctx, "The passwords do not match.");
    if (pw.len < 8 or pw.len > 64) return setupPage(ctx, "The password needs 8–64 characters.");
    var command: [160]u8 = undefined;
    var reply: [64]u8 = undefined;
    const request = std.fmt.bufPrint(&command, "password\n\n{s}", .{pw}) catch return setupPage(ctx, "Invalid password.");
    const answer = askInit(request, &reply) orelse "error";
    if (!std.mem.eql(u8, answer, "ok")) return setupPage(ctx, "The password was not accepted.");
    authenticate(ctx);
    // In client and repeater mode the router comes next.
    var status_buffer: [4096]u8 = undefined;
    const uplink = initValue(askInit("status", &status_buffer) orelse "", "uplink");
    redirect(ctx, if (std.mem.eql(u8, uplink, "none")) "/uplink" else "/");
}

fn postLogin(ctx: *Context, body: []const u8) void {
    if (loginLocked(ctx)) |text| return loginPage(ctx, text);
    var pw_buffer: [128]u8 = undefined;
    const pw = formValue(body, "pw", &pw_buffer) orelse "";
    var command: [160]u8 = undefined;
    var reply: [64]u8 = undefined;
    const request = std.fmt.bufPrint(&command, "check\n{s}", .{pw}) catch "check\n";
    const answer = askInit(request, &reply) orelse "fail";
    if (!std.mem.eql(u8, answer, "ok")) {
        _ = lockout.failed(ctx.now);
        return loginPage(ctx, "Wrong password.");
    }
    lockout.succeeded();
    authenticate(ctx);
    redirect(ctx, "/");
}

fn saveSettings(lines: []const u8) ?[]const u8 {
    var command: [2048]u8 = undefined;
    var reply: [128]u8 = undefined;
    const request = std.fmt.bufPrint(&command, "set\n{s}", .{lines}) catch return "Invalid values.";
    const answer = askInit(request, &reply) orelse return "The system did not answer.";
    if (std.mem.eql(u8, answer, "ok")) return null;
    if (std.mem.startsWith(u8, answer, "invalid ")) {
        const key = answer["invalid ".len..];
        if (std.mem.eql(u8, key, "wifi_ssid") or std.mem.eql(u8, key, "uplink_ssid")) return "Invalid network name (at most 32 characters).";
        if (std.mem.eql(u8, key, "wifi_key") or std.mem.eql(u8, key, "uplink_key")) return "The password needs 8–63 characters (or 64 hexadecimal digits).";
        if (std.mem.eql(u8, key, "country")) return "The country code must be two capital letters, such as NO.";
        return "Invalid value.";
    }
    return "Could not save.";
}

fn cleanLine(value: []const u8) bool {
    for (value) |c| if (c == '\n' or c == '\r') return false;
    return true;
}

fn postWifi(ctx: *Context, body: []const u8) void {
    var ssid_buffer: [128]u8 = undefined;
    var key_buffer: [128]u8 = undefined;
    var channel_2g: [8]u8 = undefined;
    var channel_5g: [8]u8 = undefined;
    var country_buffer: [8]u8 = undefined;
    var flag: [8]u8 = undefined;
    const ssid = formValue(body, "ssid", &ssid_buffer) orelse "";
    const key = formValue(body, "key", &key_buffer) orelse "";
    if (ssid.len == 0 or key.len < 8) return wifiPage(ctx, "Fill in both the network name and a password of at least 8 characters.", false);
    if (!cleanLine(ssid) or !cleanLine(key)) return wifiPage(ctx, "Invalid characters.", false);
    var lines: [1024]u8 = undefined;
    var text: Text = .{ .buffer = &lines };
    text.print("wifi_ssid={s}\nwifi_key={s}\n", .{ ssid, key });
    text.print("wifi_2g={s}\n", .{if (formValue(body, "wifi_2g", &flag) != null) "on" else "off"});
    text.print("wifi_5g={s}\n", .{if (formValue(body, "wifi_5g", &flag) != null) "on" else "off"});
    text.print("wps={s}\n", .{if (formValue(body, "wps", &flag) != null) "on" else "off"});
    text.print("channel_2g={s}\nchannel_5g={s}\ncountry={s}\n", .{
        formValue(body, "channel_2g", &channel_2g) orelse "6",
        formValue(body, "channel_5g", &channel_5g) orelse "36",
        formValue(body, "country", &country_buffer) orelse "NO",
    });
    if (saveSettings(text.slice())) |problem| return wifiPage(ctx, problem, false);
    wifiPage(ctx, "Saved. Wi-Fi is restarting.", true);
}

fn postUplink(ctx: *Context, body: []const u8) void {
    var ssid_buffer: [128]u8 = undefined;
    var key_buffer: [128]u8 = undefined;
    var band_buffer: [8]u8 = undefined;
    var net_buffer: [128]u8 = undefined;
    var name_buffer: [32]u8 = undefined;
    const key = formValue(body, "key", &key_buffer) orelse "";
    var ssid = formValue(body, "ssid", &ssid_buffer) orelse "";
    var band = formValue(body, "band", &band_buffer) orelse "5g";
    if (formValue(body, "net", &net_buffer)) |chosen| {
        const network = NearbyNetwork.parse(chosen, &name_buffer) orelse return uplinkPage(ctx, "Choose a network from the list.", false);
        if (network.security != .open and key.len == 0) return uplinkPage(ctx, "Type the password of the network.", false);
        ssid = network.ssid;
        band = network.band;
    }
    if (!cleanLine(ssid) or !cleanLine(key) or !cleanLine(band)) return uplinkPage(ctx, "Invalid characters.", false);
    var lines: [512]u8 = undefined;
    const text = std.fmt.bufPrint(&lines, "uplink_ssid={s}\nuplink_key={s}\nuplink_band={s}\n", .{ ssid, key, band }) catch return uplinkPage(ctx, "Invalid values.", false);
    if (saveSettings(text)) |problem| return uplinkPage(ctx, problem, false);
    if (ssid.len == 0) return uplinkPage(ctx, "Saved. No router is chosen.", true);
    if (mode == .ap) return uplinkPage(ctx, "Saved.", true);
    connectingPage(ctx, ssid, key.len == 0);
}

fn passwordNotice(ctx: *Context, text: []const u8, ok: bool) void {
    systemPage(ctx, .{ .section = .password, .text = text, .ok = ok });
}

fn postPassword(ctx: *Context, body: []const u8) void {
    if (loginLocked(ctx)) |text| return passwordNotice(ctx, text, false);
    var old_buffer: [128]u8 = undefined;
    var pw_buffer: [128]u8 = undefined;
    var pw2_buffer: [128]u8 = undefined;
    const old = formValue(body, "old", &old_buffer) orelse "";
    const pw = formValue(body, "pw", &pw_buffer) orelse "";
    const pw2 = formValue(body, "pw2", &pw2_buffer) orelse "";
    if (!std.mem.eql(u8, pw, pw2)) return passwordNotice(ctx, "The new passwords do not match.", false);
    if (pw.len < 8 or pw.len > 64) return passwordNotice(ctx, "The password needs 8–64 characters.", false);
    if (!cleanLine(old) or !cleanLine(pw)) return passwordNotice(ctx, "Invalid characters.", false);
    var command: [300]u8 = undefined;
    var reply: [64]u8 = undefined;
    const request = std.fmt.bufPrint(&command, "password\n{s}\n{s}", .{ old, pw }) catch return passwordNotice(ctx, "Invalid password.", false);
    const answer = askInit(request, &reply) orelse "error";
    if (std.mem.eql(u8, answer, "fail")) {
        _ = lockout.failed(ctx.now);
        return passwordNotice(ctx, "The current password is wrong.", false);
    }
    if (!std.mem.eql(u8, answer, "ok")) return passwordNotice(ctx, "The password was not accepted.", false);
    // Other sessions end when the password changes.
    for (&sessions) |*session| {
        if (ctx.session != session) session.used = false;
    }
    passwordNotice(ctx, "The password is changed.", true);
}

/// The key without its comment, which is only a name for it.
fn sameKey(line: []const u8, key: []const u8) bool {
    return line.len >= ssh.key_len_text and std.mem.eql(u8, line[0..ssh.key_len_text], key[0..ssh.key_len_text]);
}

/// Cuts a text without leaving half a character at the end.
fn cut(value: []const u8, max: usize) []const u8 {
    if (value.len <= max) return value;
    var end = max;
    while (end > 0 and value[end] & 0xc0 == 0x80) end -= 1;
    return value[0..end];
}

fn postSsh(ctx: *Context, body: []const u8) void {
    var key_buffer: [512]u8 = undefined;
    var name_buffer: [128]u8 = undefined;
    const key = std.mem.trim(u8, formValue(body, "key", &key_buffer) orelse "", " \r\n\t");
    if (!ssh.validPublicKey(key)) return sshPage(ctx, "That is not a key this device can use. It must be one line that starts with “ssh-ed25519 AAAA”.", false);
    const typed = std.mem.trim(u8, formValue(body, "name", &name_buffer) orelse "", " \r\n\t");
    if (!cleanLine(typed)) return sshPage(ctx, "Invalid characters in the name.", false);
    const name = cut(if (typed.len > 0) typed else std.mem.trim(u8, key[ssh.key_len_text..], " "), config.max_value - ssh.key_len_text - 1);

    var config_buffer: [4096]u8 = undefined;
    const settings = askInit("config", &config_buffer) orelse return sshPage(ctx, "The system did not answer.", false);
    // A key that is there already only gets the new name.
    var place: ?config.Key = null;
    for (config.ssh_keys) |slot| {
        const line = initValue(settings, @tagName(slot));
        if (sameKey(line, key)) {
            place = slot;
            break;
        }
        if (line.len == 0 and place == null) place = slot;
    }
    const slot = place orelse return sshPage(ctx, "There is room for four keys. Remove one first.", false);
    var line: [256]u8 = undefined;
    const text = std.fmt.bufPrint(&line, "{s}={s}{s}{s}\n", .{ @tagName(slot), key[0..ssh.key_len_text], if (name.len > 0) " " else "", name }) catch return sshPage(ctx, "Invalid key.", false);
    if (saveSettings(text)) |problem| return sshPage(ctx, problem, false);
    sshPage(ctx, "The key is saved. You can now log in with SSH.", true);
}

fn postSshRemove(ctx: *Context, body: []const u8) void {
    var buffer: [16]u8 = undefined;
    const name = formValue(body, "slot", &buffer) orelse "";
    for (config.ssh_keys) |slot| {
        if (!std.mem.eql(u8, name, @tagName(slot))) continue;
        var line: [32]u8 = undefined;
        if (saveSettings(std.fmt.bufPrint(&line, "{s}=\n", .{name}) catch unreachable)) |problem| return sshPage(ctx, problem, false);
        return sshPage(ctx, "The key is removed.", true);
    }
    sshPage(ctx, "That key is not there.", false);
}

fn postSshPassword(ctx: *Context, body: []const u8) void {
    var buffer: [8]u8 = undefined;
    const on = std.mem.eql(u8, formValue(body, "password", &buffer) orelse "", "on");
    if (saveSettings(if (on) "ssh_password=on\n" else "ssh_password=off\n")) |problem| return sshPage(ctx, problem, false);
    sshPage(ctx, if (on) "The admin password now works for SSH." else "Only the keys can log in now.", true);
}

fn postWps(ctx: *Context) void {
    var reply: [64]u8 = undefined;
    if (!std.mem.eql(u8, askInit("wps", &reply) orelse "", "ok")) return simplePage(ctx, "WPS", "That did not work.", false);
    simplePage(ctx, "WPS", "WPS is active for two minutes. Press the WPS button on the other device.", true);
}

fn restartCommand(ctx: *Context, command: []const u8, title: []const u8, body: []const u8) void {
    var reply: [64]u8 = undefined;
    if (!std.mem.eql(u8, askInit(command, &reply) orelse "", "ok")) return simplePage(ctx, title, "That did not work.", false);
    waitPage(ctx, title, body, .restart);
}

fn postUpgrade(ctx: *Context, request: *const Request) void {
    const session = ctx.session orelse return respond(ctx, "403 Forbidden", "text/plain", "Forbidden\n");
    if (!session.authed) return respond(ctx, "403 Forbidden", "text/plain", "Forbidden\n");
    if (request.too_large) return firmwareProblem(ctx, "The file is too large.");
    const body = request.body;
    const boundary = http.boundaryOf(request.content_type) orelse return firmwareProblem(ctx, "Invalid upload.");
    const csrf = http.multipartPart(body, boundary, "csrf") orelse "";
    if (csrf.len != 32 or !std.crypto.timing_safe.eql([32]u8, csrf[0..32].*, session.csrf)) {
        return respond(ctx, "403 Forbidden", "text/plain", "Forbidden\n");
    }
    const data = http.multipartPart(body, boundary, "firmware") orelse return firmwareProblem(ctx, "No file in the upload.");
    const info = image.validate(data) catch |err| {
        var text: [128]u8 = undefined;
        return firmwareProblem(ctx, std.fmt.bufPrint(&text, "This is not a valid firmware for this device ({s}).", .{@errorName(err)}) catch "Invalid firmware.");
    };
    util.createFile(init.upload_path, data, 0o600) catch return firmwareProblem(ctx, "Could not save the file.");

    var buffer: [8192]u8 = undefined;
    var text: Text = .{ .buffer = &buffer };
    pageStart(&text, ctx, "Upgrade");
    text.add("<section><h2>Confirm upgrade</h2><table>");
    row(&text, "Type", if (info.kind == .own) "Jensen firmware (this one)" else "Other firmware (such as the original)");
    var name: [32]u8 = undefined;
    var name_len: usize = 0;
    for (info.name) |c| {
        if (c == 0) break;
        name[name_len] = if (c >= 0x20 and c < 0x7f) c else '?';
        name_len += 1;
    }
    row(&text, "Name", name[0..name_len]);
    var size: [32]u8 = undefined;
    row(&text, "Size", std.fmt.bufPrint(&size, "{d} bytes", .{info.size}) catch "");
    text.add("</table><p>Do not switch the power off while the firmware is written. It takes a minute or two, and the device restarts by itself.</p>");
    if (info.kind == .foreign) text.add("<p class=\"err\">Other firmware erases these settings.</p>");
    text.add("<form method=\"post\" action=\"/upgrade/confirm\">");
    csrfField(&text, ctx);
    text.add("<button class=\"danger\">Write firmware</button></form></section>");
    sendPage(ctx, &text);
}

fn postConfirmUpgrade(ctx: *Context) void {
    var reply: [128]u8 = undefined;
    const answer = askInit("upgrade", &reply) orelse "error";
    if (std.mem.eql(u8, answer, "ok")) {
        return waitPage(ctx, "Upgrading", "Writing the firmware now. Do not switch the power off.", .upgrade);
    }
    var text: [160]u8 = undefined;
    firmwareProblem(ctx, std.fmt.bufPrint(&text, "The upgrade was refused: {s}", .{answer}) catch "The upgrade was refused.");
}

fn csrfValid(ctx: *Context, body: []const u8) bool {
    const session = ctx.session orelse return false;
    var buffer: [64]u8 = undefined;
    const token = formValue(body, "csrf", &buffer) orelse return false;
    if (token.len != 32) return false;
    return std.crypto.timing_safe.eql([32]u8, token[0..32].*, session.csrf);
}

fn route(ctx: *Context, request: *const Request) void {
    const eql = std.mem.eql;
    const get = eql(u8, request.method, "GET") or eql(u8, request.method, "HEAD");
    const post = eql(u8, request.method, "POST");
    const path = request.path;

    if (get and eql(u8, path, "/style.css")) return respond(ctx, "200 OK", "text/css; charset=utf-8", css);
    if (get and eql(u8, path, "/wait.js")) return respond(ctx, "200 OK", "text/javascript; charset=utf-8", wait_script);
    if (get and eql(u8, path, "/alive")) {
        var id: [64]u8 = undefined;
        return respond(ctx, "200 OK", "text/plain", bootId(&id));
    }
    if (get and eql(u8, path, "/favicon.ico")) return respond(ctx, "404 Not Found", "text/plain", "");
    if (!get and !post) return respond(ctx, "405 Method Not Allowed", "text/plain", "Method not allowed\n");

    var config_buffer: [4096]u8 = undefined;
    const settings = askInit("config", &config_buffer) orelse return respond(ctx, "503 Service Unavailable", "text/plain", "System not ready\n");
    const admin_set = eql(u8, initValue(settings, "admin_set"), "yes");
    noteStart(settings);

    // Every visitor gets a session for the CSRF token, logged in or not.
    if (ctx.session == null) {
        ctx.session = newSession(false, ctx.now);
        ctx.set_cookie = true;
    }
    const session = ctx.session.?;
    if (post and !csrfValid(ctx, request.body)) return respond(ctx, "403 Forbidden", "text/plain", "Forbidden: refresh the page and try again\n");

    if (!admin_set) {
        if (post and eql(u8, path, "/setup")) return postSetup(ctx, request.body, admin_set);
        if (get and eql(u8, path, "/")) return setupPage(ctx, null);
        return redirect(ctx, "/");
    }
    if (!session.authed) {
        if (post and eql(u8, path, "/login")) return postLogin(ctx, request.body);
        if (get and eql(u8, path, "/")) return loginPage(ctx, null);
        return redirect(ctx, "/");
    }

    if (hidden(path)) return hiddenPage(ctx);
    if (get) {
        if (eql(u8, path, "/")) return statusPage(ctx);
        if (eql(u8, path, "/wifi")) return wifiPage(ctx, null, true);
        if (eql(u8, path, "/uplink")) return uplinkPage(ctx, null, true);
        if (eql(u8, path, "/ssh")) return sshPage(ctx, null, true);
        if (eql(u8, path, "/system")) return systemPage(ctx, null);
        if (eql(u8, path, "/log")) return logPage(ctx, eql(u8, request.query, "all"));
        if (eql(u8, path, "/log.txt")) return logFile(ctx);
        return respond(ctx, "404 Not Found", "text/plain", "Not found\n");
    }
    if (eql(u8, path, "/logout")) {
        session.used = false;
        ctx.session = null;
        ctx.clear_cookie = true;
        return redirect(ctx, "/");
    }
    if (eql(u8, path, "/wifi")) return postWifi(ctx, request.body);
    if (eql(u8, path, "/uplink")) return postUplink(ctx, request.body);
    if (eql(u8, path, "/scan")) return postScan(ctx);
    if (eql(u8, path, "/password")) return postPassword(ctx, request.body);
    if (eql(u8, path, "/repeater")) return postRepeater(ctx, request.body);
    if (eql(u8, path, "/ssh")) return postSsh(ctx, request.body);
    if (eql(u8, path, "/ssh/remove")) return postSshRemove(ctx, request.body);
    if (eql(u8, path, "/ssh/password")) return postSshPassword(ctx, request.body);
    if (eql(u8, path, "/wps")) return postWps(ctx);
    if (eql(u8, path, "/reboot")) return restartCommand(ctx, "reboot", "Restarting", "The device is restarting.");
    if (eql(u8, path, "/reset")) {
        var confirm: [8]u8 = undefined;
        if (formValue(request.body, "confirm", &confirm) == null) return systemPage(ctx, .{ .section = .reset, .text = "Tick the box to confirm." });
        return restartCommand(ctx, "reset", "Factory reset", "Erasing all settings and restarting. The Wi-Fi network goes back to its first name and password.");
    }
    if (eql(u8, path, "/upgrade/confirm")) return postConfirmUpgrade(ctx);
    respond(ctx, "404 Not Found", "text/plain", "Not found\n");
}

const upgrade_path = "/upgrade";

const site: http.Site = .{
    .upload_path = upgrade_path,
    .max_upload = image.max_foreign_size + 65536,
    .mayUpload = mayUpload,
    .answer = answerRequest,
};

fn mayUpload(request: *const Request) bool {
    const session = findSession(request.sid, util.nowMs()) orelse return false;
    return session.authed;
}

fn answerRequest(output: *http.Output, request: *const Request) void {
    var ctx: Context = .{ .output = output, .now = util.nowMs() };
    ctx.session = findSession(request.sid, ctx.now);
    if (std.mem.eql(u8, request.method, "POST") and std.mem.eql(u8, request.path, upgrade_path)) return postUpgrade(&ctx, request);
    route(&ctx, request);
}

pub fn main(args: []const []const u8) !u8 {
    var listen_fd: posix.fd_t = 3;
    // For development: "jensen web --port N" listens by itself.
    if (args.len == 2 and std.mem.eql(u8, args[0], "--port")) {
        listen_fd = try posix.socket(linux.AF.INET, posix.SOCK.STREAM | posix.SOCK.CLOEXEC, 0);
        try posix.setsockopt(listen_fd, linux.SOL.SOCKET, linux.SO.REUSEADDR, &std.mem.toBytes(@as(c_int, 1)));
        var address = std.mem.zeroes(linux.sockaddr.in);
        address.family = linux.AF.INET;
        address.port = std.mem.nativeToBig(u16, try std.fmt.parseInt(u16, args[1], 10));
        try posix.bind(listen_fd, @ptrCast(&address), @sizeOf(linux.sockaddr.in));
        try posix.listen(listen_fd, 64);
    }
    // Idle connections stay in the kernel until they send something.
    posix.setsockopt(listen_fd, linux.IPPROTO.TCP, linux.TCP.DEFER_ACCEPT, &std.mem.toBytes(@as(c_int, 10))) catch {};
    util.log("web interface ready", .{});
    try http.serve(listen_fd, &site);
}

test "a network from the search" {
    var ssid: [32]u8 = undefined;
    const network = NearbyNetwork.parse("5g wpa 486f6d6520c386 -61", &ssid).?;
    try std.testing.expectEqualStrings("Home Æ", network.ssid);
    try std.testing.expectEqualStrings("5g", network.band);
    try std.testing.expectEqualStrings("-61", network.signal);
    for ([_][]const u8{ "", "5g", "6g wpa 48", "5g wpa9 48", "5g wpa", "5g wpa 4", "5g wpa zz", "5g wpa " ++ "48" ** 33 }) |bad| {
        try std.testing.expect(NearbyNetwork.parse(bad, &ssid) == null);
    }
}

test "messages in the kernel log" {
    const entry = parseRecord("14,339,5140900,-;jensen: starting\n SUBSYSTEM=x\n").?;
    try std.testing.expectEqual(@as(u8, 6), entry.level);
    try std.testing.expectEqual(@as(u64, 5), entry.seconds);
    try std.testing.expectEqualStrings("jensen: starting", entry.message);
    try std.testing.expect(parseRecord("no record") == null);
}

/// What a page sends to the browser, for the tests.
fn sentBy(page: *const fn (ctx: *Context) void, buffer: []u8) ![]const u8 {
    var fds: [2]i32 = undefined;
    if (posix.errno(linux.socketpair(linux.AF.UNIX, posix.SOCK.STREAM, 0, &fds)) != .SUCCESS) return error.NoSocket;
    defer posix.close(fds[0]);
    var output: http.Output = .{ .fd = fds[1] };
    var ctx: Context = .{ .output = &output, .now = 0 };
    page(&ctx);
    posix.close(fds[1]);
    var len: usize = 0;
    while (true) {
        const n = try posix.read(fds[0], buffer[len..]);
        if (n == 0) return buffer[0..len];
        len += n;
    }
}

test "only the page that waits may run a script" {
    var buffer: [16384]u8 = undefined;
    const waiting = try sentBy(struct {
        fn page(ctx: *Context) void {
            waitPage(ctx, "Restarting", "The device is restarting.", .restart);
        }
    }.page, &buffer);
    try std.testing.expect(std.mem.indexOf(u8, waiting, "base-uri 'none'; script-src 'self'; connect-src 'self'\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, waiting, "<script src=\"/wait.js\">") != null);
    const searching = try sentBy(searchingPage, &buffer);
    try std.testing.expect(std.mem.indexOf(u8, searching, "base-uri 'none'\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, searching, "\r\nRefresh: 9; url=/uplink\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, searching, "script") == null);
}

test "the menu follows the switch" {
    var buffer: [16384]u8 = undefined;
    const Menu = struct {
        fn page(ctx: *Context) void {
            var session: Session = .{ .used = true, .authed = true, .csrf = @splat('a') };
            ctx.session = &session;
            simplePage(ctx, "Test", "Test", true);
        }
    };
    defer mode = .ap;
    for ([_]Mode{ .ap, .repeater, .client, .rescue }) |position| {
        mode = position;
        const page = try sentBy(Menu.page, &buffer);
        try std.testing.expectEqual(position != .client, std.mem.indexOf(u8, page, "href=\"/wifi\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, page, "href=\"/uplink\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, page, modeName(@tagName(position))) != null);
    }
}

test cut {
    try std.testing.expectEqualStrings("Mac", cut("Mac", 5));
    try std.testing.expectEqualStrings("abc", cut("abcdef", 3));
    try std.testing.expectEqualStrings("ab", cut("abæd", 3));
    try std.testing.expectEqualStrings("abæ", cut("abæd", 4));
}

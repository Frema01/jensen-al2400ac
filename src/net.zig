//! Board interfaces, radios and the files for hostapd, wpa_supplicant and
//! udhcpd.

const std = @import("std");
const util = @import("util.zig");
const config = @import("config.zig");
const mode = @import("mode.zig");

pub const Band = enum { @"2g", @"5g" };

pub const bridge = "br-lan";
pub const uplink = "sta";
pub const fallback_ip = [4]u8{ 192, 168, 1, 250 };
pub const fallback_prefix = 24;
/// Wi-Fi clients in rescue mode. They get addresses from a part of the
/// fallback network that is routed to the access point. The LAN port is kept
/// apart, so the DHCP server never answers on a network that has its own.
pub const rescue_net = [4]u8{ 192, 168, 1, 64 };
pub const rescue_prefix = 26;
pub const rescue_ssid = "Jensen-Rescue";
/// The network of a new installation when the stock firmware's network cannot
/// be read. The password is public, so the web interface asks for a new one.
pub const setup_ssid = "Jensen-Setup";
pub const setup_key = "jensen-setup";
pub const hostapd_dir = "/run/hostapd";
pub const wpa_dir = "/run/wpa_supplicant";
pub const wpa_config = "/run/wpa_supplicant.conf";

pub fn apName(band: Band) []const u8 {
    return switch (band) {
        .@"2g" => "ap2g",
        .@"5g" => "ap5g",
    };
}

pub const Name = struct {
    data: [16]u8 = undefined,
    len: usize = 0,

    pub fn set(self: *Name, text: []const u8) void {
        self.len = @min(text.len, self.data.len);
        @memcpy(self.data[0..self.len], text[0..self.len]);
    }

    pub fn get(self: *const Name) []const u8 {
        return self.data[0..self.len];
    }
};

/// Interface names of this board.
pub const Board = struct {
    lan: Name = .{},
    phy2g: Name = .{},
    phy5g: Name = .{},

    pub fn phy(self: *const Board, band: Band) []const u8 {
        return switch (band) {
            .@"2g" => self.phy2g.get(),
            .@"5g" => self.phy5g.get(),
        };
    }

    /// Finds the radios. The MT7620 radio (2.4 GHz) sits on the SoC bus,
    /// the MT7610E (5 GHz) on PCIe. The kernel command line can name them
    /// with jensen.phy2g= and jensen.phy5g= (used in QEMU).
    pub fn detect(cmdline: []const u8) Board {
        var board: Board = .{};
        board.lan.set(mode.cmdlineValue(cmdline, "jensen.lan") orelse "eth0");
        if (mode.cmdlineValue(cmdline, "jensen.phy2g")) |name| board.phy2g.set(name);
        if (mode.cmdlineValue(cmdline, "jensen.phy5g")) |name| board.phy5g.set(name);
        if (board.phy2g.len > 0 and board.phy5g.len > 0) return board;

        var dir = std.fs.openDirAbsolute("/sys/class/ieee80211", .{ .iterate = true }) catch return board;
        defer dir.close();
        var entries = dir.iterate();
        while (entries.next() catch null) |entry| {
            var path: [96]u8 = undefined;
            var target: [128]u8 = undefined;
            const link = std.fmt.bufPrint(&path, "/sys/class/ieee80211/{s}", .{entry.name}) catch continue;
            const device = std.posix.readlink(link, &target) catch continue;
            switch (bandOfDevice(device) orelse continue) {
                .@"2g" => if (board.phy2g.len == 0) board.phy2g.set(entry.name),
                .@"5g" => if (board.phy5g.len == 0) board.phy5g.set(entry.name),
            }
        }
        return board;
    }

    /// The link of the phy itself has the whole device path. The one named
    /// "device" inside it is relative and lacks the name of the bus.
    fn bandOfDevice(path: []const u8) ?Band {
        if (std.mem.indexOf(u8, path, ".wmac/") != null) return .@"2g";
        if (std.mem.indexOf(u8, path, "/pci") != null) return .@"5g";
        return null;
    }
};

pub fn channelToFreq(band: Band, channel: u32) u32 {
    return switch (band) {
        .@"2g" => if (channel == 14) 2484 else 2407 + 5 * channel,
        .@"5g" => 5000 + 5 * channel,
    };
}

pub fn freqToChannel(freq: u32) ?u32 {
    if (freq == 2484) return 14;
    if (freq >= 2412 and freq <= 2472) return (freq - 2407) / 5;
    if (freq >= 5180 and freq <= 5885) return (freq - 5000) / 5;
    return null;
}

fn quoted(text: *util.Text, value: []const u8) void {
    // wpa_supplicant and hostapd accept a quoted string with no escapes;
    // the values were checked to be printable, so only '"' needs care.
    // Strings containing '"' are written as hex instead.
    text.add("\"");
    text.add(value);
    text.add("\"");
}

fn ssidLine(text: *util.Text, key: []const u8, ssid: []const u8) void {
    text.add(key);
    text.add("=");
    text.hex(ssid);
    text.add("\n");
}

fn keyLines(text: *util.Text, passphrase_key: []const u8, hex_key: []const u8, key: []const u8, quote: bool) void {
    if (key.len == 64) {
        text.print("{s}={s}\n", .{ hex_key, key });
    } else if (quote) {
        text.print("{s}=", .{passphrase_key});
        if (std.mem.indexOfScalar(u8, key, '"') == null) {
            quoted(text, key);
        } else {
            text.hex(key);
        }
        text.add("\n");
    } else {
        // hostapd takes the rest of the line as the passphrase.
        text.print("{s}={s}\n", .{ passphrase_key, key });
    }
}

/// hostapd configuration for one access point. `channel` overrides the
/// configured channel (repeater mode follows the uplink); the AP then uses
/// 20 MHz so it always fits next to the uplink.
/// `mac` is the LAN MAC address; both access points share a WPS UUID made
/// from it, so clients see one dual-band device and not a WPS overlap.
pub fn hostapdConfig(buffer: []u8, band: Band, settings: *const config.Config, channel: ?u32, bridged: bool, mac: [6]u8) []const u8 {
    var text: util.Text = .{ .buffer = buffer };
    text.print("interface={s}\ndriver=nl80211\nctrl_interface={s}\n", .{ apName(band), hostapd_dir });
    if (bridged) text.print("bridge={s}\n", .{bridge});
    ssidLine(&text, "ssid2", settings.get(.wifi_ssid));
    text.add("utf8_ssid=1\n");
    text.print("country_code={s}\nieee80211d=1\n", .{settings.get(.country)});
    const chosen = channel orelse std.fmt.parseInt(u32, settings.get(if (band == .@"2g") .channel_2g else .channel_5g), 10) catch 1;
    switch (band) {
        .@"2g" => {
            text.print("hw_mode=g\nchannel={d}\nieee80211n=1\nht_capab=[SHORT-GI-20]\n", .{chosen});
        },
        .@"5g" => {
            text.print("hw_mode=a\nchannel={d}\nieee80211n=1\nieee80211ac=1\n", .{chosen});
            if (channel == null and chosen >= 36 and chosen <= 48) {
                const plus = chosen == 36 or chosen == 44;
                text.print("ht_capab=[{s}][SHORT-GI-20][SHORT-GI-40]\n", .{if (plus) "HT40+" else "HT40-"});
                text.add("vht_oper_chwidth=1\nvht_oper_centr_freq_seg0_idx=42\nvht_capab=[SHORT-GI-80]\n");
            } else {
                text.add("ht_capab=[SHORT-GI-20]\nvht_oper_chwidth=0\n");
            }
        },
    }
    text.add("wmm_enabled=1\nauth_algs=1\n");
    const key = settings.get(.wifi_key);
    if (key.len > 0) {
        text.add("wpa=2\nwpa_key_mgmt=WPA-PSK\nrsn_pairwise=CCMP\n");
        keyLines(&text, "wpa_passphrase", "wpa_psk", key, false);
        if (settings.isOn(.wps)) {
            // Push button only; the AP PIN is never enabled.
            text.add("wps_state=2\neap_server=1\nconfig_methods=push_button virtual_push_button physical_push_button\n");
            text.add("ap_setup_locked=1\ndevice_name=Jensen AL2400AC\nmanufacturer=Jensen\nmodel_name=AL2400AC\n");
            text.add("device_type=6-0050F204-1\nuuid=4a656e73-656e-4150-a000-");
            text.hex(&mac);
            text.add("\n");
        }
    }
    return text.slice();
}

/// wpa_supplicant configuration for the uplink. Without a configured
/// uplink it has no networks but still answers WPS push button requests.
/// `own` are the addresses of our own access points. They can have the same
/// name as the router, and the device must not connect to itself.
pub fn wpaConfig(buffer: []u8, settings: *const config.Config, own: []const [6]u8) []const u8 {
    var text: util.Text = .{ .buffer = buffer };
    text.print("ctrl_interface={s}\nupdate_config=1\ncountry={s}\n", .{ wpa_dir, settings.get(.country) });
    text.add("device_name=Jensen AL2400AC\nmanufacturer=Jensen\nmodel_name=AL2400AC\nconfig_methods=push_button virtual_push_button physical_push_button\n");
    const ssid = settings.get(.uplink_ssid);
    if (ssid.len > 0) {
        text.add("network={\n");
        ssidLine(&text, "\tssid", ssid);
        text.add("\tscan_ssid=1\n");
        if (own.len > 0) {
            text.add("\tbssid_ignore=");
            for (own, 0..) |mac, i| {
                if (i > 0) text.add(" ");
                text.print("{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}", .{ mac[0], mac[1], mac[2], mac[3], mac[4], mac[5] });
            }
            text.add("\n");
        }
        const key = settings.get(.uplink_key);
        if (key.len == 0) {
            text.add("\tkey_mgmt=NONE\n");
        } else {
            text.add("\tkey_mgmt=WPA-PSK\n\t");
            keyLines(&text, "psk", "psk", key, true);
        }
        text.add("}\n");
    }
    return text.slice();
}

pub fn udhcpdConfig(buffer: []u8, interface: []const u8, first: u8, last: u8) []const u8 {
    var text: util.Text = .{ .buffer = buffer };
    text.print(
        \\interface {s}
        \\start 192.168.1.{d}
        \\end 192.168.1.{d}
        \\max_leases 31
        \\lease_file /run/udhcpd.leases
        \\option subnet 255.255.255.0
        \\option lease 120
        \\
    , .{ interface, first, last });
    return text.slice();
}

/// Reads the network that WPS wrote to the wpa_supplicant configuration.
pub fn wpsCredentials(text: []const u8, ssid_out: []u8, key_out: []u8) ?struct { ssid: []const u8, key: []const u8 } {
    // The last network block is the one WPS added.
    const start = std.mem.lastIndexOf(u8, text, "network={") orelse return null;
    var ssid: ?[]const u8 = null;
    var key: []const u8 = "";
    var lines = std.mem.splitScalar(u8, text[start..], '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t");
        if (std.mem.startsWith(u8, line, "ssid=")) ssid = decodeValue(line[5..], ssid_out);
        if (std.mem.startsWith(u8, line, "psk=")) key = decodeValue(line[4..], key_out) orelse "";
    }
    return .{ .ssid = ssid orelse return null, .key = key };
}

/// A wpa_supplicant value: "quoted" text, or hex. A 64-digit PSK stays hex.
fn decodeValue(value: []const u8, out: []u8) ?[]const u8 {
    if (value.len >= 2 and value[0] == '"' and value[value.len - 1] == '"') {
        const inner = value[1 .. value.len - 1];
        if (inner.len > out.len) return null;
        @memcpy(out[0..inner.len], inner);
        return out[0..inner.len];
    }
    if (value.len == 64) {
        @memcpy(out[0..64], value);
        return out[0..64];
    }
    return std.fmt.hexToBytes(out, value) catch null;
}

test "radios are told apart by their place in sysfs" {
    // Paths read from an AL2400AC.
    try std.testing.expectEqual(@as(?Band, .@"2g"), Board.bandOfDevice("../../devices/platform/10180000.wmac/ieee80211/phy1"));
    try std.testing.expectEqual(@as(?Band, .@"5g"), Board.bandOfDevice("../../devices/pci0000:00/0000:00:00.0/0000:01:00.0/ieee80211/phy0"));
    try std.testing.expectEqual(@as(?Band, null), Board.bandOfDevice("../../devices/virtual/mac80211_hwsim/hwsim0/ieee80211/phy0"));
}

test "hostapd config" {
    var settings = config.Config.defaults();
    try settings.set(.wifi_ssid, "Home");
    try settings.set(.wifi_key, "secret-1");
    var buffer: [2048]u8 = undefined;
    const text = hostapdConfig(&buffer, .@"5g", &settings, null, true, .{ 2, 0, 0, 0, 0, 1 });
    try std.testing.expect(std.mem.indexOf(u8, text, "ssid2=486f6d65\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "[HT40+]") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "wpa_passphrase=secret-1\n") != null);
}

test "the uplink stays away from our own access points" {
    var settings = config.Config.defaults();
    try settings.set(.uplink_ssid, "Home");
    try settings.set(.uplink_key, "secret-1");
    var buffer: [1024]u8 = undefined;
    const text = wpaConfig(&buffer, &settings, &.{ .{ 2, 0, 0, 0, 0, 1 }, .{ 2, 0, 0, 0, 0xab, 2 } });
    try std.testing.expect(std.mem.indexOf(u8, text, "\tbssid_ignore=02:00:00:00:00:01 02:00:00:00:ab:02\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, wpaConfig(&buffer, &settings, &.{}), "bssid_ignore") == null);
}

test "wps credentials" {
    const text = "ctrl_interface=/run/x\nnetwork={\n\tssid=\"Router\"\n\tpsk=\"password123\"\n}\n";
    var ssid: [64]u8 = undefined;
    var key: [64]u8 = undefined;
    const found = wpsCredentials(text, &ssid, &key).?;
    try std.testing.expectEqualStrings("Router", found.ssid);
    try std.testing.expectEqualStrings("password123", found.key);
    try std.testing.expectEqual(@as(?u32, 36), freqToChannel(5180));
}

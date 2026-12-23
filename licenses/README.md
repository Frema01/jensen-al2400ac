# Licenses

The firmware is made of these parts. The source code of all of them is in
`jensen-al2400ac-0.4.0-source.tar` in the
[release](https://github.com/Frema01/jensen-al2400ac/releases/tag/v0.4.0).

| Part | License | Text |
| --- | --- | --- |
| This project | GPL-2.0 | [LICENSE](../LICENSE) |
| Linux 6.12.123 | GPL-2.0 with syscall note | [LICENSE](../LICENSE), [linux.txt](linux.txt) |
| OpenWrt 25.12, support for ramips | GPL-2.0 | [LICENSE](../LICENSE) |
| BusyBox 1.37.0 | GPL-2.0 | [LICENSE](../LICENSE) |
| Dropbear 2026.95 | MIT and others | [dropbear.txt](dropbear.txt) |
| hostapd and wpa_supplicant 2.11 | BSD | [hostapd.txt](hostapd.txt) |
| libnl-tiny | LGPL-2.1 | [libnl-tiny.txt](libnl-tiny.txt) |
| musl, the C library | MIT | [musl.txt](musl.txt) |
| Zig 0.15.2, standard library | MIT | [zig.txt](zig.txt) |
| wireless-regdb, `regulatory.db` | ISC | [wireless-regdb.txt](wireless-regdb.txt) |
| Firmware of the 5 GHz radio, `mt7610e.bin` | MediaTek | [mediatek.txt](mediatek.txt) |

`mt7610e.bin` is not free software and has no source code. MediaTek allows
sharing it for use with its chips, but not as a part of the Linux kernel. It is a
separate file in the root file system.

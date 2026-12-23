# Building and changing the firmware

You do not need this to use the firmware. See the [README](README.md) for that.

It is written in Zig, on Linux 6.12, BusyBox, hostapd and Dropbear.

## Building

On Ubuntu 24.04 with [Zig 0.15.2](https://ziglang.org/download/):

```sh
sudo apt install build-essential gcc-mipsel-linux-gnu binutils-mipsel-linux-gnu \
    bison flex bc python3 squashfs-tools xz-utils zstd qemu-system-mips \
    linux-firmware wireless-regdb
make ZIG=/path/to/zig UPSTREAM=/path/to/sources
```

The easy way is the file `jensen-al2400ac-0.4.0-source.tar` in the
[release](https://github.com/Frema01/jensen-al2400ac/releases/tag/v0.4.0). It has
all the sources. Unpack it and run `sh build.sh /path/to/zig`.

Otherwise, `UPSTREAM` holds these, unpacked:

- [linux-6.12.123](https://cdn.kernel.org/pub/linux/kernel/v6.x/linux-6.12.123.tar.xz)
- `openwrt-25.12-ramips`: `target/linux/ramips` from OpenWrt 25.12, commit `28b2ec11ef18`
- [busybox-1.37.0](https://busybox.net/downloads/busybox-1.37.0.tar.bz2)
- [dropbear-2026.95](https://matt.ucc.asn.au/dropbear/releases/dropbear-2026.95.tar.bz2)
- [hostapd-2.11](https://w1.fi/releases/hostapd-2.11.tar.gz)
- [wpa_supplicant-2.11](https://w1.fi/releases/wpa_supplicant-2.11.tar.gz)
- [libnl-tiny-2025.12.02~40493a65](https://sources.openwrt.org/libnl-tiny-2025.12.02~40493a65.tar.zst)

The firmware of the 5 GHz radio, `mediatek/mt7610e.bin`, comes from the package
`linux-firmware`. Its license does not allow it inside the kernel, so it is in the
root file system. The RAM image is all kernel and does without it.

`make source` packs all of this into one file for a release. `make ram` builds the
RAM image. `make SSH_KEY=~/.ssh/id_ed25519.pub` builds in
your own key; do not share such an image.

## Tests

```sh
make test         # unit tests
make qemu-test    # the whole firmware in QEMU
make uboot-test UBOOT=mtd0.bin FLASH=flash.bin   # with your own flash backup
```

QEMU has simulated radios, so the real drivers are only tested on the device.

## Hardware and flash

MT7620A (MIPS 24Kc), 32 MiB RAM, 4 MiB SPI flash, MT7610E for 5 GHz, one
Ethernet port, U-Boot 1.1.3. GPIOs are in `board/jensen-al2400ac.dts`.

| Partition | Offset | Size |
| --- | ---: | ---: |
| `u-boot` | `0x000000` | `0x30000` |
| `u-boot-env` | `0x030000` | `0x10000` |
| `factory` | `0x040000` | `0x10000` |
| `cimage` (vendor settings) | `0x050000` | `0x20000` |
| `firmware` | `0x070000` | `0x390000` |
| `rootfs`, inside `firmware` | `0x2c0000` | `0x120000` |
| `jensen-config`, inside `firmware` | `0x3e0000` | `0x20000` |

The image format is described in `src/image.zig`.

#!/bin/sh
# Build the kernel for the Jensen board (default) or the QEMU test machine.
#
#   scripts/build-kernel.sh [device|ram|qemu]
#
# device: $BUILD/kernel-device/kernel.lzma (vmlinux.bin + DTB, LZMA), kernel.bin
#         (the same, unpacked) and entry (entry point for the uImage header)
# ram:    the same in $BUILD/kernel-ram, with the whole root file system inside
# qemu:   $BUILD/kernel-qemu/vmlinux
#
# All of them contain a small file system with the first stage of the start-up,
# so scripts/build-rootfs.sh must have run first.
#
# FIRMWARE_DIR must contain regulatory.db. By default it is taken from the build
# machine's /lib/firmware.
set -eu

target=${1:-device}
repo=$(cd "$(dirname "$0")/.." && pwd)
build=${BUILD:-$repo/build}
tree=$build/linux
out=$build/kernel-$target
cross=${CROSS_COMPILE:-mipsel-linux-gnu-}
jobs=${JOBS:-$(nproc)}

initramfs=$build/initramfs.list
case $target in
    device) fragment=$repo/board/kernel.config; dts=jensen-al2400ac ;;
    ram) fragment=$repo/board/kernel.config; dts=jensen-al2400ac-ram; initramfs=$build/rootfs-ram.list ;;
    qemu) fragment=$repo/board/qemu-kernel.config; dts= ;;
    *) echo "usage: $0 [device|ram|qemu]" >&2; exit 2 ;;
esac
[ -d "$tree" ] || { echo "run scripts/prepare-kernel.sh first" >&2; exit 1; }
[ -f "$initramfs" ] || { echo "run scripts/build-rootfs.sh first" >&2; exit 1; }

# The rules for radio channels in each country.
fw=${FIRMWARE_DIR:-$build/firmware}
if [ -z "${FIRMWARE_DIR:-}" ]; then
    mkdir -p "$fw"
    cp /lib/firmware/regulatory.db "$fw/"
fi

# Shown in /proc/version instead of the names of the build machine.
export KBUILD_BUILD_USER=jensen KBUILD_BUILD_HOST=build

mkdir -p "$out"
sed -e "s|@FIRMWARE_DIR@|$fw|" -e "s|@INITRAMFS@|$initramfs|" "$fragment" > "$out/fragment.config"
make -s -C "$tree" O="$out" ARCH=mips CROSS_COMPILE="$cross" \
    KCONFIG_ALLCONFIG="$out/fragment.config" allnoconfig

# allnoconfig silently drops options whose dependencies are not met.
missing=0
while IFS= read -r line; do
    case $line in ''|'#'*) continue ;; esac
    if ! grep -qxF "$line" "$out/.config"; then
        echo "not applied: $line" >&2
        missing=1
    fi
done < "$out/fragment.config"
[ "$missing" -eq 0 ] || exit 1

make -s -C "$tree" O="$out" ARCH=mips CROSS_COMPILE="$cross" -j"$jobs" vmlinux

if [ -n "$dts" ]; then
    ${cross}cpp -nostdinc -undef -x assembler-with-cpp -D__DTS__ \
        -I "$repo/board" -I "$tree/include" -I "$tree/arch/mips/boot/dts" \
        -I "${UPSTREAM:-$repo/../upstream}/openwrt-25.12-ramips/dts" \
        "$repo/board/$dts.dts" | "$out/scripts/dtc/dtc" -q -I dts -O dtb -o "$out/jensen.dtb" -
    ${cross}objcopy -O binary -R .comment -R .note -S "$out/vmlinux" "$out/vmlinux.bin"
    cat "$out/vmlinux.bin" "$out/jensen.dtb" > "$out/kernel.bin"
    rm -f "$out/kernel.lzma"
    xz --format=lzma --lzma1=preset=9,dict=1MiB -c "$out/kernel.bin" > "$out/kernel.lzma"
    ${cross}nm "$out/vmlinux" | awk '$3 == "kernel_entry" { print "0x" $1 }' > "$out/entry"
    echo "$target: kernel.lzma $(wc -c < "$out/kernel.lzma") bytes, unpacked $(wc -c < "$out/kernel.bin"), entry $(cat "$out/entry")"
else
    echo "vmlinux $(wc -c < "$out/vmlinux") bytes"
fi

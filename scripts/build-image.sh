#!/bin/sh
# Packs the firmware images.
#
#   scripts/build-image.sh         $BUILD/jensen-al2400ac.bin: the firmware, for
#                                  the web upgrade or the bootloader's recovery
#   scripts/build-image.sh ram     $BUILD/jensen-al2400ac-ram.bin: the same system
#                                  as a RAM image. The bootloader's recovery starts
#                                  it without writing the flash.
set -eu

repo=$(cd "$(dirname "$0")/.." && pwd)
build=${BUILD:-$repo/build}
name="Jensen AL2400AC $(cat "$build/rootfs/etc/jensen-release")"

if [ "${1:-}" = ram ]; then
    kernel=$build/kernel-ram
    output=$build/jensen-al2400ac-ram.bin
    "$build/host/jensen-mkimage" --ram yes \
        --kernel "$kernel/kernel.lzma" \
        --unpacked "$(wc -c < "$kernel/kernel.bin")" \
        --entry "$(cat "$kernel/entry")" \
        --name "$name RAM" \
        -o "$output"
else
    kernel=$build/kernel-device
    output=$build/jensen-al2400ac.bin
    "$build/host/jensen-mkimage" \
        --kernel "$kernel/kernel.lzma" \
        --unpacked "$(wc -c < "$kernel/kernel.bin")" \
        --entry "$(cat "$kernel/entry")" \
        --rootfs "$build/rootfs.sqfs" \
        --name "$name" \
        -o "$output"
    "$build/host/jensen-mkimage" --check "$output"
fi
sha256sum "$output"

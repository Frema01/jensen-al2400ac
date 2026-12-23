#!/bin/sh
# Builds the firmware from the source package, where this file is called
# build.sh. It needs Zig 0.15.2 and the packages in jensen-firmware/DEVELOPERS.md.
#
#   sh build.sh /path/to/zig
set -eu

here=$(cd "$(dirname "$0")" && pwd)
zig=$(command -v "${1:-zig}") || { echo "usage: sh build.sh /path/to/zig" >&2; exit 2; }
zig=$(cd "$(dirname "$zig")" && pwd)/$(basename "$zig")

cd "$here"
sha256sum -c --quiet SHA256SUMS
cd "$here/upstream"
for archive in *.tar.*; do
    [ -d "${archive%.tar.*}" ] || tar -xf "$archive"
done

export FIRMWARE_DIR="$here/firmware" RADIO_FIRMWARE="$here/firmware/mt7610e.bin"
cd "$here/jensen-firmware"
make image ram ZIG="$zig" UPSTREAM="$here/upstream"
ls -l "$here"/jensen-firmware/build/*.bin

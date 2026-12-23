#!/bin/sh
# Packs everything the firmware is built from into one file, for the release:
# the last commit of this repository, the sources in UPSTREAM and the two files
# for the radios. scripts/build-from-package.sh builds the firmware from it.
#
# Output: $BUILD/jensen-al2400ac-VERSION-source.tar
set -eu

repo=$(cd "$(dirname "$0")/.." && pwd)
upstream=$(cd "${UPSTREAM:-$repo/../upstream}" && pwd)
build=${BUILD:-$repo/build}
firmware=${FIRMWARE_DIR:-/lib/firmware}
radio=${RADIO_FIRMWARE:-/lib/firmware/mediatek/mt7610e.bin}
name=jensen-al2400ac-$(cat "$repo/VERSION")-source
stage=$build/$name

rm -rf "$stage"
mkdir -p "$stage/upstream" "$stage/firmware"
date=$(git -C "$repo" log -1 --format=%ct)
pack() { tar --sort=name --owner=0 --group=0 --numeric-owner --mtime="@$date" "$@"; }

git -C "$repo" archive --prefix=jensen-firmware/ HEAD . ':(exclude)download' | tar -x -C "$stage"
cp "$repo/scripts/build-from-package.sh" "$stage/build.sh"

# The archives as they were published, or a new one where there is none.
for source in linux-6.12.123 openwrt-25.12-ramips busybox-1.37.0 dropbear-2026.95 \
    hostapd-2.11 wpa_supplicant-2.11 'libnl-tiny-2025.12.02~40493a65'; do
    archive=
    for file in "$upstream/$source".tar.*; do [ ! -f "$file" ] || archive=$file; done
    if [ -n "$archive" ]; then
        cp "$archive" "$stage/upstream/"
    else
        pack -C "$upstream" -cJf "$stage/upstream/$source.tar.xz" "$source"
    fi
done

cp "$firmware/regulatory.db" "$stage/firmware/"
if [ -f "$radio" ]; then
    cp "$radio" "$stage/firmware/mt7610e.bin"
else
    zstd -q -d "$radio.zst" -o "$stage/firmware/mt7610e.bin"
fi

cat > "$stage/README.txt" <<END
Source code of the Jensen AL2400AC firmware, version $(cat "$repo/VERSION").

You do not need this to use the firmware.

jensen-firmware/  the project itself, with the licenses of all parts in licenses/
upstream/         Linux, OpenWrt, BusyBox, Dropbear, hostapd, wpa_supplicant, libnl-tiny
firmware/         files for the radios, see licenses/mediatek.txt and wireless-regdb.txt
build.sh          builds the firmware: sh build.sh /path/to/zig

Building needs Zig 0.15.2 and the Ubuntu packages in jensen-firmware/DEVELOPERS.md.
END

(cd "$stage" && find . -type f ! -name SHA256SUMS | LC_ALL=C sort | xargs -d '\n' sha256sum > SHA256SUMS)
pack -C "$build" -cf "$build/$name.tar" "$name"
ls -l "$stage/upstream" "$build/$name.tar"

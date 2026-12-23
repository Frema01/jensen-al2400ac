#!/bin/sh
# Prepare a Linux 6.12 tree with OpenWrt's ramips support and the Jensen
# patches in $BUILD/linux.
#
# UPSTREAM must hold linux-6.12.123/ and openwrt-25.12-ramips/ (the
# target/linux/ramips directory of OpenWrt 25.12, commit in its SOURCE file).
set -eu

repo=$(cd "$(dirname "$0")/.." && pwd)
upstream=${UPSTREAM:-$repo/../upstream}
build=${BUILD:-$repo/build}
linux_src=$upstream/linux-6.12.123
openwrt=$upstream/openwrt-25.12-ramips
tree=$build/linux

for dir in "$linux_src" "$openwrt/files" "$openwrt/patches-6.12"; do
    [ -d "$dir" ] || { echo "missing $dir" >&2; exit 1; }
done

rm -rf "$tree"
mkdir -p "$build"
cp -a "$linux_src" "$tree"
cp -a "$openwrt/files/." "$tree/"
for patch in "$openwrt"/patches-6.12/*.patch "$repo"/board/patches/*.patch; do
    patch -d "$tree" -p1 -s -f < "$patch"
done
echo "prepared $tree"

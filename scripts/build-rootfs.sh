#!/bin/sh
# Assembles the root file system and packs it as SquashFS (xz). Also writes the
# file lists of the two file systems that can go inside the kernel.
#
# Output: $BUILD/rootfs.sqfs
#         $BUILD/initramfs.list    first stage and rescue mode
#         $BUILD/rootfs-ram.list   the whole root file system (RAM image)
#
# RADIO_FIRMWARE is the file mediatek/mt7610e.bin of linux-firmware. By default
# it is taken from the build machine's /lib/firmware.
set -eu

repo=$(cd "$(dirname "$0")/.." && pwd)
build=${BUILD:-$repo/build}
userspace=$build/userspace
version=${VERSION:-$(cat "$repo/VERSION")}
root=$build/rootfs

rm -rf "$root"
mkdir -p "$root/bin" "$root/sbin" "$root/usr/bin" "$root/usr/sbin" "$root/etc" \
    "$root/dev" "$root/proc" "$root/sys" "$root/tmp" "$root/run" "$root/test"
install -m 0755 "$userspace/busybox" "$root/bin/busybox"
install -m 0755 "$userspace/jensen" "$root/bin/jensen"
install -m 0755 "$userspace/hostapd" "$root/usr/sbin/hostapd"
install -m 0755 "$userspace/wpa_supplicant" "$root/usr/sbin/wpa_supplicant"
install -m 0755 "$userspace/dropbearmulti" "$root/usr/sbin/dropbearmulti"

# BusyBox applets, listed by the BusyBox build.
for applet in $(cat "$userspace/busybox.applets"); do
    case $applet in busybox|init|linuxrc) continue ;; esac
    ln -s busybox "$root/bin/$applet"
done
ln -s ../bin/jensen "$root/sbin/init"
ln -s jensen "$root/bin/jensen-dhcp"
ln -s tmp "$root/var"

printf 'root:x:0:0:root:/:/bin/sh\nweb:x:100:100:web:/:/bin/false\n' > "$root/etc/passwd"
printf 'root:x:0:\nweb:x:100:\n' > "$root/etc/group"
printf '%s\n' "$version" > "$root/etc/jensen-release"
chmod 0644 "$root/etc/passwd" "$root/etc/group" "$root/etc/jensen-release"
install -m 0644 "$repo/board/profile" "$root/etc/profile"

# The 5 GHz radio gets its firmware from here. MediaTek allows sharing it, but
# not as a part of the Linux kernel, so it is left out of the lists below. The
# RAM image, which is all kernel, has 2.4 GHz only.
radio=${RADIO_FIRMWARE:-/lib/firmware/mediatek/mt7610e.bin}
mkdir -p "$root/lib/firmware/mediatek"
if [ -f "$radio" ]; then
    cp "$radio" "$root/lib/firmware/mediatek/mt7610e.bin"
else
    zstd -q -d "$radio.zst" -o "$root/lib/firmware/mediatek/mt7610e.bin"
fi
chmod 0644 "$root/lib/firmware/mediatek/mt7610e.bin"

# SSH_KEY is a public key file (Ed25519) that may log in from the first start.
# The comment, which often holds a name, is left out.
if [ -n "${SSH_KEY:-}" ]; then
    awk '$1 == "ssh-ed25519" { print $1, $2; found = 1; exit } END { exit !found }' "$SSH_KEY" > "$root/etc/ssh-key" ||
        { echo "$SSH_KEY is not an Ed25519 public key" >&2; exit 1; }
    chmod 0644 "$root/etc/ssh-key"
fi

rm -f "$build/rootfs.sqfs"
mksquashfs "$root" "$build/rootfs.sqfs" -comp xz -Xdict-size 100% -b 256K \
    -all-root -noappend -no-xattrs -quiet
ls -l "$build/rootfs.sqfs"

# Lists for the kernel's usr/gen_init_cpio.
nodes='nod /dev/console 0600 0 0 c 5 1
nod /dev/null 0666 0 0 c 1 3
slink /init /bin/jensen 0777 0 0'
{
    for dir in bin dev etc proc sys tmp run test newroot usr usr/sbin; do echo "dir /$dir 0755 0 0"; done
    echo "file /bin/jensen $root/bin/jensen 0755 0 0"
    echo "file /usr/sbin/hostapd $root/usr/sbin/hostapd 0755 0 0"
    echo "file /usr/sbin/dropbearmulti $root/usr/sbin/dropbearmulti 0755 0 0"
    echo "file /usr/sbin/busybox $userspace/busybox-rescue 0755 0 0"
    for applet in $(cat "$userspace/busybox-rescue.applets"); do
        case $applet in busybox|init|linuxrc) continue ;; esac
        echo "slink /bin/$applet /usr/sbin/busybox 0777 0 0"
    done
    echo "slink /bin/jensen-dhcp jensen 0777 0 0"
    for name in passwd group ssh-key; do
        [ ! -f "$root/etc/$name" ] || echo "file /etc/$name $root/etc/$name 0644 0 0"
    done
    echo "file /etc/jensen-release $root/etc/jensen-release 0644 0 0"
    echo "$nodes"
} > "$build/initramfs.list"
(
    cd "$root"
    find . -mindepth 1 ! -path './lib*' | LC_ALL=C sort | while IFS= read -r path; do
        name=${path#.}
        if [ -L "$path" ]; then
            echo "slink $name $(readlink "$path") 0777 0 0"
        elif [ -d "$path" ]; then
            echo "dir $name 0755 0 0"
        else
            echo "file $name $root$name $(stat -c %a "$path") 0 0"
        fi
    done
    echo "$nodes"
) > "$build/rootfs-ram.list"
wc -l "$build/initramfs.list" "$build/rootfs-ram.list" | head -n 2

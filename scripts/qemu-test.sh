#!/bin/sh
# Runs the firmware in QEMU (MIPS Malta, 24Kc) and tests it from start to
# finish: AP, client and repeater modes on simulated 2.4 and 5 GHz radios,
# the mode switch, the button and the lights, the web interface and its name
# jensen.local, WPS, settings that survive reboots, upgrade with a good and a
# damaged image, and factory reset. Then the faults: damaged flash, a power cut
# during an upgrade, a firmware that keeps crashing, and the RAM image on a
# router with other firmware in its flash.
#
# The 4 MiB flash is the Malta board's CFI NOR flash, split into the Jensen
# partitions; the kernel checks and mounts the root file system from the image
# inside it, as on the device. Only the kernel differs (Malta instead of
# MT7620A). The test files are loaded into RAM above the kernel's memory and
# mapped with phram.
#
# There are seven independent chains of boots, each with its own flash. With two
# processors or more they run in parallel; a machine is idle more than half of
# the time. SCENARIOS replaces them with one chain, KEEP_GOING=1
# continues after a failure and TIMEOUT is the limit for each boot in seconds.
set -eu

repo=$(cd "$(dirname "$0")/.." && pwd)
build=${BUILD:-$repo/build}
kernel=$build/kernel-qemu/vmlinux
image=${IMAGE:-$build/jensen-al2400ac.bin}
work=$build/qemu-test

# NAME:MODE, in this order. The flash carries over from boot to boot.
normal="ap:ap client:client repeater:repeater ssh:ap upgrade:ap after-upgrade:ap after-reset:ap"
crashes="ap:ap rescue-button:ap rescue-dies:ap rescue-silent:ap crash:ap crash:ap crash:ap crash:ap rescue-crashes:ap after-crashes:ap"
damage="ap:ap rescue-rootfs:ap after-rescue:ap cut:ap rescue-cut:ap after-rescue:ap"
ram="ram:ap ram-install:ap after-install:ap restore:ap"
stock="stock-restore:ap stock-install:ap after-stock:ap"
# "switch" is no mode: the simulated switch decides, as on the device.
hardware="hardware:switch after-reset:ap"
shared="same-name:repeater"
wireless="wifi-setup:client rescue-wifi:client after-wifi:client"

rm -rf "$work"
mkdir -p "$work/testdisk"

# The license of the 5 GHz radio's firmware does not allow it in the kernel.
for kind in device ram; do
    perl -e '
        local $/;
        open(my $r, "<:raw", $ARGV[0]) or die; my $radio = <$r>;
        open(my $k, "<:raw", $ARGV[1]) or die; my $kernel = <$k>;
        for (my $at = 0; $at + 1024 <= length($radio); $at += 1024) {
            my $piece = substr($radio, $at, 1024);
            next if $piece =~ /^(.)\1*$/s;
            exit 1 if index($kernel, $piece) >= 0;
        }
    ' "$build/rootfs/lib/firmware/mediatek/mt7610e.bin" "$build/kernel-$kind/kernel.bin" ||
        { echo "TEST FAIL: the 5 GHz firmware is inside the kernel ($kind)"; exit 1; }
    echo "TEST PASS: the 5 GHz firmware is not inside the kernel ($kind)"
done

# Upgrade images: the same kernel and a root file system with a new version.
# The second one starts with other files, so that every block of it is new.
version=$(cat "$build/rootfs/etc/jensen-release")
upgrade_image() {
    cp -a "$build/rootfs" "$work/rootfs-$1"
    printf '%s-%s\n' "$version" "$1" > "$work/rootfs-$1/etc/jensen-release"
    printf '%s 100\n' "$2" > "$work/$1.sort"
    mksquashfs "$work/rootfs-$1" "$work/$1.sqfs" -comp xz -Xdict-size 100% -b 256K \
        -sort "$work/$1.sort" -all-root -noappend -no-xattrs -quiet
    "$build/host/jensen-mkimage" --kernel "$build/kernel-device/kernel.lzma" \
        --unpacked "$(wc -c < "$build/kernel-device/kernel.bin")" \
        --entry "$(cat "$build/kernel-device/entry")" --rootfs "$work/$1.sqfs" \
        -o "$work/testdisk/$1.bin" > /dev/null
}
upgrade_image upgrade usr/sbin/hostapd
upgrade_image other usr/sbin/wpa_supplicant
cp "$work/rootfs-upgrade/etc/jensen-release" "$work/testdisk/upgrade.version"
cp "$work/rootfs-other/etc/jensen-release" "$work/testdisk/other.version"

# Another firmware, as large as the stock one: our kernel without the record of
# a root file system, random data after it, and new sizes and checksum.
perl -e '
    my ($in, $size) = @ARGV;
    open(my $f, "<:raw", $in) or die; local $/; my $d = <$f>;
    open(my $r, "<:raw", "/dev/urandom") or die;
    read($r, my $fill, $size - length($d)); $d .= $fill;
    substr($d, 0x24fff0, 16) = "\xff" x 16;
    substr($d, 16, 4) = pack("V", $size - 20);
    substr($d, -2) = "\0\0";
    substr($d, -2) = pack("v", -unpack("%16v*", substr($d, 20)) & 0xffff);
    print $d;
' "$image" 3706882 > "$work/testdisk/foreign.bin"

# SSH client and its key in the format of Dropbear (test/qemu/lib.sh).
cp "$build/userspace/dbclient" "$build/userspace/jensen-tool" "$build/userspace/jensen-install" "$work/testdisk/"
cp "$build/jensen-al2400ac-ram.bin" "$work/testdisk/ram.bin"
perl -e 'print pack("N", 11), "ssh-ed25519", pack("N", 64), pack("H*", $ARGV[0])' \
    9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a > "$work/testdisk/id"

# Damaged image: one changed byte inside the root file system.
cp "$work/testdisk/upgrade.bin" "$work/testdisk/damaged.bin"
printf 'X' | dd of="$work/testdisk/damaged.bin" bs=1 seek=$((0x250000 + 4096)) conv=notrunc 2> /dev/null

cp "$repo"/test/qemu/*.sh "$work/testdisk/"

# Rescue mode has nothing but the jensen program, so the tests bring BusyBox
# along in an extra initramfs, and the Wi-Fi client for the phone. hostapd and
# the DHCP server are the ones inside the kernel. For the RAM image the extra
# file system is the whole system.
cpio=$build/kernel-qemu/usr/gen_init_cpio
grep -E "^(dir /(bin|usr|usr/sbin|usr/bin) |file /bin/busybox |file /usr/sbin/wpa_supplicant |slink /bin/[^ ]+ busybox )" "$build/rootfs-ram.list" > "$work/tools.list"
"$cpio" "$work/tools.list" > "$work/tools.cpio"
"$cpio" "$build/rootfs-ram.list" > "$work/ram.cpio"
mksquashfs "$work/testdisk" "$work/test.sqfs" -comp xz -all-root -noappend -no-xattrs -quiet

# The kernel uses the first 64 MiB and maps the test files in the 16 MiB
# above it. Its built-in command line (board/qemu-kernel.config) holds the
# flash partitions, the same as on the device, and the test settings.
if [ "$(wc -c < "$work/test.sqfs")" -gt $((16 << 20)) ]; then
    echo "test files are larger than 16 MiB" >&2
    exit 1
fi

# Settings as the stock firmware stores them, with a made-up network
# (src/stock.zig). The last byte makes the sum of the data zero.
stock_settings() {
    {
        printf 'DS03\372\177AirLink00AB12'
        head -c $((0x51b - 13)) /dev/zero
        printf '\002'
        head -c $((0x5c5 - 0x51c)) /dev/zero
        printf 'label-01'
        head -c $((0x7ffa - 0x5cd - 1)) /dev/zero
    } > "$dir/stock.tmp"
    cat "$dir/stock.tmp"
    sum=$(tail -c +7 "$dir/stock.tmp" | od -An -v -tu1 | awk '{ for (i = 1; i <= NF; i++) sum += $i } END { print (256 - sum % 256) % 256 }')
    printf "\\$(printf %o "$sum")"
}

# What the scenario needs besides the flash: kernel arguments and files.
prepare() {
    extra=
    initrd=
    throttle=
    case $1 in
    # Slow writes, as on the device, so that there is a middle to cut in.
    cut) throttle=,throttling.bps-write=${CUT_SPEED:-1000000} ;;
    rescue-button | rescue-dies | rescue-silent | rescue-wifi) extra="jensen.rescue=1"; initrd=$work/tools.cpio ;;
    rescue-rootfs)
        # One changed byte in the middle of the root file system.
        printf 'X' | dd of="$dir/flash.bin" bs=1 seek=$((0x2c0000 + 300000)) conv=notrunc 2> /dev/null
        initrd=$work/tools.cpio
        ;;
    rescue-*) initrd=$work/tools.cpio ;;
    ram)
        # Another firmware: every byte of the flash is in use.
        head -c $((4 << 20)) /dev/urandom > "$dir/flash.bin"
        cp "$dir/flash.bin" "$dir/flash-before.bin"
        extra="jensen.ram=1"
        initrd=$work/ram.cpio
        ;;
    stock-*)
        # A root shell on the stock firmware, which names the partitions so.
        cp "$dir/flash.bin" "$dir/flash-before.bin"
        extra="jensen.ram=1 mtdparts=1e000000.flash:192k(Bootloader)ro,64k(Config)ro,64k(Factory)ro,128k(Cimage)ro,1024k(Kernel),2624k(RootFS),3648k@0x70000(Kernel_RootFS)"
        initrd=$work/ram.cpio
        ;;
    ram-install) extra="jensen.ram=1"; initrd=$work/ram.cpio ;;
    esac
}

# Checks on the flash itself after the machine has stopped.
inspect() {
    case $1 in
    cut)
        if grep -a -q "upgrade written" "$log"; then
            echo "TEST FAIL: power cut: the upgrade was finished before the cut"
            return 1
        fi
        # The kernel and its header come last, so they are still the old ones.
        cmp -s -i $((0x70000)) -n $((0x250000 - 16)) "$dir/flash.bin" "$dir/flash-before.bin" &&
            echo "TEST PASS: power cut: the old kernel is intact" ||
            { echo "TEST FAIL: power cut: the kernel was changed"; return 1; }
        ;;
    ram)
        cmp "$dir/flash.bin" "$dir/flash-before.bin" && echo "TEST PASS: RAM: not a byte of the flash was changed" ||
            { echo "TEST FAIL: RAM: the flash was changed"; return 1; }
        ;;
    restore)
        size=$(wc -c < "$work/testdisk/foreign.bin")
        cmp -i "$((0x70000)):0" -n "$size" "$dir/flash.bin" "$work/testdisk/foreign.bin" &&
            cmp -n $((0x70000)) "$dir/flash.bin" "$dir/flash-before.bin" &&
            echo "TEST PASS: restore: the other firmware is in place, byte for byte" ||
            { echo "TEST FAIL: restore: the flash is not as expected"; return 1; }
        ;;
    stock-*)
        file=$work/testdisk/foreign.bin
        [ "$1" = stock-restore ] || file=$work/testdisk/upgrade.bin
        grep -a -q "install: written and verified" "$log" &&
            cmp -i "$((0x70000)):0" -n "$(wc -c < "$file")" "$dir/flash.bin" "$file" &&
            cmp -n $((0x70000)) "$dir/flash.bin" "$dir/flash-before.bin" &&
            echo "TEST PASS: installer: the image is in place, the rest untouched" ||
            { echo "TEST FAIL: installer: the flash is not as expected"; return 1; }
        ;;
    after-install)
        head -c $((0x70000)) "$dir/flash-before.bin" | cmp -n $((0x70000)) - "$dir/flash.bin" &&
            echo "TEST PASS: install: bootloader and calibration untouched" ||
            { echo "TEST FAIL: install: flash below 0x70000 was changed"; return 1; }
        ;;
    esac
}

run_qemu() {
    rm -f "$dir/qemu.pid"
    set --
    if [ -n "$initrd" ]; then
        # QEMU's own -initrd puts the file above the kernel's 64 MiB.
        extra="$extra rd_start=0x83000000 rd_size=$(wc -c < "$initrd")"
        set -- -device "loader,file=$initrd,addr=0x3000000,force-raw=on"
    fi
    timeout "${TIMEOUT:-1200}" qemu-system-mipsel -M malta -cpu 24Kc -m 80 \
        -nographic -vga none -no-reboot -kernel "$kernel" \
        -append "jensen.mode=$mode jensen.test=$scenario${extra:+ $extra}" "$@" \
        -drive "file=$dir/flash.bin,if=pflash,format=raw$throttle" \
        -device loader,file="$work/test.sqfs",addr=0x4000000,force-raw=on \
        -pidfile "$dir/qemu.pid" -nic none < /dev/null > "$log" 2>&1
}

# Stops the machine when the first block of the root file system has changed.
cut_power() {
    cp "$dir/flash.bin" "$dir/flash-before.bin"
    limit=$(($(date +%s) + ${TIMEOUT:-1200}))
    while cmp -s -i $((0x2c0000)) -n 65536 "$dir/flash.bin" "$dir/flash-before.bin" && [ "$(date +%s)" -lt "$limit" ]; do
        sleep 0.1
    done
    sleep 0.5
    kill -KILL "$(cat "$dir/qemu.pid")" || true
}

# run_chain NAME SCENARIOS: boots them one after the other.
run_chain() {
    chain=$1
    scenarios=$2
    dir=$work/$chain
    mkdir "$dir"
    # Erased flash (0xff) with the image at 0x70000, like a new installation.
    head -c $((4 << 20)) /dev/zero | tr '\000' '\377' > "$dir/flash.bin"
    dd if="$image" of="$dir/flash.bin" bs=64k seek=7 conv=notrunc 2> /dev/null
    if [ "$chain" = damage ]; then
        # The stock web upgrade may lose the last block of the image.
        last=$((7 + $(wc -c < "$image") / 65536 - 1))
        dd if=/dev/urandom of="$dir/flash.bin" bs=64k count=1 seek="$last" conv=notrunc 2> /dev/null
    fi
    if [ "$chain" = wireless ]; then
        stock_settings > "$dir/stock.bin"
        dd if="$dir/stock.bin" of="$dir/flash.bin" bs=64k seek=6 conv=notrunc 2> /dev/null
    fi
    total_failed=0
    number=0
    for entry in $scenarios; do
        scenario=${entry%%:*}
        mode=${entry#*:}
        number=$((number + 1))
        log=$dir/$(printf '%02d' "$number")-$scenario.log
        echo "== $chain: $scenario (mode $mode)"
        started=$(date +%s)
        prepare "$scenario"
        if [ "$scenario" = cut ]; then
            run_qemu &
            machine=$!
            cut_power
            wait "$machine" || true
        else
            run_qemu || true
        fi
        grep -a -E "TEST (PASS|FAIL|INFO)|^    \| |TESTS DONE" "$log" || true
        echo "   ($(($(date +%s) - started)) s, log: $log)"
        if ! inspect "$scenario" || ! grep -a -q "TESTS DONE: [0-9]* passed, 0 failed" "$log"; then
            total_failed=$((total_failed + 1))
            echo "   scenario $scenario FAILED"
            tail -n 40 "$log" | sed 's/^/   > /'
            [ -n "${KEEP_GOING:-}" ] || break
        fi
    done
    echo "$total_failed" > "$dir/failed"
}

if [ -n "${SCENARIOS:-}" ]; then
    run_chain chosen "$SCENARIOS" > "$work/1.out" 2>&1
else
    run_chain normal "$normal" > "$work/1.out" 2>&1 &
    [ "$(nproc)" -ge 2 ] || wait
    run_chain ram "$ram" > "$work/2.out" 2>&1 &
    [ "$(nproc)" -ge 2 ] || wait
    run_chain crashes "$crashes" > "$work/3.out" 2>&1 &
    [ "$(nproc)" -ge 2 ] || wait
    run_chain damage "$damage" > "$work/4.out" 2>&1 &
    [ "$(nproc)" -ge 2 ] || wait
    run_chain wireless "$wireless" > "$work/5.out" 2>&1 &
    [ "$(nproc)" -ge 2 ] || wait
    run_chain stock "$stock" > "$work/6.out" 2>&1 &
    [ "$(nproc)" -ge 2 ] || wait
    run_chain hardware "$hardware" > "$work/7.out" 2>&1 &
    [ "$(nproc)" -ge 2 ] || wait
    run_chain shared "$shared" > "$work/8.out" 2>&1 &
    wait
fi
cat "$work"/?.out

# A line can follow a log message without a line break.
passed=$(cat "$work"/?.out | grep -a -c "TEST PASS: ")
total_failed=$(cat "$work"/*/failed | awk '{ sum += $1 } END { print sum + 0 }')
echo "$passed checks passed."
if [ "$total_failed" -eq 0 ]; then
    echo "All QEMU scenarios passed."
else
    echo "$total_failed scenario(s) failed."
    exit 1
fi

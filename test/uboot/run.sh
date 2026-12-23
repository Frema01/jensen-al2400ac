#!/bin/sh
# Runs the images through the stock bootloader's own code (emulate.c): the
# recovery that starts with the button, its checks, and the start from flash.
#
#   test/uboot/run.sh UBOOT FLASH
#
# UBOOT is the first 0x30000 bytes of the router's flash (mtd0) and FLASH all
# 4 MiB, from your own backup. Neither is part of this project, and nothing is
# written to them. Tests $BUILD/jensen-al2400ac.bin, and
# $BUILD/jensen-al2400ac-ram.bin if it exists. The cases run in parallel.
set -eu

repo=$(cd "$(dirname "$0")/../.." && pwd)
build=${BUILD:-$repo/build}
uboot=$1
stock=$2
image=${IMAGE:-$build/jensen-al2400ac.bin}
ram_image=${RAM_IMAGE:-$build/jensen-al2400ac-ram.bin}
work=$build/uboot-test
failed=0

rm -rf "$work"
mkdir -p "$work"
${HOSTCC:-cc} -O2 -Wall -o "$work/emulate" "$repo/test/uboot/emulate.c"

# same A OFFSET B OFFSET LENGTH
same() { cmp -s -i "$2:$4" -n "$5" "$1" "$3"; }

# overlay FILE IMAGE BLOCK: writes IMAGE over FILE at a 64 KiB block.
overlay() { dd if="$2" of="$1" bs=65536 seek="$3" conv=notrunc 2> /dev/null; }

# unpack IMAGE KERNEL: what must end up at 0x80000000.
unpack() {
    packed=$(od -An -tu4 -j32 -N4 --endian=big "$1" | tr -d ' ')
    tail -c +85 "$1" | head -c "$packed" | xz --format=lzma -dc > "$2"
}

size=$(wc -c < "$image")
stock_size=$(($(od -An -tu4 -j$((0x70010)) -N4 --endian=little "$stock") + 20))

# The flash after an installation, and after a power cut at the worst moment:
# the block with the kernel header is erased.
cp "$stock" "$work/new.flash"
overlay "$work/new.flash" "$image" 7
cp "$work/new.flash" "$work/cut.flash"
head -c 65536 /dev/zero | tr '\000' '\377' > "$work/erased"
overlay "$work/cut.flash" "$work/erased" 7
# One changed byte in the file.
cp "$image" "$work/damaged.bin"
printf 'X' | dd of="$work/damaged.bin" bs=1 seek=$((size / 2)) conv=notrunc 2> /dev/null
# The stock image, cut out of the backup.
tail -c +$((0x70000 + 1)) "$stock" | head -c "$stock_size" > "$work/stock.bin"
unpack "$image" "$work/kernel"
[ ! -f "$ram_image" ] || unpack "$ram_image" "$work/ram-kernel"

# boot CASE FLASH [IMAGE [OPTION]]
boot() {
    dir=$work/$1
    flash=$2
    shift 2
    mkdir "$dir"
    timeout 300 "$work/emulate" "$uboot" "$flash" "$dir/flash" "$dir/ram" "$@" > "$dir/log" 2>&1 &
}

boot stock "$stock"
boot install "$stock" "$image"
boot start "$work/new.flash"
boot damaged "$stock" "$work/damaged.bin"
boot stopped "$stock" "$image" stop
boot lossy "$stock" "$image" drop
boot options "$stock" "$image" options
boot back "$work/new.flash" "$work/stock.bin"
boot cut "$work/cut.flash"
boot repair "$work/cut.flash" "$image"
[ ! -f "$ram_image" ] || boot ram "$stock" "$ram_image"
wait

# check NAME COMMAND...
check() {
    name=$1
    shift
    if "$@"; then
        echo "TEST PASS: $name"
    else
        echo "TEST FAIL: $name"
        failed=$((failed + 1))
    fi
}
started() { grep -a -q "^RESULT kernel started flash_writes=$2 " "$work/$1/log"; }
refused() { grep -a -q "$2" "$work/$1/log" && ! grep -a -q "^RESULT kernel started" "$work/$1/log"; }
unchanged() { cmp -s "$work/$1/flash" "$2"; }
kernel_ok() { same "$work/$1/ram" 0 "$2" 0 "$(wc -c < "$2")"; }

check "stock firmware starts in the emulator" started stock 0
check "button recovery installs the firmware and starts it" started install 1
check "recovery wrote the image as it is" same "$work/install/flash" $((0x70000)) "$image" 0 "$size"
check "recovery left the bootloader and calibration alone" same "$work/install/flash" 0 "$stock" 0 $((0x70000))
check "kernel unpacked without errors" kernel_ok install "$work/kernel"
check "firmware starts from flash" started start 0
check "kernel from flash unpacked without errors" kernel_ok start "$work/kernel"
check "damaged file is refused" refused damaged "Check sume err"
check "damaged file: flash not changed" unchanged damaged "$stock"
check "stopped transfer: flash not changed" unchanged stopped "$stock"
check "transfer with lost packets works" started lossy 1
check "transfer with TFTP options works" started options 1
check "recovery goes back to the stock firmware" started back 1
check "stock firmware is complete again" same "$work/back/flash" 0 "$stock" 0 $((0x70000 + stock_size))
check "half-written kernel is not started" refused cut "Bad Magic Number"
check "recovery repairs a half-written kernel" started repair 1
if [ -f "$ram_image" ]; then
    check "RAM image starts" started ram 0
    check "RAM image unpacked without errors" kernel_ok ram "$work/ram-kernel"
    check "RAM image: not a byte of the flash was changed" unchanged ram "$stock"
fi

if [ "$failed" -eq 0 ]; then
    # Pieces of the backup do not stay behind.
    rm -rf "$work"
    echo "All bootloader tests passed."
else
    echo "$failed test(s) failed, see $work/*/log"
    exit 1
fi

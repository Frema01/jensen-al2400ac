# Jensen AL2400AC firmware.
#
#   make            kernel, user space, root file system and image
#   make ram        the same system as a RAM image for a first try
#   make test       unit tests (host)
#   make qemu-test  the whole firmware in QEMU: all modes, upgrade, rescue
#   make uboot-test the images in the stock bootloader's own code; needs a
#                   flash backup: UBOOT=mtd0.bin FLASH=flash.bin
#   make source     everything the firmware is built from, in one file
#
#   make SSH_KEY=~/.ssh/id_ed25519.pub
#                   builds in a public key that may log in with SSH
#
# Sources for Linux, OpenWrt ramips, BusyBox, Dropbear, hostapd, wpa_supplicant and
# libnl-tiny are expected in $(UPSTREAM); see DEVELOPERS.md.

ZIG ?= zig
UPSTREAM ?= $(CURDIR)/../upstream
BUILD ?= $(CURDIR)/build
SSH_KEY ?=
export ZIG UPSTREAM BUILD SSH_KEY

.PHONY: all kernel-device kernel-ram kernel-qemu userspace rootfs image ram test qemu-test uboot-test source clean

all: image

$(BUILD)/linux/.prepared: scripts/prepare-kernel.sh $(wildcard board/patches/*.patch)
	sh scripts/prepare-kernel.sh
	touch $@

userspace:
	sh scripts/build-userspace.sh

rootfs: userspace
	sh scripts/build-rootfs.sh

# The first stage of the start-up is inside the kernel, so the root file
# system comes before the kernels.
kernel-device: $(BUILD)/linux/.prepared rootfs
	sh scripts/build-kernel.sh device

kernel-ram: $(BUILD)/linux/.prepared rootfs
	sh scripts/build-kernel.sh ram

kernel-qemu: $(BUILD)/linux/.prepared rootfs
	sh scripts/build-kernel.sh qemu

image: kernel-device rootfs
	sh scripts/build-image.sh

ram: kernel-ram rootfs
	sh scripts/build-image.sh ram

test:
	$(ZIG) test src/main.zig

qemu-test: image kernel-qemu
	sh scripts/qemu-test.sh

uboot-test:
	sh test/uboot/run.sh "$(UBOOT)" "$(FLASH)"

source:
	sh scripts/source-package.sh

clean:
	rm -rf $(BUILD) .zig-cache

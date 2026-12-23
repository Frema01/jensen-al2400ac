//! Firmware image format for the Jensen AL2400AC.
//!
//! The stock bootloader and web upgrade expect an Edimax "CSYS" image at
//! flash offset 0x70000:
//!
//!   0x00  CSYS header (20 bytes, little endian): "CSYS", load start,
//!         flash offset, model "RN67", size of everything after the header
//!   0x14  uImage header (64 bytes, big endian) and LZMA kernel
//!   ....  0xff padding up to rootfs_offset (own images only)
//!   0x24fff0  record of the root file system: "JRFS", size, CRC-32
//!   0x250000  SquashFS root file system (flash 0x2c0000)
//!   ....  0xff padding, at least one whole flash block
//!   end   16-bit checksum: the little-endian 16-bit words after the CSYS
//!         header, checksum included, sum to zero.
//!
//! The layout was checked against a backup of the stock flash, and the
//! checks were read from the stock bootloader and web server.
//!
//! The padding at the end is there for the stock web upgrade. It writes
//! through the kernel's block cache while its own root file system is being
//! overwritten, so its reboot may fail and the last block may never reach the
//! flash. With this layout that block holds nothing the system needs.
//!
//! A RAM image has the signature "ANFG" and no root file system of its own:
//! the bootloader starts it straight from RAM and does not write the flash.

const std = @import("std");

pub const flash_offset: u32 = 0x70000;
pub const block_size: u32 = 0x10000;
pub const rootfs_offset: u32 = 0x250000;
/// Largest own image. Ends at 0x3e0000, below the configuration slots.
pub const max_size: u32 = 0x370000;
/// Largest image of any kind (the stock image reaches 0x3f9002).
pub const max_foreign_size: u32 = 0x390000;
pub const model = "RN67";
/// Model of RAM images. The bootloader ignores it, but the stock web upgrade
/// refuses it, so a RAM image cannot be installed by mistake.
pub const ram_model = "RAM0";
pub const csys_start: u32 = 0x01100000;
pub const csys_len = 20;
pub const uimage_len = 64;
pub const uimage_magic: u32 = 0x27051956;
pub const squashfs_magic = "hsqs";
pub const record_magic = "JRFS";
pub const record_len = 16;
pub const record_offset = rootfs_offset - record_len;

/// The bootloader unpacks the kernel to 0x80000000. The packed kernel is at
/// 0x80c00000 when it starts from flash and 0x80a00000 when it starts from RAM.
pub const max_unpacked_flash: u32 = 0xc00000;
pub const max_unpacked_ram: u32 = 0xa00000;

pub const Kind = enum { own, foreign };

pub const Info = struct {
    kind: Kind,
    size: usize,
    kernel_size: u32,
    name: [32]u8,
};

pub const Error = error{
    TooShort,
    TooLarge,
    BadSignature,
    BadModel,
    BadFlashOffset,
    BadSize,
    BadChecksum,
    BadKernelHeader,
    BadKernelData,
    NotMipsLinuxKernel,
    KernelSizeUnknown,
    KernelTooLarge,
    BadRootfs,
};

/// Sum of little-endian 16-bit words, wrapping. `data.len` must be even.
pub fn wordSum(data: []const u8) u16 {
    var sum: u16 = 0;
    var i: usize = 0;
    while (i + 1 < data.len) : (i += 2) {
        sum +%= std.mem.readInt(u16, data[i..][0..2], .little);
    }
    return sum;
}

pub fn crc32(data: []const u8) u32 {
    return std.hash.Crc32.hash(data);
}

pub const Record = struct { size: u32, crc: u32 };

/// Reads the record in front of the root file system.
pub fn parseRecord(bytes: *const [record_len]u8) ?Record {
    if (!std.mem.eql(u8, bytes[0..4], record_magic)) return null;
    const size = std.mem.readInt(u32, bytes[4..8], .little);
    if (size == 0 or size > max_size - rootfs_offset) return null;
    return .{ .size = size, .crc = std.mem.readInt(u32, bytes[8..12], .little) };
}

pub const BuildOptions = struct {
    /// LZMA kernel ("lzma alone" format) with the device tree appended.
    kernel: []const u8,
    /// Size of the unpacked kernel.
    unpacked: u32,
    /// Root file system, or null for a RAM image.
    rootfs: ?[]const u8,
    load: u32 = 0x80000000,
    entry: u32,
    time: u32 = 0,
    name: []const u8 = "Jensen AL2400AC",
};

fn alignUp(value: usize) usize {
    return std.mem.alignForward(usize, value, block_size);
}

/// Builds an own image. The caller owns the returned slice.
pub fn build(allocator: std.mem.Allocator, options: BuildOptions) ![]u8 {
    const kernel_end = csys_len + uimage_len + options.kernel.len;
    if (options.kernel.len < 13) return error.BadKernelData;
    var total: usize = undefined;
    if (options.rootfs) |rootfs| {
        if (options.unpacked > max_unpacked_flash) return error.KernelTooLarge;
        if (kernel_end > record_offset) return error.KernelTooLarge;
        total = alignUp(rootfs_offset + rootfs.len) + block_size;
        if (total > max_size) return error.TooLarge;
    } else {
        if (options.unpacked > max_unpacked_ram) return error.KernelTooLarge;
        total = std.mem.alignForward(usize, kernel_end, 2) + 2;
        if (total > max_foreign_size) return error.TooLarge;
    }

    const image = try allocator.alloc(u8, total);
    @memset(image, 0xff);

    // CSYS header
    @memcpy(image[0..4], if (options.rootfs == null) "ANFG" else "CSYS");
    std.mem.writeInt(u32, image[4..8], csys_start, .little);
    std.mem.writeInt(u32, image[8..12], flash_offset, .little);
    @memcpy(image[12..16], if (options.rootfs == null) ram_model else model);
    std.mem.writeInt(u32, image[16..20], @intCast(total - csys_len), .little);

    // The kernel. xz writes "unknown" as the size in the LZMA header, which
    // the bootloader cannot unpack ("LZMA ERROR 1"), so the size is filled in.
    const kernel = image[csys_len + uimage_len ..][0..options.kernel.len];
    @memcpy(kernel, options.kernel);
    std.mem.writeInt(u64, kernel[5..13], options.unpacked, .little);

    // uImage header
    const header = image[csys_len..][0..uimage_len];
    @memset(header, 0);
    std.mem.writeInt(u32, header[0..4], uimage_magic, .big);
    std.mem.writeInt(u32, header[8..12], options.time, .big);
    std.mem.writeInt(u32, header[12..16], @intCast(kernel.len), .big);
    std.mem.writeInt(u32, header[16..20], options.load, .big);
    std.mem.writeInt(u32, header[20..24], options.entry, .big);
    std.mem.writeInt(u32, header[24..28], crc32(kernel), .big);
    header[28] = 5; // Linux
    header[29] = 5; // MIPS
    header[30] = 2; // kernel
    header[31] = 3; // LZMA
    const name_len = @min(options.name.len, 31);
    @memcpy(header[32..][0..name_len], options.name[0..name_len]);
    std.mem.writeInt(u32, header[4..8], crc32(header), .big);

    // Root file system and its record
    if (options.rootfs) |rootfs| {
        @memcpy(image[rootfs_offset..][0..rootfs.len], rootfs);
        const record = image[record_offset..][0..record_len];
        @memcpy(record[0..4], record_magic);
        std.mem.writeInt(u32, record[4..8], @intCast(rootfs.len), .little);
        std.mem.writeInt(u32, record[8..12], crc32(rootfs), .little);
    }

    const sum = wordSum(image[csys_len .. total - 2]);
    std.mem.writeInt(u16, image[total - 2 ..][0..2], 0 -% sum, .little);
    return image;
}

/// Checks an image before it is written to flash. Own images must also hold
/// a complete root file system at `rootfs_offset`; other valid CSYS images
/// (such as the stock firmware) are reported as `.foreign`.
pub fn validate(image: []const u8) Error!Info {
    if (image.len < csys_len + uimage_len + 16) return error.TooShort;
    if (image.len > max_foreign_size) return error.TooLarge;
    if (!std.mem.eql(u8, image[0..4], "CSYS")) return error.BadSignature;
    if (!std.mem.eql(u8, image[12..16], model)) return error.BadModel;
    if (std.mem.readInt(u32, image[8..12], .little) != flash_offset) return error.BadFlashOffset;
    const size = std.mem.readInt(u32, image[16..20], .little);
    if (size != image.len - csys_len or size % 2 != 0) return error.BadSize;
    if (wordSum(image[csys_len..]) != 0) return error.BadChecksum;

    const header = image[csys_len..][0..uimage_len];
    if (std.mem.readInt(u32, header[0..4], .big) != uimage_magic) return error.BadKernelHeader;
    var copy: [uimage_len]u8 = header.*;
    @memset(copy[4..8], 0);
    if (crc32(&copy) != std.mem.readInt(u32, header[4..8], .big)) return error.BadKernelHeader;
    if (header[28] != 5 or header[29] != 5 or header[30] != 2 or header[31] != 3) return error.NotMipsLinuxKernel;
    const kernel_size = std.mem.readInt(u32, header[12..16], .big);
    const data_start = csys_len + uimage_len;
    if (kernel_size < 13 or kernel_size > image.len - data_start - 2) return error.BadKernelData;
    const kernel = image[data_start..][0..kernel_size];
    if (crc32(kernel) != std.mem.readInt(u32, header[24..28], .big)) return error.BadKernelData;
    // The bootloader needs the unpacked size in the LZMA header.
    const unpacked = std.mem.readInt(u64, kernel[5..13], .little);
    if (unpacked == std.math.maxInt(u64)) return error.KernelSizeUnknown;
    if (unpacked == 0 or unpacked > max_unpacked_flash) return error.KernelTooLarge;

    var info: Info = .{ .kind = .foreign, .size = image.len, .kernel_size = kernel_size, .name = header[32..64].* };
    if (data_start + kernel_size > record_offset or image.len <= rootfs_offset) return info;
    const bytes = image[record_offset..][0..record_len];
    if (!std.mem.eql(u8, bytes[0..4], record_magic)) return info;
    if (image.len > max_size) return error.TooLarge;
    const record = parseRecord(bytes) orelse return error.BadRootfs;
    if (rootfs_offset + record.size > image.len - 2) return error.BadRootfs;
    const rootfs = image[rootfs_offset..][0..record.size];
    if (!std.mem.startsWith(u8, rootfs, squashfs_magic) or crc32(rootfs) != record.crc) return error.BadRootfs;
    info.kind = .own;
    return info;
}

/// Corrects the 16-bit checksum of a changed test image.
fn fixChecksum(image: []u8) void {
    const sum = wordSum(image[csys_len .. image.len - 2]);
    std.mem.writeInt(u16, image[image.len - 2 ..][0..2], 0 -% sum, .little);
}

const test_kernel = "\x5d\x00\x00\x10\x00\xff\xff\xff\xff\xff\xff\xff\xffkernel data";

test "build and validate" {
    const allocator = std.testing.allocator;
    var rootfs: [4096]u8 = @splat(0x5a);
    @memcpy(rootfs[0..4], squashfs_magic);
    const image = try build(allocator, .{ .kernel = test_kernel, .unpacked = 5000, .rootfs = &rootfs, .entry = 0x80001000 });
    defer allocator.free(image);
    const info = try validate(image);
    try std.testing.expectEqual(Kind.own, info.kind);
    try std.testing.expectEqual(@as(u32, test_kernel.len), info.kernel_size);
    // The last block is only padding and the checksum.
    try std.testing.expect(std.mem.allEqual(u8, image[image.len - block_size .. image.len - 2], 0xff));

    // The bootloader needs the unpacked size of the kernel.
    try std.testing.expectEqual(@as(u64, 5000), std.mem.readInt(u64, image[csys_len + uimage_len + 5 ..][0..8], .little));

    image[rootfs_offset + 100] ^= 1;
    try std.testing.expectError(error.BadChecksum, validate(image));
    fixChecksum(image);
    try std.testing.expectError(error.BadRootfs, validate(image));
}

test "RAM image is never accepted for flash" {
    const allocator = std.testing.allocator;
    const image = try build(allocator, .{ .kernel = test_kernel, .unpacked = 5000, .rootfs = null, .entry = 0x80001000 });
    defer allocator.free(image);
    try std.testing.expectEqual(@as(u16, 0), wordSum(image[csys_len..]));
    try std.testing.expectError(error.BadSignature, validate(image));
    @memcpy(image[0..4], "CSYS");
    try std.testing.expectError(error.BadModel, validate(image));
}

test "kernel that is too large for the bootloader" {
    const allocator = std.testing.allocator;
    try std.testing.expectError(error.KernelTooLarge, build(allocator, .{ .kernel = test_kernel, .unpacked = max_unpacked_ram + 1, .rootfs = null, .entry = 0 }));
    try std.testing.expectError(error.KernelTooLarge, build(allocator, .{ .kernel = test_kernel, .unpacked = max_unpacked_flash + 1, .rootfs = "hsqs", .entry = 0 }));
}

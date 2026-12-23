/*
 * Runs the vendor U-Boot of the AL2400AC on a small MIPS32 interpreter, to
 * check without hardware what it does with an image: the recovery that
 * starts when the reset button is held at power-on (a TFTP server on
 * 192.168.1.6), the checks before it writes the flash, and the boot itself.
 *
 *   cc -O2 -o emulate emulate.c
 *   emulate UBOOT FLASH OUT-FLASH OUT-RAM [IMAGE [OPTION...]]
 *
 * UBOOT is the first 0x30000 bytes of a flash backup and FLASH the whole
 * 4 MiB. With IMAGE the button is held and the image is sent over TFTP;
 * otherwise the board boots from flash. Options: "options" sends TFTP
 * options like curl does, "drop" loses some packets, "stop" ends the transfer
 * halfway. The bootloader is not part of this project; the addresses below
 * belong to the build "U-Boot 1.1.3 (Jun  6 2014 - 10:35:55)".
 *
 * Only the CPU, the flash and the Ethernet frames are modelled. Clock, DRAM
 * and Ethernet set-up are skipped, so this does not test those.
 */
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef uint32_t u32;
typedef int32_t s32;
typedef uint8_t u8;

enum {
    F_PRINTF = 0xbc00d80c, F_PUTS = 0xbc00d7cc, F_PUTC = 0xbc00d784, F_TSTC = 0xbc00d744,
    F_CTRLC = 0xbc00d8b0, F_GETENV = 0xbc00cf4c, F_SETENV = 0xbc00ce84, F_MALLOC = 0xbc00e1ac,
    F_FREE = 0xbc00df38, F_UDELAY = 0xbc003210, F_TIMER = 0xbc0031cc, F_READ = 0xbc008ae0,
    F_WRITE = 0xbc008fa0, F_RESET = 0xbc014b00, F_ETHINIT = 0xbc005b24, F_ETHHALT = 0xbc005bd4,
    F_ETHSEND = 0xbc005c2c, F_ETHRX = 0xbc005c64, F_ETHSETUP = 0xbc0058ac, F_NETRECEIVE = 0xbc003ad0, F_PACKET = 0xbc005d68,
    COUNTDOWN = 0xbc002278, GP = 0xbc0195b0, LOAD_ADDR = 0xbc018b20,
};

#define RAM_SIZE (32u << 20)
#define ROM_SIZE (4u << 20)
static u8 *ram, *rom, *flash, *image;
static u32 image_size, r[32], hi, lo, pc, npc;
static unsigned long long count;
static int button, opt_options, opt_drop, opt_stop, delays_after_error, saw_error, flash_writes;
static const char *out_flash, *out_ram;

static void save(const char *name, const u8 *data, u32 size) {
    FILE *f = fopen(name, "wb");
    if (!f || fwrite(data, 1, size, f) != size) { perror(name); exit(2); }
    fclose(f);
}
static u8 *load(const char *name, u32 *size) {
    FILE *f = fopen(name, "rb");
    if (!f) { perror(name); exit(2); }
    fseek(f, 0, SEEK_END); long n = ftell(f); rewind(f);
    u8 *data = calloc(1, n + 4);
    if (fread(data, 1, n, f) != (size_t)n) { perror(name); exit(2); }
    fclose(f); *size = n;
    return data;
}
static void finish(const char *why) {
    save(out_flash, flash, ROM_SIZE);
    save(out_ram, ram, RAM_SIZE);
    printf("\nRESULT %s flash_writes=%d instructions=%llu\n", why, flash_writes, count);
    exit(0);
}
static u8 *mem(u32 a, u32 n) {
    u32 p = a & 0x1fffffff;
    /* Low addresses are unmapped physical memory while Status.ERL is set. */
    if ((a >= 0x20000000 && a < 0x80000000) || a >= 0xc0000000 || a < 0x1000) goto bad;
    if (p + n <= RAM_SIZE) return ram + p;
    if (p >= 0x1c000000 && p + n <= 0x1c000000 + ROM_SIZE) return rom + (p - 0x1c000000);
bad:
    printf("\nbad address %08x at pc %08x\n", a, pc);
    finish("crash");
    return 0;
}
static int is_io(u32 a) { u32 p = a & 0x1fffffff; return a >= 0xa0000000 && p >= 0x10000000 && p < 0x11000000; }
static u32 io_read(u32 a) {
    /* GPIO 24..39: bit 1 is the reset button, active low. */
    if ((a & 0x1fffffff) == 0x10000648) return button ? 0 : 2;
    return 0;
}
static u32 rd32(u32 a) { u32 v; if (is_io(a)) return io_read(a); memcpy(&v, mem(a, 4), 4); return v; }
static void wr32(u32 a, u32 v) { if (!is_io(a)) memcpy(mem(a, 4), &v, 4); }
static const char *str(u32 a) { return a ? (const char *)mem(a, 1) : "(null)"; }

/* --- environment and heap --- */
static struct { char name[32], value[160]; } env[64];
static u32 heap = 0x81800000;
static u32 alloc(u32 n) { u32 a = heap; heap += (n + 15) & ~15u; return a; }
static void set_env(const char *name, const char *value) {
    int i = 0;
    while (env[i].name[0] && strcmp(env[i].name, name)) i++;
    snprintf(env[i].name, 32, "%s", name);
    snprintf(env[i].value, 160, "%s", value);
}
static u32 get_env(const char *name) {
    for (int i = 0; env[i].name[0]; i++)
        if (!strcmp(env[i].name, name)) {
            u32 a = alloc(160);
            strcpy((char *)mem(a, 160), env[i].value);
            return a;
        }
    return 0;
}

static void print(void) {
    const char *f = str(r[4]);
    int arg = 1;
    char spec[32], text[600];
    for (; *f; f++) {
        if (*f != '%') { if (*f != '\r' && *f != '\b') putchar(*f); continue; }
        if (f[1] == '%') { putchar('%'); f++; continue; }
        int n = 0;
        spec[n++] = *f++;
        while (*f && strchr("0123456789.-*l", *f)) { if (*f != 'l' && n < 20) spec[n++] = *f; f++; }
        spec[n] = 0;
        u32 v = arg < 4 ? r[4 + arg] : rd32(r[29] + 4 * arg);
        if (strchr(spec, '*')) {
            arg++;
            const char *s = str(arg < 4 ? r[4 + arg] : rd32(r[29] + 4 * arg));
            arg++;
            printf("%.*s", (int)(v > 64 ? 64 : v), s);
            continue;
        }
        arg++;
        spec[n++] = *f; spec[n] = 0;
        if (*f == 's') snprintf(text, sizeof text, spec, str(v)); else snprintf(text, sizeof text, spec, v);
        fputs(text, stdout);
    }
}

/* --- the PC at the other end of the cable, 192.168.1.10 --- */
static const u8 pc_mac[6] = {2, 0, 0, 0, 0, 10}, pc_ip[4] = {192, 168, 1, 10}, dut_ip[4] = {192, 168, 1, 6};
static u8 dut_mac[6], queue[8][1600];
static int queue_len[8], queued, sent_blocks, acked = -1, idle, dropped;
static u32 server_port;

static void enqueue(const u8 *p, int n) {
    if (queued == 8) return;
    memcpy(queue[queued], p, n);
    queue_len[queued++] = n < 60 ? 60 : n;
}
static void send_arp(int op, const u8 *target_mac) {
    u8 p[60] = {0};
    memcpy(p, op == 1 ? (const u8 *)"\xff\xff\xff\xff\xff\xff" : target_mac, 6);
    memcpy(p + 6, pc_mac, 6);
    memcpy(p + 12, "\x08\x06\0\1\x08\0\6\4\0", 9); p[21] = op;
    memcpy(p + 22, pc_mac, 6); memcpy(p + 28, pc_ip, 4);
    if (op == 2) memcpy(p + 32, target_mac, 6);
    memcpy(p + 38, dut_ip, 4);
    enqueue(p, 60);
}
static void send_udp(int port, const u8 *data, int n) {
    u8 p[1600] = {0};
    memcpy(p, dut_mac, 6); memcpy(p + 6, pc_mac, 6); p[12] = 8;
    u8 *ip = p + 14;
    ip[0] = 0x45; ip[2] = (n + 28) >> 8; ip[3] = n + 28; ip[8] = 64; ip[9] = 17;
    memcpy(ip + 12, pc_ip, 4); memcpy(ip + 16, dut_ip, 4);
    u32 sum = 0;
    for (int i = 0; i < 20; i += 2) sum += ip[i] << 8 | ip[i + 1];
    while (sum >> 16) sum = (sum & 0xffff) + (sum >> 16);
    ip[10] = ~sum >> 8; ip[11] = ~sum;
    ip[20] = 40000 >> 8; ip[21] = 40000 & 255; ip[22] = port >> 8; ip[23] = port;
    ip[24] = (n + 8) >> 8; ip[25] = n + 8;
    memcpy(ip + 28, data, n);
    enqueue(p, n + 42);
}
static void send_wrq(void) {
    static const char plain[] = "\0\2firmware.bin\0octet";
    static const char options[] = "\0\2firmware.bin\0octet\0tsize\0" "2768898\0blksize\0" "512\0timeout\0" "6";
    if (opt_options) send_udp(69, (const u8 *)options, sizeof options);
    else send_udp(69, (const u8 *)plain, sizeof plain);
}
static void send_block(int block) {
    u8 p[516] = {0, 3, block >> 8, block};
    u32 at = (block - 1) * 512, n = at >= image_size ? 0 : image_size - at > 512 ? 512 : image_size - at;
    memcpy(p + 4, image + at, n);
    sent_blocks = block;
    if (opt_drop && block % 500 == 7 && dropped != block) { dropped = block; return; }
    send_udp(server_port ? server_port : 69, p, n + 4);
}
static void from_dut(const u8 *p, u32 n) {
    if (n < 42) return;
    if (p[12] == 8 && p[13] == 6) {
        if (p[21] == 2 && !memcmp(p + 28, dut_ip, 4)) {
            memcpy(dut_mac, p + 22, 6);
            printf("[pc] ARP reply from 192.168.1.6 (%02x:%02x:%02x:%02x:%02x:%02x)\n",
                dut_mac[0], dut_mac[1], dut_mac[2], dut_mac[3], dut_mac[4], dut_mac[5]);
            send_wrq();
        } else if (p[21] == 1 && !memcmp(p + 38, pc_ip, 4)) send_arp(2, p + 22);
        return;
    }
    if (p[12] == 8 && p[13] == 0 && p[23] == 17) {
        const u8 *u = p + 34, *t = u + 8;
        int op = t[0] << 8 | t[1], block = t[2] << 8 | t[3];
        server_port = u[0] << 8 | u[1];
        idle = 0;
        if (op == 6) { printf("[pc] options accepted\n"); acked = 0; send_block(1); return; }
        if (op == 5) { printf("[pc] TFTP error %d\n", block); return; }
        if (op != 4) return;
        if (block == 0 && acked < 0) printf("[pc] server answers from port %u\n", server_port);
        if (block == acked) return;
        acked = block;
        if ((u32)block * 512 > image_size) { printf("[pc] all %d blocks acknowledged\n", block); return; }
        if (opt_stop && (u32)block * 1024 > image_size) return;
        send_block(block + 1);
    }
}

static void leave(u32 value) { r[2] = value; pc = r[31]; npc = pc + 4; }
static u32 rx_buffer;

/* Returns 1 when the function at pc was handled here. */
static int hook(void) {
    switch (pc) {
    case F_PRINTF: print(); leave(0); return 1;
    case F_PUTS: { const char *s = str(r[4]);
        if (strstr(s, "MD") == 0) fputs(s, stdout);
        leave(0); return 1; }
    case F_PUTC: putchar(r[4]); leave(0); return 1;
    case F_TSTC: case F_CTRLC: case F_ETHHALT: case F_FREE: leave(0); return 1;
    case F_GETENV: leave(get_env(str(r[4]))); return 1;
    case F_SETENV: { /* also updates bd->bi_ip_addr and load_addr, like the original */
        const char *name = str(r[4]), *value = r[5] ? str(r[5]) : "";
        unsigned ip[4];
        set_env(name, value);
        if (!strcmp(name, "ipaddr") && sscanf(value, "%u.%u.%u.%u", ip, ip + 1, ip + 2, ip + 3) == 4) {
            printf("[board] address %s\n", value);
            wr32(rd32(r[26]) + 4, ip[0] | ip[1] << 8 | ip[2] << 16 | ip[3] << 24);
        }
        if (!strcmp(name, "loadaddr")) wr32(LOAD_ADDR, strtoul(value, 0, 16));
        leave(0); return 1; }
    case F_MALLOC: leave(alloc(r[4])); return 1;
    case F_PACKET: { /* takes a packet buffer from the driver's pool */
        u32 entry = alloc(16);
        wr32(entry + 4, alloc(2048));
        leave(entry); return 1; }
    case F_UDELAY:
        if (!saw_error && queued == 0 && image && acked >= 0 && (u32)acked * 512 > image_size && r[4] > 900000) saw_error = 1;
        if (saw_error && ++delays_after_error > 5) finish("refused");
        leave(0); return 1;
    case F_TIMER: leave((u32)(count / 20000) - r[4]); return 1;
    case F_READ:
        if (r[5] + r[6] > ROM_SIZE) finish("flash read outside chip");
        memcpy(mem(r[4], r[6]), flash + r[5], r[6]);
        leave(r[6]); return 1;
    case F_WRITE:
        printf("[flash] write 0x%06x..0x%06x\n", r[5], r[5] + r[6]);
        if (r[5] < 0x70000 || r[5] + r[6] > ROM_SIZE) finish("flash write outside firmware area");
        for (u32 end = (r[5] + r[6] + 0xffff) & ~0xffffu, a = r[5]; a < end; a++) flash[a] = 0xff;
        memcpy(flash + r[5], mem(r[4], r[6]), r[6]);
        flash_writes++;
        leave(0); return 1;
    case F_RESET: finish("reset"); return 1;
    case F_ETHSETUP: case F_ETHINIT: leave(1);
        if (pc && image && !queued) send_arp(1, 0);
        return 1;
    case F_ETHSEND: from_dut(mem(r[4], r[5]), r[5]); leave(0); return 1;
    case F_ETHRX:
        if (!queued) {
            if (++idle > 3000) {
                idle = 0;
                if (opt_stop && acked > 0) finish("waiting");
                if (acked < 0 && dut_mac[5]) send_wrq();
                else if (acked < 0) send_arp(1, 0);
                else if ((u32)acked * 512 <= image_size) { printf("[pc] resends block %d\n", acked + 1); send_block(acked + 1); }
            }
            leave(0); return 1;
        }
        if (!rx_buffer) rx_buffer = alloc(1600) + 2;
        memcpy(mem(rx_buffer, queue_len[0]), queue[0], queue_len[0]);
        r[4] = rx_buffer; r[5] = queue_len[0];
        queued--;
        memmove(queue, queue + 1, sizeof queue[0] * queued);
        memmove(queue_len, queue_len + 1, sizeof queue_len[0] * queued);
        pc = r[25] = F_NETRECEIVE; npc = pc + 4;
        return 1;
    }
    return 0;
}

static void step(void) {
    u32 at = pc, i = rd32(at), rs = i >> 21 & 31, rt = i >> 16 & 31, rd = i >> 11 & 31, sa = i >> 6 & 31;
    u32 imm = i & 0xffff, a, v; s32 si = (int16_t)imm;
    pc = npc; npc += 4; count++;
#define BR(c) do { if (c) npc = at + 4 + (si << 2); } while (0)
#define LIKELY(c) do { if (c) npc = at + 4 + (si << 2); else { pc = npc; npc += 4; } } while (0)
    switch (i >> 26) {
    case 0: switch (i & 63) {
        case 0: r[rd] = r[rt] << sa; break;
        case 2: r[rd] = rs & 1 ? (r[rt] >> sa | (sa ? r[rt] << (32 - sa) : 0)) : r[rt] >> sa; break;
        case 3: r[rd] = (s32)r[rt] >> sa; break;
        case 4: r[rd] = r[rt] << (r[rs] & 31); break;
        case 6: r[rd] = r[rt] >> (r[rs] & 31); break;
        case 7: r[rd] = (s32)r[rt] >> (r[rs] & 31); break;
        case 8: npc = r[rs]; break;
        case 9: v = r[rs]; r[rd] = at + 8; npc = v; break;
        case 10: if (!r[rt]) r[rd] = r[rs]; break;
        case 11: if (r[rt]) r[rd] = r[rs]; break;
        case 15: break;
        case 16: r[rd] = hi; break;
        case 17: hi = r[rs]; break;
        case 18: r[rd] = lo; break;
        case 19: lo = r[rs]; break;
        case 24: { int64_t m = (int64_t)(s32)r[rs] * (s32)r[rt]; lo = m; hi = m >> 32; } break;
        case 25: { uint64_t m = (uint64_t)r[rs] * r[rt]; lo = m; hi = m >> 32; } break;
        case 26: if (r[rt]) { lo = (s32)r[rs] / (s32)r[rt]; hi = (s32)r[rs] % (s32)r[rt]; } break;
        case 27: if (r[rt]) { lo = r[rs] / r[rt]; hi = r[rs] % r[rt]; } break;
        case 32: case 33: r[rd] = r[rs] + r[rt]; break;
        case 34: case 35: r[rd] = r[rs] - r[rt]; break;
        case 36: r[rd] = r[rs] & r[rt]; break;
        case 37: r[rd] = r[rs] | r[rt]; break;
        case 38: r[rd] = r[rs] ^ r[rt]; break;
        case 39: r[rd] = ~(r[rs] | r[rt]); break;
        case 42: r[rd] = (s32)r[rs] < (s32)r[rt]; break;
        case 43: r[rd] = r[rs] < r[rt]; break;
        case 48: case 49: case 50: case 51: case 52: case 54: break;
        default: goto bad;
        } break;
    case 1: switch (rt) {
        case 0: BR((s32)r[rs] < 0); break;
        case 1: BR((s32)r[rs] >= 0); break;
        case 2: LIKELY((s32)r[rs] < 0); break;
        case 3: LIKELY((s32)r[rs] >= 0); break;
        case 16: v = r[rs]; r[31] = at + 8; BR((s32)v < 0); break;
        case 17: v = r[rs]; r[31] = at + 8; BR((s32)v >= 0); break;
        default: goto bad;
        } break;
    case 2: npc = ((at + 4) & 0xf0000000) | (i & 0x3ffffff) << 2; break;
    case 3: r[31] = at + 8; npc = ((at + 4) & 0xf0000000) | (i & 0x3ffffff) << 2; break;
    case 4: BR(r[rs] == r[rt]); break;
    case 5: BR(r[rs] != r[rt]); break;
    case 6: BR((s32)r[rs] <= 0); break;
    case 7: BR((s32)r[rs] > 0); break;
    case 8: case 9: r[rt] = r[rs] + si; break;
    case 10: r[rt] = (s32)r[rs] < si; break;
    case 11: r[rt] = r[rs] < (u32)si; break;
    case 12: r[rt] = r[rs] & imm; break;
    case 13: r[rt] = r[rs] | imm; break;
    case 14: r[rt] = r[rs] ^ imm; break;
    case 15: r[rt] = imm << 16; break;
    case 16: if (rs == 0) r[rt] = 0; break; /* coprocessor 0: caches and status */
    case 20: LIKELY(r[rs] == r[rt]); break;
    case 21: LIKELY(r[rs] != r[rt]); break;
    case 22: LIKELY((s32)r[rs] <= 0); break;
    case 23: LIKELY((s32)r[rs] > 0); break;
    case 28: switch (i & 63) {
        case 2: r[rd] = r[rs] * r[rt]; break;
        case 32: r[rd] = r[rs] ? __builtin_clz(r[rs]) : 32; break;
        default: goto bad;
        } break;
    case 31: switch (i & 63) {
        case 0: r[rt] = r[rs] >> sa & (rd == 31 ? 0xffffffff : (1u << (rd + 1)) - 1); break;
        case 4: { u32 m = (rd - sa == 31 ? 0xffffffff : (1u << (rd - sa + 1)) - 1) << sa; r[rt] = (r[rt] & ~m) | (r[rs] << sa & m); } break;
        case 32: v = r[rt];
            if (sa == 16) r[rd] = (s32)(int8_t)v; else if (sa == 24) r[rd] = (s32)(int16_t)v;
            else if (sa == 2) r[rd] = (v & 0xff00ff) << 8 | (v >> 8 & 0xff00ff); else goto bad;
            break;
        default: goto bad;
        } break;
    case 32: a = r[rs] + si; r[rt] = is_io(a) ? 0 : (s32)(int8_t)*mem(a, 1); break;
    case 33: a = r[rs] + si; r[rt] = (s32)(int16_t)(mem(a, 2)[0] | mem(a, 2)[1] << 8); break;
    case 34: a = r[rs] + si; v = rd32(a & ~3u); sa = 24 - 8 * (a & 3); r[rt] = v << sa | (sa ? r[rt] & ((1u << sa) - 1) : 0); break;
    case 35: r[rt] = rd32(r[rs] + si); break;
    case 36: a = r[rs] + si; r[rt] = is_io(a) ? 0 : *mem(a, 1); break;
    case 37: a = r[rs] + si; r[rt] = mem(a, 2)[0] | mem(a, 2)[1] << 8; break;
    case 38: a = r[rs] + si; v = rd32(a & ~3u); sa = 8 * (a & 3); r[rt] = v >> sa | (sa ? r[rt] & ~(0xffffffffu >> sa) : 0); break;
    case 40: a = r[rs] + si; if (!is_io(a)) *mem(a, 1) = r[rt]; break;
    case 41: a = r[rs] + si; mem(a, 2)[0] = r[rt]; mem(a, 2)[1] = r[rt] >> 8; break;
    case 42: a = r[rs] + si; v = rd32(a & ~3u); sa = 24 - 8 * (a & 3); wr32(a & ~3u, r[rt] >> sa | (sa ? v & ~(0xffffffffu >> sa) : 0)); break;
    case 43: wr32(r[rs] + si, r[rt]); break;
    case 46: a = r[rs] + si; v = rd32(a & ~3u); sa = 8 * (a & 3); wr32(a & ~3u, r[rt] << sa | (sa ? v & ((1u << sa) - 1) : 0)); break;
    case 47: case 51: break;
    default: goto bad;
    }
    r[0] = 0;
    return;
bad:
    printf("\nunknown instruction %08x at %08x\n", i, at);
    finish("crash");
}

int main(int argc, char **argv) {
    u32 n;
    if (argc < 5) { fprintf(stderr, "usage: emulate UBOOT FLASH OUT-FLASH OUT-RAM [IMAGE [options|drop|stop]]\n"); return 2; }
    ram = calloc(1, RAM_SIZE); rom = calloc(1, ROM_SIZE);
    u8 *uboot = load(argv[1], &n); memcpy(rom, uboot, n < 0x30000 ? n : 0x30000);
    if (!memmem(rom, 0x30000, "U-Boot 1.1.3 (Jun  6 2014 - 10:35:55)", 37)) { fprintf(stderr, "another U-Boot build: addresses do not match\n"); return 2; }
    flash = load(argv[2], &n);
    if (n != ROM_SIZE) { fprintf(stderr, "flash image is not 4 MiB\n"); return 2; }
    out_flash = argv[3]; out_ram = argv[4];
    if (argc > 5) { image = load(argv[5], &image_size); button = 1; }
    for (int i = 6; i < argc; i++) {
        opt_options |= !strcmp(argv[i], "options"); opt_drop |= !strcmp(argv[i], "drop"); opt_stop |= !strcmp(argv[i], "stop");
    }
    set_env("bootcmd", "tftp"); set_env("bootdelay", "3"); set_env("baudrate", "57600");
    set_env("ethaddr", "00:AA:BB:CC:DD:10"); set_env("ipaddr", "192.168.2.81"); set_env("serverip", "192.168.2.89");

    /* State of board_init_r() when it starts to count down. */
    u32 gd = 0x81ff0000, bd = 0x81ff0100;
    wr32(gd, bd); wr32(gd + 0x10, RAM_SIZE); wr32(bd + 0x24, ROM_SIZE);
    for (u32 at = 0x10; at < 0x20; at += 4) wr32(bd + at, 0x81ff1000); /* bi_boot_params */
    r[28] = GP; r[26] = gd; r[29] = 0x81fe0000; r[16] = 3; r[20] = 0x33; r[18] = 0x81ff0200; r[19] = bd;
    r[31] = 0; wr32(r[29] + 0x28, GP); wr32(r[29] + 0x7c, 0);
    pc = COUNTDOWN; npc = pc + 4;
    for (;;) {
        if (hook()) continue;
        if (pc >= 0x80000000 && pc < 0xa0000000) {
            printf("\n[cpu] jump to kernel at 0x%08x\n", pc);
            finish("kernel started");
        }
        if (pc < 0xbc000000) finish("left U-Boot");
        step();
    }
}

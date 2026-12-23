#!/bin/sh
# Builds the static MIPS user space with zig cc (musl, soft float):
# BusyBox, hostapd, wpa_supplicant and the jensen program, plus the
# jensen-mkimage host tool.
#
# Output: $BUILD/userspace/{busybox,busybox-rescue,hostapd,wpa_supplicant,dropbearmulti,jensen}
#         $BUILD/userspace/{dbclient,jensen-tool}, for the tests
#         $BUILD/host/jensen-mkimage
set -eu

repo=$(cd "$(dirname "$0")/.." && pwd)
upstream=$(cd "${UPSTREAM:-$repo/../upstream}" && pwd)
build=${BUILD:-$repo/build}
zig=${ZIG:-zig}
zig=$(command -v "$zig")
strip=${STRIP:-mipsel-linux-gnu-strip}
ar=${AR:-mipsel-linux-gnu-ar}
jobs=${JOBS:-$(nproc)}

busybox_src=$upstream/busybox-1.37.0
hostapd_src=$upstream/hostapd-2.11
wpa_src=$upstream/wpa_supplicant-2.11
dropbear_src=$upstream/dropbear-2026.95
libnl_src=$upstream/libnl-tiny-2025.12.02~40493a65

out=$build/userspace
work=$build/userspace-work
mkdir -p "$out" "$work" "$build/host"

cc=$work/cc-mipsel
# zig cc, minus GNU ld options that lld does not take (BusyBox uses them).
cat > "$cc" <<EOF
#!/bin/sh
for arg do
    shift
    case \$arg in
    -Wl,--warn-common|-Wl,--verbose|-Wl,--sort-common|-Wl,--sort-section,alignment|-Wl,-Map,*) continue ;;
    esac
    set -- "\$@" "\$arg"
done
exec "$zig" cc -target mipsel-linux-musleabi -mcpu=mips32r2+soft_float "\$@"
EOF
chmod +x "$cc"

# libnl-tiny for hostapd and wpa_supplicant
mkdir -p "$work/libnl"
for name in attr cache cache_mngt error genl genl_ctrl genl_family genl_mngt handlers msg nl object socket unl; do
    "$cc" -Os -ffunction-sections -fdata-sections -I"$libnl_src/include" \
        -fmacro-prefix-map="$libnl_src=libnl-tiny" \
        -c "$libnl_src/$name.c" -o "$work/libnl/$name.o"
done
rm -f "$work/libnl/libnl-tiny.a"
"$ar" rcs "$work/libnl/libnl-tiny.a" "$work/libnl/"*.o

wpa_cflags="-D_GNU_SOURCE -Os -ffunction-sections -fdata-sections -I$libnl_src/include -fmacro-prefix-map=$libnl_src=libnl-tiny"
wpa_ldflags="-static -Wl,--gc-sections -L$work/libnl"

# hostapd: WPA2-Personal, 802.11n/ac, WPS push button. Without the texts for
# debugging, which nobody sees on the device and which need a lot of room.
rm -rf "$work/hostapd"
cp -R "$hostapd_src" "$work/hostapd"
for patch in "$repo"/board/hostapd/*.patch; do patch -d "$work/hostapd" -p1 -s -f < "$patch"; done
cat > "$work/hostapd/hostapd/.config" <<'EOF'
CONFIG_DRIVER_NL80211=y
CONFIG_LIBNL_TINY=y
CONFIG_TLS=internal
CONFIG_INTERNAL_LIBTOMMATH=y
CONFIG_NO_RADIUS=y
CONFIG_NO_ACCOUNTING=y
CONFIG_NO_VLAN=y
CONFIG_NO_DUMP_STATE=y
CONFIG_IEEE80211N=y
CONFIG_IEEE80211AC=y
CONFIG_WPS=y
CONFIG_PKCS12=n
CONFIG_NO_STDOUT_DEBUG=y
EOF
make -C "$work/hostapd/hostapd" -j"$jobs" hostapd CC="$cc" \
    EXTRA_CFLAGS="$wpa_cflags" LDFLAGS="$wpa_ldflags" > "$work/hostapd.log" 2>&1 ||
    { tail -30 "$work/hostapd.log"; exit 1; }
"$strip" -o "$out/hostapd" "$work/hostapd/hostapd/hostapd"

# wpa_supplicant: uplink for client and repeater modes, WPS push button
rm -rf "$work/wpa"
cp -R "$wpa_src" "$work/wpa"
for patch in "$repo"/board/hostapd/*.patch; do patch -d "$work/wpa" -p1 -s -f < "$patch"; done
cat > "$work/wpa/wpa_supplicant/.config" <<'EOF'
CONFIG_DRIVER_NL80211=y
CONFIG_LIBNL_TINY=y
CONFIG_TLS=internal
CONFIG_INTERNAL_LIBTOMMATH=y
CONFIG_CTRL_IFACE=y
CONFIG_BACKEND=file
CONFIG_NO_CONFIG_BLOBS=y
CONFIG_IEEE8021X_EAPOL=y
CONFIG_WPS=y
CONFIG_SME=y
CONFIG_NO_STDOUT_DEBUG=y
EOF
make -C "$work/wpa/wpa_supplicant" -j"$jobs" wpa_supplicant CC="$cc" \
    EXTRA_CFLAGS="$wpa_cflags" LDFLAGS="$wpa_ldflags" > "$work/wpa.log" 2>&1 ||
    { tail -30 "$work/wpa.log"; exit 1; }
"$strip" -o "$out/wpa_supplicant" "$work/wpa/wpa_supplicant/wpa_supplicant"

# BusyBox: shell, DHCP client and server, and tools for debugging and tests
rm -rf "$work/busybox"
cp -R "$busybox_src" "$work/busybox"
make -C "$work/busybox" allnoconfig > "$work/busybox-config.log" 2>&1
enable() {
    for option in "$@"; do
        sed -i "s/^# CONFIG_$option is not set$/CONFIG_$option=y/" "$work/busybox/.config"
    done
}
enable STATIC LFS LONG_OPTS SHOW_USAGE FEATURE_COMPRESS_USAGE \
    ASH SH_IS_ASH ASH_OPTIMIZE_FOR_SIZE ASH_ECHO ASH_PRINTF ASH_TEST ASH_GETOPTS \
    ASH_CMDCMD ASH_JOB_CONTROL ASH_EXPAND_PRMT FEATURE_SH_MATH FEATURE_SH_EXTRA_QUIET FEATURE_EDITING \
    CAT CP ECHO PRINTF TEST TEST1 TEST2 LS MKDIR RM MV LN SLEEP KILL KILLALL PIDOF \
    PS FREE UPTIME DMESG MOUNT UMOUNT SYNC HEAD TAIL WC GREP SED CUT TR SORT UNIQ \
    TRUE FALSE DD HEXDUMP DATE ENV ID BASENAME DIRNAME XARGS TEE SEQ TIMEOUT STAT \
    TOP REBOOT POWEROFF HALT IP FEATURE_IP_ADDRESS FEATURE_IP_LINK FEATURE_IP_ROUTE \
    FEATURE_IP_NEIGH PING FEATURE_FANCY_PING UDHCPC UDHCPD UNSHARE NSENTER NC WHICH \
    FEATURE_PS_WIDE FEATURE_MOUNT_FLAGS FEATURE_FANCY_SLEEP
yes "" | make -C "$work/busybox" oldconfig > "$work/busybox-oldconfig.log" 2>&1
sed -i 's|^CONFIG_UDHCPC_DEFAULT_SCRIPT=.*|CONFIG_UDHCPC_DEFAULT_SCRIPT="/bin/jensen-dhcp"|' "$work/busybox/.config"
make -C "$work/busybox" -j"$jobs" busybox CC="$cc" HOSTCC=gcc AR="$ar" STRIP="$strip" \
    CONFIG_EXTRA_LDFLAGS="-static" > "$work/busybox.log" 2>&1 ||
    { tail -30 "$work/busybox.log"; exit 1; }
"$strip" -o "$out/busybox" "$work/busybox/busybox_unstripped"
make -C "$work/busybox" busybox.links > /dev/null 2>&1
sed 's|.*/||' "$work/busybox/busybox.links" > "$out/busybox.applets"

# A small BusyBox for rescue mode inside the kernel: DHCP, a shell for SSH and
# a few tools
rm -rf "$work/rescue"
cp -R "$busybox_src" "$work/rescue"
make -C "$work/rescue" allnoconfig > "$work/rescue-config.log" 2>&1
for option in STATIC LFS ASH SH_IS_ASH ASH_OPTIMIZE_FOR_SIZE ASH_ECHO ASH_TEST \
    CAT LS DD PS DMESG MOUNT UMOUNT PING UDHCPC UDHCPD; do
    sed -i "s/^# CONFIG_$option is not set$/CONFIG_$option=y/" "$work/rescue/.config"
done
yes "" | make -C "$work/rescue" oldconfig > "$work/rescue-oldconfig.log" 2>&1
sed -i 's|^CONFIG_UDHCPC_DEFAULT_SCRIPT=.*|CONFIG_UDHCPC_DEFAULT_SCRIPT="/bin/jensen-dhcp"|' "$work/rescue/.config"
make -C "$work/rescue" -j"$jobs" busybox CC="$cc" HOSTCC=gcc AR="$ar" STRIP="$strip" \
    CONFIG_EXTRA_LDFLAGS="-static" > "$work/rescue.log" 2>&1 ||
    { tail -30 "$work/rescue.log"; exit 1; }
"$strip" -o "$out/busybox-rescue" "$work/rescue/busybox_unstripped"
make -C "$work/rescue" busybox.links > /dev/null 2>&1
sed 's|.*/||' "$work/rescue/busybox.links" > "$out/busybox-rescue.applets"

# Dropbear: SSH server and key generator in one program, and the client for the
# tests. The server asks init about passwords (board/dropbear). They need a
# directory each: the code they share is compiled as either server or client.
cat > "$work/dropbear-options.h" <<'EOF'
#define INETD_MODE 0
#define DROPBEAR_SVR_PASSWORD_AUTH 1
#define DROPBEAR_CLI_PASSWORD_AUTH 1
#define DROPBEAR_RSA 0
#define DROPBEAR_ECDSA 0
#define DROPBEAR_SK_KEYS 0
#define DROPBEAR_DELAY_HOSTKEY 0
#define DROPBEAR_DH_GROUP14_SHA256 0
#define DROPBEAR_ECDH 0
#define DROPBEAR_SNTRUP761 0
#define DROPBEAR_AES128 0
#define DROPBEAR_SVR_LOCALTCPFWD 0
#define DROPBEAR_SVR_REMOTETCPFWD 0
#define DROPBEAR_SVR_AGENTFWD 0
#define DROPBEAR_CLI_LOCALTCPFWD 0
#define DROPBEAR_CLI_REMOTETCPFWD 0
#define DROPBEAR_CLI_AGENTFWD 0
#define DROPBEAR_CLI_PROXYCMD 0
#define DROPBEAR_CLI_NETCAT 0
#define DROPBEAR_SFTPSERVER 0
#define DO_MOTD 0
EOF
# build_dropbear DIRECTORY MAKE_ARGUMENTS...
build_dropbear() {
    rm -rf "${work:?}/$1"
    cp -R "$dropbear_src" "$work/$1"
    cp "$work/dropbear-options.h" "$work/$1/localoptions.h"
    for patch in "$repo"/board/dropbear/*.patch; do patch -d "$work/$1" -p1 -s -f < "$patch"; done
    (
        cd "$work/$1"
        shift
        ./configure --host=mipsel-linux-musl CC="$cc" AR="$ar" STRIP="$strip" RANLIB=true \
            CFLAGS="-Os -ffunction-sections -fdata-sections" LDFLAGS="-Wl,--gc-sections" \
            --enable-static --disable-zlib --disable-pam --disable-syslog --disable-shadow \
            --disable-lastlog --disable-utmp --disable-utmpx --disable-wtmp --disable-wtmpx \
            --disable-loginfunc --disable-pututline --disable-pututxline
        make -j"$jobs" "$@"
    ) > "$work/$1.log" 2>&1 || { tail -30 "$work/$1.log"; exit 1; }
}
build_dropbear dropbear PROGRAMS="dropbear dropbearkey" MULTI=1
build_dropbear dbclient PROGRAMS=dbclient
"$strip" -o "$out/dropbearmulti" "$work/dropbear/dropbearmulti"
"$strip" -o "$out/dbclient" "$work/dbclient/dbclient"

# jensen
"$zig" build-exe "$repo/src/main.zig" -target mipsel-linux-muslsf -mcpu=mips32r2+soft_float \
    -O ReleaseSmall -fstrip --name jensen -femit-bin="$out/jensen" \
    --cache-dir "$work/zig-cache" --global-cache-dir "$work/zig-global-cache"

# jensen-tool, for the tests; not part of the image
"$zig" build-exe "$repo/src/tool.zig" -target mipsel-linux-muslsf -mcpu=mips32r2+soft_float \
    -O ReleaseSmall -fstrip --name jensen-tool -femit-bin="$out/jensen-tool" \
    --cache-dir "$work/zig-cache" --global-cache-dir "$work/zig-global-cache"

# jensen-install, for a root shell on another firmware; not part of the image
"$zig" build-exe "$repo/src/install.zig" -target mipsel-linux-muslsf -mcpu=mips32r2+soft_float \
    -O ReleaseSmall -fstrip --name jensen-install -femit-bin="$out/jensen-install" \
    --cache-dir "$work/zig-cache" --global-cache-dir "$work/zig-global-cache"

# jensen-mkimage runs on the build machine
"$zig" build-exe "$repo/src/mkimage.zig" -O ReleaseSafe --name jensen-mkimage \
    -femit-bin="$build/host/jensen-mkimage" \
    --cache-dir "$work/zig-cache" --global-cache-dir "$work/zig-global-cache"

ls -l "$out"

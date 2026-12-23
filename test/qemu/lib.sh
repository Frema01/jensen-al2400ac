# Helpers for the in-guest tests. Sourced by world.sh and run.sh.

failed=0
passed=0
run=/run/test
admin_password=secret-admin
wifi_ssid=Jensen-Test
wifi_key=test-password-1
uplink_ssid=Opplink-Test
uplink_key=uplink-password
# In the settings of the stock firmware (scripts/qemu-test.sh).
stock_ssid=AirLink00AB12
stock_key=label-01
# The key pair of RFC 8032, test 1. It is public; /test/id is the private half.
ssh_key="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAINdamAGCsQq31Uv+08lkBzoO4XLz2qYjJa8CGmj3B1Ea"

pass() { echo "TEST PASS: $*"; passed=$((passed + 1)); }
fail() { echo "TEST FAIL: $*"; failed=$((failed + 1)); }

# check NAME COMMAND...: runs the command and reports the result.
check() {
    name=$1
    shift
    if "$@" > "$run/check.out" 2>&1; then
        pass "$name"
    else
        fail "$name"
        tail -n 25 "$run/check.out" | sed 's/^/    | /'
    fi
}

# retry COUNT COMMAND...: tries every two seconds.
retry() {
    count=$1
    shift
    i=0
    while [ "$i" -lt "$count" ]; do
        "$@" > /dev/null 2>&1 && return 0
        sleep 2
        i=$((i + 1))
    done
    "$@"
}

pid_of_ns() { cat "$run/$1.pid"; }
in_ns() {
    ns=$1
    shift
    nsenter -t "$(pid_of_ns "$ns")" -n "$@"
}

# web JAR METHOD URL [FIELDS...]: HTTP request from the wired host, or from the
# host in $web_from.
web_from=wired
web() {
    jar=$1
    shift
    in_ns "$web_from" /test/jensen-tool http "$run/$jar.jar" "$@"
}

# ssh_to HOST COMMAND: SSH from the wired host. ssh_id is the private key.
ssh_id=/test/id
ssh_to() { in_ns wired env HOME="$run" timeout 60 /test/dbclient -y -y -i "$ssh_id" "root@$1" "$2" 2> "$run/ssh.err"; }

# ssh_password PASSWORD HOST COMMAND: without a key. After the first password the
# client goes on with empty ones, until the server has had enough.
ssh_password() { in_ns wired env HOME="$run" DROPBEAR_PASSWORD="$1" timeout 90 /test/dbclient -y -y "root@$2" "$3" 2> "$run/ssh.err"; }

status_value() { jensen status | sed -n "s/^$1=//p"; }
config_value() { jensen config | sed -n "s/^$1=//p"; }

dut_ip() {
    ip=$(status_value ip)
    [ -n "$ip" ] || ip=$(status_value fallback_ip)
    echo "$ip"
}

# A host in a namespace asks for an address with udhcpc.
dhcp_in() {
    ns=$1
    interface=$2
    in_ns "$ns" ip -4 addr flush dev "$interface"
    in_ns "$ns" udhcpc -i "$interface" -n -q -t 6 -T 3 -s /test/udhcpc.sh
}

address_in() { in_ns "$1" ip -4 -o addr show dev "$2" | sed -n 's/.* inet \([0-9.]*\)\/.*/\1/p' | head -n 1; }

# Wi-Fi client (namespace "client", interface wlan3)
client_stop() {
    if [ -f "$run/client-wpa.pid" ]; then
        kill "$(cat "$run/client-wpa.pid")" 2> /dev/null
        rm -f "$run/client-wpa.pid"
        sleep 1
    fi
    in_ns client ip -4 addr flush dev wlan3 2> /dev/null
}

# client_start SSID KEY FREQ | client_start wps
client_start() {
    client_stop
    rm -rf "$run/client-wpa"
    {
        echo "ctrl_interface=$run/client-wpa"
        echo "update_config=1"
        echo "country=NO"
        if [ "$1" != wps ]; then
            echo "network={"
            echo "    ssid=\"$1\""
            echo "    psk=\"$2\""
            echo "    scan_freq=$3"
            echo "    freq_list=$3"
            echo "}"
        fi
    } > "$run/client.conf"
    in_ns client wpa_supplicant -B -i wlan3 -D nl80211 -c "$run/client.conf" -P "$run/client-wpa.pid" > /dev/null
}

client_ctrl() { in_ns client /test/jensen-tool ctrl "$run/client-wpa/wlan3" "$@"; }
client_connected() { client_ctrl STATUS | grep -q '^wpa_state=COMPLETED'; }
client_freq() { client_ctrl STATUS | sed -n 's/^freq=//p'; }

# The upstream Wi-Fi router (world.sh).
router_on() { in_ns router hostapd -B -P "$run/router-hostapd.pid" "$run/router-hostapd.conf"; }
router_off() { kill "$(cat "$run/router-hostapd.pid")"; }

# is KEY VALUE: a line of the status.
is() { [ "$(status_value "$1")" = "$2" ]; }
# The button and the mode switch (jensen-tool buttons).
move_switch() { echo "switch $1" > "$run/buttons"; }
press_button() { echo "press $1" > "$run/buttons"; }

# finds_page NAMESPACE INTERFACE IP [HOST]: a computer there finds the page by
# name, and the name leads to this address.
finds_page() {
    found=$(in_ns "$1" /test/jensen-tool mdns "$2" "${4:-jensen}" a)
    [ "$found" = "$3" ] || { echo "expected $3, got \"$found\""; return 1; }
    in_ns "$1" /test/jensen-tool http "$run/name.jar" GET "http://$found/" | grep 'Jensen AL2400AC' > /dev/null
}

has_lease() { status_value ip | grep -q "^$1"; }
page_has() { grep -q "$1" "$run/page"; }
page_lacks() { ! grep -q "$1" "$run/page"; }
fetch() { web "$@" > "$run/page"; }
expect_page() {
    text=$1
    shift
    fetch "$@" && page_has "$text" && return 0
    echo "expected \"$text\", got:"
    dd if="$run/page" bs=1500 count=1 2> /dev/null
    return 1
}

login() {
    rm -f "$run/admin.jar"
    fetch admin GET "http://$1/" || return 1
    fetch admin POST "http://$1/login" "pw=$admin_password" || return 1
    page_has "^Location: /" && expect_page "Status" admin GET "http://$1/"
}

finish() {
    echo "TESTS DONE: $passed passed, $failed failed"
}

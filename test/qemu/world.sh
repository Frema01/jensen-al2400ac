#!/bin/sh
# Builds the simulated world around the device under test. Runs before init
# sets up the network.
#
#   wired   veth wired0 <-> eth0 (the LAN port). In the AP scenarios it is
#           the upstream router (192.168.50.1, DHCP); otherwise a plain host.
#           For rescue mode it has the fixed address 192.168.1.10 as well.
#   router  upstream Wi-Fi router on phy2: "Opplink-Test", 5 GHz channel 44,
#           192.168.60.1 with DHCP. In the scenario "hardware" it is on 2.4 GHz,
#           channel 11.
#   client  Wi-Fi client on phy3.
#
# In the scenarios with "wifi" in their name no cable is connected.
. /test/lib.sh

scenario=$1
mkdir -p "$run/ballast"

# The device has 32 MiB of memory and this machine 64 MiB. The rest is taken
# here and stays taken, so the firmware and the tests share what the device has.
mount -t tmpfs -o size=32m none "$run/ballast"
dd if=/dev/zero of="$run/ballast/zero" bs=64k count=512 2> /dev/null
echo "TEST INFO: $(wc -c < "$run/ballast/zero") bytes of memory set aside"

for ns in wired router client; do
    unshare -n sleep 2147483647 &
    echo $! > "$run/$ns.pid"
done
sleep 1

/test/jensen-tool veth eth0 wired0
/test/jensen-tool netns-link wired0 "$(pid_of_ns wired)"
/test/jensen-tool netns-phy phy2 "$(pid_of_ns router)"
/test/jensen-tool netns-phy phy3 "$(pid_of_ns client)"

for ns in wired router client; do in_ns "$ns" ip link set lo up; done
case $scenario in *wifi*) ;; *) in_ns wired ip link set wired0 up ;; esac
in_ns client ip link set wlan3 up

case $scenario in
rescue*)
    # Rescue mode has no BusyBox of its own; the test brings one.
    in_ns wired ip addr add 192.168.1.10/24 dev wired0
    ;;
esac
case $scenario in
ap | hardware | rescue* | stock-* | ssh | restore | upgrade | after-* | cut | crash | ram*)
    in_ns wired ip addr add 192.168.50.1/24 dev wired0
    cat > "$run/wired-udhcpd.conf" << EOF
interface wired0
start 192.168.50.100
end 192.168.50.150
lease_file $run/wired.leases
option subnet 255.255.255.0
option router 192.168.50.1
option lease 600
EOF
    : > "$run/wired.leases"
    in_ns wired sh -c "echo \$\$ > $run/wired-udhcpd.pid; exec udhcpd -f $run/wired-udhcpd.conf" &
    ;;
esac

case $scenario in rescue*)
    echo "world ready for $scenario"
    exit 0
    ;;
esac

router_mode=a
router_channel=44
if [ "$scenario" = hardware ]; then
    router_mode=g
    router_channel=11
    /test/jensen-tool lights green:power green:lan green:wlan-2ghz green:wlan-5ghz green:wlan green:wps &
    /test/jensen-tool buttons "$run/buttons" ap &
    while [ ! -e /dev/input/event0 ] || [ ! -e "$run/buttons" ]; do sleep 1; done
fi

# The upstream Wi-Fi router.
cat > "$run/router-hostapd.conf" << EOF
interface=wlan2
driver=nl80211
ctrl_interface=$run/router-hostapd
ssid=$uplink_ssid
country_code=NO
ieee80211d=1
hw_mode=$router_mode
channel=$router_channel
ieee80211n=1
wmm_enabled=1
wpa=2
wpa_key_mgmt=WPA-PSK
rsn_pairwise=CCMP
wpa_passphrase=$uplink_key
EOF
in_ns router ip addr add 192.168.60.1/24 dev wlan2
router_on
cat > "$run/router-udhcpd.conf" << EOF
interface wlan2
start 192.168.60.100
end 192.168.60.150
lease_file $run/router.leases
option subnet 255.255.255.0
option router 192.168.60.1
option lease 600
EOF
: > "$run/router.leases"
in_ns router udhcpd "$run/router-udhcpd.conf"
echo "world ready for $scenario"

#!/bin/sh
# Does the bootloader's recovery answer? Sends nothing but ARP questions, so
# nothing on the device changes.
#
#   sudo scripts/check-recovery.sh [INTERFACE]
#
# The computer must be on the same network as the device (a virtual machine:
# "bridged"). Start this first. Then switch the device on with its button held,
# and let go after five seconds.
set -eu

interface=${1:-eth0}
own=192.168.1.10
device=192.168.1.6

[ "$(id -u)" = 0 ] || { echo "Run it with sudo." >&2; exit 1; }
added=
ip -4 addr show dev "$interface" | grep -q " $own/" || {
    ip addr add "$own/24" dev "$interface"
    added=yes
}
cleanup() { [ -z "$added" ] || ip addr del "$own/24" dev "$interface" 2> /dev/null || true; }
trap cleanup EXIT
trap 'exit 130' INT TERM

echo "Asking for $device on $interface for three minutes. Switch the device on with the button held."
end=$(($(date +%s) + ${SECONDS_TO_WAIT:-180}))
while [ "$(date +%s)" -lt "$end" ]; do
    ip neigh flush dev "$interface" to "$device" 2> /dev/null || true
    # The kernel asks for the address itself; ping need not be answered.
    ping -c 1 -W 1 -I "$interface" "$device" > /dev/null 2>&1 || true
    mac=$(ip neigh show dev "$interface" to "$device" | sed -n 's/.*lladdr \([0-9a-f:]*\).*/\1/p')
    if [ -n "$mac" ]; then
        echo "ANSWER from $device ($mac): the recovery works. Switch the device off and on."
        exit 0
    fi
done
echo "No answer from $device."
exit 1

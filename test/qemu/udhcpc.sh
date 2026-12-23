#!/bin/sh
# udhcpc script for the simulated hosts.
case $1 in
bound | renew)
    ip -4 addr flush dev "$interface"
    ip addr add "$ip/${mask:-24}" dev "$interface"
    if [ -n "${router:-}" ]; then
        set -- $router
        ip route replace default via "$1" dev "$interface"
    fi
    ;;
deconfig)
    ip -4 addr flush dev "$interface"
    ;;
esac
exit 0

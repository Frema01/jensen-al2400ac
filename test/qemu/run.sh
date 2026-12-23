#!/bin/sh
# In-guest test scenarios. Each boot of the QEMU machine runs one scenario;
# the flash carries over between boots, so the order matters. The list with
# what happens between the boots is in scripts/qemu-test.sh.
. /test/lib.sh

scenario=$1
echo "TEST SCENARIO: $scenario (mode $(status_value mode), version $(cat /etc/jensen-release))"

# A phone without a cable: joins the network and gets an address.
wifi_only() {
    web_from=client
    client_start "$1" "$2" 2437
    check "no cable: phone finds the network $1" retry 40 client_connected
    check "no cable: phone gets an address" retry 5 sh -c ". /test/lib.sh; dhcp_in client wlan3 && address_in client wlan3 | grep -q '^192.168.1.'"
    check "no cable: phone finds jensen.local" retry 3 finds_page client wlan3 192.168.1.250
}

client_test() {
    label=$1
    freq=$2
    network=$3
    client_start "$wifi_ssid" "$wifi_key" "$freq"
    check "$label: Wi-Fi client connects" retry 30 client_connected
    check "$label: Wi-Fi client uses $freq MHz" test "$(client_freq)" = "$freq"
    check "$label: Wi-Fi client gets a lease in $network" sh -c ". /test/lib.sh; dhcp_in client wlan3 && address_in client wlan3 | grep -q '^$network'"
    check "$label: Wi-Fi client reaches the router" in_ns client ping -c 3 -W 2 "${network}1"
    check "$label: Wi-Fi client finds jensen.local" retry 3 finds_page client wlan3 "$(dut_ip)"
    client_stop
}

memory_report() {
    echo "TEST INFO: $(status_value memory_available) available; processes:"
    ps | grep -v '\[' | sed 's/^/    | /'
}

# The rescue page answers, and a new firmware can be installed from it.
rescue_test() {
    check "rescue: started because of $1" test "$(status_value start)" = "rescue-$1"
    check "rescue: router answers on 192.168.1.250" in_ns wired ping -c 3 -W 2 192.168.1.250
    check "rescue: web page explains rescue mode" expect_page "Rescue mode" admin GET http://192.168.1.250/
    check "rescue: jensen.local" retry 3 finds_page wired wired0 192.168.1.250
    check "rescue: address from the router as well" retry 20 has_lease 192.168.50.
    check "rescue: SSH on that address" test "$(ssh_to "$(status_value ip)" '/usr/sbin/busybox cat /etc/jensen-release')" = "$(cat /etc/jensen-release)"
    check "rescue: SSH shows the start" sh -c ". /test/lib.sh; ssh_to $(status_value ip) '/usr/sbin/busybox dmesg' | grep -q 'RESCUE MODE'"
}

rescue_install() {
    check "rescue: login with the saved password" login 192.168.1.250
    check "rescue: settings still there" test "$(config_value wifi_ssid)" = "$wifi_ssid"
    check "rescue: damaged image is refused" expect_page "not a valid firmware" admin POST http://192.168.1.250/upgrade firmware=@/test/damaged.bin
    check "rescue: valid image is accepted" expect_page "Confirm upgrade" admin POST http://192.168.1.250/upgrade firmware=@/test/upgrade.bin
    finish
    web admin POST http://192.168.1.250/upgrade/confirm > /dev/null
}

case $scenario in
ap)
    check "AP: lease from the wired router" retry 40 has_lease 192.168.50.
    dut=$(dut_ip)
    check "web: first visit asks for a password" expect_page "Welcome" setup GET "http://$dut/"
    check "web: warns about the public Wi-Fi password" page_has "anyone can look up"
    check "AP: setup network without settings from the stock firmware" test "$(config_value wifi_ssid)" = Jensen-Setup
    rm -f "$run/nocsrf.jar"
    check "web: form without CSRF token is refused" sh -c ". /test/lib.sh; web nocsrf POST http://$dut/setup pw=x pw2=x | grep -q '^HTTP 403'"
    check "web: short password is refused" expect_page "8–64 characters" setup POST "http://$dut/setup" pw=kort pw2=kort
    before=$(cut -d. -f1 /proc/uptime)
    fetch setup POST "http://$dut/setup" "pw=$admin_password" "pw2=$admin_password"
    # Init is given 30 seconds; more only happens on an overloaded computer.
    echo "TEST INFO: setting the password took $(($(cut -d. -f1 /proc/uptime) - before)) seconds"
    check "web: password set and logged in" expect_page "Status" setup GET "http://$dut/"
    check "web: a bad SSH key is refused" expect_page "ssh-ed25519" setup POST "http://$dut/ssh" "key=ssh-rsa AAAA"
    check "web: SSH key saved" expect_page "log in with SSH" setup POST "http://$dut/ssh" "key=$ssh_key test@test"
    check "SSH: login" test "$(ssh_to "$dut" 'cat /etc/jensen-release')" = "$(cat /etc/jensen-release)"
    check "web: settings page" expect_page "Wi-Fi network" setup GET "http://$dut/wifi"
    check "web: the mode is shown" page_has "<span>Access point</span>"
    check "web: the Router page is there to prepare the other modes" page_has 'href="/uplink"'
    check "web: password changed" expect_page "The password is changed" setup POST "http://$dut/password" "old=$admin_password" pw=another-password pw2=another-password
    check "web: the old password is wrong now" expect_page "current password is wrong" setup POST "http://$dut/password" "old=$admin_password" pw=third-password pw2=third-password
    check "web: password changed back" expect_page "The password is changed" setup POST "http://$dut/password" old=another-password "pw=$admin_password" "pw2=$admin_password"
    in_ns wired sh -c "sleep 60 | nc $dut 80" > /dev/null 2>&1 &
    sleep 1
    check "web: an idle connection does not block the page" timeout 8 sh -c ". /test/lib.sh; expect_page Status setup GET http://$dut/"
    # More of them than the server has places for.
    in_ns wired sh -c "for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do (printf 'GET / HT'; exec sleep 30) | nc $dut 80 & done; wait" > /dev/null 2>&1 &
    sleep 3
    check "web: twenty half requests do not block the page" timeout 8 sh -c ". /test/lib.sh; expect_page Status setup GET http://$dut/"
    check "web: what is not HTTP is turned away at once" timeout 5 sh -c ". /test/lib.sh; printf '\\026\\003\\001' | in_ns wired nc $dut 80 | grep '400 Bad Request'"
    # The kernel fetches the file as it does for the driver of the real radio.
    radio=mediatek/mt7610e.bin
    check "5 GHz: the kernel finds the firmware of the radio" sh -c "printf $radio > /sys/devices/virtual/misc/test_firmware/trigger_request && [ \"\$(wc -c < /dev/test_firmware)\" = \"\$(wc -c < /lib/firmware/$radio)\" ]"
    check "web: Wi-Fi settings saved" expect_page "Saved" setup POST "http://$dut/wifi" \
        "ssid=$wifi_ssid" "key=$wifi_key" wifi_2g=on wifi_5g=on channel_2g=6 channel_5g=36 wps=on country=NO
    # The network restarts a moment after the reply.
    sleep 4
    check "AP: lease again after the change" retry 40 has_lease 192.168.50.
    check "AP: same address as before" test "$(dut_ip)" = "$dut"
    check "jensen.local: found from the cable" retry 3 finds_page wired wired0 "$dut"
    check "jensen.local: no IPv6 address, and no waiting for it" test "$(in_ns wired /test/jensen-tool mdns wired0 jensen aaaa)" = none
    check "jensen.local: programs that only know DNS" test "$(in_ns wired /test/jensen-tool mdns wired0 JENSEN legacy)" = "$dut"
    check "jensen.local: asked directly" test "$(in_ns wired /test/jensen-tool mdns wired0 jensen direct "$dut")" = "$dut"
    check "jensen.local: silent about other names" test "$(in_ns wired /test/jensen-tool mdns wired0 jensen2 a)" = silence
    check "jensen.local: the router knows that we want the questions" grep -q FB0000E0 /proc/net/igmp
    check "jensen.local: runs without privileges" sh -c "ps | grep '[j]ensen mdns' | grep -qv root"
    check "jensen.local: shown on the status page" expect_page 'href="http://jensen.local/"' setup GET "http://$dut/"
    check "AP: 2.4 GHz access point up" retry 30 sh -c ". /test/lib.sh; status_value ap_2g | grep -q ENABLED"
    check "AP: 5 GHz access point up" retry 30 sh -c ". /test/lib.sh; status_value ap_5g | grep -q ENABLED"
    client_test "AP 2.4 GHz" 2437 192.168.50.
    client_test "AP 5 GHz" 5180 192.168.50.
    client_start wps
    sleep 2
    jensen wps > /dev/null
    client_ctrl WPS_PBC > /dev/null
    check "AP: WPS push button connects a client" retry 45 client_connected
    check "AP: WPS client gets a lease" sh -c ". /test/lib.sh; dhcp_in client wlan3"
    client_stop
    check "web: wrong password is refused" sh -c ". /test/lib.sh; rm -f $run/bad.jar; web bad GET http://$dut/ >/dev/null; web bad POST http://$dut/login pw=wrong-password | grep -q 'Wrong password'"
    memory_report
    finish
    # Reboot from the web interface; the settings must survive.
    web setup POST "http://$dut/reboot" > /dev/null
    ;;

client)
    check "client: fallback address without uplink" retry 30 sh -c ". /test/lib.sh; status_value fallback_ip | grep -q 192.168.1.250"
    check "client: wired host gets a fallback lease" retry 5 sh -c ". /test/lib.sh; dhcp_in wired wired0 && address_in wired wired0 | grep -q '^192.168.1.'"
    check "settings: Wi-Fi name kept over reboot" test "$(config_value wifi_ssid)" = "$wifi_ssid"
    check "web: login with the saved password" login 192.168.1.250
    check "client: jensen.local without a router" retry 3 finds_page wired wired0 192.168.1.250
    check "client: menu without Wi-Fi" expect_page "<span>Client</span>" admin GET http://192.168.1.250/
    check "client: menu without Wi-Fi, for real" page_lacks 'href="/wifi"'
    check "client: the Wi-Fi page tells why" expect_page "is set to client" admin GET http://192.168.1.250/wifi
    check "client: nothing is saved there" expect_page "is set to client" admin POST http://192.168.1.250/wifi ssid=Other key=12345678
    check "client: Wi-Fi settings are kept" test "$(config_value wifi_ssid)" = "$wifi_ssid"
    check "client: WPS is on the Router page" expect_page "Start WPS" admin GET http://192.168.1.250/uplink
    check "client: no choice of Wi-Fi name" page_lacks "in repeater mode</h2>"
    check "web: uplink saved" expect_page "Saved" admin POST "http://192.168.1.250/uplink" \
        "ssid=$uplink_ssid" "key=$uplink_key" band=5g
    check "client: uplink connected" retry 45 sh -c ". /test/lib.sh; status_value uplink | grep -q connected"
    check "client: lease from the upstream router" retry 30 has_lease 192.168.60.
    check "client: fallback removed" sh -c ". /test/lib.sh; [ -z \"\$(status_value fallback_ip)\" ]"
    check "client: wired host gets an upstream lease through the relay" retry 5 sh -c ". /test/lib.sh; dhcp_in wired wired0 && address_in wired wired0 | grep -q '^192.168.60.'"
    check "client: wired host reaches the upstream router" in_ns wired ping -c 3 -W 2 192.168.60.1
    host=$(address_in wired wired0)
    check "client: upstream router reaches the wired host" in_ns router ping -c 3 -W 2 "$host"
    dut=$(dut_ip)
    check "client: web interface on the uplink address" sh -c ". /test/lib.sh; login $dut"
    check "client: no Wi-Fi network on the status page" page_lacks "<h2>Wi-Fi</h2>"
    check "client: jensen.local by cable" retry 3 finds_page wired wired0 "$dut"
    check "client: jensen.local from the router's network" retry 3 finds_page router wlan2 "$dut"
    memory_report
    finish
    reboot
    ;;

repeater)
    check "repeater: uplink connected" retry 45 sh -c ". /test/lib.sh; status_value uplink | grep -q connected"
    check "repeater: lease from the upstream router" retry 30 has_lease 192.168.60.
    check "repeater: 2.4 GHz access point up" retry 30 sh -c ". /test/lib.sh; status_value ap_2g | grep -q ENABLED"
    check "repeater: 5 GHz access point follows the uplink (channel 44)" retry 30 sh -c ". /test/lib.sh; status_value ap_5g | grep -q ENABLED && [ \"\$(status_value channel_5g)\" = 44 ]"
    client_test "repeater 2.4 GHz" 2437 192.168.60.
    client_test "repeater 5 GHz" 5220 192.168.60.
    check "repeater: wired host gets an upstream lease" retry 5 sh -c ". /test/lib.sh; dhcp_in wired wired0 && address_in wired wired0 | grep -q '^192.168.60.'"
    check "repeater: wired host reaches the upstream router" in_ns wired ping -c 3 -W 2 192.168.60.1
    check "repeater: jensen.local by cable" retry 3 finds_page wired wired0 "$(dut_ip)"
    check "repeater: jensen.local from the router's network" retry 3 finds_page router wlan2 "$(dut_ip)"
    memory_report
    finish
    reboot
    ;;

ssh)
    check "SSH: lease" retry 40 has_lease 192.168.50.
    dut=$(dut_ip)
    check "SSH: login after a restart" test "$(ssh_to "$dut" 'echo hello; id -u' | tr '\n' ' ')" = "hello 0 "
    check "SSH: a terminal" sh -c ". /test/lib.sh; in_ns wired env HOME=$run timeout 60 /test/dbclient -t -y -y -i /test/id root@$dut 'test -t 0 && echo a terminal' < /dev/ttyS0 2>&1 | grep 'a terminal'"
    check "SSH: welcome at login" sh -c ". /test/lib.sh; echo exit | in_ns wired env HOME=$run timeout 60 /test/dbclient -T -y -y -i /test/id root@$dut 2> /dev/null | tee $run/welcome; grep -q 'Firmware $(cat /etc/jensen-release), Linux 6' $run/welcome && grep -q 'Author: ' $run/welcome"
    check "SSH: the prompt shows the directory" sh -c ". /test/lib.sh; printf 'cd /etc\nexit\n' | ssh_to $dut 'sh -l -i 2>&1' | grep '^/etc # \|/ # /etc # '"
    check "SSH: commands get no welcome" test -z "$(ssh_to "$dut" true)"
    check "SSH: same host key as before" sh -c "! dmesg | grep -q 'new host key'"
    check "SSH: dmesg has the start from the first line" sh -c ". /test/lib.sh; ssh_to $dut dmesg > $run/dmesg; grep -q 'Linux version' $run/dmesg && grep -q 'jensen: starting' $run/dmesg"
    /usr/sbin/dropbearmulti dropbearkey -t ed25519 -f "$run/other-id" > /dev/null 2>&1
    check "SSH: another key is refused" sh -c ". /test/lib.sh; ssh_id=$run/other-id; ! ssh_to $dut true"
    other_key=$(/usr/sbin/dropbearmulti dropbearkey -y -f "$run/other-id" | grep '^ssh-ed25519' | cut -d ' ' -f 1-2)
    ssh_url=http://$dut/ssh
    check "SSH page: login" login "$dut"
    check "SSH page: shows the first key" expect_page "<td>test@test</td>" admin GET "$ssh_url"
    check "SSH page: second key added" expect_page "log in with SSH" admin POST "$ssh_url" "key=$other_key root@other" name=Mac
    check "SSH page: has its name" page_has "<td>Mac</td>"
    check "SSH: the second key logs in" sh -c ". /test/lib.sh; ssh_id=$run/other-id; ssh_to $dut true"
    check "SSH: the first key still logs in" ssh_to "$dut" true
    check "SSH page: the same key only gets a new name" expect_page "<td>Kali</td>" admin POST "$ssh_url" "key=$ssh_key" name=Kali
    check "SSH page: the old name is gone" page_lacks "test@test"
    check "SSH page: third key" expect_page "<td>Third</td>" admin POST "$ssh_url" "key=${ssh_key%a}b" name=Third
    check "SSH page: fourth key without a name" expect_page "<td>No name</td>" admin POST "$ssh_url" "key=${ssh_key%a}c"
    check "SSH page: a fifth key is refused" expect_page "Remove one first" admin POST "$ssh_url" "key=${ssh_key%a}d"
    check "SSH page: second key removed" expect_page "The key is removed" admin POST "$ssh_url/remove" slot=ssh_key_2
    check "SSH page: only that one" sh -c "grep -q '<td>Kali</td>' $run/page && ! grep -q '<td>Mac</td>' $run/page"
    check "SSH: the removed key is refused" sh -c ". /test/lib.sh; ssh_id=$run/other-id; ! ssh_to $dut true"
    check "SSH: no login with the password at first" sh -c ". /test/lib.sh; ! ssh_password $admin_password $dut true"
    check "SSH page: password turned on" expect_page "now works for SSH" admin POST "$ssh_url/password" password=on
    check "SSH: login with the password" retry 5 ssh_password "$admin_password" "$dut" true
    check "SSH: the key works as well" ssh_to "$dut" true
    check "SSH: a wrong password is refused" sh -c ". /test/lib.sh; ! ssh_password wrong-password $dut true"
    check "SSH: a pause after many wrong passwords" sh -c "dmesg | grep 'too many wrong passwords'"
    check "SSH: not even the right password in the pause" sh -c ". /test/lib.sh; ! ssh_password $admin_password $dut true"
    check "SSH: the key works in the pause" ssh_to "$dut" true
    check "SSH: the web page works in the pause" login "$dut"
    sleep 32
    check "SSH: the password works after the pause" ssh_password "$admin_password" "$dut" true
    check "SSH page: password turned off" expect_page "Only the keys can log in now" admin POST "$ssh_url/password" password=off
    check "SSH: the password is refused again" sh -c ". /test/lib.sh; ! ssh_password $admin_password $dut true"
    check "SSH: the key works to the end" retry 3 ssh_to "$dut" true
    check "SSH: the host key is not shown" sh -c "! jensen config | grep -q ssh_host_key"
    check "SSH: firmware sent" sh -c ". /test/lib.sh; ssh_to $dut 'cat > /run/upload/firmware.bin' < /test/damaged.bin"
    check "SSH: damaged image is refused" sh -c ". /test/lib.sh; ssh_to $dut 'jensen upgrade' | grep -q invalid"
    check "SSH: firmware sent again" sh -c ". /test/lib.sh; ssh_to $dut 'cat > /run/upload/firmware.bin' < /test/other.bin"
    finish
    ssh_to "$dut" 'jensen upgrade'
    ;;

stock-restore | stock-install)
    # jensen-install from a root shell, with the flash split as by the stock
    # firmware: first another firmware over ours, then ours over the other.
    file=foreign.bin
    [ "$scenario" = stock-restore ] || file=upgrade.bin
    check "installer: finds the flash" sh -c "/test/jensen-install check /test/$file > $run/install.out; cat $run/install.out; grep -q '^OK, nothing' $run/install.out"
    sed 's/^/TEST INFO: /' "$run/install.out"
    check "installer: damaged image is refused" sh -c "/test/jensen-install write /test/damaged.bin | tee $run/check.txt; grep -q 'nothing was written.*not valid: Bad' $run/check.txt"
    check "installer: RAM image is refused" sh -c "/test/jensen-install write /test/ram.bin | tee $run/check.txt; grep -q 'nothing was written.*not valid: BadSignature' $run/check.txt"
    cp /test/jensen-install "/test/$file" /tmp/
    finish
    /tmp/jensen-install write "/tmp/$file"
    ;;

after-stock)
    check "after the installer: started from flash" test "$(status_value start)" = flash
    check "after the installer: right version" test "$(cat /etc/jensen-release)" = "$(cat /test/upgrade.version)"
    check "after the installer: lease" retry 40 has_lease 192.168.50.
    finish
    reboot
    ;;

restore)
    # Back to another firmware from the web interface.
    check "restore: lease" retry 40 has_lease 192.168.50.
    dut=$(dut_ip)
    fetch setup GET "http://$dut/"
    fetch setup POST "http://$dut/setup" "pw=$admin_password" "pw2=$admin_password"
    check "restore: password set" expect_page "Status" setup GET "http://$dut/"
    check "restore: other firmware is accepted" expect_page "Other firmware" setup POST "http://$dut/upgrade" firmware=@/test/foreign.bin
    finish
    web setup POST "http://$dut/upgrade/confirm" > /dev/null
    ;;

upgrade)
    check "SSH: the upgrade was installed" test "$(cat /etc/jensen-release)" = "$(cat /test/other.version)"
    check "upgrade: lease" retry 40 has_lease 192.168.50.
    dut=$(dut_ip)
    check "upgrade: login" login "$dut"
    check "upgrade: damaged image is refused" expect_page "not a valid firmware" admin POST "http://$dut/upgrade" firmware=@/test/damaged.bin
    check "upgrade: valid image is accepted" expect_page "Confirm upgrade" admin POST "http://$dut/upgrade" firmware=@/test/upgrade.bin
    finish
    web admin POST "http://$dut/upgrade/confirm" > /dev/null
    ;;

after-upgrade)
    check "upgrade: new version running" test "$(cat /etc/jensen-release)" = "$(cat /test/upgrade.version)"
    check "upgrade: settings kept" test "$(config_value wifi_ssid)" = "$wifi_ssid"
    check "after upgrade: lease" retry 40 has_lease 192.168.50.
    dut=$(dut_ip)
    check "after upgrade: login" login "$dut"
    check "web: factory reset needs confirmation" expect_page "Tick the box" admin POST "http://$dut/reset"
    finish
    web admin POST "http://$dut/reset" confirm=yes > /dev/null
    ;;

cut)
    # The host cuts the power in the middle of this upgrade.
    check "power cut: lease" retry 40 has_lease 192.168.50.
    dut=$(dut_ip)
    check "power cut: login" login "$dut"
    check "power cut: image is accepted" expect_page "Confirm upgrade" admin POST "http://$dut/upgrade" firmware=@/test/other.bin
    finish
    web admin POST "http://$dut/upgrade/confirm" > /dev/null
    ;;

rescue-rootfs | rescue-cut)
    rescue_test rootfs
    rescue_install
    ;;

after-rescue)
    check "after rescue: normal start" test "$(status_value start)" = flash
    check "after rescue: new version running" test "$(cat /etc/jensen-release)" = "$(cat /test/upgrade.version)"
    check "after rescue: settings kept" test "$(config_value wifi_ssid)" = "$wifi_ssid"
    check "after rescue: lease" retry 40 has_lease 192.168.50.
    check "after rescue: login" login "$(dut_ip)"
    finish
    reboot
    ;;

crash)
    # Restarts without telling init, like a crash.
    check "crash: normal start" test "$(status_value start)" = flash
    finish
    reboot -f
    ;;

rescue-crashes)
    rescue_test crashes
    check "rescue: login with the saved password" login 192.168.1.250
    finish
    web admin POST http://192.168.1.250/reboot > /dev/null
    ;;

after-crashes)
    check "after crashes: normal start again" test "$(status_value start)" = flash
    check "after crashes: lease" retry 40 has_lease 192.168.50.
    finish
    reboot
    ;;

same-name)
    # Repeater mode with the name and password of the router.
    page=http://192.168.1.250
    check "same name: page without a router" retry 30 is fallback_ip 192.168.1.250
    check "same name: wired host gets an address" retry 5 sh -c ". /test/lib.sh; dhcp_in wired wired0 && address_in wired wired0 | grep -q '^192.168.1.'"
    fetch admin GET $page/
    fetch admin POST $page/setup "pw=$admin_password" "pw2=$admin_password"
    check "repeater: the Router page comes first" page_has "^Location: /uplink"
    check "repeater: the mode is shown" expect_page "<span>Repeater</span>" admin GET $page/uplink
    check "repeater: menu with Wi-Fi" page_has 'href="/wifi"'
    check "repeater: WPS for the router" page_has "Press the WPS button on the router"
    check "same name: off at first" page_has 'value="off" checked'
    check "same name: own Wi-Fi settings saved" expect_page "Saved" admin POST $page/wifi \
        "ssid=$wifi_ssid" "key=$wifi_key" wifi_2g=on wifi_5g=on channel_2g=6 channel_5g=36 wps=on country=NO
    sleep 4
    check "same name: login" retry 10 sh -c ". /test/lib.sh; dhcp_in wired wired0; login 192.168.1.250"
    check "same name: turned on" expect_page "Saved" admin POST $page/repeater same=on
    check "same name: shown as turned on" page_has 'value="on" checked'
    sleep 4
    check "same name: login again" retry 10 sh -c ". /test/lib.sh; dhcp_in wired wired0; login 192.168.1.250"
    check "same name: wrong password of the router" expect_page "gets the name and password of the router" admin POST $page/uplink \
        "ssid=$uplink_ssid" key=wrong-password band=5g
    sleep 4
    check "same name: the router refuses it" retry 40 is uplink refused
    check "same name: not used with a wrong password" is same_as_router no
    client_start "$wifi_ssid" "$wifi_key" 2437
    check "same name: phone finds our own name" retry 30 client_connected
    client_stop
    check "same name: page is back on 192.168.1.250" retry 10 sh -c ". /test/lib.sh; dhcp_in wired wired0; login 192.168.1.250"
    check "same name: right password" expect_page "Saved" admin POST $page/uplink "ssid=$uplink_ssid" "key=$uplink_key" band=5g
    sleep 4
    check "same name: router connected" retry 45 is uplink connected
    check "same name: in use" retry 10 is same_as_router yes
    check "same name: lease from the router" retry 30 has_lease 192.168.60.
    client_start "$uplink_ssid" "$uplink_key" 2437
    check "same name: phone joins with the password of the router" retry 30 client_connected
    check "same name: phone gets a lease" sh -c ". /test/lib.sh; dhcp_in client wlan3 && address_in client wlan3 | grep '^192.168.60.'"
    check "same name: phone reaches the router" in_ns client ping -c 3 -W 2 192.168.60.1
    client_stop
    check "same name: 5 GHz follows the router" retry 30 is ap_5g ENABLED
    check "same name: still connected to the router" is uplink_channel 44
    check "same name: login on the new address" retry 5 sh -c ". /test/lib.sh; dhcp_in wired wired0; login $(dut_ip)"
    check "same name: shown on the status page" page_has "$uplink_ssid, the same as the router"
    check "same name: explained on the Wi-Fi page" expect_page "while it is connected" admin GET "http://$(dut_ip)/wifi"

    router_off
    sed -i 's/^channel=.*/channel=40/' "$run/router-hostapd.conf"
    router_on > /dev/null
    check "router on another channel: connected" retry 60 is uplink_channel 40
    check "router on another channel: 5 GHz follows" retry 30 is channel_5g 40
    check "router on another channel: 5 GHz is up" retry 10 is ap_5g ENABLED
    check "router on another channel: 2.4 GHz is up" is ap_2g ENABLED
    check "router on another channel: no errors" sh -c "! dmesg | grep 'access point: '"

    router_off
    check "router gone: noticed" retry 30 sh -c ". /test/lib.sh; ! is uplink connected"
    check "router gone: the name stays for a while" is same_as_router yes
    check "router gone: our own name after two minutes" retry 80 is same_as_router no
    client_start "$wifi_ssid" "$wifi_key" 2437
    check "router gone: phone finds our own name" retry 30 client_connected
    client_stop
    router_on > /dev/null
    check "router back: connected" retry 60 is uplink connected
    check "router back: same name again" retry 10 is same_as_router yes
    check "router back: 5 GHz is up again" retry 30 is ap_5g ENABLED
    check "router back: 2.4 GHz is up again" retry 10 is ap_2g ENABLED
    memory_report
    finish
    reboot
    ;;

wifi-setup)
    # First start in client mode with neither a cable nor a known router.
    check "no cable: network of the stock firmware" test "$(config_value wifi_ssid)" = "$stock_ssid"
    wifi_only "$stock_ssid" "$stock_key"
    check "no cable: first visit asks for a password" expect_page "Welcome" admin GET http://192.168.1.250/
    check "no cable: no warning about the password" sh -c "! grep -q 'anyone can look up' $run/page"
    fetch admin POST http://192.168.1.250/setup "pw=$admin_password" "pw2=$admin_password"
    check "no cable: password set and logged in" expect_page "Status" admin GET http://192.168.1.250/
    check "no cable: uplink with a wrong password saved" expect_page "Saved" admin POST http://192.168.1.250/uplink \
        "ssid=$uplink_ssid" key=wrong-password band=5g
    check "client: access point is off" retry 10 sh -c ". /test/lib.sh; status_value ap_2g | grep -q off"
    check "client: access point comes back without a connection" retry 80 sh -c ". /test/lib.sh; status_value ap_2g | grep -q ENABLED"
    wifi_only "$stock_ssid" "$stock_key"
    check "no cable: login" login 192.168.1.250
    check "no cable: right password saved" expect_page "Saved" admin POST http://192.168.1.250/uplink \
        "ssid=$uplink_ssid" "key=$uplink_key" band=5g
    check "client: uplink connected" retry 45 sh -c ". /test/lib.sh; status_value uplink | grep -q connected"
    check "client: lease from the upstream router" retry 30 has_lease 192.168.60.
    check "client: access point is off again" sh -c ". /test/lib.sh; status_value ap_2g | grep -q off"
    finish
    reboot
    ;;

rescue-wifi)
    wifi_only Jensen-Rescue "$stock_key"
    check "rescue: web page explains rescue mode over Wi-Fi" expect_page "Rescue mode" admin GET http://192.168.1.250/
    check "rescue: login over Wi-Fi" login 192.168.1.250
    check "rescue: valid image is accepted over Wi-Fi" expect_page "Confirm upgrade" admin POST http://192.168.1.250/upgrade firmware=@/test/upgrade.bin
    memory_report
    finish
    web admin POST http://192.168.1.250/upgrade/confirm > /dev/null
    ;;

after-wifi)
    check "after rescue: normal start" test "$(status_value start)" = flash
    check "after rescue: new version running" test "$(cat /etc/jensen-release)" = "$(cat /test/upgrade.version)"
    check "after rescue: Wi-Fi name kept" test "$(config_value wifi_ssid)" = "$stock_ssid"
    check "after rescue: uplink connected" retry 45 sh -c ". /test/lib.sh; status_value uplink | grep -q connected"
    finish
    reboot
    ;;

rescue-dies)
    # Rescue mode crashes right after its Wi-Fi has started.
    check "rescue: Wi-Fi is on" retry 20 sh -c ". /test/lib.sh; status_value ap_2g | grep -q ENABLED"
    finish
    reboot -f
    ;;

rescue-silent)
    rescue_test button
    check "rescue: no Wi-Fi after a crash with Wi-Fi" sh -c ". /test/lib.sh; status_value ap_2g | grep -q off"
    finish
    reboot
    ;;

rescue-button)
    rescue_test button
    check "rescue: Wi-Fi is on" retry 20 sh -c ". /test/lib.sh; status_value ap_2g | grep -q ENABLED"
    check "rescue: wired host still reaches the router" in_ns wired ping -c 3 -W 2 192.168.1.250
    finish
    reboot
    ;;

ram)
    # The whole system from RAM on a router with other firmware in the flash.
    check "RAM: started from RAM" test "$(status_value start)" = ram
    check "RAM: without the firmware of the 5 GHz radio" test ! -e /lib/firmware
    check "RAM: lease" retry 40 has_lease 192.168.50.
    dut=$(dut_ip)
    check "RAM: page says that nothing is written" expect_page "Nothing is written" setup GET "http://$dut/"
    fetch setup POST "http://$dut/setup" "pw=$admin_password" "pw2=$admin_password"
    check "RAM: password set and logged in" expect_page "Status" setup GET "http://$dut/"
    check "RAM: Wi-Fi settings accepted" expect_page "Saved" setup POST "http://$dut/wifi" \
        "ssid=$wifi_ssid" "key=$wifi_key" wifi_2g=on wifi_5g=on channel_2g=6 channel_5g=36 wps=on country=NO
    # The network restarts a moment after the reply.
    sleep 4
    check "RAM: lease again after the change" retry 40 has_lease 192.168.50.
    check "RAM: 2.4 GHz access point up" retry 30 sh -c ". /test/lib.sh; status_value ap_2g | grep -q ENABLED"
    check "RAM: 5 GHz access point up" retry 30 sh -c ". /test/lib.sh; status_value ap_5g | grep -q ENABLED"
    client_test "RAM 2.4 GHz" 2437 192.168.50.
    memory_report
    finish
    # Past the point where a normal start is noted in the flash.
    sleep 70
    reboot
    ;;

ram-install)
    check "RAM: settings are gone after a restart" test "$(config_value admin_set)" = no
    check "RAM: lease" retry 40 has_lease 192.168.50.
    dut=$(dut_ip)
    fetch setup GET "http://$dut/"
    fetch setup POST "http://$dut/setup" "pw=$admin_password" "pw2=$admin_password"
    check "RAM: password set" expect_page "Status" setup GET "http://$dut/"
    check "RAM: valid image is accepted" expect_page "Confirm upgrade" setup POST "http://$dut/upgrade" firmware=@/test/upgrade.bin
    finish
    web setup POST "http://$dut/upgrade/confirm" > /dev/null
    ;;

after-install)
    check "after install: started from flash" test "$(status_value start)" = flash
    check "after install: new version running" test "$(cat /etc/jensen-release)" = "$(cat /test/upgrade.version)"
    check "after install: default settings" test "$(config_value admin_set)" = no
    check "after install: lease" retry 40 has_lease 192.168.50.
    check "after install: first visit asks for a password" expect_page "Welcome" fresh GET "http://$(dut_ip)/"
    finish
    reboot
    ;;

hardware)
    # The mode is not fixed in this boot: the switch decides, as on the device.
    # The router is on 2.4 GHz, so one radio has to be client and access point.
    router="2g wpa $(printf %s "$uplink_ssid" | hexdump -v -e '/1 "%02x"')"
    check "switch: access point" is switch ap
    check "switch: lease from the wired router" retry 40 has_lease 192.168.50.
    dut=$(dut_ip)
    fetch admin GET "http://$dut/"
    fetch admin POST "http://$dut/setup" "pw=$admin_password" "pw2=$admin_password"
    check "status: position of the switch" expect_page "Mode switch</td><td>Access point" admin GET "http://$dut/"
    check "status: button not used" page_has "Not pressed since the start"
    check "status: cable" page_has "Cable connected"
    check "status: no devices yet" page_has "No devices are on"
    check "lights: Wi-Fi is on" retry 10 is led_wlan on
    check "lights: 2.4 GHz is on" retry 10 is led_wlan-2ghz on
    check "lights: 5 GHz is on" retry 10 is led_wlan-5ghz on
    check "lights: LAN follows the cable" is led_lan cable
    check "lights: WPS is off" is led_wps off
    check "status: lights that are on" expect_page 'Wi-Fi light</td><td><b class="dot on"></b>On</td>' admin GET "http://$dut/"
    check "status: no more words than that" page_lacks flickers

    client_start Jensen-Setup jensen-setup 2437
    check "status: phone joins" retry 30 client_connected
    check "status: phone is in the list" retry 5 expect_page "$(in_ns client cat /sys/class/net/wlan3/address)</td><td>2.4 GHz" admin GET "http://$dut/"
    check "search: starts" expect_page "Searching for networks" admin POST "http://$dut/scan"
    check "search: the page waits for the list" expect_page "Searching for networks" admin GET "http://$dut/uplink"
    check "search: finds the router" retry 10 expect_page "$router" admin GET "http://$dut/uplink"
    check "search: 2.4 GHz access point is back" retry 5 is ap_2g ENABLED
    check "search: 5 GHz access point is back" retry 5 is ap_5g ENABLED
    check "search: phone is connected afterwards" retry 15 client_connected
    client_stop
    check "router: password is needed" expect_page "Type the password" admin POST "http://$dut/uplink" "net=$router" key=
    check "router: nonsense is refused" expect_page "Choose a network" admin POST "http://$dut/uplink" "net=2g wpa zz" key=12345678
    check "router: saved from the list" expect_page "Saved" admin POST "http://$dut/uplink" "net=$router" "key=$uplink_key"
    check "router: right name" test "$(config_value uplink_ssid)" = "$uplink_ssid"
    check "router: right band" test "$(config_value uplink_band)" = 2g
    # The network restarts a moment after the reply.
    sleep 4
    check "router: not used as access point" is network ap

    # From here on the cable goes to a plain host.
    kill "$(cat "$run/wired-udhcpd.pid")"
    sleep 1
    check "the wired router is gone" sh -c "! ps | grep -q '[w]ired-udhcpd.conf'"
    move_switch repeater
    check "switch: repeater" retry 10 is mode repeater
    check "repeater 2.4 GHz: router connected" retry 45 is uplink connected
    check "repeater 2.4 GHz: lease from the router" retry 30 has_lease 192.168.60.
    check "repeater 2.4 GHz: access point on the router's channel" retry 30 is channel_2g 11
    check "repeater 2.4 GHz: access point up" retry 30 is ap_2g ENABLED
    check "lights: Wi-Fi is on when connected" retry 5 is led_wlan on
    client_start Jensen-Setup jensen-setup 2462
    check "repeater 2.4 GHz: phone joins" retry 30 client_connected
    check "repeater 2.4 GHz: phone gets a lease from the router" sh -c ". /test/lib.sh; dhcp_in client wlan3 && address_in client wlan3 | grep -q '^192.168.60.'"
    check "repeater 2.4 GHz: phone reaches the router" in_ns client ping -c 3 -W 2 192.168.60.1
    check "repeater 2.4 GHz: phone finds jensen.local" retry 3 finds_page client wlan3 "$(dut_ip)"
    client_stop
    check "repeater 2.4 GHz: wired host gets a lease" retry 5 sh -c ". /test/lib.sh; dhcp_in wired wired0 && address_in wired wired0 | grep -q '^192.168.60.'"
    dut=$(dut_ip)
    check "repeater 2.4 GHz: login" login "$dut"
    check "status: connected to the router" expect_page "Connected to $uplink_ssid, channel 11" admin GET "http://$dut/"
    check "search: starts in repeater mode" expect_page "Searching for networks" admin POST "http://$dut/scan"
    check "search: finds the router in repeater mode" retry 10 expect_page "$router" admin GET "http://$dut/uplink"
    check "search: still connected" retry 10 is uplink connected

    check "router: wrong password saved" expect_page "Saved. The device is connecting" admin POST "http://$dut/uplink" "net=$router" key=wrong-password
    sleep 4
    check "lights: Wi-Fi blinks without a connection" retry 15 is led_wlan blinking
    check "router: refusal is noticed" retry 40 is uplink refused
    check "router: page is back on 192.168.1.250" retry 10 sh -c ". /test/lib.sh; dhcp_in wired wired0; login 192.168.1.250"
    check "router: page tells about the refusal" expect_page "refused the connection" admin GET http://192.168.1.250/uplink
    check "jensen.local: fixed address without the router" retry 3 finds_page wired wired0 192.168.1.250
    for i in 1 2 3; do in_ns router /test/jensen-tool mdns wlan2 jensen listen; done > "$run/news" 2> /dev/null &
    check "router: right password saved" expect_page "Saved. The device is connecting" admin POST http://192.168.1.250/uplink "net=$router" "key=$uplink_key"
    check "router: page tells about jensen.local" page_has 'Open <a href="http://jensen.local/">'
    sleep 4
    check "router: connected again" retry 45 is uplink connected
    check "router: lease again" retry 30 has_lease 192.168.60.
    check "jensen.local: tells everyone about the new address" retry 5 grep -qx "$(status_value ip)" "$run/news"

    # The name of the router on the same radio and channel as the router.
    router_mac=$(in_ns router cat /sys/class/net/wlan2/address)
    jensen set wifi_same=on > /dev/null
    sleep 3
    check "same name 2.4 GHz: router connected" retry 45 is uplink connected
    check "same name 2.4 GHz: in use" retry 10 is same_as_router yes
    check "same name 2.4 GHz: access point up" retry 30 is ap_2g ENABLED
    sleep 10
    check "same name 2.4 GHz: connected to the router and not to itself" sh -c "/test/jensen-tool ctrl /run/wpa_supplicant/sta STATUS | grep '^bssid=$router_mac'"
    check "same name 2.4 GHz: still connected" is uplink connected
    jensen set wifi_same=off > /dev/null
    sleep 3
    check "same name 2.4 GHz: own name again" retry 45 is uplink connected
    check "same name 2.4 GHz: turned off" is same_as_router no

    # Another name, for a second device on the same network.
    jensen set hostname=loft > /dev/null
    sleep 3
    move_switch client
    check "switch: client" retry 10 is network client
    check "client 2.4 GHz: router connected" retry 45 is uplink connected
    check "client 2.4 GHz: lease from the router" retry 30 has_lease 192.168.60.
    check "client 2.4 GHz: access points are off" is ap_2g off
    check "client 2.4 GHz: wired host gets a lease" retry 5 sh -c ". /test/lib.sh; dhcp_in wired wired0 && address_in wired wired0 | grep -q '^192.168.60.'"
    check "loft.local: the new name" retry 3 finds_page router wlan2 "$(status_value ip)" loft
    check "loft.local: the old name is gone" test "$(in_ns router /test/jensen-tool mdns wlan2 jensen a)" = silence
    jensen set hostname=jensen > /dev/null
    sleep 3
    check "client 2.4 GHz: router connected again" retry 45 is uplink connected
    check "search: works in client mode" sh -c ". /test/lib.sh; jensen scan; sleep 9; retry 5 sh -c 'jensen networks | grep -q \"net=$router\"'"

    move_switch ap
    check "switch: access point again" retry 10 is network ap
    check "switch: access points are back" retry 30 is ap_5g ENABLED
    check "button: page on 192.168.1.250" retry 15 sh -c ". /test/lib.sh; dhcp_in wired wired0; login 192.168.1.250"
    press_button 300
    check "button: short press starts WPS" retry 5 is wps active
    check "lights: WPS blinks" retry 5 is led_wps blinking
    check "status: button was pressed" expect_page "Pressed [0-9]* s ago" admin GET http://192.168.1.250/
    check "log: shows what happened" expect_page "network: repeater mode" admin GET http://192.168.1.250/log
    check "log: not the whole kernel log" sh -c "! grep -q 'Linux version' $run/page"
    check "log: everything" expect_page "Linux version" admin GET "http://192.168.1.250/log?all"
    check "log: file" expect_page "network: client mode" admin GET http://192.168.1.250/log.txt
    check "log: file has the status" page_has "^switch=ap"
    check "log: no passwords or network names" sh -c "! grep -q '$uplink_key\|$uplink_ssid\|$admin_password\|jensen-setup' $run/page"
    check "log: needs a login" sh -c ". /test/lib.sh; rm -f $run/bad.jar; web bad GET http://192.168.1.250/log.txt | grep -q '^HTTP 303'"
    check "web: tells when it has restarted" expect_page "$(cat /proc/sys/kernel/random/boot_id)" bad GET http://192.168.1.250/alive
    memory_report
    finish
    # Ten seconds is a factory reset, and the machine restarts.
    press_button 12000
    ;;

after-reset)
    check "reset: no password" test "$(config_value admin_set)" = no
    check "reset: setup network is back" test "$(config_value wifi_ssid)" = Jensen-Setup
    check "reset: lease" retry 40 has_lease 192.168.50.
    dut=$(dut_ip)
    check "reset: first visit asks for a password again" expect_page "Welcome" fresh GET "http://$dut/"
    finish
    reboot
    ;;

*)
    fail "unknown scenario $scenario"
    finish
    reboot
    ;;
esac

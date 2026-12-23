# Jensen AL2400AC firmware

New firmware for the Jensen AirLink AL2400AC Wi-Fi extender (also sold as
Edimax EW7336RPC). Download one file and upload it in the web page of the
device. You need nothing but a web browser.

This is an unofficial project. It is not made or supported by Jensen or Edimax.

## [Download version 0.4.0](https://github.com/Frema01/jensen-al2400ac/raw/main/download/jensen-al2400ac-0.4.0.bin)

## Before you start

- It is only for the AL2400AC, model ID `RN67`.
- **It can brick your device.** Read [If something goes wrong](#if-something-goes-wrong)
  first.
- It has run on one real device, as an access point with a cable. Client and
  repeater mode, the mode switch, WPS and the reset button have only been tested
  in a simulator.
- Uploading from the original Jensen page has not been tried on a device yet, and
  that page does not check the file.
- The original firmware is not included here. Back it up first if you can.

## Install

1. Download the file above. Do not open or unpack it.
2. Open the web page of the device. Use the address your router gave it, or
   <http://192.168.1.250/>.
3. Upload the file on the firmware upgrade page. Do not switch the power off.
4. Wait five minutes. If nothing happens, switch the power off and on.
5. Join the same Wi-Fi as before, with the same password. Open
   <http://jensen.local/> and choose an admin password.
6. Set your country under **Wi-Fi**. The default is `NO` (Norway).

## Choose what it does

Use the switch on the device:

| Switch | What it does |
| --- | --- |
| **Access point** | The cable goes to your router, and the device makes Wi-Fi. |
| **Repeater** | The device joins your Wi-Fi and passes it on, with Wi-Fi and cable. |
| **Client** | The device joins your Wi-Fi and passes it on with the cable only. |

An access point needs no more setup. For repeater and client:

1. Move the switch, join the Wi-Fi of the device or use a cable, and open
   <http://jensen.local/>.
2. Open **Router**, press **Search for networks**, choose yours and type its
   password.
3. The Wi-Fi light blinks while the device connects and stays on when it is
   connected.

As a repeater, the device can have its own Wi-Fi name, or the same name and
password as your router. Choose that under **Router** too. You can set all of this
before you move the switch.

## Upgrade later

Download the new file and upload it under **System** in the web page. The file is
checked before it is written, and your settings are kept.

## If something goes wrong

- **You cannot find the web page:** <http://jensen.local/> works on the Wi-Fi of
  the device, by cable and from the network of your router. If your phone or
  computer does not know such names, look for `jensen` in the list of devices on
  your router. Without a router the address is <http://192.168.1.250/>.
- **Lost password or wrong settings:** hold reset for ten seconds. This erases all
  settings.
- **Damaged firmware:** the device starts in rescue mode by itself. Join
  `Jensen-Rescue` with your usual Wi-Fi password, or use one of the addresses
  above, and upload a firmware.
- **It does not start at all:** see [Recovery with the bootloader](#recovery-with-the-bootloader).

## Features

- Access point, client and repeater mode
- 2.4 GHz and 5 GHz (802.11ac) at the same time, WPA2, WPS button
- Web interface with status of the switch, button, lights and connected devices
- Pages and menu follow the switch, so you only see what is in use
- Search for networks nearby, and a log to look for faults
- As a repeater: its own Wi-Fi name, or the same as the router
- Upgrades are checked before they are written and read back afterwards
- Rescue mode with its own web page if the firmware is damaged
- SSH with up to four Ed25519 keys, and with the admin password if you turn it on

## More technical

You do not need this for normal use.

### Try it without installing

The RAM image, [jensen-al2400ac-ram-0.4.0.bin](https://github.com/Frema01/jensen-al2400ac/raw/main/download/jensen-al2400ac-ram-0.4.0.bin),
runs without touching the flash. The old firmware is back when the power is
switched off. It has 2.4 GHz only.

1. Connect the Ethernet port to your network and give your computer the extra
   address 192.168.1.10/24.
2. Hold reset, switch the power on, and let go after five seconds.
3. Send the file:

   ```sh
   curl -T jensen-al2400ac-ram-0.4.0.bin tftp://192.168.1.6/
   ```

If it works, upload the normal `.bin` file under **System**.

### Recovery with the bootloader

If the device does not start at all, do steps 1 and 2 above and send the normal
`.bin` file, or the original firmware, to 192.168.1.6 in the same way. The
bootloader answers there on a real device, but writing the firmware this way has
only been tested in a simulator.

Never send the bootloader an image that starts with `BOOT`. It overwrites the
bootloader. This firmware never writes to the bootloader, its settings, the
radio calibration or the original settings.

### SSH

Make a key on your computer if you do not have one:

```sh
ssh-keygen -t ed25519
```

Paste the contents of `id_ed25519.pub` under **SSH** in the web page. There is room
for four keys, one for each computer. Then:

```sh
ssh root@jensen.local
```

You can also turn on login with the admin password there. It is off from the start.
After five wrong passwords there is a pause.

To upgrade over SSH:

```sh
ssh root@jensen.local 'cat > /run/upload/firmware.bin' < jensen-al2400ac-0.4.0.bin
ssh root@jensen.local jensen upgrade
```

### Known limits

- There is no room for a spare kernel. If the power fails while the kernel is
  written, only the bootloader's recovery helps.
- Client and repeater mode do not pass on IPv6, mDNS or SSDP.
- Two of these devices on one network need different names. Over SSH:
  `jensen set hostname=NAME`
- The web interface uses plain HTTP. Use it on your own network only.

### Build it yourself

See [DEVELOPERS.md](DEVELOPERS.md) for building, tests, hardware and flash layout.

## License

GPL-2.0, see [LICENSE](LICENSE). The programs it is built with have their own
licenses, see [licenses](licenses/README.md). The source code of everything is in
`jensen-al2400ac-0.4.0-source.tar` in the
[release](https://github.com/Frema01/jensen-al2400ac/releases/tag/v0.4.0).

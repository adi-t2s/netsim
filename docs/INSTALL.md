# Installing netsim on the TP-Link TL-MR6400 v7

Two steps: flash OpenWrt with netsim built in (once), then update netsim over SSH when it changes.

Sources checked on 4 Dec 2026: OpenWrt's device definition for the v7 (`target/linux/ramips/image/mt76x8.mk`,
added in openwrt/openwrt PR 21542 as "the same as the v5 with double the RAM and flash"), and the TFTP
recovery values on the OpenWrt wiki page for the v5 (`toh/tp-link/tl-mr6400_v5`). There is no wiki page for the v7.

## 0. Before you start

- Download TP-Link's own firmware for the **TL-MR6400 v7** from TP-Link's support site, so you have a way back.
  Restoring it uses the same TFTP method. Some TP-Link images must have their bootloader part removed first;
  check this before you rely on it.
- You need an Ethernet cable and, if the Mac has no Ethernet port, a USB-Ethernet adapter.
- Note the SIM's APN if you want to use the 4G modem later.

## 1. Build the firmware

```bash
orb -m netsim-build ./image/build.sh
```

This writes two images to `image/out/`:

| File | Use |
| --- | --- |
| `…-squashfs-tftp-recovery.bin` | First install, from TP-Link firmware |
| `…-squashfs-sysupgrade.bin` | Later firmware updates from OpenWrt (`sysupgrade`) |

netsim and everything it needs are built in. On first boot it generates its API token and starts.
`NETSIM=0` builds the same image without netsim.

## 2. Flash it (TFTP recovery)

The TP-Link web page cannot install OpenWrt. The bootloader fetches the image over TFTP when the router is
powered on with the reset button held.

| Setting | Value |
| --- | --- |
| TFTP server (the Mac) | `192.168.0.225`, mask `255.255.255.0` |
| File name | `tp_recovery.bin` |
| Router during recovery | `192.168.0.2` |

1. Set the Mac's Ethernet adapter to a manual address: System Settings → Network → the adapter → Details →
   TCP/IP → Configure IPv4: Manually, IP `192.168.0.225`, subnet mask `255.255.255.0`.
2. Serve the image with macOS's built-in TFTP server:

   ```bash
   sudo mkdir -p /private/tftpboot
   ```
   ```bash
   sudo cp image/out/openwrt-ramips-mt76x8-tplink_tl-mr6400-v7-squashfs-tftp-recovery.bin /private/tftpboot/tp_recovery.bin
   ```
   ```bash
   sudo launchctl load -F /System/Library/LaunchDaemons/tftp.plist
   ```
3. Connect the Mac to one of the router's LAN ports. Hold the reset button, power the router on, and keep
   holding for 8–10 seconds.
4. The router downloads the image; the power light flashes for about 3 minutes, then it reboots into OpenWrt.
   Do not unplug it during this time.
5. Turn the TFTP server off and set the Mac's Ethernet back to DHCP:

   ```bash
   sudo launchctl unload /System/Library/LaunchDaemons/tftp.plist
   ```

## 3. First login

OpenWrt's LAN is `192.168.1.1` and hands out addresses by DHCP. Root has no password at first.

```bash
ssh root@192.168.1.1
```

On the router: set a password with `passwd`, then read the netsim token with `uci get netsim.main.token`.

If SSH warns that the host key changed (because something else used `192.168.1.1` before), remove the old key:

```bash
ssh-keygen -R 192.168.1.1
```

The panel and API are at `http://192.168.1.1:8080/` from the LAN side only. Check them with:

```bash
curl http://192.168.1.1:8080/api/v1/health
```

## 4. Give it an internet connection

netsim impairs traffic that goes through the router, so the router needs an uplink.

- **Ethernet (simplest first test):** OpenWrt uses one of the four ports as WAN (switch port 3 in OpenWrt's
  config; on the case it is usually the port marked LAN/WAN). Plug it into your home router. If your home
  network also uses `192.168.1.x`, change the router's LAN address first, or the two networks clash.
- **4G modem:** needs a `qmi` interface with your operator's APN, set up once as in
  [Internet uplinks](#internet-uplinks-ethernet-wan-and-cellular) below.
- **Wi-Fi** is off on a fresh OpenWrt. Test from a device on a LAN port, or turn Wi-Fi on once as in
  [Wi-Fi](#wi-fi) below.

## Wi-Fi

A fresh OpenWrt has the radio's access point disabled. netsim's Wi-Fi actions (kick a client, transmit power,
restart Wi-Fi; `docs/API.md`, "Wi-Fi") need it up, and answer `409 wifi_unavailable` until it is. netsim never
changes the wireless configuration itself: turning Wi-Fi on is your one-time setting, and it survives reboots
and netsim updates.

On the router (`ssh root@192.168.1.1`), with your own network name, password and two-letter country code
(the country sets the legal channels and maximum power; without it OpenWrt uses `00`, the most restrictive):

```sh
uci set wireless.radio0.country='DE'
uci set wireless.default_radio0.ssid='netsim-test'
uci set wireless.default_radio0.encryption='psk2'
uci set wireless.default_radio0.key='choose-a-password'
uci set wireless.default_radio0.disabled='0'
uci commit wireless
wifi reload
```

Check it with `wifi status` (`"up": true` and an interface such as `phy0-ap0`) or `GET /api/v1/wifi`. The access
point joins the LAN bridge, so Wi-Fi devices get the same impairments as wired ones. The TL-MR6400 has one
2.4 GHz radio (`radio0`, `phy0`), 20 dBm maximum.

To turn Wi-Fi off again: `uci set wireless.default_radio0.disabled='1'; uci commit wireless; wifi reload`.

The Wi-Fi features are `hardware-pending` until their test (`rig/test_wifi_hw.py`) has passed on the router.

## Internet uplinks (Ethernet WAN and cellular)

netsim's uplink actions (`docs/API.md`, "Uplink": use Ethernet or 4G only, automatic failover, cut one uplink,
restart the modem, force 4G/3G) only switch things at runtime. The interfaces themselves are your one-time
configuration: netsim never edits `/etc/config/network` or the firewall (S11). Until an uplink is set up, its
actions answer `409 uplink_unavailable` with a message saying what is missing.

**Ethernet WAN** is `wan` (and `wan6`) on switch port 3 (`eth0.2`), DHCP, out of the box. Nothing to do.

**Cellular.** You need a SIM and your operator's APN. On the router (`ssh root@192.168.1.1`):

```sh
# The cellular interface, named wwan (netsim.main.cell_iface). The modem's control device is /dev/cdc-wdm0.
uci set network.wwan=interface
uci set network.wwan.proto='qmi'
uci set network.wwan.device='/dev/cdc-wdm0'
uci set network.wwan.apn='your.operator.apn'
uci set network.wwan.pdptype='ip'          # IPv4; ipv4v6 if your operator supports it
uci set network.wwan.auth='none'           # or pap/chap with username/password, if the operator needs them
#uci set network.wwan.pincode='1234'       # only if the SIM has a PIN
# Route metrics: the lower one is used while both are up; the other takes over when it goes down (failover).
uci set network.wan.metric='10'
uci set network.wwan.metric='20'
# Put the cellular interface in the wan firewall zone (NAT and the WAN input rules, so S8 holds there too).
uci add_list firewall.@zone[1].network='wwan'   # check first: uci get firewall.@zone[1].name must be 'wan'
uci commit network
uci commit firewall
/etc/init.d/network reload
/etc/init.d/firewall reload
```

Leave out `option modes`: netsim's 4G/3G switch sets the modem's mode at runtime, and netifd would re-apply
`modes` whenever the interface restarts. If you do set it, netsim restores that value instead of "all modes".

Check: `ifstatus wwan` (`"up": true`; the IPv4 address is on the dynamic `wwan_4`), `ip route` (two default
routes, metrics 10 and 20), and `GET /api/v1/uplink` (registration, operator, signal). If it doesn't come up,
`logread -e qmi` and `GET /uplink` show why (netifd's error code, e.g. `PIN_STATUS_FAILED` = no SIM,
`CALL_FAILED` = wrong APN, and the modem's registration state).

What failover covers: the kernel uses the lowest-metric default route of the uplinks that are up. Unplugging the
WAN cable, the modem losing its connection, or a netsim kill switches over. An uplink that stays up but silently
drops traffic (e.g. the home router's own internet is down) is not detected; that would need link tracking (mwan3),
which netsim doesn't install.

The uplink features are `hardware-pending` until their hardware test plan (`rig/test_uplink_hw.py`) has passed on
the router with a SIM.

## 5. Router settings (LuCI)

The firmware includes LuCI, OpenWrt's own admin page, at `http://192.168.1.1/` (the netsim panel is on
`:8080`). Use it for Wi-Fi name and password, LAN address, WAN and the 4G modem (Network → Interfaces → add a
`QMI Cellular` interface on `/dev/cdc-wdm0` with your SIM's APN). It signs in as `root` with the router's
password: set one first (System → Administration, or `passwd` over SSH). netsim never changes these settings.
`LUCI=0 ./image/build.sh` builds without it.

## Turn off on the real router

`POST /power` (the panel's "Turn off") makes the router act as if it lost power: wired LAN ports are disabled
in the switch, Wi-Fi goes down, the router answers nothing and routes nothing. The computer that sends the
request keeps the API, panel and SSH, and nothing else. See [API.md](API.md#post-power).

1. It needs `kmod-nft-bridge`, which is in the netsim firmware built after 4 Dec 2026. An older netsim image
   answers `503 not_supported`: rebuild and reflash (`make firmware`, then `sysupgrade`), or with an internet
   connection run `apk add kmod-nft-bridge` on the router. `GET /status` shows `features.power.bridge_filter`.
2. Tell netsim which switch port your computer is on. The TL-MR6400's switch can't report it. If your
   computer is the only wired device, netsim finds it (the only LAN port with a link); otherwise:
   ```bash
   ssh root@192.168.1.1 "uci set netsim.main.admin_port=0 && uci commit netsim"
   ```
   LAN ports on the TL-MR6400 v7 are switch ports 0, 1 and 2 (`swconfig dev switch0 show`; port 3 is WAN,
   port 6 the CPU). netsim refuses to turn off rather than guess.
3. Safe first test: your computer on LAN port 0, a second device (phone with Wi-Fi off, or a laptop) on another
   LAN port, a short deadline:
   ```bash
   curl -s -X POST -H "Authorization: Bearer $TOKEN" -d '{"state":"off","duration_s":20,"boot_s":10}' \
     http://192.168.1.1:8080/api/v1/power
   ```
   The second device's link light goes off for 20 s, then the router "boots" for 10 s. Your computer keeps
   the panel. If anything goes wrong: the deadline turns it back on, `POST /reset` turns it on in under 2 s,
   the watchdog restores it if netsim's controller dies, and a reboot (power cycle) always restores everything,
   because netsim never writes the network or wireless config.
   The automated check: `NETSIM_URL=http://192.168.1.1:8080 NETSIM_TOKEN=… NETSIM_HW_POWER=1 python3 rig/test_power.py -v PowerHardware`.

## 6. Updating netsim

After changing netsim's code, install it over SSH. No reflash needed:

```bash
router/deploy.sh root@192.168.1.1
```

The script checks that the router has netsim's packages, copies the files, keeps the existing token and
settings, restarts netsim, and prints the API address and token.

## 6. Removing netsim

```bash
ssh root@192.168.1.1 netsim-uninstall
```

This stops netsim, clears every network change it made (tc, nft, runtime DNS/DHCP changes), removes the DHCP
reservations netsim created (`config host` sections tagged `option netsim '1'` in `/etc/config/dhcp`; other
host sections are left alone), and deletes netsim's files and `/etc/config/netsim`. `uci` rewrites
`/etc/config/dhcp` in its own layout when reservations are added or removed, so comments in that file are not
kept. `netsim-uninstall --keep-files` does everything except deleting the files.

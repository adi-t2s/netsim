#!/bin/sh
# Lay out netsim's router files under DESTDIR, the same way the package installs them.
# Used by the test rig, the Image Builder (FILES=) and the OpenWrt package Makefile.
set -eu
SRC="$(cd "$(dirname "$0")" && pwd)"
DEST="${1:?usage: stage.sh DESTDIR}"

install_file() { mkdir -p "$DEST/$(dirname "$2")"; cp "$SRC/$1" "$DEST/$2"; chmod "$3" "$DEST/$2"; }

install_file controller/netsimd.uc      usr/sbin/netsimd                   0755
install_file files/netsim-watchdog      usr/sbin/netsim-watchdog           0755
install_file engine/engine.uc           usr/share/ucode/netsim/engine.uc   0644
install_file controller/validate.uc     usr/share/ucode/netsim/validate.uc 0644
install_file controller/presets.uc      usr/share/ucode/netsim/presets.uc  0644
install_file engine/dns.uc              usr/share/ucode/netsim/dns.uc          0644
install_file engine/dhcp.uc             usr/share/ucode/netsim/dhcp_runtime.uc 0644
install_file controller/dns.uc          usr/share/ucode/netsim/dnsctl.uc       0644
install_file controller/dhcp.uc         usr/share/ucode/netsim/dhcp.uc         0644
install_file engine/wifi.uc             usr/share/ucode/netsim/wifi_hw.uc      0644
install_file controller/wifi.uc         usr/share/ucode/netsim/wifi.uc         0644
install_file engine/uplink.uc           usr/share/ucode/netsim/uplink.uc       0644
install_file controller/uplink.uc       usr/share/ucode/netsim/uplinkctl.uc    0644
install_file engine/power.uc            usr/share/ucode/netsim/power.uc        0644
install_file controller/power.uc        usr/share/ucode/netsim/powerctl.uc     0644
install_file controller/lookups.uc      usr/share/ucode/netsim/lookups.uc      0644
install_file files/netsim-uplink        usr/sbin/netsim-uplink                 0755
install_file files/doh.json             usr/share/netsim/doh.json              0644
install_file files/netsim-uninstall     usr/sbin/netsim-uninstall              0755
install_file controller/scenarios.uc    usr/share/ucode/netsim/scenarios.uc 0644
install_file api/api.uc                 usr/share/netsim/api.uc            0644
install_file api/auth.uc                usr/share/ucode/netsim/auth.uc     0644
install_file files/netsim-passwd        usr/sbin/netsim-passwd             0755
install_file files/presets.json         usr/share/netsim/presets.json      0644
install_file files/scenarios.json       usr/share/netsim/scenarios.json    0644
install_file files/netsim.init          etc/init.d/netsim                  0755
install_file files/netsim.config        etc/config/netsim                  0600
install_file files/netsim.defaults      etc/uci-defaults/90-netsim         0755
install_file files/netsim.keep          lib/upgrade/keep.d/netsim          0644
# netem delay distribution tables, copied unchanged from iproute2 6.19 (GPL-2.0); the controller sets TC_LIB_DIR.
for d in normal pareto paretonormal; do install_file files/tc/$d.dist usr/share/netsim/tc/$d.dist 0644; done
mkdir -p "$DEST/usr/share/netsim/www"
cp -R "$SRC/www/." "$DEST/usr/share/netsim/www/"

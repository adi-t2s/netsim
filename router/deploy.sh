#!/usr/bin/env bash
# Install or update netsim on an OpenWrt router over SSH.
#
#   router/deploy.sh                      # root@192.168.1.1
#   router/deploy.sh root@10.1.2.1
#
# The router needs netsim's packages, which the firmware from image/build.sh already has.
# An existing /etc/config/netsim (API token and settings) and custom presets are kept on updates.
#
# NETSIM_EXEC replaces the ssh command: a prefix that takes the remote shell script as its last
# argument. The rig uses it to test this script: NETSIM_EXEC="docker exec -i netsim-router sh -c"
set -euo pipefail

TARGET="${1:-root@192.168.1.1}"
HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck disable=SC2206
EXEC=(${NETSIM_EXEC:-ssh -o ConnectTimeout=10 $TARGET})

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
"$HERE/stage.sh" "$work/root"
cat > "$work/install.sh" <<'EOF'
set -e
cd /tmp/netsim-stage

missing=""
for c in tc nft ucode uhttpd conntrack; do command -v "$c" >/dev/null 2>&1 || missing="$missing $c"; done
[ -f /usr/lib/ucode/digest.so ] || missing="$missing ucode-mod-digest"
for m in sch_netem ifb sch_htb sch_tbf; do
	[ -d "/sys/module/$m" ] || ls /lib/modules/*/"$m.ko" >/dev/null 2>&1 || echo "warning: kernel module $m not found"
done
if [ -n "$missing" ]; then
	echo "netsim: missing on the router:$missing"
	echo "netsim: flash the firmware from image/build.sh, or install the packages listed there with apk"
	exit 1
fi

# Keep the existing config (token, settings) on updates.
[ -f /etc/config/netsim ] && rm -f root/etc/config/netsim
# cp -a copies the staging dir's own mode onto / : make sure it is 755, never the 700 of a temp dir.
chmod 755 root
cp -a root/. /
chmod 755 /
cd /; rm -rf /tmp/netsim-stage

if [ -f /etc/uci-defaults/90-netsim ]; then
	sh /etc/uci-defaults/90-netsim && rm -f /etc/uci-defaults/90-netsim
fi
/etc/init.d/netsim enable
/etc/init.d/netsim stop >/dev/null 2>&1 || true
/etc/init.d/netsim start

i=0
until ubus -t 2 call netsim health >/dev/null 2>&1; do
	i=$((i + 1)); [ "$i" -lt 15 ] || { echo "netsim: controller did not start; see: logread -e netsim"; exit 1; }
	sleep 1
done
ip="$(uci -q get netsim.main.lan_ip || true)"
[ -n "$ip" ] || { . /lib/functions/network.sh; network_get_ipaddr ip "$(uci -q get netsim.main.lan_iface || echo lan)"; }
echo "netsim: running, version $(ubus call netsim health | sed -n 's/.*"version": "\(.*\)".*/\1/p')"
echo "netsim: panel and API: http://$ip:$(uci -q get netsim.main.api_port || echo 8080)/"
echo "netsim: token: $(uci -q get netsim.main.token)"
EOF

echo ">> installing netsim on $TARGET"
# COPYFILE_DISABLE stops macOS tar adding ._ metadata files; files are owned by root on the router.
COPYFILE_DISABLE=1 tar -C "$work" --uid 0 --gid 0 --uname root --gname root -czf - root install.sh \
	| "${EXEC[@]}" 'rm -rf /tmp/netsim-stage && mkdir -p /tmp/netsim-stage && tar -xzf - -C /tmp/netsim-stage && sh /tmp/netsim-stage/install.sh'

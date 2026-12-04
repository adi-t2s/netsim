#!/usr/bin/env bash
# netsim test rig on Docker (OrbStack):
#
#   client-a 192.168.8.10 ┐                      ┌ server-x 10.0.0.10  (iperf3, http, dns)
#   client-b 192.168.8.11 ┤
#   client-c (DHCP)       ┴─ netsim-lan ─ router ─ netsim-wan ┴ server-y 10.0.0.11  (iperf3, http)
#                              br-lan 192.168.8.1   eth1 10.0.0.1
#
# The router is real OpenWrt (openwrt/rootfs snapshot) running netsim from router/.
# Usage: rig.sh up | down | deploy | status | exec <node> <cmd...>
set -euo pipefail
export PATH="$HOME/.orbstack/bin:$PATH"
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
P=netsim
TOKEN_FILE="$HERE/.token"

need_modules() {
  # netem, IFB and friends are kernel modules on the (shared) OrbStack kernel.
  orb -m netsim-rig -u root sh -c 'for m in sch_netem sch_htb sch_ingress ifb act_mirred cls_u32 cls_fw nf_conntrack_netlink; do modprobe $m 2>/dev/null || true; done'
}

node() { # name lan|wan ip [server]
  docker run -d --name "$P-$1" --hostname "$1" --cap-add NET_ADMIN --network "$P-$2" --ip "$3" netsim-node >/dev/null
}

deploy() {
  local stage; stage="$(mktemp -d)"
  "$ROOT/router/stage.sh" "$stage"
  docker cp "$stage/." "$P-router:/"
  rm -rf "$stage"
  docker exec "$P-router" sh -c '[ -x /etc/uci-defaults/90-netsim ] && sh /etc/uci-defaults/90-netsim && rm -f /etc/uci-defaults/90-netsim; /etc/init.d/netsim enable; /etc/init.d/netsim restart'
  docker exec "$P-router" uci -q get netsim.main.token > "$TOKEN_FILE"
  wait_api
}

wait_api() {
  for _ in $(seq 1 40); do
    if docker exec "$P-client-a" curl -sf -m 1 http://192.168.8.1:8080/api/v1/health >/dev/null 2>&1; then return 0; fi
    sleep 0.5
  done
  echo "netsim API did not come up" >&2; docker exec "$P-router" logread | tail -30 >&2; return 1
}

# Build an image; if the registry can't be reached (BuildKit checks the base image on every build),
# fall back to the image already built here.
build_image() {
  docker build -q -t "$1" "$2" >/dev/null 2>&1 && return 0
  if docker image inspect "$1" >/dev/null 2>&1; then
    echo "rig: could not rebuild $1 (registry unreachable?); using the existing image" >&2
    return 0
  fi
  docker build -t "$1" "$2"
}

up() {
  down >/dev/null 2>&1 || true
  need_modules
  build_image netsim-router "$HERE/router"
  build_image netsim-node "$HERE/node"
  docker network create --internal --subnet 192.168.8.0/24 --gateway 192.168.8.254 "$P-lan" >/dev/null
  docker network create --internal --subnet 10.0.0.0/24 --gateway 10.0.0.254 "$P-wan" >/dev/null

  # Pin interface names: Docker does not guarantee which network becomes eth0, and OpenWrt's config
  # expects LAN on eth0 and WAN on eth1.
  docker create --name "$P-router" --hostname router --privileged \
    --network "name=$P-lan,ip=192.168.8.1,driver-opt=com.docker.network.endpoint.ifname=eth0" netsim-router >/dev/null
  docker network connect --ip 10.0.0.1 --driver-opt com.docker.network.endpoint.ifname=eth1 "$P-wan" "$P-router"
  docker cp "$HERE/router/etc/." "$P-router:/etc/"
  docker start "$P-router" >/dev/null
  # Docker loads br_netfilter on the shared kernel, which breaks IFB redirects from the bridge.
  # Stock OpenWrt does not load it; netsim reports a warning if it finds it on a router.
  docker exec "$P-router" sh -c 'for f in iptables ip6tables arptables; do echo 0 > /proc/sys/net/bridge/bridge-nf-call-$f; done'

  node client-a lan 192.168.8.10
  node client-b lan 192.168.8.11
  node server-x wan 10.0.0.10
  node server-y wan 10.0.0.11
  for c in client-a client-b; do
    docker exec "$P-$c" ip route replace default via 192.168.8.1
    docker exec "$P-$c" sh -c 'echo "nameserver 192.168.8.1" > /etc/resolv.conf'
  done
  for s in server-x server-y; do
    docker exec "$P-$s" sh -c '(while :; do iperf3 -s -1 --idle-timeout 20 >/dev/null 2>&1; done) > /dev/null 2>&1 & httpd -p 80 -h /srv/www'
  done
  docker exec "$P-server-x" dnsmasq --no-resolv --no-hosts --listen-address=10.0.0.10 --bind-interfaces \
    --address=/x.netsim.lab/10.0.0.10 --address=/y.netsim.lab/10.0.0.11 --address=/backend.netsim.lab/10.0.0.11

  # Wait for OpenWrt to finish booting (netifd configures br-lan and eth1)
  for _ in $(seq 1 40); do
    docker exec "$P-router" sh -c 'ip -4 addr show br-lan | grep -q 192.168.8.1 && ip -4 addr show eth1 | grep -q 10.0.0.1' 2>/dev/null && break
    sleep 0.5
  done
  # client-c gets its address from the router's DHCP server (F33 IP rotation, F34 reservations, S2).
  # Docker gives it .12 first; it drops that and runs udhcpc as a daemon that applies its leases.
  node client-c lan 192.168.8.12
  docker exec "$P-client-c" sh -c 'ip addr flush dev eth0; echo "nameserver 192.168.8.1" > /etc/resolv.conf'
  docker exec -d "$P-client-c" sh -c 'udhcpc -i eth0 -f -s /usr/share/udhcpc/default.script > /tmp/udhcpc.log 2>&1'
  for _ in $(seq 1 30); do
    docker exec "$P-client-c" sh -c 'ip -4 addr show eth0 | grep -q "inet 192.168.8."' 2>/dev/null && break
    sleep 0.5
  done
  if [ "${NO_DEPLOY:-}" = 1 ]; then echo "rig up (netsim not deployed)"; return; fi
  deploy
  echo "rig up. token in rig/.token"
}

down() {
  docker rm -f "$P-router" "$P-client-a" "$P-client-b" "$P-client-c" "$P-server-x" "$P-server-y" >/dev/null 2>&1 || true
  docker network rm "$P-lan" "$P-wan" >/dev/null 2>&1 || true
}

case "${1:-}" in
  up) up ;;
  down) down ;;
  deploy) deploy ;;
  status) docker ps --filter "name=$P-" --format '{{.Names}}\t{{.Status}}' ;;
  exec) shift; n="$1"; shift; docker exec "$P-$n" "$@" ;;
  *) echo "usage: $0 up|down|deploy|status|exec <node> <cmd...>" >&2; exit 2 ;;
esac

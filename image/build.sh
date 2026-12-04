#!/usr/bin/env bash
# Build a netsim firmware image for the TP-Link TL-MR6400 v7 with the OpenWrt Image Builder.
# netsim is built in: it starts on first boot. NETSIM=0 builds the image with only its dependencies.
# Runs on x86-64 Linux only (the Image Builder ships x86-64 host tools).
# On this Mac: orb -m netsim-build ./image/build.sh   (netsim-build = Ubuntu 24.04 amd64;
# GNU tar in Ubuntu 26.04 fails under OrbStack's x86 emulation)
set -euo pipefail

TARGET="${TARGET:-ramips/mt76x8}"
PROFILE="${PROFILE:-tplink_tl-mr6400-v7}"
RELEASE="${RELEASE:-snapshots}"            # "snapshots" or e.g. "releases/25.12.2"
HERE="$(cd "$(dirname "$0")" && pwd)"
# Work on the build machine's own disk: extracting onto a shared macOS folder fails.
CACHE="${CACHE:-$HOME/.cache/netsim-imagebuilder}"
OUT="${OUT:-$HERE/out}"
WORK_OUT="$CACHE/out"

# Packages netsim needs on the router. Keep in sync with router/Makefile DEPENDS.
NETSIM_PKGS=(
  tc-full                     # tc with netem, htb, u32, mirred
  kmod-sched-core             # htb, ingress, u32, fw, mirred
  kmod-sched                  # extra qdiscs and classifiers
  kmod-netem                  # delay, jitter, loss, corruption, duplication, reordering
  kmod-ifb                    # upload shaping via IFB
  kmod-sched-connmark         # restores conntrack marks on upload, for domain-targeted upload shaping
  uhttpd uhttpd-mod-ucode     # HTTP API and web panel
  ucode ucode-mod-fs ucode-mod-uloop ucode-mod-ubus ucode-mod-uci ucode-mod-socket ucode-mod-digest
  conntrack kmod-nf-conntrack-netlink   # F11: kill established flows
  kmod-nft-bridge             # F35 turn off: table bridge netsim on the LAN bridge (not in the stock image)
  -dnsmasq dnsmasq-full       # nftset support for domain rules (F10, F12)
)
# OpenWrt's own admin web interface (LuCI) at http://<router>/, for Wi-Fi, LAN, WAN and 4G (qmi) settings.
# About 0.5 MB. netsim never edits those settings itself (S11). LUCI=0 leaves it out.
ROUTER_UI_PKGS=(luci-light luci-proto-qmi)
[ "${LUCI:-1}" = 1 ] || ROUTER_UI_PKGS=()
EXTRA_PKGS=(${EXTRA_PKGS:-} "${ROUTER_UI_PKGS[@]}")

case "$(uname -m)" in x86_64) ;; *) echo "Image Builder needs x86-64 Linux (got $(uname -m))" >&2; exit 1;; esac

mkdir -p "$CACHE" "$OUT" "$WORK_OUT"
IB_NAME="openwrt-imagebuilder-${TARGET/\//-}.Linux-x86_64"
IB_URL="https://downloads.openwrt.org/$RELEASE/targets/$TARGET/$IB_NAME.tar.zst"

if [ ! -d "$CACHE/$IB_NAME" ]; then
  echo ">> downloading $IB_URL"
  curl -fL --retry 3 -o "$CACHE/ib.tar.zst" "$IB_URL"
  tar --zstd -xf "$CACHE/ib.tar.zst" -C "$CACHE"
  rm "$CACHE/ib.tar.zst"
fi

cd "$CACHE/$IB_NAME"
# Files added to the image: netsim itself (unless NETSIM=0), plus image/files if it exists.
# netsim's first-boot script generates the API token and enables the service.
FILES_DIR="$CACHE/files"
rm -rf "$FILES_DIR"; mkdir -p "$FILES_DIR"
if [ "${NETSIM:-1}" = 1 ]; then "$HERE/../router/stage.sh" "$FILES_DIR"; fi
if [ -d "$HERE/files" ]; then cp -a "$HERE/files/." "$FILES_DIR/"; fi
FILES_ARG=(FILES="$FILES_DIR")

make image PROFILE="$PROFILE" PACKAGES="${NETSIM_PKGS[*]} ${EXTRA_PKGS[*]}" BIN_DIR="$WORK_OUT" "${FILES_ARG[@]}"

cp "$WORK_OUT"/*"${PROFILE}"* "$WORK_OUT"/*.manifest "$OUT"/ 2>/dev/null || true
echo ">> images:"
ls -l "$OUT"

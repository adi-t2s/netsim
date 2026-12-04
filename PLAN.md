# netsim: build plan (draft for review)

Source spec: `~/Downloads/Bad Internet Simulator Requirements for Claude Code.md`
Status: **plan only, no code yet.** Open questions at the bottom need answers before Phase 1.

## 1. What changes because the router is a TL-MR6400 v7

The spec was written for a GL.iNet GL-X750V2 or a Zbtlink Z8102AX. You have a **TP-Link TL-MR6400, hardware version 7**
(label: `EU/7.20`). From the OpenWrt wiki and downloads.openwrt.org (checked 4 Dec 2026):

| | TL-MR6400 v7 |
| --- | --- |
| SoC / CPU | MediaTek MT7628N, 1 core, 580 MHz, MIPS little-endian (`ramips/mt76x8`, packages `mipsel_24kc`) |
| Flash / RAM | **16 MB** / 64 MB |
| Ports | 4 × 100 Mbit Ethernet (one can be WAN), no USB |
| Wi-Fi | 2.4 GHz b/g/n only, 2×2, `mt76` driver |
| LTE modem | QMI over internal USB (`kmod-usb-net-qmi-wwan`, `uqmi`, `/dev/cdc-wdm0`) |
| OpenWrt support | **snapshot builds only.** Not in 24.10.x or 25.12.x releases (those have v4 and v5 only) |
| Install | U-Boot TFTP recovery only (the TP-Link web page can't flash it) |
| Image size | snapshot sysupgrade image ≈ 6.1 MB, so roughly 9 MB of flash is left for packages |

Consequences for the plan:

1. **Flash is fine.** 16 MB leaves plenty of room for `tc-full`, `kmod-sched`, `kmod-netem`, `kmod-ifb`, `ucode`
   and netsim, well within the spec's 1 MB budget for netsim itself.
2. **Snapshot only is the real risk.** Snapshot builds change daily, and kernel modules from the package feed
   must match the exact kernel on the router. So we **build our own firmware image with the OpenWrt Image Builder**
   (snapshot, `ramips/mt76x8`, profile `tplink_tl-mr6400-v7`) that already contains netsim and every dependency.
   That image is pinned and versioned in the repo's release notes, and re-flashing it is the install method.
   `install.sh` over SSH stays as the second option, for routers on a stable release.
3. **Snapshots use `apk`** and ship without LuCI. netsim doesn't need LuCI; we can add it to the image if you want it.
4. **CPU is small** (580 MHz, single core). HTB + netem should cope with LTE speeds and with the 100 Mbit ports,
   but the "under 5% overhead" rule (N2) can only be proven on the device. Keep `tc` classes and `nft` rules
   few and created on demand.
5. **Uplinks:** cellular (built-in modem) and Ethernet WAN (the LAN/WAN port). F15–F16 failover is possible.
6. **"Switch to 4G / 3G" means two things.** Both are in the plan:
   - *Emulated* (Phase 1): presets `good_4g`, `poor_4g`, `3g`, `2g_edge` shape traffic on any uplink. Works in the test rig.
   - *Real* (Phase 4): force the modem's radio mode (LTE only / 3G only / auto) with `uqmi --set-network-modes`,
     depending on what this modem supports. Marked `hardware-pending`.
7. **Flashing needs care.** Keep a copy of TP-Link's v7 firmware so you can go back via TFTP recovery.

## 2. Additions to the spec

From what you described, these are not in the spec yet:

- **F31 Restart actions** (Phase 4, hardware-pending): restart the modem (cellular drops for 20–60 s and re-registers),
  restart Wi-Fi (all clients disassociate), and full router reboot. Router reboot uses the spec's rule that
  state is never saved, so it always comes back clean. The API answers before rebooting, and the panel shows a
  "router is rebooting" countdown. A soft version that works in the rig is a full drop of all traffic that
  looks the same to clients, F6 with DHCP also stopped.
- **F32 Modem radio mode** (Phase 4): see point 6 above.

## 3. Development setup (this Mac)

This Mac is Apple Silicon (arm64). netem and IFB are Linux kernel features, so the test rig runs in a Linux VM.

**Installed 4 Dec 2026:** OrbStack 2.2.5, with a Linux machine `netsim-rig` (Ubuntu 26.04, arm64, kernel 7.2.12-orbstack).
Kernel check on that machine:

| Feature | Result |
| --- | --- |
| Network namespaces, veth, Linux bridge | work |
| HTB + netem (delay, jitter, loss) | work: 200 ms ± 20 ms set, 205 ms mean measured |
| IFB + `mirred` redirect for upload shaping | works with a `u32` filter. The `matchall` filter is **not** in this kernel, so the engine uses `u32 match u32 0 0` (OpenWrt has both) |
| nftables (`inet` table, `reject with tcp reset`) | works |
| End to end: client → router bridge (+50 ms down, +100 ms up via IFB) → server | 157 ms mean round trip for 150 ms added |

Test loops:
- fast loop: network namespaces (client / router / server) in `netsim-rig`
- realistic loop: the OpenWrt **armsr/armv8** image in QEMU, or the `openwrt/rootfs` container, inside `netsim-rig`.
  The router is MIPS, but netsim is shell + ucode, so the CPU type doesn't matter for logic tests. Set up at the start of Phase 1.

- MCP server: **TypeScript** (Node 22 is already installed).

## 4. Phases

Each phase is finished and its tests pass before the next starts, as the spec says.

**Phase 0: setup: done 4 Dec 2026**
- [x] OrbStack with two Linux machines: `netsim-rig` (Ubuntu 26.04 arm64, test rig) and `netsim-build`
      (Ubuntu 24.04 amd64, Image Builder). 26.04 amd64 was tried first; its GNU tar fails under x86 emulation.
- [x] Repo layout from spec section 9, `git init` (nothing committed yet), `.gitignore`, spec copied to `docs/REQUIREMENTS.md`.
- [x] `CLAUDE.md` with layout, machines, commands, target facts and safety rules S1–S11.
- [x] Package names confirmed in the snapshot feeds for `mipsel_24kc` / kernel 6.18.66:
      `tc-full`, `kmod-sched-core`, `kmod-sched`, `kmod-netem`, `kmod-ifb`, `uhttpd`, `uhttpd-mod-ucode`,
      `ucode` + `ucode-mod-{fs,uloop,ubus,uci,socket}`, `conntrack`, `kmod-nf-conntrack-netlink`, `dnsmasq-full`.
      (`uqmi` and `kmod-usb-net-qmi-wwan` are already in the device's default package set.)
- [x] Firmware built with `image/build.sh` for `tplink_tl-mr6400-v7`, OpenWrt SNAPSHOT `r38717-22c74e201c`:

      | Image | Size |
      | --- | --- |
      | stock snapshot sysupgrade (no netsim deps) | 6.29 MB |
      | **our sysupgrade, all netsim deps included** | **7.27 MB** |
      | tftp-recovery (for first flash from TP-Link firmware) | 16.5 MB (full flash image) |

      All dependencies add about 1 MB, which leaves an estimated 7–8 MB of free flash for netsim and settings.
      That's an estimate, to be measured with `df` on the router. **Go: it fits.**
- [ ] Moved to Phase 1: running real OpenWrt in the rig (armsr/armv8 image in QEMU, or the `openwrt/rootfs` container).

**Phase 1: engine + controller + API (the bulk)**
- Rig first (`make test` builds it, runs tests, tears it down), including real OpenWrt (same snapshot) as the router node.
- Engine: HTB + netem on `br-lan` egress (download), IFB for upload, exempt class for the router's own traffic (S1),
  `nft` table `netsim` for blocks, drops and marks, per-device and per-destination classes.
- Controller (ucode, procd service): one desired-state object in `/tmp`, reconcile loop, timers for auto-revert, event log (last 1,000 events).
- Watchdog: clears all netsim `tc`/`nft` state if the controller is gone for more than 10 s.
- API on uhttpd, port 8080, LAN only, bearer token.
- Features F1–F11, F20–F23, F27–F28; all S rules with tests.

**Phase 2: web panel** (F29–F30)
- One static page, mobile first, no build step, no CDN. Big Reset button, countdown per timer.

**Phase 3: MCP server, scenarios, DNS faults**
- `netsim-mcp` (TypeScript, stdio), tools from spec section 6, generated from or checked against `openapi.yaml`.
- F12–F14 DNS faults (dnsmasq + nft), F24–F26 scenarios.

**Phase 4: hardware**
- Uplink (F15–F17), Wi-Fi (F18–F19), restart actions (F31), modem mode (F32), written against OpenWrt docs and tested with recorded command output.
- Flash the MR6400, run `make test-hardware NETSIM_URL=…` from a laptop on its LAN.

## 5. Open questions

1. ~~Which TL-MR6400 version?~~ **v7 (EU/7.20)**, answered.
2. ~~Still on TP-Link firmware?~~ **Yes**, answered. It will be flashed via TFTP recovery in Phase 4 (needs a laptop with an Ethernet port or adapter). Before flashing, download TP-Link's v7 firmware as a way back.
3. ~~Install OrbStack?~~ **Done**, see section 3.
4. **Router reboot as a feature:** keep the full router reboot, or only modem and Wi-Fi restarts plus the simulated full drop?
5. From the spec: which apps and devices are tested first, which backends are "critical" block targets, and whether the panel needs a login page.

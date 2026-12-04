# netsim: build plan (draft for review)

Source spec: `~/Downloads/Bad Internet Simulator Requirements for Claude Code.md`
Status: **Phases 0, 1 and 2 done.** Acceptance, panel and OpenAPI tests pass on the rig (`make test`: 49 + 18 + 4,
`congested_wifi` is open question 6). **Phase 3 in progress** (MCP server, DNS faults and DHCP, scenarios).
The TL-MR6400 v7 is flashed with netsim built in and shaping is verified on it (see "Hardware check").
Phase 2 is installed on the router (deploy.sh) and checked live: panel served, 3G applied and reset from the panel,
+5 min, device names, 100 ms rule measured 101 ms, reset 0.75 s.
Update 4 Dec 2026: Phase 3 and 4 features are built and deployed (Phases 0–4 on the router): "What it's talking to",
partial DNS faults, automatic tests, MCP tool for every API operation, and a much simpler panel (see the Phase 3 and
Phase 2 notes). Modem features and real cable/4G failover are still `hardware-pending` (needs a SIM and a WAN cable).

## 1. What changes because the router is a TL-MR6400 v7

The spec was written for a GL.iNet GL-X750V2 or a Zbtlink Z8102AX. You have a **TP-Link TL-MR6400, hardware version 7**
(label: `EU/7.20`). From the OpenWrt wiki and downloads.openwrt.org (checked 4 Dec 2026):

| | TL-MR6400 v7 |
| --- | --- |
| SoC / CPU | MediaTek MT7628N, 1 core, 580 MHz, MIPS little-endian (`ramips/mt76x8`, packages `mipsel_24kc`) |
| Flash / RAM | **16 MB** / 128 MB (measured on the unit; earlier sources said 64 MB) |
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
- **F35 Turn off** (added by the user, 4 Dec 2026): `POST /power` simulates the router losing power, then booting
  (`boot_s`). Wired LAN ports disabled with swconfig (runtime), Wi-Fi down, `table bridge netsim` drops LAN bridge
  traffic and silences the router (no DHCP/DNS/ping/ARP; an S2 exception). The requester keeps the API (S1); its
  port is `netsim.main.admin_port` or the only linked LAN port (rt305x has no MAC table). Bridge part verified on
  the rig (`rig/test_power.py`); switch and Wi-Fi parts hardware-pending (recorded swconfig output only).
  Needs `kmod-nft-bridge`, added to the firmware; the router flashed on 4 Dec doesn't have it yet.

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

Phase 1 notes (decisions made while building, see open questions 6–8):
- Shaped class = HTB (classification at link rate) → netem (delay, jitter, loss) → tbf (cap + bottleneck buffer).
  tbf's buffer is bounded in bytes (≈500 ms at the cap, at least 4.5 KB) and splits GRO packets into MTU segments;
  a packet-count netem queue let TCP build minutes of queueing delay at low caps and broke iperf3.
- netem's delay queue is capped at 3,000 packets as a memory guard for the router (128 MB RAM, ~60 MB free at idle).
- Loss is applied before the cap, so offered load above the cap still delivers the full cap.
- `latency_ms` is added round trip, split evenly between directions. `loss_pct` is round-trip loss:
  each direction gets 1−√(1−L). This passes the spec's 7–13% ping test; plain per-direction 10% would give ~19%.
- Forwarded IPv6 is dropped while any rule is active, so nothing bypasses the impairment.
- Domain-targeted upload shaping needs `act_connmark`, which the rig kernel lacks; untested until hardware.

Hardware check, 4 Dec 2026 (flashed by TFTP recovery, netsim built in):
- Boots our image (r38717-22c74e201c, kernel 6.18.66). netsim starts on first boot with a token. 8.3 MB flash free.
- 200 ms rule: ping from a LAN client to the router 0.9 ms → 201.1 ms. Reset clean. `/status` in 0.19 s.
- `kmod-sched-connmark` added and installed by `sysupgrade` (token kept): netsim reports `domain_upload_shaping: true`.
  Not yet measured end to end: needs an uplink for the domain lookups.
- Router clock is wrong (no RTC, no NTP without an uplink); log timestamps are off until WAN is up.
- Modem control device `/dev/cdc-wdm0` is present.

**Phase 2: web panel** (F29–F30). Detailed plan below, "Phase 2 plan: web panel and API". Draft for review.
- One static page, mobile first, no build step, no CDN. Big Reset button, countdown per timer.

### Phase 2 plan: web panel and API (draft for review)

The panel is a client of the HTTP API and nothing else (spec section 5), so every panel feature is also an API
feature and the MCP server (Phase 3) gets it for free.

**Panel layout** (one page; on a phone the sections stack, on a laptop they sit in two columns)

```
+--------------------------------------------------------------+
| netsim   ● 2 active · router OK            [  RESET NETWORK ] |  <- always visible
+--------------------------------------------------------------+
| Active now                                                   |
|  3G           iPhone (192.168.1.120)   ████████░░  3:12  [x] |
|  Block        api.example.com  refuse  ██░░░░░░░░  0:41  [x] |
|  Flap 5s/5s   all devices      down 2s ███░░░░░░░  8:03  [x] |
+-----------------------------+--------------------------------+
| Who                         | Network quality                |
|  (•) All devices            |  [good 4G][poor 4G][3G][2G]    |
|  ( ) Pick devices           |  [wifi][satellite][lossy]...   |
|      ☑ iPhone  .120 wireless|  Latency   ──●──────  150 ms   |
|      ☐ Laptop  .101 wired   |  Jitter    ─●───────   60 ms   |
|  ( ) A destination          |  Loss      ●────────    2 %    |
|      [ api.example.com    ] |  Download  ────●────  4 Mbit/s |
|                             |  Upload    ──●──────  1 Mbit/s |
| For  [1m][5m][15m][1h][Hold]|  [Apply]  [Save as preset]     |
+-----------------------------+--------------------------------+
| Outages: [Drop] [Flap] [Random] [Brownout]                   |
| Block:   [destination] [port] [tcp/udp/any] [timeout/refuse/ |
|          cut open connections]  [Block]                      |
+--------------------------------------------------------------+
| Devices on the router            | Event log (live)          |
+--------------------------------------------------------------+
```

**Panel features**

| # | Feature | API it uses | Status |
| --- | --- | --- | --- |
| W1 | Status bar: router reachable, number of active rules, warnings (e.g. br_netfilter) | `GET /status` (poll every 2 s) | exists |
| W2 | Reset button, always visible, one tap, confirms with "Network clean" | `POST /reset` | exists |
| W3 | Active rules: plain description, target, countdown bar, live packet/drop counters, flap phase, remove | `GET /status`, `DELETE /rules/{id}` | exists |
| W4 | Extend a running rule (+5 min) without re-creating it | **new** `PATCH /rules/{id}` `{duration_s}` | to add |
| W5 | "Who" picker shared by every action: all devices, chosen devices, or a destination (IP, CIDR, domain) | `GET /devices` | exists |
| W6 | Duration picker shared by every action: 1 / 5 / 15 / 60 min, or Hold (explicit, with a warning) | `duration_s`, `hold` | exists |
| W7 | Preset buttons (8 built-in + custom); tapping one fills the sliders, Apply sends it | `GET /presets`, `POST /conditions` | exists |
| W8 | Sliders: latency, jitter, loss (random/bursty), download, upload. "Advanced": per-direction latency/jitter/loss, corruption, duplication, reordering | `POST /conditions` | exists |
| W9 | Save sliders as a custom preset; edit and delete custom presets | `PUT/DELETE /presets/{name}` | exists |
| W10 | Outages: drop, flap (up/down s), random (min/max/avg), brownout | `POST /outage` | exists |
| W11 | Blocks: destination, port, protocol, mode (time out / refuse / cut open connections) | `POST /block` | exists |
| W12 | Devices: name, IP, MAC, wired/wireless, which rules apply; tap to target | `GET /devices` | exists |
| W13 | Name a device ("Till 2", "Rider phone") so lists and the log are readable | **new** `PUT /devices/{mac}` `{name}` (kept in `/etc/config/netsim`) | to add |
| W14 | Live event log with source (panel/API/MCP), filter, copy as JSON | `GET /log?since=` | exists |
| W15 | Token screen: enter the token once, kept in this browser; wrong token sends you back to it | `Authorization` header | exists |
| W17 | **Each device** table: per device, a connection-quality picker, an Internet on/blocked switch, and "cut open connections" (off / every 10, 30, 60 s); changes apply at once with the shared duration | `POST /conditions`, `POST /outage` (drop, per device), new A6 | mostly exists |
| W18 | **Scheduled drops**: block all traffic (or one device) for Y s every X s, regular or random, for a set time, with a 2-minute timeline preview | `POST /outage` flap / random | exists |
| W19 | **Internet connection**: 4G SIM / Ethernet WAN / auto failover, mobile mode auto / 4G only / 3G only, restart modem, cut the uplink for N s | `/uplink` (F15–F17, F31, F32) | Phase 4 |
| W16 | Later sections, shown greyed until their phase: DNS faults, scenarios (Phase 3); 4G/3G switch, modem/Wi-Fi/router restart, Wi-Fi kick (Phase 4) | `/dns`, `/scenarios`, `/uplink`, `/wifi` | later |

**API work in Phase 2**

| # | Item | Why |
| --- | --- | --- |
| A1 | `PATCH /rules/{id}` with `duration_s` or `hold` | W4: extend a timer |
| A2 | `PUT /devices/{mac}` with `name`; names returned by `GET /devices` and shown in rules and the log | W13 |
| A3 | Optional `label` on every change (`"label": "checkout test"`), shown in status and the log | Tells people why a rule exists; useful from MCP too |
| A4 | `docs/API.md` and `docs/openapi.yaml`, tested against the running API | Spec asks for it; Phase 3's MCP tools are generated from it |
| A6 | Repeating connection cut: `POST /block` `mode: kill_established` with `repeat_every_s` (5–3600); every X s the controller cuts the target's open connections, new ones work in between | W17 "cut open connections every X s" |
| A5 | Panel tests in `make test`: page served with no external URLs, under the size budget, every API call it makes exists; browser check of the main flows | Phase 2's acceptance |

**Phase 2 API contract** (fixed before building; the panel, the docs and the tests all follow it)

Decisions taken with the user's defaults: the panel asks for the API token once and keeps it in the browser's
localStorage (no separate login page); extend, device names and labels are in; router reboot stays in Phase 4.

- `PATCH /rules/{id}` body `{"duration_s": N}` (1–3600) or `{"hold": true}`. Sets the rule's deadline to now + N s
  (or removes it for hold). The panel's "+5 min" sends `duration_s = remaining_s + 300` (capped at 3600).
  Returns `200 {id, expires_at, hold, state}`; `404` unknown rule; `400` bad body. Logged as `rule.extend`.
- `GET /devices` entries gain `name` (string or null). `PUT /devices/{mac}` body `{"name": "Till 2"}`:
  1–32 printable characters, no quotes or backslashes; MAC in the path, lower or upper case, normalised to lower.
  Stored in `/etc/config/netsim` as `config device` sections (option `mac`, option `name`): it is configuration,
  not active state, so S5 allows persisting it. `DELETE /devices/{mac}` removes the name (`404` if none).
  Returns `200 {mac, name}`. Logged as `device.name`. Rule views and log events show the device name where known.
- Optional `label` on `POST /conditions`, `/outage`, `/block`: string, 1–64 printable characters. Returned in the
  rule view (`label`, null if absent) and in the log event.
- `POST /block` with `mode: "kill_established"` accepts optional `repeat_every_s` (5–3600). The rule then cuts the
  target's open connections to `dest` immediately and again every N s until it expires; new connections work in
  between. `dest` stays required, but `"0.0.0.0/0"` is accepted for "every destination". The rule view's `params`
  include `repeat_every_s`; each repeat logs `block.cut` with `flows_marked` (only when it marked at least one flow).
- Per-device block = `POST /outage {"mode":"drop","target":{"devices":[ip]}}` (exists).
  Per-device quality = `POST /conditions` with `target.devices` (exists).
  Scheduled drops "block for Y s every X s" = `POST /outage {"mode":"flap","down_s":Y,"up_s":X-Y}`;
  random = `{"mode":"random","min_s","max_s","avg_interval_s"}` (exist).
- The panel sends `X-Netsim-Source: panel` on every request.
- Panel files: `router/www/index.html`, `router/www/app.js`, `router/www/style.css`; total under 150 KB (raised from 60 KB in Phase 3 for the DNS, scenario, DHCP and Phase 4 sections; netsim as a whole must stay under 1 MB);
  no external URLs (no CDN, fonts or images from elsewhere).

**Not planned** (say if you want them): multiple user accounts, charts of throughput over time, saving the active
state across reboots (S5 forbids it). (A panel password login was added later, S9.)

**Size budget:** panel under 160 KiB total (HTML + CSS + JS), no fonts or images downloaded. Raised from 150 KiB on
4 Dec 2026 (panel was at 154 KB). The cap is ours, to keep the panel fast from a slow router, and can be raised again.

**Panel simplification, done 4 Dec 2026** (user's repeated request: keep the page short, common choices one tap, the rest folded away)
- [x] **Quick start** at the top: five one-tap levels for all devices ("A bit slow" to "Barely working"), each a built-in
      preset plus random drops, labelled "Quick start: <name>". Switching adds the new rules before removing the old.
      Under it, **Automatic tests** cards (the `auto_*` scenarios) with a Stop.
- [x] **Each device** is one line (name, IP, state, Quality, Drops, Internet switch, Options). Options holds rename, MAC and
      Wi-Fi/Wired, cut open connections and "What it's talking to". Six devices show until "Show N more".
- [x] Network quality: sliders under "Custom settings"; per-direction delay/jitter/loss and damaged packets under "More".
- [x] Block an address/port moved under "Advanced" in Outages. Scenarios and Event log are collapsed.
- [x] One-tap patterns that fill the fields in Scheduled drops, Outages (drop everything, offline 30 s / 2 min then back,
      flaps, random drops, brownout, large data stuck) and Wi-Fi (kicks, signal levels).
- [x] Simpler Block form (in "What it's talking to"): keep blocked / 10 s every minute / 30 s every 2 min. Time-out vs instant
      failure is picked at random and never shown.
- [x] IP addresses: one list of every device with a lease or reservation, one-tap Reserve (keeps the IP it has now),
      Edit/Remove, search box and "Show N more" over six.
- [x] Internet connection has **Switch automatically** (`auto_failover`, `auto_flipflop`, `auto_weak_backup`).
- [x] Page uses the full window width, cards in two columns on wide screens (devices and IP addresses span both).
- [x] Label box removed from the panel (nobody used it). The API and MCP keep `label`; Quick start still labels its rules.
- [x] Panel size cap raised to 160 KiB.

**Phase 3: MCP server, scenarios, DNS faults, DHCP control**
- `netsim-mcp` (TypeScript, stdio), tools from spec section 6, generated from or checked against `openapi.yaml`.
- F12–F14 DNS faults (dnsmasq + nft), F24–F26 scenarios.
- **F33 Automatic IP rotation** (added by the user, 4 Dec 2026): make clients get new IP addresses from the DHCP
  pool, once or every N minutes, for all devices or chosen ones (by MAC). Simulates a device changing IP mid-session
  (open connections break, the app must reconnect). Approach to verify against OpenWrt/dnsmasq docs first:
  shorten the lease time and move the pool range at runtime so renewals are NAK'd and clients re-request; release
  the old lease; restore the original pool and lease time when the rule ends. Like every impairment it has a
  deadline (S3) and reset undoes it. It is a deliberate DHCP disruption, so it joins F13 as an S2 exception.
  Must not edit `/etc/config/dhcp` persistently for the rotation itself (runtime only, S11 spirit; a reboot
  restores the normal pool). Wi-Fi clients may need a kick (Phase 4, F18) to renew at once; wired clients renew
  at the shortened lease's T1.
- **F34 Reserved IPs** (added by the user): pin a device (MAC) to a fixed IP, with an optional name. This is
  configuration, not active state, so it persists: `config host` sections in `/etc/config/dhcp` tagged
  `option netsim '1'`, so uninstalling removes exactly these and nothing else (S7). Validate: IP inside the LAN
  subnet, not the router, not another reservation. Reserved devices are left alone by IP rotation unless chosen.
  API: `GET /dhcp`, `PUT /dhcp/reservations/{mac}` `{ip, name}`, `DELETE /dhcp/reservations/{mac}`,
  `POST /dhcp/rotate` `{target, every_s, duration_s}`. Panel: a "DHCP" card (pool, leases, rotate now / every N
  minutes, reservations list with add/edit/remove).
- Rules aimed at a device by MAC follow it to its new IP: the controller re-resolves MAC targets when leases change.

Phase 3 additions, done 4 Dec 2026
- [x] **"What it's talking to"** (`GET /lookups`): dnsmasq logs queries to `/var/run/dnsmasq/netsim-lookups.log` (the only
      place its jail can write); the controller empties it every 3 s and keeps 40 names per device in RAM. Each name has
      `bytes` (device's conntrack byte counters for the addresses that name gave it; approximate for shared CDN
      addresses), and lists are sorted by most data first. `option lookups '0'` turns it off. Devices using their own
      DoH/DoT don't show. `bytes` is only checkable on the router (the rig kernel has no `/proc/net/nf_conntrack`).
- [x] **Partial DNS faults**: `fail_pct` (1–99) per lookup, or `sticky: true` per name (same names always fail; a new
      rule picks a new set). Panel "How often": every lookup, 1 in 4, half, or some names always.
- [x] **dnsmasq snippet uptime stamps**: `netsim.conf` and `netsim-lookups.conf` carry `# written <uptime>` and dnsmasq
      counts as having read them only if it started strictly later. Fixes a same-second restart race (file mtimes are
      whole seconds) where the snippet was never read, seen in the full test run.
- [x] **Scenario steps**: `power` and `wifi_*` steps; a step can be `optional` (skipped if the router can't do it); a run
      acts as the device that started it, so Turn off and "kick everyone" (`mac: "all"`) leave that device connected
      (S1); one-off steps with nothing to undo (`wifi_restart`, uplink `restore`) take no `duration_s`.
- [x] **Automatic tests** `auto_*` (5 or 10 min) mixing speed, drops, DNS, Wi-Fi kicks/power, IP changes and Turn off.
      `auto_chaos` cuts the power three times (simulated, netsimd keeps running, so other rules survive).
- [x] **Uplink switching scenarios** `auto_failover`, `auto_flipflop`, `auto_weak_backup` (5 min each). This router has one
      working uplink, so each switch shows what devices notice (short drop, connections cut, new link speed) plus an
      optional real step that only turns Ethernet off and on. `test_builtin_steps_pass_the_full_check` checks every
      built-in's step bodies.
- [x] **MCP**: a tool for every API operation (except `/health`, `/login`, `/password` and two read-only duplicates,
      `NOT_A_TOOL` in `mcp/test/schema.test.mjs`). Full plain-text overview sent on connect and via `get_overview`
      (`mcp/src/overview.ts`). Coverage test fails if an endpoint has no tool or a tool isn't named in the overview.
      `recent_lookups` lists the most-used names first.

**Phase 4: hardware**
- Uplink (F15–F17), Wi-Fi (F18–F19), restart actions (F31), modem mode (F32), written against OpenWrt docs and tested with recorded command output.
- Flash the MR6400, run `make test-hardware NETSIM_URL=…` from a laptop on its LAN.
- Uplink built (4 Dec 2026), hardware-pending: `GET/POST /uplink` (select, kill, restore, modem_restart, modem_mode),
  `router/engine/uplink.uc` (uqmi/netifd parsing, unit-tested with output recorded on the router, `rig/uplink_unit.uc`),
  `router/controller/uplink.uc`, `router/files/netsim-uplink` (watchdog restore). Failover = both uplinks up with route
  metrics (user's one-time config, INSTALL.md); select/kill = `ubus call network.interface.<x> down/up`; modem restart =
  `low_power`/`online` (or `offline`+`reset`); radio mode = `uqmi --set-network-modes`, which persists in the modem, so
  the mode to restore is kept in `/etc/netsim/modem-mode.restore` until restored (an undo record on flash, see S5 note
  in docs/API.md). Ethernet half verified on the rig (`rig/test_uplink.py`); cellular needs a SIM: `rig/test_uplink_hw.py`.
- Wi-Fi built (4 Dec 2026), hardware-pending: `GET /wifi`, `POST /wifi/kick` (F18: hostapd `del_client`, once or a
  repeating rule, optional ban), `POST /wifi/txpower` (F19: `iw phy <phy> set txpower fixed <mBm>`, restored to the
  radio's own `txpower` option or `auto`), `POST /wifi/restart` (F31: `network.wireless down`/`up`, 2 s apart).
  `router/engine/wifi.uc` (commands), `router/controller/wifi.uc` (rules; `radios_down(owner)`/`radios_up(owner)` for
  the simulated power-off), markers in `/tmp/netsim/wifi/` undone by reset, controller start and the watchdog.
  Unit-tested against output recorded on the router with Wi-Fi off plus up-state fixtures written from source
  (`rig/test_wifi_unit.uc`); the rig (no Wi-Fi) checks validation, 409 and S4/S6 cleanup (`rig/test_wifi.py`).
  On the router: `rig/test_wifi_hw.py` once Wi-Fi is enabled (INSTALL.md, "Wi-Fi").

## Open items and hardware-pending (4 Dec 2026)

- Modem features (radio mode, modem restart, mobile data) and real cable/4G failover can't be tested yet: the real router
  has no SIM ("emergency-only service") and no WAN cable (its internet is a Wi-Fi client link). Needs a SIM and a WAN
  cable. A full hardware test run (`rig/test_uplink_hw.py`, `rig/test_wifi_hw.py`, rest of the suite) is planned for that day.
- `bytes` per name in "What it's talking to" is only checked on the router, not the rig.
- Possible future addition: download the event log as a file.

## 5. Open questions

1. ~~Which TL-MR6400 version?~~ **v7 (EU/7.20)**, answered.
2. ~~Still on TP-Link firmware?~~ **Yes**, answered. It will be flashed via TFTP recovery in Phase 4 (needs a laptop with an Ethernet port or adapter). Before flashing, download TP-Link's v7 firmware as a way back.
3. ~~Install OrbStack?~~ **Done**, see section 3.
4. **Router reboot as a feature:** keep the full router reboot, or only modem and Wi-Fi restarts plus the simulated full drop?
5. From the spec: which apps and devices are tested first, which backends are "critical" block targets, and whether the panel needs a login page.
6. **`congested_wifi` preset:** jitter ±120 ms is larger than its one-way delay (40 ms). netem can't delay below zero,
   so the mean rise is ~100 ms, not 80 ms ± 10%. Change the preset (e.g. latency 150 ms, jitter 60 ms) or accept it?
7. **`loss_pct` meaning:** round-trip loss (as built, matches the 7–13% ping test) vs. per direction (spec line 356)?
8. **Bandwidth test uses UDP at 120% of the cap.** TCP goodput is lower on slow links (e.g. ~375 of 500 kbit/s over 8 s)
   because of TCP itself; the shaper measures within 15%.

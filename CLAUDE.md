# netsim

Software that turns an OpenWrt router (TP-Link TL-MR6400 v7) into a controllable bad-internet simulator.
Full requirements: `docs/REQUIREMENTS.md`. Phase-by-phase plan, status and open questions: `PLAN.md`.

## What this is for, and why

Our apps run on tills, tablets, kiosks, printers and phones that talk to cloud APIs over shop Wi-Fi and 4G.
They fail in the field in ways that are hard to reproduce at a desk: a drop mid-request, one backend unreachable,
DNS failing, the router switching from cable to 4G, a router that loses power. netsim lets anyone recreate those
conditions on purpose, for a set time, without installing anything on the device under test: the device just joins
the netsim router by Wi-Fi or cable and gets whatever conditions are applied.

Three ways to control it, all on one HTTP API on the router:
- the **web panel** (`http://192.168.1.1:8080`), for testers and non-technical staff, usable from a phone;
- the **API**, for scripts and CI;
- the **MCP server** (`mcp/`), so Claude can change network conditions itself while it tests an app.

Anything the panel or MCP can do is an API feature first. The panel and MCP never talk to the router any other way.

## How it works (one paragraph)

The engine shapes traffic with the Linux kernel: HTB + netem on the LAN bridge for download, an IFB device for
upload, nftables (one table, `inet netsim`) for blocks, drops and per-device marks, dnsmasq for DNS faults, netifd/uqmi
for the uplink and modem, hostapd/iw for Wi-Fi. A ucode controller (procd service `netsimd`) holds the desired state
in RAM, runs timers and scenarios, applies it through the engine and keeps an event log. uhttpd serves the API and
the static panel. Every change is a **rule** with a kind (`conditions`, `outage`, `block`, `dns`, `dhcp`, `power`,
`wifi`, `uplink`), a target (all devices, chosen devices by MAC, or a destination) and a deadline.

## Layout

```
router/engine/      tc, nft, dns, dhcp, uplink, wifi, power modules (the commands)
router/controller/  netsimd.uc (rules, timers, log) + per-feature controllers, validate.uc, presets, scenarios
router/api/         uhttpd ucode handlers, auth (token, panel password)
router/www/         web panel: index.html, app.js, style.css (no build step, no CDN)
router/files/       init script, UCI defaults, watchdog, uninstall, netsim-passwd, presets.json, scenarios.json
router/deploy.sh    install/update netsim on a running router over SSH
mcp/                netsim-mcp (TypeScript, stdio); tools in mcp/src/tools.ts
rig/                Docker test rig (real OpenWrt container) + test files
image/              Image Builder script for the TL-MR6400 v7 firmware
tools/panel-dev.py  serve router/www locally and forward /api to a real router (token from a file, never printed)
docs/               REQUIREMENTS.md, INSTALL.md, API.md, openapi.yaml
```

## Machines (OrbStack on the Mac)

- `netsim-rig`: Ubuntu 26.04 arm64. Loads the kernel modules the rig needs (shared OrbStack kernel).
  The Docker rig itself runs from the Mac (OrbStack's `docker`): run `make test` and `rig/rig.sh` on the Mac.
- `netsim-build`: Ubuntu 24.04 amd64 (Rosetta). Image Builder only. Do not upgrade it to 26.04:
  GNU tar there fails under x86 emulation ("Function not implemented").
- Run a command in a machine: `orb -m netsim-rig -u root <cmd>`. The Mac's home folder is mounted at the same path.
- Don't extract large archives onto the shared Mac folder; use the machine's own disk.

## Commands

- Build firmware (netsim built in): `make firmware` → `image/out/` (gitignored). Flashing: `docs/INSTALL.md`.
- Install/update netsim on a router over SSH: `make install-router ROUTER=root@192.168.1.1` or `router/deploy.sh`
  (keeps the token, password, device names and custom presets). Filter the token out of any output you show.
- Tests: `make test` (rig up, every test file, rig down). `TESTS=T03LinkQuality KEEP=1 make test` for one group.
  Panel only, no rig: `NETSIM_SKIP_LIVE=1 python3 rig/test_panel.py` (no external URLs, size budget, every call
  the panel makes exists in `openapi.yaml`). MCP: `make test-mcp`.
- Try panel changes without the router: a slow mock API (each write waits ~1 s) shows whether the screen changes
  before the request finishes. Check in a browser before deploying.

## Target facts (checked 4 Dec 2026)

- TL-MR6400 v7: `ramips/mt76x8`, `mipsel_24kc`, MT7628N 580 MHz single core, 16 MB flash, 128 MB RAM (measured: `free` total 121,800 KB),
  4 × 100 Mbit Ethernet, 2.4 GHz only, LTE modem over QMI (`/dev/cdc-wdm0`, `uqmi`).
- OpenWrt support is **snapshot only**. Pinned build: `r38717-22c74e201c`, kernel 6.18.66. Package manager is `apk`.
  That's why we build our own firmware with every dependency in it: snapshot kernel modules from the feed must
  match the exact kernel, so installing them later is unreliable.
- The rig kernel has no `matchall` tc classifier: redirect to IFB with `u32 match u32 0 0`.

## The real router today (4 Dec 2026)

- Flashed with our firmware, netsim deployed with Phases 0–4. LuCI is installed, with extra themes
  (official ones plus Argon and Alpha, which the user installed). Flash: 1.4 MB free of 8.6 MB; netsim uses ~220 KB.
- Its internet is a **Wi-Fi client link** (`wwan` on `phy0-sta0`) to another network. The WAN cable is not connected.
  The modem has **no SIM** ("emergency-only service"), so modem features can't be tested yet.
  netsim's UCI calls `wwan` the cellular interface; the panel labels it by what it really is ("Wi-Fi uplink").
  So Wi-Fi restart or very low Wi-Fi power also cuts the router's own internet.
- No RTC: the clock is wrong until it has internet (NTP), so log times can be off.
- When the router has no internet, packages can still be installed from the Mac: run a small relay on the Mac's
  LAN IP that forwards `/snapshots/...` to downloads.openwrt.org, and add it with `apk --repository`. Signatures are
  still checked. Stop the relay afterwards.

## Router-side rules

- Shell, ucode, uhttpd, ubus, tc, nft only. No Python, Node or other runtimes on the router.
- netsim itself stays under 1 MB installed (kernel modules excluded).
- All hardware specifics live in `/etc/config/netsim` (UCI). Never hard-code interface names, subnets or ports.
- No CDN or external requests from the web panel. Panel files total under 150 KB (`rig/test_panel.py` checks it;
  144 KB on 4 Dec 2026). This cap is ours, chosen to keep the panel fast from a slow router; it is not the flash
  and can be raised if a feature needs it.

## Safety rules (mandatory, each needs a test)

- S1 The router's own API, panel and SSH traffic is exempt from every impairment, including full drop and brownout.
  Wi-Fi actions refuse (`409 would_cut_requester`) to kick the requester's own MAC, or restart Wi-Fi / set
  transmit power ≤ 5 dBm when the request comes over Wi-Fi.
- S2 DHCP and ARP on the LAN keep working during every impairment, except F13's deliberate variants, F33 IP rotation
  and F35 turn off (router silent to everyone but the requester).
- S3 Every impairment has a deadline unless `hold: true` is sent explicitly; removed within 2 s of the deadline.
- S4 procd restarts a dead controller from a clean network; a watchdog clears all netsim tc/nft state if the controller is down > 10 s.
- S5 Active state is never persisted (RAM / `/tmp` only). Reboot = clean network.
  Exception (user's decision, 4 Dec 2026): the modem keeps its radio mode (4G/3G) across power cycles, so netsim
  writes an undo record, `/etc/netsim/modem-mode.restore`, before changing it and deletes it once the mode is restored.
  It holds only the mode to restore, never active state.
- S6 `POST /reset` is idempotent, always succeeds, finishes in < 2 s.
- S7 Uninstalling leaves the router's network config exactly as before.
- S8 API and panel listen on LAN only; never exposed on WAN or cellular.
- S9 Random token generated at first install; every endpoint except `GET /health` returns 401 without it.
  Exception (user's request, 4 Dec 2026): `POST /login` trades the panel password (salted hash in UCI, set with
  `netsim-passwd` on the router, or created from the panel while none is set) for the token; `POST /password`
  creates it without a token only while none exists, otherwise needs the token and the current password. Never put the user's password in a file, command or log.
- S10 All input validated and clamped; no request value ever reaches a shell command unescaped.
- S11 Never edit fw4's ruleset, `/etc/config/network` or wireless config. Use runtime commands a reboot undoes.
  All netsim nft rules live in one table, `inet netsim`; reset = `nft delete table inet netsim`.
  Exception: F35 turn off also uses `bridge netsim` (LAN bridge hooks); reset and the watchdog delete it too.
  Configuration (not active state) may persist: device names in `/etc/config/netsim`, reserved IPs as
  `config host` sections in `/etc/config/dhcp` tagged `option netsim '1'` (so uninstall removes exactly those).

## Decisions so far (and why)

Engine and API
- Shaped class = HTB → netem → tbf. tbf bounds the queue in bytes; a packet-count queue let TCP build minutes of delay.
- `latency_ms` is added round trip, split evenly between directions. `loss_pct` is round-trip loss (each direction
  gets 1−√(1−L)), so a 10% preset shows ~10% in ping, not ~19%.
- Forwarded IPv6 is dropped while any rule is active, so nothing bypasses the impairment.
- Rules aimed at a device use its MAC and follow it to a new IP (needed for IP rotation).
- Optional `label` on every change, shown in Active now and the log, so people know why a rule exists.
- Per-device "cut open connections every X s" = `POST /block` `kill_established` with `repeat_every_s`.
- Uplink failover uses both uplinks up with route metrics (one-time setup in INSTALL.md); select/kill use
  `ubus call network.interface.<x> down/up`.
- Turn off (F35) was added by the user: Ethernet ports down, Wi-Fi down, LAN bridge silenced, then a staged boot
  (LAN first, then DHCP/DNS/Wi-Fi, then internet). The requester keeps the panel (S1). Needs `kmod-nft-bridge`.
- IP rotation (F33) and reserved IPs (F34) were added by the user. Rotation is runtime only; reservations persist.

Panel (it is for people who don't know networking)
- Plain words everywhere: describe what the user will see ("Offline 10 s every 60 s"), not the mechanism.
  Rules, log events and router-wide actions all have plain descriptions (`describeRule`, `logMessage` in app.js).
- **The screen changes first, the request follows** (user's request): every action shows its result at once
  through a pending overlay (`pend` / `paint()` in app.js) and rolls back with an error if the router refuses.
  Status polls never overwrite pending changes. Keep this for every new control.
- Shared "For how long" (1 / 5 / 15 min, 1 hour, Hold) and Label apply to everything started from the page,
  except Turn off, which has its own "Off for" (short power cuts are the common test) and boot time (up to 2 min).
- **Quick start** at the top (user's request, for new users): five one-tap levels for all devices, from
  "A bit slow" to "Barely working", each a built-in preset plus random drops. Levels are rules labelled
  "Quick start: <name>"; picking another level adds the new rules before removing the old (no normal gap).
- **Each device** row: quality, drops (offline Y s every X s, or random), internet on/blocked, cut open connections.
- Reserved IPs fill in the device's current IP automatically.
- Destructive router-wide actions (Turn off, Wi-Fi restart, modem reboot) need a second tap.
- Features that only existed in the API/MCP (Turn off, Wi-Fi, Internet connection, modem) now have panel cards.

## Working rules

- Finish each phase and pass its tests before starting the next.
- Check OpenWrt package names and ucode/uhttpd behaviour against current docs, not memory.
- A feature is "verified" only if its acceptance test passed on the rig or on hardware. Cellular and Wi-Fi
  features are `hardware-pending` until tested on the real router.
- If the kernel lacks something (netem, IFB…), stop and say so. Never mock the kernel and call it tested.
- If a requirement can't be met on the TL-MR6400, stop and raise it.
- When adding a feature: API + `docs/API.md` + `openapi.yaml` + MCP tool + panel control + tests, together.
- Never print or repeat the API token, the Wi-Fi password or the user's password.
- Never install unsigned third-party packages (`--allow-untrusted`) on the router; give the user the command.
- The user types sudo passwords themselves. Commit only when asked.
- Helper agents may read the real router but never change it; deploys go through `router/deploy.sh`.

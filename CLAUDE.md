# netsim

Software that turns an OpenWrt router (TP-Link TL-MR6400 v7) into a controllable bad-internet simulator.
Full requirements: `docs/REQUIREMENTS.md`. Current plan and status: `PLAN.md`.

## Layout

```
router/engine/      tc, nft, dns, uplink, wifi modules
router/controller/  desired state, timers, scenarios, event log
router/api/         uhttpd ucode handlers
router/www/         web panel (static HTML/CSS/JS, no build step, no CDN)
router/files/       init script, UCI defaults, presets.json, scenarios.json
mcp/                netsim-mcp (TypeScript, stdio)
rig/                virtual network + acceptance tests
image/              Image Builder script for the TL-MR6400 v7 firmware
docs/               REQUIREMENTS.md, INSTALL.md, API.md, openapi.yaml, HARDWARE.md
```

## Machines (OrbStack on the Mac)

- `netsim-rig`: Ubuntu 26.04 arm64. Test rig: network namespaces, tc, nft, iperf3. Run tests here as root.
- `netsim-build`: Ubuntu 24.04 amd64 (Rosetta). Image Builder only. Do not upgrade it to 26.04:
  GNU tar there fails under x86 emulation ("Function not implemented").
- Run a command in a machine: `orb -m netsim-rig -u root <cmd>`. The Mac's home folder is mounted at the same path.
- Don't extract large archives onto the shared Mac folder; use the machine's own disk.

## Commands

- Build firmware: `orb -m netsim-build ./image/build.sh` → `image/out/` (gitignored)
- Tests: `make test` (Phase 1; not written yet)

## Target facts (checked 4 Dec 2026)

- TL-MR6400 v7: `ramips/mt76x8`, `mipsel_24kc`, MT7628N 580 MHz single core, 16 MB flash, 64 MB RAM,
  4 × 100 Mbit Ethernet, 2.4 GHz only, LTE modem over QMI (`/dev/cdc-wdm0`, `uqmi`).
- OpenWrt support is **snapshot only**. Pinned build: `r38717-22c74e201c`, kernel 6.18.66. Package manager is `apk`.
- The rig kernel has no `matchall` tc classifier: redirect to IFB with `u32 match u32 0 0`.

## Router-side rules

- Shell, ucode, uhttpd, ubus, tc, nft only. No Python, Node or other runtimes on the router.
- netsim itself stays under 1 MB installed (kernel modules excluded).
- All hardware specifics live in `/etc/config/netsim` (UCI). Never hard-code interface names, subnets or ports.
- No CDN or external requests from the web panel.

## Safety rules (mandatory, each needs a test)

- S1 The router's own API, panel and SSH traffic is exempt from every impairment, including full drop and brownout.
- S2 DHCP and ARP on the LAN keep working during every impairment, except F13's deliberate variants.
- S3 Every impairment has a deadline unless `hold: true` is sent explicitly; removed within 2 s of the deadline.
- S4 procd restarts a dead controller from a clean network; a watchdog clears all netsim tc/nft state if the controller is down > 10 s.
- S5 Active state is never persisted (RAM / `/tmp` only). Reboot = clean network.
- S6 `POST /reset` is idempotent, always succeeds, finishes in < 2 s.
- S7 Uninstalling leaves the router's network config exactly as before.
- S8 API and panel listen on LAN only; never exposed on WAN or cellular.
- S9 Random token generated at first install; every endpoint except `GET /health` returns 401 without it.
- S10 All input validated and clamped; no request value ever reaches a shell command unescaped.
- S11 Never edit fw4's ruleset, `/etc/config/network` or wireless config. Use runtime commands a reboot undoes.
  All netsim nft rules live in one table, `inet netsim`; reset = `nft delete table inet netsim`.

## Working rules

- Finish each phase and pass its tests before starting the next.
- Check OpenWrt package names and ucode/uhttpd behaviour against current docs, not memory.
- A feature is "verified" only if its acceptance test passed on the rig or on hardware. Cellular and Wi-Fi
  features are `hardware-pending` until tested on the real router.
- If the kernel lacks something (netem, IFB…), stop and say so. Never mock the kernel and call it tested.
- If a requirement can't be met on the TL-MR6400, stop and raise it.

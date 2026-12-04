# netsim

netsim turns an OpenWrt router into a controllable bad-internet simulator. It is built and tested on a TP-Link
TL-MR6400 v7, and other OpenWrt routers should work too (see [Other OpenWrt routers](#hardware-and-status)).
A device joins the router by Wi-Fi or cable and gets whatever network conditions you apply: slow, laggy, lossy,
intermittent, or connected but broken. Nothing is installed on the device under test.

**Built for AI.** netsim comes with an MCP server, so any AI tool that speaks the Model Context Protocol (Claude
Code, the Claude desktop app, Cursor, VS Code and others) can connect to the router and control the network
itself. An AI agent testing your app can make the connection slow, cut it mid-request, break DNS or switch to 4G,
watch how the app copes, and put everything back. Every API operation is an MCP tool, and on connect the server
explains netsim to the AI in plain text, so it needs no prior knowledge of netsim.

People use the same router from a web panel, and scripts and CI from an HTTP API.

![The netsim web panel: active changes with countdowns, one-tap Quick start levels and automatic tests](docs/images/panel-overview.png)

## Why it exists

Our apps run on tills, tablets, kiosks, printers and phones. They talk to cloud APIs over shop Wi-Fi and 4G.
They fail in the field in ways that are hard to reproduce at a desk:

- the connection drops in the middle of a request
- one backend is unreachable while the rest work
- DNS fails, for every name or for only some
- the router switches from cable to 4G
- the router loses power and boots again
- 4G is slow, lossy and jittery
- large packets get stuck on a path (a silent path-MTU black hole)

netsim lets anyone recreate these conditions on purpose, for a set time.

### Why a router and not a proxy on a laptop

- It works for any device that can join a network. There is no proxy setting, certificate or app change.
- It covers faults a proxy cannot: Wi-Fi kicks and weak signal, DHCP and IP changes, DNS faults and uplink
  switching.

### What it deliberately does not do

netsim does not fake HTTP errors (500s, one slow endpoint) or TLS faults. App traffic is encrypted, so a proxy
on a laptop such as Charles or mitmproxy does that properly. Use both: netsim for the network, a proxy for the
HTTP layer.

## What you can simulate

Every change is a rule. A rule applies to all devices, to chosen devices (by MAC address) or to a destination.
Every rule has a deadline.

**Link quality**
- Speed caps, added latency, jitter, packet loss and damaged packets, per direction if you want.
- Presets such as `good_4g`, `poor_4g`, `3g` and `2g_edge`, and your own saved presets.
- Five one-tap "Quick start" levels in the panel, from "A bit slow" to "Barely working".

**Outages**
- Drop everything, offline then back, flaps (for example 5 s down, 25 s up), random drops and brownouts.
- "Large data gets stuck": big packets silently disappear while small ones pass.

**Blocking**
- Block a host name, address or port. The app sees a time-out or an instant refusal.
- Block steadily or on and off ("10 s every minute").
- Cut a device's open connections, once or every X seconds.

**DNS faults**
- Time-out, NXDOMAIN, SERVFAIL or slow answers, for chosen names or all.
- Partial faults: a share of lookups fail, or the same names always fail.

**Wi-Fi**
- Kick one client or every client, restart Wi-Fi, or lower the transmit power for a while.

**Addresses**
- IP rotation: devices get new IP addresses, once or repeatedly.
- Reserved IPs: pin a device to an address.

**Uplink and modem**
- Use Ethernet or 4G only, automatic failover, or cut one uplink.
- Restart the modem, or force 4G or 3G.

**Turn off**
- The router acts as if it lost power, then boots in stages: LAN first, then DHCP, DNS and Wi-Fi, then internet.

**Scenarios and automatic tests**
- Scenarios chain steps over time. Built-in automatic tests run for 5 or 10 minutes and mix speed, drops, DNS
  faults, Wi-Fi kicks, IP changes and Turn off.
- "Switch automatically" scenarios flip between uplinks.

**What it's talking to**
- See the host names each device looked up lately, most data first, and block one in a tap.

## Three ways to control it

All three use one HTTP API on the router. Anything the panel or MCP can do is an API feature first.

### Web panel

Open `http://192.168.1.1:8080` from a device on the router's LAN. It works on a phone and uses plain words:
"Offline 10 s every 60 s", not tc and nft. The page shows each change at once and rolls it back with an error
if the router refuses. It needs no internet and loads nothing from outside.

Each device is one line with its quality, drops and an internet switch. Rarely used options are folded away.

### HTTP API

For scripts and CI. The full reference is [docs/API.md](docs/API.md) and the machine-readable version is
[docs/openapi.yaml](docs/openapi.yaml).

```sh
NETSIM=http://192.168.1.1:8080/api/v1
TOKEN=<your token>
```

Make one device's link a poor 4G for two minutes:

```sh
curl -s -X POST -H "Authorization: Bearer $TOKEN" \
  -d '{"preset":"poor_4g","overrides":{"loss_pct":5},"target":{"devices":["192.168.1.120"]},"duration_s":120,"label":"checkout test"}' \
  $NETSIM/conditions
```

Flap the link: 5 s down, 25 s up, for 10 minutes:

```sh
curl -s -X POST -H "Authorization: Bearer $TOKEN" \
  -d '{"mode":"flap","down_s":5,"up_s":25,"target":{"devices":["192.168.1.120"]},"duration_s":600}' \
  $NETSIM/outage
```

Refuse connections to one backend, then remove everything:

```sh
curl -s -X POST -H "Authorization: Bearer $TOKEN" \
  -d '{"dest":"api.example.com","port":443,"proto":"tcp","mode":"refuse","duration_s":60}' $NETSIM/block
curl -s -X POST -H "Authorization: Bearer $TOKEN" $NETSIM/reset
```

Values out of range are clamped, and the response lists what was clamped. Invalid input changes nothing.

### MCP server

`mcp/` holds `netsim-mcp`, a stdio MCP server that lets any MCP-capable AI tool (Claude Code, the Claude desktop
app, Cursor, VS Code and others) change network conditions while it tests your app. It has a tool for every API operation, and on connect it sends an overview
so an assistant that knows nothing about netsim can use it. Run it on a machine on the router's LAN.

```sh
cd mcp
npm install
npm run build
claude mcp add netsim \
  -e NETSIM_URL=http://192.168.1.1:8080 \
  -e NETSIM_TOKEN=<token> \
  -- node /absolute/path/to/mcp/dist/index.js
```

That example is for Claude Code. Other tools take the same command, `node /absolute/path/to/mcp/dist/index.js`,
with the two environment variables, in their own MCP settings. Needs Node 20 or later. Setup for the Claude desktop app, the tool list and the error messages are in
[mcp/README.md](mcp/README.md). Requests carry `X-Netsim-Source: mcp`, so the event log shows which changes came
from the assistant.


## Screenshots

Taken from the panel running against the test mock, with sample devices, not a real network.

**Each device on one line.** Options opens rename, cutting open connections, and what the device is talking to,
with the most-used names first. Block a name in two taps.

![Each device card with one device's options open, showing the names it looked up and how much data each used](docs/images/panel-device-options.png)

**Network quality, DNS faults, drops and outages.** Most cards have one-tap patterns that fill in the fields.

![Network quality, DNS faults, Scheduled drops and Outages cards](docs/images/panel-cards.png)

**Custom network quality.** Delay, jitter, loss and speed, per direction if you need it.

![Network quality card with custom settings open](docs/images/panel-network-quality.png)

**The router itself.** IP addresses and reservations, turning the router off and on, Wi-Fi kicks and signal
strength, and switching between internet connections, by hand or automatically.

![IP addresses, Turn off the router, Wi-Fi and Internet connection cards](docs/images/panel-router.png)

**On a phone.** The panel is built to be used from a phone next to the device under test.

<img src="docs/images/panel-phone.png" width="320" alt="The netsim panel on a phone, showing the active changes with countdowns">

## Typical uses

**Check an app's offline handling.** Start "Offline 30 s, then back" for the test device. Watch what the app
shows while it is offline and whether it recovers by itself when the link returns.

**Check a till survives a 4G failover.** With a cable and a SIM, run the "Switch automatically" scenario. The
till sees a short drop, open connections cut (the public IP changes) and the new link's speed.

**Run CI tests under poor 4G.** A job applies `poor_4g` through the API with a `duration_s`, runs the app's
tests on a device on the router, then calls `POST /reset`.

**Reproduce a field bug.** "Payments fail when the connection drops mid-request": cut the device's open
connections every 30 s, or block the payment backend 10 s every minute, and watch the app.

**Let an assistant explore.** Give Claude the MCP server and ask it to test your app's checkout under slow,
lossy and broken networks, and to reset when done.

## Safety

netsim is built so a test cannot lock you out or leave the network broken.

- The router's own API, panel and SSH traffic is never impaired. Wi-Fi actions refuse to kick the device that
  sent the request, or to lower the signal so far that it would cut it off.
- DHCP and ARP on the LAN keep working during impairments, except the deliberate variants (IP rotation and
  Turn off).
- Every impairment has a deadline, unless you send `hold: true` on purpose. It is removed within 2 s of the
  deadline.
- Active state lives in memory only. A reboot gives a clean network. One exception: the modem keeps its 4G or 3G
  mode across power cycles, so netsim writes an undo record before changing it and deletes it after restoring.
- If the controller dies, procd restarts it from a clean network. A watchdog clears all netsim rules if the
  controller is down for more than 10 s.
- `POST /reset` always succeeds, can be repeated and finishes in under 2 s.
- The API and panel listen on the LAN only, never on WAN or cellular.
- Every endpoint except `GET /health` needs a token (or a panel password that trades for it). The token is random
  and made at first install.
- netsim never edits the firewall, `/etc/config/network` or the wireless config. It uses runtime commands that
  a reboot undoes. Uninstalling leaves the router's network configuration as it was.

## Hardware and status

**Target: TP-Link TL-MR6400 v7**
- `ramips/mt76x8`, `mipsel_24kc`, MT7628N at 580 MHz, single core.
- 16 MB flash, 128 MB RAM, four 100 Mbit Ethernet ports, 2.4 GHz Wi-Fi only.
- LTE modem over QMI (`/dev/cdc-wdm0`).
- OpenWrt supports this model in snapshot builds only. The pinned build is `r38717-22c74e201c` (kernel 6.18.66),
  and the package manager is `apk`. Snapshot kernel modules must match the exact kernel, so netsim ships as
  firmware with every dependency built in.
- netsim itself is about 220 KB installed.

**Other OpenWrt routers.** netsim is not tied to this model. Nothing in the code names an interface, subnet or
port: every hardware detail lives in `/etc/config/netsim`. So other routers that run a current OpenWrt should work
once that file matches them. Only the TL-MR6400 v7 has been tested so far. Reports and fixes for other models are
welcome.

What a router needs:
- OpenWrt with `apk` (current snapshots and releases), and these packages: `kmod-sched-core`, `kmod-sched`,
  `kmod-netem`, `kmod-ifb`, `kmod-sched-connmark`, `uhttpd`, `uhttpd-mod-ucode`, `ucode` with its `fs`, `uloop`,
  `ubus`, `uci`, `socket` and `digest` modules, `conntrack`, `kmod-nf-conntrack-netlink` and `kmod-nft-bridge`.
  The list is kept in `image/build.sh`.
- About 1 MB of free flash for netsim. The tested router has 128 MB of RAM.
- For Wi-Fi features, a radio driven by hostapd. For modem features, a QMI modem (`uqmi`). The other features
  don't need either.

On a release build, install the packages from the feed and then run `router/deploy.sh`. On a snapshot build, the
kernel modules must match the exact kernel, so build firmware with them included: `image/build.sh` takes the
router's profile in `PROFILE` (the Image Builder for your router's target is needed too). Details are in [docs/INSTALL.md](docs/INSTALL.md).

**Verified and pending**
- Verified on the test rig (a real OpenWrt container): shaping, outages, blocks, DNS faults, DHCP and IP changes,
  scenarios, the panel, the API and MCP. All of these are also in daily use on a TL-MR6400.
- Hardware-pending: the modem features (radio mode, modem restart, mobile data) and real cable-to-4G failover.
  The test router has no SIM and no WAN cable yet. Its internet is a Wi-Fi client link.
- Wi-Fi features are hardware-pending until `rig/test_wifi_hw.py` passes on the router with Wi-Fi enabled.
- The router has no battery-backed clock, so log times can be wrong until it has internet.

Phase-by-phase status and open questions are in [PLAN.md](PLAN.md).

## Getting started

Full steps are in [docs/INSTALL.md](docs/INSTALL.md).

1. **Keep a way back.** Download TP-Link's own v7 firmware first.
2. **Build the firmware** (netsim built in). The build runs in an Ubuntu 24.04 amd64 machine:
   ```sh
   make firmware
   ```
   Images land in `image/out/`.
3. **Flash it** with TFTP recovery (hold reset while powering on). INSTALL.md has the addresses and steps.
4. **Log in.** The LAN is `192.168.1.1`. Root has no password at first:
   ```sh
   ssh root@192.168.1.1
   ```
   Set a password with `passwd`, then read the token with `uci get netsim.main.token`.
5. **Give it an uplink:** Ethernet on the WAN port, a 4G SIM with its APN, or a Wi-Fi client link. Turn on the
   Wi-Fi access point for Wi-Fi devices. Both are one-time settings in INSTALL.md.
6. **Open the panel** at `http://192.168.1.1:8080` and create a panel password on first use, or sign in with the
   token.
7. **Join a device** to the router and pick a Quick start level.

To update a router that already runs netsim, without reflashing:

```sh
make install-router ROUTER=root@192.168.1.1
```

It keeps the token, password, device names and custom presets. To remove netsim, run `netsim-uninstall` on the
router.

## Development

```
router/engine/      tc, nft, dns, dhcp, uplink, wifi, power modules (the commands)
router/controller/  netsimd.uc (rules, timers, log) and per-feature controllers
router/api/         uhttpd ucode handlers, auth
router/www/         web panel: index.html, app.js, style.css (no build step, no CDN)
router/files/       init script, UCI defaults, watchdog, uninstall, presets, scenarios
router/deploy.sh    install or update netsim on a running router over SSH
mcp/                netsim-mcp (TypeScript, stdio)
rig/                Docker test rig (real OpenWrt container) and tests
image/              Image Builder script for the TL-MR6400 v7 firmware
tools/              panel-dev.py: serve the panel locally and forward /api to a router
docs/               REQUIREMENTS.md, INSTALL.md, API.md, openapi.yaml
```

On the router, only shell, ucode, uhttpd, ubus, tc and nft are used. netsim stays under 1 MB installed, and the
panel files stay under 160 KiB.

**Tests**
- `make test` brings up the Docker rig, runs every test file and tears the rig down.
  `TESTS=T03LinkQuality KEEP=1 make test` runs one group and keeps the rig.
- `make test-static` (or `NETSIM_SKIP_LIVE=1 python3 rig/test_panel.py`) checks the panel with no rig: no
  external URLs, the size budget, and that every call the panel makes exists in `openapi.yaml`.
- `make test-mcp` runs the MCP server's unit, stdio and schema tests.
- `make test-hardware NETSIM_URL=... NETSIM_TOKEN=...` runs the hardware test plans against a real router.
- A feature counts as verified only when its acceptance test has passed on the rig or on hardware.

When you add a feature, add the API, `docs/API.md`, `docs/openapi.yaml`, the MCP tool, the panel control and the
tests together.

**Docs**
- [docs/REQUIREMENTS.md](docs/REQUIREMENTS.md): what netsim must do
- [docs/INSTALL.md](docs/INSTALL.md): flash, uplinks, Wi-Fi, update, remove
- [docs/API.md](docs/API.md) and [docs/openapi.yaml](docs/openapi.yaml): the HTTP API
- [mcp/README.md](mcp/README.md): the MCP server
- [PLAN.md](PLAN.md): plan, status and open questions

## Licence

MIT. See [LICENSE](LICENSE).

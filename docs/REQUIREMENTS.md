# Bad Internet Simulator: Requirements for Claude Code

Dec 4, 2026 · @Ardian

## 1. Brief

Build **netsim**: software that turns an OpenWrt router into a controllable bad-internet simulator. Any device that joins the router by Wi-Fi or cable gets whatever network conditions are currently applied: slow, laggy, lossy, intermittent, or connected but broken. Nothing is installed on the devices under test.

It is controlled three ways, all backed by one HTTP API on the router:

- a web panel, usable from a phone
- direct API calls from scripts and CI
- an MCP server, so Claude can change network conditions itself while testing an app

Deliverables:

1. `netsim` router package: engine, controller, HTTP API and web panel
2. `netsim-mcp`: an MCP server that runs on a developer machine and wraps the API
3. A test harness that proves the engine works without router hardware
4. Install and usage docs

The devices under test are assumed to be tills, tablets, kiosks, printers and phones running apps that talk to cloud APIs. Prioritise the failures those apps hit: drops mid-request, one backend unreachable, DNS failure, and uplink switchover.

## 2. Context and constraints

**The router has not arrived.** Everything must be built and tested without it, then installed on real hardware with configuration changes only. Section 8 covers how.

**Target hardware**

- Primary: GL.iNet GL-X750V2 (Spitz). 1 Ethernet WAN, 1 LAN, built-in 4G modem, dual-band Wi-Fi. Small MIPS CPU with limited flash and RAM.
- Secondary: Zbtlink ZBT-Z8102AX. 1 WAN, 4 LAN, M.2 modem, Wi-Fi 6, ARM64.
- The exact model is not confirmed (see open questions). Do not hard-code interface names, CPU architecture or modem type.

**Target OS**

- Stock OpenWrt 24.10.x, fw4 (nftables). Also work on 25.12, which uses `apk` instead of `opkg`: detect the package manager in the installer.
- Use only packages from the official OpenWrt feeds.

**Router-side constraints**

- No Python, Node or other heavy runtimes on the router. Use what OpenWrt ships: shell, ucode or Lua, `uhttpd`, `ubus`, `tc`, `nft`.
- Installed size under 1 MB, excluding kernel modules.
- The web panel is static HTML, CSS and JS with no build step and no external CDN requests. The router may have no internet when the panel is in use.
- All hardware specifics live in one UCI config file, `/etc/config/netsim`: LAN bridge, WAN interface, cellular interface, Wi-Fi interfaces, API port, token.

## 3. Architecture

Four layers. Each layer talks only to the one below it.

| Layer | Runs on | Job | Built with |
| --- | --- | --- | --- |
| MCP server and web panel | Dev machine / browser | Human and Claude front ends | MCP SDK (TypeScript or Python); static HTML and JS |
| HTTP API | Router | The single control surface, JSON over HTTP | `uhttpd` with ucode or Lua handlers |
| Controller | Router | Holds desired state, timers, scenarios and the event log; validates input | ucode, Lua or shell, started by procd |
| Engine | Router | Applies state to the kernel | `tc` (HTB + netem + IFB), `nft`, dnsmasq, `ubus`/hostapd, netifd |

**Engine design**

- Download shaping: an HTB tree with netem leaves on the egress of the LAN bridge.
- Upload shaping: redirect LAN bridge ingress to an IFB device and shape its egress. This works whichever uplink is active.
- Per-device and per-destination targeting: nftables marks or `tc` filters steer matching traffic into its own HTB class with its own netem leaf. Unmatched traffic goes to the default class.
- Blocking and DNS faults: a dedicated nftables table named `netsim`, so a reset is one `nft delete table` and never touches the fw4 ruleset.
- Domain-based rules: resolve through dnsmasq nftsets so the rule follows the domain's current IPs.
- Every engine action is idempotent. Applying the same state twice gives the same kernel configuration.

**Controller design**

- One desired-state object is the source of truth. Each API call edits it, then the engine reconciles the kernel to it.
- State is held in RAM (`/tmp`) only. A reboot or power cycle always returns the router to a clean network.
- One timer per active impairment for auto-revert, plus a scenario runner that steps through a timeline.

Required packages (confirm exact names against the target release): `tc-full`, `kmod-sched`, `kmod-netem`, `kmod-ifb`, `uhttpd`, and the ucode or Lua uhttpd module.

## 4. Functional requirements

IDs are for reference in commits and tests. P1 to P4 are the build phases in section 9.

**Link quality (P1)**

- F1 Latency: added delay in ms, set separately for download and upload.
- F2 Jitter: variation in ms, with optional correlation.
- F3 Packet loss: random percentage, and a burst mode using netem's Gilbert-Elliott model.
- F4 Bandwidth: separate download and upload caps in kbit/s.
- F5 Corruption, duplication and reordering, each as a percentage.

**Outages (P1)**

- F6 Full drop: all forwarded traffic is silently dropped for N seconds.
- F7 Flapping: repeat up for X seconds, down for Y seconds, for a total duration.
- F8 Brownout: the link stays up at a crawl (see presets).
- F9 Random outages: drops of random length within given bounds, at a given average rate.

**Connected but broken (P1 for F10 and F11, P3 for the rest)**

- F10 Block a destination by IP, CIDR or domain, optionally by port. Two modes: `blackhole` (silent drop, the client hangs until timeout) and `refuse` (TCP reset or ICMP unreachable, the client fails at once).
- F11 Drop established connections: kill existing flows to a destination while allowing new ones, to simulate a request dying mid-flight.
- F12 DNS failure: modes `timeout`, `nxdomain`, `servfail` and `slow` (delay in ms), for all names or a list of domains.
- F13 No-internet Wi-Fi: devices stay associated and keep a DHCP lease, but nothing is forwarded.
- F14 Block DNS-over-HTTPS and DNS-over-TLS on request, so DNS faults cannot be bypassed.

**Uplink (P4, needs hardware)**

- F15 Select uplink: Ethernet WAN, cellular, or automatic failover.
- F16 Kill one uplink to trigger failover, and restore it.
- F17 Report the active uplink, its IP and, for cellular, signal strength.

**Wi-Fi (P4, needs hardware)**

- F18 Disconnect a client by MAC, once or repeatedly.
- F19 Set transmit power per radio.

**Targeting (P1)**

- F20 Every link-quality and block rule takes an optional `target`: all devices (default), one or more devices by IP or MAC, and optionally a destination IP, CIDR or domain.
- F21 Rules for different targets can be active at once. One device can be on a preset while the rest are normal.
- F22 List connected devices with IP, MAC, hostname, and wired or wireless.

**Presets (P1)**

Ship these as editable JSON. The values are starting points, not measurements.

| Preset | Down | Up | Added latency | Jitter | Loss |
| --- | --- | --- | --- | --- | --- |
| `good_4g` | 20 Mbit/s | 8 Mbit/s | 60 ms | 15 ms | 0% |
| `poor_4g` | 4 Mbit/s | 1 Mbit/s | 150 ms | 60 ms | 2% |
| `3g` | 1.5 Mbit/s | 750 kbit/s | 300 ms | 50 ms | 0.5% |
| `2g_edge` | 240 kbit/s | 200 kbit/s | 800 ms | 100 ms | 1% |
| `congested_wifi` | 3 Mbit/s | 1 Mbit/s | 80 ms | 120 ms | 5%, bursty |
| `satellite` | 10 Mbit/s | 2 Mbit/s | 650 ms | 30 ms | 1% |
| `lossy` | no cap | no cap | 20 ms | 5 ms | 10% |
| `brownout` | 50 kbit/s | 50 kbit/s | 1500 ms | 500 ms | 10% |

- F23 Users can add, edit and delete custom presets. Custom presets persist across reboots; active state does not.

**Scenarios (P3)**

- F24 A scenario is a named, ordered list of steps. Each step is any API action plus a hold time.
- F25 Scenarios can be run, stopped, and queried for the current step. Stopping a scenario resets the network.
- F26 Ship four built-in scenarios: gradual degrade then recover; drop for 30 seconds mid-session; flaky evening (random short outages over 10 minutes); one backend down for 60 seconds while everything else works.

**Observability (P1)**

- F27 Event log: every change, auto-revert and scenario step, with a UTC timestamp in ISO 8601 with milliseconds, the source (panel, API or MCP), and the full parameters. Kept in RAM, last 1,000 events.
- F28 Status returns the complete active state, the time remaining on each timer, and the kernel's own counters (packets sent, dropped and delayed per class) so callers can verify an impairment is taking effect.

**Web panel (P2)**

- F29 One page, mobile first: current status, preset buttons, sliders for F1 to F4, outage buttons with duration, block and DNS controls, device list with per-device targeting, scenario runner, live event log.
- F30 A large, always-visible Reset button and a countdown for each active timer.

## 5. HTTP API

Base URL `http://<router-lan-ip>:8080/api/v1`. JSON in and out. Every request carries `Authorization: Bearer <token>`. The web panel uses this same API and nothing else.

| Method and path | Purpose |
| --- | --- |
| `GET /status` | Full active state, timers remaining, active uplink, kernel counters |
| `GET /devices` | Connected devices (F22) |
| `GET /presets` | List presets |
| `PUT /presets/{name}` / `DELETE /presets/{name}` | Create, edit or delete a custom preset |
| `POST /conditions` | Apply a preset or custom link-quality values (F1 to F5) |
| `POST /outage` | Start a drop, flap, brownout or random outages (F6 to F9) |
| `POST /block` | Block a destination or kill its established flows (F10, F11) |
| `POST /dns` | Apply a DNS fault (F12, F14) |
| `POST /uplink` | Select or kill an uplink (F15, F16) |
| `POST /wifi/kick` / `POST /wifi/txpower` | Wi-Fi actions (F18, F19) |
| `GET /rules` / `DELETE /rules/{id}` | List active rules, or remove one |
| `GET /scenarios` / `PUT /scenarios/{name}` | List or define scenarios |
| `POST /scenarios/{name}/run` / `POST /scenarios/stop` | Run or stop a scenario |
| `POST /reset` | Remove everything and return to a clean network |
| `GET /log?since=<timestamp>` | Event log (F27) |
| `GET /health` | Liveness check, no auth, returns version |

**Conventions**

- Every `POST` that changes the network accepts `duration_s` and `target`.
- `duration_s` defaults to 300 and is capped at 3600. `"hold": true` keeps a rule until reset, and must be sent explicitly.
- Every change returns `200` with the rule `id`, the parameters actually applied after clamping, `expires_at`, and the resulting full state. Callers never need a second request to confirm.
- Errors return a 4xx with `{"error": {"code", "message", "field"}}`. Invalid input changes nothing.
- Units are fixed and named in the field: `_ms`, `_kbit`, `_pct`, `_s`.

**Example**

```json
POST /api/v1/conditions
{
  "preset": "poor_4g",
  "overrides": { "loss_pct": 5 },
  "target": { "devices": ["192.168.8.120"] },
  "duration_s": 120
}
```

```json
{
  "id": "r-7",
  "applied": {
    "down_kbit": 4000, "up_kbit": 1000,
    "latency_ms": 150, "jitter_ms": 60, "loss_pct": 5
  },
  "target": { "devices": ["192.168.8.120"] },
  "expires_at": "2026-12-04T14:32:10.000Z",
  "state": { "...": "full status object" }
}
```

Write an OpenAPI 3 file for the API and keep it in the repo. Generate the MCP tool schemas from it or test them against it.

## 6. MCP server

`netsim-mcp` runs on a machine on the router's LAN, such as the laptop running Claude Code or the Claude desktop app. It is a thin, stateless wrapper over the HTTP API.

- Transport: stdio.
- Configuration: environment variables `NETSIM_URL` and `NETSIM_TOKEN`.
- Language: TypeScript or Python with the official MCP SDK.
- It holds no state and makes no decisions. All validation and safety live on the router.

| Tool | Wraps | Notes |
| --- | --- | --- |
| `get_status` | `GET /status` | Call first, and after each change if in doubt |
| `list_devices` | `GET /devices` | To find the device under test |
| `list_presets` | `GET /presets` |  |
| `apply_preset` | `POST /conditions` | Preset name, optional overrides, target, duration |
| `set_conditions` | `POST /conditions` | Custom latency, jitter, loss and bandwidth |
| `start_outage` | `POST /outage` | Drop, flap, brownout or random |
| `block_host` | `POST /block` | Blackhole, refuse, or kill established flows |
| `break_dns` | `POST /dns` |  |
| `switch_uplink` | `POST /uplink` |  |
| `kick_wifi_client` | `POST /wifi/kick` |  |
| `run_scenario` / `stop_scenario` | Scenario endpoints |  |
| `remove_rule` | `DELETE /rules/{id}` |  |
| `reset_network` | `POST /reset` | Call at the end of every test |
| `get_event_log` | `GET /log` | For lining up against app logs |

**Tool design for an AI caller**

- Each tool description states what the impairment looks like to an app, its units, its default duration, and that it auto-reverts.
- `duration_s` is a required argument on every impairing tool, so the model always chooses a time limit deliberately.
- Results are short text summaries followed by the JSON, for example: `Applied poor_4g to 192.168.8.120 for 120 s. Reverts 14:32:10 UTC.`
- If the router is unreachable, return a clear error that says so and suggests checking that the machine is on the simulator's network. Do not retry in a loop.
- Include a README section with the config snippet for Claude Code and for the Claude desktop app.

## 7. Safety and non-functional requirements

This box breaks networks on command. These rules are mandatory and each needs a test.

**The control channel is never impaired**

- S1 Traffic to and from the router's own API port, web panel and SSH is exempt from every impairment, including a full drop and a brownout. Note that a qdisc on the LAN bridge egress also sees packets the router itself sends, so the exemption needs an explicit class or filter.
- S2 DHCP and ARP on the LAN keep working during every impairment except F13's deliberate variants.

**Everything reverts**

- S3 Every impairment has a deadline unless `hold` is sent explicitly. The controller removes it within 2 seconds of the deadline.
- S4 If the controller process dies, procd restarts it and it starts from a clean network. A separate lightweight watchdog clears all `tc` and `nft` netsim state if the controller has been down for more than 10 seconds.
- S5 Active state is never persisted. Reboot or power cycle gives a clean network.
  Exception (4 Dec 2026): the modem's 4G/3G mode survives power cycles inside the modem, so netsim keeps an undo
  record of the mode to restore (`/etc/netsim/modem-mode.restore`) until the original mode is back.
- S6 `POST /reset` is idempotent, always succeeds, and finishes in under 2 seconds.
- S7 Uninstalling the package leaves the router's network configuration exactly as it was before installation.

**Access**

- S8 The API and panel listen on the LAN interface only. The firewall must not expose the port on WAN or cellular.
- S9 A random token is generated on first install and shown once by the installer. Requests without it get `401`, except `GET /health`.
- S10 All input is validated and clamped to documented ranges. No request parameter is ever passed unescaped into a shell command.

**Isolation from the router's own config**

- S11 netsim never edits fw4's ruleset, the user's `/etc/config/network`, or wireless config files. Uplink and Wi-Fi actions use runtime commands (`ifup`/`ifdown`, `ubus`, `iw`) that a reboot undoes.

**Performance**

- N1 An API change is applied to the kernel in under 1 second on the primary target.
- N2 With no impairment active, throughput and latency through the router are within 5% of the same router without netsim installed.
- N3 Idle CPU use of the controller is negligible: no polling loops faster than once a second.

## 8. Testing without hardware, and acceptance criteria

**Test rig**

Build a virtual three-node network on a Linux host, with root:

```
client  <-- veth -->  router (netsim)  <-- veth -->  server
```

- Preferred: run the router node as real OpenWrt, either the x86-64 image in QEMU or the official `openwrt/rootfs` container run privileged. This tests the real `uhttpd`, ucode, `tc` and `nft` versions.
- Fast loop: plain Linux network namespaces for engine unit tests.
- netem and IFB are kernel modules. On macOS or Windows, run the rig inside a Linux VM. If the environment cannot load them, stop and say so. Do not mock the kernel and report the engine as tested.
- The server node runs `iperf3`, an HTTP server and a DNS server. The client node runs `ping`, `iperf3`, `curl` and `dig`.
- One command, `make test`, builds the rig, runs every test and tears it down.

**What cannot be tested yet**

Cellular (F15 to F17) and Wi-Fi (F18, F19) need the real router. Put each behind a small interface, write it against the OpenWrt documentation, unit-test it with recorded command output, and mark it `hardware-pending` in the status output and docs. Do not report these as verified.

**Acceptance criteria**

| Test | Pass condition |
| --- | --- |
| Latency 200 ms | Mean ping round trip rises by 200 ms, within 10% |
| Jitter 50 ms | Standard deviation of round trip is between 25 and 75 ms |
| Loss 10% | 7% to 13% lost over 2,000 pings |
| Bandwidth 1 Mbit/s down, 500 kbit/s up | `iperf3` measures each direction within 15% |
| Each preset | All four measures within the tolerances above |
| Full drop 10 s | Zero client-to-server packets pass; API on the router answers throughout |
| Auto-revert | Baseline restored within 2 s of the deadline |
| Reset | Baseline restored within 2 s; `tc` and `nft` show no netsim state |
| Per-device target | Client A impaired, client B at baseline, at the same time |
| Per-destination target | Traffic to server X impaired, to server Y at baseline |
| Block, blackhole mode | `curl` to the target times out; other hosts reachable |
| Block, refuse mode | `curl` to the target fails in under 1 s |
| Kill established flows | An open download aborts; a new connection succeeds |
| DNS faults | `dig` shows timeout, NXDOMAIN, SERVFAIL or the set delay, per mode |
| Controller killed | Network clean within 10 s; controller back and healthy |
| Bad input | 4xx returned, kernel state unchanged |
| No token | `401` on every endpoint except `/health` |
| Scenario run | Each step's conditions measured during its hold window; log matches |
| MCP round trip | Each tool, called through an MCP client, produces the expected API effect |
| Baseline overhead | N2 holds on the rig |

When the router arrives, the same client-side checks run against it from a laptop on its LAN. Provide that as `make test-hardware NETSIM_URL=...`.

## 9. Build phases, repo layout and open questions

**Phases**

Finish and pass the tests for each phase before starting the next. Phases 1 to 3 need no hardware.

1. **Engine and API.** Test rig first, then engine, controller, HTTP API, presets, targeting, outages, blocking, event log, and all section 7 safety rules. Output: fully usable with `curl`.
2. **Web panel.** F29 and F30.
3. **MCP server, scenarios and DNS faults.** `netsim-mcp`, F12 to F14, F24 to F26, OpenAPI file.
4. **Hardware features.** Uplink and Wi-Fi code written and marked `hardware-pending`, the installer, and the on-router test command. Verified only once the router is available.

**Repo layout**

```
netsim/
  router/
    engine/        tc, nft, dns, uplink, wifi modules
    controller/    state, timers, scenarios, log
    api/           uhttpd handlers
    www/           web panel
    files/         init script, UCI defaults, presets.json, scenarios.json
    Makefile       OpenWrt package definition
  mcp/             netsim-mcp server
  rig/             virtual network and acceptance tests
  docs/            INSTALL.md, API.md, openapi.yaml, HARDWARE.md
  install.sh       copies to a router over SSH, installs dependencies
  Makefile         test, test-hardware, package
  CLAUDE.md        build and test commands, conventions, safety rules S1 to S11
```

**Decisions already made**

- `latency_ms` means added round-trip time. By default it is split evenly between download and upload. `down_latency_ms` and `up_latency_ms` override the split.
- Jitter and loss values apply per direction unless a direction-specific field is given.
- IPv4 is required. IPv6 is treated the same way where `tc` and `nft` make that free; otherwise forwarded IPv6 is disabled while netsim is active and this is documented.
- The default LAN subnet and API port come from UCI config, not constants.

**Working rules for Claude Code**

- Check OpenWrt package names, ucode and uhttpd behaviour against current OpenWrt documentation rather than memory.
- Report honestly what was run. A feature is verified only if its acceptance test passed on the rig or on hardware.
- If a requirement cannot be met on the primary target's resources, stop and raise it. Do not quietly drop it.

**Open questions for Ardian**

- [ ] Which router model was ordered? This sets the default UCI config and the first hardware test.
- [ ] Is the router running stock OpenWrt or the manufacturer's firmware? Stock is assumed; the manufacturer's build may be much older.
- [ ] Which apps and devices will be tested first? This decides which built-in scenarios to tune.
- [ ] Which hosts count as critical backends (API, payment gateway, print service)? These become named block targets in the panel.
- [ ] Should the panel have a login page, or is the token in a saved link enough on a private test network?

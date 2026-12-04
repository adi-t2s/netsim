# netsim HTTP API

netsim's web panel and the MCP server (Phase 3) both use this API and nothing else, so anything they can do,
a script can do too. The machine-readable version is [`openapi.yaml`](openapi.yaml). `rig/test_openapi.py`
checks it against the running API.

## Contents

- [Basics](#basics): base URL, token, conventions, errors
- [What the numbers mean](#what-the-numbers-mean): how latency, loss and caps are applied
- [Endpoints](#endpoints)
- [Field reference](#field-reference)
- [Presets](#presets)
- [Event log actions](#event-log-actions)
- [Not yet available (501)](#not-yet-available-501)

## Basics

**Base URL:** `http://<router-lan-ip>:8080/api/v1`, for example `http://192.168.1.1:8080/api/v1`.
In the test rig it's `http://192.168.8.1:8080/api/v1`. The API listens on the LAN address only, never on WAN
or cellular. The web panel is at `http://<router-lan-ip>:8080/` and needs no token to load. It asks for the
panel password once (or the token, if no password is set).

**Token.** Every endpoint except `GET /health` and `POST /login` needs `Authorization: Bearer <token>`. If the token is
missing or wrong, the API returns `401`. netsim creates a random token when it's first installed. To read it,
log in to the router over SSH and run:

```sh
uci get netsim.main.token
```

The examples below use these shell variables:

```sh
NETSIM=http://192.168.1.1:8080/api/v1
TOKEN=$(ssh root@192.168.1.1 uci get netsim.main.token)
```

**Panel password.** To sign in to the panel with a password instead of the token, set one on the router over
SSH (it asks twice and stores only a salted hash; `netsim-passwd --clear` removes it):

```sh
ssh -t root@192.168.1.1 netsim-passwd
```

`POST /login` with `{"password": "…"}` (no token) returns `{"token": "…"}` when the password is right, `401`
when it's wrong, `409 password_not_set` if none is set, and `429` for 60 s after 5 wrong passwords in a row.
The panel uses it; scripts and the MCP server keep using the token.

`POST /password` with `{"password": "…"}` sets the panel password (8–256 characters) and returns `{"ok": true,
"token": "…"}`. While no password is set, it needs no token: that's how the panel's first-time "Create a password"
screen works, so whoever opens the panel first on the LAN can create it. Once one is set, changing it needs the
token **and** `current_password`. `netsim-passwd --clear` over SSH removes it if you're locked out.

**Request source.** You can add a `X-Netsim-Source: api | panel | mcp` header to record which tool sent a
request. The value shows as `source` in rule views and log events. If you leave it out, it's `api`.

**Conventions**

- JSON in, JSON out. Bodies are limited to 64 KB.
- Units are part of each field name: `_ms` milliseconds, `_kbit` kilobits per second (1 kbit = 1000 bits),
  `_pct` percent (0–100), `_s` seconds.
- **Every impairment expires.** `duration_s` defaults to **300** and can be **1–3600**. A larger value is
  clamped to 3600. Send `"hold": true` to keep a rule until you remove it or reset; netsim never holds a rule
  unless you send that. When `hold` is true, netsim ignores `duration_s`.
- **Out-of-range numbers are clamped, not rejected.** The response's `clamped` array lists every field that
  was clamped, as a path (`"overrides.loss_pct"`, `"duration_s"`). If nothing was clamped, rule responses
  leave `clamped` out and `PUT /presets/{name}` returns `"clamped": null`.
- **Invalid input changes nothing.** Unknown fields, wrong types, bad addresses and unknown modes get a 4xx,
  and the network is left as it was.
- **Every change answers with everything you need.** The response includes the rule `id`, the values
  actually `applied` after clamping, `expires_at`, and the full resulting `state` (the same object as
  `GET /status`), so you don't need a second request to confirm.
- Times are UTC ISO 8601 with milliseconds: `2026-12-04T14:32:10.000Z`. They come from the router's clock,
  which is wrong until the router has reached an NTP server (the TL-MR6400 has no battery-backed clock).
- At most 64 rules can be active at once. A 65th gets `409 too_many_rules`.

**Errors**

```json
{ "error": { "code": "invalid_value", "message": "mode must be one of: drop, flap, brownout, random, large_packets", "field": "mode" } }
```

`field` names the request field at fault, as a path (`target.devices[0]`), when there is one; otherwise it is
null or absent.

| Status | `code` values | When |
| --- | --- | --- |
| 400 | `invalid_json`, `invalid_type`, `invalid_value`, `unknown_field`, `missing_field`, `unknown_preset` | Bad input. Nothing changed |
| 401 | `unauthorized` | Token missing or wrong |
| 404 | `not_found` | No such rule, preset, device name or endpoint |
| 405 | `method_not_allowed` | Wrong method for an existing path |
| 409 | `conflict`, `too_many_rules`, `too_many_names` | Changing a built-in preset; 64 rules already active; 256 devices already named |
| 413 | `too_large` | Body over 64 KB |
| 500 | `engine_error`, `internal_error` | The kernel rejected the configuration. The rule was not added |
| 501 | `not_implemented` | Endpoint arrives in a later phase |
| 503 | `controller_unavailable` | The netsim controller is not running (procd restarts it) |

## What the numbers mean

These are deliberate decisions. They are also checked by the acceptance tests in `rig/test_acceptance.py`.

- **`latency_ms` is added round-trip time, split evenly between the two directions.** `latency_ms: 200` adds
  100 ms to download and 100 ms to upload, so ping rises by about 200 ms. To set the directions separately,
  use `down_latency_ms` and `up_latency_ms`.
- **`jitter_ms` applies in each direction.** Delay never goes below zero. A jitter larger than the
  one-way delay therefore raises the mean delay. Example: `congested_wifi` has 40 ms one-way delay and 120 ms
  jitter.
- **`loss_pct` is round-trip loss**, the share of pings (request + reply) that fail. Each direction drops
  `1 − √(1 − L)`. So `loss_pct: 10` drops about 5.1% in each direction, and about 10% of pings fail.
  `down_loss_pct` and `up_loss_pct` set one direction directly and replace the split.
  Note: REQUIREMENTS.md describes loss per direction. This is open question 7 in PLAN.md.
- **Rate caps count layer-2 bytes**, including the Ethernet, IP and TCP/UDP headers. Your app's payload rate is
  a little lower than the cap: about 95% for full-size TCP packets, less for small ones. `0` means no cap. A cap
  from 1 to 7 kbit/s is raised to 8.
- **Loss is applied before the cap**, so sending faster than the cap still delivers the full capped rate.
- The bottleneck buffer holds about 500 ms of traffic at the cap (at least 4.5 KB). A slow link builds
  delay up to that point and then drops packets, as a real one does.
- **Forwarded IPv6 is dropped while any rule is active**, so no traffic can get around an impairment over IPv6.
  `GET /status` shows this as `features.ipv6_forwarding`.
- **The router's own traffic is never impaired:** the API, the panel, SSH, DHCP and ARP keep working during
  every impairment, full drops and brownouts included. The deliberate exceptions are `POST /outage`
  `no_internet` with `variant: no_dhcp`, and `POST /dhcp/rotate`, whose job is to disturb DHCP.
- **Targets.** If you leave out `target`, a rule applies to all devices and every destination. When rules
  overlap, the most specific one shapes the traffic: device + destination, then device, then destination, then
  all. On a tie, the newest rule wins. Domains are resolved when the rule is created and again every 60 s.

## Endpoints

| Method and path | Purpose | Phase |
| --- | --- | --- |
| `GET /health` | Liveness, no token | 1 |
| `POST /login` | Panel password → token, no token needed | 3 |
| `POST /password` | Create (no token, first time only) or change (token + current password) the panel password | 3 |
| `GET /status` | Full active state, timers, kernel counters | 1 |
| `GET /devices` | Devices on the LAN | 1 |
| `PUT /devices/{mac}` / `DELETE /devices/{mac}` | Name a device / remove its name | 2 |
| `GET /lookups`, `DELETE /lookups` | [Names each device looked up](#get-lookups) lately / forget them | 4 |
| `GET /presets` | All presets | 1 |
| `GET /presets/{name}` / `PUT /presets/{name}` / `DELETE /presets/{name}` | One preset; create, edit, delete custom presets | 1 |
| `POST /conditions` | Latency, jitter, loss, bandwidth, corruption… (F1–F5) | 1 |
| `POST /outage` | Drop, flap, brownout, random outages (F6–F9); large packets dropped (path-MTU black hole) | 1 (+ `large_packets` in 4) |
| `POST /block` | Block a destination or cut its connections (F10–F11), steadily or on and off | 1 (+ `repeat_every_s` in 2, `down_s`/`up_s` in 4) |
| `GET /rules` | Active rules | 1 |
| `PATCH /rules/{id}` | Extend a rule or hold it | 2 |
| `DELETE /rules/{id}` | Remove one rule | 1 |
| `POST /reset` | Remove everything | 1 |
| `GET /log` | Event log | 1 |
| `GET /scenarios`, `GET`/`PUT`/`DELETE /scenarios/{name}` | List, show, save, delete [scenarios](#scenarios) (F24–F26) | 3 |
| `POST /scenarios/{name}/run`, `POST /scenarios/stop` | Run or stop a scenario | 3 |
| `POST /dns` | [DNS faults](#post-dns): timeout, NXDOMAIN, SERVFAIL, slow; block DoH/DoT (F12, F14) | 3 |
| `GET /dhcp` | [DHCP pool, leases, reservations, rotations](#get-dhcp) | 3 |
| `PUT /dhcp/reservations/{mac}` / `DELETE …` | [Reserve an IP for a device](#put-dhcpreservationsmac) / remove it (F34) | 3 |
| `POST /dhcp/rotate` | [Give devices new IP addresses](#post-dhcprotate), once or every N s (F33) | 3 |
| `GET /uplink`, `POST /uplink` | [Uplinks and modem](#uplink-hardware-pending): select, kill, restore (F15–F17), modem restart (F31), 4G/3G mode (F32) | 4, hardware-pending |
| `GET /wifi`, `POST /wifi/kick`, `/wifi/txpower`, `/wifi/restart` | [Wi-Fi](#wi-fi-hardware-pending): clients, kick (F18), transmit power (F19), restart (F31) | 4, hardware-pending |
| `POST /power` | [Turn off](#post-power): the router acts as if it lost power, then boots (F35) | 4; switch and Wi-Fi parts hardware-pending |

Responses below are shortened (`…`). `state` is always the full `GET /status` object.

### `GET /health`

No token. `200` if the controller is running. `503` with `"status": "controller_down"` if the API is up but
the controller isn't. This is the only endpoint whose error response isn't the `{error: …}` shape.

```sh
curl -s $NETSIM/health
```
```json
{ "status": "ok", "version": "0.1.0" }
```

### `POST /login`

No token. Trades the panel password for the API token. `401 wrong_password`, `409 password_not_set` if none
is set, `429 too_many_attempts` for 60 s after 5 wrong passwords in a row.

```sh
curl -s -X POST $NETSIM/login -H 'Content-Type: application/json' -d '{"password": "<your panel password>"}'
```
```json
{ "token": "…" }
```

### `POST /password`

Creates the panel password (no token, only while none is set) or changes it (token and `current_password`).
8–256 characters. Returns the token.

```sh
curl -s -X POST $NETSIM/password -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' \
  -d '{"current_password": "<old>", "password": "<new>"}'
```
```json
{ "ok": true, "token": "…" }
```

### `GET /status`

Everything active right now: one [rule view](#rule-view) per rule, time left on every timer, kernel counters
per rule, warnings, and the uplink and Wi-Fi state (Phase 4, hardware-pending).

```sh
curl -s -H "Authorization: Bearer $TOKEN" $NETSIM/status
```
```json
{
  "version": "0.1.0",
  "time": "2026-12-04T14:30:10.123Z",
  "active": true,
  "rules": [ { "id": "r-7", "kind": "conditions", "preset": "poor_4g", "remaining_s": 117.4, "…": "…" } ],
  "control_counters": { "…": "…" },
  "scenario": null,
  "uplink": { "status": "hardware-pending", "selected": "auto", "active": "wan", "uplinks": { "wan": { "…": "…" }, "cellular": { "…": "…" } }, "…": "…" },
  "wifi": { "status": "hardware-pending", "note": "…", "available": false, "radios": [ { "radio": "radio0", "up": true, "phy": "phy0", "band": "2g", "interfaces": [], "txpower_override_dbm": null } ], "down_by_netsim": null },
  "features": { "domain_upload_shaping": true, "ipv6_forwarding": "disabled while rules are active" },
  "warnings": [],
  "config": { "lan_dev": "br-lan", "lan_ip": "192.168.1.1", "api_port": 8080 }
}
```

`features.domain_upload_shaping` is false when the kernel lacks `act_connmark`. In that case, upload shaping
for a domain target doesn't work. `warnings` reports problems such as `br_netfilter` being enabled, which
breaks upload shaping.

### `GET /devices`

The devices netsim can see, taken from the ARP table and DHCP leases. For each device it shows the rules
that apply to it.

```sh
curl -s -H "Authorization: Bearer $TOKEN" $NETSIM/devices
```
```json
{ "devices": [
  { "ip": "192.168.1.120", "mac": "a4:83:e7:12:34:56", "hostname": "iPhone", "name": "Rider phone",
    "connection": "wireless", "rules": ["r-7"] },
  { "ip": "192.168.1.101", "mac": "3c:22:fb:00:11:22", "hostname": null, "name": null,
    "connection": "wired", "rules": [], "note": "lease only, not seen recently" }
] }
```

### `PUT /devices/{mac}`

Gives a device a readable name. The name shows in `GET /devices`, in rule views and in the log.
`name` is 1–32 printable characters (UTF-8 is fine, but not only spaces), without quotes (`"` `'`) or
backslashes. The MAC can be upper or lower case (colons may be URL-encoded as `%3A`) and is stored in lower
case. The device doesn't have to be on the network. Up to 256 devices can be named (`409 too_many_names`). Names are configuration, not active state, so they're kept in `/etc/config/netsim` and
survive reboots. Logged as `device.name` with the `previous` name.

```sh
curl -s -X PUT -H "Authorization: Bearer $TOKEN" -d '{"name":"Till 2"}' $NETSIM/devices/A4:83:E7:12:34:56
```
```json
{ "mac": "a4:83:e7:12:34:56", "name": "Till 2" }
```

### `DELETE /devices/{mac}`

Removes the name. Returns `404` if the device has no name.

```sh
curl -s -X DELETE -H "Authorization: Bearer $TOKEN" $NETSIM/devices/a4:83:e7:12:34:56
```
```json
{ "mac": "a4:83:e7:12:34:56", "name": null }
```

### `GET /lookups`

Recent lookups: the names each LAN device looked up through the router lately, so you can see which backends
an app talks to and block one (`POST /block` with `dest` set to the name) without knowing its address first.
Devices are newest first (by their last lookup), and so are each device's names. Add `device=<mac>` to get one
device only (`400` if it isn't a MAC address).

```sh
curl -s -H "Authorization: Bearer $TOKEN" "$NETSIM/lookups?device=a4:83:e7:12:34:56"
```
```json
{ "enabled": true,
  "note": "Names each device looked up through the router. Devices that use their own encrypted DNS do not show.",
  "devices": [
    { "mac": "a4:83:e7:12:34:56", "ip": "192.168.1.120", "name": "Rider phone", "last_seen": "2026-12-04T14:30:12.000Z",
      "lookups": [
        { "name": "api.example.com", "count": 14, "bytes": 1843200, "first_seen": "2026-12-04T14:21:40.000Z", "last_seen": "2026-12-04T14:30:12.000Z" },
        { "name": "cdn.example.net", "count": 3, "bytes": 52311, "first_seen": "2026-12-04T14:22:01.000Z", "last_seen": "2026-12-04T14:29:55.000Z" } ] }
  ] }
```

| Field | Notes |
| --- | --- |
| `enabled` | false when turned off with `option lookups '0'` in `/etc/config/netsim` (default `'1'`); `devices` is then empty |
| `note` | What the list covers, or how to turn it on |
| `devices[].mac` | The device's MAC (from ARP or the DHCP leases); null if netsim doesn't know it, then `ip` identifies it |
| `devices[].ip`, `name`, `last_seen` | Its address at its last lookup, its [name](#put-devicesmac) if it has one, and when it last looked something up |
| `lookups[]` | `name`, `count` (lookups seen), `bytes`, `first_seen`, `last_seen` |
| `lookups[].bytes` | Approximate data in both directions on the device's connections to the addresses this name gave it, counted from conntrack since netsim first saw the name. When names share an address (CDNs), the data goes to the name looked up most recently. A connection is counted in full once its address is known, so one opened before the lookup counts too. Sort by it to find the backends the app really uses |

How it works: netsim turns on dnsmasq's query logging with a runtime snippet, `netsim-lookups.conf` in
dnsmasq's runtime conf-dir (`/tmp/dnsmasq*.d/`; `log-queries=extra`, which ties each answer to its query, `log-facility=/var/run/dnsmasq/netsim-lookups.log`), so
nothing in `/etc/config` changes (S11) and a reboot undoes it. The controller reads and empties that file every
3 s and keeps the names in RAM only (S5): the last 40 names per device, for up to 64 devices (the device heard
from least recently is forgotten first). dnsmasq's other messages (DHCP and so on) are passed on to the system
log, so `logread` still shows them. Reverse lookups (`*.in-addr.arpa`) and local names (`*.lan`, `*.local`,
`*.home.arpa`, names without a dot) are left out. `netsim-uninstall` removes the snippet and the log file and
restarts dnsmasq (S7).

Limits:

- Devices that use their own encrypted DNS (DNS-over-HTTPS or DNS-over-TLS, e.g. Android's Private DNS or a
  browser's secure DNS) don't show: their lookups never reach the router. `POST /dns` with `block_doh` makes most
  of them fall back to the router's DNS.
- While a [DNS fault](#post-dns) is active, its target devices' lookups go to netsim's fault responder instead of
  dnsmasq and don't show.
- Lookups are seen every 3 s, so a name shows up to about 3 s after the lookup.

### `DELETE /lookups`

Forgets every device's lookups (they're collected again from the next lookup on). Always succeeds.

```sh
curl -s -X DELETE -H "Authorization: Bearer $TOKEN" $NETSIM/lookups
```
```json
{ "cleared": true }
```

### `GET /presets`

Built-in and custom presets, keyed by name. `builtin` tells you which is which. See [Presets](#presets).

```sh
curl -s -H "Authorization: Bearer $TOKEN" $NETSIM/presets
```
```json
{ "presets": {
  "poor_4g": { "description": "Weak 4G signal", "down_kbit": 4000, "up_kbit": 1000, "latency_ms": 150,
               "jitter_ms": 60, "loss_pct": 2, "builtin": true },
  "office_wifi": { "description": "Office Wi-Fi at lunch", "down_kbit": 5000, "…": "…", "builtin": false }
} }
```

### `GET /presets/{name}`

```sh
curl -s -H "Authorization: Bearer $TOKEN" $NETSIM/presets/poor_4g
```
```json
{ "name": "poor_4g", "preset": { "description": "Weak 4G signal", "down_kbit": 4000, "…": "…", "builtin": true } }
```

`404` if there's no preset with that name.

### `PUT /presets/{name}`

Creates or replaces a custom preset. Names are 1–32 characters from `a-z 0-9 _ -` and must start with a
letter or digit. The body takes any [condition fields](#condition-fields) plus an optional `description` of
up to 200 characters. Custom presets are kept in `/etc/netsim/presets.json` and survive reboots. Built-in
presets can't be changed (`409`).

```sh
curl -s -X PUT -H "Authorization: Bearer $TOKEN" \
  -d '{"description":"Office Wi-Fi at lunch","down_kbit":5000,"up_kbit":1000,"latency_ms":60,"jitter_ms":30,"loss_pct":1}' \
  $NETSIM/presets/office_wifi
```
```json
{ "name": "office_wifi", "preset": { "description": "Office Wi-Fi at lunch", "down_kbit": 5000, "…": "…" }, "clamped": null }
```

### `DELETE /presets/{name}`

Deletes a custom preset. Returns `404` if there's no custom preset with that name, and `409` for a built-in
preset.

```sh
curl -s -X DELETE -H "Authorization: Bearer $TOKEN" $NETSIM/presets/office_wifi
```
```json
{ "deleted": "office_wifi" }
```

### `POST /conditions`

Applies link quality: a `preset`, `overrides` on top of it, condition fields given directly at the top level,
or any mix of these. Later sources win: top-level fields beat `overrides`, which beat the preset. Give a preset
or at least one value. Fields you don't set are zero (no impairment) or their default.

| Field | Type | Notes |
| --- | --- | --- |
| `preset` | string | A name from `GET /presets` |
| `overrides` | object | [Condition fields](#condition-fields) applied on top of the preset |
| *condition fields* | number | Directly at the top level, same as `overrides` |
| `target` | object | [Target](#target); default all devices, every destination |
| `duration_s` | number | 1–3600, default 300 |
| `hold` | boolean | `true` = no deadline. Must be explicit |
| `label` | string | 1–64 printable characters (UTF-8 is fine, but not only spaces). Shown in the rule view and the log |

```sh
curl -s -X POST -H "Authorization: Bearer $TOKEN" -H "X-Netsim-Source: api" \
  -d '{"preset":"poor_4g","overrides":{"loss_pct":5},"target":{"devices":["192.168.1.120"]},"duration_s":120,"label":"checkout test"}' \
  $NETSIM/conditions
```
```json
{
  "id": "r-7",
  "applied": { "down_kbit": 4000, "up_kbit": 1000, "latency_ms": 150, "down_latency_ms": 75, "up_latency_ms": 75,
               "jitter_ms": 60, "down_jitter_ms": 60, "up_jitter_ms": 60, "jitter_corr_pct": 0,
               "loss_pct": 5, "down_loss_pct": 2.5320566, "up_loss_pct": 2.5320566, "loss_mode": "random", "burst_len": 3,
               "corrupt_pct": 0, "duplicate_pct": 0, "reorder_pct": 0 },
  "target": { "devices": ["192.168.1.120"] },
  "expires_at": "2026-12-04T14:32:10.000Z",
  "hold": false,
  "label": "checkout test",
  "device_names": { "192.168.1.120": "Rider phone" },
  "state": { "…": "full status" }
}
```

You may also see these fields in the response:

- `clamped`: the fields that were clamped into range.
- `warning`: for example, a target MAC isn't on the network, or a domain didn't resolve. The rule still exists
  and takes effect when the device or address appears.
- `resolved`: the addresses a domain destination resolved to.

Custom values only, for all devices, for one minute:

```sh
curl -s -X POST -H "Authorization: Bearer $TOKEN" -d '{"latency_ms":200,"jitter_ms":20,"duration_s":60}' $NETSIM/conditions
```

### `POST /outage`

Starts an outage. `mode` is required.

| `mode` | What clients see | Extra fields |
| --- | --- | --- |
| `drop` | Nothing is forwarded. Connections hang | none |
| `flap` | Down for `down_s`, up for `up_s`, repeating. Starts down | `up_s`, `down_s` (both required, 1–3600) |
| `random` | Drops of random length at random times | `min_s` (1–600, default 2), `max_s` (1–600, default 15), `avg_interval_s` (2–3600, default 60). `min_s` ≤ `max_s` |
| `brownout` | Link stays up at a crawl (the `brownout` preset) | `preset` (default `brownout`), `overrides` |
| `large_packets` | Packets bigger than `max_bytes` vanish, in both directions, without an error (a path-MTU black hole): pings, DNS and small requests work, but big downloads and uploads stall once full-size packets are sent | `max_bytes` (576–1480, default 1400, clamped): the largest IP packet, headers included, that still gets through |
| `no_internet` | "Connected, no internet" (F13): devices keep their link, ARP and DHCP lease and can reach the router, but nothing is forwarded | `variant`: `default` (the router still answers DNS, so names resolve but connections fail), `no_dns` (DNS queries dropped too), `no_dhcp` (the router ignores the targets' DHCP requests, so a renewing device loses its lease; a deliberate exception to S2) |

Also takes `target`, `duration_s`, `hold` and `label`. For random outages, the gaps between drops are spread
evenly between 0.2× and 1.8× `avg_interval_s`. During a flap or random outage, the rule view shows `phase`
(`up`/`down`) and `phase_remaining_s`.

Block a device for 5 s every 30 s for ten minutes (a "scheduled drop"):

```sh
curl -s -X POST -H "Authorization: Bearer $TOKEN" \
  -d '{"mode":"flap","down_s":5,"up_s":25,"target":{"devices":["192.168.1.120"]},"duration_s":600,"label":"flaky link"}' \
  $NETSIM/outage
```
```json
{ "id": "r-8", "applied": { "up_s": 25, "down_s": 5 }, "target": { "devices": ["192.168.1.120"] },
  "expires_at": "2026-12-04T14:40:10.000Z", "hold": false, "label": "flaky link", "state": { "…": "…" } }
```

Cut one device off completely: `{"mode":"drop","target":{"devices":["a4:83:e7:12:34:56"]},"duration_s":60}`.
Random outages: `{"mode":"random","min_s":2,"max_s":10,"avg_interval_s":45,"duration_s":900}`.

Large packets lost on the way (only packets over 1,200 bytes get through):
`{"mode":"large_packets","max_bytes":1200,"target":{"devices":["192.168.1.120"]},"duration_s":300}`. `ping -s 1100`
still answers and `ping -s 1300` doesn't (`-s` is the ICMP payload; the packet is 28 bytes more). The size
counted is the IP packet's, headers included. ICMP "fragmentation needed" is never sent, which is the point:
the sender gets no hint. DNS to the router is not affected (it isn't forwarded).

For outages other than brownout, `applied` holds the outage parameters. It's `{}` for `drop`.

### `POST /block`

Blocks a destination, or cuts the connections already open to it.

| Field | Type | Notes |
| --- | --- | --- |
| `dest` | string | **Required.** IPv4 address, CIDR or domain name. `"0.0.0.0/0"` = every destination |
| `port` | integer | 1–65535. Leave out for all ports. Out of range is **rejected**, not clamped |
| `proto` | `tcp` \| `udp` \| `any` | Default `any` |
| `mode` | `blackhole` \| `refuse` \| `kill_established` | Default `blackhole` |
| `repeat_every_s` | integer | 5–3600 (clamped), `kill_established` only (`400` with another mode). Cut again every N s |
| `down_s`, `up_s` | integer | 1–3600 (clamped). On and off: blocked for `down_s`, then reachable for `up_s`, repeating; starts blocked. Both or neither (`400 missing_field`); `blackhole` and `refuse` only (`400` with `kill_established`) |
| `target` | object | `{"devices": [...]}` only. The destination goes in `dest`, not `target.dest` |
| `duration_s`, `hold`, `label` | | As for `/conditions` |

- `blackhole`: packets are dropped silently. The client hangs until its own timeout.
- `refuse`: TCP gets a reset and other protocols get ICMP unreachable. The client fails at once.
- `kill_established`: connections that are already open to `dest` are cut, so a request dies mid-flight. New
  connections work. With `repeat_every_s`, the controller cuts the target's open connections again every N
  seconds until the rule expires. Each repeat that cuts at least one connection is logged as `block.cut` with
  `flows_marked`.

On and off (`down_s` and `up_s`): a backend that keeps going away and coming back. The rule view shows `phase`
(`down` = blocked, `up` = reachable) and `phase_remaining_s`; `params` has `down_s` and `up_s`. Each switch is
logged as `outage.phase` with `mode` set to the block mode. Refuse `api.example.com` for 10 s every 40 s:
`{"dest":"api.example.com","mode":"refuse","down_s":10,"up_s":30,"duration_s":600}`.

```sh
curl -s -X POST -H "Authorization: Bearer $TOKEN" \
  -d '{"dest":"api.example.com","port":443,"proto":"tcp","mode":"refuse","duration_s":60}' $NETSIM/block
```
```json
{ "id": "r-9", "applied": { "mode": "refuse", "dest": "api.example.com", "port": 443, "proto": "tcp" },
  "target": { "devices": "all" }, "expires_at": "2026-12-04T14:31:10.000Z", "hold": false,
  "dest": { "dest": "api.example.com", "port": 443, "proto": "tcp" }, "resolved": ["93.184.215.14"],
  "state": { "…": "…" } }
```

Cut one device's open connections every 30 s, to every destination:

```sh
curl -s -X POST -H "Authorization: Bearer $TOKEN" \
  -d '{"dest":"0.0.0.0/0","mode":"kill_established","repeat_every_s":30,"target":{"devices":["192.168.1.120"]},"duration_s":300}' \
  $NETSIM/block
```

The response also has `flows_marked`: the number of connections cut at once.

### `GET /rules`

The active rules, oldest first. These are the same [rule views](#rule-view) as in `GET /status`.

```sh
curl -s -H "Authorization: Bearer $TOKEN" $NETSIM/rules
```
```json
{ "rules": [ { "id": "r-7", "kind": "conditions", "…": "…" } ] }
```

### `PATCH /rules/{id}`

Extends a running rule or holds it, without creating it again. Send **one** of these:

- `{"duration_s": N}` (1–3600, clamped and reported in `clamped`): the new deadline is now + N s.
- `{"hold": true}`: removes the deadline.

Sending both is a `400`.

The panel's "+5 min" button sends `duration_s = remaining_s + 300`, capped at 3600. Returns `404` for an
unknown rule and `400` for a bad body. Logged as `rule.extend`.

```sh
curl -s -X PATCH -H "Authorization: Bearer $TOKEN" -d '{"duration_s":600}' $NETSIM/rules/r-7
```
```json
{ "id": "r-7", "expires_at": "2026-12-04T14:40:10.000Z", "hold": false, "state": { "…": "…" } }
```

### `DELETE /rules/{id}`

Removes one rule now. The others stay. Returns `404` for an unknown rule.

```sh
curl -s -X DELETE -H "Authorization: Bearer $TOKEN" $NETSIM/rules/r-7
```
```json
{ "removed": "r-7", "state": { "…": "…" } }
```

### `POST /reset`

Removes every rule and all netsim kernel state (`tc` qdiscs, the IFB device, the `inet netsim` nft table).
It always succeeds, is idempotent, and takes under 2 s. Call it at the end of every test.

```sh
curl -s -X POST -H "Authorization: Bearer $TOKEN" $NETSIM/reset
```
```json
{ "reset": true, "state": { "active": false, "rules": [], "…": "…" } }
```

### `GET /log`

The event log: the last 1,000 events, kept in RAM only. Events are oldest first. Add `since` to get only
events after a given time: `since=2026-12-04T14:00:00.000Z` (UTC, milliseconds optional, URL-encoded).
Poll with the `ts` of the last event you've seen.

```sh
curl -s -H "Authorization: Bearer $TOKEN" "$NETSIM/log?since=2026-12-04T14:00:00.000Z"
```
```json
{ "events": [
  { "ts": "2026-12-04T14:30:10.123Z", "source": "api", "action": "conditions.apply", "rule": "r-7",
    "preset": "poor_4g", "applied": { "…": "…" }, "target": { "devices": ["192.168.1.120"] },
    "expires_at": "2026-12-04T14:32:10.123Z", "label": "checkout test" },
  { "ts": "2026-12-04T14:32:10.130Z", "source": "controller", "action": "rule.expired", "rule": "r-7", "kind": "conditions" }
] }
```

### `POST /dns`

A DNS fault (F12), optionally with DoH/DoT blocked (F14). It is a rule like the others: it shows in
`/status` and `/rules`, has a deadline, and `DELETE /rules/{id}` and `/reset` remove it.

| Field | Type | Meaning |
| --- | --- | --- |
| `mode` | `timeout` \| `nxdomain` \| `servfail` \| `slow` | **Required.** What lookups get |
| `delay_ms` | integer | `slow` only (`400` with another mode): 1–30,000 (clamped), default 2000 |
| `domains` | array | 1–32 domain names. Each also covers its subdomains. Leave out for every name |
| `block_doh` | boolean | Default `false`. Also block DNS-over-TLS and DNS-over-HTTPS, so apps can't route around the fault |
| `fail_pct` | integer | Flaky instead of broken DNS: only this percent of matching lookups gets the fault (1–99, clamped); the rest are answered normally. Leave out for every matching lookup |
| `sticky` | boolean | Needs `fail_pct` (`400` without it). Decide per name instead of per lookup: each name keeps working or keeps failing for the rule's life, about `fail_pct` % of names failing. Default `false` |
| `target` | object | `{"devices": [...]}` only (IPs or MACs). Default all devices |
| `duration_s`, `hold`, `label` | | As for `/conditions` |

| `mode` | What a client sees |
| --- | --- |
| `timeout` | No answer at all; the lookup times out. For every name (without `fail_pct`) the queries are dropped in nft; otherwise the router's fault responder stays silent |
| `nxdomain` | An immediate `NXDOMAIN` ("no such name") |
| `servfail` | An immediate `SERVFAIL` (resolver failure) |
| `slow` | The real answer, `delay_ms` late, on every lookup (cached names too) |

How it works: the target devices' DNS queries (UDP port 53, **to any address**, so a hard-coded resolver
such as 8.8.8.8 is caught too) are redirected to a small fault responder in the controller, on the LAN address,
port `netsim.main.dns_port` (default 5354). It answers per rule (newest rule first) or passes the query to the
router's dnsmasq. While a fault is active, the targets' DNS over TCP (port 53) is refused (reset), and IPv6 DNS
to the router is dropped for all devices so clients use IPv4.

`block_doh: true` refuses TCP port 853 (DoT) to every destination, drops UDP 853 (DNS over QUIC), refuses TCP 443
and drops UDP 443 (HTTP/3) to the well-known public DoH resolvers listed in `/usr/share/netsim/doh.json`
(editable), and answers `NXDOMAIN` for those resolvers' names and for `use-application-dns.net` (Firefox's
signal not to turn DoH on by itself). Apps using a DoH server not on the list are not caught.

```sh
curl -s -X POST -H "Authorization: Bearer $TOKEN" \
  -d '{"mode":"nxdomain","domains":["api.example.com"],"block_doh":true,"duration_s":120}' $NETSIM/dns
```
```json
{ "id": "r-9", "applied": { "mode": "nxdomain", "delay_ms": null, "domains": ["api.example.com"], "block_doh": true,
    "fail_pct": null, "sticky": null },
  "target": { "devices": "all" }, "expires_at": "2026-12-04T14:34:10.000Z", "hold": false, "label": null, "state": { "…": "…" } }
```

With `fail_pct` each matching lookup is decided on its own (a fresh random draw), so retries can succeed: like a
flaky resolver. With `"sticky": true` the decision is a hash of the name and a random seed chosen when the rule
is created, so a given name gives the same result every time and a new rule picks a different set of names.
`applied` echoes `fail_pct` and `sticky` (both null without `fail_pct`). Note that clients and apps cache answers,
so a name that resolved once may keep working on the device for the record's TTL.

Flaky DNS, 30 % of lookups fail: `{"mode":"servfail","fail_pct":30,"duration_s":300}`.
Half the names never resolve: `{"mode":"nxdomain","fail_pct":50,"sticky":true,"duration_s":300}`.

Slow lookups for one phone: `{"mode":"slow","delay_ms":3000,"target":{"devices":["a4:83:e7:12:34:56"]},"duration_s":300}`.

### `GET /dhcp`

The LAN's DHCP pool (from `/etc/config/dhcp`), current leases, netsim's reservations and active rotations.

```json
{ "interface": "lan", "subnet": "192.168.1.0/24", "router": "192.168.1.1",
  "pool": { "start": "192.168.1.100", "end": "192.168.1.249", "leasetime": "12h", "configured": true },
  "leases": [ { "mac": "a4:83:e7:12:34:56", "ip": "192.168.1.120", "hostname": "iphone", "expires": "2026-12-05T02:00:00Z", "reserved": false } ],
  "reservations": [ { "mac": "b8:27:eb:00:11:22", "ip": "192.168.1.50", "name": "till-2" } ],
  "rotations": [ { "rule": "r-4", "every_s": 300, "assignments": { "a4:83:e7:12:34:56": "192.168.1.187" }, "rotations": 2 } ] }
```

### `PUT /dhcp/reservations/{mac}`

Pin a device to a fixed IP (F34), with an optional host name. Body `{"ip": "192.168.1.50", "name": "till-2"}`.
`ip` is required: a host address inside the LAN subnet, not the router's, not reserved for another device and
not leased to another device right now (`409`). `name` is 1–32 letters, digits or hyphens (it becomes the
device's DNS name). Replaces netsim's reservation for that MAC if there is one.

This is configuration, so it persists across reboots: a `config host` section in `/etc/config/dhcp` tagged
`option netsim '1'`. netsim never edits host sections it didn't create (`409`), and `netsim-uninstall` removes
exactly the tagged ones. The device moves to the reserved IP at its next DHCP renewal or reconnect.
Returns `200 {"mac", "ip", "name"}`. Logged as `dhcp.reserve`.

### `DELETE /dhcp/reservations/{mac}`

Removes netsim's reservation. `404` if there is none, `409` if the device's reservation wasn't made by netsim.
Returns `200 {"mac", "removed": true}`. Logged as `dhcp.unreserve`.

### `POST /dhcp/rotate`

Give devices new IP addresses from the DHCP pool (F33), once or every `every_s` seconds, to test apps against
an address change mid-session (open connections break). A rule like the others (deadline, `DELETE /rules/{id}`,
reset).

| Field | Type | Meaning |
| --- | --- | --- |
| `target` | object | `{"devices": [...]}`: MACs, or IPs of devices with a DHCP lease (pinned to their MAC). Default: every device with a lease, except reserved ones (a reserved device is rotated only if chosen) |
| `every_s` | integer | 60–3600 (clamped). Leave out to rotate once |
| `duration_s`, `hold`, `label` | | As for `/conditions` |

How it works, and what to expect: netsim gives each device a new free pool address as a runtime-only dnsmasq
host entry with a 2-minute lease (`/etc/config/dhcp` is not touched; a reboot or reset restores normal DHCP).
dnsmasq then refuses (NAKs) the device's next renewal, and the device asks again and gets the new address.
**A DHCP server can't make a device renew**, so the first move happens at the device's next renewal (half its
lease time: up to 6 h with the default 12 h lease) or when it reconnects (Wi-Fi rejoin, cable replug). After
that its lease is 2 minutes, so later moves land within about 60 s of each step. The first rotation after a boot
or install makes procd start dnsmasq again once, so it loads netsim's host file (DNS keeps answering; tested to
stay within 1.5 s); later rotations, resets and rule ends only signal dnsmasq. When the rule ends, the device keeps its address and gets
the normal lease time at its next renewal.

`applied` shows `assignments` (MAC → new IP), `rotations` and `last_rotation_at`. Each later step is logged as
`dhcp.rotate`. Rules that target a device by MAC follow it to its new IP (logged as `device.moved`).

```sh
curl -s -X POST -H "Authorization: Bearer $TOKEN" \
  -d '{"target":{"devices":["a4:83:e7:12:34:56"]},"every_s":300,"duration_s":1800}' $NETSIM/dhcp/rotate
```

### Uplink (hardware-pending)

F15–F17, the modem part of F31 and F32. **Hardware-pending:** written against the OpenWrt snapshot's `uqmi`
(usage text and source, `uqmi/commands-nas.c`, `commands-dms.c`), netifd's `qmi` proto handler
(`/lib/netifd/proto/qmi.sh`) and netifd's ubus API, and unit-tested with command output recorded on the TL-MR6400
(`rig/fixtures/uplink`). The Ethernet half (kill, restore, select, deadlines, reset, watchdog) is tested on the rig,
which runs real netifd with a static `wan`; the cellular half needs the router with a SIM.

How it works (all runtime, nothing in `/etc/config/network` is changed, S11):

- **Failover (auto)** is the kernel's: both uplinks are up, each with a default route, and the one with the lower
  `metric` wins. You set the metrics once ([INSTALL.md](INSTALL.md#internet-uplinks-ethernet-wan-and-cellular)).
  It switches when an uplink's interface goes down (cable out, modem detached, or a netsim kill). It does not
  detect an uplink that is up but silently not passing traffic (that would need link tracking, e.g. mwan3).
- **kill** takes the uplink's interfaces down with `ubus call network.interface.<name> down` (`wan` also takes
  `wan6`). Its default route disappears, so the other uplink takes over. **select** `wan`/`cellular` kills the other
  uplink; `auto` removes the selection. Bringing an interface back is `… up`: Ethernet with DHCP is back in a few
  seconds; cellular re-registers and redials (about 20–60 s).
- **modem_restart** takes the cellular interface down and the radio off (`uqmi --set-device-operating-mode
  low_power`), or reboots the modem (`offline`, then `reset`) with `mode: "reset"`. When the rule ends: `online`,
  then the interface comes up and re-registers. After a `reset` the modem re-enumerates on USB; netifd retries the
  setup until `/dev/cdc-wdm0` is back.
- **modem_mode** `4g`/`3g` runs `uqmi --set-network-modes lte` / `umts` (what this modem supports: `--get-capabilities`
  reports `umts, lte`). The modem keeps this setting across power cycles: uqmi sends no "change duration", and
  libqmi's own tools always ask for "permanent". uqmi can't read the current setting back, so netsim restores the
  cellular interface's `modes` option if it has one, else every mode the modem reports (`umts,lte`). The value to
  restore is written to `/etc/netsim/modem-mode.restore` **before** the change and deleted only after the restore
  succeeded; the watchdog, `netsim-uninstall` and the controller's next start (also after a reboot) restore it.
  This file is the only uplink state on flash: it is an undo record, not active state (S5).
- Interfaces netsim took down and a radio left off are listed in `/tmp/netsim/uplink.undo`; the watchdog (S4)
  undoes them with `/usr/sbin/netsim-uplink restore`. A reboot brings every interface up by itself (S5).
- `uqmi` runs in the background, one command at a time, so the API never waits for the modem; results are logged
  as `modem.command` events. Signal and registration come from a background probe, at most every 15 s while
  someone reads `/status` or `/uplink`, and not while netifd is setting up the cellular interface (two uqmi
  clients on one control device can take each other's answers).

#### `GET /uplink`

```sh
curl -s -H "Authorization: Bearer $TOKEN" $NETSIM/uplink
```
```json
{
  "status": "hardware-pending", "note": "…",
  "selected": "auto",
  "active": "wan",
  "active_route": { "uplink": "wan", "dev": "eth0.2", "via": "192.0.2.1", "metric": 10 },
  "failover": "kernel default-route metrics of the interfaces that are up (…)",
  "uplinks": {
    "wan": { "iface": "wan", "configured": true, "proto": "dhcp", "up": true, "pending": false, "device": "eth0.2",
             "ipv4": ["192.0.2.10/24"], "gateway": "192.0.2.1", "metric": 10, "uptime_s": 3605, "errors": null,
             "held_down_by": null, "also": ["wan6"] },
    "cellular": { "iface": "wwan", "configured": true, "proto": "qmi", "up": true, "device": "wwan0",
                  "ipv4": ["10.64.64.10/30"], "gateway": "10.64.64.64", "metric": 20, "errors": null, "held_down_by": null,
                  "modem": { "device": "/dev/cdc-wdm0", "present": true, "responding": true, "operating_mode": "online",
                             "registration": "registered", "operator": { "name": "O2 - UK", "mcc": 234, "mnc": 10, "roaming": false },
                             "radio": "lte", "service": { "lte": "full" },
                             "signal": { "type": "lte", "rssi": -51, "rsrq": -13, "rsrp": -86, "sinr": 18.6, "ecio": null },
                             "sim": { "card": null, "application": null, "pin1": null },
                             "networks": ["umts", "lte"], "radio_modes": ["auto", "4g", "3g"],
                             "radio_mode": "auto", "radio_mode_rule": null, "restore_pending": false,
                             "hint": null, "errors": null, "updated_at": "2026-12-04T14:30:05.000Z" } }
  }
}
```

`active` is the uplink whose default route has the lowest metric (null: no default route). `signal` is
`--get-signal-info`: LTE gives `rsrp`, `rsrq`, `rssi` and `sinr` (uqmi's `snr`); 3G (WCDMA) gives `rssi` and `ecio`.
With 5G EN-DC the LTE anchor is shown and the NR cell is in `signal.nr`. `hint` explains a modem that is not
registered (for example "emergency-only service… no SIM"), and `errors` under an uplink are netifd's own
(e.g. `PIN_STATUS_FAILED`, `CALL_FAILED`) with an explanation. Until the first probe finishes, the modem fields
other than `device` and `present` are missing.

#### `POST /uplink`

| Body | Does | Answer |
| --- | --- | --- |
| `{"action":"select","uplink":"wan"\|"cellular", duration_s\|hold, label}` | Use only that uplink: the other one goes down | rule (`mode: select`); replaces an earlier select |
| `{"action":"select","uplink":"auto"}` | Remove the selection (both up, metrics decide) | `{selected, removed, state}` |
| `{"action":"kill","uplink":"wan"\|"cellular", duration_s\|hold, label}` | Take that uplink down (failover) | rule (`mode: kill`); replaces an earlier kill of the same uplink |
| `{"action":"restore","uplink":"wan"\|"cellular"\|"all"}` | Remove the rules that hold it down (kill, select of the other, modem restart) | `{restored, removed, state}` |
| `{"action":"modem_restart","mode":"radio"\|"reset", duration_s\|hold, label}` | Radio off (default) or modem reboot for `duration_s` (default **15**), then back on | rule (`mode: modem_restart`) |
| `{"action":"modem_mode","mode":"4g"\|"3g", duration_s\|hold, label}` | LTE only / UMTS only | rule (`mode: modem_mode`); replaces an earlier one |
| `{"action":"modem_mode","mode":"auto"}` | Back to the modem's own mode | `{radio_mode, removed, state}` |

A rule answer is the usual [rule created](#post-conditions) body (`id`, `applied` = the rule's params,
`expires_at`, `hold`, `state`), plus `replaced` and `warning` when they apply. The rule appears in
`GET /status` with `kind: "uplink"`, its `mode`, and `params` such as `{"uplink": "wan", "down": ["wan", "wan6"]}`.
`duration_s` defaults to 300 s (15 s for `modem_restart`), as everywhere.

```sh
curl -s -X POST -H "Authorization: Bearer $TOKEN" \
  -d '{"action":"kill","uplink":"wan","duration_s":60,"label":"failover test"}' $NETSIM/uplink
```
```json
{ "id": "r-12", "applied": { "uplink": "wan", "down": ["wan", "wan6"] }, "target": { "devices": "all" },
  "expires_at": "2026-12-04T14:33:10.000Z", "hold": false, "label": "failover test", "state": { "…": "…" } }
```

Errors (nothing changes):

| Status | Code | When |
| --- | --- | --- |
| 400 | `invalid_value`, `missing_field`, `unknown_field`, `invalid_type` | bad `action`, `uplink`, `mode`, `duration_s` (restore takes no duration, hold or label) |
| 409 | `uplink_unavailable` | the uplink's interface is not in `/etc/config/network` (message names it and points to INSTALL.md); `select` of an uplink that is not connected (with the reason: netifd's error, "no SIM", still connecting…); no modem control device for the modem actions |
| 409 | `unsupported_mode` | the modem doesn't support that radio mode (`radio_modes` in `GET /uplink`) |
| 409 | `conflict` | a modem restart is already running |

Scenario steps can use `"action": "uplink"` with this body (checked on save without touching the uplinks).

### Wi-Fi (hardware-pending)

F18, F19 and F31's Wi-Fi restart. **Hardware-pending:** written against the OpenWrt sources of the pinned
build (netifd's `network.wireless`, hostapd's ubus `del_client`, `iw`) and unit-tested with recorded command
output, but not yet run against the router's radio. `GET /status` → `wifi.status` stays `hardware-pending`
until it is. Everything is a runtime command that a reboot undoes; `/etc/config/wireless` is never written.

All Wi-Fi actions need an access point that is up. A fresh OpenWrt has Wi-Fi off; enable it once as in
[INSTALL.md, "Wi-Fi"](INSTALL.md#wi-fi). Without one they answer
`409 {"error": {"code": "wifi_unavailable", "message": "no Wi-Fi access point is up on this router. …"}}` and
change nothing (also while netsim itself has Wi-Fi switched off, e.g. during a restart). The test rig has no
Wi-Fi, so there every Wi-Fi action answers 409.

**The requester's own connection is kept (S1).** netsim looks up the requesting device (its address, then its
MAC from ARP or the DHCP leases, then whether hostapd lists it as a Wi-Fi client) and answers
`409 would_cut_requester`, changing nothing, for:

- a kick (single or repeating) of the requester's own MAC, wired or not;
- `POST /wifi/restart` from a Wi-Fi client;
- `POST /wifi/txpower` with `dbm` of 5 or less from a Wi-Fi client (5 dBm is about 3 mW, a tenth of the
  TL-MR6400's 20 dBm: a device a room or two away may lose the link).

Send these from a device on a LAN cable. Wired requesters and requesters netsim can't identify as Wi-Fi clients are
allowed. A kick of `"all"` skips the requester instead of refusing. A running scenario's steps act as the
client that started it, so the same checks apply to them (and a refused step fails, or is skipped if `optional`).

| Undone by | kick ban | txpower | restart / Wi-Fi down |
| --- | --- | --- | --- |
| rule end, `DELETE /rules/{id}` | lifted (`ban_time: 0`) | radio's own setting restored | — |
| `POST /reset` (S6) | lifted | restored | radios brought up |
| controller restart / watchdog (S4) | lifted | restored | radios brought up |
| reboot (S5) | gone | gone | gone |

"Restored" means what netifd itself sets at radio setup: `iw phy <phy> set txpower fixed <txpower>00` if the
radio's `txpower` option is set, else `auto`. The watchdog reads what to undo from `/tmp/netsim/wifi/`.

### `GET /wifi`

The radios (`network.wireless status`), their access point interfaces, transmit power now (`txpower_dbm`,
from `iw dev <if> info`) and the regulatory maximum (`max_dbm`), connected clients (hostapd `get_clients`),
active bans and overrides.

```sh
curl -s -H "Authorization: Bearer $TOKEN" $NETSIM/wifi
```
```json
{
  "status": "hardware-pending", "note": "…", "available": true,
  "radios": [ { "radio": "radio0", "up": true, "phy": "phy0", "band": "2g", "interfaces": [ "phy0-ap0" ],
                "txpower_override_dbm": null, "txpower_dbm": 20, "max_dbm": 20 } ],
  "down_by_netsim": null,
  "clients": [ { "mac": "a4:83:e7:12:34:56", "aps": [ "hostapd.phy0-ap0" ] } ],
  "bans": []
}
```

### `POST /wifi/kick`

Disconnect a Wi-Fi client (F18). hostapd sends a Disassociation, then a Deauthentication 2 s later, so the
device has to join again; most devices do that by themselves within a few seconds. Apps see the network
vanish and come back.

| Field | | |
| --- | --- | --- |
| `mac` | required | The client's MAC address (`GET /wifi` → `clients`, or `GET /devices` → `connection: "wireless"`), or `"all"`: every connected Wi-Fi client except the requester, once |
| `repeat_every_s` | 5–3600 | Kick again every N s until `duration_s` ends: a rule (`kind: "wifi"`, `mode: "kick"`). Leave out to kick once |
| `ban_s` | 0–60, default 0 | After each kick, hostapd refuses the device's reconnection for this long |
| `reason` | 1–65535, default 3 | IEEE 802.11 reason code sent with the frames |
| `duration_s`, `hold`, `label` | | As for other rules; repeated kicks only |

Kick once: no rule, `id` is `null`, logged as `wifi.kick`. `404 not_associated` if the MAC isn't connected. The
answer has `kicked` (the MAC) and `aps`.

Kick everyone: `{"mac": "all"}` kicks every Wi-Fi client connected right now, once, except the device sending
the request (S1). No rule; `repeat_every_s` with `"all"` is a `400`. The answer's `kicked` is the list of MACs
kicked (possibly empty), and the `wifi.kick` event has `mac: "all"` and `kicked`.
Repeated: a rule like any other (extend, remove, reset); the first kick is immediate, each later one is logged
as `wifi.kick` with `associated` (false when the device was not connected at that moment). A repeated kick of a
device that isn't connected right now is accepted with a `warning`.

```sh
curl -s -X POST -H "Authorization: Bearer $TOKEN" \
  -d '{"mac":"a4:83:e7:12:34:56","repeat_every_s":30,"ban_s":5,"duration_s":300}' $NETSIM/wifi/kick
```
```json
{ "id": "r-9", "applied": { "mac": "a4:83:e7:12:34:56", "repeat_every_s": 30, "ban_s": 5, "reason": 3, "kicks": 1 },
  "target": { "devices": [ "a4:83:e7:12:34:56" ] }, "aps": [ "hostapd.phy0-ap0" ],
  "expires_at": "2026-12-04T14:35:10.000Z", "hold": false, "state": { "…": "…" } }
```

Mechanism: `ubus call hostapd.<ifname> del_client '{"addr":…,"reason":3,"deauth":true,"ban_time":<ms>}'` on
every access point the client is on (found with `get_clients` first: `del_client` also answers OK for a station
it doesn't know).

### `POST /wifi/txpower`

Lower a radio's transmit power (F19) so devices see a weak signal: lower rates, more retries, eventually
dropped connections at the edge of a room. A rule (`kind: "wifi"`, `mode: "txpower"`) with a deadline.

| Field | | |
| --- | --- | --- |
| `dbm` | required, 0 – regulatory max | Transmit power in dBm, rounded to a whole number. The TL-MR6400's maximum is 20 dBm (country `00`) |
| `radio` | default: the radio that is up | `radio0` on the TL-MR6400 (one 2.4 GHz radio) |
| `duration_s`, `hold`, `label` | | As for other rules |

`applied.reported_dbm` is what the driver reports straight after (`iw dev <if> info`); a `warning` says if it
differs. Below a few dBm the mt76 driver may not go lower than its calibrated floor; this is unverified.
Several rules on one radio: the newest wins; removing it re-applies the next newest.

```sh
curl -s -X POST -H "Authorization: Bearer $TOKEN" -d '{"dbm":3,"duration_s":120}' $NETSIM/wifi/txpower
```
```json
{ "id": "r-10", "applied": { "radio": "radio0", "phy": "phy0", "dbm": 3, "restore": "auto", "reported_dbm": 3 },
  "target": { "devices": "all" }, "expires_at": "2026-12-04T14:34:10.000Z", "hold": false, "state": { "…": "…" } }
```

Mechanism: `iw phy phy0 set txpower fixed 300` (mBm), restored with `iw phy phy0 set txpower auto` (or the
radio's configured value). A Wi-Fi restart makes netifd set the radio's own value again; netsim re-applies
active overrides 3 s and 10 s after the radio comes back.

### `POST /wifi/restart`

Restart Wi-Fi (F31): every radio with an access point (or only `radio`) goes down, so every client
disassociates, and comes back up 2 s later. Clients reconnect by themselves, usually within 5–15 s. A one-shot
action: no rule, logged as `wifi.restart` and `wifi.restart_up`. Body optional: `{ "radio": "radio0", "label": "…" }`.

```sh
curl -s -X POST -H "Authorization: Bearer $TOKEN" -d '{}' $NETSIM/wifi/restart
```
```json
{ "restarted": [ "radio0" ], "clients_disconnected": 3, "back_in_s": 2,
  "note": "clients reconnect by themselves, usually within 5-15 s of the radio coming back", "state": { "…": "…" } }
```

Mechanism: `ubus call network.wireless down '{"device":"radio0"}'`, then `… up` (what `wifi down` / `wifi up`
do, without `wifi up`'s `network reload`). While the radio is down a marker in `/tmp/netsim/wifi/down` lets
reset, a restarted controller or the watchdog bring it back. `409 busy` if a restart is already running.

### `POST /power`

Turn off (F35): for `duration_s` (or until removed, with `hold`) the router behaves as if it had no power, then
comes back like a router booting. Body: `{"state": "off", "duration_s"?, "hold"?, "boot_s"?, "label"?}`, or
`{"state": "on"}` to turn it back on at once.

While off, every device sees:

- no internet (nothing forwarded, IPv4 or IPv6);
- no other device on the LAN: wired LAN ports are disabled in the switch chip (the link drops, as on a power
  cut), Wi-Fi radios go down, and frames that meet in the router's bridge (Wi-Fi ↔ wired) are dropped;
- a silent router: no DHCP, DNS, ping, ARP replies or IPv6 router adverts. A deliberate exception to S2, like
  F13's `no_dhcp`.

**The requester keeps the API.** The device that sends the request (found from the HTTP client address and
the router's ARP table) keeps ARP, its DHCP lease and TCP to the router's API, panel and SSH ports (S1), and
nothing else: no internet, DNS or ping. Its switch port is never disabled. TP-Link/MediaTek (rt305x) switches
can't report which port a MAC is on, so that port is `netsim.main.admin_port` if set, else the only wired LAN
port with a link. If the requester is on Wi-Fi, Wi-Fi stays up (other Wi-Fi devices stay associated but get
nothing) and every wired LAN port can go. When netsim can't tell which port is the requester's, it refuses
(`409 admin_port_unknown`) rather than risk cutting it off. The CPU port and the WAN port are never touched.

| Field | Notes |
| --- | --- |
| `state` | Required. `off`, or `on` (removes the power rule at once, no boot; `200 {"removed": null}` if it was on) |
| `duration_s`, `hold` | How long it stays off (1–3600, default 300), or `hold: true` until removed ([Durations](#durations)) |
| `boot_s` | 0–120, default 30. The boot after the off time; 0 = everything back at once |
| `label` | Optional, as everywhere |

Boot (`phase` in the rule view): `off` → `boot_lan` (first half of `boot_s`: switch ports and the LAN come back,
devices see each other, the router is still silent) → `boot_services` (second half: the router answers DHCP,
DNS, ping and ARP, Wi-Fi comes back, still no internet) → the rule expires and the internet is back.
`expires_at` is the end of the boot; `phase_remaining_s` counts down the current phase. `PATCH /rules/{id}`
turns it off again for the new `duration_s` (then boots). `DELETE /rules/{id}`, `{"state": "on"}` and
`POST /reset` turn it on at once (< 2 s).

```sh
curl -s -X POST -H "Authorization: Bearer $TOKEN" -d '{"state":"off","duration_s":60,"boot_s":30}' $NETSIM/power
```
```json
{ "id": "r-12", "applied": { "state": "off", "off_s": 60, "boot_s": 30,
    "requester": { "ip": "192.168.1.171", "mac": "aa:bb:cc:dd:ee:01", "connection": "wired" },
    "switch": "switch0", "kept_port": 0, "cut_ports": [ 1, 2 ], "wifi": "down" },
  "target": { "devices": "all" }, "expires_at": "2026-12-04T14:42:10.000Z", "hold": false, "state": { "…": "…" } }
```

`params.wifi`: `down`, `kept_up` (the requester is on Wi-Fi) or `none` (no radio up). `switch` is null on a
router without a switch chip (the rig): then only devices that meet in the router's bridge are separated, and a
`warning` says so.

Errors: `409 already_off` (one power rule at a time), `409 requester_unknown` (the request didn't come from a
LAN device in the ARP table, e.g. from the router itself), `409 admin_port_unknown` / `admin_port_mismatch` /
`bad_config` / `switch_unknown` (set `admin_port` in `/etc/config/netsim`), `503 not_supported` (the kernel has
no nft bridge support: package `kmod-nft-bridge`, part of the netsim firmware).

Mechanism: one nft table, `bridge netsim` (input, forward and output hooks of the LAN bridge); `swconfig dev
<switch> port <n> set disable 1` + `set apply` (runtime only; `/etc/config/network` is not touched); Wi-Fi
through the Wi-Fi module (`ubus call network.wireless down`/`up`). Before a port or radio changes,
`/tmp/netsim/power.state` records what to undo, so reset, a restarted controller and the watchdog (S4) restore
it; a reboot restores everything from config (S5). Status: `features.power` shows `bridge_filter`, the switch
and its LAN ports, and what is applied now. Hardware-pending: the switch and Wi-Fi parts (tested with recorded
`swconfig` output only); the bridge part is tested on the rig.

### Scenarios

A scenario (F24–F26) is a named, ordered list of steps. Each step runs one API action for `hold_s` seconds,
then the next step starts. Built-in scenarios ship with netsim and can't be changed; custom ones are kept in
`/etc/netsim/scenarios.json` and survive reboots (they're configuration). A *running* scenario is active state:
it lives in RAM only, so a reboot or controller restart ends it and leaves a clean network (S5).

**Step format**

```json
{ "action": "conditions", "body": { "preset": "poor_4g" }, "hold_s": 60, "note": "weak signal" }
```

| Field | Meaning |
| --- | --- |
| `action` | `conditions`, `outage`, `block`, `dns`, `dhcp_rotate`, `uplink`, `power`, `wifi_kick`, `wifi_txpower`, `wifi_restart` run that endpoint (`POST /conditions`, `/outage`, `/block`, `/dns`, `/dhcp/rotate`, `/uplink`, `/power`, `/wifi/kick`, `/wifi/txpower`, `/wifi/restart`) with `body` as the request body. `wait` does nothing (the network stays as it is). `clear` removes the rules this scenario made so far. `remove` with `"body": {"step": N}` removes the rules step N made (steps are numbered from 1). `reset` resets the whole network, as `POST /reset`, and the scenario keeps going. |
| `body` | The endpoint's own request body, checked by the endpoint's own validator. A string can contain `${name}` for a declared param. `hold` is not allowed. |
| `hold_s` | How long the step lasts, 1–3600 s (clamped). The hold times add up to at most 14,400 s (4 h): the scenario's overall deadline. |
| `note` | Optional text (up to 100 characters) shown in `GET /status` while the step runs. |
| `optional` | `true`: if the step fails when it runs, it is skipped instead of stopping the scenario. Logged as `scenario.step` with `skipped: true` and the `error`; the scenario goes on with the next step after the step's `hold_s`. Default `false`. Use it for steps that need hardware a router may lack (Wi-Fi, a modem). |

**Deadlines.** A step's rules last until the step ends. If its body gives `duration_s`, they can outlast
the step, but never the scenario. When a scenario finishes, any of its rules still active are removed. Stopping it
resets the network. So does a step that fails while the scenario runs (for example, when 64 rules are already
active).

**Checks.** Every step body is validated by its endpoint's validator when the scenario is saved (each param's
`example` is substituted) and again when it is run (the run's params are substituted), before anything is
applied. Except: `power`, `wifi_kick`, `wifi_txpower` and `wifi_restart` steps act at once or depend on who
started the run, so they are only checked when they run; so are `optional` steps. The error names the field, such as `steps[1].body.mode` (step indexes in field paths count from 0).
If a step still fails while running (for example, when 64 rules are already active), the scenario stops and
the network is reset.

**Params.** A scenario can declare up to 8 params, such as `"params": {"dest": {"description": "…", "example":
"api.example.com"}}`, and use `${dest}` in step bodies and notes. Each run must give a value for every declared
param.

### `GET /scenarios`

All scenarios, keyed by name, with `total_s` (the sum of the hold times) and `builtin`, plus `running`
(the running scenario's name, or null).

```sh
curl -s -H "Authorization: Bearer $TOKEN" $NETSIM/scenarios
```
```json
{ "running": null, "scenarios": {
  "drop_30s_mid_session": { "description": "Drop for 30 s mid-session: …", "params": null, "total_s": 90, "builtin": true,
    "steps": [ { "action": "wait", "hold_s": 30, "note": "session running normally" },
               { "action": "outage", "body": { "mode": "drop" }, "hold_s": 30, "note": "connection lost" },
               { "action": "wait", "hold_s": 30, "note": "connection back" } ] },
  "…": "…" } }
```

Built-in scenarios:

| Name | What it does | Length |
| --- | --- | --- |
| `degrade_recover` | Gradual degrade then recover: `good_4g`, `poor_4g`, `3g`, `2g_edge` (60 s each), then `3g`, `poor_4g` (30 s each), `good_4g` (60 s) | 6 min |
| `drop_30s_mid_session` | 30 s normal, every packet dropped for 30 s (`outage` `drop`), 30 s normal | 90 s |
| `flaky_evening` | Random short outages (2–10 s, about one every 40 s on average) for 10 minutes | 10 min |
| `backend_down` | 15 s normal, `params.dest` blackholed for 60 s while everything else works, 15 s normal. Needs `params.dest` (IPv4, CIDR or domain) | 90 s |

### `GET /scenarios/{name}`

One scenario. `404` if there is none of that name.

```sh
curl -s -H "Authorization: Bearer $TOKEN" $NETSIM/scenarios/backend_down
```
```json
{ "name": "backend_down", "scenario": { "params": { "dest": { "example": "api.example.com", "description": "…" } }, "total_s": 90, "builtin": true, "steps": [ "…" ] } }
```

### `PUT /scenarios/{name}`

Creates or replaces a custom scenario. The body has `steps` (1–64) and optionally `description` and `params`.
Names follow the preset rules; `stop` is reserved. Changing a built-in gives `409 conflict`. Up to 64 custom
scenarios can be saved (`409 too_many_scenarios`). Logged as `scenario.save`.

```sh
curl -s -X PUT -H "Authorization: Bearer $TOKEN" $NETSIM/scenarios/checkout_drop -d '{
  "description": "Checkout on a weak signal, then a 20 s drop",
  "steps": [
    { "action": "conditions", "body": { "preset": "poor_4g" }, "hold_s": 60, "note": "weak signal" },
    { "action": "outage", "body": { "mode": "drop" }, "hold_s": 20, "note": "connection lost" },
    { "action": "wait", "hold_s": 30, "note": "back to normal" } ] }'
```
```json
{ "name": "checkout_drop", "scenario": { "description": "…", "steps": [ "…" ], "total_s": 110, "builtin": false }, "clamped": null }
```

A bad step is rejected with its field and nothing is saved:

```json
{ "error": { "code": "invalid_value", "message": "step 2 (outage): mode must be one of: drop, flap, brownout, random, large_packets", "field": "steps[1].body.mode" } }
```

### `DELETE /scenarios/{name}`

Deletes a custom scenario (`409` for a built-in, `404` if there is none). If that scenario is running, the run
carries on. Logged as `scenario.delete`.

```sh
curl -s -X DELETE -H "Authorization: Bearer $TOKEN" $NETSIM/scenarios/checkout_drop
```
```json
{ "deleted": "checkout_drop" }
```

### `POST /scenarios/{name}/run`

Starts a scenario. Step 1 is applied at once, each next step when the previous one's `hold_s` is over. The
body is optional:

- `params`: a string value for each param the scenario declares, e.g. `{"dest": "api.example.com"}`.
- `target`: `{"devices": [...]}` (IPv4 or MAC addresses). Applies every step to these devices only. Destinations
  belong in the steps or in params. Not added to router-wide steps (`power`, `uplink`, `wifi_kick`,
  `wifi_txpower`, `wifi_restart`), whose bodies are sent as written.
- `label`: replaces the label of every rule the scenario makes.

The run remembers the client that started it, and every step acts as if that client sent it: a `power` step
keeps that device's panel reachable (S1), and a `wifi_kick` of `"all"` skips it.

Only one scenario runs at a time: while one runs, this answers `409 scenario_running`. Stop it first. `404` if
there is no such scenario. `400` if a param is missing or a step doesn't validate. Logged as `scenario.start`,
then `scenario.step` for every step, then `scenario.finish` at the end (or `scenario.stop`).

```sh
curl -s -X POST -H "Authorization: Bearer $TOKEN" -d '{"params": {"dest": "api.example.com"}, "label": "checkout test"}' \
  $NETSIM/scenarios/backend_down/run
```
```json
{ "scenario": { "name": "backend_down", "step": 1, "steps": 3, "action": "wait", "note": "everything works",
    "started_at": "2026-12-04T14:30:10.123Z", "ends_at": "2026-12-04T14:31:40.123Z", "remaining_s": 90.0,
    "step_ends_at": "2026-12-04T14:30:25.123Z", "step_remaining_s": 15.0, "rules": [], "…": "…" },
  "state": { "…": "…" } }
```

While it runs, `GET /status` has the same object in `scenario`. It shows `step` (counted from 1) of `steps`,
`step_remaining_s`, `remaining_s` for the whole scenario, and the ids of its active `rules`. `scenario` is
null when nothing runs. `POST /reset` also stops the scenario.

### `POST /scenarios/stop`

Stops the running scenario and resets the network, as `POST /reset` does. With nothing running it changes
nothing and answers `200` with `"stopped": null`.

```sh
curl -s -X POST -H "Authorization: Bearer $TOKEN" $NETSIM/scenarios/stop
```
```json
{ "stopped": "backend_down", "reset": true, "state": { "active": false, "scenario": null, "…": "…" } }
```

## Field reference

### Condition fields

Used by `POST /conditions` (top level and `overrides`), `PUT /presets/{name}`, and `overrides` on a
brownout. Values outside the range are clamped and listed in `clamped`.

| Field | Unit | Range | Default | Meaning |
| --- | --- | --- | --- | --- |
| `down_kbit` | kbit/s | 0–1,000,000 | 0 (no cap) | Download cap (router → device), layer-2 bytes. 1–7 becomes 8 |
| `up_kbit` | kbit/s | 0–1,000,000 | 0 (no cap) | Upload cap (device → router) |
| `latency_ms` | ms | 0–10,000 | 0 | Added **round-trip** delay, half per direction |
| `down_latency_ms` | ms | 0–5000 | `latency_ms`/2 | Download delay; overrides the split |
| `up_latency_ms` | ms | 0–5000 | `latency_ms`/2 | Upload delay; overrides the split |
| `jitter_ms` | ms | 0–5000 | 0 | Delay variation, each direction |
| `down_jitter_ms` | ms | 0–5000 | `jitter_ms` | Download jitter |
| `up_jitter_ms` | ms | 0–5000 | `jitter_ms` | Upload jitter |
| `jitter_corr_pct` | % | 0–100 | 0 | Correlation between successive delays |
| `loss_pct` | % | 0–100 | 0 | **Round-trip** loss; each direction drops 1 − √(1 − L) |
| `down_loss_pct` | % | 0–100 | from `loss_pct` | Download loss; overrides the split |
| `up_loss_pct` | % | 0–100 | from `loss_pct` | Upload loss; overrides the split |
| `loss_mode` | | `random` \| `burst` | `random` | `burst` = Gilbert-Elliott bursty loss |
| `burst_len` | packets | 1–100 | 3 | Mean burst length for `burst` |
| `corrupt_pct` | % | 0–100 | 0 | Corrupted packets |
| `duplicate_pct` | % | 0–100 | 0 | Duplicated packets |
| `reorder_pct` | % | 0–100 | 0 | Reordered packets |
| `delay_dist` | | `uniform` \| `normal` \| `pareto` \| `paretonormal` | `uniform` | Shape of the jitter around the delay. Uniform spreads delays evenly over delay ± jitter; constant delay is jitter 0 |
| `ber` | errors/bit | 0–0.001 | 0 | Bit error rate. netem has no BER, so it becomes corrupted packets: 1 − (1 − ber)^12000 of 1500-byte packets get one flipped bit. Receivers drop them on checksum, so apps see it as loss |

If you send only `down_latency_ms`/`up_latency_ms`, the `latency_ms` reported back is their sum.

### Target

```json
{ "devices": ["192.168.1.120", "a4:83:e7:12:34:56"], "dest": "api.example.com" }
```

| Field | Notes |
| --- | --- |
| `devices` | 1–32 IPv4 or MAC addresses. A MAC is looked up in the DHCP leases and ARP; while a rule names a device by MAC, netsim re-checks every 2 s and moves the rule to the device's new IP (`device.moved` in the log). Leave out or `null` = all devices |
| `dest` | IPv4 address, CIDR (`10.0.0.0/8`, normalised to the network address) or domain. Leave out = every destination. Not allowed on `/block`, which uses its own `dest` field |

In responses, `target.devices` is `"all"` or the list you sent. `target.dest` is present only when the rule has
a destination.

### Durations

| Field | Unit | Range | Default |
| --- | --- | --- | --- |
| `duration_s` | s | 1–3600 (clamped) | 300 |
| `hold` | boolean | `true` / `false` | `false`; must be sent explicitly |
| `up_s`, `down_s` (flap) | s | 1–3600 | required |
| `min_s`, `max_s` (random) | s | 1–600 | 2, 15 |
| `avg_interval_s` (random) | s | 2–3600 | 60 |
| `repeat_every_s` (block, kill_established) | s | 5–3600 | none (cut once) |
| `down_s`, `up_s` (block, on and off) | s | 1–3600 | none (blocked all the time) |
| `max_bytes` (large_packets) | bytes | 576–1480 | 1400 |

### Rule view

What `GET /status`, `GET /rules` and the panel show for each rule.

| Field | Notes |
| --- | --- |
| `id` | `r-<n>` |
| `kind` | `conditions`, `outage`, `block`, `dns`, `dhcp`, `wifi`, `uplink` or `power` |
| `mode` | Outage or block mode (`drop`, `flap`, `random`, `brownout`, `large_packets`, `no_internet` for F13; `blackhole`, `refuse`, `kill_established`), DNS mode for `dns` rules (`timeout`, `nxdomain`, `servfail`, `slow`), `rotate` for `dhcp` rules, `kick` or `txpower` for `wifi`, `select`, `kill`, `modem_restart` or `modem_mode` for `uplink`, `off` for `power`; null for conditions |
| `source` | `api`, `panel` or `mcp` |
| `label` | The label sent, or null |
| `preset` | Preset name, or null |
| `created_at`, `expires_at` | ISO times; `expires_at` is null when held |
| `remaining_s` | Seconds left (3 decimals); null when held |
| `hold` | boolean |
| `target` | `{devices: "all" \| [...], dest?}` |
| `device_names` | Names of the target devices that have one, keyed by the IP or MAC in the target (`{"192.168.1.120": "Till 2"}`); null if none |
| `applied` | Per-direction condition values (conditions and brownout) |
| `params` | Outage or block parameters (`up_s`/`down_s`; `min_s`/`max_s`/`avg_interval_s`; `max_bytes`; `mode`/`dest`/`port`/`proto`/`repeat_every_s`/`down_s`/`up_s`) |
| `phase`, `phase_remaining_s` | Flap and random outages, on-and-off blocks: `up`/`down` and seconds left in it. Power: `off`, `boot_lan`, `boot_services` |
| `dest`, `resolved` | Block destination and the addresses a domain resolved to |
| `unresolved_devices` | Target MACs that aren't on the network right now |
| `counters` | The kernel's own counters for this rule (packets sent, dropped, delayed), so you can check it's working |

## Presets

Built in (`router/files/presets.json`, installed as `/usr/share/netsim/presets.json`). Apply one with
`POST /conditions {"preset": "<name>"}`. Latency is round trip and loss is round trip, as described above.

| Preset | down_kbit | up_kbit | latency_ms | jitter_ms | loss_pct | Notes |
| --- | --- | --- | --- | --- | --- | --- |
| `good_4g` | 20000 | 8000 | 60 | 15 | 0 | Healthy 4G: fast but with mobile latency |
| `poor_4g` | 4000 | 1000 | 150 | 60 | 2 | Weak 4G signal |
| `3g` | 1500 | 750 | 300 | 50 | 0.5 | 3G / HSPA |
| `2g_edge` | 240 | 200 | 800 | 100 | 1 | 2G EDGE |
| `congested_wifi` | 3000 | 1000 | 80 | 120 | 5 | Busy Wi-Fi; `loss_mode: burst`. Jitter > one-way delay, so mean rise ≈ 100 ms (open question 6) |
| `satellite` | 10000 | 2000 | 650 | 30 | 1 | Geostationary satellite |
| `lossy` | 0 | 0 | 20 | 5 | 10 | No speed cap, 10% loss |
| `brownout` | 50 | 50 | 1500 | 500 | 10 | Link up but barely usable; also the base of `POST /outage {"mode":"brownout"}` |

Custom presets (`PUT /presets/{name}`) are listed alongside the built-in ones with `"builtin": false`.

## Event log actions

Every event has `ts`, `source` (`api`, `panel`, `mcp` or `controller`) and `action`, plus fields that
depend on the action:

| Action | Extra fields |
| --- | --- |
| `controller.start` | `version`, `lan_dev`, `lan_ip`, `has_connmark` |
| `conditions.apply`, `outage.start`, `block.start`, `dns.start`, `dhcp.rotate_start` | `rule`, `mode`, `preset`, `applied`, `params`, `target`, `dest`, `expires_at`, `flows_marked`, `label`, `device_names` |
| `outage.phase` | `rule`, `mode`, `phase`, `until` (flap and random outages; on-and-off blocks, with the block's `mode`) |
| `block.cut` | `rule`, `flows_marked`, `label`, `device_names` (repeating `kill_established`, only when at least one flow was cut) |
| `rule.extend` | `rule`, `kind`, `mode`, `expires_at`, `hold`, `duration_s`, `label`, `device_names` |
| `rule.remove`, `rule.expired` | `rule`, `label`, `device_names`; on expiry also `kind`, `mode` |
| `preset.save`, `preset.delete` | `name`, `params` |
| `device.name` | `mac`, `name` (null when removed), `previous` |
| `domain.resolved` | `rule`, `ips` |
| `dhcp.rotate` | `rule`, `moved` (MACs given a new address this round), `assignments` (MAC → IP), `pool_full`, `label` |
| `dhcp.reserve` | `mac`, `ip`, `name`, `previous` (`{ip, name}` when an existing netsim reservation changed, else null) |
| `dhcp.unreserve` | `mac`, `ip`, `name` |
| `device.moved` | `resolved` (rule id → its devices' new IPs, for rules that name a device by MAC) |
| `reset` | none |
| `scenario.save`, `scenario.delete` | `name`; on save also `steps`, `total_s` |
| `scenario.start` | `scenario`, `steps`, `total_s`, `ends_at`, `params`, `target`, `label` |
| `scenario.step` | `scenario`, `step` (from 1), `steps`, `step_action`, `hold_s`, `note`, `label`, `body` (as sent to the endpoint), `rules` (ids made), `removed` (clear/remove), `error` (if it failed), `skipped` (true: an `optional` step failed and the scenario went on) |
| `scenario.finish` | `scenario`, `steps`, `duration_s`, `removed`, `label` |
| `scenario.stop` | `scenario`, `step`, `steps`, `reason` (`stopped`, `reset` or `error`), `error`, `label` |
| `wifi.kick_start` | as `conditions.apply` (repeated kick rule created) |
| `wifi.kick` | `mac`, `aps`, `reason`, `ban_s`, `errors`, `label`; for a repeated kick `rule`, `associated`, `kicks`; for `mac: "all"` `kicked` (the MACs) instead of `aps` |
| `wifi.txpower` | as `conditions.apply` (`applied`: `radio`, `phy`, `dbm`, `restore`, `reported_dbm`) |
| `uplink.select`, `uplink.kill`, `uplink.modem_restart`, `uplink.modem_mode` | as `conditions.apply` (`params`: `uplink`, `down`; `how`; `radio_mode`, `uqmi_modes`, `restore_to`) |
| `rule.replaced` | `rule`, `by`, `mode` (an uplink rule replaced by a newer one of the same kind) |
| `modem.command` | `what`, `ok`, `exit`, `output` (each uqmi command netsim ran in the background) |
| `modem.restore_pending` | `modes`, `reason` (radio mode to restore once the modem is back) |
| `wifi.restart`, `wifi.restart_up` | `radios`; on restart also `clients_disconnected`, `back_in_s`, `label` |
| `power.off` | as `conditions.apply` (`params`: requester, `kept_port`, `cut_ports`, `wifi`, `off_s`, `boot_s`); the boot shows as `outage.phase` (`phase` `boot_lan`, `boot_services`) |
| `engine.error`, `internal.error` | `where`, `error` |

## Not yet available (501)

These endpoints exist so that clients can be written against them now. Until their phase they answer
`501 {"error": {"code": "not_implemented", …}}` (after the token check).

| Endpoint | Feature | Phase |
| --- | --- | --- |
| (none at the moment) | | |

`GET /status` reports `uplink` and `wifi` with `"status": "hardware-pending"` until Phase 4 is tested on the
real router. The uplink and Wi-Fi endpoints are built (see [Uplink](#uplink-hardware-pending) and
[Wi-Fi](#wi-fi-hardware-pending)) but hardware-pending.

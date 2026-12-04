# netsim-mcp

An MCP server that lets Claude (Claude Code or the Claude desktop app) drive netsim: make the network slow, lossy
or broken for a device on the simulator's LAN, check what is active, and reset it. It is a thin, stateless wrapper
over the netsim HTTP API (`docs/API.md`). All validation and safety rules live on the router.

Run it on a machine that is on the netsim router's LAN (its Wi-Fi or an Ethernet port), such as your laptop.

## Build

Needs Node 20 or later.

```sh
cd mcp
npm install
npm run build      # -> mcp/dist/index.js
npm test           # unit tests and the schema check against docs/openapi.yaml (needs ruby to parse the YAML)
```

## Configuration

| Variable | Required | Meaning |
| --- | --- | --- |
| `NETSIM_URL` | yes | The router's address, e.g. `http://192.168.1.1:8080`. `/api/v1` is added if you leave it out |
| `NETSIM_TOKEN` | yes | The API token. On the router: `uci get netsim.main.token` |
| `NETSIM_TIMEOUT_MS` | no | Per-request timeout, default 8000 |

Every request sends `X-Netsim-Source: mcp`, so the router's status and event log show which changes came from
Claude. Requests are never retried. The token is never printed.

## Add it to Claude Code

```sh
claude mcp add netsim \
  -e NETSIM_URL=http://192.168.1.1:8080 \
  -e NETSIM_TOKEN=<token> \
  -- node /absolute/path/to/mcp/dist/index.js
```

## Add it to the Claude desktop app

In `claude_desktop_config.json` (Settings > Developer > Edit Config):

```json
{
  "mcpServers": {
    "netsim": {
      "command": "node",
      "args": ["/absolute/path/to/mcp/dist/index.js"],
      "env": {
        "NETSIM_URL": "http://192.168.1.1:8080",
        "NETSIM_TOKEN": "<token>"
      }
    }
  }
}
```

If `node` isn't on the app's PATH, give its full path in `command` (for example the output of `which node`).

## Tools

Every tool that impairs the network needs `duration_s` (1-3600 seconds) and reverts by itself when it runs out.
`hold: true` keeps a rule with no deadline; it is a separate argument and should only be used on purpose.
Impairing tools also take an optional `label`, shown in the status and the log. Results start with a one-line
summary (for example `Applied poor_4g to 192.168.1.120 for 120 s. Reverts 14:32:10 UTC. Rule r-7.`), followed by
the router's JSON.

| Tool | API | What it does |
| --- | --- | --- |
| `get_overview` | (none) | What netsim can do, the safety rules and worked examples (also sent as the server instructions) |
| `get_status` | `GET /status` | Active rules, time left, kernel counters, warnings |
| `list_devices` | `GET /devices` | Devices on the LAN, to find the one under test |
| `name_device` / `forget_device_name` | `PUT` / `DELETE /devices/{mac}` | Give a device a readable name / remove it |
| `recent_lookups` / `clear_lookups` | `GET` / `DELETE /lookups` | Host names each device looked up lately, to find a backend to block * |
| `list_presets` | `GET /presets` | Preset names and values |
| `save_preset` / `delete_preset` | `PUT` / `DELETE /presets/{name}` | Save or delete a custom preset |
| `apply_preset` | `POST /conditions` | A preset (`poor_4g`, `3g`...), optional overrides |
| `set_conditions` | `POST /conditions` | Custom bandwidth, latency, jitter, loss, corruption |
| `start_outage` | `POST /outage` | Drop, flap, brownout, random outages, or large packets dropped (path-MTU black hole) |
| `block_host` | `POST /block` | Blackhole, refuse (steadily or on and off), or cut open connections to a destination |
| `break_dns` | `POST /dns` | DNS timeout, NXDOMAIN, SERVFAIL or slow answers * |
| `get_dhcp` | `GET /dhcp` | DHCP pool, leases and reservations * |
| `rotate_ips` | `POST /dhcp/rotate` | Give devices new IP addresses, once or repeatedly * |
| `reserve_ip` / `remove_reservation` | `PUT` / `DELETE /dhcp/reservations/{mac}` | Pin a device to an IP * |
| `get_uplink` | `GET /uplink` | Uplinks and modem state * (needs the real router) |
| `switch_uplink` | `POST /uplink` | Select or kill an uplink * (needs the real router) |
| `modem_action` | `POST /uplink` | Restart the modem, or force 4G/3G * (needs the real router) |
| `restore_uplink` | `POST /uplink` | Undo uplink rules now * |
| `get_wifi` | `GET /wifi` | Radios, Wi-Fi clients, bans * (needs the real router) |
| `kick_wifi_client` | `POST /wifi/kick` | Disconnect a Wi-Fi client, or every one (`"all"`) * (needs the real router) |
| `set_wifi_txpower` | `POST /wifi/txpower` | Weaker Wi-Fi signal for a while * (needs the real router) |
| `restart_wifi` | `POST /wifi/restart` | Every Wi-Fi client drops and rejoins * (needs the real router) |
| `turn_off_router` / `turn_on_router` | `POST /power` | The router acts as if it lost power, then boots; or back on at once |
| `list_scenarios` / `get_scenario` | `GET /scenarios`, `GET /scenarios/{name}` | Scenario names; one scenario's steps * |
| `save_scenario` / `delete_scenario` | `PUT` / `DELETE /scenarios/{name}` | Save or delete a custom scenario * |
| `run_scenario` / `stop_scenario` | `POST /scenarios/{name}/run`, `POST /scenarios/stop` | Run (with params, devices, label) or stop a scenario * |
| `remove_rule` | `DELETE /rules/{id}` | Remove one rule |
| `extend_rule` | `PATCH /rules/{id}` | New deadline, or hold |
| `reset_network` | `POST /reset` | Remove everything. Call it at the end of every test |
| `get_event_log` | `GET /log` | Event log with UTC timestamps, to line up with app logs |

Not a tool, on purpose: `GET /health`, `POST /login`, `POST /password`, `GET /rules` (same as `get_status`),
`GET /presets/{name}` (`list_presets` has them all). `test/schema.test.mjs` checks that every other operation in
`docs/openapi.yaml` has a tool.

\* Arrives in a later netsim phase. Until the router has it, the tool answers "not available on this router yet".

## Errors

- Router unreachable: says so and asks you to check that this machine is on the simulator's LAN and that
  `NETSIM_URL` is right.
- `401`: the token is wrong.
- Any other router error: the router's `code`, `message` and `field` are passed through unchanged.

## Tests

- `npm test`: the HTTP layer against a local fake router, the stdio entry point, and every tool's input schema
  checked against `docs/openapi.yaml` (paths, methods, field names, types, enums and ranges).
- `rig/test_mcp.py`: the round trip on the Docker rig. It starts `dist/index.js`, calls each tool over MCP, and
  checks the effect through the API. Run it with the rig up: `python3 rig/test_mcp.py -v`.

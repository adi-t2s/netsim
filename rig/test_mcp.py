#!/usr/bin/env python3
"""MCP round trip on the Docker rig (REQUIREMENTS.md section 8, "MCP round trip"). Skipped if the rig isn't up.

Spawns the built server (`node mcp/dist/index.js`) on this machine with NETSIM_URL=http://192.168.8.1:8080 and the
rig's token, speaks MCP JSON-RPC over its stdin/stdout (initialize, tools/list, tools/call), and checks that each tool
produces its API effect. Effects are checked independently through the API from netsim-client-a (as
rig/test_openapi.py does), not only through the MCP server's own answers.

Needs: the rig up (`make rig-up` or inside `make test`), `cd mcp && npm install && npm run build`, Node 20+ on PATH
(or NODE=/path/to/node), and the rig API reachable from this machine (OrbStack routes the rig's subnets to the Mac).
Only client-a is targeted, with short durations; the network is reset at the start and the end.

Tools whose endpoints are not built yet (DNS, scenarios, uplink, Wi-Fi, DHCP) pass if they either work or answer
"not available on this router yet". A 400 unknown_field/invalid_type from them fails: it means the MCP tool's
guessed request body doesn't match what the router now implements.

Run: `python3 rig/test_mcp.py -v` with the rig up. NETSIM_SKIP_LIVE=1 skips; NETSIM_REQUIRE_RIG=1 makes a missing
rig, build or route a failure.
"""
import json
import os
import queue
import re
import shutil
import subprocess
import sys
import threading
import time
import unittest
import urllib.request
from urllib.parse import quote

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from test_openapi import api, token  # noqa: E402
from test_acceptance import dx  # noqa: E402
from test_panel import require_rig  # noqa: E402

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
SERVER_JS = os.path.join(ROOT, "mcp", "dist", "index.js")
RIG_URL = "http://192.168.8.1:8080"
CLIENT_A = "192.168.8.10"
NVM_NODE = os.path.expanduser("~/.nvm/versions/node/v22.22.3/bin/node")
PENDING_OK = "not available on this router yet"
CONTRACT_ERRORS = ("unknown_field", "invalid_type", "invalid_json", "missing_field")


def skip_or_fail(reason):
    if os.environ.get("NETSIM_REQUIRE_RIG"):
        raise AssertionError(reason)
    raise unittest.SkipTest(reason)


def find_node():
    node = os.environ.get("NODE") or shutil.which("node")
    if not node and os.path.exists(NVM_NODE):
        node = NVM_NODE
    return node


class McpStdio:
    """A minimal MCP client over the server's stdio: newline-delimited JSON-RPC 2.0."""

    def __init__(self, node, env):
        self.p = subprocess.Popen([node, SERVER_JS], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                  stderr=subprocess.PIPE, text=True, env=env, bufsize=1)
        self.q = queue.Queue()
        self.stderr = []
        threading.Thread(target=self._read, args=(self.p.stdout, self.q.put), daemon=True).start()
        threading.Thread(target=self._read, args=(self.p.stderr, self.stderr.append), daemon=True).start()
        self.next_id = 1

    @staticmethod
    def _read(stream, put):
        for line in stream:
            put(line)

    def send(self, msg):
        self.p.stdin.write(json.dumps(msg) + "\n")
        self.p.stdin.flush()

    def request(self, method, params=None, timeout=20):
        rid = self.next_id
        self.next_id += 1
        self.send({"jsonrpc": "2.0", "id": rid, "method": method, "params": params or {}})
        deadline = time.time() + timeout
        while True:
            left = deadline - time.time()
            if left <= 0:
                raise AssertionError(f"no MCP answer to {method} within {timeout} s; stderr: {''.join(self.stderr)}")
            try:
                line = self.q.get(timeout=left)
            except queue.Empty:
                continue
            msg = json.loads(line)   # stdout must carry JSON-RPC only
            if msg.get("id") == rid:
                if "error" in msg:
                    raise AssertionError(f"{method}: JSON-RPC error {msg['error']}")
                return msg["result"]

    def close(self):
        try:
            self.p.stdin.close()
            self.p.wait(timeout=5)
        except Exception:
            self.p.kill()


class McpRoundTrip(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        require_rig(cls)
        if not os.path.exists(SERVER_JS):
            skip_or_fail("mcp/dist/index.js is missing: run `cd mcp && npm install && npm run build`")
        node = find_node()
        if not node:
            skip_or_fail("node is not on PATH (set NODE=/path/to/node)")
        try:
            urllib.request.urlopen(RIG_URL + "/api/v1/health", timeout=3).read()
        except Exception as e:
            skip_or_fail(f"the rig API {RIG_URL} is not reachable from this machine ({e}); the MCP server runs here")
        code, _ = api("POST", "/reset")
        if code != 200:
            raise AssertionError(f"POST /reset answered {code}")
        code, data = api("GET", "/devices")
        cls.mac = next((d["mac"] for d in data.get("devices", []) if d.get("ip") == CLIENT_A), None) if code == 200 else None
        cls.prev_name = next((d.get("name") for d in data.get("devices", []) if d.get("ip") == CLIENT_A), None) if code == 200 else None
        code, data = api("GET", "/status")
        cls.t0 = data["time"]
        env = dict(os.environ, NETSIM_URL=RIG_URL, NETSIM_TOKEN=token())
        cls.mcp = McpStdio(node, env)
        init = cls.mcp.request("initialize", {"protocolVersion": "2025-06-18", "capabilities": {},
                                              "clientInfo": {"name": "rig-test-mcp", "version": "0"}})
        assert init["serverInfo"]["name"] == "netsim-mcp", init
        cls.mcp.send({"jsonrpc": "2.0", "method": "notifications/initialized"})
        cls.tools = {t["name"]: t for t in cls.mcp.request("tools/list")["tools"]}

    @classmethod
    def tearDownClass(cls):
        if getattr(cls, "mcp", None):
            cls.mcp.close()
        if getattr(cls, "mac", None):
            if cls.prev_name:
                api("PUT", "/devices/" + quote(cls.mac, safe=":"), {"name": cls.prev_name})
            else:
                api("DELETE", "/devices/" + quote(cls.mac, safe=":"))
        api("POST", "/reset")

    def tearDown(self):
        api("POST", "/reset")

    # ---- helpers ---------------------------------------------------------------------------------------

    def call(self, name, args=None):
        """tools/call -> (is_error, summary text, parsed JSON or None)."""
        r = self.mcp.request("tools/call", {"name": name, "arguments": args or {}})
        texts = [c["text"] for c in r["content"] if c["type"] == "text"]
        data = None
        if len(texts) > 1:
            try:
                data = json.loads(texts[1])
            except json.JSONDecodeError:
                pass
        return bool(r.get("isError")), texts[0] if texts else "", data

    def ok(self, name, args=None):
        err, text, data = self.call(name, args)
        self.assertFalse(err, f"{name} failed: {text} {data}")
        return text, data

    def rule(self, rid):
        code, data = api("GET", "/rules")
        self.assertEqual(code, 200, data)
        return next((r for r in data["rules"] if r["id"] == rid), None)

    def pending_ok(self, name, args):
        err, text, data = self.call(name, args)
        if err:
            code = ((data or {}).get("error") or {}).get("code")
            self.assertNotIn(code, CONTRACT_ERRORS, f"{name}: router rejected the MCP tool's body: {text}")
            self.assertTrue(PENDING_OK in text or re.match(r"The router refused \w+: 4\d\d ", text),
                            f"{name}: unexpected error: {text}")
        return err, text, data

    # ---- tests -----------------------------------------------------------------------------------------

    def test_01_tools_list(self):
        expected = {"get_overview", "get_status", "list_devices", "recent_lookups", "clear_lookups", "list_presets",
                    "save_preset", "delete_preset", "apply_preset", "set_conditions", "start_outage", "block_host",
                    "break_dns", "switch_uplink", "get_uplink", "modem_action", "restore_uplink", "kick_wifi_client",
                    "get_wifi", "set_wifi_txpower", "restart_wifi", "turn_off_router", "turn_on_router", "run_scenario",
                    "stop_scenario", "get_scenario", "save_scenario", "delete_scenario", "remove_rule", "reset_network",
                    "get_event_log", "extend_rule", "list_scenarios", "name_device", "forget_device_name", "get_dhcp",
                    "rotate_ips", "reserve_ip", "remove_reservation"}
        self.assertEqual(set(self.tools), expected)
        for name in ("apply_preset", "set_conditions", "start_outage", "block_host"):
            self.assertIn("duration_s", self.tools[name]["inputSchema"]["required"], name)

    def test_02_read_only_tools(self):
        text, data = self.ok("get_status")
        self.assertTrue(text.startswith("Network is clean"), text)
        self.assertEqual(data["rules"], [])
        text, data = self.ok("list_devices")
        self.assertIn(CLIENT_A, [d["ip"] for d in data["devices"]])
        self.assertIn(CLIENT_A, text)
        text, data = self.ok("list_presets")
        self.assertIn("poor_4g", data["presets"])
        self.assertIn("poor_4g", text)

    def test_03_apply_preset_extend_remove(self):
        text, data = self.ok("apply_preset", {"preset": "poor_4g", "devices": [CLIENT_A], "duration_s": 60,
                                              "label": "mcp round trip"})
        self.assertRegex(text, r"^Applied poor_4g to 192\.168\.8\.10 for 60 s\. Reverts \d\d:\d\d:\d\d UTC\. Rule r-\d+\.")
        rid = data["id"]
        r = self.rule(rid)
        self.assertIsNotNone(r, "rule not active according to the API")
        self.assertEqual((r["kind"], r["preset"], r["source"], r["label"]), ("conditions", "poor_4g", "mcp", "mcp round trip"))
        self.assertEqual(r["target"]["devices"], [CLIENT_A])
        self.assertLessEqual(r["remaining_s"], 60)
        # get_status through MCP shows it too.
        text, st = self.ok("get_status")
        self.assertIn(rid, [x["id"] for x in st["rules"]])
        self.assertIn(rid, text)
        # extend_rule
        text, _ = self.ok("extend_rule", {"id": rid, "duration_s": 600})
        self.assertGreater(self.rule(rid)["remaining_s"], 500)
        # remove_rule
        text, _ = self.ok("remove_rule", {"id": rid})
        self.assertTrue(text.startswith(f"Removed {rid}."), text)
        self.assertIsNone(self.rule(rid))
        # A second remove passes the router's 404 through.
        err, text, _ = self.call("remove_rule", {"id": rid})
        self.assertTrue(err)
        self.assertIn("404 not_found", text)

    def test_04_set_conditions(self):
        _, data = self.ok("set_conditions", {"latency_ms": 100, "loss_pct": 1, "devices": [CLIENT_A], "duration_s": 30})
        r = self.rule(data["id"])
        self.assertEqual((r["kind"], r["source"]), ("conditions", "mcp"))
        self.assertEqual(r["applied"]["latency_ms"], 100)
        self.assertEqual(r["applied"]["loss_pct"], 1)

    def test_05_start_outage(self):
        _, data = self.ok("start_outage", {"mode": "flap", "down_s": 5, "up_s": 5, "devices": [CLIENT_A], "duration_s": 30})
        r = self.rule(data["id"])
        self.assertEqual((r["kind"], r["mode"], r["source"]), ("outage", "flap", "mcp"))
        # The API stays reachable during an outage (S1), so the MCP server keeps working.
        self.ok("get_status")

    def test_05b_large_packets(self):
        text, data = self.ok("start_outage", {"mode": "large_packets", "max_bytes": 1200, "devices": [CLIENT_A],
                                              "duration_s": 30})
        self.assertIn("packets over 1200 bytes dropped", text)
        r = self.rule(data["id"])
        self.assertEqual((r["kind"], r["mode"], r["params"]["max_bytes"]), ("outage", "large_packets", 1200))

    def test_06_block_host(self):
        text, data = self.ok("block_host", {"dest": "10.0.0.11", "port": 80, "proto": "tcp", "mode": "refuse",
                                            "devices": [CLIENT_A], "duration_s": 30})
        self.assertTrue(text.startswith("Blocked 10.0.0.11:80/tcp (refuse) for 192.168.8.10 for 30 s."), text)
        r = self.rule(data["id"])
        self.assertEqual((r["kind"], r["mode"], r["source"]), ("block", "refuse", "mcp"))

    def test_06b_block_host_on_and_off(self):
        text, data = self.ok("block_host", {"dest": "10.0.0.11", "mode": "refuse", "down_s": 3, "up_s": 4,
                                            "duration_s": 30})
        self.assertIn("on and off: 3 s blocked, 4 s reachable", text)
        r = self.rule(data["id"])
        self.assertEqual((r["params"]["down_s"], r["params"]["up_s"], r["phase"]), (3, 4, "down"))

    def test_06c_recent_lookups(self):
        api("DELETE", "/lookups")
        name = f"mcp{int(time.time() * 1000) % 10**9}.netsim.lab"
        deadline = time.time() + 10
        while True:
            dx("client-a", f"dig +time=2 +tries=1 @192.168.8.1 {name}")
            text, data = self.ok("recent_lookups", {"device": self.mac} if self.mac else {})
            if name in text or time.time() > deadline:
                break
            time.sleep(1)
        self.assertIn(name, text)
        self.assertTrue(data["enabled"], data)

    def test_07_bad_input_passthrough(self):
        err, text, data = self.call("apply_preset", {"preset": "no_such_preset", "duration_s": 10})
        self.assertTrue(err)
        self.assertIn("400 unknown_preset", text)
        code, st = api("GET", "/status")
        self.assertEqual(st["rules"], [])

    def test_08_name_device(self):
        if not self.mac:
            self.skipTest("client-a's MAC is not in GET /devices")
        text, data = self.ok("name_device", {"mac": self.mac, "name": "mcp test"})
        self.assertEqual(data["name"], "mcp test")
        code, devs = api("GET", "/devices")
        self.assertEqual(next(d for d in devs["devices"] if d["ip"] == CLIENT_A)["name"], "mcp test")

    def test_09_reset_network(self):
        self.ok("apply_preset", {"preset": "3g", "devices": [CLIENT_A], "duration_s": 60})
        text, data = self.ok("reset_network")
        self.assertTrue(text.startswith("Network reset"), text)
        code, st = api("GET", "/status")
        self.assertEqual((st["active"], st["rules"]), (False, []))

    def test_10_event_log_shows_mcp(self):
        self.ok("set_conditions", {"latency_ms": 20, "devices": [CLIENT_A], "duration_s": 10, "label": "mcp log check"})
        self.ok("reset_network")
        text, data = self.ok("get_event_log", {"since": self.t0})
        mine = [e for e in data["events"] if e.get("source") == "mcp"]
        actions = {e["action"] for e in mine}
        self.assertIn("conditions.apply", actions)
        self.assertIn("reset", actions)
        self.assertTrue(any(e.get("label") == "mcp log check" for e in mine))
        self.assertIn(" mcp conditions.apply ", text)

    def test_11_pending_tools(self):
        """Work, or say 'not available on this router yet'; never a contract error."""
        err, _, data = self.pending_ok("list_scenarios", {})
        names = []
        if not err and isinstance(data, dict):
            sc = data.get("scenarios")
            names = [x.get("name") for x in sc] if isinstance(sc, list) else list(sc or {})
        # Run one (a built-in if there is one) and stop it at once; stopping resets the network.
        self.pending_ok("run_scenario", {"name": names[0] if names else "flaky_evening"})
        self.pending_ok("stop_scenario", {})
        self.pending_ok("get_dhcp", {})
        self.pending_ok("break_dns", {"mode": "nxdomain", "domains": ["nothing.netsim.lab"], "devices": [CLIENT_A],
                                      "duration_s": 10})
        self.pending_ok("kick_wifi_client", {"mac": self.mac or "02:00:00:00:00:01", "duration_s": 10})
        self.pending_ok("switch_uplink", {"action": "select", "uplink": "auto", "duration_s": 10})
        if self.mac:
            self.pending_ok("rotate_ips", {"devices": [self.mac], "duration_s": 10, "label": "mcp round trip"})
        if self.mac:
            err, _, _ = self.pending_ok("reserve_ip", {"mac": self.mac, "ip": CLIENT_A, "name": "mcp test"})
            if not err:
                self.pending_ok("remove_reservation", {"mac": self.mac})

    def test_12_config_tools_round_trip(self):
        text, _ = self.ok("get_overview")
        self.assertIn("WORKED EXAMPLES", text)
        # Presets: save, apply, delete.
        self.ok("save_preset", {"name": "mcp_test", "latency_ms": 40, "loss_pct": 1, "description": "from MCP"})
        _, data = self.ok("apply_preset", {"preset": "mcp_test", "devices": [CLIENT_A], "duration_s": 20})
        self.assertEqual(self.rule(data["id"])["preset"], "mcp_test")
        self.ok("reset_network")
        self.ok("delete_preset", {"name": "mcp_test"})
        self.assertNotIn("mcp_test", api("GET", "/presets")[1]["presets"])
        # Scenarios: save, show, run with a param and target, stop, delete.
        self.ok("save_scenario", {"name": "mcp_sc", "description": "from MCP", "params": {"dest": {"example": "10.0.0.11"}},
                                  "steps": [{"action": "block", "body": {"dest": "${dest}", "mode": "refuse"}, "hold_s": 20},
                                            {"action": "wait", "hold_s": 2, "optional": True}]})
        text, _ = self.ok("get_scenario", {"name": "mcp_sc"})
        self.assertIn("1. block", text)
        text, data = self.ok("run_scenario", {"name": "mcp_sc", "params": {"dest": "10.0.0.11"}, "devices": [CLIENT_A],
                                              "label": "mcp scenario"})
        self.assertTrue(text.startswith("Started scenario mcp_sc: step 1 of 2"), text)
        r = api("GET", "/rules")[1]["rules"][0]
        self.assertEqual((r["kind"], r["target"]["devices"], r["label"]), ("block", [CLIENT_A], "mcp scenario"))
        self.ok("stop_scenario")
        self.ok("delete_scenario", {"name": "mcp_sc"})
        # Device names: set and forget.
        if self.mac:
            self.ok("name_device", {"mac": self.mac, "name": "mcp name"})
            self.ok("forget_device_name", {"mac": self.mac})
        # Lookups.
        text, _ = self.ok("clear_lookups")
        self.assertIn("cleared", text)
        # Router-wide tools: the rig has no Wi-Fi or modem, and the MCP server here is not a LAN device, so these
        # may be refused (4xx) but never with a body the router rejects.
        self.ok("turn_on_router")
        for name, args in [("get_wifi", {}), ("get_uplink", {}), ("restart_wifi", {}),
                           ("set_wifi_txpower", {"dbm": 10, "duration_s": 10}),
                           ("modem_action", {"action": "modem_mode", "mode": "3g", "duration_s": 10}),
                           ("restore_uplink", {"uplink": "all"}),
                           ("turn_off_router", {"duration_s": 5, "boot_s": 0})]:
            with self.subTest(tool=name):
                self.pending_ok(name, args)
        self.ok("reset_network")


if __name__ == "__main__":
    unittest.main()

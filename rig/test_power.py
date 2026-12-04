#!/usr/bin/env python3
"""netsim "Turn off" (F35, simulated router power-off): POST /power.

PowerUnit     the hardware layer (switch ports, Wi-Fi, state file, bridge table text) with swconfig output recorded
              read-only on the TL-MR6400 v7 (rig/fixtures/power/). Runs rig/test_power_unit.uc in a throwaway
              netsim-router container; needs Docker, not the rig.
PowerRig      on the Docker rig, nothing mocked. The rig has a plain Linux bridge and no switch chip or Wi-Fi, so
              it checks the bridge part: internet dropped, LAN devices that meet in the router's bridge can't
              reach each other, the router answers nothing (DHCP, DNS, ping, ARP), the requester keeps the API (S1)
              and nothing else, deadline and boot sequence (S3), reset < 2 s (S6), watchdog cleanup (S4).
              client-a/-b reach each other through Docker's own bridge, not the router (like two ports of a
              hardware switch), so for device <-> device this test adds pc1 and pc2, two containers whose only
              link is a veth into the router's br-lan (the rig equivalent of Wi-Fi clients on the router's bridge).
PowerHardware the real router, only with NETSIM_URL, NETSIM_TOKEN and NETSIM_HW_POWER=1 (it cuts every other LAN
              port and Wi-Fi for 20 s). See docs/INSTALL.md ("Turn off on the real router").

Run: rig/lock.sh bash -c 'rig/rig.sh up && python3 rig/test_power.py -v; rc=$?; rig/rig.sh down; exit $rc'
"""
import json
import os
import re
import subprocess
import sys
import time
import unittest
import urllib.error
import urllib.request

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import test_acceptance as ta  # noqa: E402
from test_acceptance import ENV, api, dx, A, B, X  # noqa: E402
from test_panel import require_rig  # noqa: E402

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
ROUTER = "192.168.8.1"
PCS = {"pc1": "192.168.8.21", "pc2": "192.168.8.22"}


def docker(*args, check=True, timeout=120):
    p = subprocess.run(["docker", *args], capture_output=True, text=True, timeout=timeout, env=ENV)
    if check and p.returncode != 0:
        raise AssertionError(f"docker {' '.join(args)}: {p.stdout}{p.stderr}")
    return p.stdout.strip()


# ---- probes (all from inside rig containers) --------------------------------------------------------

def pings(node, dst, count=3):
    code, _ = dx(node, f"ping -n -c {count} -i 0.2 -W 1 {dst}", timeout=30)
    return code == 0


def dns_ok(node):
    _, out = dx(node, f"dig +time=1 +tries=1 @{ROUTER} x.netsim.lab", timeout=20)
    return "status: NOERROR" in out


def arp_reply(node, ip=ROUTER):
    code, _ = dx(node, f"arping -c 2 -w 3 -I eth0 {ip}", timeout=20)
    return code == 0


def dhcp_ok():
    """A one-shot DHCP exchange from client-c (its own udhcpc daemon keeps running)."""
    code, _ = dx("client-c", "udhcpc -i eth0 -n -q -t 3 -T 1 -s /bin/true", timeout=30)
    return code == 0


def api_ok(node="client-a"):
    code, _ = api("GET", "/status", node=node, timeout=5)
    return code == 200


def bridge_table():
    code, out = dx("router", "nft list table bridge netsim 2>&1")
    return out if code == 0 else None


def forward_drops():
    """Packets dropped by the forward chain of `bridge netsim` (frames between devices in the router's bridge)."""
    _, out = dx("router", "nft list chain bridge netsim forward 2>/dev/null")
    m = re.search(r"counter packets (\d+)", out)
    return int(m.group(1)) if m else 0


def status():
    code, data = api("GET", "/status")
    assert code == 200, data
    return data


def power_rule():
    for r in status()["rules"]:
        if r["kind"] == "power":
            return r
    return None


def wait_until(fn, timeout, step=0.25):
    t = time.time()
    while time.time() - t < timeout:
        v = fn()
        if v:
            return v
        time.sleep(step)
    return fn()


def mac_of(node):
    _, out = dx(node, "cat /sys/class/net/eth0/address")
    return out.strip().lower()


# ---- pc1/pc2: devices that meet in the router's bridge ------------------------------------------------

def add_bridge_clients():
    router_pid = docker("inspect", "-f", "{{.State.Pid}}", "netsim-router")
    for name, ip in PCS.items():
        docker("rm", "-f", f"netsim-{name}", check=False)
        docker("run", "-d", "--name", f"netsim-{name}", "--hostname", name, "--cap-add", "NET_ADMIN",
               "--network", "none", "netsim-node")
        pid = docker("inspect", "-f", "{{.State.Pid}}", f"netsim-{name}")
        # A privileged helper in the host's PID namespace links the two network namespaces with a veth pair.
        # The router's busybox `ip` can't attach to a bridge, so the helper's iproute2 does it.
        docker("run", "--rm", "--privileged", "--pid=host", "--net=host", "netsim-node", "sh", "-c",
               f"nsenter -t {router_pid} -n ip link add ns{name} type veth peer name {name}in && "
               f"nsenter -t {router_pid} -n ip link set {name}in netns {pid} && "
               f"nsenter -t {router_pid} -n ip link set ns{name} master br-lan up")
        dx(name, f"ip link set {name}in name eth0 && ip link set eth0 up && ip addr add {ip}/24 dev eth0 && "
                 f"ip route add default via {ROUTER} && echo 'nameserver {ROUTER}' > /etc/resolv.conf")
    # A new bridge port takes a moment to forward (and the router to learn the MACs).
    if not wait_until(lambda: pings("pc1", PCS["pc2"], 1) and pings("pc1", ROUTER, 1), 40, 1):
        raise AssertionError("pc1/pc2 could not reach each other through the router's bridge")


def remove_bridge_clients():
    for name in PCS:
        docker("rm", "-f", f"netsim-{name}", check=False)   # the router end of the veth goes with it


# ---- unit tests (recorded hardware output) --------------------------------------------------------------

class PowerUnit(unittest.TestCase):
    def test_hardware_layer_with_recorded_output(self):
        if os.environ.get("NETSIM_SKIP_LIVE"):
            self.skipTest("NETSIM_SKIP_LIVE is set")
        p = subprocess.run(["docker", "run", "--rm", "--platform", "linux/arm64", "-v", f"{ROOT}:/src:ro",
                            "--entrypoint", "/bin/sh", "netsim-router", "-c",
                            "sh /src/router/stage.sh / >/dev/null && "
                            "ucode /src/rig/test_power_unit.uc /src/rig/fixtures/power/mr6400v7.json"],
                           capture_output=True, text=True, timeout=180, env=ENV)
        out = p.stdout + p.stderr
        self.assertEqual(p.returncode, 0, out)
        self.assertRegex(out, r"\nOK \d+\n")

    def test_fixture_has_no_mac_addresses(self):
        with open(os.path.join(HERE, "fixtures", "power", "mr6400v7.json")) as f:
            self.assertIsNone(re.search(r"([0-9a-fA-F]{2}:){5}[0-9a-fA-F]{2}", f.read()))


# ---- rig ---------------------------------------------------------------------------------------------------

class PowerRig(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        require_rig(cls)
        api("POST", "/reset")
        add_bridge_clients()
        cls.a_mac = mac_of("client-a")

    @classmethod
    def tearDownClass(cls):
        api("POST", "/reset")
        remove_bridge_clients()

    def setUp(self):
        code, _ = api("POST", "/reset")
        self.assertEqual(code, 200)
        self.assertIsNone(bridge_table(), "bridge table left after reset")

    def tearDown(self):
        api("POST", "/reset")

    def off(self, expect=200, **body):
        code, data = api("POST", "/power", {"state": "off", **body})
        self.assertEqual(code, expect, data)
        return data

    def assert_normal(self, what):
        self.assertTrue(pings("client-b", X), f"{what}: client-b has no internet")
        self.assertTrue(pings("client-b", ROUTER), f"{what}: router does not answer ping")
        self.assertTrue(dns_ok("client-b"), f"{what}: router DNS does not answer")
        # pc1 <-> pc2 through the router's bridge is intermittent in the rig even with no netsim state at all
        # (seen 4 Dec 2026 with `nft list tables` showing only fw4): retry for up to 15 s.
        self.assertTrue(wait_until(lambda: pings("pc1", PCS["pc2"], 2), 15, 1), f"{what}: pc1 can't reach pc2")
        self.assertTrue(pings("client-a", X), f"{what}: client-a has no internet")

    def test_00_baseline(self):
        self.assert_normal("before")
        self.assertTrue(arp_reply("client-b"))
        self.assertTrue(dhcp_ok())

    def test_01_validation(self):
        for body, field in [({}, "state"), ({"state": "sideways"}, "state"), ({"state": "off", "power": 1}, "power"),
                            ({"state": "off", "boot_s": "x"}, "boot_s"), ({"state": "off", "hold": "yes"}, "hold"),
                            ({"state": "on", "duration_s": 5}, "duration_s")]:
            code, data = api("POST", "/power", body)
            self.assertEqual(code, 400, (body, data))
            self.assertEqual(data["error"]["field"], field, data)
        code, data = api("GET", "/power")
        self.assertEqual(code, 405, data)
        code, data = api("POST", "/power", {"state": "on"})
        self.assertEqual((code, data["removed"]), (200, None), data)
        self.assertIsNone(bridge_table())

    def test_02_requester_must_be_a_lan_device(self):
        # The controller gets the client address from uhttpd. A caller that isn't a LAN device in ARP (here the
        # router's own address, or none) is refused: nobody could turn the router back on.
        for client in (ROUTER, "", "10.0.0.10"):
            body = json.dumps({"method": "POST", "path": "/power", "body": {"state": "off", "duration_s": 5}, "client": client})
            _, out = dx("router", f"ubus call netsim api '{body}'")
            res = json.loads(out)
            self.assertEqual(res["status"], 409, out)
            self.assertEqual(res["body"]["error"]["code"], "requester_unknown", out)
        self.assertIsNone(power_rule())
        self.assertIsNone(bridge_table())

    def test_03_off_cuts_everything(self):
        d = self.off(duration_s=120, boot_s=0, label="power test")
        r = power_rule()
        self.assertEqual((r["id"], r["phase"], r["mode"]), (d["id"], "off", "off"))
        self.assertEqual(r["params"]["requester"], {"ip": A, "mac": self.a_mac, "connection": "wired"})
        self.assertIsNone(r["params"]["switch"])          # the rig has no switch chip
        self.assertIn("no switch chip", d.get("warning", ""))
        self.assertIsNotNone(bridge_table())
        # Everyone else: no internet, no router, no LAN.
        self.assertFalse(pings("client-b", X), "client-b still has internet")
        self.assertFalse(pings("client-b", ROUTER), "router answers ping")
        self.assertFalse(dns_ok("client-b"), "router answers DNS")
        self.assertFalse(arp_reply("client-b"), "router answers ARP")
        self.assertFalse(dhcp_ok(), "router answers DHCP")
        before = forward_drops()
        self.assertFalse(pings("pc1", PCS["pc2"], 5), "pc1 reaches pc2 through the router's bridge")
        self.assertFalse(pings("pc2", PCS["pc1"], 5), "pc2 reaches pc1 through the router's bridge")
        # Evidence that netsim's bridge table is what stops them (not the rig's own flakiness).
        self.assertGreaterEqual(forward_drops() - before, 5, "bridge netsim forward chain dropped nothing")
        self.assertFalse(pings("pc1", ROUTER), "router answers pc1")
        # The requester: the API (S1) and nothing else.
        self.assertTrue(api_ok(), "S1: the requester lost the API")
        self.assertFalse(pings("client-a", X), "the requester still has internet")
        self.assertFalse(pings("client-a", ROUTER), "the router answers the requester's ping")
        self.assertFalse(dns_ok("client-a"), "the router answers the requester's DNS")
        # ARP path: with a cold neighbour cache the requester can still find the router (S1).
        dx("client-a", "ip neigh flush dev eth0")
        self.assertTrue(api_ok(), "S1: API lost after the requester's ARP cache was flushed")
        # Another device's API requests get nowhere (the router is off for it).
        code, _ = api("GET", "/status", node="client-b", timeout=3)
        self.assertEqual(code, 0, "the router answered client-b's API request")
        # Turn on: everything back at once, within 2 s.
        t = time.time()
        code, data = api("POST", "/power", {"state": "on"})
        self.assertLess(time.time() - t, 2.0)
        self.assertEqual((code, data["removed"]), (200, d["id"]), data)
        self.assertIsNone(bridge_table())
        self.assert_normal("after turning on")
        self.assertTrue(dhcp_ok())

    def test_04_one_at_a_time(self):
        self.off(duration_s=60, boot_s=0)
        code, data = api("POST", "/power", {"state": "off", "duration_s": 60})
        self.assertEqual(code, 409, data)
        self.assertEqual(data["error"]["code"], "already_off")

    def test_05_deadline(self):
        d = self.off(duration_s=4, boot_s=0)
        t0 = time.time()
        self.assertIsNotNone(d["expires_at"])
        self.assertFalse(pings("client-b", X, 1))
        gone = wait_until(lambda: bridge_table() is None, 10, 0.2)
        self.assertTrue(gone)
        elapsed = time.time() - t0
        self.assertGreater(elapsed, 3.0)
        self.assertLess(elapsed, 6.0, "S3: not removed within 2 s of the deadline")
        self.assertIsNone(power_rule())
        self.assert_normal("after the deadline")

    def test_06_boot_sequence(self):
        self.off(duration_s=3, boot_s=10)
        r = power_rule()
        self.assertEqual(r["phase"], "off")
        self.assertEqual(r["params"]["boot_s"], 10)
        # boot_lan: the LAN is back, the router is still silent, no internet.
        self.assertTrue(wait_until(lambda: (power_rule() or {}).get("phase") == "boot_lan", 6))
        self.assertTrue(pings("pc1", PCS["pc2"], 2), "boot_lan: LAN devices still separated")
        self.assertFalse(pings("client-b", ROUTER, 2), "boot_lan: router already answers")
        self.assertFalse(pings("client-b", X, 1), "boot_lan: internet already back")
        self.assertTrue(api_ok(), "S1 during boot")
        # boot_services: the router answers (ping, DNS, DHCP, ARP), still no internet.
        self.assertTrue(wait_until(lambda: (power_rule() or {}).get("phase") == "boot_services", 8))
        self.assertTrue(pings("client-b", ROUTER, 2), "boot_services: router silent")
        self.assertTrue(dns_ok("client-b"), "boot_services: no DNS")
        self.assertTrue(arp_reply("client-b"), "boot_services: no ARP")
        self.assertTrue(dhcp_ok(), "boot_services: no DHCP")
        self.assertFalse(pings("client-b", X, 1), "boot_services: internet already back")
        # Then everything.
        self.assertTrue(wait_until(lambda: power_rule() is None and bridge_table() is None, 8))
        self.assert_normal("after the boot")

    def test_07_reset_while_off(self):
        self.off(hold=True)
        self.assertIsNone(power_rule()["expires_at"])
        t = time.time()
        code, _ = api("POST", "/reset")
        self.assertEqual(code, 200)
        self.assertLess(time.time() - t, 2.0, "S6: reset took 2 s or more")
        self.assertIsNone(bridge_table())
        self.assert_normal("after reset")

    def test_08_delete_and_patch(self):
        d = self.off(duration_s=120, boot_s=0)
        code, data = api("PATCH", f"/rules/{d['id']}", {"duration_s": 3})
        self.assertEqual(code, 200, data)
        self.assertTrue(wait_until(lambda: bridge_table() is None, 8), "PATCH: not back on after the new deadline")
        d = self.off(duration_s=120, boot_s=5)
        code, data = api("DELETE", f"/rules/{d['id']}")
        self.assertEqual(code, 200, data)
        self.assertIsNone(bridge_table())
        self.assert_normal("after DELETE")

    def test_09_watchdog(self):
        self.off(duration_s=300, boot_s=0)
        self.assertIsNotNone(bridge_table())
        dx("router", "kill -STOP $(pgrep -f /usr/sbin/netsimd)")
        try:
            self.assertTrue(wait_until(lambda: bridge_table() is None, 25, 1), "S4: watchdog left the bridge table")
            _, out = dx("router", "ls /tmp/netsim/power.state 2>&1")
            self.assertIn("No such file", out)
            self.assertTrue(pings("client-b", X), "S4: network not clean after the watchdog")
        finally:
            dx("router", "kill -CONT $(pgrep -f /usr/sbin/netsimd) 2>/dev/null")
        self.assertTrue(wait_until(lambda: api_ok(), 30, 1), "controller did not come back")
        self.assertIsNone(power_rule())

    def test_10_scenario_step_acts_as_the_starter(self):
        # A power step turns the router off as if the client that started the run had asked: that client keeps
        # its API (S1), everyone else gets nothing. A run-time target is not added to the step.
        code, d = api("PUT", "/scenarios/t_power", {"steps": [
            {"action": "power", "body": {"state": "off", "boot_s": 0}, "hold_s": 6, "note": "power cut"},
            {"action": "wait", "hold_s": 2}]})
        self.assertEqual(code, 200, d)
        self.addCleanup(api, "DELETE", "/scenarios/t_power")
        code, d = api("POST", "/scenarios/t_power/run", {"target": {"devices": [B]}})
        self.assertEqual(code, 200, d)
        r = power_rule()
        self.assertIsNotNone(r, d)
        self.assertEqual(r["params"]["requester"]["ip"], A)
        self.assertNotEqual(r["target"].get("devices"), [B], "the run-time target was added to the power step")
        self.assertTrue(api_ok(), "S1: the client that started the run lost the API")
        self.assertFalse(pings("client-b", X), "client-b still has internet")
        self.assertFalse(pings("client-b", ROUTER), "router answers client-b")
        # The step ends: power comes back (boot_s 0), then the scenario finishes.
        self.assertTrue(wait_until(lambda: bridge_table() is None, 10, 0.5), "not back on after the step")
        self.assertTrue(wait_until(lambda: status()["scenario"] is None, 10, 0.5))
        self.assert_normal("after the power step")


# ---- the real router -----------------------------------------------------------------------------------------

class PowerHardware(unittest.TestCase):
    """Run from the computer on the router's LAN (the requester): NETSIM_URL=http://192.168.1.1:8080
    NETSIM_TOKEN=... NETSIM_HW_POWER=1 python3 rig/test_power.py -v PowerHardware
    Before: netsim.main.admin_port set to this computer's switch port, or this computer the only wired device.
    Watch a second device on another LAN port: its link LED goes off for the off part (20 s), then comes back."""

    @classmethod
    def setUpClass(cls):
        if not (os.environ.get("NETSIM_URL") and os.environ.get("NETSIM_TOKEN") and os.environ.get("NETSIM_HW_POWER") == "1"):
            raise unittest.SkipTest("hardware test: set NETSIM_URL, NETSIM_TOKEN and NETSIM_HW_POWER=1")
        cls.url = os.environ["NETSIM_URL"].rstrip("/") + "/api/v1"
        cls.host = re.sub(r"^https?://([^:/]+).*$", r"\1", os.environ["NETSIM_URL"])

    def call(self, method, path, body=None, timeout=5):
        req = urllib.request.Request(self.url + path, method=method,
                                     data=json.dumps(body).encode() if body is not None else None,
                                     headers={"Authorization": "Bearer " + os.environ["NETSIM_TOKEN"],
                                              "Content-Type": "application/json"})
        try:
            with urllib.request.urlopen(req, timeout=timeout) as r:
                return r.status, json.loads(r.read())
        except urllib.error.HTTPError as e:
            return e.code, json.loads(e.read() or b"{}")

    def ping(self, host):
        return subprocess.run(["ping", "-c", "2", "-W", "1000" if sys.platform == "darwin" else "1", host],
                              capture_output=True).returncode == 0

    def tearDown(self):
        self.call("POST", "/reset")

    def test_off_on_hardware(self):
        code, st = self.call("GET", "/status")
        self.assertEqual(code, 200, st)
        feat = st["features"]["power"]
        self.assertTrue(feat["bridge_filter"], "kmod-nft-bridge missing: rebuild the firmware (image/build.sh)")
        self.assertIsNotNone(feat["switch"], "no switch found")
        code, d = self.call("POST", "/power", {"state": "off", "duration_s": 20, "boot_s": 10, "label": "hardware test"})
        self.assertEqual(code, 200, d)
        t0 = time.time()
        r = [x for x in d["state"]["rules"] if x["kind"] == "power"][0]
        p = r["params"]
        print(f"\n  requester {p['requester']['connection']}, kept port {p['kept_port']}, cut ports {p['cut_ports']}, Wi-Fi {p['wifi']}")
        self.assertNotIn(p["kept_port"], p["cut_ports"])
        self.assertTrue(set(p["cut_ports"]) <= set(feat["switch"]["lan_ports"]))
        time.sleep(1)
        self.assertEqual(self.call("GET", "/status")[0], 200, "S1: API lost while off")
        self.assertFalse(self.ping(self.host), "the router answers ping while off")
        applied = self.call("GET", "/status")[1]["features"]["power"]["applied"]
        self.assertEqual(sorted(applied["ports_disabled"]), sorted(p["cut_ports"]))
        self.assertTrue(applied["bridge_table"])
        while time.time() - t0 < 36:
            time.sleep(1)
        code, st = self.call("GET", "/status")
        self.assertEqual(code, 200)
        self.assertFalse([x for x in st["rules"] if x["kind"] == "power"], "S3: still off after deadline + boot")
        self.assertEqual(st["features"]["power"]["applied"]["ports_disabled"], [])
        self.assertTrue(self.ping(self.host), "router does not answer ping after the boot")


if __name__ == "__main__":
    unittest.main()

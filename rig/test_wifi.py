#!/usr/bin/env python3
"""netsim Wi-Fi (F18 kick, F19 txpower, F31 Wi-Fi restart): what can be tested without a radio.

The features are hardware-pending. These tests check, without Wi-Fi:
  U  the command layer and controller logic against recorded router output (rig/test_wifi_unit.uc, run with the
     real ucode in the netsim-router image; no rig needed);
  W  the watchdog's Wi-Fi undo (netsim-watchdog clear) with stand-in `ubus` and `iw` that record their arguments
     (netsim-router image; no rig needed);
  L  on the live rig (skipped if it isn't up): validation, the 409 answers when no access point is up, nothing
     changed by a refused request, and S4/S6 clearing of Wi-Fi markers a dead controller left behind.
What the radio does (clients really drop, power really changes) is rig/test_wifi_hw.py, on the router.

Run: rig/lock.sh bash -c 'rig/rig.sh up && python3 rig/test_wifi.py -v; rc=$?; rig/rig.sh down; exit $rc'
Environment: NETSIM_SKIP_LIVE=1 skips the live part; NETSIM_REQUIRE_RIG=1 makes a missing rig a failure.
"""
import os
import re
import subprocess
import sys
import time
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from test_acceptance import ENV, api, dx  # noqa: E402
from test_panel import require_rig  # noqa: E402

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
IMAGE = "netsim-router"
MAC = "02:00:5e:10:00:01"


def in_image(script, timeout=60):
    """Run a shell script in a throwaway netsim-router container with the repo mounted read-only at /src."""
    p = subprocess.run(["docker", "run", "--rm", "--entrypoint", "sh", "-v", f"{ROOT}:/src:ro", IMAGE, "-c", script],
                       capture_output=True, text=True, timeout=timeout, env=ENV)
    out = "\n".join(l for l in (p.stdout + p.stderr).splitlines() if "requested image's platform" not in l)
    return p.returncode, out


def have_image():
    try:
        return subprocess.run(["docker", "image", "inspect", IMAGE], capture_output=True, env=ENV, timeout=30).returncode == 0
    except (OSError, subprocess.TimeoutExpired):
        return False


class U_UnitRecorded(unittest.TestCase):
    def test_wifi_modules_against_recorded_output(self):
        if not have_image():
            self.skipTest(f"docker image {IMAGE} not built (rig/rig.sh up builds it)")
        rc, out = in_image(
            'mkdir -p /tmp/m/netsim && cp /src/router/engine/wifi.uc /tmp/m/netsim/wifi_hw.uc && '
            'cp /src/router/controller/wifi.uc /src/router/controller/validate.uc /tmp/m/netsim/ && '
            'FIX=/src/rig/fixtures/wifi ucode -L "/tmp/m/*.uc" -L "/usr/lib/ucode/*.so" /src/rig/test_wifi_unit.uc')
        if os.environ.get("VERBOSE") or rc:
            print(out)
        self.assertEqual(rc, 0, out)
        self.assertRegex(out, r"\d+ passed, 0 failed")


class W_Watchdog(unittest.TestCase):
    def test_watchdog_undoes_wifi_markers(self):
        if not have_image():
            self.skipTest(f"docker image {IMAGE} not built")
        # Stand-ins for ubus and iw record their arguments; tc/nft/conntrack fail harmlessly (no privileges).
        script = r'''
set -e
mkdir -p /tmp/bin /tmp/netsim/wifi
for c in ubus iw; do printf '#!/bin/sh\necho "%s $*" >> /tmp/calls\n' $c > /tmp/bin/$c; chmod +x /tmp/bin/$c; done
printf 'hostapd.phy0-ap0 02:00:5e:10:00:01\nhostapd.x;reboot 02:00:5e:10:00:01\nhostapd.phy0-ap0 02:00:5e:10:00:0g\n' > /tmp/netsim/wifi/bans
printf 'phy0 fixed 1700\nphy1 auto\nphy$(x) auto\nphy2 fixed 12;reboot\n' > /tmp/netsim/wifi/txpower
printf 'radio0\nradio1;reboot\n' > /tmp/netsim/wifi/down
PATH=/tmp/bin:$PATH sh /src/router/files/netsim-watchdog clear
echo "--- calls"; grep -E "^(iw|ubus .*(del_client|network.wireless))" /tmp/calls || true
echo "--- left"; ls /tmp/netsim/wifi 2>&1 || true
'''
        rc, out = in_image(script)
        self.assertEqual(rc, 0, out)
        calls = out.split("--- calls")[1].split("--- left")[0].strip().splitlines()
        self.assertEqual(calls, [
            'ubus -t 3 call hostapd.phy0-ap0 del_client {"addr":"02:00:5e:10:00:01","ban_time":0,"ban_only":true}',
            "iw phy phy0 set txpower fixed 1700",
            "iw phy phy1 set txpower auto",
            'ubus -t 5 call network.wireless up {"device":"radio0"}',
        ], out)
        self.assertIn("No such file", out.split("--- left")[1], "markers must be removed")


class L_Live(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        require_rig(cls)
        code, _ = api("POST", "/reset")
        if code != 200:
            raise AssertionError(f"POST /reset answered {code}")

    @classmethod
    def tearDownClass(cls):
        api("POST", "/reset")

    def no_rules(self):
        code, data = api("GET", "/rules")
        self.assertEqual(code, 200)
        self.assertEqual(data["rules"], [])

    def test_status_reports_hardware_pending(self):
        code, data = api("GET", "/status")
        self.assertEqual(code, 200, data)
        w = data["wifi"]
        self.assertEqual(w["status"], "hardware-pending")
        self.assertIs(w["available"], False)
        self.assertIsInstance(w["radios"], list)
        code, data = api("GET", "/wifi")
        self.assertEqual(code, 200, data)
        self.assertEqual(data["clients"], [])
        self.assertEqual(data["bans"], [])

    def test_409_without_an_access_point(self):
        t0 = time.time()
        for path, body in [("/wifi/kick", {"mac": MAC}),
                           ("/wifi/kick", {"mac": "all"}),
                           ("/wifi/kick", {"mac": MAC, "repeat_every_s": 10, "duration_s": 30, "label": "x"}),
                           ("/wifi/txpower", {"dbm": 5, "duration_s": 30}),
                           ("/wifi/txpower", {"dbm": 5, "radio": "radio0", "hold": True}),
                           ("/wifi/restart", {}),
                           ("/wifi/restart", None)]:
            with self.subTest(path=path, body=body):
                code, data = api("POST", path, body)
                self.assertEqual(code, 409, data)
                self.assertEqual(data["error"]["code"], "wifi_unavailable")
                self.assertIn("Wi-Fi", data["error"]["message"])
        self.no_rules()
        code, data = api("GET", "/log?since=" + time.strftime("%Y-%m-%dT%H:%M:%S.000Z", time.gmtime(t0 - 2)))
        self.assertEqual([e for e in data["events"] if e["action"].startswith("wifi.") and e["source"] != "controller"], [], "a refused request logs no Wi-Fi action")

    def test_validation_before_hardware(self):
        cases = [("/wifi/kick", {}, "missing_field"),
                 ("/wifi/kick", {"mac": "aa:bb"}, "invalid_value"),
                 ("/wifi/kick", {"mac": "aa:bb:cc:dd:ee:ff; reboot"}, "invalid_value"),
                 ("/wifi/kick", {"mac": MAC, "evil": 1}, "unknown_field"),
                 ("/wifi/kick", {"mac": MAC, "repeat_every_s": "5"}, "invalid_type"),
                 ("/wifi/kick", {"mac": MAC, "duration_s": "x"}, "invalid_type"),
                 ("/wifi/txpower", {}, "missing_field"),
                 ("/wifi/txpower", {"dbm": "low"}, "invalid_type"),
                 ("/wifi/txpower", {"dbm": 5, "radio": "radio0$(reboot)"}, "invalid_value"),
                 ("/wifi/txpower", {"dbm": 5, "hold": "yes"}, "invalid_type"),
                 ("/wifi/kick", {"mac": "all", "repeat_every_s": 10, "duration_s": 30}, "invalid_value"),
                 ("/wifi/kick", {"mac": "ALL"}, "invalid_value"),
                 ("/wifi/restart", {"radio": 5}, "invalid_value"),
                 ("/wifi/restart", {"now": True}, "unknown_field")]
        for path, body, want in cases:
            with self.subTest(path=path, body=body):
                code, data = api("POST", path, body)
                self.assertEqual(code, 400, data)
                self.assertEqual(data["error"]["code"], want, data)
        self.assertEqual(api("GET", "/wifi/kick")[0], 405)
        self.assertEqual(api("POST", "/wifi/nope", {})[0], 404)
        self.assertEqual(api("POST", "/wifi/kick", {"mac": MAC}, auth=False)[0], 401)
        self.no_rules()

    def plant_markers(self):
        rc, out = dx("router", "mkdir -p /tmp/netsim/wifi && printf 'phy7 auto\\n' > /tmp/netsim/wifi/txpower && "
                               "printf 'radio7\\n' > /tmp/netsim/wifi/down && "
                               "printf 'hostapd.phy7-ap0 02:00:5e:10:00:01\\n' > /tmp/netsim/wifi/bans")
        self.assertEqual(rc, 0, out)

    def markers(self):
        _, out = dx("router", "ls /tmp/netsim/wifi 2>/dev/null")
        return out.split()

    def test_reset_clears_wifi_markers_fast(self):
        # S6: reset undoes Wi-Fi state (here: what a previous controller left), always succeeds, < 2 s.
        self.plant_markers()
        t = time.time()
        code, data = api("POST", "/reset")
        dt = time.time() - t
        self.assertEqual(code, 200, data)
        self.assertLess(dt, 2.0)
        self.assertEqual(self.markers(), [])
        self.assertEqual(api("POST", "/reset")[0], 200, "reset is idempotent")

    def test_controller_restart_clears_wifi_markers(self):
        # S4: a controller that starts finds and undoes the markers of the one that died.
        self.plant_markers()
        dx("router", "kill -9 $(pgrep -f /usr/sbin/netsimd)")
        deadline = time.time() + 20
        while time.time() < deadline:
            if api("GET", "/health")[0] == 200 and not self.markers():
                break
            time.sleep(0.5)
        self.assertEqual(self.markers(), [])
        self.assertEqual(api("GET", "/health")[0], 200)

    def test_stopping_netsim_clears_wifi_markers(self):
        # Service stop (and the watchdog, which runs the same clear) undo the markers without the controller.
        self.plant_markers()
        dx("router", "/etc/init.d/netsim stop")
        try:
            self.assertEqual(self.markers(), [])
        finally:
            dx("router", "/etc/init.d/netsim start")
            deadline = time.time() + 20
            while time.time() < deadline and api("GET", "/health")[0] != 200:
                time.sleep(0.5)



class L2_GuardWithStandIn(unittest.TestCase):
    """S1 guard end to end on the rig. The rig has no radio, so rig/fake_wifi_ubus.uc publishes stand-in
    network.wireless and hostapd.phy0-ap0 ubus objects in the router (shaped like the fixtures) that list client-a
    as a Wi-Fi client and only log down/up/del_client. client-b (not listed) is the wired requester."""

    @classmethod
    def setUpClass(cls):
        require_rig(cls)
        api("POST", "/reset")
        _, mac = dx("client-a", "cat /sys/class/net/eth0/address")
        cls.mac_a = mac.strip().lower()
        _, mac = dx("client-b", "cat /sys/class/net/eth0/address")
        cls.mac_b = mac.strip().lower()
        # The router must know client-a's MAC from ARP, as it would for any device that talks to it.
        dx("client-a", "ping -c 1 -W 1 192.168.8.1")
        dx("client-b", "ping -c 1 -W 1 192.168.8.1")
        # Not `docker cp`: the router's /tmp is a tmpfs mounted over the image, and docker cp writes beneath it.
        with open(os.path.join(HERE, "fake_wifi_ubus.uc"), "rb") as f:
            subprocess.run(["docker", "exec", "-i", "netsim-router", "sh", "-c", "cat > /tmp/fake_wifi_ubus.uc"],
                           stdin=f, check=True, env=ENV, capture_output=True)
        dx("router", "rm -f /tmp/fake-wifi.log")
        subprocess.run(["docker", "exec", "-d", "netsim-router", "ucode", "/tmp/fake_wifi_ubus.uc", cls.mac_a], check=True, env=ENV)
        deadline = time.time() + 10
        while time.time() < deadline and "ready" not in dx("router", "cat /tmp/fake-wifi.log 2>/dev/null")[1]:
            time.sleep(0.3)
        if "ready" not in dx("router", "cat /tmp/fake-wifi.log 2>/dev/null")[1]:
            raise AssertionError("stand-in ubus objects did not start: " + dx("router", "ucode -c /tmp/fake_wifi_ubus.uc 2>&1 | head -5")[1])

    @classmethod
    def tearDownClass(cls):
        dx("router", "for p in $(pgrep -f fake_wifi_ubus.uc); do kill $p; done; "
                     "for i in 1 2 3 4 5 6 7 8 9 10; do ubus list network.wireless >/dev/null 2>&1 || break; sleep 0.3; done")
        rc, _ = dx("router", "ubus list network.wireless")
        assert rc != 0, "stand-in ubus objects still published"
        api("POST", "/reset")

    def fake_log(self):
        return dx("router", "cat /tmp/fake-wifi.log 2>/dev/null")[1]

    def test_stand_in_is_up(self):
        code, w = api("GET", "/wifi")
        self.assertEqual(code, 200, w)
        self.assertTrue(w["available"], w)
        self.assertEqual(w["clients"], [{"mac": self.mac_a, "aps": ["hostapd.phy0-ap0"]}])

    def test_refusals_for_a_wifi_requester(self):
        before = self.fake_log()
        for path, body in [("/wifi/kick", {"mac": self.mac_a}),
                           ("/wifi/kick", {"mac": self.mac_a.upper(), "repeat_every_s": 10, "duration_s": 30}),
                           ("/wifi/restart", {}),
                           ("/wifi/txpower", {"dbm": 5, "duration_s": 30}),
                           ("/wifi/txpower", {"dbm": 0, "hold": True})]:
            with self.subTest(path=path, body=body):
                code, data = api("POST", path, body, node="client-a")
                self.assertEqual(code, 409, data)
                self.assertEqual(data["error"]["code"], "would_cut_requester", data)
        self.assertIn("wired", api("POST", "/wifi/restart", {}, node="client-a")[1]["error"]["message"])
        self.assertEqual(self.fake_log(), before, "a refused request reached hostapd/netifd")
        self.assertEqual(api("GET", "/rules")[1]["rules"], [])

    def test_own_mac_from_cable_is_refused_too(self):
        code, data = api("POST", "/wifi/kick", {"mac": self.mac_b}, node="client-b")
        self.assertEqual((code, data["error"]["code"]), (409, "would_cut_requester"), data)

    def test_wired_requester_is_allowed(self):
        code, data = api("POST", "/wifi/kick", {"mac": self.mac_a}, node="client-b")
        self.assertEqual(code, 200, data)
        self.assertIn('"addr":"%s"' % self.mac_a, self.fake_log().replace(" ", ""))
        code, data = api("POST", "/wifi/restart", {}, node="client-b")
        self.assertEqual(code, 200, data)
        self.assertEqual(data["restarted"], ["radio0"])
        time.sleep(3)
        log = self.fake_log()
        self.assertLess(log.index("down radio0"), log.index("up radio0"), log)
        # No phy0 in the container: past the guard, txpower answers 409 wifi_unavailable, not would_cut_requester.
        code, data = api("POST", "/wifi/txpower", {"dbm": 3, "duration_s": 30}, node="client-b")
        self.assertEqual((code, data["error"]["code"]), (409, "wifi_unavailable"), data)

    def test_wifi_requester_may_do_safe_things(self):
        code, data = api("POST", "/wifi/kick", {"mac": "02:00:5e:10:00:99"}, node="client-a")
        self.assertEqual((code, data["error"]["code"]), (404, "not_associated"), data)

    def test_kick_all_skips_the_requester(self):
        # From the wired client-b: every Wi-Fi client (client-a) is kicked, once, no rule.
        code, data = api("POST", "/wifi/kick", {"mac": "all", "ban_s": 2}, node="client-b")
        self.assertEqual(code, 200, data)
        self.assertEqual((data["id"], data["kicked"], data["ban_s"]), (None, [self.mac_a], 2), data)
        self.assertEqual(data["applied"]["kicks"], 1)
        self.assertIn('"addr":"%s"' % self.mac_a, self.fake_log().replace(" ", ""))
        self.assertEqual(api("GET", "/rules")[1]["rules"], [])
        ev = [e for e in api("GET", "/log")[1]["events"] if e["action"] == "wifi.kick"][-1]
        self.assertEqual((ev["mac"], ev["kicked"]), ("all", [self.mac_a]), ev)
        # From client-a, the only Wi-Fi client: it is the requester, so nobody is kicked (S1), and it's not a 409.
        before = self.fake_log()
        code, data = api("POST", "/wifi/kick", {"mac": "all"}, node="client-a")
        self.assertEqual((code, data.get("kicked")), (200, []), data)
        self.assertEqual(self.fake_log(), before, "the requester was kicked")
        code, data = api("POST", "/wifi/kick", {"mac": "all", "repeat_every_s": 10, "duration_s": 30}, node="client-b")
        self.assertEqual((code, data["error"]["field"]), (400, "repeat_every_s"), data)

    def run_scenario(self, node, steps, body=None):
        """Save and run a scenario from `node`; wait until it ends. Returns (run answer, its scenario.step events)."""
        t0 = api("GET", "/status")[1]["time"]
        code, d = api("PUT", "/scenarios/t_wifi", {"steps": steps})
        self.assertEqual(code, 200, d)
        self.addCleanup(api, "DELETE", "/scenarios/t_wifi")
        code, run = api("POST", "/scenarios/t_wifi/run", body, node=node)
        deadline = time.time() + sum(s["hold_s"] for s in steps) + 10
        while time.time() < deadline and api("GET", "/status")[1]["scenario"] is not None:
            time.sleep(0.3)
        events = [e for e in api("GET", "/log")[1]["events"] if e["ts"] > t0]
        return (code, run), events

    def test_scenario_wifi_kick_acts_as_the_starter(self):
        steps = [{"action": "wifi_kick", "body": {"mac": "all"}, "hold_s": 1}, {"action": "wait", "hold_s": 1}]
        # Started by client-b (wired): client-a is kicked. The run-time target is not added to the step.
        (code, run), ev = self.run_scenario("client-b", steps, {"target": {"devices": ["192.168.8.11"]}})
        self.assertEqual(code, 200, run)
        step = [e for e in ev if e["action"] == "scenario.step"][0]
        self.assertNotIn("target", step["body"], step)
        self.assertIsNone(step.get("error"), step)
        kicks = [e for e in ev if e["action"] == "wifi.kick"]
        self.assertEqual([k["kicked"] for k in kicks], [[self.mac_a]], kicks)
        # Started by client-a (a Wi-Fi client): the step acts as client-a, which is not kicked.
        (code, run), ev = self.run_scenario("client-a", steps)
        self.assertEqual(code, 200, run)
        kicks = [e for e in ev if e["action"] == "wifi.kick"]
        self.assertEqual([k["kicked"] for k in kicks], [[]], kicks)

    def test_scenario_wifi_restart_step(self):
        before = self.fake_log()
        steps = [{"action": "wifi_restart", "body": {}, "hold_s": 3}]
        (code, run), ev = self.run_scenario("client-b", steps)
        self.assertEqual(code, 200, run)
        step = [e for e in ev if e["action"] == "scenario.step"][0]
        self.assertIsNone(step.get("error"), step)
        self.assertIn("down radio0", self.fake_log()[len(before):])
        # Started from a Wi-Fi client, the restart would cut the starter: refused, so an optional step is skipped.
        (code, run), ev = self.run_scenario("client-a", [{"action": "wifi_restart", "hold_s": 1, "optional": True},
                                                          {"action": "wait", "hold_s": 1}])
        self.assertEqual(code, 200, run)
        step = [e for e in ev if e["action"] == "scenario.step"][0]
        self.assertIs(step.get("skipped"), True, step)
        self.assertIn("Wi-Fi", step["error"])


if __name__ == "__main__":
    unittest.main()

#!/usr/bin/env python3
"""netsim uplink tests (F15-F17, F31 modem restart, F32 radio mode).

U01Unit        the uplink command layer (router/engine/uplink.uc) against command output recorded on the
               TL-MR6400 v7 and synthetic output built from uqmi's source (rig/fixtures/uplink, rig/uplink_unit.uc).
               Runs ucode in the netsim-router image; no rig needed.
U02Ethernet    on the Docker rig, whose router is real OpenWrt with netifd and a static `wan` on eth1:
               kill/restore/select of the Ethernet uplink through the API, deadline (S3), DELETE, reset (S6),
               controller crash (S4) and hung controller + watchdog (S4), S1 (API reachable), validation and
               409 uplink_unavailable for the cellular uplink, which the rig doesn't have.
U03FakeModem   rule lifecycle of the modem actions with a test double for uqmi (rig/fixtures/uplink/fake-uqmi.sh)
               and a stand-in /dev/cdc-wdm0. This checks which uqmi commands netsim sends and that the radio mode
               is restored on reset, at the deadline and by the watchdog. It says nothing about a real modem:
               cellular and modem features stay hardware-pending.

Run: rig/lock.sh bash -c 'rig/rig.sh up && python3 rig/test_uplink.py -v; rc=$?; rig/rig.sh down; exit $rc'
Environment: NETSIM_SKIP_LIVE=1 runs U01Unit only.
"""
import os
import subprocess
import sys
import time
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from test_acceptance import ENV, api, dx, ping, X  # noqa: E402

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
SKIP_LIVE = os.environ.get("NETSIM_SKIP_LIVE") == "1"


def rig_up():
    p = subprocess.run(["docker", "ps", "--filter", "name=netsim-router", "--format", "{{.Names}}"],
                       capture_output=True, text=True, env=ENV)
    return "netsim-router" in p.stdout


def wait_for(fn, timeout, step=0.25):
    t = time.time()
    while time.time() - t < timeout:
        v = fn()
        if v:
            return v
        time.sleep(step)
    return fn()


def wan_has_ip():
    _, out = dx("router", "ip -4 addr show dev eth1")
    return "10.0.0.1/" in out


def server_reachable():
    _, loss = ping("client-a", X, 3, 0.2, wait=1)
    return loss < 1


def uplink():
    code, data = api("GET", "/uplink")
    assert code == 200, data
    return data


def rules():
    return api("GET", "/status")[1]["rules"]


def wait_api(timeout=20):
    return wait_for(lambda: api("GET", "/health", auth=False, timeout=3)[0] == 200, timeout, 0.5)


class U01Unit(unittest.TestCase):
    def test_command_layer(self):
        cmd = ("mkdir -p /usr/share/ucode/netsim && cp /src/router/engine/uplink.uc /usr/share/ucode/netsim/ "
               "&& ucode /src/rig/uplink_unit.uc /src/rig/fixtures/uplink")
        p = subprocess.run(["docker", "run", "--rm", "-v", f"{ROOT}:/src:ro", "netsim-router", "sh", "-c", cmd],
                           capture_output=True, text=True, env=ENV, timeout=120)
        out = p.stdout
        self.assertEqual(p.returncode, 0, out + p.stderr)
        self.assertIn("ALL OK", out)


@unittest.skipIf(SKIP_LIVE, "NETSIM_SKIP_LIVE=1")
class Live(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if not rig_up():
            raise unittest.SkipTest("rig is not up")

    def setUp(self):
        self.assertEqual(api("POST", "/reset")[0], 200)
        self.assertTrue(wait_for(wan_has_ip, 10), "wan not up before the test")

    def tearDown(self):
        api("POST", "/reset")
        wait_for(wan_has_ip, 10)

    def post(self, body, expect=200):
        code, data = api("POST", "/uplink", body)
        self.assertEqual(code, expect, data)
        return data


class U02Ethernet(Live):
    def test_01_report(self):
        u = uplink()
        self.assertEqual(u["status"], "hardware-pending")
        self.assertEqual(u["selected"], "auto")
        w = u["uplinks"]["wan"]
        self.assertTrue(w["configured"])
        self.assertTrue(w["up"])
        self.assertEqual(w["ipv4"], ["10.0.0.1/24"])
        self.assertEqual(w["device"], "eth1")
        c = u["uplinks"]["cellular"]
        self.assertFalse(c["configured"])
        self.assertFalse(c["modem"]["present"])
        self.assertEqual(api("GET", "/status")[1]["uplink"]["status"], "hardware-pending")

    def test_02_validation(self):
        for body, field in [({}, "action"), ({"action": "explode"}, "action"), ({"action": "kill"}, "uplink"),
                            ({"action": "kill", "uplink": "auto"}, "uplink"),
                            ({"action": "kill", "uplink": "wan", "bogus": 1}, "bogus"),
                            ({"action": "kill", "uplink": "wan", "duration_s": "x"}, "duration_s"),
                            ({"action": "modem_mode"}, "mode"), ({"action": "modem_mode", "mode": "5g"}, "mode"),
                            ({"action": "modem_restart", "mode": "explode"}, "mode"),
                            ({"action": "restore", "uplink": "wan", "duration_s": 5}, "duration_s")]:
            with self.subTest(body=body):
                code, data = api("POST", "/uplink", body)
                self.assertEqual(code, 400, data)
                self.assertEqual(data["error"]["field"], field, data)
        self.assertEqual(rules(), [])

    def test_03_cellular_unavailable(self):
        for body in [{"action": "select", "uplink": "cellular"}, {"action": "kill", "uplink": "cellular"},
                     {"action": "modem_restart"}, {"action": "modem_mode", "mode": "4g"}]:
            with self.subTest(body=body):
                code, data = api("POST", "/uplink", body)
                self.assertEqual(code, 409, data)
                self.assertEqual(data["error"]["code"], "uplink_unavailable")
        code, data = api("POST", "/uplink", {"action": "select", "uplink": "cellular"})
        self.assertIn('"wwan"', data["error"]["message"])
        self.assertIn("INSTALL.md", data["error"]["message"])
        self.assertTrue(wan_has_ip())
        self.assertEqual(rules(), [])

    def test_04_kill_until_deadline(self):
        # F16 + S3: the uplink goes down and comes back by itself within 2 s of the deadline. S1: API still answers.
        self.assertTrue(server_reachable())
        d = self.post({"action": "kill", "uplink": "wan", "duration_s": 6, "label": "wan kill"})
        t0 = time.time()
        self.assertTrue(d["id"].startswith("r-"))
        self.assertTrue(wait_for(lambda: not wan_has_ip(), 5), "wan still has its address")
        self.assertFalse(server_reachable())
        u = uplink()
        self.assertFalse(u["uplinks"]["wan"]["up"])
        self.assertEqual(u["uplinks"]["wan"]["held_down_by"], [d["id"]])
        r = [x for x in rules() if x["id"] == d["id"]][0]
        self.assertEqual((r["kind"], r["mode"], r["params"]["uplink"]), ("uplink", "kill", "wan"))
        self.assertTrue(wait_for(wan_has_ip, 6 + 2 + 3 - (time.time() - t0)), "wan not back after the deadline")
        self.assertLess(time.time() - t0, 6 + 2 + 3)
        self.assertTrue(wait_for(server_reachable, 5))
        self.assertEqual(rules(), [])
        log = api("GET", "/log")[1]["events"]
        self.assertIn("uplink.kill", [e["action"] for e in log])

    def test_05_reset_and_delete_and_restore(self):
        for how in ("reset", "delete", "restore"):
            with self.subTest(how=how):
                d = self.post({"action": "kill", "uplink": "wan", "hold": True})
                self.assertTrue(wait_for(lambda: not wan_has_ip(), 5))
                t = time.time()
                if how == "reset":
                    self.assertEqual(api("POST", "/reset")[0], 200)
                    self.assertLess(time.time() - t, 2)     # S6
                elif how == "delete":
                    self.assertEqual(api("DELETE", "/rules/" + d["id"])[0], 200)
                else:
                    r = self.post({"action": "restore", "uplink": "wan"})
                    self.assertEqual(r["removed"], [d["id"]])
                self.assertTrue(wait_for(wan_has_ip, 5), f"wan not back after {how}")
                self.assertEqual(rules(), [])

    def test_06_kill_replaces_older_kill(self):
        a = self.post({"action": "kill", "uplink": "wan", "duration_s": 60})
        b = self.post({"action": "kill", "uplink": "wan", "duration_s": 60})
        self.assertEqual(b["replaced"], [a["id"]])
        self.assertEqual([r["id"] for r in rules()], [b["id"]])
        self.assertFalse(wan_has_ip())

    def test_07_select(self):
        # select wan: the other uplink (cellular) is not set up on the rig, so nothing goes down; a warning says so.
        d = self.post({"action": "select", "uplink": "wan", "duration_s": 30})
        self.assertIn("nothing to switch away from", d["warning"])
        self.assertEqual(uplink()["selected"], "wan")
        self.assertTrue(wan_has_ip())
        a = self.post({"action": "select", "uplink": "auto", "duration_s": 10})   # the MCP tool's body
        self.assertEqual(a["removed"], [d["id"]])
        self.assertEqual(uplink()["selected"], "auto")
        # selecting an uplink that is down would leave no internet: refused
        self.post({"action": "kill", "uplink": "wan", "duration_s": 30})
        self.assertTrue(wait_for(lambda: not wan_has_ip(), 5))
        # ... unless netsim itself holds it down (then the select just takes effect when the kill ends)
        self.post({"action": "select", "uplink": "wan", "duration_s": 30})

    def test_08_controller_killed(self):
        # S4: a dead controller's leftovers are undone when procd restarts it.
        self.post({"action": "kill", "uplink": "wan", "hold": True})
        self.assertTrue(wait_for(lambda: not wan_has_ip(), 5))
        _, out = dx("router", "cat /tmp/netsim/uplink.undo")
        self.assertIn("up wan", out)
        dx("router", "kill -9 $(pgrep -f /usr/sbin/netsimd)")
        self.assertTrue(wait_for(wan_has_ip, 15), "wan not back after the controller restarted")
        self.assertTrue(wait_api())
        self.assertEqual(rules(), [])

    def test_09_controller_hung_watchdog(self):
        # S4: the watchdog brings the uplink back if the controller hangs for more than 10 s.
        self.post({"action": "kill", "uplink": "wan", "hold": True})
        self.assertTrue(wait_for(lambda: not wan_has_ip(), 5))
        _, pid = dx("router", "pgrep -f /usr/sbin/netsimd")
        pid = pid.split()[0]
        dx("router", f"kill -STOP {pid}")
        try:
            t = time.time()
            self.assertTrue(wait_for(wan_has_ip, 20, 0.5), "watchdog did not bring wan back")
            self.assertGreater(time.time() - t, 8)
        finally:
            dx("router", f"kill -CONT {pid}")
        self.assertTrue(wait_api())
        self.assertTrue(wait_for(lambda: api("GET", "/status", timeout=3)[1].get("rules") == [], 15))

    def test_10_scenario_step(self):
        # An uplink kill as a scenario step: validated on save without touching the uplink.
        body = {"description": "uplink kill step", "steps": [{"action": "uplink", "hold_s": 5,
                "body": {"action": "kill", "uplink": "wan", "duration_s": 5}}]}
        code, data = api("PUT", "/scenarios/uplink_test", body)
        try:
            self.assertEqual(code, 200, data)
            self.assertTrue(wan_has_ip())
        finally:
            api("DELETE", "/scenarios/uplink_test")


FAKE = "/tmp/fake-uqmi"


class U03FakeModem(Live):
    @classmethod
    def setUpClass(cls):
        super().setUpClass()
        subprocess.run(["docker", "exec", "netsim-router", "mkdir", "-p", FAKE], env=ENV, check=True)
        # Through tar, not docker cp: OpenWrt mounts a tmpfs on /tmp, which docker cp doesn't write into.
        tar = subprocess.run(["tar", "-C", os.path.join(HERE, "fixtures", "uplink"), "-cf", "-", "."],
                             capture_output=True, check=True, env=dict(ENV, COPYFILE_DISABLE="1"))
        subprocess.run(["docker", "exec", "-i", "netsim-router", "tar", "-xf", "-", "-C", FAKE], input=tar.stdout,
                       env=ENV, check=True)
        dx("router", f"cp {FAKE}/fake-uqmi.sh /usr/bin/uqmi && chmod 755 /usr/bin/uqmi && "
                     "[ -e /dev/cdc-wdm0 ] || mknod /dev/cdc-wdm0 c 1 3")
        dx("router", "/etc/init.d/netsim restart")
        wait_api()

    @classmethod
    def tearDownClass(cls):
        api("POST", "/reset")
        time.sleep(1)
        dx("router", f"rm -f /usr/bin/uqmi /dev/cdc-wdm0 /etc/netsim/modem-mode.restore; rm -rf {FAKE}; "
                     "/etc/init.d/netsim restart")
        wait_api()

    def setUp(self):
        super().setUp()
        dx("router", f"rm -f {FAKE}/fail; : > {FAKE}/calls.log")

    def calls(self):
        return dx("router", f"cat {FAKE}/calls.log")[1]

    def marker(self):
        rc, out = dx("router", "cat /etc/netsim/modem-mode.restore")
        return out.strip() if rc == 0 else None

    def wait_call(self, text, timeout=8):
        return wait_for(lambda: text in self.calls(), timeout)

    def test_01_report_from_recorded_output(self):
        uplink()                      # starts a probe
        m = wait_for(lambda: uplink()["uplinks"]["cellular"]["modem"].get("signal"), 10)
        self.assertTrue(m, "no modem summary")
        m = uplink()["uplinks"]["cellular"]["modem"]
        self.assertTrue(m["present"])
        self.assertEqual(m["device"], "/dev/cdc-wdm0")
        self.assertEqual(m["signal"], {"type": "lte", "rssi": -51, "rsrq": -13, "rsrp": -86, "sinr": 18.6, "ecio": None})
        self.assertEqual(m["registration"], "searching")
        self.assertEqual(m["radio_modes"], ["auto", "4g", "3g"])
        self.assertIn("no SIM", m["hint"])

    def test_02_radio_mode_reset(self):
        d = self.post({"action": "modem_mode", "mode": "4g", "hold": True})
        self.assertTrue(self.wait_call("--set-network-modes lte"), self.calls())
        self.assertEqual(self.marker(), "umts,lte")
        self.assertEqual(uplink()["uplinks"]["cellular"]["modem"]["radio_mode"], "4g")
        # 3g replaces 4g; the marker keeps the original
        e = self.post({"action": "modem_mode", "mode": "3g", "hold": True})
        self.assertEqual(e["replaced"], [d["id"]])
        self.assertTrue(self.wait_call("--set-network-modes umts"), self.calls())
        self.assertEqual(self.marker(), "umts,lte")
        self.assertEqual(api("POST", "/reset")[0], 200)
        self.assertTrue(self.wait_call("--set-network-modes umts,lte"), self.calls())
        self.assertTrue(wait_for(lambda: self.marker() is None, 5), "marker not removed after the restore")

    def test_03_radio_mode_deadline_and_auto(self):
        self.post({"action": "modem_mode", "mode": "3g", "duration_s": 3})
        self.assertTrue(self.wait_call("--set-network-modes umts"))
        self.assertTrue(self.wait_call("--set-network-modes umts,lte", 3 + 2 + 3), self.calls())
        self.assertTrue(wait_for(lambda: self.marker() is None, 5))
        self.post({"action": "modem_mode", "mode": "4g", "hold": True})
        self.assertTrue(self.wait_call("--set-network-modes lte"))
        dx("router", f": > {FAKE}/calls.log")
        a = self.post({"action": "modem_mode", "mode": "auto"})
        self.assertEqual(len(a["removed"]), 1)
        self.assertTrue(self.wait_call("--set-network-modes umts,lte"), self.calls())

    def test_04_failed_restore_keeps_marker(self):
        self.post({"action": "modem_mode", "mode": "4g", "hold": True})
        self.assertTrue(self.wait_call("--set-network-modes lte"))
        dx("router", f"touch {FAKE}/fail")
        api("POST", "/reset")
        time.sleep(2)
        self.assertEqual(self.marker(), "umts,lte", "marker removed although the restore failed")
        # the next start (here: a controller restart) retries it
        dx("router", f"rm -f {FAKE}/fail; : > {FAKE}/calls.log")
        dx("router", "kill -9 $(pgrep -f /usr/sbin/netsimd)")
        self.assertTrue(self.wait_call("--set-network-modes umts,lte", 15), self.calls())
        self.assertTrue(wait_for(lambda: self.marker() is None, 5))
        wait_api()

    def test_05_radio_mode_watchdog(self):
        self.post({"action": "modem_mode", "mode": "3g", "hold": True})
        self.assertTrue(self.wait_call("--set-network-modes umts"))
        _, pid = dx("router", "pgrep -f /usr/sbin/netsimd")
        pid = pid.split()[0]
        dx("router", f"kill -STOP {pid}")
        try:
            self.assertTrue(self.wait_call("--set-network-modes umts,lte", 20), self.calls())
            self.assertTrue(wait_for(lambda: self.marker() is None, 5))
        finally:
            dx("router", f"kill -CONT {pid}")
        wait_api()
        self.assertTrue(wait_for(lambda: api("GET", "/status", timeout=3)[1].get("rules") == [], 15))

    def test_06_modem_restart(self):
        d = self.post({"action": "modem_restart", "duration_s": 3})
        self.assertIn("not set up", d["warning"])       # no cellular interface on the rig
        self.assertTrue(self.wait_call("--set-device-operating-mode low_power"), self.calls())
        code, data = api("POST", "/uplink", {"action": "modem_restart"})
        self.assertEqual(code, 409, data)
        self.assertTrue(self.wait_call("--set-device-operating-mode online", 3 + 2 + 3), self.calls())
        self.assertEqual(rules(), [])
        # reset mode: offline then reset; ended by POST /reset
        self.post({"action": "modem_restart", "mode": "reset", "hold": True})
        self.assertTrue(self.wait_call("--set-device-operating-mode reset"), self.calls())
        c = self.calls()
        self.assertLess(c.index("operating-mode offline"), c.index("operating-mode reset"))
        dx("router", f": > {FAKE}/calls.log")
        self.assertEqual(api("POST", "/reset")[0], 200)
        self.assertTrue(self.wait_call("--set-device-operating-mode online"), self.calls())


if __name__ == "__main__":
    unittest.main()

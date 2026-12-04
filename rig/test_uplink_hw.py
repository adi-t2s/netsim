#!/usr/bin/env python3
"""Hardware test plan for the uplink features (F15-F17, F31 modem restart, F32 radio mode) on the real router.

These are the tests that move the uplink features from hardware-pending to verified. They run from a laptop on
the router's LAN against the real API; nothing runs on the rig. NOT RUN YET (needs a SIM, an APN and the Ethernet
WAN plugged in; set up as in docs/INSTALL.md "Internet uplinks").

  NETSIM_URL=http://192.168.1.1:8080 NETSIM_TOKEN=... python3 rig/test_uplink_hw.py -v
      read-only checks only (GET /uplink, /status)
  ... NETSIM_HW_CHANGE=1 python3 rig/test_uplink_hw.py -v
      also the tests that take uplinks down, restart the modem and change its radio mode. Every change has a
      short deadline and the test resets at the end; the modem's radio mode is restored by netsim.

Optional: NETSIM_PROBE_URL (default http://connectivitycheck.gstatic.com/generate_204) is fetched through the
router to check that the internet still works; NETSIM_IP_URL (e.g. https://api.ipify.org) to see the public IP
change on a switch. Without NETSIM_URL every test is skipped.
"""
import json
import os
import time
import unittest
import urllib.error
import urllib.request

URL = os.environ.get("NETSIM_URL", "").rstrip("/")
TOKEN = os.environ.get("NETSIM_TOKEN", "")
CHANGE = os.environ.get("NETSIM_HW_CHANGE") == "1"
PROBE = os.environ.get("NETSIM_PROBE_URL", "http://connectivitycheck.gstatic.com/generate_204")
IP_URL = os.environ.get("NETSIM_IP_URL")


def api(method, path, body=None, timeout=10):
    req = urllib.request.Request(URL + "/api/v1" + path, method=method,
                                 data=json.dumps(body).encode() if body is not None else None,
                                 headers={"Authorization": "Bearer " + TOKEN, "Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            return r.status, json.loads(r.read() or b"null")
    except urllib.error.HTTPError as e:
        return e.code, json.loads(e.read() or b"null")


def internet_ok():
    try:
        with urllib.request.urlopen(PROBE, timeout=5) as r:
            return r.status in (200, 204)
    except Exception:
        return False


def public_ip():
    if not IP_URL:
        return None
    try:
        with urllib.request.urlopen(IP_URL, timeout=8) as r:
            return r.read().decode().strip()
    except Exception:
        return None


def wait_for(fn, timeout, step=1.0):
    t = time.time()
    while time.time() - t < timeout:
        v = fn()
        if v:
            return v
        time.sleep(step)
    return fn()


def uplink():
    code, data = api("GET", "/uplink")
    assert code == 200, data
    return data


@unittest.skipUnless(URL and TOKEN, "set NETSIM_URL and NETSIM_TOKEN to run on the router")
class H1Report(unittest.TestCase):
    """F17, read-only."""

    def test_both_uplinks_set_up_and_up(self):
        u = uplink()
        for name in ("wan", "cellular"):
            self.assertTrue(u["uplinks"][name]["configured"], f"{name} not set up (docs/INSTALL.md)")
            self.assertTrue(u["uplinks"][name]["up"], f"{name} down: {u['uplinks'][name]}")
            self.assertTrue(u["uplinks"][name]["ipv4"], name)
        self.assertEqual(u["active"], "wan", "wan should win on metric 10 vs 20")

    def test_cellular_signal_and_operator(self):
        m = wait_for(lambda: uplink()["uplinks"]["cellular"]["modem"].get("signal"), 20)
        self.assertTrue(m, "no signal reported")
        m = uplink()["uplinks"]["cellular"]["modem"]
        self.assertTrue(m["present"])
        self.assertEqual(m["registration"], "registered", m.get("hint"))
        self.assertIn(m["radio"], ("lte", "umts"))
        self.assertIsNotNone(m["operator"]["mcc"])
        s = m["signal"]
        if s["type"] == "lte":
            self.assertTrue(-140 <= s["rsrp"] <= -44, s)
            self.assertTrue(-20 <= s["rsrq"] <= -3, s)
            self.assertIsNotNone(s["sinr"])
        self.assertTrue(-120 <= s["rssi"] <= -20, s)
        self.assertEqual(m["radio_modes"], ["auto", "4g", "3g"])

    def test_status_has_uplink(self):
        code, st = api("GET", "/status")
        self.assertEqual(code, 200)
        self.assertEqual(st["uplink"]["status"], "hardware-pending")


@unittest.skipUnless(URL and TOKEN and CHANGE, "set NETSIM_HW_CHANGE=1 for the tests that change the uplinks")
class H2Change(unittest.TestCase):
    def setUp(self):
        self.assertEqual(api("POST", "/reset")[0], 200)
        self.assertTrue(wait_for(lambda: uplink()["uplinks"]["cellular"]["up"] and uplink()["uplinks"]["wan"]["up"], 120))

    def tearDown(self):
        api("POST", "/reset")
        wait_for(lambda: uplink()["uplinks"]["cellular"]["up"] and uplink()["uplinks"]["wan"]["up"], 120)

    def test_f16_kill_wan_fails_over_and_back(self):
        ip0 = public_ip()
        code, d = api("POST", "/uplink", {"action": "kill", "uplink": "wan", "duration_s": 40})
        self.assertEqual(code, 200, d)
        self.assertTrue(wait_for(lambda: uplink()["active"] == "cellular", 15), uplink())
        self.assertTrue(wait_for(internet_ok, 20), "no internet over cellular")
        if ip0:
            self.assertNotEqual(public_ip(), ip0, "public IP did not change")
        self.assertEqual(api("GET", "/health")[0], 200)                  # S1
        self.assertTrue(wait_for(lambda: uplink()["active"] == "wan", 40 + 30), "wan not back after the deadline")
        self.assertTrue(wait_for(internet_ok, 20))

    def test_f16_kill_cellular_reset(self):
        code, d = api("POST", "/uplink", {"action": "kill", "uplink": "cellular", "hold": True})
        self.assertEqual(code, 200, d)
        self.assertTrue(wait_for(lambda: not uplink()["uplinks"]["cellular"]["up"], 15))
        self.assertEqual(uplink()["active"], "wan")
        t = time.time()
        self.assertEqual(api("POST", "/reset")[0], 200)
        self.assertLess(time.time() - t, 2)                                # S6
        self.assertTrue(wait_for(lambda: uplink()["uplinks"]["cellular"]["up"], 90), "cellular not back within 90 s")

    def test_f15_select_cellular_then_auto(self):
        code, d = api("POST", "/uplink", {"action": "select", "uplink": "cellular", "duration_s": 120})
        self.assertEqual(code, 200, d)
        self.assertTrue(wait_for(lambda: uplink()["active"] == "cellular", 15))
        self.assertFalse(uplink()["uplinks"]["wan"]["up"])
        self.assertTrue(wait_for(internet_ok, 20))
        code, d = api("POST", "/uplink", {"action": "select", "uplink": "auto"})
        self.assertEqual(code, 200, d)
        self.assertTrue(wait_for(lambda: uplink()["active"] == "wan", 30))

    def test_f31_modem_restart(self):
        code, d = api("POST", "/uplink", {"action": "modem_restart", "duration_s": 10})
        self.assertEqual(code, 200, d)
        self.assertTrue(wait_for(lambda: not uplink()["uplinks"]["cellular"]["up"], 10))
        t = time.time()
        self.assertTrue(wait_for(lambda: uplink()["uplinks"]["cellular"]["up"], 10 + 90), "cellular did not come back")
        print(f"\n    cellular back {time.time() - t:.0f} s after the radio went off (expected about 20-60 s)")
        m = wait_for(lambda: uplink()["uplinks"]["cellular"]["modem"].get("registration") == "registered", 30)
        self.assertTrue(m)

    def test_f31_modem_reset(self):
        code, d = api("POST", "/uplink", {"action": "modem_restart", "mode": "reset", "duration_s": 30})
        self.assertEqual(code, 200, d)
        self.assertTrue(wait_for(lambda: uplink()["uplinks"]["cellular"]["up"], 30 + 120), "cellular did not come back after a modem reset")

    def test_f32_radio_mode_3g_and_restore(self):
        code, d = api("POST", "/uplink", {"action": "modem_mode", "mode": "3g", "duration_s": 120})
        self.assertEqual(code, 200, d)
        self.assertTrue(uplink()["uplinks"]["cellular"]["modem"]["restore_pending"])
        ok = wait_for(lambda: uplink()["uplinks"]["cellular"]["modem"].get("radio") == "umts", 90, 3)
        self.assertTrue(ok, "modem not on 3G (no 3G coverage? operator switched it off?)")
        self.assertEqual(api("POST", "/reset")[0], 200)
        self.assertTrue(wait_for(lambda: not uplink()["uplinks"]["cellular"]["modem"]["restore_pending"], 15))
        self.assertTrue(wait_for(lambda: uplink()["uplinks"]["cellular"]["modem"].get("radio") == "lte", 120, 3))

    def test_f32_radio_mode_survives_reboot_check(self):
        """Manual: set 4g with hold, reboot the router (ssh reboot), then check GET /uplink: restore_pending false
        and `uqmi -d /dev/cdc-wdm0 --get-serving-system` registers on 3G again when only 3G is available."""
        self.skipTest("manual step, see the docstring")


if __name__ == "__main__":
    unittest.main()

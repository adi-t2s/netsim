#!/usr/bin/env python3
"""Hardware test plan for the Wi-Fi features (F18 kick, F19 transmit power, F31 Wi-Fi restart) on the real router.

These are the tests that move the Wi-Fi features from hardware-pending to verified. They run from a laptop on the
router's LAN **by cable** (a restart or kick must not cut the test's own connection) against the real API.
NOT RUN YET. Before running: enable Wi-Fi once (docs/INSTALL.md, "Wi-Fi") and connect one test device (phone or
laptop) to it, set to reconnect automatically.

  NETSIM_URL=http://192.168.1.1:8080 NETSIM_TOKEN=... python3 rig/test_wifi_hw.py -v
      read-only checks only (GET /wifi, /status)
  ... NETSIM_HW_CHANGE=1 NETSIM_WIFI_MAC=<test device MAC> python3 rig/test_wifi_hw.py -v
      also the tests that change transmit power, kick the test device and restart Wi-Fi. Every change has a short
      deadline and the test resets at the end.

What to check by hand while it runs (the API can't see it): the device's Wi-Fi icon drops on each kick and
restart; its signal bars fall at 1-3 dBm (a phone a few metres away). Afterwards, `ssh root@192.168.1.1
'iw dev phy0-ap0 info | grep txpower'` must show the original power and `ls /tmp/netsim/wifi` must be empty.
Without NETSIM_URL every test is skipped.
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
MAC = (os.environ.get("NETSIM_WIFI_MAC") or "").lower() or None


def api(method, path, body=None, timeout=10):
    req = urllib.request.Request(URL + "/api/v1" + path, method=method,
                                 data=json.dumps(body).encode() if body is not None else None,
                                 headers={"Authorization": "Bearer " + TOKEN, "Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            return r.status, json.loads(r.read() or b"null")
    except urllib.error.HTTPError as e:
        return e.code, json.loads(e.read() or b"null")


def wifi():
    code, data = api("GET", "/wifi")
    assert code == 200, data
    return data


def connected(mac):
    return any(c["mac"] == mac for c in wifi()["clients"])


def radio0():
    return next(r for r in wifi()["radios"] if r["radio"] == "radio0")


def wait_for(fn, timeout, step=1.0):
    t = time.time()
    while time.time() - t < timeout:
        v = fn()
        if v:
            return v
        time.sleep(step)
    return fn()


@unittest.skipUnless(URL and TOKEN, "set NETSIM_URL and NETSIM_TOKEN to run on the router")
class H1Report(unittest.TestCase):
    """Read-only."""

    def test_wifi_state(self):
        w = wifi()
        self.assertEqual(w["status"], "hardware-pending")
        self.assertTrue(w["available"], "enable Wi-Fi first (docs/INSTALL.md, Wi-Fi)")
        r = radio0()
        self.assertEqual(r["phy"], "phy0")
        self.assertTrue(r["interfaces"], r)
        self.assertEqual(r["max_dbm"], 20, "TL-MR6400, country 00: 20 dBm; another country may differ")
        self.assertIsNotNone(r["txpower_dbm"])
        self.assertIsNone(r["txpower_override_dbm"])
        if MAC:
            self.assertTrue(connected(MAC), f"{MAC} is not connected to the router's Wi-Fi")

    def test_status_wifi(self):
        code, s = api("GET", "/status")
        self.assertEqual(code, 200)
        self.assertTrue(s["wifi"]["available"])


@unittest.skipUnless(URL and TOKEN and CHANGE, "NETSIM_HW_CHANGE=1 runs the tests that change the radio")
class H2TxPower(unittest.TestCase):
    """F19 on the radio: set, read back, restore on removal, deadline, reset."""

    def setUp(self):
        api("POST", "/reset")
        self.orig = radio0()["txpower_dbm"]

    def tearDown(self):
        api("POST", "/reset")

    def test_set_and_restore(self):
        code, d = api("POST", "/wifi/txpower", {"dbm": 5, "duration_s": 60, "label": "hw test"})
        self.assertEqual(code, 200, d)
        self.assertAlmostEqual(d["applied"]["reported_dbm"], 5, delta=1, msg=d)
        self.assertAlmostEqual(radio0()["txpower_dbm"], 5, delta=1)
        self.assertEqual(api("DELETE", "/rules/" + d["id"])[0], 200)
        self.assertEqual(radio0()["txpower_dbm"], self.orig, "removal restores the original power")

    def test_lowest_value_the_driver_takes(self):
        # Records the mt76 floor; not a pass/fail on the number itself.
        code, d = api("POST", "/wifi/txpower", {"dbm": 0, "duration_s": 30})
        self.assertEqual(code, 200, d)
        print(f"\n  asked 0 dBm, driver reports {d['applied']['reported_dbm']} dBm")

    def test_deadline_restores(self):
        code, d = api("POST", "/wifi/txpower", {"dbm": 3, "duration_s": 5})
        self.assertEqual(code, 200, d)
        time.sleep(7)   # S3: removed within 2 s of the deadline
        self.assertEqual(radio0()["txpower_dbm"], self.orig)
        self.assertIsNone(radio0()["txpower_override_dbm"])

    def test_reset_restores(self):
        self.assertEqual(api("POST", "/wifi/txpower", {"dbm": 3, "hold": True})[0], 200)
        t = time.time()
        self.assertEqual(api("POST", "/reset")[0], 200)
        self.assertLess(time.time() - t, 2.0)
        self.assertEqual(radio0()["txpower_dbm"], self.orig)


@unittest.skipUnless(URL and TOKEN and CHANGE and MAC, "needs NETSIM_HW_CHANGE=1 and NETSIM_WIFI_MAC")
class H3Kick(unittest.TestCase):
    """F18 on a real client."""

    def setUp(self):
        api("POST", "/reset")
        self.assertTrue(wait_for(lambda: connected(MAC), 60), f"{MAC} must be connected")

    def tearDown(self):
        api("POST", "/reset")
        wait_for(lambda: connected(MAC), 90)

    def test_kick_once(self):
        code, d = api("POST", "/wifi/kick", {"mac": MAC})
        self.assertEqual(code, 200, d)
        self.assertIsNone(d["id"])
        self.assertTrue(wait_for(lambda: not connected(MAC), 5, 0.3), "client still listed after the kick")
        self.assertTrue(wait_for(lambda: connected(MAC), 90), "client did not come back")

    def test_ban_keeps_it_off(self):
        code, d = api("POST", "/wifi/kick", {"mac": MAC, "ban_s": 15})
        self.assertEqual(code, 200, d)
        time.sleep(10)
        self.assertFalse(connected(MAC), "client reconnected during its ban")
        self.assertTrue(wait_for(lambda: connected(MAC), 90))

    def test_reset_lifts_ban(self):
        self.assertEqual(api("POST", "/wifi/kick", {"mac": MAC, "ban_s": 60})[0], 200)
        time.sleep(3)
        self.assertEqual(api("POST", "/reset")[0], 200)
        self.assertTrue(wait_for(lambda: connected(MAC), 45), "ban not lifted by reset")

    def test_repeated(self):
        code, d = api("POST", "/wifi/kick", {"mac": MAC, "repeat_every_s": 20, "duration_s": 45})
        self.assertEqual(code, 200, d)
        time.sleep(50)
        _, log = api("GET", "/log")
        kicks = [e for e in log["events"] if e["action"] == "wifi.kick" and e.get("rule") == d["id"]]
        self.assertGreaterEqual(len(kicks), 2, kicks)
        self.assertTrue(any(e["associated"] for e in kicks[1:]), "the client was never there for a repeat kick")
        code, _ = api("GET", "/rules")
        self.assertTrue(wait_for(lambda: connected(MAC), 90))


@unittest.skipUnless(URL and TOKEN and CHANGE, "NETSIM_HW_CHANGE=1 runs the tests that change the radio")
class H4Restart(unittest.TestCase):
    """F31 Wi-Fi restart, and a txpower override surviving it."""

    def tearDown(self):
        api("POST", "/reset")

    def test_restart(self):
        code, d = api("POST", "/wifi/restart", {})
        self.assertEqual(code, 200, d)
        self.assertEqual(d["restarted"], ["radio0"])
        self.assertTrue(wait_for(lambda: wifi()["available"], 30), "Wi-Fi did not come back")
        self.assertIsNone(wifi()["down_by_netsim"])
        if MAC:
            self.assertTrue(wait_for(lambda: connected(MAC), 90), "client did not reconnect")

    def test_override_survives_restart(self):
        self.assertEqual(api("POST", "/wifi/txpower", {"dbm": 4, "duration_s": 120})[0], 200)
        self.assertEqual(api("POST", "/wifi/restart", {})[0], 200)
        time.sleep(15)   # netsim re-applies 3 s and 10 s after the radio is back
        self.assertAlmostEqual(radio0()["txpower_dbm"], 4, delta=1)


if __name__ == "__main__":
    unittest.main()

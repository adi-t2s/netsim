#!/usr/bin/env python3
"""netsim scenario tests (F24-F27), run against the Docker rig.

Effects are measured from the client containers (ping, curl) through the real OpenWrt router; timing tests use
short custom scenarios, and drop_30s_mid_session runs in full (90 s). Nothing is mocked.

Run: rig/lock.sh bash -c 'rig/rig.sh up && python3 rig/test_scenarios.py -v; rc=$?; rig/rig.sh down; exit $rc'
"""
import os
import statistics
import sys
import time
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from test_acceptance import (A, B, X, Y, api, baseline_rtt, dx, kernel_state, netsim_present,  # noqa: E402
                             ping, wait_health)

BUILTINS = {"degrade_recover", "drop_30s_mid_session", "flaky_evening", "backend_down"}


def status():
    code, st = api("GET", "/status")
    assert code == 200, st
    return st


def wait_step(n, timeout=30):
    """Wait until the running scenario is at step n (1-based); returns the scenario view."""
    t = time.time()
    while time.time() - t < timeout:
        sc = status()["scenario"]
        if sc and sc["step"] >= n:
            return sc
        time.sleep(0.2)
    raise AssertionError(f"scenario did not reach step {n} in {timeout} s: {status()['scenario']}")


def wait_idle(timeout=30):
    t = time.time()
    while time.time() - t < timeout:
        if status()["scenario"] is None:
            return time.time()
        time.sleep(0.2)
    raise AssertionError("scenario still running")


def mean_rtt(node="client-a", dst=X, n=20):
    rtts, loss = ping(node, dst, n, 0.05)
    assert rtts, f"no ping replies (loss {loss})"
    return statistics.mean(rtts)


def events_since(ts, action=None):
    _, log = api("GET", "/log")
    return [e for e in log["events"] if e["ts"] > ts and (action is None or e["action"] == action)]


class Base(unittest.TestCase):
    def setUp(self):
        self.created = []
        code, _ = api("POST", "/reset")
        self.assertEqual(code, 200)
        self.assertFalse(netsim_present(), "kernel state left after reset:\n" + kernel_state())
        self.t_start = status()["time"]

    def tearDown(self):
        api("POST", "/scenarios/stop")
        api("POST", "/reset")
        for name in self.created:
            api("DELETE", f"/scenarios/{name}")
        self.created = []

    def put(self, name, body, expect=200):
        code, data = api("PUT", f"/scenarios/{name}", body)
        self.assertEqual(code, expect, data)
        if code == 200:
            self.created.append(name)
        return data

    def run_sc(self, name, body=None, expect=200):
        code, data = api("POST", f"/scenarios/{name}/run", body)
        self.assertEqual(code, expect, data)
        return data


class S01Crud(Base):
    def test_builtins_listed_and_read_only(self):
        code, d = api("GET", "/scenarios")
        self.assertEqual(code, 200, d)
        self.assertIsNone(d["running"])
        for name in BUILTINS:
            s = d["scenarios"][name]
            self.assertTrue(s["builtin"], name)
            self.assertEqual(s["total_s"], sum(x["hold_s"] for x in s["steps"]))
        self.assertEqual(d["scenarios"]["drop_30s_mid_session"]["total_s"], 90)
        self.assertEqual(d["scenarios"]["flaky_evening"]["total_s"], 600)
        self.assertIn("dest", d["scenarios"]["backend_down"]["params"])
        for name in BUILTINS:
            code, e = api("PUT", f"/scenarios/{name}", {"steps": [{"action": "wait", "hold_s": 1}]})
            self.assertEqual(code, 409, e)
            code, e = api("DELETE", f"/scenarios/{name}")
            self.assertEqual(code, 409, e)
        code, d = api("GET", "/scenarios/flaky_evening")
        self.assertEqual(code, 200)
        self.assertEqual(d["scenario"]["steps"][0]["body"]["mode"], "random")

    def test_builtin_steps_pass_the_full_check(self):
        """Every built-in's step bodies pass the save-time check (built-ins are not checked at load).
        Optional steps stay unchecked, except uplink ones, whose dry check needs no hardware."""
        code, d = api("GET", "/scenarios")
        self.assertEqual(code, 200)
        for name, sc in d["scenarios"].items():
            if not sc.get("builtin"):
                continue
            with self.subTest(scenario=name):
                steps = []
                for st in sc["steps"]:
                    st = {k: v for k, v in st.items() if k in ("action", "body", "hold_s", "note", "optional")}
                    if st.get("action") == "uplink":
                        st.pop("optional", None)
                    steps.append(st)
                body = {"description": "check", "steps": steps}
                if sc.get("params"):
                    body["params"] = sc["params"]
                c, r = api("PUT", "/scenarios/chk_" + name, body)
                self.assertEqual(c, 200, r)
                api("DELETE", "/scenarios/chk_" + name)

    def test_custom_crud(self):
        body = {"description": "test", "steps": [
            {"action": "conditions", "body": {"latency_ms": 100}, "hold_s": 5, "note": "slow"},
            {"action": "wait", "hold_s": 99999}]}
        d = self.put("t_crud", body)
        self.assertEqual(d["clamped"], ["steps[1].hold_s"])
        self.assertEqual(d["scenario"]["total_s"], 3605)
        self.assertFalse(d["scenario"]["builtin"])
        code, d = api("GET", "/scenarios")
        self.assertIn("t_crud", d["scenarios"])
        code, d = api("GET", "/scenarios/t_crud")
        self.assertEqual((code, d["scenario"]["steps"][0]["note"]), (200, "slow"))
        code, d = api("DELETE", "/scenarios/t_crud")
        self.assertEqual((code, d), (200, {"deleted": "t_crud"}))
        self.assertEqual(api("GET", "/scenarios/t_crud")[0], 404)
        self.assertEqual(api("DELETE", "/scenarios/t_crud")[0], 404)
        self.assertEqual([e["name"] for e in events_since(self.t_start, "scenario.save")], ["t_crud"])
        self.assertEqual([e["name"] for e in events_since(self.t_start, "scenario.delete")], ["t_crud"])

    def test_bad_steps_rejected_with_field(self):
        ok_step = {"action": "wait", "hold_s": 2}
        cases = [
            ({"steps": [ok_step, {"action": "outage", "body": {"mode": "explode"}, "hold_s": 5}]}, "steps[1].body.mode"),
            ({"steps": [{"action": "conditions", "body": {"latency_ms": "lots"}, "hold_s": 5}]}, "steps[0].body.latency_ms"),
            ({"steps": [{"action": "conditions", "body": {"preset": "nope"}, "hold_s": 5}]}, "steps[0].body.preset"),
            ({"steps": [{"action": "block", "body": {"dest": "10.0.0.10; rm -rf /"}, "hold_s": 5}]}, "steps[0].body.dest"),
            ({"steps": [{"action": "conditions", "body": {"latency_ms": 5, "target": {"devices": ["x"]}}, "hold_s": 5}]},
             "steps[0].body.target.devices[0]"),
            ({"steps": [{"action": "explode", "hold_s": 5}]}, "steps[0].action"),
            ({"steps": [{"action": "dns", "body": {"mode": "explode"}, "hold_s": 5}]}, "steps[0].body.mode"),
            ({"steps": [{"action": "wait"}]}, "steps[0].hold_s"),
            ({"steps": [{"action": "wait", "hold_s": "long"}]}, "steps[0].hold_s"),
            ({"steps": [{"action": "wait", "hold_s": 5, "extra": 1}]}, "steps[0].extra"),
            ({"steps": [{"action": "outage", "body": {"mode": "drop", "hold": True}, "hold_s": 5}]}, "steps[0].body.hold"),
            ({"steps": [{"action": "block", "body": {"dest": "${host}"}, "hold_s": 5}]}, "steps[0].body"),
            ({"steps": [ok_step, {"action": "remove", "body": {"step": 3}, "hold_s": 5}]}, "steps[1].body.step"),
            ({"steps": [{"action": "wait", "body": {"x": 1}, "hold_s": 5}]}, "steps[0].body.x"),
            ({"steps": [{"action": "wait", "hold_s": 3600}] * 5}, "steps"),
            ({"steps": []}, "steps"),
            ({}, "steps"),
            ({"steps": [ok_step], "bogus": 1}, "bogus"),
            ({"params": {"dest": {}}, "steps": [ok_step]}, "params.dest.example"),
        ]
        for body, field in cases:
            with self.subTest(field=field, body=body):
                code, d = api("PUT", "/scenarios/t_bad", body)
                self.assertEqual(code, 400, d)
                self.assertEqual(d["error"]["field"], field, d)
        self.assertEqual(api("GET", "/scenarios/t_bad")[0], 404)   # nothing was saved
        # A valid dns step is checked by POST /dns's validator when saved, and not applied.
        self.put("t_dns", {"steps": [{"action": "dns", "body": {"mode": "nxdomain"}, "hold_s": 5}]})
        code, d = api("PUT", "/scenarios/Bad%20Name", {"steps": [ok_step]})
        self.assertEqual(code, 400, d)
        code, d = api("PUT", "/scenarios/stop", {"steps": [ok_step]})   # reserved for POST /scenarios/stop
        self.assertEqual(code, 405, d)
        self.assertFalse(netsim_present(), "validation applied something:\n" + kernel_state())

    def test_run_validation(self):
        self.assertEqual(self.run_sc("nope", expect=404)["error"]["code"], "not_found")
        d = self.run_sc("backend_down", {}, expect=400)
        self.assertEqual(d["error"]["field"], "params.dest")
        d = self.run_sc("backend_down", {"params": {"dest": "bad'dest"}}, expect=400)
        self.assertEqual(d["error"]["field"], "params.dest")             # quotes never get into a step
        d = self.run_sc("backend_down", {"params": {"dest": "bad dest!"}}, expect=400)
        self.assertEqual(d["error"]["field"], "steps[1].body.dest")      # POST /block's validator
        self.assertIn("step 2 (block)", d["error"]["message"])
        d = self.run_sc("backend_down", {"params": {"dest": "999.1.1.1"}}, expect=400)
        self.assertEqual(d["error"]["field"], "steps[1].body.dest")   # validated by POST /block's validator
        d = self.run_sc("backend_down", {"params": {"dest": Y, "other": "x"}}, expect=400)
        self.assertEqual(d["error"]["field"], "params.other")
        d = self.run_sc("drop_30s_mid_session", {"target": {"dest": X}}, expect=400)
        self.assertEqual(d["error"]["field"], "target.dest")
        d = self.run_sc("drop_30s_mid_session", {"target": {"devices": ["nope"]}}, expect=400)
        self.assertEqual(d["error"]["field"], "target.devices[0]")
        d = self.run_sc("drop_30s_mid_session", {"speed": 10}, expect=400)
        self.assertEqual(d["error"]["field"], "speed")
        # A custom scenario whose preset was deleted after saving fails the run-time check.
        self.assertEqual(api("PUT", "/presets/t_gone", {"latency_ms": 50})[0], 200)
        self.put("t_preset", {"steps": [{"action": "conditions", "body": {"preset": "t_gone"}, "hold_s": 5}]})
        api("DELETE", "/presets/t_gone")
        d = self.run_sc("t_preset", expect=400)
        self.assertEqual(d["error"]["field"], "steps[0].body.preset")
        self.assertIsNone(status()["scenario"])
        self.assertFalse(netsim_present())


class S02Run(Base):
    def test_steps_applied_in_order_with_status_and_log(self):
        base = baseline_rtt()
        hold = 8
        self.put("t_order", {"steps": [
            {"action": "conditions", "body": {"latency_ms": 200}, "hold_s": hold, "note": "slow"},
            {"action": "conditions", "body": {"latency_ms": 400}, "hold_s": hold, "note": "slower"},
            {"action": "wait", "hold_s": hold, "note": "clean"}]})
        t0 = time.time()
        d = self.run_sc("t_order", {"label": "order test"})
        sc = d["scenario"]
        self.assertEqual((sc["name"], sc["step"], sc["steps"], sc["action"], sc["note"]), ("t_order", 1, 3, "conditions", "slow"))
        self.assertAlmostEqual(sc["remaining_s"], 3 * hold, delta=1)
        self.assertEqual(d["state"]["scenario"]["name"], "t_order")
        self.assertEqual(len(sc["rules"]), 1)

        time.sleep(0.5)
        st = status()
        self.assertEqual(st["scenario"]["step"], 1)
        self.assertLessEqual(st["scenario"]["step_remaining_s"], hold)
        self.assertGreater(st["scenario"]["step_remaining_s"], hold - 3)
        rule = next(r for r in st["rules"] if r["id"] == sc["rules"][0])
        self.assertEqual(rule["label"], "order test")
        self.assertLessEqual(rule["remaining_s"], hold + 1)   # the step's rule ends with the step
        m1 = mean_rtt() - base
        self.assertLess(time.time() - t0, hold - 0.5, "measurement ran past step 1")
        self.assertAlmostEqual(m1, 200, delta=20)

        sc2 = wait_step(2)
        self.assertEqual((sc2["action"], sc2["note"]), ("conditions", "slower"))
        self.assertNotIn(sc["rules"][0], [r["id"] for r in status()["rules"]])   # step 1's rule is gone
        time.sleep(0.3)
        m2 = mean_rtt() - base
        self.assertAlmostEqual(m2, 400, delta=40)

        wait_step(3)
        time.sleep(0.3)
        self.assertEqual(status()["rules"], [])
        self.assertLess(mean_rtt() - base, 20)

        t_end = wait_idle()
        self.assertAlmostEqual(t_end - t0, 3 * hold, delta=2.5)
        self.assertFalse(netsim_present(), kernel_state())

        evs = [e for e in events_since(self.t_start) if e["action"].startswith("scenario.")]
        self.assertEqual([e["action"] for e in evs],
                         ["scenario.save", "scenario.start", "scenario.step", "scenario.step", "scenario.step", "scenario.finish"])
        steps = [e for e in evs if e["action"] == "scenario.step"]
        self.assertEqual([e["step"] for e in steps], [1, 2, 3])
        self.assertEqual([e.get("body", {}).get("latency_ms") for e in steps], [200, 400, None])
        self.assertTrue(all(e["label"] == "order test" and e["scenario"] == "t_order" for e in steps))
        # The applied rules are in the log too, after the matching step.
        applies = events_since(self.t_start, "conditions.apply")
        self.assertEqual([e["rule"] for e in applies], [steps[0]["rules"][0], steps[1]["rules"][0]])

    def test_target_and_label_apply_to_every_step(self):
        base_a, base_b = baseline_rtt(X, "client-a"), baseline_rtt(X, "client-b")
        self.put("t_target", {"steps": [{"action": "conditions", "body": {"latency_ms": 300}, "hold_s": 20}]})
        d = self.run_sc("t_target", {"target": {"devices": [A]}, "label": "only A"})
        self.assertEqual(d["scenario"]["target"], {"devices": [A]})
        rule = d["state"]["rules"][0]
        self.assertEqual((rule["label"], rule["target"]["devices"]), ("only A", [A]))
        self.assertAlmostEqual(mean_rtt("client-a") - base_a, 300, delta=30)
        self.assertLess(mean_rtt("client-b") - base_b, 20)

    def test_local_actions_remove_clear_reset(self):
        base = baseline_rtt()
        self.put("t_local", {"steps": [
            {"action": "conditions", "body": {"latency_ms": 300, "duration_s": 600}, "hold_s": 4},
            {"action": "outage", "body": {"mode": "brownout", "duration_s": 600, "target": {"dest": Y}}, "hold_s": 4},
            {"action": "remove", "body": {"step": 1}, "hold_s": 4},
            {"action": "clear", "hold_s": 4},
            {"action": "conditions", "body": {"latency_ms": 100, "duration_s": 600}, "hold_s": 4},
            {"action": "reset", "hold_s": 4}]})
        d = self.run_sc("t_local")
        r1 = d["scenario"]["rules"][0]
        sc = wait_step(2)
        self.assertEqual(len(sc["rules"]), 2)   # step 1's rule has duration_s: it outlasts its step
        self.assertIn(r1, sc["rules"])
        self.assertAlmostEqual(mean_rtt() - base, 300, delta=30)
        sc = wait_step(3)
        self.assertNotIn(r1, sc["rules"])
        self.assertEqual(len(sc["rules"]), 1)
        self.assertLess(mean_rtt() - base, 20)
        sc = wait_step(4)
        self.assertEqual(sc["rules"], [])
        self.assertEqual(status()["rules"], [])
        sc = wait_step(5)
        self.assertEqual(len(sc["rules"]), 1)
        sc = wait_step(6)
        st = status()
        self.assertEqual(st["rules"], [])
        self.assertEqual(st["scenario"]["step"], 6)   # a reset step doesn't stop its own scenario
        self.assertFalse(netsim_present(), kernel_state())
        wait_idle()
        steps = events_since(self.t_start, "scenario.step")
        self.assertEqual([e["step_action"] for e in steps], ["conditions", "outage", "remove", "clear", "conditions", "reset"])
        self.assertEqual(steps[2]["removed"], [r1])
        self.assertEqual(events_since(self.t_start, "scenario.stop"), [])


class S03Safety(Base):
    def test_stop_resets_network(self):
        manual = self.apply_manual()
        self.put("t_stop", {"steps": [{"action": "conditions", "body": {"latency_ms": 200}, "hold_s": 60}]})
        self.run_sc("t_stop")
        self.assertEqual(len(status()["rules"]), 2)
        t = time.time()
        code, d = api("POST", "/scenarios/stop")
        self.assertEqual(code, 200, d)
        self.assertLess(time.time() - t, 2)
        self.assertEqual((d["stopped"], d["reset"], d["state"]["scenario"], d["state"]["rules"]), ("t_stop", True, None, []))
        self.assertNotIn(manual, [r["id"] for r in status()["rules"]])
        self.assertFalse(netsim_present(), kernel_state())
        stops = events_since(self.t_start, "scenario.stop")
        self.assertEqual([(e["scenario"], e["reason"]) for e in stops], [("t_stop", "stopped")])
        self.assertEqual(len(events_since(self.t_start, "reset")), 1)
        # Stop with nothing running changes nothing.
        manual = self.apply_manual()
        code, d = api("POST", "/scenarios/stop")
        self.assertEqual((code, d["stopped"], d["reset"]), (200, None, False))
        self.assertEqual([r["id"] for r in status()["rules"]], [manual])

    def apply_manual(self):
        code, d = api("POST", "/conditions", {"latency_ms": 10, "target": {"devices": [B]}, "duration_s": 120})
        self.assertEqual(code, 200, d)
        return d["id"]

    def test_reset_stops_scenario(self):
        self.put("t_reset", {"steps": [
            {"action": "conditions", "body": {"latency_ms": 200}, "hold_s": 3},
            {"action": "outage", "body": {"mode": "drop"}, "hold_s": 10}]})
        self.run_sc("t_reset")
        code, d = api("POST", "/reset")
        self.assertEqual(code, 200)
        self.assertIsNone(d["state"]["scenario"])
        time.sleep(4)   # past step 1's end: step 2 must not be applied
        st = status()
        self.assertEqual((st["scenario"], st["rules"]), (None, []))
        self.assertFalse(netsim_present(), kernel_state())
        _, loss = ping("client-a", X, 5, 0.1)
        self.assertEqual(loss, 0)
        stops = events_since(self.t_start, "scenario.stop")
        self.assertEqual([e["reason"] for e in stops], ["reset"])
        self.assertEqual(len(events_since(self.t_start, "scenario.step")), 1)

    def test_one_at_a_time(self):
        self.put("t_one", {"steps": [{"action": "wait", "hold_s": 30}]})
        self.run_sc("t_one")
        for name in ("t_one", "drop_30s_mid_session"):
            d = self.run_sc(name, expect=409)
            self.assertEqual(d["error"]["code"], "scenario_running")
        self.assertEqual(status()["scenario"]["name"], "t_one")
        code, d = api("GET", "/scenarios")
        self.assertEqual(d["running"], "t_one")
        # Deleting a running custom scenario is allowed; the run carries on.
        self.assertEqual(api("DELETE", "/scenarios/t_one")[0], 200)
        self.created.remove("t_one")
        self.assertEqual(status()["scenario"]["name"], "t_one")

    def test_overall_deadline(self):
        # A step rule with a long duration_s still ends with the scenario (S3).
        self.put("t_deadline", {"steps": [
            {"action": "conditions", "body": {"latency_ms": 100, "duration_s": 3600}, "hold_s": 3},
            {"action": "wait", "hold_s": 3}]})
        d = self.run_sc("t_deadline")
        rule = d["state"]["rules"][0]
        self.assertLessEqual(rule["remaining_s"], 7)
        t0 = time.time()
        wait_step(2)
        self.assertIn(rule["id"], [r["id"] for r in status()["rules"]])   # outlives its step...
        t_end = wait_idle()
        self.assertLess(t_end - t0, 6 + 2)
        self.assertEqual(status()["rules"], [])                          # ...but not the scenario
        self.assertFalse(netsim_present(), kernel_state())
        fin = events_since(self.t_start, "scenario.finish")
        self.assertEqual(len(fin), 1)
        # Its deadline was capped to the scenario's end: it expired on its own or was removed at the finish.
        self.assertIn(fin[0]["removed"], ([], [rule["id"]]))

    def test_scenario_not_persisted_over_restart(self):
        # S5: a controller restart forgets the running scenario and starts from a clean network.
        self.put("t_restart", {"steps": [{"action": "outage", "body": {"mode": "drop"}, "hold_s": 60}]})
        self.run_sc("t_restart")
        dx("router", "/etc/init.d/netsim restart")
        self.assertTrue(wait_health(30))
        st = status()
        self.assertEqual((st["scenario"], st["rules"]), (None, []))
        self.assertFalse(netsim_present(), kernel_state())
        self.assertIn("t_restart", api("GET", "/scenarios")[1]["scenarios"])   # the definition is configuration


class S04Builtins(Base):
    def test_degrade_recover_and_flaky_evening_start_stop(self):
        d = self.run_sc("degrade_recover")
        self.assertEqual((d["scenario"]["steps"], d["state"]["rules"][0]["preset"]), (7, "good_4g"))
        self.assertAlmostEqual(d["scenario"]["remaining_s"], 360, delta=1)
        api("POST", "/scenarios/stop")
        d = self.run_sc("flaky_evening")
        r = d["state"]["rules"][0]
        self.assertEqual((r["kind"], r["mode"]), ("outage", "random"))
        self.assertLessEqual(r["remaining_s"], 600)
        code, d = api("POST", "/scenarios/stop")
        self.assertEqual(d["stopped"], "flaky_evening")
        self.assertFalse(netsim_present())

    def test_backend_down(self):
        d = self.run_sc("backend_down", {"params": {"dest": Y}})
        self.assertEqual(d["scenario"]["params"], {"dest": Y})
        sc = wait_step(2, timeout=20)
        self.assertEqual(sc["note"], f"{Y} is down (requests time out)")
        rc, _ = dx("client-a", f"curl -s -m 3 http://{Y}/")
        self.assertEqual(rc, 28)
        rc, _ = dx("client-a", f"curl -s -m 3 http://{X}/")
        self.assertEqual(rc, 0)
        self.assertEqual(events_since(self.t_start, "scenario.step")[-1]["body"]["dest"], Y)

    def test_drop_30s_mid_session_full_run(self):
        t0 = time.time()
        d = self.run_sc("drop_30s_mid_session")
        self.assertEqual(d["state"]["rules"], [])
        _, loss = ping("client-a", X, 40, 0.25, wait=1)        # 10 s inside the normal window
        self.assertEqual(loss, 0)
        sc = wait_step(2, timeout=35)
        self.assertAlmostEqual(time.time() - t0, 30, delta=2)
        self.assertEqual(sc["action"], "outage")
        time.sleep(0.5)
        codes = [api("GET", "/status", node="client-b", timeout=3)[0]]
        _, loss = ping("client-a", X, 60, 0.25, wait=1)        # ~15 s inside the drop
        codes.append(api("GET", "/status", node="client-b", timeout=3)[0])
        self.assertEqual(loss, 1.0)
        self.assertEqual(codes, [200, 200])                     # S1: the API answers during the drop
        wait_step(3, timeout=35)
        self.assertAlmostEqual(time.time() - t0, 60, delta=2)
        time.sleep(0.5)
        _, loss = ping("client-a", X, 40, 0.25, wait=1)
        self.assertEqual(loss, 0)
        t_end = wait_idle(40)
        self.assertAlmostEqual(t_end - t0, 90, delta=2.5)
        self.assertFalse(netsim_present(), kernel_state())
        acts = [e["action"] for e in events_since(self.t_start) if e["action"].startswith(("scenario.", "outage.", "rule."))]
        self.assertEqual(acts[0], "scenario.start")
        self.assertEqual(acts[-1], "scenario.finish")
        self.assertIn("outage.start", acts)
        self.assertEqual([e["step"] for e in events_since(self.t_start, "scenario.step")], [1, 2, 3])


class S05RouterWideSteps(Base):
    """Step actions power, wifi_kick, wifi_txpower, wifi_restart; optional steps. The plain rig has no Wi-Fi, so
    Wi-Fi steps fail there when they run (rig/test_wifi.py runs them against a stand-in access point)."""

    def test_new_actions_checked_when_they_run(self):
        # Not checked on save: these act at once, or depend on who starts the run.
        self.put("t_rw", {"steps": [{"action": a, "body": b, "hold_s": 2} for a, b in [
            ("wifi_kick", {"mac": "all"}), ("wifi_txpower", {"dbm": 10}), ("wifi_restart", {}),
            ("power", {"state": "off", "boot_s": 0})]]})
        sc = api("GET", "/scenarios/t_rw")[1]["scenario"]
        self.assertEqual([x["action"] for x in sc["steps"]], ["wifi_kick", "wifi_txpower", "wifi_restart", "power"])
        for body, field in [({"steps": [{"action": "wifi_kick", "hold_s": 2, "optional": "yes"}]}, "steps[0].optional"),
                            ({"steps": [{"action": "wifi_explode", "hold_s": 2}]}, "steps[0].action")]:
            code, d = api("PUT", "/scenarios/t_bad", body)
            self.assertEqual(code, 400, d)
            self.assertEqual(d["error"]["field"], field, d)
        self.assertFalse(netsim_present(), kernel_state())

    def test_optional_step_is_skipped_and_the_scenario_goes_on(self):
        self.put("t_opt", {"steps": [
            {"action": "wifi_kick", "body": {"mac": "all"}, "hold_s": 2, "optional": True, "note": "kick everyone"},
            # An optional step's body is not checked on save either.
            {"action": "conditions", "body": {"latency_ms": "lots"}, "hold_s": 2, "optional": True},
            {"action": "outage", "body": {"mode": "drop"}, "hold_s": 4}]})
        self.assertTrue(api("GET", "/scenarios/t_opt")[1]["scenario"]["steps"][0]["optional"])
        d = self.run_sc("t_opt", {"target": {"devices": [A]}})
        self.assertEqual(d["scenario"]["step"], 1)
        self.assertEqual(d["state"]["rules"], [])
        sc = wait_step(3, 10)
        self.assertEqual(len(sc["rules"]), 1)
        _, loss = ping("client-a", X, 5, 0.1, wait=1)
        self.assertEqual(loss, 1.0, "step 3 (drop) not applied after the skipped steps")
        wait_idle()
        steps = events_since(self.t_start, "scenario.step")
        self.assertEqual([e["step_action"] for e in steps], ["wifi_kick", "conditions", "outage"])
        self.assertIs(steps[0].get("skipped"), True, steps[0])
        self.assertIn("Wi-Fi", steps[0]["error"])
        self.assertIs(steps[1].get("skipped"), True, steps[1])
        self.assertIsNone(steps[2].get("skipped"))
        # A run-time target is not added to a router-wide step; it is to the others.
        self.assertNotIn("target", steps[0]["body"])
        self.assertEqual(steps[2]["body"]["target"], {"devices": [A]})
        self.assertEqual(events_since(self.t_start, "scenario.stop"), [])
        self.assertEqual(len(events_since(self.t_start, "scenario.finish")), 1)

    def test_failing_step_stops_the_scenario(self):
        self.put("t_fail", {"steps": [
            {"action": "conditions", "body": {"latency_ms": 100}, "hold_s": 2},
            {"action": "wifi_kick", "body": {"mac": "all"}, "hold_s": 5},
            {"action": "outage", "body": {"mode": "drop"}, "hold_s": 5}]})
        self.run_sc("t_fail")
        wait_idle(10)
        stops = events_since(self.t_start, "scenario.stop")
        self.assertEqual([(e["reason"], e["step"]) for e in stops], [("error", 2)], stops)
        self.assertIn("Wi-Fi", stops[0]["error"])
        self.assertEqual(status()["rules"], [])
        self.assertFalse(netsim_present(), kernel_state())
        # A failing first step: the run itself answers 500 step_failed and nothing stays applied.
        self.put("t_fail1", {"steps": [{"action": "wifi_restart", "hold_s": 2}]})
        d = self.run_sc("t_fail1", expect=500)
        self.assertEqual(d["error"]["code"], "step_failed", d)
        self.assertIsNone(status()["scenario"])


if __name__ == "__main__":
    unittest.main(verbosity=2)

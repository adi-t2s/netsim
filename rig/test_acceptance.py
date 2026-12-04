#!/usr/bin/env python3
"""netsim phase 1 acceptance tests (spec section 8), run against the Docker rig.

Measurements are taken from the client containers with ping, iperf3 and curl, through a
real OpenWrt router running netsim. Nothing is mocked.

Run: make test   (or: rig/rig.sh up && python3 rig/test_acceptance.py -v)
"""
import json
import math
import os
import re
import statistics
import subprocess
import threading
import time
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
ENV = dict(os.environ, PATH=os.path.expanduser("~/.orbstack/bin") + ":" + os.environ.get("PATH", ""))
API = "http://192.168.8.1:8080/api/v1"
A, B = "192.168.8.10", "192.168.8.11"
X, Y = "10.0.0.10", "10.0.0.11"


def token():
    with open(os.path.join(HERE, ".token")) as f:
        return f.read().strip()


def dx(node, cmd, timeout=180):
    """Run a shell command in a rig container. Returns (exit code, stdout+stderr)."""
    p = subprocess.run(["docker", "exec", f"netsim-{node}", "sh", "-c", cmd],
                       capture_output=True, text=True, timeout=timeout, env=ENV)
    return p.returncode, p.stdout + p.stderr


def api(method, path, body=None, auth=True, node="client-a", source=None, timeout=20):
    """Call the netsim API from a client. Returns (http status, parsed JSON or raw text)."""
    args = ["curl", "-s", "-m", str(timeout), "-X", method, "-w", "\\n%{http_code}"]
    if auth:
        args += ["-H", f"Authorization: Bearer {token()}"]
    if source:
        args += ["-H", f"X-Netsim-Source: {source}"]
    if body is not None:
        args += ["-H", "Content-Type: application/json", "-d", json.dumps(body)]
    args.append(API + path)
    p = subprocess.run(["docker", "exec", f"netsim-{node}"] + args, capture_output=True, text=True,
                       timeout=timeout + 10, env=ENV)
    out, _, code = p.stdout.rpartition("\n")
    try:
        data = json.loads(out) if out.strip() else None
    except json.JSONDecodeError:
        data = out
    return int(code or 0), data


def ping(node, dst, count, interval=0.05, wait=2):
    """Return (rtts in ms, loss fraction)."""
    _, out = dx(node, f"ping -n -c {count} -i {interval} -W {wait} {dst}", timeout=count * interval + 120)
    rtts = [float(m) for m in re.findall(r"time=([0-9.]+) ms", out)]
    m = re.search(r"(\d+) packets transmitted, (\d+) received", out)
    sent, recv = (int(m.group(1)), int(m.group(2))) if m else (count, len(rtts))
    return rtts, 1 - recv / sent


def iperf(node, dst, reverse=False, udp_kbit=None, seconds=6):
    """Return the receiver-side throughput in kbit/s."""
    cmd = f"iperf3 -c {dst} -t {seconds} -J"
    if reverse:
        cmd += " -R"
    if udp_kbit:
        cmd += f" -u -b {int(udp_kbit)}k -l {UDP_PAYLOAD}"
    for attempt in range(4):
        p = subprocess.run(["docker", "exec", f"netsim-{node}", "sh", "-c", cmd], capture_output=True,
                           text=True, timeout=seconds + 60, env=ENV)
        out = p.stdout
        j, _ = json.JSONDecoder().raw_decode(out[out.index("{"):])
        if j.get("error") and attempt < 3:      # server busy or restarting between tests
            time.sleep(2)
            continue
        break
    if j.get("error"):
        raise AssertionError("iperf3: " + j["error"])
    end = j["end"]
    s = end.get("sum_received") or end.get("sum")
    if udp_kbit:
        # Bytes received over the time the sender ran. The receiver's own interval also counts the
        # wait for the last delayed packets, which at low rates and high latency understates the rate.
        return s["bytes"] * 8 / 1000.0 / seconds
    return s["bits_per_second"] / 1000.0


UDP_PAYLOAD = 1200
UDP_WIRE = UDP_PAYLOAD + 8 + 20 + 14   # the cap counts UDP, IP and Ethernet headers too


def payload_rate(cap_kbit):
    return cap_kbit * UDP_PAYLOAD / UDP_WIRE


def kernel_state():
    _, out = dx("router", "tc qdisc show dev br-lan; tc qdisc show dev ifb-netsim 2>/dev/null; "
                          "nft list table inet netsim 2>/dev/null; ip link show ifb-netsim 2>/dev/null")
    return out


def netsim_present():
    s = kernel_state()
    return bool(re.search(r"htb|netem|ingress|table inet netsim|ifb-netsim", s))


def baseline_rtt(dst=X, node="client-a"):
    rtts, _ = ping(node, dst, 20, 0.02)
    return statistics.mean(rtts)


def binom_tol(p, n, rel):
    """Allowed deviation for a measured loss rate: the spec's relative tolerance or 3 sigma, whichever is larger."""
    return max(rel * p, 3 * math.sqrt(max(p * (1 - p), 1e-9) / n))


class Base(unittest.TestCase):
    def setUp(self):
        code, _ = api("POST", "/reset")
        self.assertEqual(code, 200)
        self.assertFalse(netsim_present(), "kernel state left after reset:\n" + kernel_state())

    def tearDown(self):
        api("POST", "/reset")

    def apply(self, path, body, expect=200):
        code, data = api("POST", path, body)
        self.assertEqual(code, expect, data)
        return data


class T01Access(Base):
    def test_health_without_token(self):
        code, data = api("GET", "/health", auth=False)
        self.assertEqual(code, 200)
        self.assertEqual(data["status"], "ok")

    def test_no_token_401_everywhere(self):
        routes = [("GET", "/status"), ("GET", "/devices"), ("GET", "/presets"), ("PUT", "/presets/x"),
                  ("DELETE", "/presets/x"), ("POST", "/conditions"), ("POST", "/outage"), ("POST", "/block"),
                  ("POST", "/dns"), ("POST", "/uplink"), ("POST", "/wifi/kick"), ("POST", "/wifi/txpower"),
                  ("GET", "/rules"), ("DELETE", "/rules/r-1"), ("GET", "/scenarios"), ("PUT", "/scenarios/x"),
                  ("POST", "/scenarios/x/run"), ("POST", "/scenarios/stop"), ("POST", "/reset"), ("GET", "/log")]
        for m, p in routes:
            code, _ = api(m, p, body={} if m in ("POST", "PUT") else None, auth=False)
            self.assertEqual(code, 401, f"{m} {p}")
        code, _ = api("GET", "/status", auth=False, node="client-b")
        self.assertEqual(code, 401)

    def test_api_not_reachable_from_wan(self):
        # S8: the API listens on the LAN address only, and fw4 rejects WAN input.
        rc, _ = dx("server-x", "curl -s -m 3 http://10.0.0.1:8080/api/v1/health")
        self.assertNotEqual(rc, 0)
        dx("server-x", "ip route replace 192.168.8.0/24 via 10.0.0.1")
        try:
            rc, _ = dx("server-x", "curl -s -m 3 http://192.168.8.1:8080/api/v1/health")
            self.assertNotEqual(rc, 0)
        finally:
            dx("server-x", "ip route del 192.168.8.0/24 via 10.0.0.1")


class T02Validation(Base):
    def test_bad_input_changes_nothing(self):
        self.apply("/conditions", {"latency_ms": 50, "duration_s": 60})
        before = kernel_state()
        bad = [
            ("/conditions", {"latency_ms": "lots"}),
            ("/conditions", {"latency": 50}),
            ("/conditions", {"preset": "nope"}),
            ("/conditions", {"latency_ms": 10, "target": {"devices": ["not-an-ip"]}}),
            ("/conditions", {"latency_ms": 10, "target": {"dest": "bad dest!"}}),
            ("/conditions", {"latency_ms": 10, "hold": "yes"}),
            ("/outage", {"mode": "explode"}),
            ("/outage", {"mode": "flap", "up_s": 2}),
            ("/block", {"dest": "10.0.0.10", "mode": "maybe"}),
            ("/block", {"dest": "10.0.0.10; rm -rf /"}),
            ("/block", {"dest": "10.0.0.10", "port": 70000}),
            ("/block", {}),
        ]
        for path, body in bad:
            code, data = api("POST", path, body)
            self.assertTrue(400 <= code < 500, f"{path} {body} -> {code} {data}")
            self.assertIn("error", data)
            self.assertIn("code", data["error"])
        code, _ = api("POST", "/conditions", None)
        self.assertTrue(400 <= code < 500)
        # Malformed JSON
        rc, out = dx("client-a", f"curl -s -w '%{{http_code}}' -X POST -H 'Authorization: Bearer {token()}' -d '{{bad' {API}/conditions")
        self.assertTrue(out.endswith("400"), out)
        self.assertEqual(kernel_state(), before)

    def test_clamping_reported(self):
        d = self.apply("/conditions", {"latency_ms": 99999, "loss_pct": 150, "duration_s": 99999})
        self.assertEqual(d["applied"]["latency_ms"], 10000)
        self.assertEqual(d["applied"]["loss_pct"], 100)
        self.assertIn("latency_ms", d["clamped"])
        self.assertIn("duration_s", d["clamped"])

    def test_change_returns_full_state(self):
        d = self.apply("/conditions", {"preset": "poor_4g", "overrides": {"loss_pct": 5},
                                       "target": {"devices": [A]}, "duration_s": 120})
        self.assertRegex(d["id"], r"^r-\d+$")
        self.assertEqual(d["applied"]["down_kbit"], 4000)
        self.assertEqual(d["applied"]["loss_pct"], 5)
        self.assertEqual(d["target"]["devices"], [A])
        self.assertRegex(d["expires_at"], r"^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{3}Z$")
        self.assertEqual(d["state"]["rules"][0]["id"], d["id"])


class T03LinkQuality(Base):
    def test_latency_200ms(self):
        base = baseline_rtt()
        self.apply("/conditions", {"latency_ms": 200, "duration_s": 120})
        rtts, _ = ping("client-a", X, 50, 0.05)
        rise = statistics.mean(rtts) - base
        self.assertAlmostEqual(rise, 200, delta=20, msg=f"mean rise {rise:.1f} ms")

    def test_jitter_50ms(self):
        self.apply("/conditions", {"latency_ms": 200, "jitter_ms": 50, "duration_s": 120})
        rtts, _ = ping("client-a", X, 300, 0.02)
        sd = statistics.stdev(rtts)
        self.assertTrue(25 <= sd <= 75, f"stdev {sd:.1f} ms")

    def test_loss_10pct(self):
        self.apply("/conditions", {"loss_pct": 10, "duration_s": 120})
        _, loss = ping("client-a", X, 2000, 0.005, wait=1)
        self.assertTrue(0.07 <= loss <= 0.13, f"loss {loss:.3f}")

    def test_bandwidth_1mbit_down_500k_up(self):
        # UDP offered at 120% of the cap measures the shaper itself; TCP goodput also depends on TCP.
        self.apply("/conditions", {"down_kbit": 1000, "up_kbit": 500, "duration_s": 120})
        down = iperf("client-a", X, reverse=True, udp_kbit=1200, seconds=8)
        up = iperf("client-a", X, udp_kbit=600, seconds=8)
        self.assertAlmostEqual(down, payload_rate(1000), delta=150, msg=f"down {down:.0f} kbit/s")
        self.assertAlmostEqual(up, payload_rate(500), delta=75, msg=f"up {up:.0f} kbit/s")


class T04Presets(Base):
    def check_preset(self, name):
        _, data = api("GET", "/presets")
        p = data["presets"][name]
        base = baseline_rtt()
        d = self.apply("/conditions", {"preset": name, "duration_s": 300})
        a = d["applied"]
        n = 400
        rtts, loss = ping("client-a", X, n, 0.02, wait=max(3, int(a["latency_ms"] / 1000 * 3) + 2))
        msg = f"{name}: "
        # latency: mean rise within 10% (plus 3 ms for timer granularity at small values)
        rise = statistics.mean(rtts) - base
        self.assertAlmostEqual(rise, p["latency_ms"], delta=0.1 * p["latency_ms"] + 3, msg=msg + f"latency rise {rise:.1f}")
        # jitter: per-direction delay varies within +/- jitter_ms, so RTT stdev is jitter * sqrt(2/3);
        # the spec's band for 50 ms is 25-75 ms, i.e. 0.5x to 1.5x
        if p.get("jitter_ms", 0) > 0:
            sd = statistics.stdev(rtts)
            self.assertTrue(0.5 * p["jitter_ms"] <= sd <= 1.5 * p["jitter_ms"], msg + f"jitter stdev {sd:.1f}")
        # loss: spec tolerance is +/-30% relative (10% -> 7-13%); 3 sigma for small samples
        L = p.get("loss_pct", 0) / 100
        self.assertLessEqual(abs(loss - L), binom_tol(L, n, 0.3) + 0.002, msg + f"loss {loss:.3f} vs {L}")
        # bandwidth: UDP at 120% of the cap, receiver rate vs cap minus that direction's loss, within 15%
        for direction, rev in (("down", True), ("up", False)):
            cap = p.get(f"{direction}_kbit", 0)
            if not cap:
                continue
            got = iperf("client-a", X, reverse=rev, udp_kbit=cap * 1.2, seconds=8 if cap >= 200 else 25)
            # netem drops before the cap, so offered load above the cap still fills it
            want = payload_rate(min(cap, cap * 1.2 * (1 - a[f"{direction}_loss_pct"] / 100)))
            self.assertAlmostEqual(got, want, delta=0.15 * want, msg=msg + f"{direction} {got:.0f} vs {want:.0f} kbit/s")

    def test_good_4g(self): self.check_preset("good_4g")
    def test_poor_4g(self): self.check_preset("poor_4g")
    def test_3g(self): self.check_preset("3g")
    def test_2g_edge(self): self.check_preset("2g_edge")
    # Open question for the user: this preset's jitter (+/-120 ms per direction) is larger than its
    # one-way delay (40 ms). netem cannot delay by less than zero, so the mean rise is ~100 ms, not
    # 80 ms within 10%. Either the preset values change or the spec's tolerance does.
    @unittest.expectedFailure
    def test_congested_wifi(self): self.check_preset("congested_wifi")
    def test_satellite(self): self.check_preset("satellite")
    def test_lossy(self): self.check_preset("lossy")
    def test_brownout(self): self.check_preset("brownout")

    def test_custom_preset_crud(self):
        code, _ = api("PUT", "/presets/till_wifi", {"down_kbit": 2000, "latency_ms": 100, "description": "shop wifi"})
        self.assertEqual(code, 200)
        _, data = api("GET", "/presets")
        self.assertFalse(data["presets"]["till_wifi"]["builtin"])
        d = self.apply("/conditions", {"preset": "till_wifi", "duration_s": 30})
        self.assertEqual(d["applied"]["down_kbit"], 2000)
        self.assertEqual(api("DELETE", "/presets/till_wifi")[0], 200)
        self.assertEqual(api("DELETE", "/presets/till_wifi")[0], 404)
        self.assertEqual(api("DELETE", "/presets/good_4g")[0], 409)
        self.assertEqual(api("PUT", "/presets/good_4g", {"latency_ms": 1})[0], 409)


class T05Targeting(Base):
    def test_per_device(self):
        base_b = baseline_rtt(node="client-b")
        self.apply("/conditions", {"latency_ms": 200, "target": {"devices": [A]}, "duration_s": 120})
        res = {}
        t = threading.Thread(target=lambda: res.setdefault("b", ping("client-b", X, 40, 0.05)))
        t.start()
        ra, _ = ping("client-a", X, 40, 0.05)
        t.join()
        self.assertAlmostEqual(statistics.mean(ra), 200, delta=25)
        self.assertLess(statistics.mean(res["b"][0]) - base_b, 5)

    def test_per_device_by_mac(self):
        _, out = dx("client-a", "cat /sys/class/net/eth0/address")
        mac = out.strip()
        d = self.apply("/conditions", {"latency_ms": 200, "target": {"devices": [mac]}, "duration_s": 120})
        self.assertNotIn("warning", d)
        ra, _ = ping("client-a", X, 20, 0.05)
        rb, _ = ping("client-b", X, 20, 0.05)
        self.assertAlmostEqual(statistics.mean(ra), 200, delta=25)
        self.assertLess(statistics.mean(rb), 10)

    def test_per_destination(self):
        base_y = baseline_rtt(Y)
        self.apply("/conditions", {"latency_ms": 200, "target": {"dest": X}, "duration_s": 120})
        rx, _ = ping("client-a", X, 30, 0.05)
        ry, _ = ping("client-a", Y, 30, 0.05)
        self.assertAlmostEqual(statistics.mean(rx), 200, delta=25)
        self.assertLess(statistics.mean(ry) - base_y, 5)

    def test_two_targets_at_once(self):
        self.apply("/conditions", {"latency_ms": 100, "duration_s": 120})
        self.apply("/conditions", {"latency_ms": 300, "target": {"devices": [B]}, "duration_s": 120})
        ra, _ = ping("client-a", X, 20, 0.05)
        rb, _ = ping("client-b", X, 20, 0.05)
        self.assertAlmostEqual(statistics.mean(ra), 100, delta=15)
        self.assertAlmostEqual(statistics.mean(rb), 300, delta=35)

    def test_devices_list(self):
        dx("client-a", f"ping -c1 -W1 {X}")
        dx("client-b", f"ping -c1 -W1 {X}")
        code, data = api("GET", "/devices")
        self.assertEqual(code, 200)
        ips = {d["ip"]: d for d in data["devices"]}
        self.assertIn(A, ips)
        self.assertIn(B, ips)
        self.assertRegex(ips[A]["mac"], r"^([0-9a-f]{2}:){5}[0-9a-f]{2}$")
        self.assertEqual(ips[A]["connection"], "wired")


class T06Outages(Base):
    def test_full_drop_10s_api_stays_up(self):
        d = self.apply("/outage", {"mode": "drop", "duration_s": 10})
        t0 = time.time()
        api_codes = []

        def poll():
            while time.time() - t0 < 9:
                api_codes.append(api("GET", "/status", node="client-b", timeout=3)[0])
                time.sleep(0.5)
        th = threading.Thread(target=poll)
        th.start()
        rtts, loss = ping("client-a", X, 80, 0.1, wait=1)   # ~8 s inside the window
        th.join()
        self.assertEqual(loss, 1.0, f"{len(rtts)} pings got through")
        self.assertTrue(api_codes and all(c == 200 for c in api_codes), api_codes)
        # the router's nft counters saw the dropped packets
        _, st = api("GET", "/status")
        self.assertGreater(st["rules"][0]["counters"]["nft_packets"], 0)
        # and the outage reverts on its own
        time.sleep(max(0, 10 - (time.time() - t0)) + 2)
        _, loss = ping("client-a", X, 5, 0.1)
        self.assertEqual(loss, 0)

    def test_dhcp_and_arp_survive_drop_and_brownout(self):
        # S2
        for body in ({"mode": "drop", "duration_s": 60}, {"mode": "brownout", "duration_s": 60}):
            api("POST", "/reset")
            self.apply("/outage", body)
            rc, out = dx("client-b", "udhcpc -i eth0 -n -q -f -s /bin/true -t 3 -T 2", timeout=30)
            self.assertEqual(rc, 0, f"{body['mode']}: {out}")
            dx("client-a", f"ip neigh flush dev eth0")
            rc, out = dx("client-a", "arping -c 2 -w 3 -I eth0 192.168.8.1")
            self.assertEqual(rc, 0, f"{body['mode']}: {out}")

    def test_api_fast_during_brownout(self):
        # S1: brownout is 50 kbit/s, 1500 ms latency, 10% loss; the API must not be affected.
        self.apply("/outage", {"mode": "brownout", "duration_s": 60})
        times = []
        for _ in range(10):
            t = time.time()
            code, _ = api("GET", "/status", timeout=5)
            times.append(time.time() - t)
            self.assertEqual(code, 200)
        self.assertLess(statistics.median(times), 0.5, times)

    def test_flap(self):
        self.apply("/outage", {"mode": "flap", "up_s": 2, "down_s": 2, "duration_s": 12})
        # 0-2 s down, 2-4 up, 4-6 down, 6-8 up ...
        _, out = dx("client-a", f"ping -n -i 0.2 -c 40 -W 1 -D {X}", timeout=60)
        got = len(re.findall(r"time=", out))
        self.assertTrue(12 <= got <= 28, f"{got} of 40 replies; expected about half")
        _, log = api("GET", "/log")
        phases = [e for e in log["events"] if e["action"] == "outage.phase"]
        self.assertGreaterEqual(len(phases), 3)

    def test_random_outages(self):
        self.apply("/outage", {"mode": "random", "min_s": 1, "max_s": 2, "avg_interval_s": 3, "duration_s": 20})
        time.sleep(15)
        _, log = api("GET", "/log")
        downs = [e for e in log["events"] if e["action"] == "outage.phase" and e["phase"] == "down"]
        self.assertGreaterEqual(len(downs), 2, downs)


class T07Blocks(Base):
    def test_blackhole(self):
        self.apply("/block", {"dest": X, "mode": "blackhole", "duration_s": 60})
        t = time.time()
        rc, _ = dx("client-a", f"curl -s -m 3 http://{X}/")
        self.assertEqual(rc, 28)                       # timeout
        self.assertGreater(time.time() - t, 2.5)
        rc, _ = dx("client-a", f"curl -s -m 3 http://{Y}/")
        self.assertEqual(rc, 0)

    def test_refuse(self):
        self.apply("/block", {"dest": X, "mode": "refuse", "duration_s": 60})
        t = time.time()
        rc, _ = dx("client-a", f"curl -s -m 5 http://{X}/")
        elapsed = time.time() - t
        self.assertEqual(rc, 7)                        # connection refused
        self.assertLess(elapsed, 1.0)

    def test_block_domain_and_port(self):
        d = self.apply("/block", {"dest": "x.netsim.lab", "port": 80, "proto": "tcp", "mode": "refuse", "duration_s": 60})
        self.assertEqual(d["resolved"], [X])
        self.assertEqual(dx("client-a", "curl -s -m 3 http://x.netsim.lab/")[0], 7)
        self.assertEqual(dx("client-a", f"ping -c 2 -W 1 {X}")[0], 0)   # other ports still work
        self.assertEqual(dx("client-a", "curl -s -m 3 http://y.netsim.lab/")[0], 0)

    def test_block_per_device(self):
        self.apply("/block", {"dest": X, "mode": "refuse", "target": {"devices": [A]}, "duration_s": 60})
        self.assertEqual(dx("client-a", f"curl -s -m 3 http://{X}/")[0], 7)
        self.assertEqual(dx("client-b", f"curl -s -m 3 http://{X}/")[0], 0)

    def test_kill_established(self):
        proc = subprocess.Popen(["docker", "exec", "netsim-client-a", "curl", "-s", "-o", "/dev/null",
                                 "--limit-rate", "200k", "-m", "30", f"http://{X}/big.bin"], env=ENV)
        time.sleep(2)
        d = self.apply("/block", {"dest": X, "mode": "kill_established", "duration_s": 30})
        self.assertGreaterEqual(d["flows_marked"], 1)
        try:
            rc = proc.wait(timeout=10)
        except subprocess.TimeoutExpired:
            proc.kill()
            self.fail("open download was not aborted")
        self.assertIn(rc, (56, 18, 52), f"curl exit {rc}")   # connection reset / partial
        rc, _ = dx("client-a", f"curl -s -m 5 -o /dev/null http://{X}/index.html")
        self.assertEqual(rc, 0, "a new connection should work")


class T08Safety(Base):
    def test_auto_revert(self):
        d = self.apply("/conditions", {"latency_ms": 200, "duration_s": 4})
        self.assertTrue(netsim_present())
        time.sleep(4)
        deadline = time.time() + 2
        while time.time() < deadline and netsim_present():
            time.sleep(0.2)
        self.assertFalse(netsim_present(), "not reverted within 2 s of the deadline")
        rtts, _ = ping("client-a", X, 10, 0.05)
        self.assertLess(statistics.mean(rtts), 10)
        _, log = api("GET", "/log")
        self.assertTrue(any(e["action"] == "rule.expired" and e["rule"] == d["id"] for e in log["events"]))

    def test_reset_fast_and_idempotent(self):
        self.apply("/conditions", {"preset": "3g", "duration_s": 300})
        self.apply("/conditions", {"latency_ms": 50, "target": {"devices": [B]}, "duration_s": 300})
        self.apply("/block", {"dest": Y, "duration_s": 300})
        self.apply("/outage", {"mode": "flap", "up_s": 5, "down_s": 5, "duration_s": 300})
        t = time.time()
        code, d = api("POST", "/reset")
        self.assertEqual(code, 200)
        self.assertLess(time.time() - t, 2.0)
        self.assertEqual(d["state"]["rules"], [])
        self.assertFalse(netsim_present(), kernel_state())
        for _ in range(3):
            self.assertEqual(api("POST", "/reset")[0], 200)

    def test_hold_has_no_deadline(self):
        d = self.apply("/conditions", {"latency_ms": 10, "hold": True})
        self.assertIsNone(d["expires_at"])
        _, st = api("GET", "/status")
        self.assertIsNone(st["rules"][0]["remaining_s"])

    def test_remove_one_rule(self):
        r1 = self.apply("/conditions", {"latency_ms": 200, "target": {"devices": [A]}, "duration_s": 120})
        self.apply("/conditions", {"latency_ms": 200, "target": {"devices": [B]}, "duration_s": 120})
        self.assertEqual(api("DELETE", f"/rules/{r1['id']}")[0], 200)
        self.assertEqual(api("DELETE", f"/rules/{r1['id']}")[0], 404)
        ra, _ = ping("client-a", X, 10, 0.05)
        rb, _ = ping("client-b", X, 10, 0.05)
        self.assertLess(statistics.mean(ra), 10)
        self.assertAlmostEqual(statistics.mean(rb), 200, delta=25)

    def test_controller_killed(self):
        # S4: procd restarts a dead controller, which starts from a clean network.
        self.apply("/conditions", {"latency_ms": 200, "duration_s": 300})
        dx("router", "kill -9 $(pgrep -f /usr/sbin/netsimd)")
        t = time.time()
        while time.time() - t < 10 and netsim_present():
            time.sleep(0.25)
        self.assertFalse(netsim_present(), "network not clean within 10 s")
        while time.time() - t < 15 and api("GET", "/health", auth=False)[1].get("status") != "ok":
            time.sleep(0.5)
        self.assertEqual(api("GET", "/health", auth=False)[1]["status"], "ok")

    def test_controller_hung_watchdog(self):
        # S4: if the controller hangs, the watchdog clears the network after 10 s.
        self.apply("/conditions", {"latency_ms": 200, "duration_s": 300})
        _, pid = dx("router", "pgrep -f /usr/sbin/netsimd")
        pid = pid.split()[0]
        dx("router", f"kill -STOP {pid}")
        try:
            t = time.time()
            while time.time() - t < 16 and netsim_present():
                time.sleep(0.5)
            cleared_after = time.time() - t
            self.assertFalse(netsim_present(), "watchdog did not clear the network")
            self.assertGreater(cleared_after, 8)
        finally:
            dx("router", f"kill -CONT {pid}")
        # the controller is restarted so its state matches the kernel
        t = time.time()
        while time.time() - t < 15:
            code, st = api("GET", "/status", timeout=3)
            if code == 200 and st["rules"] == []:
                break
            time.sleep(0.5)
        self.assertEqual(st["rules"], [])

    def test_event_log(self):
        since = api("GET", "/status")[1]["time"]
        time.sleep(0.01)
        d = self.apply("/conditions", {"latency_ms": 10, "duration_s": 30})
        api("POST", "/reset", source="mcp")
        _, log = api("GET", "/log?since=" + since)
        ev = log["events"]
        self.assertEqual(ev[0]["action"], "conditions.apply")
        self.assertEqual(ev[0]["source"], "api")
        self.assertEqual(ev[0]["rule"], d["id"])
        self.assertEqual(ev[0]["applied"]["latency_ms"], 10)
        self.assertRegex(ev[0]["ts"], r"^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{3}Z$")
        self.assertEqual(ev[-1]["action"], "reset")
        self.assertEqual(ev[-1]["source"], "mcp")

    def test_status_counters(self):
        d = self.apply("/conditions", {"latency_ms": 20, "loss_pct": 20, "duration_s": 60})
        ping("client-a", X, 100, 0.01, wait=1)
        _, st = api("GET", "/status")
        c = st["rules"][0]["counters"]
        self.assertGreater(c["down"]["sent_packets"], 50)
        self.assertGreater(c["up"]["sent_packets"], 50)
        self.assertGreater(c["up"]["dropped"] + c["down"]["dropped"], 5)
        self.assertGreater(st["rules"][0]["remaining_s"], 0)

    def test_idle_baseline_overhead(self):
        # N2: with no rule active, netsim installs nothing in the kernel, and throughput matches
        # the router with netsim stopped.
        self.assertFalse(netsim_present())
        def tput():
            return statistics.median(iperf("client-a", X, seconds=3) for _ in range(3))
        with_netsim = tput()
        dx("router", "/etc/init.d/netsim stop")
        try:
            without = tput()
        finally:
            dx("router", "/etc/init.d/netsim start")
            for _ in range(30):
                if api("GET", "/health", auth=False)[0] == 200:
                    break
                time.sleep(0.5)
        self.assertGreater(with_netsim, 0.95 * without, f"{with_netsim:.0f} vs {without:.0f} kbit/s")


def mac_of(node):
    _, out = dx(node, "cat /sys/class/net/eth0/address")
    return out.strip().lower()


def wait_health(seconds=20):
    t = time.time()
    while time.time() - t < seconds:
        code, data = api("GET", "/health", auth=False, timeout=3)
        if code == 200 and isinstance(data, dict) and data.get("status") == "ok":
            return True
        time.sleep(0.5)
    return False


def rule_view(rule_id):
    _, st = api("GET", "/status")
    return next((r for r in st["rules"] if r["id"] == rule_id), None)


def log_events(action):
    _, log = api("GET", "/log")
    return [e for e in log["events"] if e["action"] == action]


class T09Phase2(Base):
    """Phase 2 API additions: PATCH /rules/{id}, device names, labels, repeated kill_established."""

    def test_new_endpoints_need_token(self):
        for m, p, b in (("PATCH", "/rules/r-1", {"hold": True}), ("PUT", "/devices/aa:bb:cc:dd:ee:ff", {"name": "x"}),
                        ("DELETE", "/devices/aa:bb:cc:dd:ee:ff", None)):
            self.assertEqual(api(m, p, body=b, auth=False)[0], 401, f"{m} {p}")

    def test_patch_extends_rule(self):
        base = baseline_rtt()
        d = self.apply("/conditions", {"latency_ms": 200, "duration_s": 4})
        rid = d["id"]
        code, p = api("PATCH", f"/rules/{rid}", {"duration_s": 20})
        self.assertEqual(code, 200, p)
        self.assertEqual(p["id"], rid)
        self.assertFalse(p["hold"])
        self.assertGreater(p["expires_at"], d["expires_at"])
        self.assertEqual(p["state"]["rules"][0]["id"], rid)
        time.sleep(6)   # past the old deadline
        self.assertTrue(netsim_present(), "rule expired at its old deadline")
        rtts, _ = ping("client-a", X, 10, 0.05)
        self.assertAlmostEqual(statistics.mean(rtts) - base, 200, delta=25)
        self.assertGreater(rule_view(rid)["remaining_s"], 10)
        ev = log_events("rule.extend")
        self.assertEqual(ev[-1]["rule"], rid)
        self.assertFalse(ev[-1]["hold"])

        # hold: no deadline
        code, p = api("PATCH", f"/rules/{rid}", {"hold": True})
        self.assertEqual(code, 200, p)
        self.assertTrue(p["hold"])
        self.assertIsNone(p["expires_at"])
        self.assertIsNone(rule_view(rid)["remaining_s"])

        # bad bodies change nothing
        for body in ({}, {"duration_s": "x"}, {"hold": "yes"}, {"hold": False}, {"hold": True, "duration_s": 5},
                     {"duration_s": 10, "extra": 1}, {"duration_s": None}):
            code, e = api("PATCH", f"/rules/{rid}", body)
            self.assertEqual(code, 400, f"{body} -> {code} {e}")
            self.assertIn("error", e)
        self.assertIsNone(rule_view(rid)["expires_at"])
        self.assertEqual(api("PATCH", "/rules/r-99999", {"duration_s": 10})[0], 404)
        self.assertEqual(api("PUT", f"/rules/{rid}", {"duration_s": 10})[0], 405)

        # a short deadline from a held rule: removed within 2 s of it (S3)
        code, p = api("PATCH", f"/rules/{rid}", {"duration_s": 2})
        self.assertEqual(code, 200, p)
        time.sleep(2)
        t = time.time()
        while time.time() - t < 2 and netsim_present():
            time.sleep(0.2)
        self.assertFalse(netsim_present(), "not reverted within 2 s of the new deadline")
        self.assertTrue(any(e["action"] == "rule.expired" and e["rule"] == rid for e in api("GET", "/log")[1]["events"]))

    def test_patch_continues_flap(self):
        d = self.apply("/outage", {"mode": "flap", "up_s": 1, "down_s": 1, "duration_s": 3})
        code, _ = api("PATCH", f"/rules/{d['id']}", {"duration_s": 12})
        self.assertEqual(code, 200)
        time.sleep(8)
        self.assertIsNotNone(rule_view(d["id"]), "flap rule expired at its old deadline")
        phases = [e for e in log_events("outage.phase") if e["rule"] == d["id"]]
        self.assertGreaterEqual(len(phases), 5, phases)

    def test_device_names(self):
        mac = mac_of("client-a")
        try:
            r = self.apply("/conditions", {"latency_ms": 10, "target": {"devices": [A]}, "duration_s": 120})
            code, d = api("PUT", "/devices/" + mac.upper(), {"name": "Till 2"})
            self.assertEqual(code, 200, d)
            self.assertEqual(d, {"mac": mac, "name": "Till 2"})
            self.assertIsNotNone(rule_view(r["id"]), "naming a device must not restart the controller")
            dx("client-a", f"ping -c1 -W1 {X}")
            dx("client-b", f"ping -c1 -W1 {X}")
            _, devs = api("GET", "/devices")
            by_mac = {x["mac"]: x for x in devs["devices"]}
            self.assertEqual(by_mac[mac]["name"], "Till 2")
            self.assertIn(B, [x["ip"] for x in devs["devices"] if x["name"] is None])
            self.assertEqual(rule_view(r["id"])["device_names"], {A: "Till 2"})
            # names in log events of new rules, by IP and by MAC
            r2 = self.apply("/block", {"dest": Y, "target": {"devices": [mac, B]}, "duration_s": 60})
            self.assertEqual(r2["device_names"], {mac: "Till 2"})
            ev = [e for e in log_events("block.start") if e["rule"] == r2["id"]][0]
            self.assertEqual(ev["device_names"], {mac: "Till 2"})
            self.assertEqual(log_events("device.name")[-1]["name"], "Till 2")

            # invalid input: 4xx, nothing changes
            _, before = dx("router", "uci show netsim")
            for path, body in (("/devices/" + mac, {"name": 'say "hi"'}), ("/devices/" + mac, {"name": "back\\slash"}),
                               ("/devices/" + mac, {"name": "it's"}), ("/devices/" + mac, {"name": "x" * 33}),
                               ("/devices/" + mac, {"name": ""}), ("/devices/" + mac, {"name": "   "}),
                               ("/devices/" + mac, {"name": 5}), ("/devices/" + mac, {"name": "a\nb"}),
                               ("/devices/" + mac, {}), ("/devices/" + mac, {"name": "ok", "x": 1}),
                               ("/devices/not-a-mac", {"name": "ok"}), ("/devices/aa:bb:cc:dd:ee", {"name": "ok"}),
                               ("/devices/aa:bb:cc:dd:ee:ff;reboot", {"name": "ok"})):
                code, e = api("PUT", path, body)
                self.assertTrue(400 <= code < 500, f"{path} {body} -> {code} {e}")
            self.assertEqual(api("DELETE", "/devices/zz:zz:zz:zz:zz:zz")[0], 400)
            self.assertEqual(dx("router", "uci show netsim")[1], before)
            self.assertEqual(api("PUT", "/devices/" + mac, {"name": "x" * 32})[0], 200)
            self.assertEqual(api("PUT", "/devices/" + mac, {"name": "Café 2"})[0], 200)

            # names are configuration: they survive a controller restart (active rules do not, S5)
            dx("router", "/etc/init.d/netsim restart")
            self.assertTrue(wait_health(), "controller did not come back")
            _, devs = api("GET", "/devices")
            self.assertEqual({x["mac"]: x for x in devs["devices"]}[mac]["name"], "Café 2")
            _, cfg = dx("router", "uci show netsim | grep -c '=device$'")
            self.assertEqual(cfg.strip(), "1")

            code, d = api("DELETE", "/devices/" + mac)
            self.assertEqual(code, 200, d)
            self.assertEqual(d, {"mac": mac, "name": None})
            self.assertEqual(api("DELETE", "/devices/" + mac)[0], 404)
            _, devs = api("GET", "/devices")
            self.assertIsNone({x["mac"]: x for x in devs["devices"]}[mac]["name"])
            self.assertEqual(dx("router", "uci show netsim | grep -c '=device$'")[1].strip(), "0")
        finally:
            api("DELETE", "/devices/" + mac)

    def test_labels(self):
        rules = [
            ("/conditions", {"latency_ms": 10, "duration_s": 60, "label": "slow till"}, "conditions.apply"),
            ("/outage", {"mode": "brownout", "target": {"devices": [B]}, "duration_s": 60, "label": "brownout B"}, "outage.start"),
            ("/block", {"dest": Y, "mode": "refuse", "duration_s": 60, "label": "no payments ü"}, "block.start"),
        ]
        for path, body, action in rules:
            d = self.apply(path, body)
            self.assertEqual(d["label"], body["label"])
            self.assertEqual(rule_view(d["id"])["label"], body["label"])
            ev = [e for e in log_events(action) if e["rule"] == d["id"]][0]
            self.assertEqual(ev["label"], body["label"])
        d = self.apply("/conditions", {"latency_ms": 10, "duration_s": 60})
        self.assertIsNone(rule_view(d["id"])["label"])
        count = len(api("GET", "/status")[1]["rules"])
        for label in ("", "x" * 65, 5, "line\nbreak", "tab\there", "   ", ["a"]):
            for path, body, _ in rules:
                code, e = api("POST", path, dict(body, label=label))
                self.assertEqual(code, 400, f"{path} label={label!r} -> {code} {e}")
        self.assertEqual(len(api("GET", "/status")[1]["rules"]), count)
        self.apply("/conditions", {"latency_ms": 10, "duration_s": 60, "label": "x" * 64})

    def test_kill_established_repeat(self):
        # bad input first
        for body in ({"dest": X, "mode": "refuse", "repeat_every_s": 10}, {"dest": X, "mode": "kill_established", "repeat_every_s": "5"},
                     {"mode": "kill_established", "repeat_every_s": 10}):
            code, e = api("POST", "/block", body)
            self.assertEqual(code, 400, f"{body} -> {code} {e}")
        self.assertEqual(api("GET", "/status")[1]["rules"], [])
        d = self.apply("/block", {"dest": X, "mode": "kill_established", "repeat_every_s": 1, "duration_s": 10})
        self.assertIn("repeat_every_s", d["clamped"])
        self.assertEqual(rule_view(d["id"])["params"]["repeat_every_s"], 5)
        api("POST", "/reset")

        def download(dst):
            return subprocess.Popen(["docker", "exec", "netsim-client-a", "curl", "-s", "-o", "/dev/null",
                                     "--limit-rate", "200k", "-m", "40", f"http://{dst}/big.bin"], env=ENV)

        first = download(X)
        time.sleep(2)
        every = 5
        d = self.apply("/block", {"dest": "0.0.0.0/0", "mode": "kill_established", "repeat_every_s": every,
                                  "duration_s": 40, "label": "flaky backend"})
        t_cut = time.time()
        self.assertGreaterEqual(d["flows_marked"], 1)
        self.assertEqual(rule_view(d["id"])["params"]["repeat_every_s"], every)
        try:
            rc = first.wait(timeout=5)
        except subprocess.TimeoutExpired:
            first.kill()
            self.fail("open download was not cut")
        self.assertIn(rc, (56, 18, 52), f"curl exit {rc}")
        # new connections work between cuts, to any destination
        for dst in (X, Y):
            rc, _ = dx("client-a", f"curl -s -m 3 -o /dev/null http://{dst}/index.html")
            self.assertEqual(rc, 0, f"new connection to {dst} failed")
        # the API itself is never cut (S1)
        self.assertEqual(api("GET", "/status")[0], 200)

        # a download opened after the first cut is cut by a later one, within repeat_every_s + 2 s
        second = download(Y)
        t_start = time.time()
        try:
            rc = second.wait(timeout=every + 2)
        except subprocess.TimeoutExpired:
            second.kill()
            self.fail("download opened after the first cut was not cut again")
        lived = time.time() - t_start
        self.assertIn(rc, (56, 18, 52), f"curl exit {rc}")
        self.assertGreater(lived, 0.5, "the second download should run until the next cut, not fail at once")
        cuts = [e for e in log_events("block.cut") if e["rule"] == d["id"]]
        self.assertGreaterEqual(len(cuts), 1)
        self.assertTrue(all(e["flows_marked"] >= 1 for e in cuts), cuts)
        self.assertEqual(cuts[0]["label"], "flaky backend")
        # idle cycles (nothing open) log nothing
        n = len(cuts)
        time.sleep(every + 1)
        self.assertEqual(len([e for e in log_events("block.cut") if e["rule"] == d["id"]]), n)
        self.assertLess(time.time() - t_cut, 40)


def ping_df(node, dst, size, count=3):
    """Pings of `size` payload bytes (IP packet = size + 28) with Don't Fragment set. Returns replies received."""
    _, out = dx(node, f"ping -n -c {count} -i 0.2 -W 1 -M do -s {size} {dst}", timeout=30)
    return len(re.findall(r"time=", out))


def wait_phase(rule_id, phase, timeout):
    """Wait until the rule is in `phase`; returns the rule view."""
    t = time.time()
    while time.time() - t < timeout:
        r = rule_view(rule_id)
        if r and r["phase"] == phase:
            return r
        time.sleep(0.2)
    raise AssertionError(f"rule {rule_id} not in phase {phase} within {timeout} s: {rule_view(rule_id)}")


class T30LargePackets(Base):
    """POST /outage mode large_packets: packets over max_bytes vanish (path-MTU black hole)."""

    def test_baseline_big_packets_pass(self):
        self.assertEqual(ping_df("client-a", X, 1450), 3, "the rig path should carry 1478-byte packets")

    def test_default_1400_boundary(self):
        d = self.apply("/outage", {"mode": "large_packets", "duration_s": 60})
        self.assertEqual(rule_view(d["id"])["params"], {"max_bytes": 1400})
        self.assertEqual(rule_view(d["id"])["mode"], "large_packets")
        self.assertEqual(ping_df("client-a", X, 1200), 3, "small packets must pass")
        self.assertEqual(ping_df("client-a", X, 1372), 3, "a 1400-byte packet must pass")
        self.assertEqual(ping_df("client-a", X, 1373), 0, "a 1401-byte packet must be dropped")
        self.assertEqual(ping_df("client-a", X, 1450), 0, "a 1478-byte packet must be dropped")
        _, st = api("GET", "/status")
        self.assertGreater(st["rules"][0]["counters"]["nft_packets"], 0)

    def test_small_requests_work_big_transfers_stall(self):
        self.apply("/outage", {"mode": "large_packets", "max_bytes": 1200, "duration_s": 60})
        self.assertEqual(ping_df("client-a", X, 1100), 3)
        self.assertEqual(ping_df("client-a", X, 1300), 0)
        rc, out = dx("client-a", f"curl -s -m 5 http://{X}/index.html")
        self.assertEqual((rc, out.strip()), (0, "ok"), "a small request must work")
        # Download: the server's full-size segments vanish, so the transfer stalls (curl times out).
        rc, out = dx("client-a", f"curl -s -m 5 -o /dev/null -w '%{{size_download}}' http://{X}/big.bin")
        self.assertEqual(rc, 28, f"big download did not stall: rc {rc}, {out} bytes")
        self.assertLess(int(out.strip() or 0), 1_000_000, out)
        # Upload: the client's own full-size segments vanish too (iperf3's control messages are small and work;
        # its data stream stalls, so it either times out or receives next to nothing).
        rc, out = dx("client-a", f"timeout 20 iperf3 -c {X} -t 3 -J", timeout=60)
        rate = None
        try:
            j, _ = json.JSONDecoder().raw_decode(out[out.index("{"):])
            rate = j["end"]["sum_received"]["bits_per_second"] / 1000.0
        except (ValueError, KeyError):
            pass
        self.assertTrue(rc != 0 or (rate is not None and rate < 100), f"big upload did not stall: rc {rc}, {rate} kbit/s")
        # Name lookups through the router are not affected; nor is the API (S1), whose answer is > 1200 bytes.
        self.assertEqual(dx("client-a", "dig +time=2 +tries=1 @192.168.8.1 x.netsim.lab | grep -c 'status: NOERROR'")[1].strip(), "1")
        code, st = api("GET", "/status")
        self.assertEqual(code, 200)
        self.assertGreater(len(json.dumps(st)), 1200)

    def test_per_device_and_revert(self):
        self.apply("/outage", {"mode": "large_packets", "target": {"devices": [A]}, "duration_s": 3})
        t0 = time.time()
        self.assertEqual(ping_df("client-a", X, 1450, 2), 0)
        self.assertEqual(ping_df("client-b", X, 1450, 2), 2, "client-b is not targeted")
        time.sleep(max(0, 3 + 2 - (time.time() - t0)))
        self.assertEqual(api("GET", "/rules")[1]["rules"], [])
        self.assertEqual(ping_df("client-a", X, 1450, 2), 2, "not reverted")

    def test_validation(self):
        for body, field in [({"mode": "large_packets", "max_bytes": "big"}, "max_bytes"),
                            ({"mode": "drop", "max_bytes": 1200}, "max_bytes"),
                            ({"mode": "large_packets", "down_s": 5}, "down_s")]:
            code, e = api("POST", "/outage", body)
            self.assertEqual(code, 400, f"{body} -> {e}")
            self.assertEqual(e["error"]["field"], field, e)
        self.assertEqual(api("GET", "/rules")[1]["rules"], [])
        for given, got in ((100, 576), (9000, 1480)):
            d = self.apply("/outage", {"mode": "large_packets", "max_bytes": given, "duration_s": 30})
            self.assertIn("max_bytes", d["clamped"])
            self.assertEqual(rule_view(d["id"])["params"]["max_bytes"], got)
            api("POST", "/reset")


class T31BlockOnOff(Base):
    """POST /block with down_s and up_s: blocked, reachable, blocked... starting blocked."""

    def test_validation(self):
        for body, field in [({"dest": X, "down_s": 3}, "up_s"),
                            ({"dest": X, "up_s": 3}, "down_s"),
                            ({"dest": X, "mode": "kill_established", "down_s": 3, "up_s": 3}, "down_s"),
                            ({"dest": X, "down_s": "3", "up_s": 3}, "down_s")]:
            code, e = api("POST", "/block", body)
            self.assertEqual(code, 400, f"{body} -> {e}")
            self.assertEqual(e["error"]["field"], field, e)
        self.assertEqual(api("GET", "/rules")[1]["rules"], [])
        d = self.apply("/block", {"dest": X, "down_s": 0, "up_s": 99999, "duration_s": 30})
        self.assertEqual(sorted(d["clamped"]), ["down_s", "up_s"])
        r = rule_view(d["id"])
        self.assertEqual((r["params"]["down_s"], r["params"]["up_s"]), (1, 3600))

    def test_on_and_off(self):
        d = self.apply("/block", {"dest": X, "mode": "refuse", "down_s": 3, "up_s": 3, "duration_s": 30,
                                  "label": "flaky backend"})
        r = rule_view(d["id"])
        self.assertEqual((r["kind"], r["mode"], r["phase"]), ("block", "refuse", "down"))
        self.assertEqual((r["params"]["down_s"], r["params"]["up_s"]), (3, 3))
        self.assertTrue(0 < r["phase_remaining_s"] <= 3, r)
        for cycle in range(2):
            # Blocked: refused at once. Other destinations always work.
            self.assertEqual(dx("client-a", f"curl -s -m 2 -o /dev/null http://{X}/")[0], 7, f"cycle {cycle}: not blocked")
            self.assertEqual(dx("client-a", f"curl -s -m 2 -o /dev/null http://{Y}/")[0], 0)
            r = wait_phase(d["id"], "up", 5)
            self.assertEqual(dx("client-a", f"curl -s -m 2 -o /dev/null http://{X}/")[0], 0, f"cycle {cycle}: not reachable")
            wait_phase(d["id"], "down", 5)
        phases = [e for e in log_events("outage.phase") if e["rule"] == d["id"]]
        self.assertGreaterEqual(len(phases), 3, phases)
        self.assertEqual({e["mode"] for e in phases}, {"refuse"})
        self.assertEqual([e["phase"] for e in phases[:3]], ["up", "down", "up"])
        # The API is never blocked (S1), whatever the phase.
        self.assertEqual(api("GET", "/status")[0], 200)

    def test_blackhole_per_device_and_patch(self):
        d = self.apply("/block", {"dest": X, "down_s": 2, "up_s": 30, "target": {"devices": [A]}, "duration_s": 20})
        self.assertEqual(dx("client-a", f"curl -s -m 2 -o /dev/null http://{X}/")[0], 28)
        self.assertEqual(dx("client-b", f"curl -s -m 2 -o /dev/null http://{X}/")[0], 0)
        wait_phase(d["id"], "up", 5)
        self.assertEqual(dx("client-a", f"curl -s -m 2 -o /dev/null http://{X}/")[0], 0)
        # Extending the rule keeps the cycle going.
        code, _ = api("PATCH", f"/rules/{d['id']}", {"duration_s": 60})
        self.assertEqual(code, 200)
        r = rule_view(d["id"])
        self.assertEqual(r["phase"], "up")
        self.assertGreater(r["phase_remaining_s"], 20)


if __name__ == "__main__":
    unittest.main(verbosity=2)

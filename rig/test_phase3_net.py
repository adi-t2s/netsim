#!/usr/bin/env python3
"""netsim phase 3 network acceptance tests: DNS faults (F12), no-internet Wi-Fi (F13), DoH/DoT blocking (F14),
IP rotation (F33), reserved IPs (F34), MAC targets following a device, and S1/S2/S3/S4/S6/S7 for these.

Runs against the Docker rig: client-a/-b have static IPs, client-c gets its address from the router's DHCP
server (udhcpc as a daemon that applies its leases). Nothing is mocked: dig, curl, ping and udhcpc talk to a
real OpenWrt router running dnsmasq and netsim.

Run: rig/lock.sh bash -c 'rig/rig.sh up && python3 rig/test_phase3_net.py -v; rc=$?; rig/rig.sh down; exit $rc'
"""
import json
import re
import statistics
import time
import unittest

import test_acceptance as ta
from test_acceptance import api, dx, ping, A, B, X, Y

C_NODE = "client-c"
POOL = (100, 249)          # rig/router/etc/config/dhcp: start 100, limit 150


# ---- helpers ------------------------------------------------------------------------------

def dig(node, args, timeout_s=2):
    """Returns (status or 'TIMEOUT', query time in ms or None)."""
    _, out = dx(node, f"dig +time={timeout_s} +tries=1 {args}", timeout=30)
    m = re.search(r"status: ([A-Z]+)", out)
    if not m:
        return ("TIMEOUT" if re.search(r"timed out|no servers could be reached", out) else "ERROR:" + out[-200:]), None
    q = re.search(r"Query time: (\d+) msec", out)
    return m.group(1), int(q.group(1)) if q else None


def c_ip():
    _, out = dx(C_NODE, "ip -4 addr show eth0")
    m = re.search(r"inet (192\.168\.8\.\d+)/", out)
    return m.group(1) if m else None


def c_mac():
    _, out = dx(C_NODE, "cat /sys/class/net/eth0/address")
    return out.strip().lower()


def nudge_c():
    """Make client-c's DHCP client renew now. A real device does this when it reconnects (Wi-Fi roam, cable)."""
    dx(C_NODE, "kill -USR1 $(pidof udhcpc)")


def wait_for(fn, timeout, step=1.0):
    t = time.time()
    while time.time() - t < timeout:
        v = fn()
        if v:
            return v
        time.sleep(step)
    return fn()


def wait_c_ip_change(old, timeout):
    def changed():
        ip = c_ip()
        return ip if ip and ip != old else None
    return wait_for(changed, timeout, 1.0)


def in_pool(ip):
    return ip is not None and ip.startswith("192.168.8.") and POOL[0] <= int(ip.rsplit(".", 1)[1]) <= POOL[1]


def dnsmasq_runtime():
    """netsim's runtime dnsmasq host entries: (any present, hosts file content). The netsim.conf snippet that
    points dnsmasq at the file stays for the boot once written; an empty file is stock behaviour."""
    _, hosts = dx("router", "cat /tmp/dnsmasq*.d/netsim/hosts 2>/dev/null")
    return bool(hosts.strip()), hosts.strip()


def snippet_present():
    _, snip = dx("router", "ls /tmp/dnsmasq*.d/netsim.conf 2>/dev/null")
    return bool(snip.strip())


def dnsmasq_pid():
    _, out = dx("router", "ps w | grep '[d]nsmasq -C' | awk '{print $1}'")
    return out.split()[0] if out.split() else None


def watch_router_dns(seconds, step=0.2):
    """Ask the router for x.netsim.lab repeatedly for `seconds`. Returns the longest run of failed lookups
    in seconds (from the first failure to the next success) and the number of lookups."""
    t_end, worst, fail_since, n = time.time() + seconds, 0.0, None, 0
    while time.time() < t_end:
        t = time.time()
        ok = dig("client-a", "x.netsim.lab", 1)[0] == "NOERROR"
        n += 1
        if ok and fail_since is not None:
            worst, fail_since = max(worst, t - fail_since), None
        elif not ok and fail_since is None:
            fail_since = t
        time.sleep(step)
    if fail_since is not None:
        worst = max(worst, time.time() - fail_since)
    return worst, n


def log_mark():
    """Write a unique marker to the router's syslog; see hosts_read_since(). (Counting matching lines in
    logread doesn't work: logd keeps a small ring buffer, which is full after the other suites, so old
    lines drop out as new ones arrive and the count can stand still.)"""
    mark = f"netsim-test-mark-{time.time_ns()}"
    dx("router", f"logger -t netsim-test {mark}")
    return mark


def since_mark(mark):
    """Router log lines after the marker, plus netsim's runtime dnsmasq files (for failure messages)."""
    _, out = dx("router", "logread")
    i = out.rfind(mark)
    _, files = dx("router", "ls -l --full-time /tmp/dnsmasq*.d/; cat /tmp/dnsmasq*.d/netsim/hosts; date; cat /proc/uptime; "
                            "for p in /proc/[0-9]*; do case \"$(tr '\\0' ' ' < $p/cmdline 2>/dev/null)\" in "
                            "/usr/sbin/dnsmasq*) echo dnsmasq ${p#/proc/} start_ticks $(cut -d' ' -f22 $p/stat);; esac; done; "
                            "logread | grep -E 'netsim|dnsmasq.*(started|exiting)|jail' | tail -40")
    return (out[i:] if i >= 0 else "MARK LOST\n" + out[-3000:]) + "\n--\n" + files


def hosts_read_since(mark):
    """Has dnsmasq (re)read netsim's hosts file since the marker was logged?"""
    _, out = dx("router", "logread")
    i = out.rfind(mark)
    return i >= 0 and re.search(r"read /tmp/dnsmasq[^ ]*/netsim/hosts", out[i:]) is not None


def rotate(test, body):
    """POST /dhcp/rotate, then wait until dnsmasq has (re)read netsim's hosts file (the first rotation
    restarts dnsmasq in the background)."""
    n0 = log_mark()
    d = test.apply("/dhcp/rotate", body)
    test.assertTrue(wait_for(lambda: hosts_read_since(n0), 15, 0.5), "dnsmasq did not load the rotation entries:\n" + since_mark(n0))
    return d


def log_events(action):
    _, d = api("GET", "/log")
    return [e for e in d["events"] if e["action"] == action]


def udhcpc_once(node, tries=3):
    """One DHCP exchange that does not change the node's address. Returns (ok, output)."""
    rc, out = dx(node, f"udhcpc -i eth0 -n -q -f -s /bin/true -t {tries} -T 2", timeout=40)
    return rc == 0, out


class Base(ta.Base):
    def setUp(self):
        super().setUp()
        self.assertEqual(dnsmasq_runtime(), (False, ""), "runtime dnsmasq changes left after reset")


# ---- F12 DNS faults --------------------------------------------------------------------------

class T20DnsFaults(Base):
    def test_baseline(self):
        self.assertEqual(dig("client-a", "x.netsim.lab")[0], "NOERROR")
        self.assertEqual(dig("client-a", "@10.0.0.10 x.netsim.lab")[0], "NOERROR")

    def test_nxdomain_domain_list(self):
        d = self.apply("/dns", {"mode": "nxdomain", "domains": ["x.netsim.lab"], "duration_s": 60})
        self.assertEqual(d["applied"]["domains"], ["x.netsim.lab"])
        self.assertEqual(dig("client-a", "x.netsim.lab")[0], "NXDOMAIN")
        self.assertEqual(dig("client-a", "api.x.netsim.lab")[0], "NXDOMAIN")     # subdomains too
        self.assertEqual(dig("client-a", "y.netsim.lab")[0], "NOERROR")          # other names work
        self.assertEqual(dig("client-a", "backend.netsim.lab")[0], "NOERROR")

    def test_nxdomain_all_names(self):
        self.apply("/dns", {"mode": "nxdomain", "duration_s": 60})
        for n in ("x.netsim.lab", "y.netsim.lab"):
            self.assertEqual(dig("client-a", n)[0], "NXDOMAIN")

    def test_servfail(self):
        self.apply("/dns", {"mode": "servfail", "duration_s": 60})
        self.assertEqual(dig("client-a", "x.netsim.lab")[0], "SERVFAIL")
        api("POST", "/reset")
        self.apply("/dns", {"mode": "servfail", "domains": ["y.netsim.lab"], "duration_s": 60})
        self.assertEqual(dig("client-a", "y.netsim.lab")[0], "SERVFAIL")
        self.assertEqual(dig("client-a", "x.netsim.lab")[0], "NOERROR")

    def test_timeout_all_names(self):
        self.apply("/dns", {"mode": "timeout", "duration_s": 60})
        t = time.time()
        self.assertEqual(dig("client-a", "x.netsim.lab", timeout_s=2)[0], "TIMEOUT")
        self.assertGreaterEqual(time.time() - t, 1.9)
        # dropped by nft in table inet netsim
        _, st = api("GET", "/status")
        self.assertGreater(st["rules"][0]["counters"]["nft_packets"], 0)

    def test_timeout_domain_list(self):
        self.apply("/dns", {"mode": "timeout", "domains": ["x.netsim.lab"], "duration_s": 60})
        self.assertEqual(dig("client-a", "x.netsim.lab")[0], "TIMEOUT")
        self.assertEqual(dig("client-a", "y.netsim.lab")[0], "NOERROR")

    def test_slow(self):
        base = [dig("client-a", "y.netsim.lab")[1] for _ in range(3)]
        self.assertLess(max(base), 100, base)
        d = self.apply("/dns", {"mode": "slow", "delay_ms": 800, "duration_s": 60})
        self.assertEqual(d["applied"]["delay_ms"], 800)
        times = []
        for _ in range(5):
            st, q = dig("client-a", "y.netsim.lab", timeout_s=4)
            self.assertEqual(st, "NOERROR")       # a real answer, late
            times.append(q)
        self.assertAlmostEqual(statistics.median(times), 800, delta=120)

    def test_slow_domain_list(self):
        self.apply("/dns", {"mode": "slow", "delay_ms": 1000, "domains": ["x.netsim.lab"], "duration_s": 60})
        st, q = dig("client-a", "x.netsim.lab", timeout_s=4)
        self.assertEqual(st, "NOERROR")
        self.assertGreaterEqual(q, 950)
        st, q = dig("client-a", "y.netsim.lab")
        self.assertLess(q, 100)

    def test_per_device(self):
        self.apply("/dns", {"mode": "nxdomain", "target": {"devices": [B]}, "duration_s": 60})
        self.assertEqual(dig("client-b", "x.netsim.lab")[0], "NXDOMAIN")
        self.assertEqual(dig("client-a", "x.netsim.lab")[0], "NOERROR")

    def test_outside_resolver_does_not_bypass(self):
        # Plain DNS to another resolver is redirected to the router, so the fault applies there too.
        self.apply("/dns", {"mode": "nxdomain", "domains": ["x.netsim.lab"], "duration_s": 60})
        self.assertEqual(dig("client-a", "@10.0.0.10 x.netsim.lab")[0], "NXDOMAIN")
        self.assertEqual(dig("client-a", "@10.0.0.10 y.netsim.lab")[0], "NOERROR")
        # DNS over TCP is refused while the fault is active (the responder answers UDP only)
        self.assertNotEqual(dig("client-a", "+tcp @10.0.0.10 x.netsim.lab")[0], "NOERROR")
        api("POST", "/reset")
        self.apply("/dns", {"mode": "timeout", "duration_s": 60})
        self.assertEqual(dig("client-a", "@10.0.0.10 y.netsim.lab")[0], "TIMEOUT")

    def test_fixed_source_port_follows_rule_changes(self):
        # The redirect is NAT, fixed per flow; a client reusing its source port must still see each change.
        q = "-b 192.168.8.10#40053 x.netsim.lab"
        self.assertEqual(dig("client-a", q)[0], "NOERROR")
        self.apply("/dns", {"mode": "nxdomain", "duration_s": 60})
        self.assertEqual(dig("client-a", q)[0], "NXDOMAIN")
        api("POST", "/reset")
        self.assertEqual(dig("client-a", q)[0], "NOERROR")
        self.apply("/dns", {"mode": "servfail", "duration_s": 60})
        self.assertEqual(dig("client-a", q)[0], "SERVFAIL")
        d = self.apply("/dns", {"mode": "nxdomain", "duration_s": 60})   # newer rule wins
        self.assertEqual(dig("client-a", q)[0], "NXDOMAIN")
        api("DELETE", f"/rules/{d['id']}")
        self.assertEqual(dig("client-a", q)[0], "SERVFAIL")

    def test_rule_lifecycle_auto_revert_and_log(self):
        d = self.apply("/dns", {"mode": "nxdomain", "duration_s": 3, "label": "dns down"})
        _, st = api("GET", "/status")
        r = [x for x in st["rules"] if x["id"] == d["id"]][0]
        self.assertEqual((r["kind"], r["mode"], r["label"]), ("dns", "nxdomain", "dns down"))
        self.assertEqual(dig("client-a", "x.netsim.lab")[0], "NXDOMAIN")
        time.sleep(3 + 2)
        self.assertEqual(dig("client-a", "x.netsim.lab")[0], "NOERROR")
        self.assertFalse(ta.netsim_present(), ta.kernel_state())
        _, out = dx("router", "grep -c ':14EA ' /proc/net/udp || true")   # 5354 = 0x14EA
        self.assertEqual(out.strip(), "0", "fault responder still listening")
        self.assertTrue(any(e["rule"] == d["id"] for e in log_events("dns.start")))
        self.assertTrue(any(e["rule"] == d["id"] for e in log_events("rule.expired")))

    def test_delete_and_reset(self):
        d = self.apply("/dns", {"mode": "servfail", "hold": True})
        self.assertIsNone(d["expires_at"])
        self.assertEqual(api("DELETE", f"/rules/{d['id']}")[0], 200)
        self.assertEqual(dig("client-a", "x.netsim.lab")[0], "NOERROR")
        self.apply("/dns", {"mode": "timeout", "duration_s": 60})
        self.apply("/dns", {"mode": "slow", "delay_ms": 500, "domains": ["y.netsim.lab"], "block_doh": True, "duration_s": 60})
        t = time.time()
        code, _ = api("POST", "/reset")
        self.assertEqual(code, 200)
        self.assertLess(time.time() - t, 2.0)
        self.assertFalse(ta.netsim_present(), ta.kernel_state())
        st, q = dig("client-a", "y.netsim.lab")
        self.assertEqual(st, "NOERROR")
        self.assertLess(q, 100)

    def test_api_unaffected_during_dns_faults(self):
        # S1
        self.apply("/dns", {"mode": "timeout", "duration_s": 60})
        self.apply("/dns", {"mode": "nxdomain", "domains": ["x.netsim.lab"], "block_doh": True, "duration_s": 60})
        times = []
        for _ in range(5):
            t = time.time()
            code, _ = api("GET", "/status", timeout=5)
            times.append(time.time() - t)
            self.assertEqual(code, 200)
        self.assertLess(statistics.median(times), 0.5, times)
        self.assertEqual(api("GET", "/health", auth=False)[0], 200)

    def test_bad_input_changes_nothing(self):
        bad = [{}, {"mode": "nope"}, {"mode": "nxdomain", "delay_ms": 5}, {"mode": "slow", "delay_ms": "x"},
               {"mode": "nxdomain", "domains": ["not a domain"]}, {"mode": "nxdomain", "domains": []},
               {"mode": "nxdomain", "block_doh": "yes"}, {"mode": "nxdomain", "target": {"dest": "1.2.3.4"}},
               {"mode": "nxdomain", "extra": 1}, {"mode": "nxdomain", "duration_s": "5"},
               {"mode": "nxdomain", "fail_pct": "x"}, {"mode": "nxdomain", "sticky": True},
               {"mode": "nxdomain", "fail_pct": 30, "sticky": "yes"}]
        for body in bad:
            code, d = api("POST", "/dns", body)
            self.assertEqual(code, 400, (body, d))
            self.assertIn("error", d)
        self.assertFalse(ta.netsim_present())
        code, d = api("POST", "/dns", {"mode": "slow", "delay_ms": 999999, "duration_s": 60})
        self.assertEqual(code, 200)
        self.assertEqual(d["applied"]["delay_ms"], 30000)
        self.assertIn("delay_ms", d["clamped"])
        code, d = api("POST", "/dns", {"mode": "servfail", "fail_pct": 150, "duration_s": 60})
        self.assertEqual(code, 200, d)
        self.assertEqual((d["applied"]["fail_pct"], d["applied"]["sticky"]), (99, False))
        self.assertIn("fail_pct", d["clamped"])

    # ---- fail_pct / sticky: flaky DNS ----

    @staticmethod
    def statuses(names, repeat=1):
        """Look up each name `repeat` times from client-a in one go. Returns [(name, status), ...]."""
        script = "for n in %s; do for i in $(seq %d); do echo \"$n $(dig +time=2 +tries=1 $n | " \
                 "grep -o 'status: [A-Z]*' | cut -d' ' -f2)\"; done; done" % (" ".join(names), repeat)
        _, out = dx("client-a", script, timeout=300)
        res = []
        for line in out.strip().splitlines():
            name, _, st = line.strip().partition(" ")
            res.append((name, st.strip() or "TIMEOUT"))      # no status line: the lookup timed out
        return res

    def test_fail_pct_fails_that_share_of_lookups(self):
        d = self.apply("/dns", {"mode": "servfail", "fail_pct": 50, "duration_s": 120})
        self.assertEqual((d["applied"]["fail_pct"], d["applied"]["sticky"]), (50, False))
        res = [st for _, st in self.statuses(["x.netsim.lab"], 200)]
        self.assertEqual(len(res), 200)
        fails, ok = res.count("SERVFAIL"), res.count("NOERROR")
        self.assertEqual(fails + ok, 200, res)
        # Binomial(200, 0.5): sd 7.1; 68..132 is +-4.5 sd (a false alarm about once in 150,000 runs).
        self.assertTrue(68 <= fails <= 132, f"{fails}/200 failed with fail_pct 50")

    def test_fail_pct_with_domains_and_timeout_for_every_name(self):
        self.apply("/dns", {"mode": "nxdomain", "domains": ["x.netsim.lab"], "fail_pct": 50, "duration_s": 120})
        res = [st for _, st in self.statuses(["x.netsim.lab"], 40)]
        self.assertTrue(5 <= res.count("NXDOMAIN") <= 35, res)
        self.assertEqual(res.count("NXDOMAIN") + res.count("NOERROR"), 40, res)
        self.assertEqual({st for _, st in self.statuses(["y.netsim.lab"], 10)}, {"NOERROR"})   # not listed
        api("POST", "/reset")
        # timeout for every name with fail_pct goes through the responder (not an nft drop of all queries)
        self.apply("/dns", {"mode": "timeout", "fail_pct": 50, "duration_s": 120})
        _, nft = dx("router", "nft list table inet netsim")
        self.assertIn("redirect to :", nft)
        res = [st for _, st in self.statuses(["x.netsim.lab"], 30)]
        self.assertTrue(3 <= res.count("TIMEOUT") <= 27, res)
        self.assertEqual(res.count("TIMEOUT") + res.count("NOERROR"), 30, res)

    def test_sticky_decides_per_name(self):
        # The rig's upstream refuses these made-up names (REFUSED); the fault is SERVFAIL, so the two differ.
        names = [f"n{i}.netsim.lab" for i in range(40)]
        self.apply("/dns", {"mode": "servfail", "fail_pct": 50, "sticky": True, "duration_s": 300})
        res = self.statuses(names, 3)
        self.assertEqual(len(res), 120)
        per = {}
        for n, st in res:
            per.setdefault(n, set()).add(st)
        mixed = [n for n, sts in per.items() if len(sts) != 1]
        self.assertEqual(mixed, [], f"sticky names changed answers: {per}")
        failing = [n for n, sts in per.items() if sts == {"SERVFAIL"}]
        self.assertTrue(8 <= len(failing) <= 32, f"{len(failing)}/40 names fail with fail_pct 50")
        # A new rule draws a new seed: a different set of names (2^-40 chance of the same set).
        api("POST", "/reset")
        self.apply("/dns", {"mode": "servfail", "fail_pct": 50, "sticky": True, "duration_s": 300})
        failing2 = [n for n, st in self.statuses(names) if st == "SERVFAIL"]
        self.assertNotEqual(sorted(failing2), sorted(failing))


# ---- F14 DoH / DoT ----------------------------------------------------------------------------

class T21DohDot(Base):
    """1.1.1.1 (on the DoH list) is put on server-y for this test, with listeners on 443 and 853."""

    @classmethod
    def setUpClass(cls):
        dx("server-y", "ip addr add 1.1.1.1/32 dev eth0 2>/dev/null; httpd -p 443 -h /srv/www; httpd -p 853 -h /srv/www")
        dx("server-x", "httpd -p 853 -h /srv/www")
        dx("router", "ip route replace 1.1.1.1/32 via 10.0.0.11")

    @classmethod
    def tearDownClass(cls):
        dx("router", "ip route del 1.1.1.1/32 via 10.0.0.11")
        dx("server-y", "pkill -f 'httpd -p 443'; pkill -f 'httpd -p 853'; ip addr del 1.1.1.1/32 dev eth0")
        dx("server-x", "pkill -f 'httpd -p 853'")

    def reach(self, url):
        rc, _ = dx("client-a", f"curl -s -m 3 -o /dev/null {url}")
        return rc == 0

    def test_blocked_only_when_asked(self):
        urls = ["http://1.1.1.1:443/", "http://10.0.0.10:853/", "http://1.1.1.1:853/"]
        for u in urls:
            self.assertTrue(self.reach(u), "baseline " + u)
        # A DNS fault without block_doh leaves DoH and DoT alone
        self.apply("/dns", {"mode": "nxdomain", "domains": ["x.netsim.lab"], "duration_s": 60})
        for u in urls:
            self.assertTrue(self.reach(u), "without block_doh " + u)
        self.assertNotEqual(dig("client-a", "use-application-dns.net")[0], "NXDOMAIN")
        api("POST", "/reset")
        # With block_doh: DoT (853) to anyone and 443 to the DoH resolvers are refused; other HTTPS-port traffic is not
        self.apply("/dns", {"mode": "nxdomain", "domains": ["x.netsim.lab"], "block_doh": True, "duration_s": 60})
        t = time.time()
        for u in urls:
            self.assertFalse(self.reach(u), "with block_doh " + u)
        self.assertLess(time.time() - t, 3, "TCP should be refused at once, not time out")
        self.assertTrue(self.reach("http://10.0.0.10/"))
        # DoH resolver names and Firefox's canary domain get NXDOMAIN
        self.assertEqual(dig("client-a", "dns.google")[0], "NXDOMAIN")
        self.assertEqual(dig("client-a", "use-application-dns.net")[0], "NXDOMAIN")
        self.assertEqual(dig("client-a", "y.netsim.lab")[0], "NOERROR")

    def test_per_device(self):
        self.apply("/dns", {"mode": "nxdomain", "domains": ["x.netsim.lab"], "block_doh": True,
                            "target": {"devices": [B]}, "duration_s": 60})
        rc, _ = dx("client-b", "curl -s -m 3 -o /dev/null http://1.1.1.1:443/")
        self.assertNotEqual(rc, 0)
        self.assertTrue(self.reach("http://1.1.1.1:443/"))


# ---- F13 no-internet Wi-Fi -----------------------------------------------------------------------

class T22NoInternet(Base):
    def test_default_keeps_lan_dns_and_dhcp(self):
        d = self.apply("/outage", {"mode": "no_internet", "duration_s": 60})
        self.assertEqual(d["applied"]["variant"], "default")
        _, loss = ping("client-a", X, 5, 0.1, wait=1)
        self.assertEqual(loss, 1.0)
        _, loss = ping("client-a", "192.168.8.1", 5, 0.1)
        self.assertEqual(loss, 0)                                  # the router is reachable
        self.assertEqual(dig("client-a", "y.netsim.lab")[0], "NOERROR")   # the router still resolves names
        ok, out = udhcpc_once("client-b")
        self.assertTrue(ok, out)                                   # and still hands out leases
        self.assertEqual(api("GET", "/status")[0], 200)            # S1

    def test_no_dns_variant(self):
        self.apply("/outage", {"mode": "no_internet", "variant": "no_dns", "duration_s": 60})
        self.assertEqual(dig("client-a", "y.netsim.lab")[0], "TIMEOUT")
        ok, out = udhcpc_once("client-b")
        self.assertTrue(ok, out)

    def test_no_dhcp_variant_per_device(self):
        # Deliberate S2 exception: the chosen device gets no DHCP answers; others do.
        self.apply("/outage", {"mode": "no_internet", "variant": "no_dhcp", "target": {"devices": [c_mac()]},
                               "duration_s": 60})
        ok, out = udhcpc_once(C_NODE, tries=2)
        self.assertFalse(ok, out)
        ok, out = udhcpc_once("client-b")
        self.assertTrue(ok, out)
        _, loss = ping("client-b", X, 3, 0.1)
        self.assertEqual(loss, 0)                                  # client-b is not targeted

    def test_per_device_and_bad_variant(self):
        self.apply("/outage", {"mode": "no_internet", "target": {"devices": [B]}, "duration_s": 60})
        _, la = ping("client-a", X, 3, 0.1)
        _, lb = ping("client-b", X, 3, 0.1, wait=1)
        self.assertEqual((la, lb), (0, 1.0))
        code, _ = api("POST", "/outage", {"mode": "no_internet", "variant": "x"})
        self.assertEqual(code, 400)


# ---- S2 ----------------------------------------------------------------------------------------

class T23DhcpDuringImpairments(Base):
    def test_dhcp_works_during_dns_faults_and_loss(self):
        self.apply("/dns", {"mode": "timeout", "duration_s": 60})
        self.apply("/dns", {"mode": "nxdomain", "domains": ["x.netsim.lab"], "block_doh": True, "duration_s": 60})
        self.apply("/conditions", {"loss_pct": 50, "latency_ms": 300, "duration_s": 60})
        for node in ("client-b", C_NODE):
            ok, out = udhcpc_once(node)
            self.assertTrue(ok, f"{node}: {out}")
        dx("client-a", "ip neigh flush dev eth0")
        rc, out = dx("client-a", "arping -c 2 -w 3 -I eth0 192.168.8.1")
        self.assertEqual(rc, 0, out)


# ---- F33 IP rotation and MAC targets --------------------------------------------------------------

class T24Rotation(Base):
    def tearDown(self):
        super().tearDown()
        # Leave client-c with a normal lease for the next test.
        nudge_c()
        wait_for(c_ip, 10)

    def test_rotation_moves_device_and_returns_to_normal_pool(self):
        mac, ip0 = c_mac(), wait_for(c_ip, 10)
        self.assertTrue(in_pool(ip0), ip0)
        n0, t = log_mark(), time.time()
        d = self.apply("/dhcp/rotate", {"target": {"devices": [mac]}, "every_s": 60, "duration_s": 600, "label": "ip churn"})
        self.assertLess(time.time() - t, 2, "the API must not wait for dnsmasq to restart")
        new = d["applied"]["assignments"][mac]
        self.assertNotEqual(new, ip0)
        self.assertTrue(in_pool(new), new)
        self.assertTrue(wait_for(lambda: hosts_read_since(n0), 15, 0.5), "dnsmasq did not load the entries:\n" + since_mark(n0))
        active, hosts = dnsmasq_runtime()
        self.assertTrue(active and snippet_present())
        self.assertIn(f"{mac},{new},2m", hosts)
        # /etc/config/dhcp is not touched by a rotation
        _, uci = dx("router", "uci show dhcp | grep -c \"=host$\" || true")
        self.assertEqual(uci.strip(), "0")
        # First move: at the device's next renewal. Simulate a reconnect so it renews now.
        nudge_c()
        ip1 = wait_c_ip_change(ip0, 15)
        self.assertEqual(ip1, new)
        _, out = dx(C_NODE, "grep -c 'received DHCP NAK' /tmp/udhcpc.log")
        self.assertGreaterEqual(int(out.strip() or 0), 1)
        # Later moves need no help: the lease is now 2 minutes, renewed every 60 s, and the rule rotates every 60 s.
        ip2 = wait_c_ip_change(ip1, 150)
        self.assertIsNotNone(ip2, "no second rotation without a nudge")
        self.assertTrue(in_pool(ip2), ip2)
        ev = [e for e in log_events("dhcp.rotate") if e["rule"] == d["id"]]
        self.assertGreaterEqual(len(ev), 1)
        self.assertEqual(ev[0]["label"], "ip churn")
        # End the rule: runtime entries go at once; the device's next renewal is ACKed with the normal lease time.
        self.assertEqual(api("DELETE", f"/rules/{d['id']}")[0], 200)
        self.assertEqual(dnsmasq_runtime(), (False, ""))
        dx(C_NODE, ": > /tmp/udhcpc.log")
        normal = wait_for(lambda: "lease time 43200" in dx(C_NODE, "cat /tmp/udhcpc.log")[1], 75)
        self.assertTrue(normal, dx(C_NODE, "cat /tmp/udhcpc.log")[1])
        self.assertTrue(in_pool(c_ip()), c_ip())

    def test_mac_targeted_rule_follows_new_ip(self):
        mac, ip0 = c_mac(), wait_for(c_ip, 10)
        base, _ = ping(C_NODE, X, 5, 0.1)
        self.assertLess(statistics.mean(base), 20)
        self.apply("/conditions", {"latency_ms": 200, "target": {"devices": [mac]}, "duration_s": 300})
        rtts, _ = ping(C_NODE, X, 5, 0.1)
        self.assertAlmostEqual(statistics.mean(rtts), 200, delta=30)
        rotate(self, {"target": {"devices": [mac]}, "duration_s": 300})    # once
        nudge_c()
        ip1 = wait_c_ip_change(ip0, 15)
        self.assertIsNotNone(ip1)
        moved = wait_for(lambda: [e for e in log_events("device.moved") if any(ip1 in v for v in e["resolved"].values())], 8)
        self.assertTrue(moved, "controller did not notice the new address")
        rtts, _ = ping(C_NODE, X, 10, 0.1)
        self.assertAlmostEqual(statistics.mean(rtts), 200, delta=30)
        # a device targeted by IP is pinned to its MAC when the rotation starts
        api("POST", "/reset")
        code, d = api("POST", "/dhcp/rotate", {"target": {"devices": [ip1]}, "duration_s": 60})
        self.assertEqual(code, 200, d)
        self.assertIn(mac, d["applied"]["assignments"])

    def test_router_dns_keeps_working_when_rotation_starts(self):
        # Force the slow path: no snippet yet, so dnsmasq has to be restarted to load it (first rotation of a boot).
        dx("router", "for f in /tmp/dnsmasq*.d/netsim.conf; do [ -e $f ] && rm -f $f; done; true")
        self.assertEqual(dig("client-a", "x.netsim.lab")[0], "NOERROR")
        pid0, n0 = dnsmasq_pid(), log_mark()
        self.apply("/dhcp/rotate", {"target": {"devices": [c_mac()]}, "duration_s": 120})
        worst, n = watch_router_dns(6)
        self.assertLessEqual(worst, 1.5, f"router DNS failed for {worst:.1f} s after the rotation started ({n} lookups)")
        self.assertTrue(wait_for(lambda: hosts_read_since(n0), 10, 0.5), "dnsmasq did not load the rotation entries:\n" + since_mark(n0))
        self.assertNotEqual(dnsmasq_pid(), pid0, "dnsmasq was not restarted to load the snippet")
        self.assertTrue(snippet_present())
        # Later rotations (after reset, too) need no restart: SIGHUP re-reads the hosts file.
        self.assertEqual(api("POST", "/reset")[0], 200)
        self.assertTrue(snippet_present(), "the snippet stays for the boot")
        pid1, n1 = dnsmasq_pid(), log_mark()
        self.apply("/dhcp/rotate", {"target": {"devices": [c_mac()]}, "duration_s": 120})
        worst, n = watch_router_dns(3)
        self.assertEqual(worst, 0.0, f"router DNS failed for {worst:.1f} s on a SIGHUP-only rotation")
        self.assertTrue(wait_for(lambda: hosts_read_since(n1), 5, 0.5))
        self.assertEqual(dnsmasq_pid(), pid1, "dnsmasq restarted although the snippet was loaded")

    def test_reset_clears_rotation_fast(self):
        self.apply("/dhcp/rotate", {"every_s": 60, "duration_s": 600})     # all devices with a lease
        self.assertTrue(dnsmasq_runtime()[0])
        t = time.time()
        code, _ = api("POST", "/reset")
        self.assertEqual(code, 200)
        self.assertLess(time.time() - t, 2.0)
        self.assertEqual(dnsmasq_runtime(), (False, ""))
        for _ in range(2):
            self.assertEqual(api("POST", "/reset")[0], 200)

    def test_auto_revert(self):
        t = time.time()
        self.apply("/dhcp/rotate", {"target": {"devices": [c_mac()]}, "duration_s": 8})
        self.assertTrue(dnsmasq_runtime()[0])
        time.sleep(max(0, 8 - (time.time() - t)) + 2)
        self.assertEqual(dnsmasq_runtime(), (False, ""))

    def test_watchdog_clears_rotation(self):
        # S4: a hung controller's runtime dnsmasq entries are cleared by the watchdog.
        self.apply("/dhcp/rotate", {"target": {"devices": [c_mac()]}, "duration_s": 300})
        _, pid = dx("router", "pgrep -f /usr/sbin/netsimd")
        pid = pid.split()[0]
        dx("router", f"kill -STOP {pid}")
        try:
            cleared = wait_for(lambda: dnsmasq_runtime() == (False, ""), 18, 0.5)
            self.assertTrue(cleared, dnsmasq_runtime())
        finally:
            dx("router", f"kill -CONT {pid}")
        wait_for(lambda: api("GET", "/status", timeout=3)[0] == 200, 15)

    def test_bad_input(self):
        for body in [{"every_s": "x"}, {"target": {"dest": "1.2.3.4"}}, {"target": {"devices": ["192.168.8.77"]}},
                     {"foo": 1}, {"hold": "yes"}]:
            code, d = api("POST", "/dhcp/rotate", body)
            self.assertEqual(code, 400, (body, d))
        code, d = api("POST", "/dhcp/rotate", {"target": {"devices": [c_mac()]}, "every_s": 5, "duration_s": 30})
        self.assertEqual(code, 200, d)
        self.assertEqual(d["applied"]["every_s"], 60)
        self.assertIn("every_s", d["clamped"])


# ---- F34 reserved IPs, S7 ------------------------------------------------------------------------

class T25Reservations(Base):
    M1, M2 = "aa:bb:cc:00:00:01", "aa:bb:cc:00:00:02"

    def tearDown(self):
        for m in (self.M1, self.M2, c_mac()):
            api("DELETE", f"/dhcp/reservations/{m}")
        super().tearDown()

    def uci_dhcp(self):
        return dx("router", "uci export dhcp")[1]

    def test_add_conflict_remove(self):
        before = self.uci_dhcp()
        code, d = api("PUT", f"/dhcp/reservations/{self.M1.upper()}", {"ip": "192.168.8.50", "name": "till-2"})
        self.assertEqual(code, 200, d)
        self.assertEqual(d, {"mac": self.M1, "ip": "192.168.8.50", "name": "till-2"})
        _, show = dx("router", "uci show dhcp")
        sec = re.search(r"dhcp\.(@host\[\d+\]|cfg\w+)\.mac='" + self.M1 + "'", show).group(1)
        self.assertIn(f"dhcp.{sec}.netsim='1'", show)
        self.assertIn(f"dhcp.{sec}.ip='192.168.8.50'", show)
        _, conf = dx("router", "cat /var/etc/dnsmasq.conf.*")
        self.assertIn(f"dhcp-host={self.M1},192.168.8.50,till-2", conf)
        _, st = api("GET", "/dhcp")
        self.assertIn({"mac": self.M1, "ip": "192.168.8.50", "name": "till-2"}, st["reservations"])
        self.assertEqual(st["pool"]["start"], "192.168.8.100")
        cases = [
            (self.M2, {"ip": "192.168.8.50"}, 409),          # taken by another reservation
            (self.M2, {"ip": "192.168.8.1"}, 409),           # the router
            (self.M2, {"ip": "10.0.0.5"}, 400),              # outside the LAN subnet
            (self.M2, {"ip": "192.168.8.255"}, 400),         # broadcast
            (self.M2, {"ip": c_ip()}, 409),                  # leased to client-c right now
            (self.M2, {"ip": "192.168.8.51", "name": "bad name"}, 400),
            (self.M2, {"ip": "192.168.8.51", "x": 1}, 400),
            (self.M2, {}, 400),
            ("zz", {"ip": "192.168.8.51"}, 400),
            ("01:00:5e:00:00:01", {"ip": "192.168.8.51"}, 400),   # multicast MAC
        ]
        for mac, body, want in cases:
            code, d = api("PUT", f"/dhcp/reservations/{mac}", body)
            self.assertEqual(code, want, (mac, body, d))
        # update in place
        code, d = api("PUT", f"/dhcp/reservations/{self.M1}", {"ip": "192.168.8.52"})
        self.assertEqual((code, d["name"]), (200, None))
        self.assertEqual(len([r for r in api("GET", "/dhcp")[1]["reservations"] if r["mac"] == self.M1]), 1)
        self.assertEqual(api("DELETE", f"/dhcp/reservations/{self.M1}")[0], 200)
        self.assertEqual(api("DELETE", f"/dhcp/reservations/{self.M1}")[0], 404)
        self.assertEqual(self.uci_dhcp(), before)
        self.assertTrue(any(e["mac"] == self.M1 for e in log_events("dhcp.reserve")))
        self.assertTrue(any(e["mac"] == self.M1 for e in log_events("dhcp.unreserve")))

    def test_reservation_applies_to_device(self):
        mac, ip0 = c_mac(), wait_for(c_ip, 10)
        self.assertEqual(api("PUT", f"/dhcp/reservations/{mac}", {"ip": "192.168.8.60", "name": "kiosk"})[0], 200)
        nudge_c()
        self.assertEqual(wait_c_ip_change(ip0, 15), "192.168.8.60")
        _, st = api("GET", "/dhcp")
        self.assertTrue(any(l["mac"] == mac and l["reserved"] for l in st["leases"]))
        # reserved devices are left alone by a rotation of all devices
        d = self.apply("/dhcp/rotate", {"duration_s": 60})
        self.assertNotIn(mac, d["applied"]["assignments"])
        api("POST", "/reset")
        # removed: the device's next renewal is refused (.60 is outside the pool) and it gets a pool address
        self.assertEqual(api("DELETE", f"/dhcp/reservations/{mac}")[0], 200)
        nudge_c()
        ip2 = wait_c_ip_change("192.168.8.60", 15)
        self.assertTrue(in_pool(ip2), ip2)

    def test_foreign_reservation_is_not_touched(self):
        dx("router", f"uci add dhcp host >/dev/null; uci set dhcp.@host[-1].mac='{self.M2}'; "
                     "uci set dhcp.@host[-1].ip='192.168.8.70'; uci commit dhcp")
        try:
            code, _ = api("PUT", f"/dhcp/reservations/{self.M2}", {"ip": "192.168.8.71"})
            self.assertEqual(code, 409)
            code, _ = api("PUT", f"/dhcp/reservations/{self.M1}", {"ip": "192.168.8.70"})
            self.assertEqual(code, 409)
            self.assertEqual(api("DELETE", f"/dhcp/reservations/{self.M2}")[0], 409)
        finally:
            dx("router", "uci delete dhcp.@host[-1]; uci commit dhcp")

    def test_uninstall_removes_exactly_netsim_reservations(self):
        # S7: netsim-uninstall removes the host sections netsim made and nothing else, in any order
        # (netsim, netsim, foreign, netsim: deleting must not shift onto the foreign section).
        M3, M4 = "aa:bb:cc:00:00:03", "aa:bb:cc:00:00:04"
        before = self.uci_dhcp()
        try:
            self.assertEqual(api("PUT", f"/dhcp/reservations/{self.M1}", {"ip": "192.168.8.50"})[0], 200)
            self.assertEqual(api("PUT", f"/dhcp/reservations/{M3}", {"ip": "192.168.8.52"})[0], 200)
            dx("router", f"uci add dhcp host >/dev/null; uci set dhcp.@host[-1].mac='{self.M2}'; "
                         "uci set dhcp.@host[-1].ip='192.168.8.70'; uci set dhcp.@host[-1].name='printer'; uci commit dhcp")
            self.assertEqual(api("PUT", f"/dhcp/reservations/{M4}", {"ip": "192.168.8.54"})[0], 200)
            rotate(self, {"target": {"devices": [c_mac()]}, "duration_s": 300})
            rc, out = dx("router", "/usr/sbin/netsim-uninstall --keep-files")
            self.assertEqual(rc, 0, out)
            _, show = dx("router", "uci show dhcp")
            self.assertNotIn("netsim", show)
            self.assertEqual(len(re.findall(r"=host$", show, re.M)), 1, show)
            self.assertIn(f"mac='{self.M2}'", show)
            self.assertIn("name='printer'", show)
            dx("router", "uci delete dhcp.@host[-1]; uci commit dhcp")
            self.assertEqual(self.uci_dhcp(), before)
            self.assertEqual(dnsmasq_runtime(), (False, ""))
            self.assertFalse(snippet_present(), "uninstall leaves the dnsmasq snippet")
            self.assertFalse(ta.netsim_present())
        finally:
            dx("router", f"uci -X show dhcp | grep -q \"mac='{self.M2}'\" && "
                         "{ uci delete dhcp.@host[-1]; uci commit dhcp; }; /etc/init.d/dnsmasq reload")
            dx("router", "/etc/init.d/netsim enable; /etc/init.d/netsim start")
            wait_for(lambda: api("GET", "/health", auth=False)[0] == 200, 20)
        for m in (M3, M4):
            api("DELETE", f"/dhcp/reservations/{m}")


class T26Docs(unittest.TestCase):
    def test_new_endpoints_need_token(self):
        for m, p in [("POST", "/dns"), ("GET", "/dhcp"), ("POST", "/dhcp/rotate"),
                     ("PUT", "/dhcp/reservations/aa:bb:cc:dd:ee:ff"), ("DELETE", "/dhcp/reservations/aa:bb:cc:dd:ee:ff")]:
            code, _ = api(m, p, body={} if m in ("POST", "PUT") else None, auth=False)
            self.assertEqual(code, 401, f"{m} {p}")


if __name__ == "__main__":
    unittest.main(verbosity=2)

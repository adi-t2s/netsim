#!/usr/bin/env python3
"""netsim recent lookups (GET /lookups, DELETE /lookups), run against the Docker rig.

Real lookups from the client containers (dig, getent) go to the real dnsmasq on the OpenWrt router; netsim turns
on dnsmasq's query logging with a runtime snippet and reads its log file. Nothing is mocked. Each test uses names
of its own (other suites look up x.netsim.lab all the time, so a fixed name could pass by accident).

Run: rig/lock.sh bash -c 'rig/rig.sh up && python3 rig/test_lookups.py -v; rc=$?; rig/rig.sh down; exit $rc'
"""
import os
import sys
import time
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import test_acceptance as ta  # noqa: E402
from test_acceptance import A, B, api, dx, wait_health  # noqa: E402
from test_phase3_net import log_mark, since_mark, udhcpc_once, wait_for  # noqa: E402

ROUTER = "192.168.8.1"
SEEN_WITHIN_S = 5       # the controller reads dnsmasq's log every 3 s


def unique(tag):
    return f"lk{tag}{time.time_ns() % 10**12}.netsim.lab"


def look_up(node, name):
    """One A lookup through the router's dnsmasq (the answer doesn't matter: dnsmasq logs the query)."""
    dx(node, f"dig +time=2 +tries=1 @{ROUTER} {name}", timeout=30)


def mac_of(node):
    _, out = dx(node, "cat /sys/class/net/eth0/address")
    return out.strip().lower()


def lookups(device=None):
    code, data = api("GET", "/lookups" + (f"?device={device}" if device else ""))
    assert code == 200, (code, data)
    return data


def names_of(data, mac):
    dev = next((d for d in data["devices"] if d["mac"] == mac), None)
    return [x["name"] for x in dev["lookups"]] if dev else []


def wait_seen(mac, name, timeout=SEEN_WITHIN_S + 2):
    """Seconds until name shows under mac in GET /lookups, or None."""
    t = time.time()
    ok = wait_for(lambda: name in names_of(lookups(), mac), timeout, 0.5)
    return (time.time() - t) if ok else None


class Base(ta.Base):
    @classmethod
    def setUpClass(cls):
        cls.mac_a, cls.mac_b = mac_of("client-a"), mac_of("client-b")

    def setUp(self):
        super().setUp()
        # The router learns the clients' MACs from ARP, as for any device that talks to it.
        dx("client-a", f"ping -c 1 -W 1 {ROUTER}")
        dx("client-b", f"ping -c 1 -W 1 {ROUTER}")
        code, data = api("DELETE", "/lookups")
        self.assertEqual((code, data), (200, {"cleared": True}))


class K01Lookups(Base):
    def test_on_by_default_with_runtime_snippet(self):
        d = lookups()
        self.assertTrue(d["enabled"], d)
        self.assertIsInstance(d["note"], str)
        self.assertEqual(d["devices"], [], "DELETE /lookups left devices")
        rc, out = dx("router", "cat /tmp/dnsmasq*.d/netsim-lookups.conf")
        self.assertEqual(rc, 0, out)
        self.assertIn("log-queries", out)
        self.assertIn("log-facility=/var/run/dnsmasq/netsim-lookups.log", out)
        # Runtime only (S11): nothing in /etc/config names it.
        rc, out = dx("router", "grep -rl 'netsim-lookups' /etc/config /etc/dnsmasq.conf 2>/dev/null")
        self.assertEqual(out.strip(), "", out)

    def test_lookup_shows_under_the_device_mac(self):
        name = unique("a")
        look_up("client-a", name)
        took = wait_seen(self.mac_a, name)
        self.assertIsNotNone(took, f"{name} not in GET /lookups after {SEEN_WITHIN_S + 2} s: {lookups()}")
        self.assertLessEqual(took, SEEN_WITHIN_S)
        dev = next(d for d in lookups()["devices"] if d["mac"] == self.mac_a)
        self.assertEqual(dev["ip"], A)
        self.assertIn("name", dev)
        e = next(x for x in dev["lookups"] if x["name"] == name)
        self.assertEqual(e["count"], 1)
        for k in ("first_seen", "last_seen"):
            self.assertRegex(e[k], r"^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{3}Z$")
        # Not under the other device.
        self.assertNotIn(name, names_of(lookups(), self.mac_b))

    def test_getent_through_system_resolver(self):
        # The client's own resolver (resolv.conf -> router), as an app would look a name up.
        _, conf = dx("client-b", "cat /etc/resolv.conf")
        if ROUTER not in conf:
            dx("client-b", f"cp /etc/resolv.conf /tmp/resolv.bak; echo 'nameserver {ROUTER}' > /etc/resolv.conf")
            self.addCleanup(dx, "client-b", "cat /tmp/resolv.bak > /etc/resolv.conf")
        name = unique("g")
        dx("client-b", f"getent hosts {name}")
        self.assertIsNotNone(wait_seen(self.mac_b, name), lookups())
        self.assertNotIn(name, names_of(lookups(), self.mac_a))

    def test_bytes_counted_for_the_name(self):
        rc, _ = dx("router", "test -r /proc/net/nf_conntrack")
        if rc != 0:
            self.skipTest("the rig kernel has no /proc/net/nf_conntrack (CONFIG_NF_CONNTRACK_PROCFS off), which netsim "
                          "reads for bytes; not mocked. Untested on the rig.")
        # x.netsim.lab answers 10.0.0.10 (server-x). Data on client-a's connections to that address after the
        # lookup is counted for the name; client-b's is not counted for client-a.
        look_up("client-a", "x.netsim.lab")
        self.assertIsNotNone(wait_seen(self.mac_a, "x.netsim.lab"), lookups())
        dx("client-a", "curl -s -m 4 --limit-rate 1M -o /dev/null http://10.0.0.10/big.bin", timeout=30)
        dx("client-b", "curl -s -m 2 -o /dev/null http://10.0.0.10/index.html", timeout=30)

        def counted():
            dev = next((d for d in lookups()["devices"] if d["mac"] == self.mac_a), None)
            e = next((x for x in (dev or {}).get("lookups", []) if x["name"] == "x.netsim.lab"), None)
            return e["bytes"] if e and e["bytes"] >= 1_000_000 else None
        b = wait_for(counted, 10, 1)
        self.assertIsNotNone(b, f"download not counted for x.netsim.lab: {lookups()}")
        self.assertLess(b, 10_000_000, "more than the download")
        for d in lookups()["devices"]:
            for e in d["lookups"]:
                self.assertIsInstance(e["bytes"], int, e)

    def test_counts_and_newest_first(self):
        n1, n2 = unique("one"), unique("two")
        look_up("client-a", n1)
        look_up("client-a", n1)
        # Times are when netsim read the lookup (every 3 s), so wait until n1 is in before looking up n2.
        self.assertIsNotNone(wait_seen(self.mac_a, n1), lookups())
        look_up("client-a", n2)
        self.assertIsNotNone(wait_seen(self.mac_a, n2), lookups())
        names = names_of(lookups(), self.mac_a)
        self.assertLess(names.index(n2), names.index(n1), names)
        dev = next(d for d in lookups()["devices"] if d["mac"] == self.mac_a)
        self.assertEqual(next(x for x in dev["lookups"] if x["name"] == n1)["count"], 2)
        # Devices are newest first too.
        nb = unique("b")
        look_up("client-b", nb)
        self.assertIsNotNone(wait_seen(self.mac_b, nb), lookups())
        macs = [d["mac"] for d in lookups()["devices"]]
        self.assertLess(macs.index(self.mac_b), macs.index(self.mac_a), macs)

    def test_device_filter(self):
        na, nb = unique("fa"), unique("fb")
        look_up("client-a", na)
        look_up("client-b", nb)
        self.assertIsNotNone(wait_seen(self.mac_b, nb), lookups())
        self.assertIsNotNone(wait_seen(self.mac_a, na), lookups())
        only = lookups(self.mac_a.upper())
        self.assertEqual([d["mac"] for d in only["devices"]], [self.mac_a], only)
        self.assertEqual(lookups("02:00:5e:10:00:99")["devices"], [])

    def test_reverse_and_local_names_left_out(self):
        marker = unique("m")
        dx("client-a", f"dig +time=2 +tries=1 @{ROUTER} -x 10.0.0.10; "
                       f"dig +time=2 +tries=1 @{ROUTER} somehost.lan; dig +time=2 +tries=1 @{ROUTER} barehost", timeout=30)
        look_up("client-a", marker)
        self.assertIsNotNone(wait_seen(self.mac_a, marker), lookups())
        names = names_of(lookups(), self.mac_a)
        self.assertEqual([n for n in names if n.endswith(".arpa") or n.endswith(".lan") or "." not in n], [], names)

    def test_delete_forgets(self):
        name = unique("d")
        look_up("client-a", name)
        self.assertIsNotNone(wait_seen(self.mac_a, name), lookups())
        code, data = api("DELETE", "/lookups")
        self.assertEqual((code, data), (200, {"cleared": True}))
        self.assertEqual(lookups()["devices"], [])
        code, _ = api("DELETE", "/lookups")       # idempotent
        self.assertEqual(code, 200)

    def test_bad_requests(self):
        for path, method, want in [("/lookups?device=nope", "GET", 400), ("/lookups?device=02:00:5e:10:00", "GET", 400),
                                   ("/lookups", "POST", 405), ("/lookups", "PUT", 405), ("/lookups/x", "GET", 404)]:
            with self.subTest(method=method, path=path):
                code, data = api(method, path, {} if method in ("POST", "PUT") else None)
                self.assertEqual(code, want, data)
                self.assertIsInstance(data["error"]["code"], str, data)
        for method in ("GET", "DELETE"):
            code, _ = api(method, "/lookups", auth=False)
            self.assertEqual(code, 401, method)


class K02Syslog(Base):
    def test_dhcp_messages_still_reach_the_system_log(self):
        """dnsmasq logs to netsim's file now; its DHCP lines must still show in logread, its query lines not."""
        mark = log_mark()
        ok, out = udhcpc_once("client-b")
        self.assertTrue(ok, out)
        name = unique("s")
        look_up("client-a", name)
        self.assertIsNotNone(wait_seen(self.mac_a, name), lookups())
        log = since_mark(mark).split("\n--\n")[0]
        self.assertRegex(log, r"dnsmasq-dhcp.*DHCP(DISCOVER|REQUEST|ACK)", log)
        leaked = [l for l in log.splitlines() if "dnsmasq" in l and (name in l or "query[" in l or " reply " in l
                                                                     or " forwarded " in l or " cached " in l)]
        self.assertEqual(leaked, [], "query-log lines reached the system log")


class K03State(Base):
    def test_not_affected_by_reset_and_impairments(self):
        # POST /reset clears impairments, not the lookup history; lookups keep being collected while impaired.
        n1 = unique("r1")
        look_up("client-a", n1)
        self.assertIsNotNone(wait_seen(self.mac_a, n1), lookups())
        self.apply("/outage", {"mode": "drop", "target": {"devices": [B]}, "duration_s": 30})
        n2 = unique("r2")
        look_up("client-a", n2)
        self.assertIsNotNone(wait_seen(self.mac_a, n2), lookups())
        self.assertEqual(api("POST", "/reset")[0], 200)
        self.assertIn(n1, names_of(lookups(), self.mac_a))

    def test_dns_fault_targets_do_not_show(self):
        # Documented limit: while a DNS fault targets a device, its queries go to netsim's responder.
        self.apply("/dns", {"mode": "nxdomain", "target": {"devices": [A]}, "duration_s": 30})
        na, nb = unique("fa"), unique("fb")
        look_up("client-a", na)
        look_up("client-b", nb)
        self.assertIsNotNone(wait_seen(self.mac_b, nb), lookups())
        self.assertNotIn(na, names_of(lookups(), self.mac_a))

    def test_ram_only_controller_restart_forgets(self):
        # S5: the history lives in the controller's RAM; a restarted controller starts empty and still collects.
        name = unique("c")
        look_up("client-a", name)
        self.assertIsNotNone(wait_seen(self.mac_a, name), lookups())
        dx("router", "/etc/init.d/netsim restart")
        self.assertTrue(wait_health(20), "API did not come back")
        self.assertNotIn(name, names_of(lookups(), self.mac_a))
        n2 = unique("c2")
        look_up("client-a", n2)
        self.assertIsNotNone(wait_seen(self.mac_a, n2, 15), lookups())
        _, out = dx("router", "ls /tmp/dnsmasq*.d/netsim-lookups.conf")
        self.assertIn("netsim-lookups.conf", out)


if __name__ == "__main__":
    unittest.main()

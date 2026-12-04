#!/usr/bin/env python3
"""Acceptance tests for the panel password (POST /login) and netsim-passwd's hash.

Run with the rig up, under the rig lock:
  rig/lock.sh bash -c 'rig/rig.sh up && python3 rig/test_login.py -v; rc=$?; rig/rig.sh down; exit $rc'
The password used here is a random test value made up by the test, never a real one.
"""
import secrets
import subprocess
import unittest

from test_acceptance import ENV, api, dx

SET_HASH = r'''
import * as A from "netsim.auth";
import { stdin } from "fs";
import { cursor } from "uci";
let p = rtrim(stdin.read("line") ?? "", "\n");
let c = cursor();
c.set("netsim", "main", "password_hash", A.make_hash(p));
c.commit("netsim");
'''


def set_password(pw):
    subprocess.run(["docker", "exec", "-i", "netsim-router", "ucode", "-e", SET_HASH], input=pw + "\n",
                   text=True, check=True, capture_output=True, env=ENV)


def clear_password():
    dx("router", "uci -q delete netsim.main.password_hash; uci commit netsim; rm -f /tmp/netsim/login.json")


def login(pw):
    return api("POST", "/login", {"password": pw}, auth=False)


class T11Login(unittest.TestCase):
    def setUp(self):
        clear_password()
        self.pw = "t-" + secrets.token_hex(8)

    def tearDown(self):
        clear_password()

    def test_not_set(self):
        code, data = login("anything")
        self.assertEqual(code, 409, data)
        self.assertEqual(data["error"]["code"], "password_not_set")

    def test_right_password_returns_working_token(self):
        set_password(self.pw)
        code, data = login(self.pw)
        self.assertEqual(code, 200, data)
        tok = data["token"]
        _, real = dx("router", "uci get netsim.main.token")
        self.assertEqual(tok, real.strip())
        # Only a hash is stored, never the password.
        _, cfg = dx("router", "cat /etc/config/netsim")
        self.assertNotIn(self.pw, cfg)
        self.assertRegex(cfg, r"password_hash 'v1\$\d+\$[0-9a-f]{32}\$[0-9a-f]{64}'")

    def test_wrong_password(self):
        set_password(self.pw)
        code, data = login(self.pw + "x")
        self.assertEqual(code, 401, data)
        self.assertEqual(data["error"]["code"], "wrong_password")

    def test_lockout_after_five_wrong(self):
        set_password(self.pw)
        for _ in range(5):
            self.assertEqual(login("wrong-password")[0], 401)
        code, data = login(self.pw)       # even the right one is refused while locked
        self.assertEqual(code, 429, data)

    def test_bad_body(self):
        set_password(self.pw)
        self.assertEqual(api("POST", "/login", {"pass": self.pw}, auth=False)[0], 400)
        self.assertEqual(api("GET", "/login", auth=False)[0], 405)

    def test_other_endpoints_still_need_token(self):
        set_password(self.pw)
        self.assertEqual(api("GET", "/status", auth=False)[0], 401)

    def test_salts_differ(self):
        set_password(self.pw)
        _, a = dx("router", "uci get netsim.main.password_hash")
        set_password(self.pw)
        _, b = dx("router", "uci get netsim.main.password_hash")
        self.assertNotEqual(a.strip(), b.strip())

    def test_first_time_setup_from_panel(self):
        # No password yet: POST /password without a token creates it and returns the token.
        code, data = api("POST", "/password", {"password": self.pw}, auth=False)
        self.assertEqual(code, 200, data)
        _, real = dx("router", "uci get netsim.main.token")
        self.assertEqual(data["token"], real.strip())
        self.assertEqual(login(self.pw)[0], 200)
        # Once set, nobody can overwrite it without the token.
        code, data = api("POST", "/password", {"password": "someone-else"}, auth=False)
        self.assertEqual(code, 401, data)
        self.assertEqual(login(self.pw)[0], 200)

    def test_change_needs_token_and_current_password(self):
        set_password(self.pw)
        new = self.pw + "-new"
        code, data = api("POST", "/password", {"password": new, "current_password": "wrong-one"})
        self.assertEqual(code, 401, data)
        self.assertEqual(data["error"]["field"], "current_password")
        code, data = api("POST", "/password", {"password": new, "current_password": self.pw})
        self.assertEqual(code, 200, data)
        self.assertEqual(login(new)[0], 200)
        self.assertEqual(login(self.pw)[0], 401)

    def test_password_too_short(self):
        code, data = api("POST", "/password", {"password": "short"}, auth=False)
        self.assertEqual(code, 400, data)
        self.assertEqual(data["error"]["field"], "password")


if __name__ == "__main__":
    unittest.main()

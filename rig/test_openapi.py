#!/usr/bin/env python3
"""netsim API vs docs/openapi.yaml, live on the Docker rig (skipped if the rig isn't up).

For every path and method in the spec, the documented example is sent from netsim-client-a with the rig's token:
  - the status code must be one the spec documents for that operation, and it must be the operation's
    success code (its 2xx, or 501 for endpoints that arrive in a later phase): examples are meant to work;
    operations marked `x-hardware: true` (Wi-Fi, uplink) may answer their documented 409 instead, as the rig has
    no such hardware;
  - the response must contain the `required` top-level keys of that status code's schema;
  - every operation except GET /health must answer 401 without the token.
Path parameters: {id} is a rule created just before the call, {mac} is client-a's MAC from GET /devices,
other parameters use the spec's example. Custom presets and device names created here are deleted afterwards,
and the network is reset.

Run: make test, or `python3 rig/test_openapi.py -v` with the rig up.
Environment: NETSIM_SKIP_LIVE=1 skips; NETSIM_REQUIRE_RIG=1 makes a missing rig a failure.
"""
import json
import os
import re
import subprocess
import sys
import unittest
from urllib.parse import quote

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from test_panel import ENV, load_spec, operations, require_rig, resolve  # noqa: E402


def clear_password():
    # POST /password's example may have set a panel password on the rig: remove it.
    subprocess.run(["docker", "exec", "netsim-router", "sh", "-c",
                    "uci -q delete netsim.main.password_hash; uci commit netsim; rm -f /tmp/netsim/login.json"],
                   env=ENV, capture_output=True)

HERE = os.path.dirname(os.path.abspath(__file__))
API = "http://192.168.8.1:8080/api/v1"
CLIENT_A = "192.168.8.10"
# Run order within a path, so that PUT creates what GET and DELETE then use.
METHOD_ORDER = {"put": 0, "get": 1, "post": 2, "patch": 3, "delete": 4}


def token():
    with open(os.path.join(HERE, ".token")) as f:
        return f.read().strip()


def api(method, path, body=None, auth=True, timeout=20):
    """Call the API from client-a, as rig/test_acceptance.py does. Returns (status, parsed JSON or raw text)."""
    args = ["curl", "-s", "-m", str(timeout), "-X", method.upper(), "-w", "\\n%{http_code}"]
    if auth:
        args += ["-H", f"Authorization: Bearer {token()}"]
    if body is not None:
        args += ["-H", "Content-Type: application/json", "-d", json.dumps(body)]
    args.append(API + path)
    p = subprocess.run(["docker", "exec", "netsim-client-a"] + args, capture_output=True, text=True,
                       timeout=timeout + 10, env=ENV)
    out, _, code = p.stdout.rpartition("\n")
    try:
        data = json.loads(out) if out.strip() else None
    except json.JSONDecodeError:
        data = out
    return int(code or 0), data


def success_code(op):
    codes = sorted(op["responses"])
    ok = [c for c in codes if c.startswith("2")]
    return ok[0] if ok else ("501" if "501" in codes else None)


def body_example(op):
    rb = op.get("requestBody")
    if not rb:
        return None
    return rb["content"]["application/json"].get("example")


def query_string(spec, op, item):
    params = op.get("parameters", []) + item.get("parameters", [])
    q = [f"{p['name']}={quote(str(p['example']), safe='')}" for p in params if p["in"] == "query" and "example" in p]
    return ("?" + "&".join(q)) if q else ""


class OpenAPILive(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        require_rig(cls)
        cls.spec = load_spec()
        code, _ = api("POST", "/reset")
        if code != 200:
            raise AssertionError(f"POST /reset answered {code}; is netsim running on the rig?")
        code, data = api("GET", "/devices")
        cls.mac = None
        if code == 200 and isinstance(data, dict):
            for d in data.get("devices", []):
                if d.get("ip") == CLIENT_A:
                    cls.mac = d.get("mac")
        cls.cleanup = []

    @classmethod
    def tearDownClass(cls):
        for method, path in getattr(cls, "cleanup", []):
            api(method, path)
        api("POST", "/reset")
        clear_password()

    def fresh_rule(self):
        code, data = api("POST", "/conditions", {"latency_ms": 10, "duration_s": 60})
        self.assertEqual(code, 200, data)
        return data["id"]

    def concrete_path(self, path, item):
        params = {p["name"]: p for p in item.get("parameters", [])}

        def sub(m):
            name = m.group(1)
            if name == "id" and path.startswith("/rules/"):
                return self.fresh_rule()
            if name == "mac" and self.mac:
                return self.mac
            return quote(str(params[name]["example"]), safe=":")
        return re.sub(r"\{([^}]+)\}", sub, path)

    def check_response(self, op, code, data, what):
        documented = op["responses"]
        self.assertIn(str(code), documented, f"{what}: {code} is not documented ({sorted(documented)}): {data}")
        resp = resolve(self.spec, documented[str(code)])
        schema = resolve(self.spec, resp["content"]["application/json"]["schema"])
        self.assertIsInstance(data, dict, f"{what}: response is not a JSON object: {data!r}")
        missing = [k for k in schema.get("required", []) if k not in data]
        self.assertEqual(missing, [], f"{what}: required keys missing from the {code} response: {data}")

    def test_every_operation(self):
        ops = list(operations(self.spec))
        order = {p: i for i, p in enumerate(self.spec["paths"])}
        ops.sort(key=lambda x: (order[x[0]], METHOD_ORDER[x[1]]))
        for path, method, op in ops:
            item = self.spec["paths"][path]
            what = f"{method.upper()} {path}"
            with self.subTest(what):
                url = self.concrete_path(path, item) + query_string(self.spec, op, item)
                if method == "put" and path in ("/presets/{name}", "/devices/{mac}"):
                    type(self).cleanup.append(("DELETE", url))
                code, data = api(method, url, body_example(op))
                self.check_response(op, code, data, f"{what} ({url})")
                if path in ("/login", "/password"):
                    # The answer depends on whether a panel password is set; rig/test_login.py covers both
                    # states. Here the answer only has to be one the spec documents.
                    continue
                if op.get("x-hardware") and code == 409:
                    # Needs hardware the rig lacks (x-hardware: true): its documented 409 is the rig's answer.
                    self.assertIsInstance(data.get("error"), dict, f"{what}: {data}")
                    continue
                self.assertEqual(str(code), success_code(op), f"{what}: the documented example did not succeed: {data}")
                if path in ("/conditions", "/outage", "/block", "/power"):
                    api("POST", "/reset")      # one rule at a time; keeps later examples independent

    def test_errors_match_error_schema(self):
        cases = [("POST", "/conditions", {"latency": 5}, "/conditions", "post"),
                 ("POST", "/outage", {"mode": "explode"}, "/outage", "post"),
                 ("DELETE", "/rules/r-999999", None, "/rules/{id}", "delete"),
                 ("PATCH", "/rules/r-999999", {"duration_s": 60}, "/rules/{id}", "patch"),
                 ("GET", "/log?since=yesterday", None, "/log", "get"),
                 ("PUT", "/devices/not-a-mac", {"name": "x"}, "/devices/{mac}", "put")]
        for method, url, body, path, m in cases:
            with self.subTest(f"{method} {url}"):
                code, data = api(method, url, body)
                self.assertTrue(400 <= code < 500, f"{code} {data}")
                self.check_response(self.spec["paths"][path][m], code, data, f"{method} {url}")
                self.assertIsInstance(data["error"].get("code"), str)
                self.assertIsInstance(data["error"].get("message"), str)

    def test_401_without_token(self):
        for path, method, op in operations(self.spec):
            if op.get("security") == []:
                continue
            url = re.sub(r"\{([^}]+)\}", "x", path)
            with self.subTest(f"{method.upper()} {path}"):
                code, data = api(method, url, {} if method in ("post", "put", "patch") else None, auth=False)
                self.assertEqual(code, 401, data)
                self.check_response(op, code, data, f"{method.upper()} {path} without token")

    def test_health_without_token(self):
        op = self.spec["paths"]["/health"]["get"]
        code, data = api("GET", "/health", auth=False)
        self.assertEqual(code, 200, data)
        self.check_response(op, code, data, "GET /health")


if __name__ == "__main__":
    unittest.main()

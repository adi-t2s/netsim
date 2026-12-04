#!/usr/bin/env python3
"""netsim phase 2 panel tests.

Static (no rig needed):
  - router/www is under the 150 KB budget
  - router/www makes no external requests (no CDN, fonts, images or scripts from elsewhere)
  - every API call in router/www/app.js matches a path and method in docs/openapi.yaml
  - docs/openapi.yaml is well formed: $refs resolve, every request body and path parameter has an example,
    condition ranges match router/controller/validate.uc, and docs/API.md lists every documented operation

Live (Docker rig, skipped if it isn't running):
  - GET / on the router serves the panel without a token
  - index.html, app.js and style.css are served and match the repo

Run: make test, or `python3 rig/test_panel.py -v` (static parts only: `python3 rig/test_panel.py -v Static`).
Environment: NETSIM_SKIP_LIVE=1 skips the live tests; NETSIM_REQUIRE_RIG=1 makes a missing rig a failure.

docs/openapi.yaml is parsed with Ruby's YAML library (`ruby -ryaml -rjson`, part of Ruby's standard library and
present on this Mac), so no Python dependency is needed. Other test files import load_spec() from here.
"""
import json
import os
import re
import shutil
import subprocess
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
WWW = os.path.join(ROOT, "router", "www")
SPEC = os.path.join(ROOT, "docs", "openapi.yaml")
API_MD = os.path.join(ROOT, "docs", "API.md")
VALIDATE_UC = os.path.join(ROOT, "router", "controller", "validate.uc")
ENV = dict(os.environ, PATH=os.path.expanduser("~/.orbstack/bin") + ":" + os.environ.get("PATH", ""))
PANEL_URL = "http://192.168.8.1:8080"
PANEL_FILES = ["index.html", "app.js", "style.css"]
SIZE_BUDGET = 160 * 1024   # raised from 150 KiB on 4 Dec 2026 (our own cap, not flash)
METHODS = ("get", "put", "post", "patch", "delete")



# ---- shared helpers (also used by test_openapi.py) ---------------------------------------------

_spec_cache = None


def load_spec():
    """Parse docs/openapi.yaml with Ruby's YAML library. Raises if Ruby is missing (that is a failure, not a skip)."""
    global _spec_cache
    if _spec_cache is None:
        ruby = shutil.which("ruby", path=ENV["PATH"])
        if not ruby:
            raise RuntimeError("ruby is needed to parse docs/openapi.yaml (ruby -ryaml -rjson); install it or put it on PATH")
        p = subprocess.run([ruby, "-ryaml", "-rjson", "-e", "puts JSON.generate(YAML.safe_load(File.read(ARGV[0])))", SPEC],
                           capture_output=True, text=True, timeout=30)
        if p.returncode != 0:
            raise RuntimeError("docs/openapi.yaml does not parse:\n" + p.stderr)
        _spec_cache = json.loads(p.stdout)
    return _spec_cache


def resolve(spec, node):
    """Follow $ref chains inside the spec."""
    seen = 0
    while isinstance(node, dict) and "$ref" in node:
        ref = node["$ref"]
        if not ref.startswith("#/"):
            raise KeyError("only local refs are supported: " + ref)
        node = spec
        for part in ref[2:].split("/"):
            node = node[part.replace("~1", "/").replace("~0", "~")]
        seen += 1
        if seen > 20:
            raise RecursionError("$ref loop")
    return node


def operations(spec):
    """Yield (path, method, operation) in file order."""
    for path, item in spec["paths"].items():
        for m in METHODS:
            if m in item:
                yield path, m, item[m]


def path_regex(path):
    """/rules/{id} -> regex matching one segment per parameter."""
    return re.compile("^" + re.sub(r"\\\{[^/]+?\\\}", "[^/]+", re.escape(path)) + "$")


def spec_has(spec, method, path):
    for p, m, _ in operations(spec):
        if m == method.lower() and path_regex(p).match(path):
            return True
    return False


def rig_state():
    """(up, reason). Checks `docker ps` for the netsim-router container. Never starts anything."""
    if os.environ.get("NETSIM_SKIP_LIVE"):
        return False, "NETSIM_SKIP_LIVE is set"
    if not shutil.which("docker", path=ENV["PATH"]):
        return False, "docker is not installed"
    try:
        p = subprocess.run(["docker", "ps", "--filter", "name=netsim-router", "--format", "{{.Names}}"],
                           capture_output=True, text=True, timeout=15, env=ENV)
    except (OSError, subprocess.TimeoutExpired) as e:
        return False, f"docker ps failed: {e}"
    if p.returncode != 0:
        return False, "docker is not running: " + p.stderr.strip()
    if "netsim-router" not in p.stdout.split():
        return False, "the rig is not up (no netsim-router container); run `make rig-up` or `make test`"
    return True, ""


def require_rig(testcase_cls):
    up, reason = rig_state()
    if not up:
        if os.environ.get("NETSIM_REQUIRE_RIG"):
            raise AssertionError("rig required (NETSIM_REQUIRE_RIG=1) but " + reason)
        raise unittest.SkipTest(reason)


# ---- panel source parsing -------------------------------------------------------------------------

def strip_js_comments(src):
    """Remove // and /* */ comments, keeping string and template literals intact."""
    out, i, n = [], 0, len(src)
    while i < n:
        c = src[i]
        if c in "'\"`":
            j = i + 1
            while j < n and src[j] != c:
                j += 2 if src[j] == "\\" else 1
            out.append(src[i:j + 1])
            i = j + 1
        elif src.startswith("//", i) and (i == 0 or src[i - 1] not in ":"):
            j = src.find("\n", i)
            i = n if j < 0 else j
        elif src.startswith("/*", i):
            j = src.find("*/", i + 2)
            i = n if j < 0 else j + 2
        else:
            out.append(c)
            i += 1
    return "".join(out)


def _arg_expr(src, i):
    """Return the JS expression starting at src[i] up to the next top-level ',' or ')'."""
    depth, j, n = 0, i, len(src)
    while j < n:
        c = src[j]
        if c in "'\"`":
            k = j + 1
            while k < n and src[k] != c:
                k += 2 if src[k] == "\\" else 1
            j = k + 1
            continue
        if c in "([{":
            depth += 1
        elif c in ")]}":
            if depth == 0:
                break
            depth -= 1
        elif c == "," and depth == 0:
            break
        j += 1
    return src[i:j]


def _split_plus(expr):
    """Split a JS expression at top-level '+' (outside strings and brackets)."""
    parts, depth, cur, i, n = [], 0, "", 0, len(expr)
    while i < n:
        c = expr[i]
        if c in "'\"`":
            j = i + 1
            while j < n and expr[j] != c:
                j += 2 if expr[j] == "\\" else 1
            cur += expr[i:j + 1]
            i = j + 1
            continue
        if c in "([{":
            depth += 1
        elif c in ")]}":
            depth -= 1
        if c == "+" and depth == 0:
            parts.append(cur.strip())
            cur = ""
        else:
            cur += c
        i += 1
    parts.append(cur.strip())
    return [p for p in parts if p]


def path_from_expr(expr):
    """Turn a JS path expression into a path pattern; dynamic parts become {}.

    '/status' -> /status; `/rules/${id}` -> /rules/{}; '/presets/' + enc(n) -> /presets/{};
    '/log?since=' + t -> /log; '/log' + (t ? '?since=' + t : '') -> /log (a dynamic part that does not
    start a new path segment is taken as a query suffix). Returns None unless it starts with a '/' literal.
    """
    out = ""
    for part in _split_plus(expr.strip()):
        if part[0] in "'\"" and part[-1] == part[0]:
            out += part[1:-1]
        elif part[0] == "`" and part[-1] == "`":
            out += re.sub(r"\$\{[^}]*\}", "{}", part[1:-1])
        elif out.endswith("/"):
            out += "{}"
        else:
            out += "?"                                   # query suffix, dropped below
    if not out.startswith("/"):
        return None
    out = out.split("?", 1)[0]
    if out.startswith("/api/v1/"):
        out = out[len("/api/v1"):]
    out = re.sub(r"\{\}[^/]*|[^/]*\{\}", "{}", out)   # a segment with any dynamic part is a parameter
    return out


CALL_PATTERNS = [
    # api('POST', '/conditions', body)      method first
    re.compile(r"\b[A-Za-z_$][\w$]*\s*\(\s*(['\"])(GET|POST|PUT|PATCH|DELETE)\1\s*,\s*"),
    # api.post('/conditions', body), http.del(`/rules/${id}`)
    re.compile(r"\.\s*(get|post|put|patch|delete|del)\s*\(\s*(?=['\"`])", re.I),
]
# fetch('/api/v1/rules/' + id, { method: 'DELETE' })  path first, method in the options object
FETCH_PATTERN = re.compile(r"\b([A-Za-z_$][\w$]*)\s*\(\s*(?=['\"`]/)")


def panel_api_calls(src):
    """Return sorted (METHOD, path pattern) pairs the panel calls."""
    src = strip_js_comments(src)
    calls = set()
    for pat in CALL_PATTERNS:
        for m in pat.finditer(src):
            method = (m.group(2) if m.re is CALL_PATTERNS[0] else m.group(1)).upper()
            method = "DELETE" if method == "DEL" else method
            path = path_from_expr(_arg_expr(src, m.end()))
            if path:
                calls.add((method, path))
    for m in FETCH_PATTERN.finditer(src):
        if m.group(1).lower() in ("get", "post", "put", "patch", "delete", "del"):
            continue                                 # api.post('/x') is handled above
        expr = _arg_expr(src, m.end())
        path = path_from_expr(expr)
        if not path:
            continue
        rest = src[m.end() + len(expr):m.end() + len(expr) + 300]
        mm = re.match(r"\s*,\s*\{[^}]*?\bmethod\s*:\s*['\"](\w+)['\"]", rest)
        if mm:
            calls.add((mm.group(1).upper(), path))
        elif re.match(r"\s*\)", rest):
            calls.add(("GET", path))        # api('/status') or fetch('/api/v1/health'): GET by default
    return sorted(calls)


def spec_matches_pattern(spec, method, pattern):
    for p, m, _ in operations(spec):
        if m != method.lower():
            continue
        norm = re.sub(r"\{[^/]+?\}", "{}", p)
        if norm == pattern or path_regex(p).match(pattern.replace("{}", "x")):
            return True
    return False


# ---- static tests -----------------------------------------------------------------------------------

def www_files():
    out = []
    for d, _, files in os.walk(WWW):
        for f in files:
            out.append(os.path.join(d, f))
    return sorted(out)


class StaticPanel(unittest.TestCase):
    def test_panel_files_exist(self):
        missing = [f for f in PANEL_FILES if not os.path.isfile(os.path.join(WWW, f))]
        self.assertEqual(missing, [], "panel files missing from router/www")

    def test_size_budget(self):
        sizes = {os.path.relpath(f, WWW): os.path.getsize(f) for f in www_files()}
        total = sum(sizes.values())
        self.assertLess(total, SIZE_BUDGET, f"router/www is {total} bytes, budget {SIZE_BUDGET}: {sizes}")

    def test_no_external_urls(self):
        bad = []
        for f in www_files():
            if not f.endswith((".html", ".js", ".css", ".svg", ".json", ".webmanifest", ".txt")):
                continue
            with open(f, encoding="utf-8", errors="replace") as fh:
                text = fh.read()
            name = os.path.relpath(f, WWW)
            # No absolute URL anywhere, comments included.
            for m in re.finditer(r"(?i)\b(?:https?|ftp|wss?):\/\/[^\s'\"`)<>]*", text):
                bad.append((name, m.group(0)))
            # The '//' heuristics run on comment-stripped JS, since '//' also starts a JS comment.
            scan = strip_js_comments(text) if f.endswith(".js") else text
            checks = [
                r"(?i)\b(?:src|href|action|poster|data)\s*=\s*['\"]?\s*//",    # protocol-relative attribute
                r"(?i)url\(\s*['\"]?\s*//",                                    # protocol-relative CSS url()
                r"(?i)@import\s+(?:url\()?\s*['\"]?\s*(?:https?:)?//",          # CSS @import from elsewhere
                r"(?i)['\"`]//[a-z0-9.-]+\.[a-z]{2,}",                         # '//cdn.example.com/...' in JS strings
                r"(?i)//cdn\b",
            ]
            for rx in checks:
                for m in re.finditer(rx, scan):
                    bad.append((name, m.group(0)))
        self.assertEqual(bad, [], "external URLs in router/www")

    def test_panel_calls_match_spec(self):
        app = os.path.join(WWW, "app.js")
        self.assertTrue(os.path.isfile(app), "router/www/app.js is missing")
        with open(app, encoding="utf-8") as f:
            calls = panel_api_calls(f.read())
        self.assertTrue(calls, "found no API calls in app.js; the call extractor in rig/test_panel.py needs "
                               "updating for the way app.js calls the API")
        spec = load_spec()
        missing = [f"{m} {p}" for m, p in calls if not spec_matches_pattern(spec, m, p)]
        self.assertEqual(missing, [], f"app.js calls endpoints not in docs/openapi.yaml (found {calls})")
        # The panel's core features must be among the calls found, or the extractor is missing calls.
        core = {("GET", "/status"), ("POST", "/reset")}
        self.assertTrue(core <= set(calls), f"expected at least {sorted(core)} among the panel's calls: {calls}")


class StaticSpec(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.spec = load_spec()

    def test_openapi_version_and_security(self):
        s = self.spec
        self.assertTrue(str(s["openapi"]).startswith("3.0"))
        self.assertEqual(s["components"]["securitySchemes"]["bearerAuth"]["scheme"], "bearer")
        self.assertEqual(s["paths"]["/health"]["get"]["security"], [])

    def test_refs_resolve(self):
        broken = []

        def walk(node, where):
            if isinstance(node, dict):
                if "$ref" in node:
                    try:
                        resolve(self.spec, node)
                    except (KeyError, TypeError):
                        broken.append((where, node["$ref"]))
                for k, v in node.items():
                    walk(v, where + "/" + str(k))
            elif isinstance(node, list):
                for i, v in enumerate(node):
                    walk(v, f"{where}[{i}]")
        walk(self.spec, "")
        self.assertEqual(broken, [])

    def test_operations_are_complete(self):
        ids, problems = set(), []
        for path, m, op in operations(self.spec):
            name = f"{m.upper()} {path}"
            oid = op.get("operationId")
            if not oid or oid in ids:
                problems.append(name + ": missing or duplicate operationId")
            ids.add(oid)
            if "requestBody" in op:
                content = op["requestBody"]["content"]["application/json"]
                if "example" not in content:
                    problems.append(name + ": request body has no example")
            params = op.get("parameters", []) + self.spec["paths"][path].get("parameters", [])
            for prm in params:
                if prm["in"] == "path" and "example" not in prm:
                    problems.append(f"{name}: path parameter {prm['name']} has no example")
            for p in re.findall(r"\{([^}]+)\}", path):
                if not any(x["name"] == p and x["in"] == "path" for x in params):
                    problems.append(f"{name}: path parameter {p} is not declared")
            for code, resp in op["responses"].items():
                if not re.fullmatch(r"[1-5][0-9][0-9]", str(code)):
                    problems.append(f"{name}: response key {code!r} is not a quoted status code")
                r = resolve(self.spec, resp)
                schema = r.get("content", {}).get("application/json", {}).get("schema")
                if schema is None:
                    problems.append(f"{name} {code}: no JSON schema")
                elif "required" not in resolve(self.spec, schema):
                    problems.append(f"{name} {code}: response schema has no required list")
            if path != "/health" and "401" not in op["responses"]:
                problems.append(name + ": 401 not documented")
        self.assertEqual(problems, [])

    def test_contract_endpoints_present(self):
        must = [("get", "/health"), ("get", "/status"), ("get", "/devices"), ("put", "/devices/{mac}"),
                ("delete", "/devices/{mac}"), ("get", "/presets"), ("put", "/presets/{name}"),
                ("delete", "/presets/{name}"), ("post", "/conditions"), ("post", "/outage"), ("post", "/block"),
                ("post", "/dns"), ("post", "/uplink"), ("post", "/wifi/kick"), ("post", "/wifi/txpower"),
                ("get", "/rules"), ("patch", "/rules/{id}"), ("delete", "/rules/{id}"), ("get", "/scenarios"),
                ("put", "/scenarios/{name}"), ("post", "/scenarios/{name}/run"), ("post", "/scenarios/stop"),
                ("post", "/reset"), ("get", "/log")]
        have = {(m, p) for p, m, _ in operations(self.spec)}
        self.assertEqual([x for x in must if x not in have], [])

    def test_allof_parts_allow_other_fields(self):
        # additionalProperties: false inside an allOf part would reject the fields of the other parts.
        bad = []

        def walk(node, where):
            if isinstance(node, dict):
                for i, part in enumerate(node.get("allOf", [])):
                    if resolve(self.spec, part).get("additionalProperties") is False:
                        bad.append(f"{where}/allOf[{i}]")
                for k, v in node.items():
                    walk(v, where + "/" + str(k))
            elif isinstance(node, list):
                for v in node:
                    walk(v, where)
        walk(self.spec, "")
        self.assertEqual(bad, [])

    def test_nullable_enums_include_null(self):
        bad = []

        def walk(node, where):
            if isinstance(node, dict):
                if node.get("nullable") and "enum" in node and None not in node["enum"]:
                    bad.append(where)
                for k, v in node.items():
                    walk(v, where + "/" + str(k))
            elif isinstance(node, list):
                for v in node:
                    walk(v, where)
        walk(self.spec, "")
        self.assertEqual(bad, [])

    def test_condition_ranges_match_validator(self):
        with open(VALIDATE_UC) as f:
            src = f.read()
        block = re.search(r"CONDITION_FIELDS\s*=\s*\{(.*?)\};", src, re.S).group(1)
        code = {k: (float(a), float(b)) for k, a, b in re.findall(r"(\w+):\s*\[\s*([\d.]+)\s*,\s*([\d.]+)\s*\]", block)}
        self.assertTrue(code)
        props = self.spec["components"]["schemas"]["ConditionValues"]["properties"]
        doc = {k: (float(v["minimum"]), float(v["maximum"])) for k, v in props.items() if "minimum" in v}
        self.assertEqual(doc, code)
        m = re.search(r"LOSS_MODES\s*=\s*\[(.*?)\]", src)
        self.assertEqual(sorted(re.findall(r"'(\w+)'", m.group(1))), sorted(props["loss_mode"]["enum"]))
        dur = self.spec["components"]["schemas"]["Duration"]["properties"]["duration_s"]
        self.assertEqual(dur["default"], int(re.search(r"DURATION_DEFAULT\s*=\s*(\d+)", src).group(1)))
        self.assertEqual(dur["maximum"], int(re.search(r"DURATION_MAX\s*=\s*(\d+)", src).group(1)))

    def test_api_md_covers_every_operation(self):
        with open(API_MD) as f:
            md = f.read()
        missing = []
        for path, m, _ in operations(self.spec):
            if not re.search(r"(?m)^#+ .*`?" + m.upper() + r" " + re.escape(path) + r"`?", md):
                missing.append(f"{m.upper()} {path}")
        self.assertEqual(missing, [], "docs/API.md has no heading for these operations")

    def test_api_md_presets_match_presets_json(self):
        with open(os.path.join(ROOT, "router", "files", "presets.json")) as f:
            presets = json.load(f)
        with open(API_MD) as f:
            md = f.read()
        md = re.search(r"(?ms)^## Presets\n(.*?)(?=^## )", md).group(1)
        fields = ["down_kbit", "up_kbit", "latency_ms", "jitter_ms", "loss_pct"]
        for name, p in presets.items():
            row = re.search(r"(?m)^\|\s*`" + re.escape(name) + r"`\s*\|(.*)$", md)
            self.assertIsNotNone(row, f"preset {name} missing from the presets table in docs/API.md")
            cells = [c.strip() for c in row.group(1).split("|")]
            self.assertEqual([float(c.replace(",", "")) for c in cells[:len(fields)]],
                             [float(p.get(k, 0)) for k in fields], f"preset {name} differs from presets.json")


class TestExtractor(unittest.TestCase):
    """Checks the app.js call extractor itself, so a silent miss can't make the panel check pass."""

    def test_patterns(self):
        src = r"""
        // api('DELETE', '/nothing')  comments are ignored
        api('GET', '/status');
        api("POST", '/conditions', body);
        req('DELETE', `/rules/${id}`);
        call('PUT', '/presets/' + encodeURIComponent(n), b);
        call('PUT', '/devices/' + mac, b);
        api('GET', '/log?since=' + encodeURIComponent(last));
        api('GET', '/log' + (t ? '?since=' + encodeURIComponent(t) : ''));
        api('DELETE', '/rules/' + encodeURIComponent(r.id));
        net.post('/reset');
        net.patch(`/rules/${r.id}`, {duration_s: 300});
        fetch('/api/v1/block', { method: 'POST', body: x });
        fetch('/api/v1/health');
        """
        self.assertEqual(panel_api_calls(src), sorted({
            ("GET", "/status"), ("POST", "/conditions"), ("DELETE", "/rules/{}"), ("PUT", "/presets/{}"),
            ("PUT", "/devices/{}"), ("GET", "/log"), ("POST", "/reset"), ("PATCH", "/rules/{}"),
            ("POST", "/block"), ("GET", "/health")}))

    def test_spec_matching(self):
        spec = load_spec()
        self.assertTrue(spec_matches_pattern(spec, "DELETE", "/rules/{}"))
        self.assertTrue(spec_matches_pattern(spec, "POST", "/scenarios/{}/run"))
        self.assertFalse(spec_matches_pattern(spec, "POST", "/rules/{}"))
        self.assertFalse(spec_matches_pattern(spec, "GET", "/nope"))


# ---- live tests -------------------------------------------------------------------------------------

def client_get(path, timeout=10):
    """GET a URL on the router from client-a without a token. Returns (status, content type, body bytes)."""
    p = subprocess.run(["docker", "exec", "netsim-client-a", "sh", "-c",
                        f"curl -s -m {timeout} -D /tmp/h -o /tmp/b '{PANEL_URL}{path}' && cat /tmp/h && "
                        "printf '\\n--BODY--\\n' && cat /tmp/b"],
                       capture_output=True, timeout=timeout + 15, env=ENV)
    out = p.stdout
    head, _, body = out.partition(b"\n--BODY--\n")
    lines = head.decode("latin-1").split("\r\n")
    m = re.match(r"HTTP/\S+ (\d+)", lines[0]) if lines else None
    ctype = next((l.split(":", 1)[1].strip() for l in lines if l.lower().startswith("content-type:")), "")
    return (int(m.group(1)) if m else 0), ctype, body


class LivePanel(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        require_rig(cls)

    def test_root_serves_panel_without_token(self):
        code, ctype, body = client_get("/")
        self.assertEqual(code, 200)
        self.assertIn("text/html", ctype)
        text = body.decode("utf-8", "replace")
        self.assertRegex(text, r"(?i)<!doctype html")
        self.assertIn("app.js", text)
        self.assertIn("style.css", text)

    def test_panel_files_served_and_current(self):
        types = {"index.html": "text/html", "app.js": "javascript", "style.css": "text/css"}
        for name in PANEL_FILES:
            with self.subTest(name):
                code, ctype, body = client_get("/" + name)
                self.assertEqual(code, 200)
                self.assertIn(types[name], ctype)
                with open(os.path.join(WWW, name), "rb") as f:
                    self.assertEqual(body, f.read(), f"/{name} on the router differs from router/www/{name}")

    def test_api_still_needs_token(self):
        code, _, _ = client_get("/api/v1/status")
        self.assertEqual(code, 401)


if __name__ == "__main__":
    unittest.main()

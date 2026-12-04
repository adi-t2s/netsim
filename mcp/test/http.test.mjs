// HTTP layer and result text, against a local fake router. No real router needed.
import { test, after } from "node:test";
import assert from "node:assert/strict";
import { normaliseUrl, configFromEnv } from "../dist/client.js";
import { mcpClient, fakeRouter, closedPort, texts, TOKEN } from "./helpers.mjs";

const RULE = {
  id: "r-7",
  applied: { down_kbit: 4000, up_kbit: 1000, latency_ms: 150, jitter_ms: 60, loss_pct: 2 },
  target: { devices: ["192.168.8.120"] },
  expires_at: "2026-12-04T14:32:10.000Z",
  hold: false,
  state: { time: "2026-12-04T14:30:10.000Z", active: true, rules: [{ id: "r-7", remaining_s: 119.998 }] },
};

// Every result text seen in this file, to check the token never leaks.
const seen = [];
async function call(cfg, name, args) {
  const { client, close } = await mcpClient(cfg);
  try {
    const r = await client.callTool({ name, arguments: args });
    seen.push(...texts(r));
    return r;
  } finally {
    await close();
  }
}

after(() => {
  for (const t of seen) assert.ok(!t.includes(TOKEN), "token leaked into a result: " + t);
});

test("NETSIM_URL is accepted with or without /api/v1, a trailing slash or a scheme", () => {
  assert.equal(normaliseUrl("http://192.168.1.1:8080"), "http://192.168.1.1:8080/api/v1");
  assert.equal(normaliseUrl("http://192.168.1.1:8080/"), "http://192.168.1.1:8080/api/v1");
  assert.equal(normaliseUrl("http://192.168.1.1:8080/api/v1"), "http://192.168.1.1:8080/api/v1");
  assert.equal(normaliseUrl("http://192.168.1.1:8080/api/v1/"), "http://192.168.1.1:8080/api/v1");
  assert.equal(normaliseUrl("192.168.8.1:8080"), "http://192.168.8.1:8080/api/v1");
  assert.equal(normaliseUrl(" "), null);
  assert.equal(normaliseUrl(undefined), null);
  const c = configFromEnv({ NETSIM_URL: "http://10.0.0.1:8080", NETSIM_TOKEN: " abc " });
  assert.equal(c.baseUrl, "http://10.0.0.1:8080/api/v1");
  assert.equal(c.token, "abc");
  assert.equal(c.timeoutMs, 8000);
});

test("apply_preset sends the right request and headers, and summarises the response", async () => {
  const fake = await fakeRouter(() => ({ json: RULE }));
  try {
    const r = await call({ baseUrl: fake.url + "/api/v1", token: TOKEN }, "apply_preset", {
      preset: "poor_4g",
      devices: ["192.168.8.120"],
      duration_s: 120,
    });
    assert.equal(r.isError, undefined);
    assert.equal(fake.requests.length, 1);
    const q = fake.requests[0];
    assert.equal(q.method, "POST");
    assert.equal(q.url, "/api/v1/conditions");
    assert.equal(q.headers.authorization, `Bearer ${TOKEN}`);
    assert.equal(q.headers["x-netsim-source"], "mcp");
    assert.equal(q.headers["content-type"], "application/json");
    // Unset optional args are left out entirely (the router rejects unknown fields; nulls are never sent).
    assert.deepEqual(q.body, { preset: "poor_4g", target: { devices: ["192.168.8.120"] }, duration_s: 120 });
    const [summary, json] = texts(r);
    assert.equal(summary, "Applied poor_4g to 192.168.8.120 for 120 s. Reverts 14:32:10 UTC. Rule r-7.");
    assert.deepEqual(JSON.parse(json), RULE);
  } finally {
    await fake.close();
  }
});

test("set_conditions puts values at top level and dest under target", async () => {
  const fake = await fakeRouter(() => ({
    json: { ...RULE, target: { devices: "all", dest: "10.0.0.10" }, clamped: ["latency_ms"], applied: { latency_ms: 10000 } },
  }));
  try {
    const r = await call({ baseUrl: fake.url, token: TOKEN }, "set_conditions", {
      latency_ms: 200, loss_pct: 5, dest: "10.0.0.10", duration_s: 60, label: "checkout",
    });
    assert.deepEqual(fake.requests[0].body, {
      latency_ms: 200, loss_pct: 5, target: { dest: "10.0.0.10" }, duration_s: 60, label: "checkout",
    });
    assert.equal(fake.requests[0].url, "/api/v1/conditions");
    const s = texts(r)[0];
    assert.match(s, /^Applied \+10000 ms RTT to all devices \(traffic to 10\.0\.0\.10\) for 60 s\. Reverts 14:32:10 UTC\. Rule r-7\./);
    assert.match(s, /Clamped into range: latency_ms\./);
  } finally {
    await fake.close();
  }
});

test("block_host sends dest at top level and devices in target", async () => {
  const fake = await fakeRouter(() => ({ json: { ...RULE, target: { devices: ["192.168.8.10"] } } }));
  try {
    const r = await call({ baseUrl: fake.url, token: TOKEN }, "block_host", {
      dest: "api.example.com", port: 443, proto: "tcp", mode: "refuse", devices: ["192.168.8.10"], duration_s: 60,
    });
    assert.deepEqual(fake.requests[0].body, {
      dest: "api.example.com", port: 443, proto: "tcp", mode: "refuse", target: { devices: ["192.168.8.10"] }, duration_s: 60,
    });
    assert.match(texts(r)[0], /^Blocked api\.example\.com:443\/tcp \(refuse\) for 192\.168\.8\.10 for 60 s\./);
  } finally {
    await fake.close();
  }
});

test("a clamped duration_s is reported from the router's remaining time", async () => {
  const fake = await fakeRouter(() => ({
    json: { ...RULE, clamped: ["duration_s"], state: { rules: [{ id: "r-7", remaining_s: 3599.7 }] } },
  }));
  try {
    const r = await call({ baseUrl: fake.url, token: TOKEN }, "apply_preset", { preset: "poor_4g", duration_s: 3600 });
    assert.match(texts(r)[0], / for 3600 s\. Reverts 14:32:10 UTC\. Rule r-7\. Clamped into range: duration_s\.$/);
  } finally {
    await fake.close();
  }
});

test("hold: true is passed through and the summary says it will not auto-revert", async () => {
  const fake = await fakeRouter(() => ({ json: { ...RULE, hold: true, expires_at: null } }));
  try {
    const r = await call({ baseUrl: fake.url, token: TOKEN }, "start_outage", { mode: "drop", duration_s: 30, hold: true });
    assert.deepEqual(fake.requests[0].body, { mode: "drop", duration_s: 30, hold: true });
    assert.match(texts(r)[0], /held with no deadline\. It will NOT auto-revert/);
  } finally {
    await fake.close();
  }
});

test("impairing tools refuse a call without duration_s (before any request)", async () => {
  const fake = await fakeRouter(() => ({ json: RULE }));
  try {
    const r = await call({ baseUrl: fake.url, token: TOKEN }, "start_outage", { mode: "drop" });
    assert.equal(r.isError, true);
    assert.match(texts(r)[0], /duration_s/);
    assert.equal(fake.requests.length, 0);
  } finally {
    await fake.close();
  }
});

test("path parameters are URL-encoded; extend_rule sends only what was given", async () => {
  const fake = await fakeRouter((q) =>
    q.method === "PATCH"
      ? { json: { id: "r-3", expires_at: "2026-12-04T15:00:00.000Z", hold: false, state: {} } }
      : { json: { mac: "02:42:c0:a8:08:0a", name: "Till 2" } },
  );
  try {
    let r = await call({ baseUrl: fake.url, token: TOKEN }, "name_device", { mac: "02:42:C0:A8:08:0A", name: "Till 2" });
    assert.equal(fake.requests[0].method, "PUT");
    assert.equal(fake.requests[0].url, "/api/v1/devices/02%3A42%3AC0%3AA8%3A08%3A0A");
    assert.deepEqual(fake.requests[0].body, { name: "Till 2" });
    assert.equal(texts(r)[0], 'Named 02:42:c0:a8:08:0a "Till 2".');
    r = await call({ baseUrl: fake.url, token: TOKEN }, "extend_rule", { id: "r-3", duration_s: 600 });
    assert.equal(fake.requests[1].url, "/api/v1/rules/r-3");
    assert.deepEqual(fake.requests[1].body, { duration_s: 600 });
    assert.equal(texts(r)[0], "Rule r-3 now reverts at 15:00:00 UTC.");
  } finally {
    await fake.close();
  }
});

test("GET and DELETE send no body; reset_network summarises the clean state", async () => {
  const fake = await fakeRouter((q) =>
    q.url.endsWith("/reset")
      ? { json: { reset: true, state: { time: "2026-12-04T14:30:10.000Z", rules: [] } } }
      : { json: { removed: "r-1", state: { time: "2026-12-04T14:30:10.000Z", rules: [] } } },
  );
  try {
    let r = await call({ baseUrl: fake.url, token: TOKEN }, "remove_rule", { id: "r-1" });
    assert.equal(fake.requests[0].method, "DELETE");
    assert.equal(fake.requests[0].raw, "");
    assert.match(texts(r)[0], /^Removed r-1\. Network is clean/);
    r = await call({ baseUrl: fake.url, token: TOKEN }, "reset_network", {});
    assert.equal(fake.requests[1].method, "POST");
    assert.equal(fake.requests[1].raw, "");
    assert.match(texts(r)[0], /^Network reset: no impairments active\./);
  } finally {
    await fake.close();
  }
});

test("get_event_log passes since as an encoded query and trims to max_events", async () => {
  const events = Array.from({ length: 5 }, (_, i) => ({
    ts: `2026-12-04T14:30:1${i}.000Z`, source: "mcp", action: "conditions.apply", rule: `r-${i}`,
  }));
  const fake = await fakeRouter(() => ({ json: { events } }));
  try {
    const r = await call({ baseUrl: fake.url, token: TOKEN }, "get_event_log", {
      since: "2026-12-04T14:00:00.000Z", max_events: 2,
    });
    assert.equal(fake.requests[0].url, "/api/v1/log?since=2026-12-04T14%3A00%3A00.000Z");
    const [summary, json] = texts(r);
    assert.match(summary, /^5 events; showing the newest 2:\n2026-12-04T14:30:13\.000Z mcp conditions\.apply r-3\n/);
    assert.deepEqual(JSON.parse(json).events.map((e) => e.rule), ["r-3", "r-4"]);
  } finally {
    await fake.close();
  }
});

test("get_status summary lists rules", async () => {
  const fake = await fakeRouter(() => ({
    json: {
      time: "2026-12-04T14:30:10.000Z",
      rules: [{ id: "r-7", kind: "conditions", preset: "poor_4g", remaining_s: 59.2, hold: false, target: { devices: "all" }, source: "mcp", label: "t1" }],
      warnings: ["br_netfilter is loaded"],
    },
  }));
  try {
    const r = await call({ baseUrl: fake.url, token: TOKEN }, "get_status", {});
    assert.equal(
      texts(r)[0],
      '1 active rule (router time 14:30:10 UTC):\n- r-7 conditions poor_4g on all devices, 59 s left "t1" [mcp]\nWarnings: br_netfilter is loaded',
    );
  } finally {
    await fake.close();
  }
});

// ---- errors ----------------------------------------------------------------------------------------

test("unreachable router: clear error, no retries", async () => {
  const port = await closedPort();
  const r = await call({ baseUrl: `http://127.0.0.1:${port}/api/v1`, token: TOKEN }, "get_status", {});
  assert.equal(r.isError, true);
  const s = texts(r)[0];
  assert.match(s, /Could not reach the netsim router at http:\/\/127\.0\.0\.1:\d+\/api\/v1/);
  assert.match(s, /on the simulator's LAN/);
  assert.match(s, /NETSIM_URL/);
});

test("router that does not answer: timeout error, one request only", async () => {
  const fake = await fakeRouter(() => "hang");
  try {
    const t0 = Date.now();
    const r = await call({ baseUrl: fake.url, token: TOKEN, timeoutMs: 300 }, "reset_network", {});
    assert.ok(Date.now() - t0 < 3000);
    assert.equal(r.isError, true);
    assert.match(texts(r)[0], /did not answer within 0\.3 s/);
    assert.match(texts(r)[0], /get_status/);
    assert.equal(fake.requests.length, 1);
  } finally {
    await fake.close();
  }
});

test("401: says the token is wrong, without printing it", async () => {
  const fake = await fakeRouter(() => ({ status: 401, json: { error: { code: "unauthorized", message: "missing or wrong token" } } }));
  try {
    const r = await call({ baseUrl: fake.url, token: TOKEN }, "get_status", {});
    assert.equal(r.isError, true);
    assert.match(texts(r)[0], /NETSIM_TOKEN is wrong/);
    assert.equal(fake.requests.length, 1);
  } finally {
    await fake.close();
  }
});

test("400: the router's code, message and field are passed through", async () => {
  const err = { error: { code: "invalid_value", message: "mode must be one of: drop, flap, brownout, random", field: "mode" } };
  const fake = await fakeRouter(() => ({ status: 400, json: err }));
  try {
    const r = await call({ baseUrl: fake.url, token: TOKEN }, "start_outage", { mode: "flap", duration_s: 10 });
    assert.equal(r.isError, true);
    const [s, json] = texts(r);
    assert.equal(s, "The router refused start_outage: 400 invalid_value: mode must be one of: drop, flap, brownout, random (field: mode)");
    assert.deepEqual(JSON.parse(json), err);
    assert.equal(fake.requests.length, 1);
  } finally {
    await fake.close();
  }
});

test("409 and 503 are passed through too", async () => {
  let status = 409;
  const fake = await fakeRouter(() => ({
    status,
    json: { error: { code: status === 409 ? "too_many_rules" : "controller_unavailable", message: "m" } },
  }));
  try {
    let r = await call({ baseUrl: fake.url, token: TOKEN }, "apply_preset", { preset: "3g", duration_s: 5 });
    assert.match(texts(r)[0], /^The router refused apply_preset: 409 too_many_rules: m$/);
    status = 503;
    r = await call({ baseUrl: fake.url, token: TOKEN }, "get_status", {});
    assert.match(texts(r)[0], /^The router refused get_status: 503 controller_unavailable: m$/);
  } finally {
    await fake.close();
  }
});

test("501, or 404 on a not-yet-built endpoint, reads as 'not available on this router yet'", async () => {
  const fake = await fakeRouter((q) =>
    q.url.includes("/dns")
      ? { status: 501, json: { error: { code: "not_implemented", message: "DNS faults arrives in phase 3" } } }
      : { status: 404, json: { error: { code: "not_found", message: "no such endpoint" } } },
  );
  try {
    let r = await call({ baseUrl: fake.url, token: TOKEN }, "break_dns", { mode: "nxdomain", duration_s: 30 });
    assert.equal(r.isError, true);
    assert.match(texts(r)[0], /^break_dns is not available on this router yet \(the router answered 501, not_implemented: DNS faults arrives in phase 3\)/);
    r = await call({ baseUrl: fake.url, token: TOKEN }, "get_dhcp", {});
    assert.equal(texts(r)[0], "get_dhcp: the router answered 404 (not_found: no such endpoint). Unless that names a missing item, get_dhcp is not available on this router yet. Nothing was changed.");
    // A 404 on an endpoint that exists means "no such rule", not "not available".
    r = await call({ baseUrl: fake.url, token: TOKEN }, "remove_rule", { id: "r-99" });
    assert.equal(texts(r)[0], "The router refused remove_rule: 404 not_found: no such endpoint");
  } finally {
    await fake.close();
  }
});

test("a connection that breaks mid-answer is an error, not an empty success", async () => {
  const fake = await fakeRouter(() => "break");
  try {
    const r = await call({ baseUrl: fake.url, token: TOKEN }, "apply_preset", { preset: "3g", duration_s: 10 });
    assert.equal(r.isError, true);
    assert.match(texts(r)[0], /broke while reading its answer to apply_preset\. The change may or may not have been applied/);
    assert.equal(fake.requests.length, 1);
  } finally {
    await fake.close();
  }
});

test("an empty 200 body is an error", async () => {
  const fake = await fakeRouter(() => ({ text: "" , status: 200 }));
  try {
    const r = await call({ baseUrl: fake.url, token: TOKEN }, "get_status", {});
    assert.equal(r.isError, true);
    assert.match(texts(r)[0], /empty body/);
  } finally {
    await fake.close();
  }
});

test("non-JSON error bodies are handled", async () => {
  const fake = await fakeRouter(() => ({ status: 502, text: "Bad Gateway" }));
  try {
    const r = await call({ baseUrl: fake.url, token: TOKEN }, "list_devices", {});
    assert.equal(r.isError, true);
    assert.equal(texts(r)[0], "The router refused list_devices: 502 Bad Gateway");
  } finally {
    await fake.close();
  }
});

test("missing NETSIM_URL or NETSIM_TOKEN: clear error, no request", async () => {
  const fake = await fakeRouter(() => ({ json: {} }));
  try {
    let r = await call({ baseUrl: null, token: TOKEN }, "get_status", {});
    assert.equal(r.isError, true);
    assert.match(texts(r)[0], /^NETSIM_URL is not set/);
    r = await call({ baseUrl: fake.url, token: null }, "get_status", {});
    assert.match(texts(r)[0], /^NETSIM_TOKEN is not set/);
    assert.equal(fake.requests.length, 0);
  } finally {
    await fake.close();
  }
});

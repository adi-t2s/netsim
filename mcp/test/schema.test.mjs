// Every tool's input schema, as an MCP client sees it in tools/list, checked against docs/openapi.yaml:
//   - the tool's method + path exists in the spec;
//   - each argument sent in the body exists on the request body schema at the same place (target.devices...),
//     with a compatible type, enum and range (the tool's range must lie inside the spec's);
//   - path and query arguments match the spec's parameters;
//   - every field the spec requires is required by the tool;
//   - impairing tools require duration_s and offer hold only as an optional boolean.
// Endpoints the spec does not have yet (DHCP), and placeholder bodies (`type: object` with no properties: /dns,
// /uplink, /wifi/kick), are skipped with a note, decided from the spec, so the check tightens once they land.
import { test, before } from "node:test";
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { fileURLToPath } from "node:url";
import path from "node:path";
import { TOOLS, bodyArgs, bodyPath } from "../dist/tools.js";
import { mcpClient } from "./helpers.mjs";

const SPEC = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../../docs/openapi.yaml");
const EXPECTED = [
  "get_overview", "get_status", "list_devices", "recent_lookups", "clear_lookups", "list_presets", "save_preset",
  "delete_preset", "apply_preset", "set_conditions", "start_outage", "block_host", "break_dns", "switch_uplink",
  "get_uplink", "modem_action", "restore_uplink", "kick_wifi_client", "get_wifi", "set_wifi_txpower", "restart_wifi",
  "turn_off_router", "turn_on_router", "run_scenario", "stop_scenario", "get_scenario", "save_scenario",
  "delete_scenario", "remove_rule", "reset_network", "get_event_log", "extend_rule", "list_scenarios", "name_device",
  "forget_device_name", "get_dhcp", "rotate_ips", "reserve_ip", "remove_reservation",
];

// Operations in docs/openapi.yaml that no tool calls, each with the reason.
const NOT_A_TOOL = {
  "GET /health": "liveness check without a token; every tool call already reports an unreachable router",
  "POST /login": "trades the panel password for the token; the MCP server is given the token (NETSIM_TOKEN)",
  "POST /password": "sets the panel password; a human's decision, never an AI's",
  "GET /rules": "the same rule views as get_status, which also has the counters and warnings",
  "GET /presets/{name}": "list_presets returns every preset with its values",
};

let spec;
let listed; // name -> inputSchema from tools/list
let instructions; // from the initialize result
let overviewCall; // tools/call get_overview

before(async () => {
  // Parsed with Ruby's YAML, as rig/test_panel.py does (no YAML dependency in node_modules).
  const out = execFileSync("ruby", ["-ryaml", "-rjson", "-e", "puts JSON.generate(YAML.safe_load(File.read(ARGV[0])))", SPEC], {
    encoding: "utf8",
  });
  spec = JSON.parse(out);
  const { client, close } = await mcpClient({ baseUrl: null, token: null });
  const { tools } = await client.listTools();
  instructions = client.getInstructions();
  overviewCall = await client.callTool({ name: "get_overview", arguments: {} });
  await close();
  listed = Object.fromEntries(tools.map((t) => [t.name, t]));
});

// ---- spec helpers ------------------------------------------------------------------------------------

function resolve(node) {
  let n = 0;
  while (node && node.$ref) {
    node = node.$ref.slice(2).split("/").reduce((o, k) => o[k.replace(/~1/g, "/").replace(/~0/g, "~")], spec);
    if (++n > 20) throw new Error("$ref loop");
  }
  return node;
}

/** Resolve refs and merge allOf into one {type, properties, required, ...} schema. */
function flat(node) {
  node = resolve(node);
  if (!node || !node.allOf) return node;
  const out = { ...node, properties: { ...(node.properties ?? {}) }, required: [...(node.required ?? [])] };
  delete out.allOf;
  for (const part of node.allOf) {
    const p = flat(part);
    Object.assign(out.properties, p.properties ?? {});
    out.required.push(...(p.required ?? []));
    if (p.type && !out.type) out.type = p.type;
  }
  return out;
}

function specOp(method, p) {
  const item = spec.paths[p];
  return item ? { item, op: item[method.toLowerCase()] } : null;
}

function enumOf(s) {
  if (s.const !== undefined) return [s.const];
  return s.enum ? s.enum.filter((v) => v !== null) : null;
}

/** Check that tool schema `t` fits inside spec schema `s`. Returns a list of problems. */
function compat(t, s, where) {
  s = flat(s);
  const bad = [];
  if (!s) return [`${where}: not in the spec`];
  const sType = s.type ?? (s.properties ? "object" : undefined);
  if (sType && t.type !== sType && !(t.type === "integer" && sType === "number"))
    bad.push(`${where}: tool type ${t.type}, spec type ${sType}`);
  const te = enumOf(t), se = enumOf(s);
  if (se) {
    if (!te) bad.push(`${where}: spec has enum ${JSON.stringify(se)}, tool has none`);
    else for (const v of te) if (!se.includes(v)) bad.push(`${where}: tool enum value ${JSON.stringify(v)} not in spec`);
  }
  for (const [k, lower] of [["minimum", true], ["maximum", false], ["minLength", true], ["maxLength", false], ["minItems", true], ["maxItems", false]]) {
    if (s[k] === undefined) continue;
    if (t[k] === undefined) bad.push(`${where}: spec ${k} ${s[k]}, tool has none`);
    else if (lower ? t[k] < s[k] : t[k] > s[k]) bad.push(`${where}: tool ${k} ${t[k]} outside spec ${k} ${s[k]}`);
  }
  if (s.pattern && t.pattern && s.pattern !== t.pattern) bad.push(`${where}: tool pattern ${t.pattern} != spec ${s.pattern}`);
  if (t.type === "array" && t.items && s.items) bad.push(...compat(t.items, s.items, where + "[]"));
  if (t.type === "object" && t.properties) {
    for (const [k, v] of Object.entries(t.properties)) {
      const sp = s.properties?.[k];
      if (!sp) bad.push(`${where}.${k}: not in the spec`);
      else bad.push(...compat(v, sp, `${where}.${k}`));
    }
  }
  return bad;
}

/** Spec schema at a dotted body path, or undefined. */
function at(schema, parts) {
  let s = flat(schema);
  for (const p of parts) {
    s = s?.properties?.[p];
    if (!s) return undefined;
    s = flat(s);
  }
  return s;
}

// ---- tests -------------------------------------------------------------------------------------------

test("tools/list has every tool the spec and the task ask for, and nothing else", () => {
  assert.deepEqual(Object.keys(listed).sort(), [...EXPECTED].sort());
  assert.deepEqual(TOOLS.map((t) => t.name).sort(), [...EXPECTED].sort());
});

test("every description says what the tool does; impairing ones say they auto-revert", () => {
  for (const t of TOOLS) {
    const d = listed[t.name].description;
    assert.ok(d && d.length > 40, `${t.name}: description too short`);
    if (t.impairing) assert.match(d, /revert|restored|stop after duration_s/i, `${t.name}: description must say it auto-reverts`);
  }
});

test("impairing tools require duration_s (1-3600) and offer hold only as an optional boolean", () => {
  for (const t of TOOLS.filter((x) => x.impairing)) {
    const s = listed[t.name].inputSchema;
    assert.ok(s.required?.includes("duration_s"), `${t.name}: duration_s must be required`);
    assert.equal(s.properties.duration_s.minimum, 1, t.name);
    assert.equal(s.properties.duration_s.maximum, 3600, t.name);
    assert.equal(s.properties.hold?.type, "boolean", `${t.name}: hold must be a boolean`);
    assert.ok(!s.required.includes("hold"), `${t.name}: hold must be optional`);
    assert.match(s.properties.hold.description, /never auto-reverts/i, `${t.name}: hold must warn`);
    assert.ok(s.properties.label, `${t.name}: impairing tools take an optional label`);
  }
});

test("every operation in docs/openapi.yaml is reached by a tool, or listed in NOT_A_TOOL with a reason", () => {
  const ops = [];
  for (const [p, item] of Object.entries(spec.paths))
    for (const m of ["get", "post", "put", "patch", "delete"]) if (item[m]) ops.push(`${m.toUpperCase()} ${p}`);
  const reached = new Set(TOOLS.filter((t) => !t.local).map((t) => `${t.method} ${t.path}`));
  const missing = ops.filter((o) => !reached.has(o) && !NOT_A_TOOL[o]);
  assert.deepEqual(missing, [], `no tool for: ${missing.join(", ")}`);
  const stale = Object.keys(NOT_A_TOOL).filter((o) => !ops.includes(o) || reached.has(o));
  assert.deepEqual(stale, [], `NOT_A_TOOL lists operations that are not in the spec or have a tool: ${stale.join(", ")}`);
  for (const [o, why] of Object.entries(NOT_A_TOOL)) assert.ok(why.length > 20, `${o}: give a reason`);
});

test("the overview (server instructions and get_overview) names only tools that exist, and most of them", async () => {
  const { OVERVIEW } = await import("../dist/overview.js");
  assert.equal(instructions, OVERVIEW, "initialize must send the overview as instructions");
  assert.ok(!overviewCall.isError);
  assert.equal(overviewCall.content[0].text, OVERVIEW, "get_overview must return the same text");
  const named = new Set([...OVERVIEW.matchAll(/\b([a-z]+(?:_[a-z]+)+)\b/g)].map((m) => m[1]).filter((n) => /^(get|list|apply|set|start|block|break|switch|modem|restore|kick|restart|turn|run|stop|save|delete|remove|extend|reset|name|forget|recent|clear|rotate|reserve)_/.test(n)));
  const tools = new Set(TOOLS.map((t) => t.name));
  const argWords = new Set(["block_doh", "modem_restart"]); // argument and value names that look like tool names
  const unknown = [...named].filter((n) => !tools.has(n) && !argWords.has(n));
  assert.deepEqual(unknown, [], `the overview names tools that don't exist: ${unknown.join(", ")}`);
  const unnamed = TOOLS.map((t) => t.name).filter((n) => n !== "get_overview" && !named.has(n));
  assert.deepEqual(unnamed, [], `the overview doesn't mention: ${unnamed.join(", ")}`);
  const lines = OVERVIEW.split("\n").length;
  assert.ok(lines >= 60 && lines <= 120, `overview is ${lines} lines; keep it 60-120`);
});

for (const t of TOOLS) {
  test(`${t.name}: ${t.method} ${t.path} matches docs/openapi.yaml`, (ctx) => {
    if (t.local) {
      assert.equal(bodyArgs(t).length, 0, "a local tool takes no arguments");
      ctx.skip("answered by the MCP server itself");
      return;
    }
    const found = specOp(t.method, t.path);
    if (!found) {
      assert.ok(t.pending, `${t.method} ${t.path} is not in openapi.yaml and the tool is not marked pending`);
      ctx.skip(`${t.path} is not in openapi.yaml yet (contract: ${t.contract})`);
      return;
    }
    const { item, op } = found;
    assert.ok(op, `${t.path} is in the spec but not with method ${t.method}`);
    const schema = listed[t.name].inputSchema;
    const required = schema.required ?? [];
    const problems = [];

    // Path and query parameters.
    const params = [...(item.parameters ?? []), ...(op.parameters ?? [])].map(resolve);
    const pathNames = [...t.path.matchAll(/\{([^}]+)\}/g)].map((m) => m[1]);
    assert.deepEqual([...(t.pathArgs ?? [])].sort(), [...pathNames].sort(), "path args must fill every {placeholder}");
    for (const p of pathNames) {
      const sp = params.find((x) => x.in === "path" && x.name === p);
      if (!sp) problems.push(`path parameter ${p} not in the spec`);
      else problems.push(...compat(schema.properties[p], sp.schema, p));
      if (!required.includes(p)) problems.push(`path arg ${p} must be required`);
    }
    for (const q of t.queryArgs ?? []) {
      const sp = params.find((x) => x.in === "query" && x.name === q);
      if (!sp) problems.push(`query parameter ${q} not in the spec`);
      else problems.push(...compat(schema.properties[q], sp.schema, q));
    }

    // Request body.
    const sent = bodyArgs(t);
    const rb = op.requestBody;
    const bodySchema = rb?.content?.["application/json"]?.schema;
    if (!bodySchema) {
      assert.deepEqual(sent, [], `the spec has no request body for ${t.method} ${t.path}, but the tool sends ${sent}`);
      return;
    }
    const flatBody = flat(bodySchema);
    if (rb.required && sent.length === 0 && !t.fixedBody) problems.push("the spec requires a body; the tool sends none");
    if (!flatBody.properties || Object.keys(flatBody.properties).length === 0) {
      // Placeholder in the spec (501 endpoint). Fields are guessed from REQUIREMENTS.md; checked once the spec has them.
      assert.equal(t.contract, "guessed", `${t.name}: spec body has no properties but the tool is not marked guessed`);
      ctx.diagnostic(`spec body for ${t.path} is a placeholder; fields not checked: ${sent.join(", ")}`);
      return;
    }
    for (const arg of sent) {
      const parts = bodyPath(t, arg);
      const s = at(bodySchema, parts);
      if (!s) problems.push(`${parts.join(".")} (arg ${arg}) is not in the request body schema`);
      else problems.push(...compat(schema.properties[arg], s, parts.join(".")));
    }
    // Fixed body fields must exist in the spec with an allowed value.
    for (const [k, v] of Object.entries(t.fixedBody ?? {})) {
      const sp = at(bodySchema, [k]);
      if (!sp) problems.push(`fixed field ${k} is not in the request body schema`);
      else if (enumOf(sp) && !enumOf(sp).includes(v)) problems.push(`fixed ${k}=${JSON.stringify(v)} not in spec enum`);
    }
    // Fields the spec requires must be required by the tool.
    for (const r of flatBody.required ?? []) {
      if (t.fixedBody && r in t.fixedBody) continue;
      const arg = sent.find((a) => bodyPath(t, a).join(".") === r);
      if (!arg) problems.push(`spec requires ${r}; the tool does not send it`);
      else if (!required.includes(arg)) problems.push(`spec requires ${r}; the tool's ${arg} is optional`);
    }
    assert.deepEqual(problems, [], problems.join("\n"));
  });
}

test("the checker itself catches mismatches", () => {
  const cond = { $ref: "#/components/schemas/ConditionsRequest" };
  assert.deepEqual(compat({ type: "number", minimum: 0, maximum: 100 }, at(cond, ["loss_pct"]), "loss_pct"), []);
  assert.equal(compat({ type: "number", minimum: 0, maximum: 200 }, at(cond, ["loss_pct"]), "x").length, 1);
  assert.equal(compat({ type: "number" }, at(cond, ["loss_pct"]), "x").length, 2); // no range at all
  assert.equal(compat({ type: "string", minimum: 0, maximum: 100 }, at(cond, ["loss_pct"]), "x").length, 1);
  assert.equal(compat({ type: "string", enum: ["random", "gilbert"] }, at(cond, ["loss_mode"]), "x").length, 1);
  assert.equal(at(cond, ["no_such_field"]), undefined);
  assert.ok(at(cond, ["target", "devices"]), "allOf + $ref + nested properties resolve");
  assert.equal(at({ $ref: "#/components/schemas/BlockRequest" }, ["target", "dest"]), undefined, "/block target has no dest");
  const obj = { type: "object", properties: { loss_pct: { type: "number", minimum: 0, maximum: 100 }, bogus: { type: "number" } } };
  assert.equal(compat(obj, at(cond, ["overrides"]), "overrides").length, 1);
});

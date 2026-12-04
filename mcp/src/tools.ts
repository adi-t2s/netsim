// The tool table. The server registers these, and test/schema.test.mjs checks each one against docs/openapi.yaml.
//
// contract:
//   "openapi"  - the endpoint and its body are defined in docs/openapi.yaml.
//   "dhcp"     - follows the DHCP contract given to the MCP build (PLAN.md F33/F34): GET /dhcp,
//                POST /dhcp/rotate {target, every_s?, duration_s|hold, label?},
//                PUT /dhcp/reservations/{mac} {ip, name?}, DELETE /dhcp/reservations/{mac}.
//   "guessed"  - the endpoint exists in openapi.yaml as a placeholder (501, body `type: object`); the body
//                fields here are taken from REQUIREMENTS.md section 4 and must be checked once the router
//                implements the endpoint.
// pending: the router may not implement the endpoint yet (Phase 3/4); 404/405/501 become "not available yet".

import { z } from "zod";
import { clockUtc, conditionsText, notes, ruleCreated, statusText } from "./summary.js";

type Obj = Record<string, any>;
type Shape = Record<string, z.ZodType>;

export interface ToolDef {
  name: string;
  title: string;
  description: string;
  method: "GET" | "POST" | "PUT" | "PATCH" | "DELETE";
  /** OpenAPI-style path relative to /api/v1, e.g. /rules/{id}. */
  path: string;
  input: Shape;
  /** Args that fill {placeholders} in path (same name). */
  pathArgs?: string[];
  /** Args sent as query parameters. */
  queryArgs?: string[];
  /** Args used only by the MCP server (never sent). */
  localArgs?: string[];
  /** Arg name -> dotted path in the JSON body. Unlisted body args go at the top level under their own name. */
  bodyMap?: Record<string, string>;
  impairing?: boolean;
  readOnly?: boolean;
  pending?: boolean;
  contract: "openapi" | "dhcp" | "guessed";
  summarize: (data: Obj, args: Obj) => string;
  /** Optional post-processing of the JSON shown after the summary. */
  shape?: (data: Obj, args: Obj) => unknown;
}

// ---- shared argument shapes ------------------------------------------------------------------------

const REVERT =
  "It reverts automatically after duration_s seconds (1-3600). duration_s is required here; the router's own " +
  "default, when a caller leaves it out, is 300 s.";

const durationArgs: Shape = {
  duration_s: z
    .number()
    .min(1)
    .max(3600)
    .describe(
      "Required. Seconds until the router removes this automatically (1-3600). Pick deliberately: long enough for " +
        "the test, short enough that a forgotten rule cleans itself up. Ignored when hold is true.",
    ),
  hold: z
    .boolean()
    .optional()
    .describe(
      "DANGER: true keeps the rule with NO deadline. It never auto-reverts and stays until remove_rule or " +
        "reset_network. Leave this out unless the user explicitly asked for an indefinite impairment.",
    ),
};

const labelArg: Shape = {
  label: z
    .string()
    .min(1)
    .max(64)
    .optional()
    .describe("Optional note (1-64 characters) shown in status and the event log, e.g. the test name."),
};

const devicesArg = z
  .array(z.string())
  .min(1)
  .max(32)
  .optional()
  .describe(
    "Devices to impair: 1-32 IPv4 or MAC addresses from list_devices. Leave out to affect every device on the LAN.",
  );

const targetArgs: Shape = {
  devices: devicesArg,
  dest: z
    .string()
    .optional()
    .describe(
      "Only impair traffic to this destination: IPv4 address, CIDR (10.0.0.0/8) or domain name (re-resolved every " +
        "60 s). Leave out for every destination.",
    ),
};
const targetMap = { devices: "target.devices", dest: "target.dest" };

const pct = (what: string) => z.number().min(0).max(100).optional().describe(what);
const ms = (max: number, what: string) => z.number().min(0).max(max).optional().describe(what);

const conditionShape: Shape = {
  down_kbit: z
    .number()
    .min(0)
    .max(1000000)
    .optional()
    .describe("Download cap in kbit/s (router to device), 0 = no cap. 1000 = 1 Mbit/s."),
  up_kbit: z.number().min(0).max(1000000).optional().describe("Upload cap in kbit/s (device to router), 0 = no cap."),
  latency_ms: ms(10000, "Added ROUND-TRIP delay in ms, half each way. 200 makes ping about 200 ms slower."),
  down_latency_ms: ms(5000, "Added download delay in ms; overrides half of latency_ms."),
  up_latency_ms: ms(5000, "Added upload delay in ms; overrides half of latency_ms."),
  jitter_ms: ms(5000, "Delay variation in ms, each direction."),
  down_jitter_ms: ms(5000, "Download jitter in ms; overrides jitter_ms."),
  up_jitter_ms: ms(5000, "Upload jitter in ms; overrides jitter_ms."),
  jitter_corr_pct: pct("Correlation between successive delays, percent (0-100)."),
  loss_pct: pct("ROUND-TRIP packet loss in percent (0-100): about this share of request/response pairs fail."),
  down_loss_pct: pct("Download loss in percent; overrides the split of loss_pct."),
  up_loss_pct: pct("Upload loss in percent; overrides the split of loss_pct."),
  loss_mode: z.enum(["random", "burst"]).optional().describe("random (default) or burst (losses come in bursts)."),
  burst_len: z.number().min(1).max(100).optional().describe("Mean burst length in packets for loss_mode burst (default 3)."),
  corrupt_pct: pct("Percent of packets corrupted."),
  duplicate_pct: pct("Percent of packets duplicated."),
  reorder_pct: pct("Percent of packets reordered."),
};

const overridesArg = z
  .object(conditionShape)
  .strict()
  .optional()
  .describe("Condition values that replace the preset's, e.g. {\"loss_pct\": 5}. Same fields and units as set_conditions.");

const macArg = z
  .string()
  .regex(/^[0-9A-Fa-f]{2}(:[0-9A-Fa-f]{2}){5}$/)
  .describe("Device MAC address, e.g. a4:83:e7:12:34:56.");

const ruleIdArg = z.string().regex(/^r-[0-9]+$/).describe("Rule id as returned when it was created, e.g. r-7.");

// ---- helpers for summaries -------------------------------------------------------------------------

function presetsText(d: Obj): string {
  const p = d?.presets ?? {};
  const names = Object.keys(p);
  const lines = [`${names.length} presets:`];
  for (const n of names) {
    const v = p[n] ?? {};
    lines.push(`- ${n}${v.builtin === false ? " (custom)" : ""}: ${conditionsText(v)}${v.description ? ` - ${v.description}` : ""}`);
  }
  return lines.join("\n");
}

function devicesText(d: Obj): string {
  const devs: Obj[] = Array.isArray(d?.devices) ? d.devices : [];
  const lines = [`${devs.length} device${devs.length === 1 ? "" : "s"} on the LAN:`];
  for (const x of devs) {
    const nm = x.name ?? x.hostname;
    const rules = Array.isArray(x.rules) && x.rules.length ? `, rules ${x.rules.join(", ")}` : "";
    lines.push(`- ${x.ip} ${x.mac}${nm ? ` "${nm}"` : ""} ${x.connection ?? ""}${rules}${x.note ? ` (${x.note})` : ""}`);
  }
  return lines.join("\n");
}

function genericRule(what: string) {
  return (d: Obj, a: Obj) => (d && "id" in d && "expires_at" in d ? ruleCreated(what, d, a) : `${what}. ${notes(d)}`.trim());
}

// ---- the tools -------------------------------------------------------------------------------------

export const TOOLS: ToolDef[] = [
  {
    name: "get_status",
    title: "Get netsim status",
    description:
      "Everything netsim is doing right now: each active rule with its target, values, time left and kernel counters " +
      "(packets sent/dropped/delayed, to check an impairment is taking effect), plus warnings. Call this first, and " +
      "after a change if in doubt. Read-only.",
    method: "GET",
    path: "/status",
    input: {},
    readOnly: true,
    contract: "openapi",
    summarize: (d) => statusText(d),
  },
  {
    name: "list_devices",
    title: "List LAN devices",
    description:
      "Devices on the simulator's LAN (from ARP and DHCP leases) with IP, MAC, hostname, name, wired/wireless and the " +
      "rules that apply to each. Use it to find the device under test, then pass its IP or MAC in `devices`. Read-only.",
    method: "GET",
    path: "/devices",
    input: {},
    readOnly: true,
    contract: "openapi",
    summarize: devicesText,
  },
  {
    name: "list_presets",
    title: "List presets",
    description:
      "Built-in and custom network presets (good_4g, poor_4g, 3g, 2g_edge, congested_wifi, satellite, lossy, brownout, " +
      "...) with their bandwidth (kbit/s), added round-trip latency (ms), jitter (ms) and round-trip loss (%). Read-only.",
    method: "GET",
    path: "/presets",
    input: {},
    readOnly: true,
    contract: "openapi",
    summarize: presetsText,
  },
  {
    name: "apply_preset",
    title: "Apply a network preset",
    description:
      "Make the network behave like a named preset (e.g. poor_4g: 4 Mbit/s down, 1 Mbit/s up, +150 ms round trip, " +
      "60 ms jitter, 2% loss). To an app this looks like a slow, laggy, lossy mobile or Wi-Fi link: slower loads, " +
      "longer request times, occasional retries. Optional overrides change single values. Targets all devices unless " +
      "`devices` is given, and every destination unless `dest` is given. " +
      REVERT +
      " Call list_presets for names.",
    method: "POST",
    path: "/conditions",
    input: {
      preset: z.string().min(1).describe("Preset name from list_presets, e.g. poor_4g."),
      overrides: overridesArg,
      ...targetArgs,
      ...durationArgs,
      ...labelArg,
    },
    bodyMap: targetMap,
    impairing: true,
    contract: "openapi",
    summarize: (d, a) => ruleCreated(`Applied ${a.preset}`, d, a),
  },
  {
    name: "set_conditions",
    title: "Set custom link conditions",
    description:
      "Impair the link with custom values: bandwidth caps (kbit/s), added round-trip latency (ms), jitter (ms), " +
      "round-trip packet loss (%), plus corruption, duplication and reordering (%). Unset values mean no impairment. " +
      "To an app: slower transfers (caps), slow responses (latency), uneven timing (jitter), timeouts and retries " +
      "(loss). Give at least one value. Targets all devices unless `devices` is given. " +
      REVERT,
    method: "POST",
    path: "/conditions",
    input: { ...conditionShape, ...targetArgs, ...durationArgs, ...labelArg },
    bodyMap: targetMap,
    impairing: true,
    contract: "openapi",
    summarize: (d, a) => ruleCreated(`Applied ${conditionsText(d?.applied)}`, d, a),
  },
  {
    name: "start_outage",
    title: "Start an outage",
    description:
      "Cut the connection. mode drop: nothing is forwarded, connections hang and then time out. flap: down for down_s, " +
      "up for up_s, repeating (starts down). random: drops of min_s..max_s seconds at an average gap of " +
      "avg_interval_s. brownout: the link stays up but crawls (50 kbit/s, +1.5 s, 10% loss), so requests mostly time " +
      "out. The router's own API is never affected. " +
      REVERT,
    method: "POST",
    path: "/outage",
    input: {
      mode: z.enum(["drop", "flap", "brownout", "random"]).describe("drop, flap, brownout or random."),
      up_s: z.number().int().min(1).max(3600).optional().describe("flap only, required for flap: seconds up per cycle."),
      down_s: z.number().int().min(1).max(3600).optional().describe("flap only, required for flap: seconds down per cycle."),
      min_s: z.number().int().min(1).max(600).optional().describe("random only: shortest drop in seconds (default 2)."),
      max_s: z.number().int().min(1).max(600).optional().describe("random only: longest drop in seconds (default 15)."),
      avg_interval_s: z
        .number()
        .int()
        .min(2)
        .max(3600)
        .optional()
        .describe("random only: average seconds between drops (default 60)."),
      preset: z.string().optional().describe("brownout only: base preset (default brownout)."),
      overrides: overridesArg,
      ...targetArgs,
      ...durationArgs,
      ...labelArg,
    },
    bodyMap: targetMap,
    impairing: true,
    contract: "openapi",
    summarize: (d, a) => {
      const p = d?.applied ?? {};
      const extra =
        a.mode === "flap"
          ? ` (down ${p.down_s ?? a.down_s} s / up ${p.up_s ?? a.up_s} s)`
          : a.mode === "random"
            ? ` (drops ${p.min_s ?? a.min_s ?? 2}-${p.max_s ?? a.max_s ?? 15} s, every ~${p.avg_interval_s ?? a.avg_interval_s ?? 60} s)`
            : "";
      return ruleCreated(`Started ${a.mode} outage${extra}`, d, a);
    },
  },
  {
    name: "block_host",
    title: "Block a destination",
    description:
      "Make one destination (IP, CIDR or domain, optionally one port/protocol) fail while everything else works. " +
      "mode blackhole (default): packets vanish, the app hangs until its own timeout. refuse: connection refused / " +
      "unreachable at once, the app fails fast. kill_established: connections already open to dest are cut so a request " +
      "dies mid-flight, new connections work; repeat_every_s cuts again every N s. dest \"0.0.0.0/0\" means every " +
      "destination. " +
      REVERT,
    method: "POST",
    path: "/block",
    input: {
      dest: z.string().min(1).describe("IPv4 address, CIDR or domain name to block. \"0.0.0.0/0\" = every destination."),
      port: z.number().int().min(1).max(65535).optional().describe("Destination port (1-65535). Leave out for all ports."),
      proto: z.enum(["tcp", "udp", "any"]).optional().describe("tcp, udp or any (default)."),
      mode: z.enum(["blackhole", "refuse", "kill_established"]).optional().describe("blackhole (default), refuse or kill_established."),
      repeat_every_s: z
        .number()
        .int()
        .min(5)
        .max(3600)
        .optional()
        .describe("kill_established only: cut open connections again every N seconds (5-3600) until the rule ends."),
      devices: devicesArg,
      ...durationArgs,
      ...labelArg,
    },
    bodyMap: { devices: "target.devices" },
    impairing: true,
    contract: "openapi",
    summarize: (d, a) => {
      const port = a.port ? `:${a.port}` : "";
      const proto = a.proto && a.proto !== "any" ? `/${a.proto}` : "";
      const mode = a.mode ?? "blackhole";
      const what =
        mode === "kill_established"
          ? `Cutting open connections to ${a.dest}${port}${proto}${a.repeat_every_s ? ` every ${a.repeat_every_s} s` : " once"}`
          : `Blocked ${a.dest}${port}${proto} (${mode})`;
      return ruleCreated(what, d, a, "for");
    },
  },
  {
    // contract: guessed (REQUIREMENTS F12, F14). openapi.yaml has POST /dns as a 501 placeholder.
    name: "break_dns",
    title: "Break DNS",
    description:
      "Make DNS lookups fail for all names or a list of domains. mode timeout: lookups get no answer, apps hang then " +
      "report a network error. nxdomain: 'host not found'. servfail: 'server failure'. slow: answers arrive after " +
      "delay_ms. fail_pct makes DNS flaky instead of broken: only that share of lookups gets the fault, the rest " +
      "resolve normally; with sticky the choice is per name, so some names keep working and others keep failing. " +
      "block_doh also blocks DNS-over-HTTPS/TLS so apps cannot bypass the fault. " +
      REVERT +
      " May not be available on this router version yet.",
    method: "POST",
    path: "/dns",
    input: {
      mode: z.enum(["timeout", "nxdomain", "servfail", "slow"]).describe("timeout, nxdomain, servfail or slow."),
      delay_ms: z.number().int().min(1).max(30000).optional().describe("slow only: delay per answer in ms (1-30000)."),
      domains: z
        .array(z.string())
        .min(1)
        .max(32)
        .optional()
        .describe("Only these domain names (and their subdomains). Leave out for every name."),
      block_doh: z.boolean().optional().describe("Also block DNS-over-HTTPS and DNS-over-TLS (default false)."),
      fail_pct: z
        .number()
        .int()
        .min(1)
        .max(99)
        .optional()
        .describe("Percent of matching lookups that get the fault (1-99); the rest are answered normally. Leave out for all."),
      sticky: z
        .boolean()
        .optional()
        .describe("With fail_pct: decide per name instead of per lookup, so each name consistently works or fails."),
      devices: devicesArg,
      ...durationArgs,
      ...labelArg,
    },
    bodyMap: { devices: "target.devices" },
    impairing: true,
    pending: true,
    contract: "guessed",
    summarize: (d, a) =>
      genericRule(
        `DNS ${a.mode}${a.fail_pct ? ` for ${a.fail_pct}% of ${a.sticky ? "names" : "lookups"}` : ""}` +
          `${a.domains ? ` (${a.domains.join(", ")})` : a.fail_pct ? "" : " for every name"}`,
      )(d, a),
  },
  {
    // contract: guessed (REQUIREMENTS F15, F16). openapi.yaml has POST /uplink as a 501 placeholder. Hardware-pending.
    name: "switch_uplink",
    title: "Switch or kill an uplink",
    description:
      "Change the router's internet uplink. action select: use wan (Ethernet), cellular (4G/3G) or auto (failover). " +
      "action kill: take one uplink down to trigger failover. Apps see a short drop and, on a switch, a new public IP " +
      "(open connections break). " +
      REVERT.replace("It reverts", "The previous uplink is restored") +
      " Needs the real router (hardware-pending); may not be available yet.",
    method: "POST",
    path: "/uplink",
    input: {
      action: z.enum(["select", "kill"]).describe("select an uplink, or kill one."),
      uplink: z.enum(["wan", "cellular", "auto"]).describe("wan, cellular, or auto (select only)."),
      ...durationArgs,
      ...labelArg,
    },
    impairing: true,
    pending: true,
    contract: "guessed",
    summarize: (d, a) => genericRule(`Uplink ${a.action} ${a.uplink}`)(d, a),
  },
  {
    // contract: guessed (REQUIREMENTS F18). openapi.yaml has POST /wifi/kick as a 501 placeholder. Hardware-pending.
    name: "kick_wifi_client",
    title: "Disconnect a Wi-Fi client",
    description:
      "Disconnect a Wi-Fi device by MAC, once or every repeat_every_s seconds. The device drops off Wi-Fi and " +
      "reconnects after a few seconds; apps see the network vanish and come back. Repeats stop after duration_s. " +
      "Needs the real router (hardware-pending); may not be available yet.",
    method: "POST",
    path: "/wifi/kick",
    input: {
      mac: macArg,
      repeat_every_s: z.number().int().min(5).max(3600).optional().describe("Kick again every N seconds. Leave out to kick once."),
      ...durationArgs,
      ...labelArg,
    },
    impairing: true,
    pending: true,
    contract: "guessed",
    summarize: (d, a) => genericRule(`Kicked ${a.mac}${a.repeat_every_s ? ` every ${a.repeat_every_s} s` : ""}`)(d, a),
  },
  {
    name: "list_scenarios",
    title: "List scenarios",
    description:
      "Scenarios: named sequences of impairments with hold times (e.g. gradual degrade then recover, drop 30 s " +
      "mid-session, flaky evening). Read-only. May not be available on this router version yet.",
    method: "GET",
    path: "/scenarios",
    input: {},
    readOnly: true,
    pending: true,
    contract: "openapi",
    summarize: (d) => {
      const s = d?.scenarios;
      const names = Array.isArray(s) ? s.map((x: Obj) => x?.name ?? String(x)) : s && typeof s === "object" ? Object.keys(s) : [];
      return names.length ? `${names.length} scenarios: ${names.join(", ")}` : "Scenarios:";
    },
  },
  {
    name: "run_scenario",
    title: "Run a scenario",
    description:
      "Start a named scenario (see list_scenarios). It applies each step in turn for that step's hold time; the " +
      "scenario's own steps set the timing and it ends by itself. stop_scenario or reset_network ends it early and " +
      "cleans up. May not be available on this router version yet.",
    method: "POST",
    path: "/scenarios/{name}/run",
    input: { name: z.string().min(1).describe("Scenario name from list_scenarios.") },
    pathArgs: ["name"],
    pending: true,
    contract: "openapi",
    summarize: (d, a) => `Started scenario ${a.name}.${notes(d)}`,
  },
  {
    name: "stop_scenario",
    title: "Stop the scenario",
    description: "Stop the running scenario. Stopping resets the network to clean. May not be available yet.",
    method: "POST",
    path: "/scenarios/stop",
    input: {},
    pending: true,
    contract: "openapi",
    summarize: () => "Scenario stopped.",
  },
  {
    name: "remove_rule",
    title: "Remove one rule",
    description: "Remove one active rule now (its impairment stops at once). Other rules stay. Ids come from get_status.",
    method: "DELETE",
    path: "/rules/{id}",
    input: { id: ruleIdArg },
    pathArgs: ["id"],
    contract: "openapi",
    summarize: (d) => `Removed ${d?.removed}. ${d?.state ? statusText(d.state) : ""}`.trim(),
  },
  {
    name: "extend_rule",
    title: "Extend or hold a rule",
    description:
      "Change a running rule's deadline without recreating it. Send exactly ONE of: duration_s (new deadline = now + " +
      "duration_s, 1-3600), or hold: true (DANGER: no deadline, the rule never auto-reverts until remove_rule or " +
      "reset_network; only if the user asked).",
    method: "PATCH",
    path: "/rules/{id}",
    input: {
      id: ruleIdArg,
      duration_s: z.number().min(1).max(3600).optional().describe("New deadline: now + this many seconds (1-3600)."),
      hold: z.literal(true).optional().describe("true = remove the deadline. Never auto-reverts. Do not combine with duration_s."),
    },
    pathArgs: ["id"],
    contract: "openapi",
    summarize: (d) =>
      d?.hold
        ? `Rule ${d.id} is now held with no deadline. It will NOT auto-revert: remove it with remove_rule("${d.id}") or reset_network.${notes(d)}`
        : `Rule ${d?.id} now reverts at ${clockUtc(d?.expires_at) ?? d?.expires_at}.${notes(d)}`,
  },
  {
    name: "reset_network",
    title: "Reset the network",
    description:
      "Remove every rule and all netsim state: the network is clean again within 2 s. Always safe, idempotent. Call " +
      "it at the end of every test.",
    method: "POST",
    path: "/reset",
    input: {},
    contract: "openapi",
    summarize: (d) => (d?.reset ? "Network reset: no impairments active." : "Reset sent.") + (d?.state ? "\n" + statusText(d.state) : ""),
  },
  {
    name: "get_event_log",
    title: "Get the event log",
    description:
      "netsim's event log (UTC timestamps with milliseconds): every change, auto-revert and scenario step, with its " +
      "source (api, panel, mcp, controller) and parameters. Use it to line up impairments against app logs. Read-only.",
    method: "GET",
    path: "/log",
    input: {
      since: z
        .string()
        .regex(/^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(\.[0-9]{1,3})?Z$/)
        .optional()
        .describe("Only events after this UTC time, e.g. 2026-12-04T14:00:00.000Z."),
      max_events: z
        .number()
        .int()
        .min(1)
        .max(1000)
        .optional()
        .describe("Return at most this many of the newest events (default 100). Applied by the MCP server."),
    },
    queryArgs: ["since"],
    localArgs: ["max_events"],
    readOnly: true,
    contract: "openapi",
    shape: (d, a) => {
      const ev: Obj[] = Array.isArray(d?.events) ? d.events : [];
      return { events: ev.slice(-(a.max_events ?? 100)) };
    },
    summarize: (d, a) => {
      const ev: Obj[] = Array.isArray(d?.events) ? d.events : [];
      const shown = ev.slice(-(a.max_events ?? 100));
      const head =
        shown.length < ev.length ? `${ev.length} events; showing the newest ${shown.length}:` : `${ev.length} events:`;
      const lines = shown.map(
        (e) => `${e.ts} ${e.source} ${e.action}${e.rule ? " " + e.rule : ""}${e.label ? ` "${e.label}"` : ""}`,
      );
      return [head, ...lines].join("\n");
    },
  },
  {
    name: "name_device",
    title: "Name a device",
    description:
      "Give a LAN device a readable name (1-32 characters, no quotes or backslashes) by MAC. The name shows in " +
      "list_devices, rule views and the log, and is kept across reboots. Changes no network behaviour.",
    method: "PUT",
    path: "/devices/{mac}",
    input: { mac: macArg, name: z.string().min(1).max(32).describe("The name, e.g. \"Test iPhone\".") },
    pathArgs: ["mac"],
    contract: "openapi",
    summarize: (d) => `Named ${d?.mac} "${d?.name}".`,
  },

  // ---- DHCP (contract "dhcp": being added to the API by another agent; see the header) -----------------
  {
    name: "get_dhcp",
    title: "Get DHCP state",
    description:
      "The router's DHCP pool, current leases and IP reservations, plus any running IP rotation. Read-only. May not " +
      "be available on this router version yet.",
    method: "GET",
    path: "/dhcp",
    input: {},
    readOnly: true,
    pending: true,
    contract: "dhcp",
    summarize: () => "DHCP state:",
  },
  {
    name: "rotate_ips",
    title: "Rotate device IP addresses",
    description:
      "Make devices get new IP addresses from the DHCP pool, once or every every_s seconds. To an app this looks " +
      "like the phone changing network: open connections break and it must reconnect. Leave out `devices` for all " +
      "devices (reserved IPs are left alone unless chosen). Wi-Fi clients may need a kick to renew at once. " +
      REVERT.replace("It reverts", "The normal pool is restored") +
      " May not be available yet.",
    method: "POST",
    path: "/dhcp/rotate",
    input: {
      devices: z
        .array(z.string())
        .min(1)
        .max(32)
        .optional()
        .describe("MAC addresses of the devices to move. Leave out for every device."),
      every_s: z.number().int().min(60).max(3600).optional().describe("Rotate again every N seconds (60-3600). Leave out to rotate once."),
      ...durationArgs,
      ...labelArg,
    },
    bodyMap: { devices: "target.devices" },
    impairing: true,
    pending: true,
    contract: "dhcp",
    summarize: (d, a) => genericRule(`Rotating IPs${a.every_s ? ` every ${a.every_s} s` : " once"}`)(d, a),
  },
  {
    name: "reserve_ip",
    title: "Reserve an IP for a device",
    description:
      "Pin a device (MAC) to a fixed IP inside the LAN subnet, with an optional name. This is configuration and " +
      "survives reboots; remove it with remove_reservation. May not be available yet.",
    method: "PUT",
    path: "/dhcp/reservations/{mac}",
    input: {
      mac: macArg,
      ip: z.string().min(7).describe("IPv4 address in the LAN subnet, not the router's, not already reserved."),
      name: z.string().min(1).max(32).optional().describe("Optional device name."),
    },
    pathArgs: ["mac"],
    pending: true,
    contract: "dhcp",
    summarize: (d, a) => `Reserved ${d?.ip ?? a.ip} for ${d?.mac ?? a.mac}.`,
  },
  {
    name: "remove_reservation",
    title: "Remove an IP reservation",
    description: "Remove a device's fixed-IP reservation. May not be available yet.",
    method: "DELETE",
    path: "/dhcp/reservations/{mac}",
    input: { mac: macArg },
    pathArgs: ["mac"],
    pending: true,
    contract: "dhcp",
    summarize: (_d, a) => `Removed the reservation for ${a.mac}.`,
  },
];

// ---- request building --------------------------------------------------------------------------------

export function bodyArgs(t: ToolDef): string[] {
  const skip = new Set([...(t.pathArgs ?? []), ...(t.queryArgs ?? []), ...(t.localArgs ?? [])]);
  return Object.keys(t.input).filter((k) => !skip.has(k));
}

/** Body path for an arg, e.g. devices -> ["target", "devices"]. */
export function bodyPath(t: ToolDef, arg: string): string[] {
  return (t.bodyMap?.[arg] ?? arg).split(".");
}

export function buildRequest(t: ToolDef, args: Obj) {
  let path = t.path;
  for (const p of t.pathArgs ?? []) path = path.replace(`{${p}}`, encodeURIComponent(String(args[p])));
  const query: Record<string, string | undefined> = {};
  for (const q of t.queryArgs ?? []) if (args[q] !== undefined && args[q] !== null) query[q] = String(args[q]);
  const body: Obj = {};
  for (const k of bodyArgs(t)) {
    const v = args[k];
    if (v === undefined || v === null) continue; // the router rejects unknown fields; never send nulls
    const parts = bodyPath(t, k);
    let o = body;
    for (const p of parts.slice(0, -1)) o = o[p] ??= {};
    o[parts[parts.length - 1]] = v;
  }
  return { method: t.method, path, query, body };
}


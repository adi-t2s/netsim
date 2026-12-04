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
import { OVERVIEW } from "./overview.js";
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
  /** Fields always sent in the body, whatever the args (e.g. {"state": "off"} for POST /power). */
  fixedBody?: Obj;
  /** Answered by the MCP server itself, without calling the router (method and path are then unused). */
  local?: boolean;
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

function lookupsText(d: Obj): string {
  if (d?.enabled === false) return `Recent lookups are turned off on the router. ${d.note ?? ""}`.trim();
  const devs: Obj[] = Array.isArray(d?.devices) ? d.devices : [];
  if (!devs.length) return "No lookups seen yet. Names appear a few seconds after a device looks them up.";
  const lines = [`Lookups by ${devs.length} device${devs.length === 1 ? "" : "s"} (newest first):`];
  for (const x of devs) {
    lines.push(`- ${x.mac ?? "unknown MAC"} ${x.ip ?? ""}${x.name ? ` "${x.name}"` : ""}, last ${clockUtc(x.last_seen) ?? x.last_seen}:`);
    for (const l of x.lookups ?? [])
      lines.push(`    ${l.name}: ${sizeText(l.bytes)} (${l.count}x, last ${clockUtc(l.last_seen) ?? l.last_seen})`);
  }
  return lines.join("\n");
}

function sizeText(b: unknown): string {
  if (typeof b !== "number") return "? data";
  if (b < 1000) return `${b} B`;
  if (b < 1e6) return `${(b / 1e3).toFixed(1)} kB`;
  if (b < 1e9) return `${(b / 1e6).toFixed(1)} MB`;
  return `${(b / 1e9).toFixed(2)} GB`;
}

/** Each device's names by data (bytes), most first, so the backends the app really uses come first. */
function lookupsByBytes(d: Obj): Obj {
  if (!Array.isArray(d?.devices)) return d;
  return {
    ...d,
    devices: d.devices.map((x: Obj) => ({
      ...x,
      lookups: Array.isArray(x.lookups) ? [...x.lookups].sort((a: Obj, b: Obj) => (b.bytes ?? 0) - (a.bytes ?? 0)) : x.lookups,
    })),
  };
}

function genericRule(what: string) {
  return (d: Obj, a: Obj) => (d && "id" in d && "expires_at" in d ? ruleCreated(what, d, a) : `${what}. ${notes(d)}`.trim());
}

// ---- the tools -------------------------------------------------------------------------------------

export const TOOLS: ToolDef[] = [
  {
    name: "get_overview",
    title: "netsim overview",
    description:
      "What netsim can do and how to use it well: the rule model, every capability grouped by what you want to " +
      "simulate with the tool for each, the safety rules and worked examples. Call this first if you are new to netsim. " +
      "Answered by the MCP server itself; read-only.",
    method: "GET",
    path: "",
    input: {},
    readOnly: true,
    local: true,
    contract: "openapi",
    summarize: () => OVERVIEW,
  },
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
    name: "recent_lookups",
    title: "Recent DNS lookups per device",
    description:
      "The host names each LAN device looked up through the router lately (up to 40 per device), sorted by the data " +
      "the device exchanged with each (bytes, approximate, both directions), most first, with lookup counts and times. " +
      "The names at the top are the backends the app really uses; pass one to block_host as dest. Devices " +
      "using their own encrypted DNS (DoH/DoT) don't show, nor do devices under an active break_dns rule. Names show " +
      "up to about 3 s after the lookup. Read-only.",
    method: "GET",
    path: "/lookups",
    input: {
      device: macArg.optional().describe("Only this device (MAC address from list_devices). Leave out for every device."),
    },
    queryArgs: ["device"],
    readOnly: true,
    pending: true,
    contract: "openapi",
    shape: (d) => lookupsByBytes(d),
    summarize: (d) => lookupsText(lookupsByBytes(d)),
  },
  {
    name: "clear_lookups",
    title: "Forget recent lookups",
    description:
      "Forget every device's recent DNS lookups, so that recent_lookups afterwards shows only what devices look up " +
      "from now on (e.g. clear, open one screen of the app, then call recent_lookups). Changes no network behaviour.",
    method: "DELETE",
    path: "/lookups",
    input: {},
    pending: true,
    contract: "openapi",
    summarize: () => "Recent lookups cleared; names are collected again from the next lookup on.",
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
    name: "save_preset",
    title: "Save a custom preset",
    description:
      "Create or replace a custom network preset (configuration: kept across reboots) with the same values as " +
      "set_conditions, e.g. the shop's own Wi-Fi as measured. Built-in presets can't be changed (409). Apply it " +
      "afterwards with apply_preset. Changes no network behaviour by itself.",
    method: "PUT",
    path: "/presets/{name}",
    input: {
      name: z
        .string()
        .regex(/^[a-z0-9][a-z0-9_-]{0,31}$/)
        .describe("Preset name: 1-32 characters, a-z 0-9 _ -, starting with a letter or digit, e.g. shop_wifi."),
      description: z.string().max(200).optional().describe("Optional description (up to 200 characters)."),
      ...conditionShape,
    },
    pathArgs: ["name"],
    contract: "openapi",
    summarize: (d, a) => `Saved preset ${d?.name ?? a.name}: ${conditionsText(d?.preset)}.${notes(d)}`,
  },
  {
    name: "delete_preset",
    title: "Delete a custom preset",
    description: "Delete a custom preset (configuration). Built-in presets can't be deleted (409). Rules already applied from it keep their values.",
    method: "DELETE",
    path: "/presets/{name}",
    input: { name: z.string().regex(/^[a-z0-9][a-z0-9_-]{0,31}$/).describe("Custom preset name from list_presets.") },
    pathArgs: ["name"],
    contract: "openapi",
    summarize: (d, a) => `Deleted preset ${d?.deleted ?? a.name}.`,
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
      "out. large_packets: packets bigger than max_bytes vanish silently in both directions (a path-MTU black hole): " +
      "pings, DNS and small requests work, but big downloads/uploads stall. The router's own API is never affected. " +
      REVERT,
    method: "POST",
    path: "/outage",
    input: {
      mode: z
        .enum(["drop", "flap", "brownout", "random", "large_packets"])
        .describe("drop, flap, brownout, random or large_packets."),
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
      max_bytes: z
        .number()
        .int()
        .min(576)
        .max(1480)
        .optional()
        .describe("large_packets only: largest IP packet in bytes, headers included, that still gets through (576-1480, default 1400)."),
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
            : a.mode === "large_packets"
              ? ` (packets over ${p.max_bytes ?? a.max_bytes ?? 1400} bytes dropped)`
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
      "dies mid-flight, new connections work; repeat_every_s cuts again every N s. down_s + up_s (blackhole or refuse " +
      "only) make it on and off: blocked for down_s, reachable for up_s, repeating, starting blocked. " +
      "dest \"0.0.0.0/0\" means every destination. " +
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
      down_s: z
        .number()
        .int()
        .min(1)
        .max(3600)
        .optional()
        .describe("On and off (with up_s; blackhole or refuse only): seconds blocked per cycle (1-3600)."),
      up_s: z
        .number()
        .int()
        .min(1)
        .max(3600)
        .optional()
        .describe("On and off (with down_s): seconds reachable per cycle (1-3600)."),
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
          : a.down_s && a.up_s
            ? `Blocking ${a.dest}${port}${proto} (${mode}) on and off: ${a.down_s} s blocked, ${a.up_s} s reachable, starting blocked`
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
    // Hardware-pending (F15, F16): the rig has an Ethernet WAN and no modem.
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
      uplink: z.enum(["wan", "cellular", "auto"]).describe("wan, cellular, or auto (select only: both up, failover decides)."),
      ...durationArgs,
      ...labelArg,
    },
    impairing: true,
    pending: true,
    contract: "openapi",
    summarize: (d, a) => genericRule(`Uplink ${a.action} ${a.uplink}`)(d, a),
  },
  {
    name: "get_uplink",
    title: "Uplink and modem status",
    description:
      "The router's internet uplinks (wan Ethernet, cellular 4G/3G): which are up, which one carries traffic, the " +
      "modem's state (registration, signal, radio mode) and netsim's active uplink rules. Read-only. Needs the real " +
      "router for the modem parts (hardware-pending).",
    method: "GET",
    path: "/uplink",
    input: {},
    readOnly: true,
    pending: true,
    contract: "openapi",
    summarize: () => "Uplinks and modem:",
  },
  {
    name: "modem_action",
    title: "Restart the modem or force 4G/3G",
    description:
      "Cellular modem faults. action modem_restart: the cellular uplink goes down and the modem's radio is turned " +
      "off (mode radio, default) or the modem reboots (mode reset) for duration_s (default 15 s), then it re-registers " +
      "(about 20-60 s): apps see the mobile connection vanish and return with a new public IP. action modem_mode: force " +
      "4g (LTE only) or 3g (UMTS only) for duration_s; auto removes it. The original mode is restored when the rule " +
      "ends (it reverts automatically). Needs the real router (hardware-pending).",
    method: "POST",
    path: "/uplink",
    input: {
      action: z.enum(["modem_restart", "modem_mode"]).describe("modem_restart or modem_mode."),
      mode: z
        .enum(["radio", "reset", "auto", "4g", "3g"])
        .optional()
        .describe("modem_restart: radio (default) or reset. modem_mode: 4g, 3g, or auto (remove the forced mode)."),
      ...durationArgs,
      ...labelArg,
    },
    impairing: true,
    pending: true,
    contract: "openapi",
    summarize: (d, a) => genericRule(`Modem ${a.action}${a.mode ? " " + a.mode : ""}`)(d, a),
  },
  {
    name: "restore_uplink",
    title: "Restore uplinks",
    description:
      "Undo uplink rules now: remove the rules that hold wan, cellular or all uplinks down (kill, a select of the other " +
      "uplink, a modem restart). Safe; other rules stay.",
    method: "POST",
    path: "/uplink",
    input: { uplink: z.enum(["wan", "cellular", "all"]).describe("wan, cellular or all.") },
    fixedBody: { action: "restore" },
    pending: true,
    contract: "openapi",
    summarize: (d, a) => `Uplink ${a.uplink} restored.${Array.isArray(d?.removed) ? ` Removed rules: ${d.removed.join(", ") || "none"}.` : ""}`,
  },
  {
    // Hardware-pending (F18): the rig has no Wi-Fi, so the router answers 409 wifi_unavailable there.
    name: "kick_wifi_client",
    title: "Disconnect a Wi-Fi client",
    description:
      "Disconnect a Wi-Fi device by MAC, once or every repeat_every_s seconds, or every Wi-Fi device at once with " +
      "mac \"all\" (once; the device sending the request is skipped). The device drops off Wi-Fi and " +
      "reconnects after a few seconds; apps see the network vanish and come back. Repeats stop after duration_s. " +
      "Needs the real router (hardware-pending); may not be available yet.",
    method: "POST",
    path: "/wifi/kick",
    input: {
      mac: z
        .string()
        .regex(/^([0-9A-Fa-f]{2}(:[0-9A-Fa-f]{2}){5}|all)$/)
        .describe("The Wi-Fi client's MAC address, e.g. a4:83:e7:12:34:56, or \"all\" for every Wi-Fi client (once)."),
      repeat_every_s: z
        .number()
        .int()
        .min(5)
        .max(3600)
        .optional()
        .describe("Kick again every N seconds. Leave out to kick once. Not with mac \"all\"."),
      ...durationArgs,
      ...labelArg,
    },
    impairing: true,
    pending: true,
    contract: "openapi",
    summarize: (d, a) =>
      a.mac === "all" && Array.isArray(d?.kicked)
        ? `Kicked ${d.kicked.length} Wi-Fi client${d.kicked.length === 1 ? "" : "s"}${d.kicked.length ? ": " + d.kicked.join(", ") : ""}.${notes(d)}`
        : genericRule(`Kicked ${a.mac}${a.repeat_every_s ? ` every ${a.repeat_every_s} s` : ""}`)(d, a),
  },
  {
    name: "get_wifi",
    title: "Wi-Fi status",
    description:
      "The router's radios, access points, transmit power now and the maximum, connected Wi-Fi clients (MACs, for " +
      "kick_wifi_client), active kick bans and power overrides. Read-only. available: false means no access point is " +
      "up (the Docker test rig has no Wi-Fi). Hardware-pending.",
    method: "GET",
    path: "/wifi",
    input: {},
    readOnly: true,
    pending: true,
    contract: "openapi",
    summarize: (d) => {
      const c: Obj[] = Array.isArray(d?.clients) ? d.clients : [];
      return d?.available === false
        ? "No Wi-Fi access point is up on this router."
        : `Wi-Fi up; ${c.length} client${c.length === 1 ? "" : "s"}${c.length ? ": " + c.map((x) => x.mac).join(", ") : ""}.`;
    },
  },
  {
    name: "set_wifi_txpower",
    title: "Weaken the Wi-Fi signal",
    description:
      "Lower the router's Wi-Fi transmit power (dBm, 0-20; the TL-MR6400 maximum is 20) to simulate a weak signal: " +
      "devices further away get slow, lossy Wi-Fi or lose it. It reverts automatically to the radio's own setting after " +
      "duration_s. 5 dBm or less from a device that is itself on Wi-Fi is refused (409 would_cut_requester). Needs the " +
      "real router (hardware-pending).",
    method: "POST",
    path: "/wifi/txpower",
    input: {
      dbm: z.number().min(0).max(20).describe("Transmit power in dBm (0-20), e.g. 8 for a weak signal."),
      radio: z.string().optional().describe("Radio name such as radio0; only needed if several radios are up."),
      ...durationArgs,
      ...labelArg,
    },
    impairing: true,
    pending: true,
    contract: "openapi",
    summarize: (d, a) => genericRule(`Wi-Fi power set to ${a.dbm} dBm`)(d, a),
  },
  {
    name: "restart_wifi",
    title: "Restart Wi-Fi",
    description:
      "Restart the Wi-Fi radios once: every Wi-Fi device disconnects, the radio is back 2 s later and devices " +
      "reconnect by themselves within about 5-15 s. A one-shot action (no rule, nothing to revert). Refused from a " +
      "device that is itself on Wi-Fi (409 would_cut_requester): send it from a wired device. Hardware-pending.",
    method: "POST",
    path: "/wifi/restart",
    input: {
      radio: z.string().optional().describe("Only this radio (e.g. radio0). Leave out for every radio."),
      ...labelArg,
    },
    pending: true,
    contract: "openapi",
    summarize: (d) =>
      `Wi-Fi restarted (${Array.isArray(d?.restarted) ? d.restarted.join(", ") : "radios"}): ${d?.clients_disconnected ?? "?"} ` +
      `client(s) disconnected, radio back in ${d?.back_in_s ?? 2} s; devices reconnect by themselves.`,
  },
  {
    name: "turn_off_router",
    title: "Turn the router off",
    description:
      "Make the router behave as if it lost power: no internet, LAN devices can't reach each other or the router (no " +
      "DHCP, DNS, ping, ARP), Wi-Fi down; after duration_s it boots back over boot_s seconds (LAN first, then " +
      "services). The device that sends this keeps the netsim API and nothing else, so it can turn the router back " +
      "on. " +
      REVERT +
      " (It reverts = the router boots back.) turn_on_router ends it early. One at a time (409 already_off).",
    method: "POST",
    path: "/power",
    input: {
      boot_s: z
        .number()
        .min(0)
        .max(120)
        .optional()
        .describe("Boot time after the off time, 0-120 s (default 30): LAN back first, internet last. 0 = all back at once."),
      ...durationArgs,
      ...labelArg,
    },
    fixedBody: { state: "off" },
    impairing: true,
    contract: "openapi",
    summarize: (d, a) => genericRule(`Router turned off${a.boot_s !== undefined ? `, ${a.boot_s} s boot` : ""}`)(d, a),
  },
  {
    name: "turn_on_router",
    title: "Turn the router back on",
    description: "End a turn_off_router at once: everything is back within 2 s, without the boot. Safe if it isn't off.",
    method: "POST",
    path: "/power",
    input: {},
    fixedBody: { state: "on" },
    contract: "openapi",
    summarize: (d) => (d?.removed ? `Router back on (rule ${d.removed} removed).` : "The router was not turned off; nothing changed."),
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
    input: {
      name: z.string().min(1).describe("Scenario name from list_scenarios."),
      params: z
        .record(z.string(), z.string().max(253))
        .optional()
        .describe("A value for each param the scenario declares, e.g. {\"dest\": \"api.example.com\"} for backend_down."),
      devices: devicesArg,
      ...labelArg,
    },
    pathArgs: ["name"],
    bodyMap: { devices: "target.devices" },
    pending: true,
    contract: "openapi",
    summarize: (d, a) => {
      const sc = d?.scenario ?? {};
      return `Started scenario ${a.name}: step ${sc.step ?? 1} of ${sc.steps ?? "?"}${sc.ends_at ? `, ends ${clockUtc(sc.ends_at)}` : ""}.${notes(d)}`;
    },
  },
  {
    name: "get_scenario",
    title: "Show one scenario",
    description: "One scenario's steps (action, body, hold_s, note), params and total length. Read-only.",
    method: "GET",
    path: "/scenarios/{name}",
    input: { name: z.string().regex(/^[a-z0-9][a-z0-9_-]{0,31}$/).describe("Scenario name from list_scenarios.") },
    pathArgs: ["name"],
    readOnly: true,
    pending: true,
    contract: "openapi",
    summarize: (d, a) => {
      const st: Obj[] = Array.isArray(d?.scenario?.steps) ? d.scenario.steps : [];
      return [`Scenario ${a.name} (${d?.scenario?.total_s ?? "?"} s, ${st.length} steps):`,
        ...st.map((x, i) => `${i + 1}. ${x.action} ${x.body ? JSON.stringify(x.body) : ""} for ${x.hold_s} s${x.optional ? " (optional)" : ""}${x.note ? ` - ${x.note}` : ""}`)].join("\n");
    },
  },
  {
    name: "save_scenario",
    title: "Save a custom scenario",
    description:
      "Create or replace a custom scenario: an ordered list of steps, each running one action for hold_s seconds. " +
      "Actions: conditions, outage, block, dns, dhcp_rotate, uplink, power, wifi_kick, wifi_txpower, wifi_restart (body = " +
      "that endpoint's request body, as for apply_preset/set_conditions, start_outage, block_host, break_dns, " +
      "rotate_ips (target.devices), switch_uplink, turn_off_router (state off), kick_wifi_client, set_wifi_txpower, " +
      "restart_wifi), plus wait, clear, remove ({\"step\": N}) and reset. No hold in bodies. optional: true skips a step " +
      "that fails instead of stopping. Bodies are checked now (power and wifi_* when they run). Saved across reboots; " +
      "changes no network behaviour until run_scenario.",
    method: "PUT",
    path: "/scenarios/{name}",
    input: {
      name: z
        .string()
        .regex(/^[a-z0-9][a-z0-9_-]{0,31}$/)
        .describe("Scenario name: 1-32 characters, a-z 0-9 _ -; \"stop\" is reserved."),
      description: z.string().max(200).optional().describe("What the scenario simulates (up to 200 characters)."),
      params: z
        .record(z.string(), z.object({ description: z.string().max(200).optional(), example: z.string().max(253) }).strict())
        .optional()
        .describe("Up to 8 run-time params used as ${name} in step bodies, each with an example value used to check the steps."),
      steps: z
        .array(
          z
            .object({
              action: z.string().describe("Step action, e.g. conditions, outage, block, wait."),
              body: z.record(z.string(), z.any()).optional().describe("The endpoint's request body."),
              hold_s: z.number().min(1).max(3600).describe("How long the step lasts, 1-3600 s."),
              note: z.string().max(100).optional().describe("Shown while the step runs."),
              optional: z.boolean().optional().describe("true: skip the step if it fails when it runs."),
            })
            .strict(),
        )
        .min(1)
        .max(64)
        .describe("1-64 steps in order; hold times add up to at most 14400 s."),
    },
    pathArgs: ["name"],
    pending: true,
    contract: "openapi",
    summarize: (d, a) => `Saved scenario ${d?.name ?? a.name} (${d?.scenario?.total_s ?? "?"} s). Run it with run_scenario.${notes(d)}`,
  },
  {
    name: "delete_scenario",
    title: "Delete a custom scenario",
    description: "Delete a custom scenario. Built-in scenarios can't be deleted (409). A running scenario keeps running.",
    method: "DELETE",
    path: "/scenarios/{name}",
    input: { name: z.string().regex(/^[a-z0-9][a-z0-9_-]{0,31}$/).describe("Custom scenario name.") },
    pathArgs: ["name"],
    pending: true,
    contract: "openapi",
    summarize: (d, a) => `Deleted scenario ${d?.deleted ?? a.name}.`,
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
  {
    name: "forget_device_name",
    title: "Remove a device's name",
    description: "Remove the readable name given to a device with name_device (404 if it has none). Changes no network behaviour.",
    method: "DELETE",
    path: "/devices/{mac}",
    input: { mac: macArg },
    pathArgs: ["mac"],
    contract: "openapi",
    summarize: (d, a) => `Removed the name of ${d?.mac ?? a.mac}.`,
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
  const body: Obj = { ...(t.fixedBody ?? {}) };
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


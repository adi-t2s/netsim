// Short text summaries shown before the JSON. Built from the router's response, not from the request.

type Obj = Record<string, any>;

export function clockUtc(iso: unknown): string | null {
  if (typeof iso !== "string") return null;
  const m = /T(\d{2}:\d{2}:\d{2})/.exec(iso);
  return m ? `${m[1]} UTC` : null;
}

export function targetText(target: unknown): string {
  const t = (target ?? {}) as Obj;
  const devs = Array.isArray(t.devices) ? t.devices.join(", ") : "all devices";
  return t.dest ? `${devs} (traffic to ${t.dest})` : devs;
}

function ruleRemaining(data: Obj, id: string): number | null {
  const rules = data?.state?.rules;
  if (!Array.isArray(rules)) return null;
  const r = rules.find((x: Obj) => x?.id === id);
  return typeof r?.remaining_s === "number" ? r.remaining_s : null;
}

/** "Applied poor_4g to 192.168.8.120 for 120 s. Reverts 14:32:10 UTC. Rule r-7." plus clamped/warning notes. */
export function ruleCreated(what: string, data: Obj, args: Obj = {}, prep = "to"): string {
  const id = String(data?.id ?? "?");
  let s = `${what} ${prep} ${targetText(data?.target)}`;
  if (data?.hold === true || data?.expires_at === null) {
    s += `, held with no deadline. It will NOT auto-revert: remove it with remove_rule("${id}") or reset_network.`;
  } else {
    // The requested duration, unless the router clamped it; then what the router reports as left.
    const clampedDur = Array.isArray(data?.clamped) && data.clamped.includes("duration_s");
    const left = ruleRemaining(data, id);
    const secs =
      args.duration_s !== undefined && !clampedDur ? args.duration_s : left !== null ? Math.ceil(left - 0.05) : undefined;
    if (secs !== undefined) s += ` for ${secs} s`;
    const at = clockUtc(data?.expires_at);
    s += at ? `. Reverts ${at}.` : ".";
  }
  s += ` Rule ${id}.`;
  return s + notes(data);
}

export function notes(data: Obj): string {
  let s = "";
  if (Array.isArray(data?.clamped) && data.clamped.length) s += ` Clamped into range: ${data.clamped.join(", ")}.`;
  if (data?.warning) s += ` Warning: ${data.warning}`;
  if (Array.isArray(data?.resolved) && data.resolved.length) s += ` Resolved to ${data.resolved.join(", ")}.`;
  if (typeof data?.flows_marked === "number") s += ` Connections cut now: ${data.flows_marked}.`;
  return s;
}

const COND_LABELS: [string, string][] = [
  ["down_kbit", "down %s kbit/s"],
  ["up_kbit", "up %s kbit/s"],
  ["latency_ms", "+%s ms RTT"],
  ["jitter_ms", "jitter %s ms"],
  ["loss_pct", "loss %s%%"],
  ["corrupt_pct", "corrupt %s%%"],
  ["duplicate_pct", "duplicate %s%%"],
  ["reorder_pct", "reorder %s%%"],
];

export function conditionsText(applied: unknown): string {
  const a = (applied ?? {}) as Obj;
  const parts = COND_LABELS.filter(([k]) => typeof a[k] === "number" && a[k] !== 0).map(([k, f]) =>
    f.replace("%s", String(a[k])).replace("%%", "%"),
  );
  if (a.loss_mode === "burst") parts.push("bursty loss");
  return parts.length ? parts.join(", ") : "no impairment values";
}

export function ruleLine(r: Obj): string {
  const what =
    r.kind === "conditions"
      ? `conditions ${r.preset ?? ""}`.trim()
      : r.kind === "block"
        ? `block ${r.mode ?? ""} ${r.dest?.dest ?? r.params?.dest ?? ""}`.trim()
        : `${r.kind ?? "rule"} ${r.mode ?? ""}`.trim();
  const left = r.hold ? "held (no deadline)" : typeof r.remaining_s === "number" ? `${Math.round(r.remaining_s)} s left` : "";
  const phase = r.phase ? `, phase ${r.phase}` : "";
  const label = r.label ? ` "${r.label}"` : "";
  return `${r.id} ${what} on ${targetText(r.target)}, ${left}${phase}${label} [${r.source ?? "?"}]`;
}

export function statusText(st: Obj): string {
  const rules: Obj[] = Array.isArray(st?.rules) ? st.rules : [];
  const lines = [
    rules.length
      ? `${rules.length} active rule${rules.length > 1 ? "s" : ""} (router time ${clockUtc(st?.time) ?? "?"}):`
      : `Network is clean: no active rules (router time ${clockUtc(st?.time) ?? "?"}).`,
  ];
  for (const r of rules) lines.push("- " + ruleLine(r));
  if (st?.scenario) lines.push(`Scenario running: ${st.scenario.name ?? JSON.stringify(st.scenario)}`);
  if (Array.isArray(st?.warnings) && st.warnings.length) lines.push("Warnings: " + st.warnings.join("; "));
  return lines.join("\n");
}

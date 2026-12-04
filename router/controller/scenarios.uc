// Scenarios (F24-F27): a named, ordered list of steps; each step is an API action plus a hold time.
//
// Built-in scenarios ship in /usr/share/netsim/scenarios.json (read-only). Custom ones live in
// /etc/netsim/scenarios.json: they are configuration, like custom presets, and survive reboots.
// A running scenario is active state: RAM only (S5). A controller restart forgets it, and the
// controller starts from a clean network anyway.
//
// Step format: { "action": "conditions", "body": { ...the endpoint's request body... }, "hold_s": 30, "note": "..." }
//   API actions (conditions, outage, block, dns, dhcp_rotate) are run through the controller's own handler for
//   that endpoint, so a step body is validated exactly like a request to the endpoint, at save time and again
//   at run time (after ${param} substitution).
//   Local actions: wait (nothing), clear (remove the rules this scenario made), remove {"step": N} (remove the
//   rules step N made), reset (reset the whole network; the scenario keeps running).
// Deadlines (S3): a step's rules last until the step ends unless the body gives duration_s, and never past the
// scenario's end. "hold": true is not allowed in a step. When the scenario finishes, its remaining rules are
// removed; when it is stopped (or a step fails), the network is reset.

import * as uloop from 'uloop';
import { readfile, writefile, mkdir, rename } from 'fs';
import * as V from 'netsim.validate';

const BUILTIN = '/usr/share/netsim/scenarios.json';
const CUSTOM_DIR = '/etc/netsim';
const CUSTOM = CUSTOM_DIR + '/scenarios.json';

const MAX_STEPS = 64;
const MAX_CUSTOM = 64;
const MAX_PARAMS = 8;
const HOLD_MAX = 3600;
const TOTAL_MAX = 14400;   // 4 hours: the scenario's overall deadline is at most this far away
const LOCAL_ACTIONS = [ 'wait', 'clear', 'remove', 'reset' ];
// Router-wide actions: a run-time device target is not added to their bodies.
const NO_TARGET = [ 'power', 'wifi_kick', 'wifi_txpower', 'wifi_restart', 'uplink' ];

// One-off actions with nothing to undo take no duration_s (their endpoints refuse it).
function takes_duration(action, b) {
	return action != 'wifi_restart' && !(action == 'uplink' && b?.action == 'restore');
}
const PARAM_NAME = /^[a-z][a-z0-9_]{0,31}$/;

// Set by init(): functions of the controller.
//   call(action, body, source, dry) -> {status, body} or null for an unknown action
//   actions() -> names of the API actions; reset(source); remove_rule(id, source); has_rule(id)
//   log(source, action, extra); now() -> ms; iso(ms); status()
let ctx = null;
let run = null;      // the running scenario
let timer = null;
let in_step = false; // true while a step runs, so a `reset` step doesn't stop its own scenario

export function init(c) { ctx = c; }

function ok(body) { return { status: 200, body }; }
function fail(status, e) { return { status, body: e }; }
function clone(x) { return json(sprintf('%J', x)); }
function round3(x) { return int(x * 1000 + 0.5) / 1000.0; }
function lesser(a, b) { return (a < b) ? a : b; }
function ceil_s(ms) { return (ms <= 1000) ? 1 : int((ms + 999) / 1000); }

// ---- storage -------------------------------------------------------------------------

function load_file(path) {
	let s = readfile(path);
	if (!s) return {};
	try { let j = json(s); return (type(j) == 'object') ? j : {}; } catch (e) { return {}; }
}

function builtin() { return load_file(BUILTIN); }
function custom() { return load_file(CUSTOM); }

function total_s(def) {
	let t = 0;
	for (let s in (type(def?.steps) == 'array' ? def.steps : [])) if (type(s?.hold_s) == 'int' || type(s?.hold_s) == 'double') t += s.hold_s;
	return t;
}

function with_meta(def, is_builtin) {
	return { description: def.description ?? null, params: def.params ?? null, steps: def.steps ?? [],
		total_s: total_s(def), builtin: is_builtin };
}

function all() {
	let out = {};
	for (let k, v in builtin()) if (type(v) == 'object') out[k] = with_meta(v, true);
	for (let k, v in custom()) if (type(v) == 'object' && !out[k]) out[k] = with_meta(v, false);
	return out;
}

function save(c) {
	mkdir(CUSTOM_DIR);
	writefile(CUSTOM + '.tmp', sprintf('%.J\n', c));
	rename(CUSTOM + '.tmp', CUSTOM);
}

// ---- ${param} substitution ---------------------------------------------------------------

function placeholders(v, out) {
	let t = type(v);
	if (t == 'string') {
		for (let m in (match(v, /\$\{([^}]*)\}/g) ?? [])) if (index(out, m[1]) < 0) push(out, m[1]);
	}
	else if (t == 'array') for (let x in v) placeholders(x, out);
	else if (t == 'object') for (let k, x in v) placeholders(x, out);
	return out;
}

function subst(v, params) {
	let t = type(v);
	if (t == 'string') return replace(v, /\$\{([^}]*)\}/g, (m, name) => params[name] ?? m);
	if (t == 'array') return map(v, (x) => subst(x, params));
	if (t == 'object') { let o = {}; for (let k, x in v) o[k] = subst(x, params); return o; }
	return v;
}

// ---- validation ------------------------------------------------------------------------

// The shape of a scenario definition. Returns { value, clamped } or an error object.
function check_shape(def) {
	if (type(def) != 'object') return V.err('invalid_type', 'the scenario must be a JSON object', null);
	let bad = V.only_keys(def, [ 'description', 'params', 'steps' ]);
	if (bad) return bad;
	let out = { steps: [] }, clamped = [];
	if (def.description != null) {
		let d = V.text(def.description, 'description', 200, false);
		if (type(d) == 'object') return d;
		out.description = d;
	}
	if (def.params != null) {
		if (type(def.params) != 'object') return V.err('invalid_type', 'params must be an object', 'params');
		if (length(keys(def.params)) > MAX_PARAMS) return V.err('invalid_value', sprintf('at most %d params', MAX_PARAMS), 'params');
		out.params = {};
		for (let k, p in def.params) {
			let f = 'params.' + k;
			if (!match(k, PARAM_NAME)) return V.err('invalid_value', 'param names are 1-32 characters: a-z, 0-9 and _, starting with a letter', f);
			if (type(p) != 'object') return V.err('invalid_type', f + ' must be an object with an example', f);
			let b = V.only_keys(p, [ 'description', 'example' ]);
			if (b) { b.error.field = f + '.' + b.error.field; b.error.message = 'unknown field ' + b.error.field; return b; }
			if (p.example == null) return V.err('missing_field', f + '.example is required: a value used to check the steps when the scenario is saved', f + '.example');
			let ex = V.text(p.example, f + '.example', 253, true);
			if (type(ex) == 'object') return ex;
			out.params[k] = { example: ex };
			if (p.description != null) {
				let d = V.text(p.description, f + '.description', 200, false);
				if (type(d) == 'object') return d;
				out.params[k].description = d;
			}
		}
	}
	if (def.steps == null) return V.err('missing_field', 'steps is required: a list of 1 to ' + MAX_STEPS + ' steps', 'steps');
	if (type(def.steps) != 'array' || !length(def.steps) || length(def.steps) > MAX_STEPS)
		return V.err('invalid_value', sprintf('steps must be a list of 1 to %d steps', MAX_STEPS), 'steps');
	let api_actions = ctx.actions();
	let total = 0;
	for (let i, s in def.steps) {
		let f = sprintf('steps[%d]', i);
		if (type(s) != 'object') return V.err('invalid_type', f + ' must be an object', f);
		for (let k in s)
			if (index([ 'action', 'body', 'hold_s', 'note', 'optional' ], k) < 0) return V.err('unknown_field', 'unknown field ' + f + '.' + k, f + '.' + k);
		if (s.action == null) return V.err('missing_field', f + '.action is required', f + '.action');
		if (type(s.action) != 'string' || (index(LOCAL_ACTIONS, s.action) < 0 && index(api_actions, s.action) < 0))
			return V.err('invalid_value', sprintf('%s.action must be one of: %s', f, join(', ', [ ...api_actions, ...LOCAL_ACTIONS ])), f + '.action');
		if (s.hold_s == null) return V.err('missing_field', sprintf('%s.hold_s is required: how long the step lasts, 1-%d s', f, HOLD_MAX), f + '.hold_s');
		let h = V.number(s.hold_s, f + '.hold_s', [ 1, HOLD_MAX ]);
		if (type(h) == 'object') return h;
		if (h[1]) push(clamped, f + '.hold_s');
		if (s.optional != null && type(s.optional) != 'bool') return V.err('invalid_type', f + '.optional must be true or false', f + '.optional');
		let step = { action: s.action, hold_s: h[0] };
		if (s.optional) step.optional = true;   // a failing optional step is skipped, not fatal
		total += h[0];
		if (s.body != null) {
			if (type(s.body) != 'object') return V.err('invalid_type', f + '.body must be an object', f + '.body');
			step.body = s.body;
		}
		if (s.note != null) {
			let n = V.text(s.note, f + '.note', 100, false);
			if (type(n) == 'object') return n;
			step.note = n;
		}
		let body = step.body ?? {};
		if (body.hold != null)
			return V.err('invalid_value', 'hold is not allowed in a scenario step: a step\'s rules end with the step (or at duration_s) and with the scenario at the latest', f + '.body.hold');
		for (let p in placeholders(body, []))
			if (out.params?.[p] == null) return V.err('invalid_value', sprintf('${%s} is used but not declared in params', p), f + '.body');
		if (s.action == 'remove') {
			let b = V.only_keys(body, [ 'step' ]);
			if (b) { b.error.field = f + '.body.' + b.error.field; return b; }
			if (i == 0) return V.err('invalid_value', 'a remove step needs an earlier step whose rules it removes', f + '.action');
			if (type(body.step) != 'int' || body.step < 1 || body.step > i)
				return V.err('invalid_value', sprintf('%s.body.step must be the number of an earlier step (1-%d); steps are numbered from 1', f, i), f + '.body.step');
		}
		else if (index(LOCAL_ACTIONS, s.action) >= 0 && length(keys(body)))
			return V.err('unknown_field', sprintf('%s: a %s step takes no body fields', f, s.action), f + '.body.' + keys(body)[0]);
		push(out.steps, step);
	}
	if (total > TOTAL_MAX) return V.err('invalid_value', sprintf('the steps add up to %d s; a scenario lasts at most %d s', total, TOTAL_MAX), 'steps');
	return { value: out, clamped };
}

// Run each API step's body (params substituted) through its endpoint's handler without applying it.
// Returns { clamped } or an error object naming the step's field.
function check_bodies(steps, source) {
	let clamped = [];
	for (let i, s in steps) {
		if (index(LOCAL_ACTIONS, s.action) >= 0 || s.optional) continue;   // optional steps are checked when they run
		let f = sprintf('steps[%d]', i);
		let b = clone(s.body ?? {});
		if (b.duration_s == null && takes_duration(s.action, b)) b.duration_s = ceil_s(s.hold_s * 1000);
		let res = ctx.call(s.action, b, source, true);
		if (res == null) return V.err('invalid_value', 'unknown action ' + s.action, f + '.action');
		if (res.status == 200) {
			for (let c in (res.body?.clamped ?? [])) push(clamped, f + '.body.' + c);
			continue;
		}
		if (index([ 404, 405, 501 ], res.status) >= 0)
			return V.err('invalid_value', sprintf('step %d: action %s is not available on this router yet', i + 1, s.action), f + '.action');
		let e = res.body?.error ?? {};
		return V.err(e.code ?? 'invalid_value', sprintf('step %d (%s): %s', i + 1, s.action, e.message ?? 'rejected'),
			e.field ? f + '.body.' + e.field : f + '.body');
	}
	return { clamped };
}

function examples(def) {
	let p = {};
	for (let k, v in (def.params ?? {})) p[k] = v.example;
	return p;
}

// ---- running -----------------------------------------------------------------------------

function cancel_timer() {
	if (timer) { timer.cancel(); timer = null; }
}

function active_rules(pred) {
	return filter(run?.rules ?? [], (r) => ctx.has_rule(r.id) && (!pred || pred(r)));
}

function remove_rules(list) {
	let removed = [];
	for (let r in list) {
		let res = ctx.remove_rule(r.id, run.source);
		if (res?.status == 200) push(removed, r.id);
	}
	return removed;
}

// Apply step i. Returns null, or an error message.
function enter(i) {
	let s = run.steps[i];
	let t = ctx.now();
	run.step = i;
	run.step_started = t;
	let ev = { scenario: run.name, step: i + 1, steps: length(run.steps), step_action: s.action, hold_s: s.hold_s,
		note: s.note ?? null, label: run.label };
	if (s.action == 'wait') { }
	else if (s.action == 'clear') ev.removed = remove_rules(active_rules());
	else if (s.action == 'remove') ev.removed = remove_rules(active_rules((r) => r.step == s.body.step - 1));
	else if (s.action == 'reset') {
		in_step = true;
		try { ctx.reset(run.source); } catch (ex) { in_step = false; return sprintf('reset failed: %s', ex); }
		in_step = false;
	}
	else {
		let b = clone(s.body ?? {});
		let explicit = b.duration_s != null;
		let to_end = ceil_s(run.end - t);
		if (explicit || takes_duration(s.action, b))
			b.duration_s = explicit ? lesser(b.duration_s, to_end) : lesser(ceil_s(run.ends[i] - t), to_end);
		let res = ctx.call(s.action, b, run.source, false, run.client);
		ev.body = b;
		if (res?.status != 200) {
			let e = res?.body?.error;
			ev.error = e?.message ?? 'failed';
			if (s.optional) {   // e.g. no Wi-Fi on this router: skip the step, keep going
				ev.skipped = true;
				ctx.log(run.source, 'scenario.step', ev);
				return null;
			}
			ctx.log(run.source, 'scenario.step', ev);
			return sprintf('step %d (%s) failed: %s', i + 1, s.action, e?.message ?? sprintf('status %s', res?.status));
		}
		if (res.body?.id != null) {
			push(run.rules, { id: res.body.id, step: i, scope: explicit ? 'scenario' : 'step' });
			ev.rules = [ res.body.id ];
		}
	}
	ctx.log(run.source, 'scenario.step', ev);
	return null;
}

function finish() {
	let r = run;
	cancel_timer();
	let removed = remove_rules(active_rules());
	run = null;
	ctx.log('controller', 'scenario.finish', { scenario: r.name, steps: length(r.steps), duration_s: round3((ctx.now() - r.start) / 1000.0),
		removed, label: r.label });
}

// Stop the running scenario because of reason, log it, and reset the network.
function abort(reason, error, source) {
	let r = run;
	cancel_timer();
	run = null;
	if (r) ctx.log(source ?? 'controller', 'scenario.stop', { scenario: r.name, step: r.step + 1, steps: length(r.steps),
		reason, error, label: r.label });
	ctx.reset(source ?? r?.source ?? 'api');
}

let arm;

function advance() {
	let t = ctx.now();
	while (run && t >= run.ends[run.step]) {
		// Step-scoped rules end with their step (they expire on their own within a second anyway).
		let i = run.step;
		remove_rules(active_rules((r) => r.step == i && r.scope == 'step'));
		if (i + 1 >= length(run.steps)) { finish(); return; }
		let e = enter(i + 1);
		if (e) { abort('error', e, null); return; }
	}
	arm();
}

function on_timer() {
	timer = null;
	try { advance(); }
	catch (ex) {
		try { abort('error', sprintf('%s', ex), null); } catch (ex2) { run = null; }
	}
}

arm = function() {
	cancel_timer();
	if (!run) return;
	let w = run.ends[run.step] - ctx.now();
	timer = uloop.timer(w > 0 ? w : 1, on_timer);
};

// ---- views -------------------------------------------------------------------------------

export function view() {
	if (!run || !ctx) return null;
	let t = ctx.now(), i = run.step, s = run.steps[i];
	return {
		name: run.name, description: run.description, label: run.label, source: run.source,
		params: run.params, target: run.devices ? { devices: run.devices } : null,
		started_at: ctx.iso(run.start), ends_at: ctx.iso(run.end), remaining_s: round3((run.end - t) / 1000.0),
		total_s: round3((run.end - run.start) / 1000.0),
		step: i + 1, steps: length(run.steps), action: s.action, note: s.note ?? null, hold_s: s.hold_s,
		step_started_at: ctx.iso(run.step_started), step_ends_at: ctx.iso(run.ends[i]),
		step_remaining_s: round3((run.ends[i] - t) / 1000.0),
		rules: map(active_rules(), (r) => r.id),
	};
}

export function running() { return run?.name; }

// Called by the controller's reset(): a reset stops the running scenario (unless a `reset` step of the
// scenario itself is resetting). Never throws (S6).
export function on_reset(source) {
	try {
		if (!run || in_step) return;
		let r = run;
		cancel_timer();
		run = null;
		ctx.log(source, 'scenario.stop', { scenario: r.name, step: r.step + 1, steps: length(r.steps), reason: 'reset', label: r.label });
	}
	catch (ex) { run = null; }
}

// ---- endpoints -----------------------------------------------------------------------------

function list() {
	return ok({ scenarios: all(), running: run?.name });
}

function get_one(name) {
	let s = all()[name];
	return s ? ok({ name, scenario: s }) : fail(404, V.err('not_found', 'no scenario named ' + name));
}

function put(name, body, source) {
	if (!V.is_name(name)) return fail(400, V.err('invalid_value', 'scenario names are 1-32 characters: a-z, 0-9, _ and -', 'name'));
	if (name == 'stop') return fail(400, V.err('invalid_value', '"stop" is reserved (POST /scenarios/stop)', 'name'));
	if (builtin()[name]) return fail(409, V.err('conflict', 'built-in scenarios cannot be changed; save under another name', 'name'));
	let sh = check_shape(body);
	if (sh.error) return fail(400, sh);
	let def = sh.value;
	let steps = map(def.steps, (s) => ({ ...s, body: subst(clone(s.body ?? {}), examples(def)) }));
	let cb = check_bodies(steps, source);
	if (cb.error) return fail(400, cb);
	let c = custom();
	if (!c[name] && length(keys(c)) >= MAX_CUSTOM)
		return fail(409, V.err('too_many_scenarios', sprintf('at most %d custom scenarios; delete some first', MAX_CUSTOM)));
	c[name] = def;
	save(c);
	let clamped = [ ...sh.clamped, ...cb.clamped ];
	ctx.log(source, 'scenario.save', { name, steps: length(def.steps), total_s: total_s(def) });
	return ok({ name, scenario: with_meta(def, false), clamped: length(clamped) ? clamped : null });
}

function del(name, source) {
	if (builtin()[name]) return fail(409, V.err('conflict', 'built-in scenarios cannot be deleted', 'name'));
	let c = custom();
	if (!c[name]) return fail(404, V.err('not_found', 'no custom scenario named ' + name));
	delete c[name];
	save(c);
	ctx.log(source, 'scenario.delete', { name });
	return ok({ deleted: name });
}

// client: the IPv4 address of whoever started the run. Steps act as if they sent it, so Turn off keeps
// that device's panel (S1) and a Wi-Fi kick of every device skips it.
function start(name, body, source, client) {
	if (run) return fail(409, V.err('scenario_running', sprintf('scenario %s is running; stop it first (POST /scenarios/stop)', run.name), 'name'));
	let stored = builtin()[name] ?? custom()[name];
	if (stored == null) return fail(404, V.err('not_found', 'no scenario named ' + name));
	let bad = V.only_keys(body, [ 'params', 'target', 'label' ]);
	if (bad) return fail(400, bad);
	let sh = check_shape(stored);
	if (sh.error) {
		sh.error.message = 'the stored scenario is invalid: ' + sh.error.message;
		return fail(500, sh);
	}
	let def = sh.value;

	let params = {};
	if (body.params != null) {
		if (type(body.params) != 'object') return fail(400, V.err('invalid_type', 'params must be an object', 'params'));
		for (let k, v in body.params) {
			if (def.params?.[k] == null) return fail(400, V.err('unknown_field', sprintf('this scenario has no param %s', k), 'params.' + k));
			let x = V.text(v, 'params.' + k, 253, true);
			if (type(x) == 'object') return fail(400, x);
			params[k] = x;
		}
	}
	for (let k in keys(def.params ?? {}))
		if (params[k] == null) return fail(400, V.err('missing_field', sprintf('params.%s is required: %s', k, def.params[k].description ?? 'see GET /scenarios/' + name), 'params.' + k));

	let devices = null;
	if (body.target != null) {
		let t = V.target(body.target, 'target');
		if (t.error) return fail(400, t);
		if (t.value.dest) return fail(400, V.err('invalid_value', 'a run-time target takes devices only; destinations belong in the steps (or in params)', 'target.dest'));
		devices = t.value.devices;
	}
	let lb = V.label(body);
	if (lb.error) return fail(400, lb);

	let steps = [];
	for (let s in def.steps) {
		let b = subst(clone(s.body ?? {}), params);
		if (index(LOCAL_ACTIONS, s.action) < 0) {
			if (devices && index(NO_TARGET, s.action) < 0) b.target = { ...(type(b.target) == 'object' ? b.target : {}), devices };
			if (lb.value != null) b.label = lb.value;
		}
		push(steps, { ...s, body: b, note: (s.note != null) ? subst(s.note, params) : null });
	}
	let cb = check_bodies(steps, source);
	if (cb.error) return fail(400, cb);

	let t = ctx.now(), ends = [], acc = t;
	for (let s in steps) { acc += int(s.hold_s * 1000); push(ends, acc); }
	run = { name, description: def.description ?? null, source, client, label: lb.value, params: length(keys(params)) ? params : null,
		devices, steps, ends, start: t, end: acc, step: 0, step_started: t, rules: [] };
	ctx.log(source, 'scenario.start', { scenario: name, steps: length(steps), total_s: round3((acc - t) / 1000.0),
		ends_at: ctx.iso(acc), params: run.params, target: devices ? { devices } : null, label: lb.value });
	let e = enter(0);
	if (e) {
		abort('error', e, source);
		return fail(500, V.err('step_failed', e + '; the scenario was stopped and the network reset', 'steps[0]'));
	}
	arm();
	return ok({ scenario: view(), state: ctx.status() });
}

function stop(source) {
	if (!run) return ok({ stopped: null, reset: false, state: ctx.status() });
	let name = run.name;
	abort('stopped', null, source);
	return ok({ stopped: name, reset: true, state: ctx.status() });
}

// /scenarios[/name[/run]] and /scenarios/stop. segs[0] is 'scenarios'.
export function route(method, segs, body, source, client) {
	let n = length(segs);
	let only = (m, f) => (method == m) ? f() : fail(405, V.err('method_not_allowed', sprintf('use %s for /%s', m, join('/', segs))));
	if (n == 1) return only('GET', list);
	if (n == 2 && segs[1] == 'stop') return only('POST', () => stop(source));
	if (n == 2) {
		if (method == 'GET') return get_one(segs[1]);
		if (method == 'PUT') return put(segs[1], body, source);
		if (method == 'DELETE') return del(segs[1], source);
		return fail(405, V.err('method_not_allowed', 'use GET, PUT or DELETE for /scenarios/{name}'));
	}
	if (n == 3 && segs[2] == 'run') return only('POST', () => start(segs[1], body, source, client));
	return fail(404, V.err('not_found', 'no such endpoint: /' + join('/', segs)));
}

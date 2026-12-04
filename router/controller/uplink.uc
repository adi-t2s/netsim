// netsim uplink control: F15 select uplink, F16 kill/restore, F17 report, F31 modem restart, F32 radio mode.
// Status: hardware-pending (the cellular half needs the real router; see docs/API.md "Uplink").
//
// Model: every change is a rule (kind 'uplink') with a deadline (S3) unless hold. The wanted uplink state
// is computed from the active rules and applied idempotently by update(), which netsimd calls from
// reconcile() and reset(). So expiry, DELETE /rules/{id}, reset (S6) and a failed add all end the same way.
//
//  select wan|cellular  the other uplink's interfaces are taken down (ubus network.interface.<x> down)
//  kill wan|cellular    that uplink's interfaces are taken down; with both configured with route metrics
//                       the kernel falls back to the other default route (failover)
//  modem_restart        cellular interface down, modem radio off (low_power) or modem reset; at the end
//                       the modem is set online and the interface brought up, so it re-registers
//  modem_mode 4g|3g     uqmi --set-network-modes lte|umts. The modem keeps this in its NV memory across
//                       power cycles (uqmi sends no "change duration", libqmi's tools always ask for
//                       "permanent"), so the mode to restore is written to /etc/netsim before the change
//                       and removed only after a successful restore. The watchdog (S4), netsim-uninstall
//                       (S7) and the controller's start after a reboot (S5) restore it from that file.
//
// Runtime only (S11): ubus calls to netifd and uqmi. /etc/config/network is only read.
// Nothing here blocks the controller: uqmi runs as background jobs, one at a time, through uloop.process.
// Interfaces netsim took down and a radio left off are listed in /tmp/netsim/uplink.undo, so the watchdog
// can undo them with /usr/sbin/netsim-uplink restore if the controller dies.

import * as uloop from 'uloop';
import { cursor } from 'uci';
import { readfile, writefile, unlink, stat, lsdir, mkdir, popen } from 'fs';
import * as V from 'netsim.validate';
import * as U from 'netsim.uplink';

const RUN_DIR = '/tmp/netsim';
const UNDO_FILE = RUN_DIR + '/uplink.undo';
const JOB_OUT = RUN_DIR + '/uplink.job';
const MARKER_DIR = '/etc/netsim';
const MARKER = MARKER_DIR + '/modem-mode.restore';
const PROBE_EVERY_MS = 15000;
const PATH_ENV = { PATH: '/usr/sbin:/usr/bin:/sbin:/bin' };
const RESTART_DEFAULT_S = 15;
export const NOTE = 'cellular and modem control are written against OpenWrt/uqmi documentation and recorded output; verified only on the real router';

let ctx = null;     // { conn, log, rules(), now(), iso(), add_rule(), reconcile(), dry() }
let applied = { down: {}, radio: null, mode: null };
let queue = [], busy = false;
let modem = { at: 0, summary: null, dev: null, queued: false };

// ---- configuration (read only) ------------------------------------------------------------

function conf() {
	let c = cursor();
	let g = (o, d) => c.get('netsim', 'main', o) ?? d;
	let name = (v, d) => (type(v) == 'string' && match(v, U.IFACE_RE)) ? v : d;
	let wan = name(g('wan_iface'), 'wan'), wan6 = name(g('wan6_iface'), 'wan6'), cell = name(g('cell_iface'), 'wwan');
	c.load('network');
	let sec = (n) => (c.get('network', n) == 'interface') ? c.get_all('network', n) : null;
	let ws = sec(wan), w6 = sec(wan6), cs = sec(cell);
	return {
		wan: { iface: wan, section: ws, extra: w6 ? [ wan6 ] : [] },
		cellular: { iface: cell, section: cs, extra: [] },
		modem_device: g('modem_device'),
	};
}

function ifaces_of(cf, uplink) {
	let u = cf[uplink];
	return u.section ? [ u.iface, ...u.extra ] : [];
}

// The modem's control device: netsim.main.modem_device, else the cellular interface's `device`,
// else the first /dev/cdc-wdm*. Returns { dev, present }.
function modem_device(cf) {
	let d = cf.modem_device;
	if (!(type(d) == 'string' && match(d, U.DEVICE_RE))) d = null;
	let cd = cf.cellular.section?.device;
	if (!d && type(cd) == 'string' && match(cd, U.DEVICE_RE)) d = cd;
	if (!d) {
		let l = sort(filter(lsdir('/dev') ?? [], (x) => match(x, /^cdc-wdm[0-9]+$/)));
		if (length(l)) d = '/dev/' + l[0];
	}
	return { dev: d, present: d != null && stat(d)?.type == 'char' };
}

// ---- background jobs (uqmi) ------------------------------------------------------------------

function pump() {
	if (busy || !length(queue)) return;
	let j = shift(queue);
	busy = true;
	let proc = uloop.process('/bin/sh', [ '-c', '{ ' + j.script + '; } >' + JOB_OUT + ' 2>&1' ], PATH_ENV, (code) => {
		busy = false;
		let out = readfile(JOB_OUT) ?? '';
		try { j.done?.(code, out); }
		catch (ex) { ctx.log('controller', 'uplink.error', { error: sprintf('%s', ex) }); }
		pump();
	});
	if (!proc) { busy = false; j.done?.(-1, 'could not start /bin/sh'); pump(); }
}

function job(script, done) { push(queue, { script, done }); pump(); }

function uqmi_job(dev, args, what, done) {
	job(U.cmdline(U.uqmi(dev, args, 3000)), (code, out) => {
		let ok = code == 0 && !match(out, /^"?(Failed|Invalid|Not supported|Request canceled|Unknown error)/);
		ctx.log('controller', 'modem.command', { what, ok, exit: code, output: substr(trim(out), 0, 200) });
		done?.(ok, out);
	});
}

function iface_call(name, method) {
	let r = ctx.conn.call('network.interface.' + name, method, {});
	let e = ctx.conn.error();
	return (r == null && e && e != 'Success' && e != 'OK') ? sprintf('ubus network.interface.%s %s: %s', name, method, e) : null;
}

// ---- persistence of undo information ----------------------------------------------------------

function write_undo() {
	let lines = [];
	for (let i in keys(applied.down)) push(lines, 'up ' + i);
	if (applied.radio) push(lines, 'online');
	if (length(lines)) writefile(UNDO_FILE, join('\n', lines) + '\n');
	else unlink(UNDO_FILE);
}

function write_marker(modes) {
	if (stat(MARKER)) return true;   // keep the first, original value
	mkdir(MARKER_DIR, 0700);
	return writefile(MARKER, modes + '\n') != null;
}

function marker_modes() {
	let m = trim(readfile(MARKER) ?? '');
	return U.valid_modes(m) ? m : null;
}

function restore_marker(cf, why) {
	let m = marker_modes();
	if (!stat(MARKER)) return;
	if (!m) { unlink(MARKER); return; }
	let md = modem_device(cf);
	if (!md.present) {
		ctx.log('controller', 'modem.restore_pending', { modes: m, reason: 'modem device not present; restored at the next start' });
		return;
	}
	uqmi_job(md.dev, [ '--set-network-modes', m ], why + ': network modes ' + m, (ok) => {
		if (ok && applied.mode == null) unlink(MARKER);
	});
}

// After a crash (S4) or a reboot (S5): undo what a previous controller left behind.
function restore_leftovers() {
	let cf = conf();
	for (let l in split(readfile(UNDO_FILE) ?? '', '\n')) {
		let m = match(l, /^up ([A-Za-z0-9_]{1,15})$/);
		if (m) { iface_call(m[1], 'up'); continue; }
		if (l == 'online') {
			let md = modem_device(cf);
			if (md.present) uqmi_job(md.dev, [ '--set-device-operating-mode', 'online' ], 'restore: radio on', (ok) => {
				if (cf.cellular.section) iface_call(cf.cellular.iface, 'up');
			});
		}
	}
	unlink(UNDO_FILE);
	restore_marker(cf, 'restore after restart');
}

// ---- desired state --------------------------------------------------------------------------

function uplink_rules(rules) {
	return sort(filter(values(rules ?? {}), (r) => r.kind == 'uplink'), (a, b) => +substr(a.id, 2) - +substr(b.id, 2));
}

function desired(rules, cf) {
	let d = { down: {}, radio: null, mode: null };
	for (let r in uplink_rules(rules)) {
		let p = r.params;
		if (r.mode == 'kill') for (let i in ifaces_of(cf, p.uplink)) d.down[i] = r.id;
		else if (r.mode == 'select') {
			for (let u in [ 'wan', 'cellular' ]) if (u != p.uplink) for (let i in ifaces_of(cf, u)) d.down[i] = r.id;
		}
		else if (r.mode == 'modem_restart') {
			for (let i in ifaces_of(cf, 'cellular')) d.down[i] = r.id;
			d.radio = p.how;
		}
		else if (r.mode == 'modem_mode') d.mode = p.uqmi_modes;
	}
	return d;
}

// Bring the uplinks and the modem to what the active rules ask for. Returns null or an error string.
export function update(rules) {
	let cf = conf(), d = desired(rules, cf), err = null;
	let md = modem_device(cf);
	let radio_on = applied.radio != null && d.radio == null;

	for (let i in keys(d.down)) {
		if (applied.down[i]) continue;
		let e = iface_call(i, 'down');
		if (e) { err ??= e; continue; }
		applied.down[i] = true;
	}
	for (let i in keys(applied.down)) {
		if (d.down[i]) continue;
		delete applied.down[i];
		// The cellular interface comes back once the radio is on again (below).
		if (radio_on && i == cf.cellular.iface) continue;
		let e = iface_call(i, 'up');
		if (e) err ??= e;
	}

	if (d.radio != null && applied.radio == null) {
		applied.radio = d.radio;
		if (md.present) {
			if (d.radio == 'reset') {
				uqmi_job(md.dev, [ '--set-device-operating-mode', 'offline' ], 'modem restart: offline');
				uqmi_job(md.dev, [ '--set-device-operating-mode', 'reset' ], 'modem restart: reset');
			}
			else uqmi_job(md.dev, [ '--set-device-operating-mode', 'low_power' ], 'modem restart: radio off');
		}
	}
	else if (radio_on) {
		let how = applied.radio;
		applied.radio = null;
		let cell = cf.cellular.section ? cf.cellular.iface : null;
		let bring_up = () => { if (cell && !applied.down[cell]) iface_call(cell, 'up'); };
		// After a reset the modem may still be re-enumerating; netifd's qmi proto retries the setup.
		if (md.present) uqmi_job(md.dev, [ '--set-device-operating-mode', 'online' ], 'modem restart: radio on' + (how == 'reset' ? ' (after reset)' : ''), bring_up);
		else bring_up();
	}

	if (d.mode != applied.mode) {
		let base = marker_modes();
		if (d.mode != null) {
			if (md.present) {
				if (!stat(MARKER)) write_marker(modem.base ?? 'all');
				uqmi_job(md.dev, [ '--set-network-modes', d.mode ], 'radio mode ' + d.mode);
			}
			applied.mode = d.mode;
		}
		else {
			applied.mode = null;
			restore_marker(cf, 'radio mode rule ended');
			if (!base && md.present) uqmi_job(md.dev, [ '--set-network-modes', modem.base ?? 'all' ], 'radio mode auto');
		}
	}
	write_undo();
	return err;
}

// ---- status (F17) -------------------------------------------------------------------------

function dump_idx() {
	return U.dump_index(ctx.conn.call('network.interface', 'dump', {}));
}

function routes() {
	let p = popen('ip -4 route show default 2>/dev/null', 'r');
	if (!p) return [];
	let t = p.read('all');
	p.close();
	return U.default_routes(t);
}

// Refresh the modem summary in the background, at most every 15 s and only while someone is looking.
// Skipped while netifd is setting up the cellular interface: concurrent uqmi clients on one cdc-wdm
// device can take each other's answers.
function probe(cf, idx, force) {
	let md = modem_device(cf);
	modem.dev = md.dev;
	if (!md.present) { modem.summary = null; return; }
	if (modem.queued || busy) return;
	if (!force && ctx.now() - modem.at < PROBE_EVERY_MS) return;
	let ce = idx[cf.cellular.iface];
	if (ce?.pending && !force) return;
	modem.queued = true;
	job(U.probe_script(md.dev), (code, out) => {
		modem.queued = false;
		modem.at = ctx.now();
		modem.summary = U.modem_summary(out);
		modem.summary.updated_at = ctx.iso(modem.at);
		if (modem.summary.networks) modem.base = U.base_modes(cf.cellular.section?.modes, modem.summary);
	});
}

function held_by(rules, cf, uplink) {
	let d = desired(rules, cf), ids = [];
	for (let i in ifaces_of(cf, uplink)) if (d.down[i] && index(ids, d.down[i]) < 0) push(ids, d.down[i]);
	return ids;
}

function mode_name(uqmi_modes) {
	for (let k, v in U.RADIO_MODES) if (v == uqmi_modes) return k;
	return uqmi_modes == null ? 'auto' : uqmi_modes;
}

export function view() {
	let cf = conf(), idx = dump_idx(), rules = ctx.rules();
	probe(cf, idx, false);
	let st = {}, out = {};
	for (let u in [ 'wan', 'cellular' ]) {
		let s = U.iface_state(idx, cf[u].iface);
		st[u] = s;
		let held = held_by(rules, cf, u);
		out[u] = {
			iface: cf[u].iface, configured: cf[u].section != null, proto: cf[u].section?.proto ?? s.proto ?? null,
			up: s.up, pending: s.pending ?? false, device: s.device ?? null, ipv4: s.ipv4 ?? [], gateway: s.gateway ?? null,
			metric: s.metric ?? null, uptime_s: s.uptime_s ?? null,
			errors: s.errors ? map(s.errors, (c) => ({ code: c, message: U.QMI_ERRORS[c] ?? null })) : null,
			held_down_by: length(held) ? held : null,
		};
		if (length(cf[u].extra)) out[u].also = cf[u].extra;
	}
	let md = modem_device(cf);
	let sel = null, modemode = null;
	for (let r in uplink_rules(rules)) {
		if (r.mode == 'select') sel = r.params.uplink;
		if (r.mode == 'modem_mode') modemode = r;
	}
	out.cellular.modem = {
		device: md.dev, present: md.present,
		...(modem.summary ?? { responding: null }),
		radio_mode: modemode ? modemode.params.radio_mode : 'auto',
		radio_mode_rule: modemode?.id ?? null,
		restore_pending: stat(MARKER) != null,
	};
	let act = U.active_uplink(routes(), st);
	return {
		status: 'hardware-pending', note: NOTE,
		selected: sel ?? 'auto',
		active: act?.uplink ?? null,
		active_route: act,
		uplinks: out,
		failover: 'kernel default-route metrics of the interfaces that are up (set once in /etc/config/network, see docs/INSTALL.md)',
	};
}

// ---- POST /uplink ---------------------------------------------------------------------------

function unavailable(msg) { return { status: 409, body: V.err('uplink_unavailable', msg) }; }

function not_configured(cf, u) {
	let what = (u == 'wan') ? 'Ethernet WAN' : 'cellular';
	let opt = (u == 'wan') ? 'wan_iface' : 'cell_iface';
	return unavailable(sprintf('%s is not set up: /etc/config/network has no interface "%s" (netsim.main.%s). Set it up once as described in docs/INSTALL.md', what, cf[u].iface, opt));
}

function why_down(cf, u, idx) {
	let s = U.iface_state(idx, cf[u].iface);
	let reasons = map(s.errors ?? [], (c) => U.QMI_ERRORS[c] ?? c);
	if (u == 'cellular') {
		let md = modem_device(cf);
		if (!md.present) push(reasons, 'no modem control device' + (md.dev ? ' (' + md.dev + ')' : ''));
		else if (modem.summary?.hint) push(reasons, modem.summary.hint);
	}
	else if (s.pending) push(reasons, 'it is still connecting (no cable or no DHCP answer?)');
	return length(reasons) ? join('; ', reasons) : (s.present ? 'the interface is down' : 'netifd does not know the interface');
}

function caps_now(md) {
	if (modem.summary?.networks) return modem.summary;
	let p = popen(U.cmdline(U.uqmi(md.dev, [ '--get-capabilities' ], 1500)) + ' 2>&1', 'r');
	let c = U.capabilities(p ? p.read('all') : '');
	p?.close();
	return c.error ? null : c;
}

const UPLINKS = [ 'wan', 'cellular' ];

// Remove rules (when not a dry run), returning their ids.
function take_rules(pred) {
	let rules = ctx.rules(), out = [];
	for (let id, r in rules) if (r.kind == 'uplink' && pred(r)) push(out, r);
	return out;
}

function remove_and_answer(list, source, extra) {
	if (ctx.dry()) return { status: 200, body: { dry_run: true } };
	let rules = ctx.rules();
	for (let r in list) {
		delete rules[r.id];
		ctx.log(source, 'rule.remove', { rule: r.id, kind: r.kind, mode: r.mode, label: r.label });
	}
	if (length(list)) ctx.reconcile();
	return { status: 200, body: { ...extra, removed: map(list, (r) => r.id), state: ctx.status() } };
}

// Add the rule; the rules in `replaces` are removed first and put back if the add fails.
function add(rule, replaces, source, clamped, warning) {
	let rules = ctx.rules();
	if (!ctx.dry()) for (let r in replaces) delete rules[r.id];
	let res = ctx.add_rule(rule, source, 'uplink.' + rule.mode, clamped);
	if (ctx.dry()) return res;
	if (res.status != 200) {
		for (let r in replaces) rules[r.id] = r;
		ctx.reconcile();
		return res;
	}
	for (let r in replaces) ctx.log(source, 'rule.replaced', { rule: r.id, by: res.body.id, mode: r.mode });
	if (length(replaces)) res.body.replaced = map(replaces, (r) => r.id);
	if (warning && !res.body.warning) res.body.warning = warning;
	return res;
}

function post(body, source) {
	if (type(body) != 'object') return { status: 400, body: V.err('invalid_type', 'the body must be a JSON object') };
	let actions = [ 'select', 'kill', 'restore', 'modem_restart', 'modem_mode' ];
	if (index(actions, body.action) < 0) return { status: 400, body: V.err('invalid_value', 'action must be one of: ' + join(', ', actions), 'action') };
	let a = body.action;
	let common = [ 'action', 'duration_s', 'hold', 'label' ];
	let bad = V.only_keys(body, (a == 'modem_restart' || a == 'modem_mode') ? [ ...common, 'mode' ] : (a == 'restore') ? [ 'action', 'uplink' ] : [ ...common, 'uplink' ]);
	if (bad) return { status: 400, body: bad };
	if (a == 'modem_restart' && body.duration_s == null && body.hold == null) body = { ...body, duration_s: RESTART_DEFAULT_S };
	let d = V.duration(body);
	if (d.error) return { status: 400, body: d };
	let lb = V.label(body);
	if (lb.error) return { status: 400, body: lb };
	let cf = conf(), idx = dump_idx();
	let rule = (mode, params) => ({ kind: 'uplink', mode, params, target: { devices: null, dest: null }, label: lb.value, ...d.value });

	if (a == 'select' || a == 'kill' || a == 'restore') {
		let allowed = (a == 'select') ? [ ...UPLINKS, 'auto' ] : (a == 'restore') ? [ ...UPLINKS, 'all' ] : UPLINKS;
		let u = body.uplink;
		if (u == null) return { status: 400, body: V.err('missing_field', 'uplink is required: ' + join(', ', allowed), 'uplink') };
		if (index(allowed, u) < 0) return { status: 400, body: V.err('invalid_value', 'uplink must be one of: ' + join(', ', allowed), 'uplink') };

		if (a == 'restore') {
			let list = take_rules((r) => u == 'all' ||
				(r.mode == 'kill' && r.params.uplink == u) || (r.mode == 'select' && r.params.uplink != u) ||
				(r.mode == 'modem_restart' && u == 'cellular'));
			return remove_and_answer(list, source, { restored: u });
		}
		if (a == 'select' && u == 'auto')
			return remove_and_answer(take_rules((r) => r.mode == 'select'), source, { selected: 'auto' });
		// Scenario checks validate the body only: the uplink's state when the step runs is what counts.
		if (ctx.dry()) return { status: 200, body: { dry_run: true } };

		if (!cf[u].section) return not_configured(cf, u);
		let warning = null;
		if (a == 'select') {
			let s = U.iface_state(idx, cf[u].iface);
			if (!s.up && !length(held_by(ctx.rules(), cf, u)))
				return unavailable(sprintf('%s (%s) is not connected, so selecting it would leave no internet: %s', u == 'wan' ? 'Ethernet WAN' : 'cellular', cf[u].iface, why_down(cf, u, idx)));
			let other = (u == 'wan') ? 'cellular' : 'wan';
			if (!cf[other].section) warning = sprintf('%s is not set up, so there is nothing to switch away from', other);
			return add(rule('select', { uplink: u, down: ifaces_of(cf, other) }), take_rules((r) => r.mode == 'select'), source, d.clamped, warning);
		}
		let s = U.iface_state(idx, cf[u].iface);
		if (!s.up) warning = sprintf('%s (%s) is already down: %s. It stays down until the rule ends', u, cf[u].iface, why_down(cf, u, idx));
		return add(rule('kill', { uplink: u, down: ifaces_of(cf, u) }), take_rules((r) => r.mode == 'kill' && r.params.uplink == u), source, d.clamped, warning);
	}

	// modem actions: check the body first, then the modem
	let m = body.mode;
	if (a == 'modem_restart') {
		m ??= 'radio';
		if (index([ 'radio', 'reset' ], m) < 0) return { status: 400, body: V.err('invalid_value', 'mode must be "radio" (radio off, then on) or "reset" (reboot the modem)', 'mode') };
	}
	else {
		if (m == null) return { status: 400, body: V.err('missing_field', 'mode is required: auto, 4g or 3g', 'mode') };
		if (index([ 'auto', '4g', '3g' ], m) < 0) return { status: 400, body: V.err('invalid_value', 'mode must be auto, 4g or 3g', 'mode') };
		if (m == 'auto') return remove_and_answer(take_rules((r) => r.mode == 'modem_mode'), source, { radio_mode: 'auto' });
	}
	if (ctx.dry()) return { status: 200, body: { dry_run: true } };
	let md = modem_device(cf);
	if (!md.present)
		return unavailable(md.dev ? sprintf('the modem control device %s does not exist (modem off or not detected)', md.dev)
			: 'no modem control device: no /dev/cdc-wdm* and netsim.main.modem_device is not set');

	if (a == 'modem_restart') {
		let how = m;
		if (length(take_rules((r) => r.mode == 'modem_restart')))
			return { status: 409, body: V.err('conflict', 'the modem is already restarting; DELETE that rule or wait for it to end') };
		let warning = cf.cellular.section ? null : 'cellular is not set up in /etc/config/network: the modem restarts but no data connection follows';
		return add(rule('modem_restart', { how, off_s: d.value.duration_s, down: ifaces_of(cf, 'cellular') }), [], source, d.clamped, warning);
	}

	// modem_mode 4g / 3g
	let caps = caps_now(md);
	if (!caps) return unavailable('the modem did not report its capabilities; try again');
	modem.base ??= U.base_modes(cf.cellular.section?.modes, caps);
	if (index(caps.radio_modes, m) < 0)
		return { status: 409, body: V.err('unsupported_mode', sprintf('this modem supports %s only', join(', ', caps.radio_modes)), 'mode') };
	let warning = (cf.cellular.section?.modes != null) ? 'the cellular interface sets `modes` itself; it re-applies them whenever it restarts' : null;
	return add(rule('modem_mode', { radio_mode: m, uqmi_modes: U.RADIO_MODES[m], restore_to: modem.base }),
		take_rules((r) => r.mode == 'modem_mode'), source, d.clamped, warning);
}

export function route(method, segs, body, source) {
	if (length(segs) != 1) return { status: 404, body: V.err('not_found', 'no such endpoint: /' + join('/', segs)) };
	if (method == 'GET') return { status: 200, body: view() };
	if (method == 'POST') return post(body, source);
	return { status: 405, body: V.err('method_not_allowed', 'use GET or POST for /uplink') };
}

// Called once at controller start, after S4's clean start: undoes what a dead controller left behind.
export function init(c) {
	ctx = c;
	mkdir(RUN_DIR);
	restore_leftovers();
}

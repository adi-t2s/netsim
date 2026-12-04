// netsim Wi-Fi control: F18 disconnect a client, F19 transmit power, F31 restart Wi-Fi.
// hardware-pending: the commands live in engine/wifi.uc (netsim.wifi_hw), written against the OpenWrt sources
// and unit-tested with recorded output; nothing here has run against a live radio yet.
//
//   POST /wifi/kick      { mac, repeat_every_s?, ban_s?, reason?, duration_s?, hold?, label? }
//                        Without repeat_every_s: one kick now (no rule). With it: a rule (kind wifi, mode kick)
//                        that kicks again every repeat_every_s until it ends.
//   POST /wifi/txpower   { radio?, dbm, duration_s?, hold?, label? }  rule (kind wifi, mode txpower)
//   POST /wifi/restart   { radio? }  one-shot: radio down, back up 2 s later. Every client disassociates.
//   GET  /wifi           radios, interfaces, clients, active overrides
//
// Rules follow S3 (deadline unless hold), S6 (reset undoes everything), S4 (watchdog uses the markers in
// /tmp/netsim/wifi/), S5 (markers and state are RAM only). The radios' configuration is never written (S11).
//
// For other modules (simulated power-off): radios_down(owner) / radios_up(owner) / is_down().

import * as uloop from 'uloop';
import * as V from 'netsim.validate';
import * as Hw from 'netsim.wifi_hw';

const NOTE = 'hardware-pending: written against OpenWrt docs and sources, not yet verified on the router';
const RESTART_GAP_MS = 2000;
const REAPPLY_MS = [ 3000, 10000 ];   // netifd re-sets txpower when a radio comes up; apply overrides again
const BAN_MAX_S = 60;
// S1: at or below this power a Wi-Fi client a room away may lose its link (5 dBm ~ 3 mW, a tenth of the
// TL-MR6400's 20 dBm: roughly a third of the range in open space, less through walls). A requester on Wi-Fi
// is refused such a setting, and a restart; a wired or unknown-but-not-wireless requester is allowed.
const TXPOWER_SAFE_DBM = 5;

let ctx = null;          // { conn, log(source, action, extra), add_rule(r, source, action, clamped), rules(), now(), iso(ms), status() }
let applied = {};        // phy -> { dbm, spec, restore, rule }  txpower overrides in the kernel now
let bans = {};           // mac -> { objs: [hostapd objects], until: ms }
let holders = {};        // owner -> [ radios it took down ]   ('restart', or another module's name)
let kick_timer = null;
let reapply_timers = [];
let restart_timer = null;

function wifi_rules(mode) {
	return filter(values(ctx.rules()), (r) => r.kind == 'wifi' && (mode == null || r.mode == mode));
}

function rule_num(r) { return +substr(r.id ?? 'r-0', 2); }

function err(status, code, message, field) { return { status, body: V.err(code, message, field) }; }

// ---- markers (for the watchdog) ----------------------------------------------------------------

let marker_cache = {};

function write_marker(name, lines) {
	let k = join('\n', lines);
	if (marker_cache[name] === k) return;
	Hw.marker_write(name, lines);
	marker_cache[name] = k;
}

function save_markers() {
	let down = [];
	for (let o, list in holders) for (let r in list) if (index(down, r) < 0) push(down, r);
	write_marker('down', sort(down));
	let tx = [];
	for (let phy, a in applied) push(tx, phy + ' ' + a.restore);
	write_marker('txpower', sort(tx));
	let bl = [], t = ctx.now();
	for (let mac, b in bans) if (b.until > t) for (let o in b.objs) push(bl, o + ' ' + mac);
	write_marker('bans', sort(bl));
}

// ---- bans ------------------------------------------------------------------------------------------

function note_ban(mac, objs, ms) {
	let b = bans[mac] ??= { objs: [], until: 0 };
	for (let o in objs) if (index(b.objs, o) < 0) push(b.objs, o);
	let u = ctx.now() + ms;
	if (u > b.until) b.until = u;
}

function lift_ban(mac) {
	let b = bans[mac];
	if (!b) return;
	delete bans[mac];
	if (b.until > ctx.now()) for (let o in b.objs) Hw.unban(o, mac);
}

// ---- repeated kicks ------------------------------------------------------------------------------------

function do_kick(mac, reason, ban_s, rule_id) {
	let where = Hw.clients()[mac] ?? [];
	let errors = [];
	for (let o in where) {
		let e = Hw.kick(o, mac, reason, ban_s ? ban_s * 1000 : 0);
		if (e) push(errors, o + ': ' + e);
	}
	if (ban_s && length(where)) { note_ban(mac, where, ban_s * 1000); bans[mac].rule = rule_id; }
	return { aps: where, errors: length(errors) ? errors : null };
}

let schedule_kicks;   // kick_tick and schedule_kicks call each other

function kick_tick() {
	kick_timer = null;
	let t = ctx.now();
	for (let r in wifi_rules('kick')) {
		if (r.kick_at == null || t < r.kick_at) continue;
		let k = do_kick(r.params.mac, r.params.reason, r.params.ban_s, r.id);
		r.kicks++;
		r.applied.kicks = r.kicks;
		r.kick_at = t + r.params.repeat_every_s * 1000;
		ctx.log('controller', 'wifi.kick', { rule: r.id, mac: r.params.mac, aps: k.aps, associated: length(k.aps) > 0,
			errors: k.errors, kicks: r.kicks, label: r.label });
	}
	save_markers();
	schedule_kicks();
}

schedule_kicks = function() {
	if (kick_timer) { kick_timer.cancel(); kick_timer = null; }
	let next = null;
	for (let r in wifi_rules('kick')) if (r.kick_at != null && (next == null || r.kick_at < next)) next = r.kick_at;
	if (next != null) {
		let wait = next - ctx.now();
		kick_timer = uloop.timer(wait > 0 ? wait : 1, kick_tick);
	}
};

// ---- txpower reconciliation -------------------------------------------------------------------------

// Make the kernel match the active txpower rules (newest rule per radio wins) and lift the bans of kick
// rules that ended. Called from the controller's reconcile(). Returns null or an error message.
export function update(rule_list) {
	let want = {};
	let live_kicks = {};
	for (let r in sort(filter(rule_list, (r) => r.kind == 'wifi'), (a, b) => rule_num(a) - rule_num(b))) {
		if (r.mode == 'txpower') want[r.params.phy] = r;
		else if (r.mode == 'kick') live_kicks[r.params.mac] = true;
	}
	let error = null;
	for (let phy, r in want) {
		let spec = 'fixed ' + (r.params.dbm * 100);
		if (applied[phy]?.spec == spec) { applied[phy].rule = r.id; continue; }
		let res = Hw.set_txpower(phy, spec);
		if (!res.ok) { error = sprintf('iw phy %s set txpower %s: %s', phy, spec, res.error); continue; }
		applied[phy] = { spec, dbm: r.params.dbm, restore: applied[phy]?.restore ?? r.params.restore, rule: r.id };
		let rd = filter(Hw.radios(), (x) => x.phy == phy)[0];
		r.applied.reported_dbm = length(rd?.ifaces) ? Hw.read_txpower(rd.ifaces[0].ifname) : null;
	}
	for (let phy, a in applied) {
		if (want[phy]) continue;
		let res = Hw.set_txpower(phy, a.restore);
		if (!res.ok && !error) error = sprintf('iw phy %s set txpower %s: %s', phy, a.restore, res.error);
		delete applied[phy];
	}
	// Bans of repeated kicks end with their rule (a one-shot kick's ban ends by itself, at most BAN_MAX_S).
	for (let mac, b in bans) if (b.rule && !live_kicks[mac]) lift_ban(mac);
	save_markers();
	schedule_kicks();
	return error;
}

// Undo everything: lift bans, restore transmit power, bring up radios netsim took down (from any owner).
// Also undoes what a previous controller left behind (its markers), so it runs at start (S4) and on reset (S6).
export function clear() {
	marker_cache = {};
	if (restart_timer) { restart_timer.cancel(); restart_timer = null; }
	if (kick_timer) { kick_timer.cancel(); kick_timer = null; }
	for (let tm in reapply_timers) tm.cancel();
	reapply_timers = [];
	let t = ctx.now(), lift = {};
	for (let mac, b in bans) if (b.until > t) for (let o in b.objs) lift[o + ' ' + mac] = [ o, mac ];
	for (let l in Hw.marker_read('bans')) {   // also those of a previous controller
		let f = split(l, ' ');
		if (length(f) == 2 && V.is_mac(f[1]) && match(f[0], /^hostapd\.[A-Za-z0-9_.-]{1,15}$/)) lift[l] = f;
	}
	for (let k, f in lift) Hw.unban(f[0], f[1]);
	bans = {};
	let restore = {};
	for (let l in Hw.marker_read('txpower')) {
		let m = match(l, /^([A-Za-z0-9_.-]{1,15}) (auto|fixed [0-9]{1,5})$/);
		if (m) restore[m[1]] = m[2];
	}
	for (let phy, a in applied) restore[phy] = a.restore;
	for (let phy, spec in restore) Hw.set_txpower(phy, spec);
	applied = {};
	let down = Hw.marker_read('down');
	for (let o, list in holders) for (let r in list) if (index(down, r) < 0) push(down, r);
	holders = {};
	for (let r in down) if (match(r, /^[A-Za-z0-9_.-]{1,15}$/)) Hw.wireless_up(r);
	save_markers();
	return { radios_up: down, txpower_restored: keys(restore) };
}

// ---- radios down / up (restart, power-off) -------------------------------------------------------------

function held(radio) {
	for (let o, list in holders) if (index(list, radio) >= 0) return true;
	return false;
}

export function is_down() { return length(keys(holders)) > 0; }

function reapply_later() {
	for (let tm in reapply_timers) tm.cancel();
	reapply_timers = [];
	for (let ms in REAPPLY_MS)
		push(reapply_timers, uloop.timer(ms, () => {
			applied = {};   // netifd has set the radio's own txpower again
			let e = update(values(ctx.rules()));
			if (e) ctx.log('controller', 'engine.error', { where: 'wifi', error: e });
		}));
}

// Take radios down at runtime (ubus network.wireless down; /etc/config/wireless is not touched).
// radio: one radio name, or null for every radio that is up. Returns the radios this call took down.
// They stay down until radios_up(owner), reset, controller restart, or the watchdog (marker `down`).
export function radios_down(owner, radio) {
	let list = filter(Hw.radios(), (r) => (radio == null || r.radio == radio) && (r.up || r.pending) && r.autostart);
	let mine = holders[owner] ?? [];
	let done = [];
	for (let r in list) {
		if (index(mine, r.radio) >= 0) continue;
		let was_held = held(r.radio);
		push(mine, r.radio);
		holders[owner] = mine;
		if (!was_held) { Hw.wireless_down(r.radio); push(done, r.radio); }
	}
	save_markers();
	return done;
}

// Bring back the radios owner took down, unless another owner still holds them. Returns the radios brought up.
export function radios_up(owner) {
	let mine = holders[owner];
	if (!mine) return [];
	delete holders[owner];
	let done = [];
	for (let r in mine) if (!held(r)) { Hw.wireless_up(r); push(done, r); }
	save_markers();
	if (length(done)) reapply_later();
	return done;
}

// ---- S1: never cut the requester's own connection ---------------------------------------------------------

// client: the requester's IP (uhttpd REMOTE_ADDR), null for internal calls (scenario steps), which skip the guard.
function requester(client) {
	if (type(client) != 'string' || !length(client)) return null;
	let mac = Hw.mac_of_ip(client);
	return { ip: client, mac, wireless: mac != null && Hw.clients()[mac] != null };
}

function cut_requester(msg) { return err(409, 'would_cut_requester', msg); }

// ---- requests --------------------------------------------------------------------------------------------

function no_wifi(what) {
	let list = Hw.radios();
	if (is_down()) return err(409, 'wifi_unavailable', sprintf('Wi-Fi is switched off by netsim right now (%s); %s', join(', ', keys(holders)), what));
	if (!length(list)) return err(409, 'wifi_unavailable', 'this router has no Wi-Fi radio (network.wireless reports none)');
	return err(409, 'wifi_unavailable', 'no Wi-Fi access point is up on this router. Enable Wi-Fi once in /etc/config/wireless (docs/INSTALL.md, "Wi-Fi")');
}

function int_in(body, k, range, clamped) {
	if (body[k] == null) return null;
	if (type(body[k]) != 'int' && type(body[k]) != 'double') return V.err('invalid_type', k + ' must be a number', k);
	let n = V.number(body[k], k, range);
	if (type(n) == 'object') return n;
	if (n[1]) push(clamped, k);
	return [ int(n[0] + 0.5) ];
}

function post_kick(body, source, req) {
	let bad = V.only_keys(body, [ 'mac', 'repeat_every_s', 'ban_s', 'reason', 'duration_s', 'hold', 'label' ]);
	if (bad) return { status: 400, body: bad };
	if (body.mac == null) return err(400, 'missing_field', 'mac is required: the Wi-Fi client\'s MAC address, or "all"', 'mac');
	let all = body.mac == 'all';   // every Wi-Fi client except the requester, once
	if (!all && !V.is_mac(body.mac)) return err(400, 'invalid_value', 'mac must be a MAC address, e.g. aa:bb:cc:dd:ee:ff, or "all"', 'mac');
	let mac = all ? null : lc(body.mac);
	if (!all && req?.mac == mac)
		return cut_requester(sprintf('%s is the device sending this request (%s): kicking it would cut its own connection to netsim. Send it from another device', mac, req.ip));
	let clamped = [];
	let rep = int_in(body, 'repeat_every_s', [ 5, 3600 ], clamped); if (rep?.error) return { status: 400, body: rep };
	let ban = int_in(body, 'ban_s', [ 0, BAN_MAX_S ], clamped);      if (ban?.error) return { status: 400, body: ban };
	let rsn = int_in(body, 'reason', [ 1, 65535 ], clamped);         if (rsn?.error) return { status: 400, body: rsn };
	let d = V.duration(body);
	if (d.error) return { status: 400, body: d };
	let lb = V.label(body);
	if (lb.error) return { status: 400, body: lb };
	let reason = rsn ? rsn[0] : 3;   // 3 = "deauthenticated because sending station is leaving" (IEEE 802.11)
	let ban_s = ban ? ban[0] : 0;

	if (all && rep != null) return err(400, 'invalid_value', 'mac "all" kicks once; repeating kicks need one MAC', 'repeat_every_s');
	if (!length(Hw.bss_objects()) || !length(Hw.serving())) return no_wifi('nothing to kick');
	if (all) {
		let kicked = [], errors = [];
		for (let m in keys(Hw.clients())) {
			if (req?.mac == m) continue;
			let k = do_kick(m, reason, ban_s, null);
			push(kicked, m);
			if (k.errors) push(errors, ...k.errors);
		}
		save_markers();
		ctx.log(source, 'wifi.kick', { mac: 'all', kicked, reason, ban_s, errors: length(errors) ? errors : null, label: lb.value });
		if (length(errors)) return err(500, 'engine_error', 'hostapd refused: ' + join('; ', errors));
		return { status: 200, body: { id: null, kicked, reason, ban_s,
			applied: { mac: 'all', reason, ban_s, kicks: length(kicked) }, expires_at: null, hold: false, label: lb.value, state: ctx.status() } };
	}
	let where = Hw.clients()[mac];

	if (rep == null) {   // once: an action, not a rule
		if (!where) return err(404, 'not_associated', sprintf('%s is not connected to this router\'s Wi-Fi', mac), 'mac');
		let k = do_kick(mac, reason, ban_s, null);
		save_markers();
		ctx.log(source, 'wifi.kick', { mac, aps: k.aps, reason, ban_s, errors: k.errors, label: lb.value });
		if (k.errors) return err(500, 'engine_error', 'hostapd refused: ' + join('; ', k.errors));
		return { status: 200, body: { id: null, kicked: mac, aps: k.aps, reason, ban_s,
			applied: { mac, reason, ban_s, kicks: 1 }, expires_at: null, hold: false, label: lb.value, state: ctx.status() } };
	}

	let params = { mac, repeat_every_s: rep[0], ban_s, reason };
	let r = { kind: 'wifi', mode: 'kick', target: { devices: [ mac ], dest: null }, params, label: lb.value,
		applied: { ...params, kicks: 0 }, kicks: 0, kick_at: null, ...d.value };
	let res = ctx.add_rule(r, source, 'wifi.kick_start', [ ...clamped, ...d.clamped ]);
	if (res.status != 200 || res.body.dry_run) return res;
	// The first kick now; the next ones from the kick timer.
	let k = do_kick(mac, reason, ban_s, r.id);
	r.kicks = 1;
	r.applied.kicks = 1;
	r.kick_at = ctx.now() + rep[0] * 1000;
	save_markers();
	schedule_kicks();
	ctx.log('controller', 'wifi.kick', { rule: r.id, mac, aps: k.aps, associated: length(k.aps) > 0, errors: k.errors, kicks: 1, label: r.label });
	res.body.aps = k.aps;
	res.body.applied = r.applied;
	if (!where) res.body.warning = mac + ' is not connected right now; it is kicked whenever it is connected at a repeat';
	return res;
}

// The radio a request means: the one named, or the only one serving clients.
function pick_radio(body, list) {
	let up = Hw.serving(list);
	if (body.radio != null && type(body.radio) == 'string' && !length(list) && match(body.radio, /^[A-Za-z0-9_.-]{1,15}$/))
		return { radio: null, serving: false };   // no radio at all: 409 (no Wi-Fi), not 400
	if (body.radio != null) {
		if (type(body.radio) != 'string' || !match(body.radio, /^[A-Za-z0-9_.-]{1,15}$/))
			return err(400, 'invalid_value', 'radio must be a radio name such as radio0', 'radio');
		let r = filter(list, (x) => x.radio == body.radio)[0];
		if (!r) return err(400, 'invalid_value', sprintf('no radio %s; radios: %s', body.radio, join(', ', map(list, (x) => x.radio)) || 'none'), 'radio');
		return { radio: r, serving: index(map(up, (x) => x.radio), r.radio) >= 0 };
	}
	if (length(up) == 1) return { radio: up[0], serving: true };
	if (length(up) > 1) return err(400, 'missing_field', 'this router has several radios up; give radio (' + join(', ', map(up, (x) => x.radio)) + ')', 'radio');
	return { radio: null, serving: false };
}

function post_txpower(body, source, req) {
	let bad = V.only_keys(body, [ 'radio', 'dbm', 'duration_s', 'hold', 'label' ]);
	if (bad) return { status: 400, body: bad };
	if (body.dbm == null) return err(400, 'missing_field', 'dbm is required: transmit power in dBm', 'dbm');
	if (type(body.dbm) != 'int' && type(body.dbm) != 'double') return err(400, 'invalid_type', 'dbm must be a number', 'dbm');
	let d = V.duration(body);
	if (d.error) return { status: 400, body: d };
	let lb = V.label(body);
	if (lb.error) return { status: 400, body: lb };
	if (body.dbm <= TXPOWER_SAFE_DBM && req?.wireless)
		return cut_requester(sprintf('this request comes over Wi-Fi (%s); %s dBm could cut its own connection. Use a wired connection for transmit power of %d dBm or less', req.ip, body.dbm, TXPOWER_SAFE_DBM));
	let list = Hw.radios();
	let p = pick_radio(body, list);
	if (p.status) return p;
	if (!p.serving || !p.radio?.phy) return no_wifi('transmit power can only be changed while an access point is up');
	let max = Hw.max_dbm(p.radio.phy) ?? 20;
	let clamped = [ ...d.clamped ];
	let n = V.number(body.dbm, 'dbm', [ 0, max ]);
	if (n[1]) push(clamped, 'dbm');
	let dbm = int(n[0] + 0.5);
	if (dbm > max) dbm = int(max);
	let params = { radio: p.radio.radio, phy: p.radio.phy, dbm, max_dbm: max, restore: p.radio.restore };
	let r = { kind: 'wifi', mode: 'txpower', target: { devices: null, dest: null }, params, label: lb.value,
		applied: { radio: p.radio.radio, phy: p.radio.phy, dbm, restore: p.radio.restore, reported_dbm: null }, ...d.value };
	let res = ctx.add_rule(r, source, 'wifi.txpower', clamped);
	if (res.status == 200 && !res.body.dry_run) {
		res.body.applied = r.applied;
		if (r.applied.reported_dbm != null && r.applied.reported_dbm != dbm)
			res.body.warning = sprintf('the driver reports %s dBm after asking for %d dBm', r.applied.reported_dbm, dbm);
	}
	return res;
}

function post_restart(body, source, req) {
	let bad = V.only_keys(body ?? {}, [ 'radio', 'label' ]);
	if (bad) return { status: 400, body: bad };
	let lb = V.label(body ?? {});
	if (lb.error) return { status: 400, body: lb };
	if (req?.wireless)
		return cut_requester(sprintf('this request comes over Wi-Fi (%s); a restart would disconnect it. Use a wired connection to restart Wi-Fi', req.ip));
	let list = Hw.radios();
	let names = null;
	if (body?.radio != null) {
		let p = pick_radio(body, list);
		if (p.status) return p;
		if (!p.serving) return no_wifi('there is nothing to restart');
		names = [ p.radio.radio ];
	}
	else names = map(Hw.serving(list), (x) => x.radio);
	if (is_down()) return no_wifi('there is nothing to restart');
	if (!length(names)) return no_wifi('there is nothing to restart');
	if (restart_timer) return err(409, 'busy', 'a Wi-Fi restart is already in progress');
	let clients = length(keys(Hw.clients()));
	for (let r in names) radios_down('restart', r);
	restart_timer = uloop.timer(RESTART_GAP_MS, () => {
		restart_timer = null;
		let up = radios_up('restart');
		ctx.log('controller', 'wifi.restart_up', { radios: up });
	});
	ctx.log(source, 'wifi.restart', { radios: names, clients_disconnected: clients, back_in_s: RESTART_GAP_MS / 1000.0, label: lb.value });
	return { status: 200, body: { restarted: names, clients_disconnected: clients, back_in_s: RESTART_GAP_MS / 1000.0,
		note: 'clients reconnect by themselves, usually within 5-15 s of the radio coming back', state: ctx.status() } };
}

// ---- views ---------------------------------------------------------------------------------------------

// For GET /status: cheap (one ubus call). Stays marked hardware-pending until tested on the router.
export function view() {
	let list = Hw.radios();
	let overrides = {};
	for (let phy, a in applied) overrides[phy] = { dbm: a.dbm, rule: a.rule };
	return {
		status: 'hardware-pending', note: NOTE,
		available: length(Hw.serving(list)) > 0,
		radios: map(list, (r) => ({ radio: r.radio, up: r.up, phy: r.phy, band: r.band, interfaces: map(r.ifaces, (i) => i.ifname),
			txpower_override_dbm: applied[r.phy]?.dbm ?? null })),
		down_by_netsim: length(keys(holders)) ? holders : null,
	};
}

// GET /wifi: radios with clients and current power (a few more calls than view()).
function get_wifi() {
	let v = view();
	let cl = Hw.clients();
	for (let r in v.radios) {
		let rd = filter(Hw.radios(), (x) => x.radio == r.radio)[0];
		r.txpower_dbm = length(rd?.ifaces) ? Hw.read_txpower(rd.ifaces[0].ifname) : null;
		r.max_dbm = r.phy ? Hw.max_dbm(r.phy) : null;
	}
	v.clients = map(sort(keys(cl)), (mac) => ({ mac, aps: cl[mac] }));
	v.bans = map(filter(keys(bans), (m) => bans[m].until > ctx.now()), (m) => ({ mac: m, until: ctx.iso(bans[m].until) }));
	return v;
}

export function route(method, segs, body, source, client) {
	let n = length(segs);
	let req = (method == 'POST' && n == 2) ? requester(client) : null;
	let only = (m, f) => (method == m) ? f() : err(405, 'method_not_allowed', sprintf('use %s for /%s', m, join('/', segs)));
	if (n == 1) return only('GET', () => ({ status: 200, body: get_wifi() }));
	if (n == 2 && segs[1] == 'kick') return only('POST', () => post_kick(body ?? {}, source, req));
	if (n == 2 && segs[1] == 'txpower') return only('POST', () => post_txpower(body ?? {}, source, req));
	if (n == 2 && segs[1] == 'restart') return only('POST', () => post_restart(body ?? {}, source, req));
	return err(404, 'not_found', 'no such endpoint: /' + join('/', segs));
}

export function init(c) {
	ctx = c;
	Hw.init(c.conn);
}

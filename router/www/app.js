// netsim web panel. Plain JS, no build step. Talks only to /api/v1 on the same origin.
'use strict';

// -- pure helpers (exported for the node self-test)

function presetTitle(n) {
	const s = String(n).replace(/[_-]+/g, ' ').replace(/\b(\d)g\b/g, '$1G').replace(/\bwifi\b/, 'Wi-Fi').replace(/\bedge\b/, 'EDGE');
	return s.charAt(0).toUpperCase() + s.slice(1);
}

function fmtDur(s) {
	s = Math.max(0, Math.ceil(s));
	const h = Math.floor(s / 3600), m = Math.floor((s % 3600) / 60), r = s % 60;
	const p = (x) => String(x).padStart(2, '0');
	return h ? h + ':' + p(m) + ':' + p(r) : m + ':' + p(r);
}

function num(x) { return Math.round(x * 100) / 100; }

function fmtKbit(k) {
	if (!k) return 'No cap';
	if (k < 1000) return num(k) + ' kbit/s';
	return num(k / 1000) + ' Mbit/s';
}

// Delay shapes. latency_ms is round trip, half per direction; jitter_ms applies in each direction.
// Uniform: one way is L/2 ± J, so a round trip spans L ± 2J. Normal: J is the sigma per direction,
// so the round trip's sigma is J·√2.
function delayFromUniform(min, max) { return { lat: (min + max) / 2, jit: (max - min) / 4 }; }
function delayFromNormal(avg, sd) { return { lat: avg, jit: sd / Math.SQRT2 }; }
function delayShown(lat, jit) {
	return { min: Math.max(0, num(lat - 2 * jit)), max: num(lat + 2 * jit), avg: num(lat), sd: num(jit * Math.SQRT2) };
}

function feel(ms) {
	return ms < 30 ? 'Hard to notice.' : ms < 150 ? 'Calls and games feel it.' : ms < 400 ? 'Pages feel sluggish; calls lag.'
		: ms < 1000 ? 'Every tap waits.' : 'Apps feel stuck; some requests time out.';
}

function delayWords(mode, lat, jit) {
	const d = delayShown(lat, jit);
	if (mode === 'const' || !jit) return lat ? 'Every round trip takes ' + d.avg + ' ms longer. ' + feel(lat) : 'No added delay.';
	return (mode === 'normal' ? 'Round trips take ' + d.avg + ' ms longer on average; 2 in 3 within ±' + d.sd + ' ms. '
		: 'Round trips take ' + d.min + ' to ' + d.max + ' ms longer, mostly near ' + d.avg + '. ') + feel(lat + jit) + (jit >= 10 ? ' Calls stutter.' : '');
}

// Bandwidth as number + unit (kbit per unit).
function bestUnit(k) { return k >= 1000 ? 1000 : k > 0 && k < 1 ? 0.001 : 1; }

// Share of 1500-byte packets hit by bit error rate ber, in %, as the router computes it.
const sup = (n) => String(n).replace(/\d/g, (d) => '⁰¹²³⁴⁵⁶⁷⁸⁹'[d]);
function berPct(ber) { return (1 - Math.pow(1 - ber, 12000)) * 100; }

// IPv4 helpers. No string splitting on slashes here (rig/test_panel.py reads '/…' strings as API paths).
function ipNum(s) {
	const m = /^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$/.exec(String(s).trim());
	if (!m || m.slice(1).some((x) => +x > 255)) return null;
	return ((+m[1] << 24) >>> 0) + (+m[2] << 16) + (+m[3] << 8) + +m[4];
}
function cidr(s) {
	const m = /^([\d.]+)\/(\d+)$/.exec(String(s || ''));
	const n = m && ipNum(m[1]);
	if (n == null || +m[2] > 32) return null;
	const size = Math.pow(2, 32 - m[2]), net = n - n % size;
	return { net, last: net + size - 1 };
}

// Why ip can't be reserved for mac, or '' if it can. dh is GET /dhcp.
function resIpProblem(ip, mac, dh) {
	const n = ipNum(ip), sn = cidr(dh && dh.subnet);
	if (n == null) return 'Enter an IPv4 address such as 192.168.1.50.';
	if (sn && (n <= sn.net || n >= sn.last)) return 'Use a device address inside ' + dh.subnet + '.';
	if (dh && ip.trim() === dh.router) return 'That is the router\'s own address.';
	const r = dh && dh.reservations.find((x) => x.ip === ip.trim() && x.mac !== mac);
	return r ? 'Already reserved for ' + r.mac + '.' : '';
}

function durWords(s) {
	s = Math.round(s);
	if (s % 3600 === 0) return s / 3600 + ' h';
	if (s >= 60 && s % 60 === 0) return s / 60 + ' min';
	return s >= 3600 ? fmtDur(s) : s >= 60 ? Math.floor(s / 60) + ' min ' + s % 60 + ' s' : s + ' s';
}

// Bandwidth sliders: positions 0-99 are a log scale from 32 kbit/s to 100 Mbit/s; 100 is "no cap".
const BW_MIN = 32, BW_MAX = 100000;
function posToKbit(p) {
	p = +p;
	if (p >= 100) return 0;
	const k = BW_MIN * Math.pow(BW_MAX / BW_MIN, p / 99);
	const mag = Math.pow(10, Math.floor(Math.log10(k)) - 1);
	return Math.round(k / mag) * mag;
}
function kbitToPos(k) {
	if (!k || k <= 0) return 100;
	const p = Math.round(99 * Math.log(k / BW_MIN) / Math.log(BW_MAX / BW_MIN));
	return Math.max(0, Math.min(99, p));
}

// Random scheduled drops: average drop length Y, average period X.
// The controller picks drop lengths uniformly in [min_s, max_s] and gaps in [0.2, 1.8] x avg_interval_s.
function randomParams(X, Y) {
	const min = Math.max(1, Math.round(Y / 2));
	const max = Math.min(600, Math.max(min, 2 * Y - min));
	return { mode: 'random', min_s: min, max_s: max, avg_interval_s: Math.max(2, X - Y) };
}

function mulberry32(a) {
	return function () {
		a |= 0; a = a + 0x6D2B79F5 | 0;
		let t = Math.imul(a ^ a >>> 15, 1 | a);
		t = t + Math.imul(t ^ t >>> 7, 61 | t) ^ t;
		return ((t ^ t >>> 14) >>> 0) / 4294967296;
	};
}

// Segments of down time in the first `secs` seconds. Flap starts down; random starts up.
function timeline(mode, X, Y, secs, seed) {
	const out = [];
	if (!(X > 0 && Y > 0)) return out;
	let t = 0;
	if (mode === 'flap') {
		const up = Math.max(0, X - Y);
		while (t < secs) {
			out.push({ start: t, end: Math.min(secs, t + Y) });
			t += Y + up;
			if (up <= 0) break;
		}
		return out;
	}
	const p = randomParams(X, Y), rnd = mulberry32(seed || 1);
	for (let i = 0; i < 1000 && t < secs; i++) {
		t += p.avg_interval_s * (0.2 + 1.6 * rnd());
		if (t >= secs) break;
		const d = p.min_s + rnd() * (p.max_s - p.min_s);
		out.push({ start: t, end: Math.min(secs, t + d) });
		t += d;
	}
	return out;
}

function sameDevice(list, d) {
	return Array.isArray(list) && list.length === 1 && d &&
		(list[0] === d.mac || list[0] === d.ip);
}

function targetWords(t, devName) {
	if (!t) return 'all devices';
	let s = (!t.devices || t.devices === 'all') ? 'all devices' : t.devices.map(devName).join(', ');
	if (t.dest) s += ' to ' + t.dest;
	return s;
}

const toWhere = (d) => (d === '0.0.0.0/0' ? 'every destination' : d);
const MODE_WORDS = { blackhole: 'time out', refuse: 'refuse', kill_established: 'cut open connections' };

function condSummary(a) {
	if (!a) return '';
	const p = [];
	if (a.latency_ms) p.push(num(a.latency_ms) + ' ms');
	if (a.jitter_ms) p.push('±' + num(a.jitter_ms) + ' ms');
	if (a.loss_pct) p.push(+a.loss_pct.toPrecision(3) + '% ' + (a.loss_mode === 'burst' ? 'bursty ' : '') + 'loss');
	if (a.down_kbit) p.push('down ' + fmtKbit(a.down_kbit));
	if (a.up_kbit) p.push('up ' + fmtKbit(a.up_kbit));
	if (a.corrupt_pct) p.push(num(a.corrupt_pct) + '% corrupt');
	if (a.duplicate_pct) p.push(num(a.duplicate_pct) + '% duplicated');
	if (a.reorder_pct) p.push(num(a.reorder_pct) + '% reordered');
	if (a.delay_dist && a.delay_dist !== 'uniform' && a.jitter_ms) p.push(a.delay_dist + ' delay');
	if (a.ber) p.push('bit errors 1 in 10' + sup(Math.round(-Math.log10(a.ber))));
	return p.join(', ');
}

// What an uplink really is, from netifd's view of it (GET /uplink → uplinks.wan / .cellular). The names are
// netsim's config keys; the "cellular" interface can be a Wi-Fi client link (LuCI calls that one wwan too).
function uplinkKind(u, key) {
	if (u && /^(qmi|mbim|ncm|3g|modemmanager)$/.test(u.proto || '')) return 'cellular';
	if (u && /(sta\d*|wlan\d*|-sta)$/.test(u.device || '') && !/^eth/.test(u.device || '')) return 'wifi';
	return key === 'wan' ? 'ethernet' : (u && u.proto === 'dhcp' && u.device && !/^wwan/.test(u.device) ? 'other' : 'cellular');
}
const UPLINK_WORDS = { ethernet: 'Ethernet', wifi: 'Wi-Fi uplink', cellular: 'Cellular', other: 'Second uplink' };
function uplinkName(view, key) {
	if (key === 'all') return 'every uplink';
	const u = view && view.uplinks && view.uplinks[key];
	return UPLINK_WORDS[uplinkKind(u, key)] || key;
}
const POWER_PHASE = { off: 'Off', boot_lan: 'Booting: LAN back, router still silent', boot_services: 'Booting: router answering, no internet yet' };

// Plain-words title and detail for a rule view from GET /status. up: the uplink view, to name uplinks.
function describeRule(r, devName, up) {
	const pr = r.params || {};
	let title, detail = '';
	if (r.kind === 'conditions') {
		title = r.preset ? presetTitle(r.preset) : 'Custom conditions';
		detail = condSummary(r.applied);
	} else if (r.kind === 'outage') {
		if (r.mode === 'drop') title = 'Internet blocked';
		else if (r.mode === 'flap') title = 'Drops: ' + pr.down_s + ' s down, ' + pr.up_s + ' s up';
		else if (r.mode === 'random') title = 'Random drops, ' + pr.min_s + '–' + pr.max_s + ' s';
		else if (r.mode === 'no_internet') title = 'No internet, Wi-Fi stays up';
		else if (r.mode === 'brownout') { title = 'Brownout'; detail = condSummary(r.applied); }
		else if (r.mode === 'large_packets') { title = 'Large data gets stuck'; detail = 'packets over ' + pr.max_bytes + ' bytes vanish'; }
		else title = 'Outage ' + r.mode;
	} else if (r.kind === 'block') {
		const d = r.dest || pr;
		const where = toWhere(d.dest) + (d.port ? ' port ' + d.port : '') +
			(d.proto && d.proto !== 'any' ? ' ' + d.proto.toUpperCase() : '');
		if (r.mode === 'kill_established')
			title = pr.repeat_every_s ? 'Cut open connections every ' + pr.repeat_every_s + ' s' : 'Cut open connections';
		else title = pr.down_s ? 'Blocked ' + pr.down_s + ' s, then open ' + pr.up_s + ' s' : 'Blocked';
		detail = where;
	} else if (r.kind === 'dns') {
		title = 'DNS: ' + dnsTitle(pr);
		detail = dnsWhere(pr);
	} else if (r.kind === 'dhcp') {
		title = pr.every_s ? 'IP changes every ' + durWords(pr.every_s) : 'IP change';
		const as = Object.keys(pr.assignments || {});
		detail = as.length ? as.map((m) => devName(m) + ' → ' + pr.assignments[m]).join(', ') +
			(pr.rotations > 1 ? ', ' + pr.rotations + ' changes so far' : '') : 'No device moved yet';
	} else if (r.kind === 'power') {
		title = 'Router turned off';
		detail = 'boots in ' + (pr.boot_s != null ? pr.boot_s : 30) + ' s when the time is up' +
			(pr.wifi === 'kept_up' ? '; Wi-Fi kept up for your device' : '');
	} else if (r.kind === 'wifi') {
		if (r.mode === 'kick') {
			title = pr.repeat_every_s ? 'Wi-Fi kick every ' + durWords(pr.repeat_every_s) : 'Wi-Fi kick';
			detail = devName(pr.mac) + (pr.ban_s ? ', kept off ' + pr.ban_s + ' s each time' : '') + (pr.kicks ? ', ' + pr.kicks + ' so far' : '');
		} else if (r.mode === 'txpower') {
			title = 'Wi-Fi power ' + pr.dbm + ' dBm';
			detail = (pr.reported_dbm != null && pr.reported_dbm !== pr.dbm ? 'radio reports ' + pr.reported_dbm + ' dBm' : '');
		} else title = 'Wi-Fi ' + r.mode;
	} else if (r.kind === 'uplink') {
		const n = (k) => uplinkName(up, k);
		if (r.mode === 'select') title = 'Only ' + n(pr.uplink) + ' internet';
		else if (r.mode === 'kill') title = n(pr.uplink) + ' internet cut';
		else if (r.mode === 'modem_restart') title = pr.mode === 'reset' ? 'Modem rebooting' : 'Modem radio off';
		else if (r.mode === 'modem_mode') title = pr.mode === '3g' ? 'Modem on 3G only' : 'Modem on 4G only';
		else title = 'Uplink ' + r.mode;
		if (pr.down && pr.down.length) detail = 'down: ' + pr.down.join(', ');
	} else title = r.kind + (r.mode ? ' ' + r.mode : '');
	if (r.kind === 'power' || r.kind === 'uplink' || (r.kind === 'wifi' && r.mode === 'txpower')) return { title, detail, who: 'the whole router' };
	const who = targetWords(r.target, devName);
	return { title, detail, who };
}

const DNS_WORDS = { timeout: 'lookups time out', nxdomain: 'no such domain', servfail: 'server error', slow: 'slow lookups' };
function dnsTitle(p) { return p.mode === 'slow' ? 'lookups ' + num(p.delay_ms / 1000) + ' s late' : DNS_WORDS[p.mode] || p.mode; }
function dnsWhere(p) {
	return (p.domains ? p.domains.join(', ') : 'every name') + (p.fail_pct ? (p.sticky ? ', some names (' + p.fail_pct + '%)' : ', ' + p.fail_pct + '% of lookups') : '') + (p.block_doh ? ', encrypted DNS blocked' : '');
}

const OUT_WORDS = { drop: 'drop everything', flap: 'flapping', random: 'random drops', brownout: 'a brownout', no_internet: 'no internet, Wi-Fi up', large_packets: 'large data gets stuck' };

// One scenario step in plain words, without its length.
function stepWords(s) {
	const b = s.body || {};
	switch (s.action) {
	case 'conditions': return b.preset ? presetTitle(b.preset) + (b.overrides ? ', adjusted' : '') : 'Conditions: ' + (condSummary(b) || 'custom');
	case 'outage': return 'Outage' + (b.mode ? ': ' + (OUT_WORDS[b.mode] || b.mode) : '');
	case 'block': return (b.mode === 'kill_established' ? 'Cut connections to ' : 'Block ') + toWhere(b.dest) + (b.down_s ? ', on and off' : '');
	case 'power': return 'Turn the router off' + (b.duration_s ? ' for ' + durWords(b.duration_s) : '');
	case 'wifi_kick': return b.mac === 'all' ? 'Kick every device off Wi-Fi' : 'Kick a device off Wi-Fi';
	case 'wifi_txpower': return 'Wi-Fi power ' + b.dbm + ' dBm';
	case 'wifi_restart': return 'Restart Wi-Fi';
	case 'uplink': return b.action === 'kill' ? (b.uplink === 'wan' ? 'Ethernet' : '4G') + ' connection off' : b.action === 'restore' ? (b.uplink === 'wan' ? 'Ethernet' : 'Connection') + ' back' : 'Internet connection: ' + (b.action || 'change');
	case 'dns': return 'DNS: ' + dnsTitle(b) + (b.domains ? ' for ' + b.domains.join(', ') : '');
	case 'dhcp_rotate': return 'Change IP addresses' + (b.every_s ? ' every ' + durWords(b.every_s) : '');
	case 'wait': return 'No change';
	case 'clear': return "Undo this scenario's changes";
	case 'remove': return "Undo step " + b.step + "'s changes";
	case 'reset': return 'Reset the network';
	}
	return s.action;
}

// rn(id) names a rule in plain words (the panel remembers them); the id if unknown.
function logMessage(ev, devName, rn) {
	rn = rn || String;
	const R = rn(ev.rule), tgt = () => targetWords(ev.target, devName);
	const p = ev.params || {};
	let m;
	switch (ev.action) {
	case 'conditions.apply': m = 'Applied ' + (ev.preset ? presetTitle(ev.preset) : 'custom conditions') + ' to ' + tgt(); break;
	case 'outage.start': m = 'Started ' + ({ drop: 'a full drop', flap: 'flapping', random: 'random drops', brownout: 'a brownout', no_internet: 'no internet (Wi-Fi stays up)',
		large_packets: 'large data getting stuck (over ' + p.max_bytes + ' bytes)' }[ev.mode] || ev.mode) + ' for ' + tgt(); break;
	case 'dns.start': m = 'Started a DNS fault (' + dnsTitle(p) + ') on ' + dnsWhere(p) + ' for ' + tgt(); break;
	case 'dhcp.rotate_start': m = 'Started IP changes ' + (p.every_s ? 'every ' + durWords(p.every_s) : 'once') + ' for ' + tgt(); break;
	case 'dhcp.rotate': m = R + ': ' + ev.moved + (ev.moved === 1 ? ' device gets' : ' devices get') + ' a new IP' + (ev.pool_full ? '; no free address for ' + ev.pool_full.map(devName).join(', ') : ''); break;
	case 'dhcp.reserve': m = 'Reserved ' + ev.ip + ' for ' + devName(ev.mac) + (ev.name ? ' as ' + ev.name : ''); break;
	case 'dhcp.unreserve': m = 'Removed the reserved IP ' + ev.ip + ' of ' + devName(ev.mac); break;
	case 'device.moved': m = 'A device has a new IP; these follow it: ' + Object.keys(ev.resolved || {}).map(rn).join(', '); break;
	case 'scenario.save': m = 'Saved scenario ' + presetTitle(ev.name); break;
	case 'scenario.delete': m = 'Deleted scenario ' + presetTitle(ev.name); break;
	case 'scenario.start': m = 'Started scenario ' + presetTitle(ev.scenario) + ' (' + durWords(ev.total_s) + ') for ' + tgt(); break;
	case 'scenario.step': m = presetTitle(ev.scenario) + ', step ' + ev.step + ' of ' + ev.steps + ': ' + stepWords({ action: ev.step_action, body: ev.body }) +
		' for ' + durWords(ev.hold_s) + (ev.note ? ' (' + ev.note + ')' : '') + (ev.error ? (ev.skipped ? '. Skipped: ' : '. Failed: ') + ev.error : ''); break;
	case 'scenario.finish': m = 'Scenario ' + presetTitle(ev.scenario) + ' finished'; break;
	case 'scenario.stop': m = 'Scenario ' + presetTitle(ev.scenario) + ' stopped at step ' + ev.step + ' of ' + ev.steps +
		(ev.reason === 'reset' ? ' by a network reset' : ev.reason === 'error' ? ' after an error: ' + ev.error + '. Network reset' : '. Network reset'); break;
	case 'block.start':
		m = (ev.mode === 'kill_established' ? (p.repeat_every_s ? 'Cutting open connections every ' + p.repeat_every_s + ' s' : 'Cut open connections')
			: 'Blocked') + ' to ' + toWhere((ev.dest && ev.dest.dest) || p.dest || '?') + ' for ' + tgt();
		if (ev.flows_marked != null) m += ', ' + ev.flows_marked + ' connections cut';
		break;
	case 'block.cut': m = 'Cut ' + ev.flows_marked + ' open connections (' + R + ')'; break;
	case 'power.off': m = 'Router turned off for ' + tgt() + (p.boot_s != null ? ', ' + p.boot_s + ' s boot' : ''); break;
	case 'wifi.kick': if (ev.mac === 'all') { m = 'Kicked ' + (ev.kicked || []).length + ' devices off Wi-Fi'; break; }
		m = 'Kicked ' + devName(ev.mac) + ' off Wi-Fi' + (ev.associated === false ? ' (it was not connected)' : '') + (ev.rule ? ' (' + R + ')' : ''); break;
	case 'wifi.kick_start': m = 'Started kicking ' + devName(p.mac) + ' off Wi-Fi every ' + durWords(p.repeat_every_s); break;
	case 'wifi.txpower': m = 'Wi-Fi power set to ' + p.dbm + ' dBm'; break;
	case 'wifi.restart': m = 'Restarted Wi-Fi' + (ev.clients_disconnected != null ? ', ' + ev.clients_disconnected + ' devices disconnected' : ''); break;
	case 'wifi.restart_up': m = 'Wi-Fi back up'; break;
	case 'uplink.select': m = 'Internet: using only ' + (p.uplink || '?'); break;
	case 'uplink.kill': m = 'Internet: cut ' + (p.uplink || '?'); break;
	case 'uplink.modem_restart': m = p.mode === 'reset' ? 'Rebooting the modem' : 'Modem radio off'; break;
	case 'uplink.modem_mode': m = 'Modem set to ' + (p.mode === '3g' ? '3G' : '4G') + ' only'; break;
	case 'uplink.error': m = 'Internet connection error: ' + ev.error; break;
	case 'modem.command': m = 'Modem: ' + ev.what + (ev.ok ? '' : ' failed' + (ev.output ? ': ' + ev.output : '')); break;
	case 'rule.remove': m = 'Removed ' + R; break;
	case 'rule.expired': m = R + ' ended: time is up'; break;
	case 'rule.extend': m = 'Extended ' + R + (ev.hold ? ' until reset' : ''); break;
	case 'outage.phase': m = R + (MODE_WORDS[ev.mode] && ev.mode !== 'kill_established' ? (ev.phase === 'down' ? ': blocked again' : ': open again')
		: ev.phase === 'down' ? ': connection dropped' : ': connection back'); break;
	case 'reset': m = 'Network reset: every change removed'; break;
	case 'preset.save': m = 'Saved preset ' + ev.name; break;
	case 'preset.delete': m = 'Deleted preset ' + ev.name; break;
	case 'device.name': m = ev.name ? 'Named ' + ev.mac + ' "' + ev.name + '"' : 'Removed the name of ' + ev.mac; break;
	case 'domain.resolved': m = R + ': domain now resolves to ' + ((ev.ips || []).join(', ') || 'nothing'); break;
	case 'engine.error': m = 'Engine error in ' + ev.where + ': ' + ev.error; break;
	case 'internal.error': m = 'Internal error: ' + ev.error; break;
	case 'controller.start': m = 'netsim started (version ' + ev.version + ')'; break;
	default: {
		const rest = Object.assign({}, ev); delete rest.ts; delete rest.source; delete rest.action;
		const j = JSON.stringify(rest);
		m = ev.action + (j !== '{}' ? ' ' + (j.length > 160 ? j.slice(0, 157) + '…' : j) : '');
	}
	}
	if (ev.label) m += ' (label: ' + ev.label + ')';
	return m;
}

function sourceName(s) { return s === 'controller' ? 'netsim' : (s || 'api'); }

const PRESET_NAME_RE = /^[a-z0-9][a-z0-9_-]{0,31}$/;

if (typeof module !== 'undefined') module.exports = { presetTitle, fmtDur, fmtKbit, posToKbit, kbitToPos, randomParams,
	timeline, sameDevice, describeRule, logMessage, sourceName, condSummary, PRESET_NAME_RE, delayFromUniform, delayFromNormal,
	delayShown, delayWords, bestUnit, berPct, ipNum, cidr, resIpProblem, durWords, stepWords, uplinkKind, uplinkName };

// -- browser part

if (typeof document !== 'undefined') (function () {

const $ = (id) => document.getElementById(id);
const radio = (n) => document.querySelector('input[name="' + n + '"]:checked').value;
const qsa = (s, r) => [...(r || document).querySelectorAll(s)];
const AI = 'aria-invalid';
const LS_KEY = 'netsim.token';
let token = null;
try { token = localStorage.getItem(LS_KEY); } catch (e) { /* private mode */ }

let state = null, devices = [], presets = {}, events = [], lastTs = null, lastTime = null;
let reach = null; // true, false (no answer), 'down' (controller not running)
let gen = 0; // bumped when polling restarts, so old loops stop
const ruleEls = new Map(), rowEls = new Map();
let selPreset = null, qDirty = false;
const qVal = { down: 0, up: 0 };

function el(tag, attrs, ...kids) {
	const e = document.createElement(tag);
	for (const k in attrs || {}) {
		const v = attrs[k];
		if (v == null || v === false) continue;
		if (k === 'class') e.className = v;
		else if (k === 'text') e.textContent = v;
		else if (k.startsWith('on')) e.addEventListener(k.slice(2), v);
		else e.setAttribute(k, v === true ? '' : v);
	}
	for (const c of kids) if (c != null) e.append(c);
	return e;
}

// Put node at position i without moving it if it is already there (moving a node drops its focus).
function place(p, node, i) { if (p.children[i] !== node) p.insertBefore(node, p.children[i] || null); }

function devFor(id) { return devices.find((d) => d.mac === id || d.ip === id); }
function devName(id) {
	const d = devFor(id);
	return d ? (d.name || d.hostname || d.ip) : id;
}

// -- API

class ApiError extends Error {
	constructor(o) { super(o.message || 'Request failed'); Object.assign(this, o); }
}

async function api(method, path, body, opts) {
	const headers = { 'X-Netsim-Source': 'panel' };
	if (token) headers.Authorization = 'Bearer ' + token;
	if (body) headers['Content-Type'] = 'application/json';
	const ctl = new AbortController();
	const to = setTimeout(() => ctl.abort(), 8000);
	let res;
	try {
		res = await fetch('/api/v1' + path, { method, headers, body: body ? JSON.stringify(body) : undefined, cache: 'no-store', signal: ctl.signal });
	} catch (e) {
		setReach(false);
		throw new ApiError({ net: true, message: "Couldn't reach the router." });
	} finally { clearTimeout(to); }
	let j = null;
	try { j = await res.json(); } catch (e) { /* not JSON */ }
	if (res.status === 401) {
		if (!(opts && opts.quiet401)) showToken('Your sign-in has expired or the token changed. Sign in again.');
		throw new ApiError({ auth: true, message: 'The router refused the token.' });
	}
	const err = j && j.error;
	if (res.status === 503 && err && err.code === 'controller_unavailable') {
		setReach('down');
		throw new ApiError({ status: 503, message: 'netsim is not running on the router.' });
	}
	setReach(true);
	if (!res.ok) throw new ApiError(Object.assign({ status: res.status }, err || { message: 'The router answered ' + res.status + '.' }));
	if (j && j.state) renderStatus(j.state);
	return j || {};
}

function setReach(r) {
	if (reach === r) return;
	reach = r;
	const b = $('banner');
	b.hidden = r === true;
	document.body.classList.toggle('stale', r !== true);
	b.textContent = r === false ? "Couldn't reach the router. Retrying… What you see below may be out of date." : r === 'down' ? "The router answers, but netsim isn't running. Retrying…" : '';
	renderPill();
}

// -- errors next to the control that caused them

function clearErrs(scope) {
	for (const e of qsa('[aria-invalid="true"]', scope)) e.removeAttribute(AI);
}

function fieldEl(field, scope) {
	if (!field) return null;
	let f = String(field).replace(/\[\d+\]$/, '').replace(/^overrides\./, '').replace(/^steps\[.*/, 'steps');
	if (f === 'hold') f = 'duration_s';
	const sel = '[data-f="' + f.replace(/"/g, '') + '"]';
	return (scope && scope.querySelector(sel)) || document.querySelector(sel);
}

function msg(errEl, text, kind) {
	errEl.textContent = text || '';
	errEl.className = kind || 'err';
}

function showErr(errEl, e, scope) {
	let t = e.message || 'Something went wrong.';
	t = t.charAt(0).toUpperCase() + t.slice(1) + (/[.!?]$/.test(t) ? '' : '.');
	if (e.status && !e.net) t += ' Nothing was changed.';
	msg(errEl, t, 'err');
	const f = fieldEl(e.field, scope);
	if (f) { f.setAttribute(AI, 'true'); for (let d = f.closest('details'); d; d = d.parentElement.closest('details')) d.open = true; if (f.focus && f !== document.activeElement && f.tagName !== 'DIV') f.focus(); }
}

// Run an action: busy button, inline errors, warnings the API attached to a 200.
async function run(btn, errEl, fn, scope) {
	clearErrs(scope);
	if (errEl) msg(errEl, '');
	if (btn) btn.disabled = true;
	try {
		const j = await fn();
		const notes = [];
		if (j && j.warning) notes.push('Applied, but ' + j.warning + '.');
		if (j && j.clamped && j.clamped.length) notes.push('Adjusted to the allowed range: ' + j.clamped.join(', ') + '.');
		if (j && j.flows_marked != null) notes.push(j.flows_marked + ' open connections cut.');
		if (errEl && notes.length) msg(errEl, notes.join(' '), 'note');
		return j;
	} catch (e) {
		if (errEl && !e.auth) showErr(errEl, e, scope);
		return null;
	} finally { if (btn) btn.disabled = false; }
}

function localErr(field, message) { return new ApiError({ field, message }); }

// -- shared controls

function durBody() {
	const v = radio('dur');
	const b = v === 'hold' ? { hold: true } : { duration_s: +v };
	return b;
}

function whoTarget() {
	const w = radio('who');
	if (w === 'pick') {
		const macs = qsa('input:checked', $('who-devs')).map((c) => c.value);
		if (!macs.length) throw localErr('target.devices', 'Pick at least one device.');
		return { devices: macs };
	}
	if (w === 'dest') {
		const d = $('who-dest').value.trim();
		if (!d) throw localErr('target.dest', 'Enter a destination.');
		return { dest: d };
	}
	return null;
}

// -- status

function renderPill() {
	const n = state ? state.rules.length + (state.scenario ? 1 : 0) : 0;
	const p = $('pill');
	let t, c;
	if (reach === false) { t = 'Router unreachable'; c = 'off'; }
	else if (reach === 'down') { t = 'netsim not running'; c = 'off'; }
	else if (!state) { t = 'Connecting…'; c = 'off'; }
	else if (!n) { t = 'Network is clean'; c = 'clean'; }
	else { t = n + ' active'; c = 'live'; }
	p.className = 'pill ' + c;
	$('pill-text').textContent = t;
	$('topbar').classList.toggle('live', c === 'live');
}

// ---- optimistic changes
// A click shows its result at once; the request runs behind it. Each pending change can add a stand-in rule,
// hide rules (a removal, or the rule it replaces), edit rules (+5 min), or set the scenario. The screen is always
// the router's last state with the pending changes laid over it. When the request ends the change is dropped:
// on success the router's answer already shows the real result, on failure the screen falls back and says why.
let server = null, pseq = 0, stateVer = 0;
const pend = [];

function pendStart(p) {
	p.seq = ++pseq;
	if (p.add) Object.assign(p.add, { id: 'pending-' + p.seq, _seq: p.seq });
	pend.push(p);
	stateVer++;
	paint();
	return p;
}

function pendEnd(p) {
	const i = pend.indexOf(p);
	if (i >= 0) pend.splice(i, 1);
	stateVer++;
	paint();
}

async function optimistic(p, fn) {
	pendStart(p);
	try { return await fn(); } finally { pendEnd(p); }
}

// A stand-in rule for a request body, shaped like a rule from GET /status.
function fakeRule(kind, b) {
	const el_ = server ? (performance.now() - server.fetched) / 1000 : 0, now = Date.now();
	const r = { kind, mode: b.mode, preset: b.preset, params: b, target: b.target || null, label: b.label, hold: !!b.hold,
		applied: b.preset ? presets[b.preset] : b };
	if (!b.hold && b.duration_s) Object.assign(r, { remaining_s: b.duration_s + el_, created_at: new Date(now).toISOString(),
		expires_at: new Date(now + b.duration_s * 1000).toISOString() });
	return r;
}

function paint() {
	const s = server;
	if (!s) return;
	let rules = s.rules.concat(pend.filter((p) => p.add).map((p) => p.add));
	// A change hides what it replaces, but never a rule added by itself or by a later change.
	rules = rules.filter((r) => !pend.some((p) => p.hide && !(r._seq >= p.seq) && p.hide(r)));
	for (const p of pend) if (p.edit) rules = rules.map(p.edit);
	let scenario = s.scenario;
	for (const p of pend) if ('scen' in p) scenario = p.scen;
	state = Object.assign({}, s, { rules, scenario });
	renderPill();
	renderRules();
	renderQuick();
	renderAuto();
	renderDevices();
	renderRouter();
}

function renderStatus(s) {
	if (lastTime && s.time < lastTime) resetLog();     // router clock went back: refetch the log
	if (lastTs && s.time && lastTs > s.time) resetLog();
	lastTime = s.time;
	server = s;
	s.fetched = performance.now();
	paint();
	const w = $('warnings');
	w.replaceChildren(...(s.warnings || []).map((x) => el('li', { text: x })));
	w.hidden = !(s.warnings && s.warnings.length);
	$('ver').textContent = 'netsim ' + (s.version || '');
}

let scEl = null;
function renderScen(list) {
	const sc = state.scenario;
	if (!sc) { if (scEl) { scEl.li.remove(); scEl = null; } return 0; }
	let x = scEl;
	if (!x) {
		x = scEl = { title: el('strong'), detail: el('span', { class: 'who-t' }), step: el('span', { class: 'muted' }),
			bar: el('div', { class: 'bar' }), fill: el('div', { class: 'fill' }), left: el('span', { class: 'left' }) };
		x.bar.append(x.fill);
		x.stop = el('button', { class: 'btn ghost small danger', text: 'Stop and reset', 'aria-label': 'Stop the scenario and reset the network',
			onclick: () => run(null, $('rules-err'), () => optimistic({ scen: null, hide: () => true }, () => api('POST', '/scenarios/stop'))) });
		x.li = el('li', { class: 'rule scen' }, el('div', { class: 'r-text' }, x.title, x.detail, x.step),
			el('div', { class: 'r-time' }, x.bar, x.left), el('div', { class: 'r-act' }, x.stop));
	}
	x.s = sc;
	x.title.textContent = 'Scenario: ' + scTitle(sc.name) + (sc.label ? ' (' + sc.label + ')' : '');
	x.detail.textContent = targetWords(sc.target, devName) + ', step ' + sc.step + ' of ' + sc.steps + ': ' + (sc.note || stepWords(((scens[sc.name] || {}).steps || [])[sc.step - 1] || { action: sc.action }));
	place(list, x.li, 0);
	return 1;
}

function renderRules() {
	const list = $('rules'), seen = new Set(), off = renderScen(list);
	for (const r of state.rules) {
		seen.add(r.id);
		noteRule(r.id, r);
		let x = ruleEls.get(r.id);
		if (!x) {
			x = { title: el('strong'), who: el('span', { class: 'who-t' }), detail: el('span', { class: 'muted' }),
				phase: el('span', { class: 'phase' }), ctr: el('span', { class: 'muted small' }),
				bar: el('div', { class: 'bar' }), fill: el('div', { class: 'fill' }), left: el('span', { class: 'left' }) };
			x.bar.append(x.fill);
			x.ext = el('button', { class: 'btn ghost small', text: '+5 min', onclick: () => extend(r.id, x) });
			x.rm = el('button', { class: 'btn ghost small rm', text: 'Remove', onclick: () => removeRule(r.id) });
			x.li = el('li', { class: 'rule' },
				el('div', { class: 'r-text' }, x.title, x.who, x.detail, x.phase, x.ctr),
				el('div', { class: 'r-time' }, x.bar, x.left),
				el('div', { class: 'r-act' }, x.ext, x.rm));
		}
		x.r = r;
		const d = describeRule(r, devName, state && state.uplink);
		x.title.textContent = d.title + (r.label ? ' (' + r.label + ')' : '');
		x.ext.setAttribute('aria-label', 'Add 5 minutes to ' + d.title);
		x.rm.setAttribute('aria-label', 'Remove ' + d.title);
		x.who.textContent = d.who + (r.unresolved_devices ? ' (not on the network: ' + r.unresolved_devices.map(devName).join(', ') + ')' : '');
		x.detail.textContent = d.detail;
		x.ctr.textContent = counterText(r.counters);
		x.total = (r.expires_at && r.created_at) ? (Date.parse(r.expires_at) - Date.parse(r.created_at)) / 1000 : null;
		x.ext.hidden = !!r.hold || r.remaining_s == null;
		x.rm.disabled = !!r._seq;   // a stand-in: the router hasn't answered yet
		x.li.classList.toggle('pending', !!r._seq);
		place(list, x.li, off + seen.size - 1);
		ruleEls.set(r.id, x);
	}
	for (const [id, x] of ruleEls) if (!seen.has(id)) { x.li.remove(); ruleEls.delete(id); }
	$('rules-empty').hidden = state.rules.length > 0 || !!state.scenario;
	scRunState();
	tick();
}

function counterText(c) {
	if (!c) return '';
	let sent = 0, drop = 0, any = false;
	for (const k of ['down', 'up']) if (c[k]) { any = true; sent += c[k].sent_packets || 0; drop += c[k].dropped || 0; }
	if (any) return sent + ' packets sent, ' + drop + ' dropped';
	if (c.nft_packets != null) return c.nft_packets + ' packets matched';
	return '';
}

// Countdowns tick locally from remaining_s; the router clock is never compared with ours.
function tick() {
	if (!state) return;
	if (kindRules('power').length) renderPower();
	const el_ = (performance.now() - state.fetched) / 1000;
	if (scEl) {
		const sc = scEl.s, rem = Math.max(0, sc.remaining_s - el_), sr = Math.max(0, sc.step_remaining_s - el_);
		scEl.left.textContent = rem > 0 ? fmtDur(rem) : 'Ending…';
		scEl.fill.style.width = (sc.total_s ? Math.min(100, 100 * rem / sc.total_s) : 100) + '%';
		scEl.step.textContent = sc.step < sc.steps ? 'Next step in ' + fmtDur(sr) : 'Last step';
	}
	for (const x of ruleEls.values()) {
		const r = x.r;
		if (r.hold || r.remaining_s == null) {
			x.left.textContent = 'Until reset';
			x.fill.style.width = '100%';
			x.bar.classList.add('hold');
		} else {
			const rem = Math.max(0, r.remaining_s - el_);
			x.left.textContent = rem > 0 ? fmtDur(rem) : 'Ending…';
			x.fill.style.width = (x.total ? Math.min(100, 100 * rem / x.total) : 100) + '%';
			x.ext.disabled = !!r._seq || rem + 300 > 3600 + 299;
		}
		if (r.kind === 'power' && r.phase) {
			const pr = r.phase_remaining_s == null ? null : Math.max(0, r.phase_remaining_s - el_);
			x.phase.textContent = (POWER_PHASE[r.phase] || r.phase) + (pr != null ? ', next step in ' + Math.ceil(pr) + ' s' : '');
			x.phase.className = 'phase ' + (r.phase === 'off' ? 'down' : 'up');
		} else if (r.phase) {
			const pr = r.phase_remaining_s == null ? null : Math.max(0, r.phase_remaining_s - el_);
			x.phase.textContent = (r.phase === 'down' ? 'Down now' : 'Up now') + (pr != null ? ', ' + (r.phase === 'down' ? 'back in ' : 'next drop in ') + Math.ceil(pr) + ' s' : '');
			x.phase.className = 'phase ' + r.phase;
		} else x.phase.textContent = '';
	}
}

async function extend(id, x) {
	const el_ = (performance.now() - state.fetched) / 1000, rem = Math.max(0, x.r.remaining_s - el_);
	const d = Math.min(3600, Math.ceil(rem) + 300), add = d - rem;
	const edit = (r) => (r.id !== id ? r : Object.assign({}, r, { remaining_s: d + el_,
		expires_at: r.expires_at && new Date(Date.parse(r.expires_at) + add * 1000).toISOString() }));
	await run(null, $('rules-err'), () => optimistic({ edit }, () => api('PATCH', '/rules/' + id, { duration_s: d })));
}

async function removeRule(id) {
	await run(null, $('rules-err'), () => optimistic({ hide: (r) => r.id === id }, () => api('DELETE', '/rules/' + id)));
}

// -- devices

const forDev = (d, pred) => (r) => sameDevice(r.target && r.target.devices, d) && !(r.target && r.target.dest) && pred(r);
// What the screen shows (pending changes included), and what the router really has.
function rulesFor(d, pred) { return state ? state.rules.filter(forDev(d, pred)) : []; }
function serverRulesFor(d, pred) { return server ? server.rules.filter(forDev(d, pred)) : []; }
const isQuality = (r) => r.kind === 'conditions';
const isDrop = (r) => r.kind === 'outage' && r.mode === 'drop';
const isDrops = (r) => r.kind === 'outage' && (r.mode === 'flap' || r.mode === 'random');
const isCut = (r) => r.kind === 'block' && r.mode === 'kill_established' && r.params && r.params.repeat_every_s && (r.params.dest || '') === '0.0.0.0/0';

function presetOptions(sel, cur) {
	const opts = [el('option', { value: '', text: 'Normal speed' })];
	for (const n of Object.keys(presets)) opts.push(el('option', { value: n, text: presetTitle(n) }));
	if (cur && !presets[cur]) opts.push(el('option', { value: cur, text: cur === '__custom' ? 'Custom' : presetTitle(cur) }));
	sel.replaceChildren(...opts);
}

const CUTS = ['', '5', '15', '30', '60', '300'];

// Per-device drops: offline for a while, online for a while, repeating.
const DROPS = [
	['', 'No drops', null],
	['f5/25', '5 s offline every 30 s', { mode: 'flap', down_s: 5, up_s: 25 }],
	['f10/50', '10 s offline every minute', { mode: 'flap', down_s: 10, up_s: 50 }],
	['f30/270', '30 s offline every 5 min', { mode: 'flap', down_s: 30, up_s: 270 }],
	['r2/8/30', 'Short drops at random', { mode: 'random', min_s: 2, max_s: 8, avg_interval_s: 30 }],
	['r5/20/60', 'Longer drops at random', { mode: 'random', min_s: 5, max_s: 20, avg_interval_s: 60 }],
];
function dropsValue(r) {
	const p = r.params || {};
	return r.mode === 'flap' ? 'f' + p.down_s + '/' + p.up_s : 'r' + p.min_s + '/' + p.max_s + '/' + p.avg_interval_s;
}
function dropsLabel(r) {
	const p = r.params || {};
	return r.mode === 'flap' ? p.down_s + ' s offline, ' + p.up_s + ' s online' : 'Random drops of ' + p.min_s + ' to ' + p.max_s + ' s';
}
function cutLabel(v) { return !v ? 'Off' : v % 60 === 0 ? v / 60 + ' min' : v + ' s'; }

const DEV_SHOWN = 6;
let devAll = false;
function renderDevices() {
	const box = $('devices'), seen = new Set();
	for (const d of devices) {
		seen.add(d.mac);
		let x = rowEls.get(d.mac);
		if (!x) x = makeRow(d.mac);
		x.d = d;
		const nm = d.name || d.hostname || d.ip;
		x.title.textContent = nm;
		if (document.activeElement !== x.name) x.name.value = d.name || '';
		x.name.placeholder = d.hostname || 'Name this device';
		x.name.setAttribute('aria-label', 'Name for ' + d.ip);
		x.ren.setAttribute('aria-label', 'Rename ' + nm);
		x.ip.textContent = nm === d.ip ? '' : d.ip;
		x.mac.textContent = d.mac;
		x.conn.textContent = d.connection === 'wireless' ? 'Wi-Fi' : 'Wired';
		x.seen.textContent = d.note ? 'Not seen recently' : '';
		{
			const q = rulesFor(d, isQuality).pop();   // newest wins, as in the engine
			const qv = q ? (q.preset || '__custom') : '';
			if (document.activeElement !== x.q || x.q.value !== qv) { presetOptions(x.q, qv); x.q.value = qv; }
			const blocked = rulesFor(d, isDrop).length > 0;
			x.sw.setAttribute('aria-checked', String(!blocked));
			x.swText.textContent = blocked ? 'Blocked' : 'Online';
			const dr = rulesFor(d, isDrops).pop();
			const dv = dr ? dropsValue(dr) : '';
			if (document.activeElement !== x.drops || x.drops.value !== dv) {
				const opts = DROPS.map(([v, t]) => el('option', { value: v, text: t }));
				if (dv && !DROPS.some(([v]) => v === dv)) opts.push(el('option', { value: dv, text: dropsLabel(dr) }));
				x.drops.replaceChildren(...opts);
				x.drops.value = dv;
			}
			const c = rulesFor(d, isCut).pop();
			const cv = c ? String(c.params.repeat_every_s) : '';
			if (cv && !x.cutBtns.has(cv)) addCut(x, cv);
			for (const [v, b] of x.cutBtns) b.setAttribute('aria-pressed', String(v === cv));
			// Plain-words state, and the row's signal colour: green normal, amber impaired, red blocked.
			const parts = [];
			if (blocked) parts.push('Internet blocked');
			if (q) parts.push(qv === '__custom' ? 'Custom conditions' : presetTitle(qv));
			if (dr) parts.push(dr.mode === 'flap' ? 'offline ' + dr.params.down_s + ' s every ' + (dr.params.down_s + dr.params.up_s) + ' s' : 'drops at random');
			if (c) parts.push('connections cut every ' + cv + ' s');
			const other = (d.rules || []).length - (q ? 1 : 0) - (blocked ? 1 : 0) - (dr ? 1 : 0) - (c ? 1 : 0);
			if (other > 0) parts.push(other + (other > 1 ? ' other rules' : ' other rule'));
			x.state.textContent = parts.length ? parts.join(', ').replace(/^./, (ch) => ch.toUpperCase()) : 'Normal internet';
			x.row.dataset.s = blocked ? 'blocked' : parts.length ? 'live' : 'clean';
		}
		x.q.setAttribute('aria-label', 'Connection quality for ' + nm);
		x.sw.setAttribute('aria-label', 'Internet for ' + nm);
		x.drops.setAttribute('aria-label', 'Drops for ' + nm);
		x.optBtn.setAttribute('aria-label', (x.more.hidden ? 'More options for ' : 'Close options for ') + nm);
		x.cutGrp.setAttribute('aria-label', 'Cut open connections for ' + nm);
		place(box, x.row, seen.size - 1);
		rowEls.set(d.mac, x);
	}
	for (const [m, x] of rowEls) if (!seen.has(m)) { x.row.remove(); rowEls.delete(m); }
	// More than DEV_SHOWN devices: the rest wait behind "Show N more", so a busy router doesn't make the page long.
	let i = 0;
	for (const d of devices) { const x = rowEls.get(d.mac); if (x) x.row.hidden = !devAll && i++ >= DEV_SHOWN; }
	let more = $('dev-more');
	if (!more) {
		more = el('button', { type: 'button', class: 'btn ghost small', id: 'dev-more' });
		more.addEventListener('click', () => { devAll = !devAll; renderDevices(); });
		box.after(more);
	}
	more.hidden = devices.length <= DEV_SHOWN;
	more.textContent = devAll ? 'Show fewer' : 'Show ' + (devices.length - DEV_SHOWN) + ' more';
	for (const m of lkOpen) { const x = rowEls.get(m); if (x) renderSites(x); }
	$('dev-empty').hidden = devices.length > 0;
	renderWhoDevs();
}

function addCut(x, v) {
	const b = el('button', { type: 'button', class: 'cut-b', 'aria-pressed': 'false', text: cutLabel(v) });
	b.addEventListener('click', () => { if (b.getAttribute('aria-pressed') !== 'true') setCut(x, v); });
	x.cutBtns.set(v, b);
	x.cutGrp.insertBefore(b, x.other && x.other.parentNode === x.cutGrp ? x.other : null);
}

// "Other…": any interval from 5 to 3600 s.
function otherCut(x) {
	const box = el('span', { class: 'cut-o' });
	const inp = el('input', { type: 'number', min: '5', max: '3600', step: '1', placeholder: 's', 'aria-label': 'Cut every this many seconds' });
	const go = el('button', { type: 'button', class: 'cut-b', text: 'Set' });
	box.append(inp, go);
	const b = el('button', { type: 'button', class: 'cut-b', text: 'Other…' });
	b.addEventListener('click', () => { b.replaceWith(box); inp.focus(); });
	const done = () => { box.replaceWith(b); inp.value = ''; };
	const submit = () => {
		const n = Math.round(+inp.value);
		if (!(n >= 5 && n <= 3600)) { x.err.textContent = 'Pick 5 to 3600 seconds.'; return; }
		x.err.textContent = '';
		done();
		setCut(x, String(n));
	};
	go.addEventListener('click', submit);
	inp.addEventListener('keydown', (e) => { if (e.key === 'Enter') submit(); if (e.key === 'Escape') done(); });
	return b;
}

function editName(x, on) {
	x.name.hidden = !on;
	x.title.hidden = x.ren.hidden = on;
	if (on) { x.name.focus(); x.name.select(); }
}

function makeRow(mac) {
	const x = { mac, cutBtns: new Map() };
	x.title = el('span', { class: 'dtitle' });
	x.ren = el('button', { type: 'button', class: 'linkish small', text: 'Rename' });
	x.name = el('input', { type: 'text', maxlength: '32', class: 'dname', 'data-f': 'name', spellcheck: 'false', hidden: '' });
	x.ip = el('span', { class: 'd-ip' });
	x.mac = el('span', { class: 'd-mac' });
	x.conn = el('span', { class: 'tag' });
	x.seen = el('span', { class: 'muted small' });
	x.state = el('span', { class: 'd-state' });
	x.q = el('select', { 'data-f': 'preset' });
	x.drops = el('select', { 'data-f': 'mode' });
	x.swText = el('span');
	x.sw = el('button', { role: 'switch', class: 'switch' }, el('span', { class: 'knob' }), x.swText);
	x.cutGrp = el('div', { class: 'cuts', role: 'group', 'data-f': 'repeat_every_s' });
	x.other = otherCut(x);
	x.cutGrp.append(x.other);
	for (const v of CUTS) addCut(x, v);
	x.err = el('p', { class: 'err', role: 'alert' });
	x.sitesBtn = el('button', { type: 'button', class: 'linkish small sites-btn', 'aria-expanded': 'false', text: 'What it’s talking to' });
	x.sites = el('div', { class: 'sites', hidden: '' });
	x.sitesBtn.addEventListener('click', () => toggleSites(x));
	// One line: name, IP and state | quality | drops | internet | Options. The rest opens under Options.
	x.optBtn = el('button', { type: 'button', class: 'btn ghost small d-opt', 'aria-expanded': 'false', text: 'Options' });
	x.more = el('div', { class: 'd-more', hidden: '' },
		el('div', { class: 'd-meta' }, x.ren, x.name, x.mac, x.conn, x.seen),
		el('div', { class: 'd-c' }, el('span', { class: 'd-l', text: 'Cut open connections' }), x.cutGrp),
		el('div', { class: 'd-sites' }, x.sitesBtn, x.sites));
	x.row = el('div', { class: 'dev' },
		el('div', { class: 'd-main' },
			el('div', { class: 'd-id' },
				el('div', { class: 'd-name' }, x.title),
				el('div', { class: 'd-sub' }, x.ip, x.state)),
			x.q, x.drops, x.sw, x.optBtn),
		x.more, x.err);
	x.optBtn.addEventListener('click', () => {
		const open = x.more.hidden;
		x.more.hidden = !open;
		x.optBtn.setAttribute('aria-expanded', String(open));
		x.optBtn.textContent = open ? 'Close' : 'Options';
	});
	x.ren.addEventListener('click', () => editName(x, true));
	x.name.addEventListener('change', () => nameDevice(x));
	x.name.addEventListener('blur', () => editName(x, false));
	x.name.addEventListener('keydown', (e) => {
		if (e.key === 'Enter') x.name.blur();
		if (e.key === 'Escape') { x.name.value = x.d.name || ''; x.name.blur(); }
	});
	x.q.addEventListener('change', () => setQuality(x));
	x.sw.addEventListener('click', () => toggleNet(x));
	x.drops.addEventListener('change', () => setDrops(x));
	x.chain = Promise.resolve();
	return x;
}

// A row change shows at once; its requests run in click order, each one reading what the router has by then.
function rowAction(x, p, fn) {
	clearErrs(x.row);
	x.err.textContent = '';
	pendStart(p);
	x.chain = x.chain.then(() => run(null, x.err, fn, x.row)).finally(() => pendEnd(p));
}

// Create the new rule first, then remove the old ones: no gap, and a refusal changes nothing.
async function replaceRule(old, create) {
	let j = null;
	if (create) j = await create();
	try { for (const r of old) await api('DELETE', '/rules/' + r.id); }
	catch (e) { throw new ApiError({ message: (create ? 'The new setting is on, but the old rule could not be removed: ' : '') + e.message }); }
	return j;
}

function setQuality(x) {
	const v = x.q.value, d = x.d, mac = d.mac;
	if (v === '__custom') return;
	const b = v ? Object.assign({ preset: v, target: { devices: [mac] } }, durBody()) : null;
	rowAction(x, { add: b && fakeRule('conditions', b), hide: forDev(d, isQuality) },
		() => replaceRule(serverRulesFor(d, isQuality), b && (() => api('POST', '/conditions', b))));
}

function toggleNet(x) {
	const d = x.d, block = rulesFor(d, isDrop).length === 0;
	const b = Object.assign({ mode: 'drop', target: { devices: [d.mac] } }, durBody());
	rowAction(x, block ? { add: fakeRule('outage', b) } : { hide: forDev(d, isDrop) }, () => {
		const old = serverRulesFor(d, isDrop);
		if (!block) return replaceRule(old, null);
		return old.length ? null : api('POST', '/outage', b);
	});
}

function setDrops(x) {
	const d = x.d, row = DROPS.find(([v]) => v === x.drops.value);
	if (!row) return;   // the "custom" entry shows a rule made elsewhere; picking it changes nothing
	const b = row[2] ? Object.assign({}, row[2], { target: { devices: [d.mac] } }, durBody()) : null;
	rowAction(x, { add: b && fakeRule('outage', b), hide: forDev(d, isDrops) },
		() => replaceRule(serverRulesFor(d, isDrops), b && (() => api('POST', '/outage', b))));
}

// -- what a device is talking to (GET /lookups) and blocking one of those names

let lookups = null, lkOpen = new Set(), lkForm = null;

async function loadLookups() {
	lookups = await api('GET', '/lookups');
	for (const mac of lkOpen) { const x = rowEls.get(mac); if (x) renderSites(x); }
}

function toggleSites(x) {
	const open = x.sites.hidden;
	x.sites.hidden = !open;
	x.sitesBtn.setAttribute('aria-expanded', String(open));
	if (open) { lkOpen.add(x.d.mac); renderSites(x); loadLookups().catch((e) => { x.sites.textContent = e.message; }); }
	else lkOpen.delete(x.d.mac);
}

function agoWords(iso) {
	const s = Math.max(0, (Date.now() - Date.parse(iso)) / 1000);
	return s < 60 ? 'just now' : s < 3600 ? Math.round(s / 60) + ' min ago' : Math.round(s / 3600) + ' h ago';
}

// Block rules on this name that reach this device (aimed at it, or at everyone).
const blocksOn = (name, mac) => (state ? state.rules : []).filter((r) => r.kind === 'block' && r.mode !== 'kill_established' &&
	((r.dest && r.dest.dest) || (r.params || {}).dest) === name && (!r.target || !r.target.devices || r.target.devices.some((d) => d === mac)));

function renderSites(x) {
	if (x.sites.hidden) return;
	if (lkForm && lkForm.x === x && x.sites.contains(lkForm.box)) return;   // don't rebuild under an open form
	const dev = lookups && lookups.devices.find((d) => d.mac === x.d.mac);
	const kids = [];
	if (!lookups) kids.push(el('p', { class: 'muted small', text: 'Loading…' }));
	else if (!lookups.enabled) kids.push(el('p', { class: 'muted small', text: lookups.note }));
	else if (!dev || !dev.lookups.length) kids.push(el('p', { class: 'muted small', text: 'Nothing yet. Names appear here a few seconds after the device looks them up. Devices that use their own secure DNS do not show.' }));
	else {
		const sortSeg = seg('lks' + (++lkSeq), [['data', 'Most data first'], ['new', 'Newest first']], lkSort, 'Sort');
		sortSeg.addEventListener('change', (e) => { lkSort = e.target.value; renderSites(x); });
		kids.push(el('p', { class: 'muted small', text: 'Names this device looked up. Block one to see what the app does when that service is down.' }), sortSeg);
		const ul = el('ul', { class: 'site-list' });
		const list = lkSort === 'data' ? dev.lookups.slice().sort((a, b) => (b.bytes || 0) - (a.bytes || 0)) : dev.lookups;
		for (const l of list) {
			const on = blocksOn(l.name, x.d.mac);
			const li = el('li', { class: 'site' + (on.length ? ' blocked' : '') },
				el('span', { class: 'site-n', text: l.name }),
				el('span', { class: 'muted small', text: agoWords(l.last_seen) + (l.bytes ? ' · ' + sizeWords(l.bytes) : '') }));
			if (on.length) {
				const b = el('button', { type: 'button', class: 'btn small', text: 'Unblock' });
				b.addEventListener('click', () => unblockSite(x, on));
				li.append(el('span', { class: 'site-tag', text: on[0]._seq ? 'Blocking…' : 'Blocked' }), b);
			} else {
				const b = el('button', { type: 'button', class: 'btn small', text: 'Block…' });
				b.addEventListener('click', () => openBlockForm(x, l.name, li));
				li.append(b);
			}
			ul.append(li);
		}
		kids.push(ul);
	}
	kids.push(el('p', { class: 'err', role: 'alert' }));
	x.sites.replaceChildren(...kids);
}

let lkSeq = 0, lkSort = 'data';
function sizeWords(b) { return b < 1e3 ? b + ' B' : b < 1e6 ? Math.round(b / 1e3) + ' KB' : b < 1e9 ? num(b / 1e6) + ' MB' : num(b / 1e9) + ' GB'; }
function seg(name, opts, cur, label) {
	return el('div', { class: 'seg small-seg', role: 'radiogroup', 'aria-label': label },
		...opts.map(([v, t]) => el('label', {}, el('input', Object.assign({ type: 'radio', name, value: v }, v === cur ? { checked: '' } : {})), el('span', { text: t }))));
}

// Block form: how (always, or blocked a few seconds every so often), for how long, and a tick for all devices.
// Whether the app sees a time-out or an instant failure is picked at random (the user's choice: keep it simple).
const BLOCK_HOW = { keep: null, b10: [10, 50], b30: [30, 90] };
function openBlockForm(x, name, li) {
	if (lkForm) lkForm.box.remove();
	const n = ++lkSeq, rv = (k) => { const i = lkForm.box.querySelector('input[name="' + k + n + '"]:checked'); return i && i.value; };
	const durs = [['60', '1 min'], ['300', '5 min'], ['900', '15 min'], ['hold', 'Until I unblock it']];
	const dur0 = durs.some((o) => o[0] === radio('dur')) ? radio('dur') : '300';
	const all = el('input', { type: 'checkbox' });
	const go = el('button', { type: 'button', class: 'btn small block-go', text: 'Block', 'aria-label': 'Block ' + name });
	const cancel = el('button', { type: 'button', class: 'btn ghost small', text: 'Cancel' });
	const box = el('div', { class: 'site-form' },
		seg('how' + n, [['keep', 'Keep blocked'], ['b10', 'Blocked 10 s every minute'], ['b30', 'Blocked 30 s every 2 min']], 'keep', 'How to block'),
		seg('dur' + n, durs, dur0, 'For how long'),
		el('label', { class: 'chk' }, all, ' Block it for every device, not just this one'),
		el('div', { class: 'actions' }, go, cancel));
	lkForm = { x, box };
	const close = () => { box.remove(); lkForm = null; renderSites(x); };
	cancel.addEventListener('click', close);
	go.addEventListener('click', async () => {
		const b = { dest: name, mode: Math.random() < 0.5 ? 'blackhole' : 'refuse' };
		if (!all.checked) b.target = { devices: [x.d.mac] };
		const d = rv('dur');
		if (d === 'hold') b.hold = true; else b.duration_s = +d;
		const oo = BLOCK_HOW[rv('how')];
		if (oo) Object.assign(b, { down_s: oo[0], up_s: oo[1] });
		box.remove(); lkForm = null;
		const out = x.sites.querySelector(':scope > .err');
		await run(null, out, () => optimistic({ add: fakeRule('block', b) }, () => api('POST', '/block', b)), x.sites);
		renderSites(x);
	});
	li.after(box);
	box.querySelector('input').focus();
}

async function unblockSite(x, list) {
	const ids = new Set(list.map((r) => r.id));
	const out = x.sites.querySelector(':scope > .err');
	await run(null, out, () => optimistic({ hide: (r) => ids.has(r.id) }, async () => {
		let j = null;
		for (const r of list) if (!r._seq) j = await api('DELETE', '/rules/' + r.id);
		return j;
	}), x.sites);
	renderSites(x);
}

function setCut(x, v) {
	const d = x.d;
	const b = v ? Object.assign({ mode: 'kill_established', dest: '0.0.0.0/0', repeat_every_s: +v, target: { devices: [d.mac] } }, durBody()) : null;
	rowAction(x, { add: b && fakeRule('block', b), hide: forDev(d, isCut) },
		() => replaceRule(serverRulesFor(d, isCut), b && (() => api('POST', '/block', b))));
}

async function nameDevice(x) {
	const v = x.name.value.trim();
	if (v === (x.d.name || '')) return;
	const d = x.d, old = d.name;
	if (v && !/^[^"'\\\x00-\x1f\x7f]{1,32}$/.test(v)) return run(null, x.err, () => { throw localErr('name', 'Names are 1 to 32 characters, without quotes or backslashes.'); }, x.row);
	d.name = v || undefined;   // show the new name at once
	renderDevices(); renderLog();
	const j = await run(null, x.err, () => (v ? api('PUT', '/devices/' + d.mac, { name: v }) : api('DELETE', '/devices/' + d.mac)), x.row);
	if (!j) { d.name = old; renderDevices(); return; }
	loadDevices().catch(() => {});
}

async function loadDevices() {
	const j = await api('GET', '/devices');
	devices = j.devices || [];
	if (state) { renderDevices(); renderRules(); } else renderWhoDevs();
}

function renderWhoDevs() {
	const box = $('who-devs');
	const checked = new Set(qsa('input:checked', box).map((c) => c.value));
	box.replaceChildren(...devices.map((d) => el('label', { class: 'chk' },
		el('input', { type: 'checkbox', value: d.mac, checked: checked.has(d.mac) }),
		el('span', { text: (d.name || d.hostname || 'Unnamed') + ' ' }),
		el('span', { class: 'muted small', text: d.ip + ', ' + (d.connection || '') }))));
	if (!devices.length) box.append(el('p', { class: 'muted small', text: 'No devices seen yet.' }));
	dhDevs();
	const sel = $('sd-who'), cur = sel.value;
	if (document.activeElement !== sel) {
		sel.replaceChildren(el('option', { value: '', text: 'All devices' }),
			...devices.map((d) => el('option', { value: d.mac, text: (d.name || d.hostname || 'Unnamed') + ' (' + d.ip + ')' })));
		sel.value = devices.some((d) => d.mac === cur) ? cur : '';
	}
}

// -- network quality

// The values below are the source of truth; the controls show them. A preset's own numbers stay exact until edited.
const dq = { lat: 0, jit: 0, loss: 0 };
const advSel = () => qsa('#adv-more input, #adv-more select');

function setNum(i, v) { if (document.activeElement !== i) i.value = v; }

function bwShow(k) {
	const u = bestUnit(qVal[k]);
	setNum($('n-' + k), qVal[k] ? num(qVal[k] / u) : '');
	if (qVal[k]) $('u-' + k).value = String(u);
}

function qOutputs() {
	const m = radio('dmode'), d = delayShown(dq.lat, dq.jit);
	$('d-const').hidden = m !== 'const'; $('d-uni').hidden = m !== 'uniform'; $('d-norm').hidden = m !== 'normal';
	setNum($('n-lat'), num(dq.lat)); setNum($('d-min'), d.min); setNum($('d-max'), d.max); setNum($('d-avg'), d.avg); setNum($('d-sd'), d.sd);
	$('s-lat').value = dq.lat;
	$('d-desc').textContent = delayWords(m, dq.lat, dq.jit);
	setNum($('n-loss'), dq.loss); $('s-loss').value = dq.loss;
	const n = [], ber = +$('ber').value, pc = berPct(ber);
	if (dq.loss > 0 && dq.loss < 0.01) n.push('The router rounds each direction to 0.001 %, so loss below 0.001 % becomes none.');
	for (const k of ['down', 'up']) {
		$('s-' + k).value = kbitToPos(qVal[k]);
		if (qVal[k] > 0 && qVal[k] < 8) n.push('Caps below 8 kbit/s are raised to 8.');
	}
	$('q-note').textContent = [...new Set(n)].join(' ');
	$('adv-note').textContent = !ber ? '' : pc < 0.0001 ? 'This is below the router\'s smallest step (0.0001 % of packets), so it has no effect.'
		: 'About ' + +pc.toPrecision(2) + ' % of full-size packets arrive damaged and are dropped; apps see it as loss.';
}

function qValues() {
	const m = radio('dmode');
	const v = { latency_ms: num(dq.lat), jitter_ms: m === 'const' ? 0 : num(dq.jit), loss_pct: dq.loss,
		loss_mode: radio('lmode'), down_kbit: cap(qVal.down), up_kbit: cap(qVal.up) };
	if (m === 'normal' && v.jitter_ms) v.delay_dist = 'normal';
	if (m === 'uniform' && +$('d-max').value < +$('d-min').value) throw localErr('latency_ms', 'The slowest round trip must be at least the fastest.');
	for (const i of advSel()) if (i.value.trim() !== '') {
		if (i.tagName === 'SELECT') { v[i.dataset.f] = i.dataset.f === 'ber' ? +i.value : i.value; continue; }
		if (isNaN(+i.value)) throw localErr(i.dataset.f, 'Enter a number.');
		v[i.dataset.f] = +i.value;
	}
	return v;
}

// Never round a real cap down to 0 (no cap); the router raises it to 8 kbit/s anyway.
const cap = (k) => (k > 0 ? Math.max(0.001, Math.round(k * 1000) / 1000) : 0);

function hasAdvanced() { return advSel().some((i) => i.value.trim() !== ''); }

function fillPreset(name) {
	const p = presets[name];
	if (!p) return;
	selPreset = name; qDirty = false;
	dq.lat = p.latency_ms || 0; dq.jit = p.jitter_ms || 0; dq.loss = p.loss_pct || 0;
	const mode = !dq.jit ? 'const' : p.delay_dist === 'normal' ? 'normal' : 'uniform';
	document.querySelector('input[name="dmode"][value="' + mode + '"]').checked = true;
	document.querySelector('input[name="lmode"][value="' + (p.loss_mode === 'burst' ? 'burst' : 'random') + '"]').checked = true;
	qVal.down = p.down_kbit || 0; qVal.up = p.up_kbit || 0;
	for (const i of advSel()) {
		const f = i.dataset.f, x = p[f];
		if (f === 'ber') i.value = x ? '1e-' + Math.round(-Math.log10(x)) : '';
		else if (f === 'delay_dist') i.value = x === 'pareto' || x === 'paretonormal' ? x : '';
		else i.value = x != null ? x : '';
	}
	bwShow('down'); bwShow('up');
	qOutputs();
	renderPresets();
}

function qTouched() { qDirty = true; selPreset = null; renderPresets(); }

function renderPresets() {
	const box = $('presets');
	const focused = document.activeElement && document.activeElement.dataset ? document.activeElement.dataset.p : null;
	box.replaceChildren(...Object.keys(presets).map((n) => el('button', { class: 'chip' + (presets[n].builtin ? '' : ' custom'),
		'data-p': n, 'aria-pressed': String(n === selPreset), text: presetTitle(n), title: presets[n].description || null,
		onclick: () => { msg($('q-msg'), '', 'ok'); fillPreset(n); } })));
	if (focused) { const b = box.querySelector('[data-p="' + CSS.escape(focused) + '"]'); if (b) b.focus(); }
	const p = selPreset && presets[selPreset];
	$('preset-desc').textContent = p ? (p.description || '') : (qDirty ? 'Custom values.' : '');
	$('q-del').hidden = !(p && !p.builtin);
	$('q-del').textContent = 'Delete preset';
	delete $('q-del').dataset.armed;
}

async function loadPresets() {
	const j = await api('GET', '/presets'), js = JSON.stringify(j.presets);
	if (js === loadPresets.js) return;
	loadPresets.js = js;
	presets = j.presets || {};
	renderPresets();
	if (state) renderDevices();
}

async function applyQuality() {
	msg($('q-msg'), '');
	const j = await run(null, $('q-err'), () => {
		const tgt = whoTarget();
		let b;
		if (selPreset && !qDirty && !hasAdvanced()) b = { preset: selPreset };
		else b = qValues();
		if (tgt) b.target = tgt;
		Object.assign(b, durBody());
		msg($('q-msg'), 'Applied.', 'ok');
		return optimistic({ add: fakeRule('conditions', b) }, () => api('POST', '/conditions', b));
	}, $('quality'));
	if (!j) msg($('q-msg'), '');
}

async function savePreset() {
	const before = { presets, selPreset, qDirty };
	const j = await run(null, $('q-err'), () => {
		const n = $('q-name').value.trim().toLowerCase();
		if (!PRESET_NAME_RE.test(n)) throw localErr('name', 'Use 1 to 32 lower-case letters, digits, - or _.');
		const v = qValues();
		// Show it saved and selected at once.
		presets = Object.assign({}, presets, { [n]: v });
		selPreset = n; qDirty = false; renderPresets();
		if (state) renderDevices();
		$('save-row').hidden = true;
		msg($('q-msg'), 'Saved as ' + presetTitle(n) + '.', 'ok');
		return api('PUT', '/presets/' + n, v);
	}, $('quality'));
	if (!j && presets !== before.presets) {
		({ presets, selPreset, qDirty } = before);
		renderPresets(); $('save-row').hidden = false; msg($('q-msg'), '');
	}
	loadPresets.js = null;
	loadPresets().catch(() => {});
}

async function deletePreset() {
	const b = $('q-del');
	if (!b.dataset.armed) { b.dataset.armed = '1'; b.textContent = 'Tap again to delete'; return; }
	const n = selPreset, before = presets;
	presets = Object.assign({}, presets); delete presets[n];
	selPreset = null; qDirty = true; renderPresets();
	msg($('q-msg'), 'Deleted ' + presetTitle(n) + '.', 'ok');
	const j = await run(null, $('q-err'), () => api('DELETE', '/presets/' + n), $('quality'));
	if (!j) { presets = before; selPreset = n; qDirty = false; renderPresets(); msg($('q-msg'), ''); }
	loadPresets.js = null;
	loadPresets().catch(() => {});
}

// -- scheduled drops

// One-tap patterns: fill the fields (the user still presses Start drops). [label, mode, drop s, every s]
const SD_PRESETS = [['Blips: 2 s every 20 s', 'flap', 2, 20], ['5 s every minute', 'flap', 5, 60],
	['30 s every 2 min', 'flap', 30, 120], ['Random, about 10 s a minute', 'random', 10, 60]];
function sdPresets() {
	const { X, Y, mode } = sdRead();
	$('sd-pre').replaceChildren(...SD_PRESETS.map(([t, m, y, x]) => el('button', { type: 'button', class: 'chip', text: t,
		'aria-pressed': String(m === mode && y === Y && x === X),
		onclick: () => { $('sd-y').value = y; $('sd-x').value = x; qsa('input[name="sdmode"]').forEach((r) => { r.checked = r.value === m; }); sdDraw(); } })));
}

function sdRead() {
	const X = Math.floor(+$('sd-x').value), Y = Math.floor(+$('sd-y').value);
	const mode = radio('sdmode');
	return { X, Y, mode };
}

function sdDraw() {
	const { X, Y, mode } = sdRead();
	const tl = $('sd-tl'), ok = X > Y && Y >= 1;
	tl.replaceChildren(...(ok ? timeline(mode, X, Y, 120, X * 1000 + Y) : []).map((s) =>
		el('span', { class: 'down', style: 'left:' + (s.start / 1.2) + '%;width:' + Math.max(0.4, (s.end - s.start) / 1.2) + '%' })));
	let t;
	if (!ok) t = 'Drop length must be at least 1 s and shorter than the period.';
	else if (mode === 'flap') t = 'Offline for ' + Y + ' s, then online for ' + (X - Y) + ' s, repeating. Starts with a drop.';
	else { const p = randomParams(X, Y); t = 'Drops of ' + p.min_s + ' to ' + p.max_s + ' s at random times, about one every ' + X + ' s. The strip shows one example.'; }
	$('sd-desc').textContent = t;
	sdPresets();
}

async function startDrops() {
	await run(null, $('sd-err'), () => {
		const { X, Y, mode } = sdRead();
		if (!(Y >= 1)) throw localErr('down_s', 'Drop length must be at least 1 s.');
		if (!(X > Y)) throw localErr('up_s', 'The period must be longer than the drop.');
		if (X > 3600) throw localErr('up_s', 'The period can be at most 3600 s.');
		if (mode === 'random' && Y > 300) throw localErr('down_s', 'Random drops can be at most 300 s on average.');
		const b = mode === 'flap' ? { mode: 'flap', down_s: Y, up_s: X - Y } : randomParams(X, Y);
		const who = $('sd-who').value;
		if (who) b.target = { devices: [who] };
		Object.assign(b, durBody());
		return optimistic({ add: fakeRule('outage', b) }, () => api('POST', '/outage', b));
	}, $('sched'));
}

// -- quick start: one tap, every device, a mix of slow and drops

const QS_PREFIX = 'Quick start: ';
const QUICK = [
	{ id: 'slow', name: 'A bit slow', desc: 'Like an OK 4G signal. A little delay.', rules: [['conditions', { preset: 'good_4g' }]] },
	{ id: 'weak', name: 'Weak signal', desc: 'Slow pages, some lost data.', rules: [['conditions', { preset: 'poor_4g' }]] },
	{ id: 'patchy', name: 'Patchy', desc: '3G speeds, and a few seconds offline about once a minute.',
		rules: [['conditions', { preset: '3g' }], ['outage', { mode: 'random', min_s: 2, max_s: 6, avg_interval_s: 60 }]] },
	{ id: 'bad', name: 'Really bad', desc: 'Very slow, and drops out about every 30 s.',
		rules: [['conditions', { preset: '2g_edge' }], ['outage', { mode: 'random', min_s: 3, max_s: 10, avg_interval_s: 30 }]] },
	{ id: 'barely', name: 'Barely working', desc: 'Almost nothing gets through, and long drops.',
		rules: [['conditions', { preset: 'brownout' }], ['outage', { mode: 'random', min_s: 5, max_s: 20, avg_interval_s: 40 }]] },
];
const isQuick = (r) => typeof r.label === 'string' && r.label.startsWith(QS_PREFIX) && !r.target;
const KIND_PATH = { conditions: '/conditions', outage: '/outage' };

function renderQuick() {
	const box = $('qs-levels');
	if (!box.childElementCount) for (const lv of QUICK) {
		const b = el('button', { type: 'button', class: 'qs-b', 'aria-pressed': 'false', 'data-lv': lv.id },
			el('span', { class: 'qs-n', text: lv.name }), el('span', { class: 'qs-d', text: lv.desc }));
		b.addEventListener('click', () => quickStart(lv));
		box.append(b);
	}
	const on = state ? state.rules.filter(isQuick) : [];
	const cur = on.length ? on[0].label.slice(QS_PREFIX.length) : null;
	for (const b of box.children) {
		const lv = QUICK.find((l) => l.id === b.dataset.lv);
		b.setAttribute('aria-pressed', String(lv.name === cur));
	}
	$('qs-stop').hidden = !on.length;
}

// New level first, then remove the old one's rules: no gap where the internet is suddenly normal.
async function quickStart(lv) {
	const d = durBody();
	const bodies = lv.rules.map(([k, b]) => [k, Object.assign({}, b, d, { label: QS_PREFIX + lv.name })]);
	const ps = [pendStart({ hide: isQuick })].concat(bodies.map(([k, b]) => pendStart({ add: fakeRule(k, b) })));
	try {
		await run(null, $('qs-err'), async () => {
			const old = server.rules.filter(isQuick);
			let j = null;
			for (const [k, b] of bodies) j = await api('POST', KIND_PATH[k], b);
			for (const r of old) await api('DELETE', '/rules/' + r.id);
			return j;
		}, $('quick'));
	} finally { ps.forEach(pendEnd); }
}

// Automatic tests: built-in scenarios (router/files/scenarios.json) that mix everything over time.
const AUTO = [
	['auto_cafe', 'Busy café Wi-Fi', 'Crowded Wi-Fi, a weak signal, everyone kicked off once, short drops.'],
	['auto_commute', 'On the move', '4G fades to 2G, a tunnel with no signal, a new IP address, then back.'],
	['auto_power', 'Power cut', 'The router goes off and boots, DNS is slow, devices get new IPs.'],
	['auto_dns', 'DNS trouble', 'Slow lookups, then some names fail, then none answer.'],
	['auto_chaos', 'Everything goes wrong', 'All of the above, with three power cuts along the way.'],
];

const AUTO_UP = [
	['auto_failover', 'Cable drops, 4G takes over', 'On the cable, then a gap and 4G for two minutes, then back.'],
	['auto_flipflop', 'Back and forth', 'Flips between the cable and 4G every half a minute.'],
	['auto_weak_backup', 'Weak backup', 'The cable goes and the 4G backup is poor, fades to 3G and drops out.'],
];
// Sets of one-tap scenario cards: Automatic tests (Quick start) and Switch automatically (Internet connection).
const AUTO_SETS = [[AUTO, 'at', 'quick'], [AUTO_UP, 'us', 'uplink']];

function renderAuto() {
	const sc = state && state.scenario, cur = sc && sc.name;
	for (const [list, p, card] of AUTO_SETS) {
		const box = $(p + '-list');
		if (!box) continue;
		if (!box.childElementCount) for (const [id, name, desc] of list) {
			const t = el('span', { class: 'qs-t muted small' });
			const b = el('button', { type: 'button', class: 'qs-b', 'aria-pressed': 'false', 'data-sc': id },
				el('span', { class: 'qs-n', text: name }), el('span', { class: 'qs-d', text: desc }), t);
			b.addEventListener('click', () => autoStart(id, b, p, card));
			box.append(b);
		}
		for (const b of box.children) {
			const id = b.dataset.sc, def = scens[id];
			b.querySelector('.qs-t').textContent = def ? durWords(def.total_s) : '';
			b.setAttribute('aria-pressed', String(cur === id));
			b.disabled = !!cur && cur !== id;
		}
		const mine = cur && list.some(([id]) => id === cur);
		$(p + '-stop').hidden = $(p + '-state').hidden = !mine;
		if (mine) $(p + '-state').textContent = 'Running, step ' + sc.step + ' of ' + sc.steps + (sc.note ? ': ' + sc.note : '') + '. Stop resets the network.';
	}
}

async function autoStart(id, btn, p, card) {
	if (state && state.scenario) return;
	const def = scens[id], st = (def && def.steps[0]) || {};
	const scen = { name: id, target: null, step: 1, steps: def ? def.steps.length : 1, total_s: def && def.total_s,
		remaining_s: def && def.total_s, step_remaining_s: st.hold_s, note: st.note, action: st.action };
	await run(btn, $(p + '-err'), () => optimistic({ scen }, () => api('POST', '/scenarios/' + id + '/run', {})), $(card));
}

async function autoStop(p, card) {
	await run(null, $(p + '-err'), () => optimistic({ scen: null, hide: () => true }, () => api('POST', '/scenarios/stop')), $(card));
}

async function quickStop() {
	await run(null, $('qs-err'), () => optimistic({ hide: isQuick }, async () => {
		let j = null;
		for (const r of server.rules.filter(isQuick)) j = await api('DELETE', '/rules/' + r.id);
		return j;
	}), $('quick'));
}

// -- outages and blocks

async function outage(btn, mode, extra) {
	await run(null, $('o-err'), () => {
		const b = Object.assign({ mode }, durBody(), extra);   // an extra duration_s (Offline 30 s) wins over For how long
		if (b.duration_s) delete b.hold;
		const t = whoTarget();
		if (t) b.target = t;
		return optimistic({ add: fakeRule('outage', b) }, () => api('POST', '/outage', b));
	}, $('outages'));
}

function blockNote() {
	const w = radio('who');
	for (const n of qsa('.who-note')) n.textContent = w === 'dest' ? 'Who is a destination, so this applies to all devices.'
		: w === 'pick' ? 'Applies to the devices picked in Who.' : 'Applies to all devices (see Who).';
}

// Who, for endpoints that take devices only.
function whoDevs() { return radio('who') === 'pick' ? whoTarget() : null; }

async function block() {
	await run(null, $('b-err'), () => {
		const dest = $('b-dest').value.trim();
		if (!dest) throw localErr('dest', 'Enter a destination. Use 0.0.0.0/0 for everything.');
		const b = { dest, proto: $('b-proto').value, mode: $('b-mode').value };
		const port = $('b-port').value.trim();
		if (port) {
			if (!/^\d+$/.test(port) || +port < 1 || +port > 65535) throw localErr('port', 'Port must be a whole number from 1 to 65535.');
			b.port = +port;
		}
		if (radio('who') === 'pick') b.target = whoTarget();
		Object.assign(b, durBody());
		return optimistic({ add: fakeRule('block', b) }, () => api('POST', '/block', b));
	}, $('outages'));
}

// -- DNS faults

const DNS_DESC = {
	timeout: 'Lookups get no answer. Apps wait, often 5 to 30 s, then report no connection.',
	nxdomain: 'Lookups say the name doesn\'t exist. Apps fail at once with "server not found".',
	servfail: 'Lookups fail with a server error. Apps fail at once; some retry.',
	slow: 'Lookups answer correctly, but late. Every new connection to a name starts that much later.',
};

function dnsDraw() {
	const m = radio('dnsm');
	$('dns-desc').textContent = DNS_DESC[m];
	$('dns-delay-l').hidden = m !== 'slow';
	$('dns-doms').hidden = radio('dnsn') !== 'list';
}

async function startDns() {
	await run(null, $('dns-err'), () => {
		const b = { mode: radio('dnsm') };
		if (b.mode === 'slow') {
			const d = Math.round(+$('dns-delay').value);
			if (!(d >= 1 && d <= 30000)) throw localErr('delay_ms', 'Pick a delay from 1 to 30000 ms.');
			b.delay_ms = d;
		}
		if (radio('dnsn') === 'list') {
			const ds = $('dns-doms').value.split(/[\s,]+/).filter(Boolean);
			if (!ds.length) throw localErr('domains', 'Enter at least one domain, such as api.example.com.');
			if (ds.length > 32) throw localErr('domains', 'At most 32 domains.');
			b.domains = ds;
		}
		const pc = $('dns-pct').value;
		if (pc) { b.fail_pct = parseInt(pc.replace('s', ''), 10); if (pc[0] === 's') b.sticky = true; }
		if ($('dns-doh').checked) b.block_doh = true;
		const t = whoDevs();
		if (t) b.target = t;
		Object.assign(b, durBody());
		return optimistic({ add: fakeRule('dns', b) }, () => api('POST', '/dns', b));
	}, $('dns'));
}

// Two-tap confirm: true on the second tap.
function armed(b, t) {
	if (b.dataset.armed) { b.textContent = b.dataset.armed; delete b.dataset.armed; return true; }
	b.dataset.armed = b.textContent; b.textContent = t || 'Tap again to delete';
	setTimeout(() => { if (b.dataset.armed) armed(b); }, 4000);
	return false;
}

// -- scenarios

let scens = {}, scJs, scEditing;
const scItems = new Map();

async function loadScens() {
	const j = await api('GET', '/scenarios'), js = JSON.stringify(j.scenarios);
	if (js === scJs) return;
	scJs = js;
	msg($('sc-err'), '');
	setScens(j.scenarios || {});
	renderAuto();
}

function setScens(all) {
	scens = all;
	for (const [n, x] of scItems) if (x.sig !== JSON.stringify(scens[n])) { x.li.remove(); scItems.delete(n); }
	Object.keys(scens).sort((a, b) => scens[b].builtin - scens[a].builtin || (a < b ? -1 : 1)).forEach((n, i) => {
		if (!scItems.has(n)) scItems.set(n, scItem(n, scens[n]));
		place($('sc-list'), scItems.get(n).li, i);
	});
	scRunState();
}

const scTitle = (n) => { const a = AUTO.concat(AUTO_UP).find(([id]) => id === n); return a ? a[1] : presetTitle(n); };

function scItem(n, sc) {
	const x = { sig: JSON.stringify(sc), inputs: {}, err: el('p', { class: 'err', role: 'alert' }), run: el('button', { class: 'btn primary small', text: 'Run' }) };
	let t = 0;
	const steps = sc.steps.map((s) => el('li', {}, el('time', { text: fmtDur((t += s.hold_s) - s.hold_s) }), stepWords(s) + ', ' + durWords(s.hold_s) + (s.note ? ': ' + s.note : '')));
	const ps = sc.params || {};
	x.li = el('li', { class: 'sc' },
		el('div', { class: 'sc-top' }, el('strong', { text: scTitle(n) }), el('span', { class: 'tag', text: sc.builtin ? 'Built in' : 'Custom' }),
			el('span', { class: 'muted small', text: durWords(sc.total_s) + ', ' + steps.length + (steps.length > 1 ? ' steps' : ' step') })),
		sc.description ? el('p', { class: 'small', text: sc.description }) : null,
		...Object.keys(ps).map((k) => el('label', {}, presetTitle(k) + (ps[k].description ? ': ' + ps[k].description : ''),
			x.inputs[k] = el('input', { type: 'text', 'data-f': 'params.' + k, placeholder: ps[k].example, spellcheck: 'false' }))),
		el('details', {}, el('summary', { text: 'Steps' }), el('ol', { class: 'sc-steps' }, ...steps)),
		el('div', { class: 'actions' }, x.run, el('button', { class: 'btn ghost small', text: sc.builtin ? 'Copy' : 'Edit', onclick: () => scEdit(n, sc) })), x.err);
	x.run.onclick = () => run(null, x.err, () => {
		const b = { params: {} }, t = whoDevs();
		for (const k in x.inputs) if (!(b.params[k] = x.inputs[k].value.trim())) throw localErr('params.' + k, 'Enter a value, for example ' + x.inputs[k].placeholder + '.');
		if (!Object.keys(ps).length) delete b.params;
		if (t) b.target = t;
		// Shown as running at step 1 until the router answers.
		const st = sc.steps[0] || {}, el_ = server ? (performance.now() - server.fetched) / 1000 : 0;
		const scen = { name: n, target: b.target || null, step: 1, steps: sc.steps.length, total_s: sc.total_s,
			remaining_s: sc.total_s + el_, step_remaining_s: (st.hold_s || 0) + el_, note: st.note, action: st.action };
		return optimistic({ scen }, () => api('POST', '/scenarios/' + n + '/run', b));
	}, x.li).then(scRunState);
	return x;
}

function scRunState() {
	const cur = state && state.scenario && state.scenario.name;
	for (const [n, x] of scItems) { x.run.disabled = !!cur; x.run.textContent = cur === n ? 'Running' : 'Run'; }
}

const SC_NEW = { description: 'Checkout on a weak signal, then a 20 s drop', steps: [{ action: 'conditions', body: { preset: 'poor_4g' }, hold_s: 60, note: 'weak signal' },
	{ action: 'outage', body: { mode: 'drop' }, hold_s: 20, note: 'connection lost' }, { action: 'wait', hold_s: 30, note: 'back to normal' }] };

function scEdit(n, sc) {
	const copy = !sc || sc.builtin;
	scEditing = n;
	$('sc-ed-h').textContent = !sc ? 'New scenario' : (copy ? 'Copy of ' : 'Edit ') + presetTitle(n);
	$('sc-name').value = !sc ? '' : copy ? n + '_copy' : n;
	$('sc-name').disabled = !copy;
	$('sc-json').value = JSON.stringify(sc ? { description: sc.description, params: sc.params, steps: sc.steps } : SC_NEW, null, 2);
	$('sc-del').hidden = copy;
	msg($('sc-ed-err'), ''); msg($('sc-err'), '');
	$('sc-ed').hidden = false;
	$(copy ? 'sc-name' : 'sc-json').focus();
}

async function scSave() {
	const before = scens;
	let n;
	const j = await run(null, $('sc-ed-err'), () => {
		n = $('sc-name').value.trim().toLowerCase();
		if (!PRESET_NAME_RE.test(n) || n === 'stop' || (scens[n] || {}).builtin) throw localErr('name', 'Use 1 to 32 lower-case letters, digits, - or _; not "stop" or a built-in name.');
		let b;
		try { b = JSON.parse($('sc-json').value, (k, v) => (v === null ? undefined : v)); } catch (e) { throw localErr('steps', 'This is not valid JSON: ' + e.message); }
		if (!b || !Array.isArray(b.steps)) throw localErr('steps', 'A scenario needs a steps list.');
		delete b.total_s; delete b.builtin;
		// Close the editor and list it at once; the router checks the steps and the editor comes back if it refuses.
		$('sc-ed').hidden = true;
		setScens(Object.assign({}, scens, { [n]: Object.assign({}, b, { builtin: false, total_s: b.steps.reduce((t, x) => t + (+x.hold_s || 0), 0) }) }));
		msg($('sc-err'), 'Saved ' + presetTitle(n) + '.', 'ok');
		return api('PUT', '/scenarios/' + n, b);
	}, $('sc-ed'));
	if (!j && scens !== before) { setScens(before); msg($('sc-err'), ''); $('sc-ed').hidden = false; }
	scJs = null;
	loadScens().catch(() => {});
}

async function scDelete() {
	const b = $('sc-del'), n = scEditing;
	if (!armed(b)) return;
	const before = scens, rest = Object.assign({}, scens);
	delete rest[n];
	$('sc-ed').hidden = true;
	setScens(rest);
	msg($('sc-err'), 'Deleted ' + presetTitle(n) + '.', 'ok');
	const j = await run(null, $('sc-err'), () => api('DELETE', '/scenarios/' + n));
	if (!j) { setScens(before); $('sc-ed').hidden = false; }
	scJs = null;
	loadScens().catch(() => {});
}

// -- IP addresses (DHCP)

let dh = null, dhJs;

function devLabel(mac, host) {
	const d = devices.find((x) => x.mac === mac);
	return (d && (d.name || d.hostname)) || host || 'Unnamed';
}

async function loadDhcp(force) {
	const j = await api('GET', '/dhcp'), js = JSON.stringify(j);
	if (js === dhJs && !force) return;
	dhJs = js;
	renderDhcp(j);
}

// Show j now (a pending change), then run fn; on failure show what was there before.
async function dhOptimistic(j, errEl, fn) {
	const before = dh;
	if (j) renderDhcp(j);
	const r = await run(null, errEl, fn, $('dhcp'));
	if (!r && before) renderDhcp(before);
	dhJs = null;
	loadDhcp().catch(() => {});
	return r;
}

function withRes(mac, res) {
	if (!dh) return null;
	const j = Object.assign({}, dh);
	j.reservations = dh.reservations.filter((r) => r.mac !== mac).concat(res ? [res] : []);
	j.leases = dh.leases.map((l) => (l.mac === mac ? Object.assign({}, l, { reserved: !!res }) : l));
	return j;
}

function renderDhcp(j) {
	dh = j;
	$('dh-pool').className = 'muted small';
	const p = j.pool || {}, mine = new Set(j.reservations.map((r) => r.mac));
	const row = (name, ip, mac, ...rest) => el('li', {}, el('span', { text: name }), el('span', { text: ip }), el('span', { class: 'muted small', text: mac }), ...rest);
	$('dh-pool').textContent = p.configured ? 'Devices get ' + p.start + ' to ' + p.end + ', leased for ' + p.leasetime + '. Network ' + j.subnet + ', router ' + j.router + '.'
		: "No DHCP pool is set up for the LAN, so IPs can't be changed.";
	$('dh-rot').disabled = !p.configured;
	$('dh-hint').textContent = 'A free address in ' + j.subnet + ', not ' + j.router + '. Outside the pool it can\'t clash with other devices.';
	dhList();
	dhDevs();
}

// One list: every device with a lease or a reservation. Reserved ones first. Over DH_SHOWN, a search box
// appears and the rest wait behind "Show N more".
const DH_SHOWN = 6;
let dhAll = false;
function dhList() {
	const j = dh;
	if (!j) return;
	const by = new Map();
	for (const l of j.leases) by.set(l.mac, { mac: l.mac, ip: l.ip, host: l.hostname, outside: l.reserved });
	for (const r of j.reservations) by.set(r.mac, Object.assign(by.get(r.mac) || { mac: r.mac, host: r.name }, { ip: r.ip, res: r, outside: false }));
	const all = [...by.values()].map((e) => Object.assign(e, { name: devLabel(e.mac, e.host) }))
		.sort((a, b) => (!!b.res - !!a.res) || a.name.localeCompare(b.name, undefined, { numeric: true }));
	const q = $('dh-find').value.trim().toLowerCase();
	$('dh-find').hidden = all.length <= DH_SHOWN && !q;
	const found = q ? all.filter((e) => (e.name + ' ' + e.ip + ' ' + e.mac).toLowerCase().includes(q)) : all;
	const shown = dhAll || q ? found : found.slice(0, DH_SHOWN);
	$('dh-list').replaceChildren(...shown.map((e) => {
		const li = el('li', { class: 'dh-row' }, el('span', { text: e.name }), el('span', { text: e.ip }), el('span', { class: 'muted small dh-mac', text: e.mac }));
		if (e.res) {
			const rm = el('button', { class: 'btn ghost small danger', text: 'Remove', 'aria-label': 'Remove reserved IP ' + e.ip });
			rm.onclick = () => armed(rm, 'Tap again to remove') && dhOptimistic(withRes(e.mac, null), $('dh-err'), () => api('DELETE', '/dhcp/reservations/' + e.mac));
			li.append(el('button', { class: 'btn ghost small', text: 'Edit', 'aria-label': 'Edit reserved IP ' + e.ip, onclick: () => dhEdit(e.res) }), rm);
		} else if (e.outside) li.append(el('span', { class: 'tag', text: 'Reserved outside netsim' }));
		else li.append(el('button', { class: 'btn ghost small', text: 'Reserve', 'aria-label': 'Reserve ' + e.ip + ' for ' + e.name, onclick: () => reserveNow(e) }));
		return li;
	}));
	if (!shown.length) $('dh-list').append(el('li', { class: 'muted small', text: q ? 'No device matches.' : 'No devices right now.' }));
	const more = $('dh-more');
	more.hidden = q || found.length <= DH_SHOWN;
	more.textContent = dhAll ? 'Show fewer' : 'Show ' + (found.length - DH_SHOWN) + ' more';
}

function dhDevs() {
	const sel = $('dh-dev'), cur = sel.value, seen = new Set();
	if (document.activeElement === sel) return;
	sel.replaceChildren(el('option', { value: '', text: 'Pick a device' }),
		...devices.concat(dh ? dh.leases : []).filter((d) => !seen.has(d.mac) && seen.add(d.mac))
			.map((d) => el('option', { value: d.mac, text: devLabel(d.mac, d.hostname) + ' (' + d.ip + ', ' + d.mac + ')' })),
		el('option', { value: '-', text: 'Type a MAC address…' }));
	sel.value = cur === '-' || seen.has(cur) ? cur : '';
	$('dh-mac-l').hidden = sel.value !== '-';
}

function dhEdit(r) {
	const sel = $('dh-dev');
	sel.value = r.mac;
	if (sel.value !== r.mac) { sel.value = '-'; $('dh-mac').value = r.mac; }
	$('dh-mac-l').hidden = sel.value !== '-';
	$('dh-ip').value = r.ip; $('dh-name').value = r.name || '';
	$('dh-box').hidden = false; $('dh-add').hidden = true;
	$('dh-save').textContent = r.name !== undefined || (dh && dh.reservations.some((x) => x.mac === r.mac)) ? 'Save' : 'Reserve IP';
	$('dh-box').scrollIntoView({ block: 'nearest' });
	$('dh-ip').focus();
}

function dhReset() {
	$('dh-dev').value = $('dh-ip').value = $('dh-name').value = $('dh-mac').value = '';
	$('dh-mac-l').hidden = $('dh-box').hidden = true;
	$('dh-add').hidden = false;
}

// One tap: keep the device on the IP it has now.
async function reserveNow(e) {
	msg($('dh-err'), 'Reserved ' + e.ip + ' for ' + e.name + '.', 'ok');
	await dhOptimistic(withRes(e.mac, { mac: e.mac, ip: e.ip }), $('dh-err'), () => api('PUT', '/dhcp/reservations/' + e.mac, { ip: e.ip }));
}

async function reserve() {
	const v = $('dh-dev').value, mac = (v === '-' ? $('dh-mac').value : v).trim().toLowerCase();
	const ip = $('dh-ip').value.trim(), name = $('dh-name').value.trim(), bad = resIpProblem(ip, mac, dh);
	const check = () => {
		if (!/^([0-9a-f]{2}:){5}[0-9a-f]{2}$/.test(mac)) throw localErr('mac', v ? 'Enter a MAC address like aa:bb:cc:dd:ee:ff.' : 'Pick a device.');
		if (bad) throw localErr('ip', bad);
		if (name && !/^[A-Za-z0-9]([A-Za-z0-9-]{0,30}[A-Za-z0-9])?$/.test(name)) throw localErr('name', 'Use up to 32 letters, digits and hyphens, not starting or ending with a hyphen.');
	};
	try { check(); } catch (e) { return run(null, $('dh-err'), () => { throw e; }, $('dhcp')); }
	const body = name ? { ip, name } : { ip };
	dhReset();
	msg($('dh-err'), 'Reserved ' + ip + ' for ' + devName(mac) + '.', 'ok');
	const j = await dhOptimistic(withRes(mac, Object.assign({ mac }, body)), $('dh-err'), () => api('PUT', '/dhcp/reservations/' + mac, body));
	if (!j) dhEdit(Object.assign({ mac }, body));   // put the values back so they can be fixed
}

async function rotate() {
	await run(null, $('dh-rot-err'), async () => {
		const b = {}, t = whoDevs();
		if (radio('dhm') === 'every') {
			const m = +$('dh-every').value;
			if (!(m >= 1 && m <= 60)) throw localErr('every_s', 'Pick 1 to 60 minutes.');
			b.every_s = Math.round(m * 60);
		}
		if (t) b.target = t;
		Object.assign(b, durBody());
		const j = await optimistic({ add: fakeRule('dhcp', b) }, () => api('POST', '/dhcp/rotate', b));
		loadDhcp(true).catch(() => {});
		return j;
	}, $('dhcp'));
}

// -- the router: turn off, internet connection, Wi-Fi

const kindRules = (kind, mode) => (state ? state.rules.filter((r) => r.kind === kind && (!mode || r.mode === mode)) : []);
const isUp = (mode, pred) => (r) => r.kind === 'uplink' && r.mode === mode && (!pred || pred(r));

function renderRouter() {
	renderPower();
	renderUplink();
	renderWifi();
}

// Turn off
function renderPower() {
	const r = kindRules('power').pop(), f = state && state.features && state.features.power;
	$('po-form').hidden = $('po-off').hidden = !!r;
	$('po-on').hidden = !r;
	const st = $('po-state');
	st.hidden = !r;
	if (r) {
		const el_ = (performance.now() - state.fetched) / 1000;
		const pr = r.phase_remaining_s == null ? null : Math.max(0, r.phase_remaining_s - el_);
		st.className = 'po-state' + (r.phase && r.phase !== 'off' ? ' boot' : '');
		st.textContent = r._seq ? 'Turning off…' : (r.phase === 'off' ? 'The router is off' : POWER_PHASE[r.phase] || 'Off') +
			(r.hold && r.phase === 'off' ? ', until you turn it on.' : pr != null ? (r.phase === 'off' ? '. Boots in ' : '. Next step in ') + fmtDur(pr) + '.' : '.');
	}
	const unsup = f && f.bridge_filter === false;
	$('po-off').disabled = !!unsup;
	if (unsup && !$('po-err').textContent) msg($('po-err'), 'This router is missing the package kmod-nft-bridge, which Turn off needs.', 'note');
}

async function powerOff() {
	const b = $('po-off');
	if (!armed(b, 'Tap again to turn off')) return;
	const off = radio('pooff');
	const body = Object.assign({ state: 'off', boot_s: +radio('poboot') }, off === 'hold' ? { hold: true } : { duration_s: +off });
	const fake = Object.assign(fakeRule('power', body), { phase: 'off', phase_remaining_s: body.duration_s || null });
	await run(null, $('po-err'), () => optimistic({ add: fake }, () => api('POST', '/power', body)), $('power'));
}

async function powerOn() {
	await run(null, $('po-err'), () => optimistic({ hide: (r) => r.kind === 'power' }, () => api('POST', '/power', { state: 'on' })), $('power'));
}

// Internet connection
const upView = () => (state && state.uplink) || null;
function upKeys() {
	const v = upView();
	return v && v.uplinks ? Object.keys(v.uplinks).filter((k) => v.uplinks[k] && v.uplinks[k].configured) : [];
}

function renderUplink() {
	const v = upView();
	$('uplink').hidden = !v;
	if (!v) return;
	const keys = upKeys(), name = (k) => uplinkName(v, k);
	// Connections, with what netsim is doing to them.
	const sel = kindRules('uplink', 'select').pop(), selKey = sel ? sel.params.uplink : 'auto';
	const killed = (k) => kindRules('uplink', 'kill').some((r) => r.params.uplink === k) || (sel && sel.params.uplink !== k);
	$('up-list').replaceChildren(...keys.map((k) => {
		const u = v.uplinks[k], ip = (u.ipv4 || [])[0];
		const sub = killed(k) ? 'Taken down by netsim' : u.up ? (ip ? ip.replace(/\/\d+$/, '') : 'Connected') : u.pending ? 'Connecting… (or no cable)' : 'Not connected';
		return el('li', {}, el('span', { class: 'dot' + (u.up ? ' on' : '') }), el('span', { class: 'main', text: name(k) }),
			el('span', { class: 'muted small', text: v.active === k ? 'In use' : '' }), el('span', { class: 'sub muted small', text: sub }));
	}));
	if (!keys.length) $('up-list').append(el('li', { class: 'muted small', text: 'No internet connections are set up on this router.' }));
	// Use: Auto or one connection.
	const sig = keys.map(name).join('|');
	const seg = $('up-use');
	if (seg.dataset.sig !== sig) {
		seg.dataset.sig = sig;
		seg.replaceChildren(...['auto'].concat(keys).map((k) => el('label', {}, el('input', { type: 'radio', name: 'upuse', value: k }),
			el('span', { text: k === 'auto' ? 'Auto' : name(k) + ' only' }))));
		for (const i of qsa('input', seg)) i.addEventListener('change', () => useUplink(i.value));
	}
	for (const i of qsa('input', seg)) i.checked = i.value === selKey;
	// Cut / bring back, per connection.
	const cuts = $('up-cuts');
	cuts.replaceChildren(...keys.map((k) => {
		const down = kindRules('uplink', 'kill').some((r) => r.params.uplink === k);
		return el('button', { class: 'btn' + (down ? ' primary' : ''), text: (down ? 'Bring back ' : 'Cut ') + name(k),
			onclick: () => (down ? restoreUplink(k) : cutUplink(k)) });
	}));
	renderModem(v);
}

async function useUplink(k) {
	const hide = isUp('select');
	if (k === 'auto') return run(null, $('up-err'), () => optimistic({ hide }, () => api('POST', '/uplink', { action: 'select', uplink: 'auto' })), $('uplink'));
	const body = Object.assign({ action: 'select', uplink: k }, durBody());
	await run(null, $('up-err'), () => optimistic({ add: Object.assign(fakeRule('uplink', body), { mode: 'select' }), hide },
		() => api('POST', '/uplink', body)), $('uplink'));
}

async function cutUplink(k) {
	const body = Object.assign({ action: 'kill', uplink: k }, durBody());
	await run(null, $('up-err'), () => optimistic({ add: Object.assign(fakeRule('uplink', body), { mode: 'kill' }),
		hide: isUp('kill', (r) => r.params.uplink === k) }, () => api('POST', '/uplink', body)), $('uplink'));
}

async function restoreUplink(k) {
	const hide = (r) => r.kind === 'uplink' && ((r.mode === 'kill' && r.params.uplink === k) ||
		(r.mode === 'select' && r.params.uplink !== k) || (r.mode === 'modem_restart' && k === 'cellular'));
	await run(null, $('up-err'), () => optimistic({ hide }, () => api('POST', '/uplink', { action: 'restore', uplink: k })), $('uplink'));
}

function signalWords(sg) {
	if (!sg) return '';
	if (sg.rsrp != null) {
		const q = sg.rsrp >= -85 ? 'strong' : sg.rsrp >= -100 ? 'good' : sg.rsrp >= -110 ? 'weak' : 'very weak';
		return 'signal ' + q + ' (' + sg.rsrp + ' dBm' + (sg.sinr != null ? ', SINR ' + sg.sinr + ' dB' : '') + ')';
	}
	return sg.rssi != null ? 'signal ' + sg.rssi + ' dBm' : '';
}

function renderModem(v) {
	const c = v.uplinks && v.uplinks.cellular, m = c && c.modem;
	$('modem').hidden = !(m && m.present);
	if (!m || !m.present) return;
	const parts = [];
	if (m.registration === 'registered') parts.push('Registered' + (m.operator && m.operator.name ? ' on ' + m.operator.name : '') +
		(m.operator && m.operator.roaming ? ', roaming' : ''));
	else if (m.registration && !m.hint) parts.push('Not registered (' + m.registration + ')');
	else if (m.registration) parts.push('No service');
	if (m.radio) parts.push(m.radio === 'lte' ? '4G' : m.radio === 'umts' ? '3G' : m.radio);
	const sw = signalWords(m.signal);
	if (sw) parts.push(sw);
	let t = parts.join(', ') + (parts.length ? '.' : 'Waiting for the modem…');
	if (m.hint) t += ' ' + m.hint.charAt(0).toUpperCase() + m.hint.slice(1) + '.';
	if (uplinkKind(c, 'cellular') !== 'cellular') t += ' The modem is not this router\'s internet connection right now.';
	$('mo-status').textContent = t;
	const mr = kindRules('uplink', 'modem_mode').pop(), cur = mr ? mr.params.mode : 'auto';
	const ok = m.radio_modes || ['auto', '4g', '3g'];
	for (const i of qsa('input[name="momode"]')) { i.checked = i.value === cur; i.disabled = ok.indexOf(i.value) < 0; }
	const busy = kindRules('uplink', 'modem_restart').length > 0;
	$('mo-radio').disabled = $('mo-reset').disabled = busy;
}

async function modemMode(mode) {
	const hide = isUp('modem_mode');
	if (mode === 'auto') return run(null, $('mo-err'), () => optimistic({ hide }, () => api('POST', '/uplink', { action: 'modem_mode', mode: 'auto' })), $('modem'));
	const body = Object.assign({ action: 'modem_mode', mode }, durBody());
	await run(null, $('mo-err'), () => optimistic({ add: Object.assign(fakeRule('uplink', body), { mode: 'modem_mode' }), hide },
		() => api('POST', '/uplink', body)), $('modem'));
}

async function modemRestart(btn, mode) {
	if (mode === 'reset' && !armed(btn, 'Tap again to reboot')) return;
	const body = { action: 'modem_restart', mode, duration_s: 15 };
	await run(null, $('mo-err'), () => optimistic({ add: Object.assign(fakeRule('uplink', body), { mode: 'modem_restart' }) },
		() => api('POST', '/uplink', body)), $('modem'));
}

// Wi-Fi
let wf = null;
async function loadWifi() {
	wf = await api('GET', '/wifi');
	renderWifi();
}

function dbmWords(d) {
	const mw = Math.pow(10, d / 10);
	return d + ' dBm (' + (mw >= 10 ? Math.round(mw) : +mw.toFixed(1)) + ' mW): ' +
		(d >= 17 ? 'full strength' : d >= 11 ? 'reduced range' : d >= 6 ? 'weak, about one room' : 'very weak, devices further away will drop');
}

function renderWifi() {
	const w = wf || (state && state.wifi);
	if (!w) return;
	const radios = (w.radios || []).filter((r) => r.up);
	$('wf-body').hidden = !w.available;
	if (!w.available) {
		$('wf-status').textContent = w.down_by_netsim ? 'Wi-Fi is down: netsim switched it off for now.' : 'Wi-Fi is off on this router. Turn it on once in the router settings (LuCI: Network → Wireless), then refresh.';
		return;
	}
	const r0 = radios[0] || {}, ov = kindRules('wifi', 'txpower').pop();
	const now = ov ? ov.params.dbm : r0.txpower_override_dbm != null ? r0.txpower_override_dbm : r0.txpower_dbm;
	const n = wf && wf.clients ? wf.clients.length : null;
	$('wf-status').textContent = 'Wi-Fi on' + (r0.band ? ', ' + (r0.band === '2g' ? '2.4 GHz' : r0.band === '5g' ? '5 GHz' : r0.band) : '') +
		(now != null ? ', power ' + now + (r0.max_dbm ? ' of ' + r0.max_dbm : '') + ' dBm' + (ov ? ' (lowered by netsim)' : '') : '') +
		(n != null ? ', ' + n + (n === 1 ? ' device' : ' devices') + ' connected' : '') + '.';
	// Device list: the connected Wi-Fi clients by name.
	const sel = $('wf-dev'), cur = sel.value;
	if (document.activeElement !== sel && wf && wf.clients) {
		sel.replaceChildren(el('option', { value: '', text: wf.clients.length ? 'Pick a device' : 'No devices on Wi-Fi' }),
			...wf.clients.map((c) => el('option', { value: c.mac, text: devLabel(c.mac) + ' (' + c.mac + ')' })));
		sel.value = wf.clients.some((c) => c.mac === cur) ? cur : '';
	}
	const rg = $('wf-dbm'), max = r0.max_dbm || 20;
	rg.max = String(max);
	if (document.activeElement !== rg && !rg.dataset.touched && now != null) rg.value = String(Math.round(now));
	$('wf-dbm-o').textContent = dbmWords(+rg.value);
	wfPresets();
	const v = upView(), wifiUp = v && v.active && uplinkKind(v.uplinks[v.active], v.active) === 'wifi';
	$('wf-note').textContent = (wifiUp ? 'This router gets its internet over Wi-Fi too, so a Wi-Fi restart or very low power also drops its internet for a moment. ' : '') +
		'From a device on Wi-Fi you can\'t kick yourself, restart Wi-Fi or go to 5 dBm or less: use a cable for those.';
}

// One-tap Wi-Fi choices: they fill the fields; Kick / Set power still sends them. [label, kept off s, repeat s]
const WF_KICKS = [['Kick once', 0, ''], ['Kick, keep off 30 s', 30, ''], ['Kick every minute', 0, 60], ['Kick every 5 min', 0, 300]];
const WF_POWER = [['Full signal', 20], ['Reduced range', 12], ['Weak, about one room', 7], ['Very weak, at the edge', 3]];
function wfPresets() {
	const ban = +$('wf-ban').value || 0, ev = $('wf-every').value.trim(), dbm = +$('wf-dbm').value, max = +$('wf-dbm').max || 20;
	$('wf-kpre').replaceChildren(...WF_KICKS.map(([t, b, e]) => el('button', { type: 'button', class: 'chip', text: t,
		'aria-pressed': String(b === ban && String(e) === ev),
		onclick: () => { $('wf-ban').value = b; $('wf-every').value = e; wfPresets(); } })));
	$('wf-ppre').replaceChildren(...WF_POWER.map(([t, d]) => el('button', { type: 'button', class: 'chip', text: t,
		'aria-pressed': String(Math.min(d, max) === dbm),
		onclick: () => { const r = $('wf-dbm'); r.value = Math.min(d, max); r.dataset.touched = '1'; $('wf-dbm-o').textContent = dbmWords(+r.value); wfPresets(); } })));
}

async function kick() {
	const mac = $('wf-dev').value, ban = Math.round(+$('wf-ban').value || 0), ev = $('wf-every').value.trim();
	await run(null, $('wf-err'), () => {
		if (!mac) throw localErr('mac', 'Pick a device.');
		if (!(ban >= 0 && ban <= 60)) throw localErr('ban_s', 'Kept off for: 0 to 60 s.');
		const body = { mac, ban_s: ban };
		if (ev) {
			const e = Math.round(+ev);
			if (!(e >= 5 && e <= 3600)) throw localErr('repeat_every_s', 'Repeat every: 5 to 3600 s, or leave it empty to kick once.');
			body.repeat_every_s = e;
			Object.assign(body, durBody());
			return optimistic({ add: Object.assign(fakeRule('wifi', body), { mode: 'kick', target: { devices: [mac] } }) }, () => api('POST', '/wifi/kick', body));
		}
		msg($('wf-err'), 'Kicked ' + devLabel(mac) + '. It usually rejoins within a few seconds.', 'ok');
		return api('POST', '/wifi/kick', body).then((j) => { msg($('wf-err'), 'Kicked ' + devLabel(mac) + '. It usually rejoins within a few seconds.', 'ok'); return j; });
	}, $('wifi'));
	loadWifi().catch(() => {});
}

async function setPower() {
	const body = Object.assign({ dbm: +$('wf-dbm').value }, durBody());
	const j = await run(null, $('wf-err'), () => optimistic({ add: Object.assign(fakeRule('wifi', body), { mode: 'txpower' }) },
		() => api('POST', '/wifi/txpower', body)), $('wifi'));
	if (j) delete $('wf-dbm').dataset.touched;
	loadWifi().catch(() => {});
}

async function restartWifi() {
	const b = $('wf-restart');
	if (!armed(b, 'Tap again to restart')) return;
	msg($('wf-err'), 'Restarting Wi-Fi: devices drop off and reconnect within 5–15 s.', 'ok');
	const body = {};
	await run(null, $('wf-err'), () => api('POST', '/wifi/restart', body).then((j) => {
		msg($('wf-err'), 'Wi-Fi restarted' + (j.clients_disconnected != null ? ', ' + j.clients_disconnected + ' devices disconnected' : '') + '. They reconnect within 5–15 s.', 'ok');
		return j;
	}), $('wifi'));
	setTimeout(() => loadWifi().catch(() => {}), 6000);
}

// -- event log

function resetLog() { events = []; lastTs = null; renderLog(); }

// Plain names for rules, from GET /status and from the log's start events, so later events can name them.
const ruleNames = new Map();
const START_KIND = { 'conditions.apply': 'conditions', 'outage.start': 'outage', 'block.start': 'block', 'dns.start': 'dns', 'dhcp.rotate_start': 'dhcp',
	'power.off': 'power', 'wifi.kick_start': 'wifi', 'wifi.txpower': 'wifi', 'uplink.select': 'uplink', 'uplink.kill': 'uplink',
	'uplink.modem_restart': 'uplink', 'uplink.modem_mode': 'uplink' };
function noteRule(id, r) { const d = describeRule(r, devName, state && state.uplink); ruleNames.set(id, d.title + ' for ' + d.who); }
const ruleName = (id) => ruleNames.get(id) || id;
const evTime = (e) => { const d = new Date(e.ts); return isNaN(d) ? e.ts : d.toLocaleTimeString([], { hour12: false }); };

async function pollLog() {
	const j = await api('GET', '/log' + (lastTs ? '?since=' + encodeURIComponent(lastTs) : ''));
	const ev = j.events || [];
	if (!ev.length) return;
	for (const e of ev) if (START_KIND[e.action] && e.rule) noteRule(e.rule, Object.assign({ kind: START_KIND[e.action] }, e));
	events.push(...ev);
	if (events.length > 500) events.splice(0, events.length - 500);
	lastTs = ev[ev.length - 1].ts;
	renderLog();
}

function filteredLog() {
	const f = $('log-filter').value.trim().toLowerCase();
	return events.map((e) => ({ e, m: logMessage(e, devName, ruleName) }))
		.filter((x) => !f || (x.m + ' ' + sourceName(x.e.source) + ' ' + x.e.action).toLowerCase().includes(f));
}

function renderLog() {
	const last = events[events.length - 1];
	$('log-sum').textContent = last ? events.length + (events.length > 1 ? ' events. ' : ' event. ') + 'Newest, ' + evTime(last) + ': ' + logMessage(last, devName, ruleName) : 'No events yet.';
	if (!$('log-card').open) return;
	const items = filteredLog().slice(-200).reverse();
	$('log').replaceChildren(...items.map(({ e, m }) => {
		const tm = evTime(e), src = sourceName(e.source);
		return el('li', { class: /error/.test(e.action) || e.error ? 'bad' : null },
			el('time', { datetime: e.ts, text: tm }), el('span', { class: 'src s-' + src.replace(/[^a-z]/g, ''), text: src }), el('span', { text: m }));
	}));
	if (!items.length) $('log').append(el('li', { class: 'muted', text: events.length ? 'No events match the filter.' : 'No events yet.' }));
}

async function copyLog() {
	const text = JSON.stringify(filteredLog().map((x) => x.e), null, 2);
	let ok = false;
	try { await navigator.clipboard.writeText(text); ok = true; } catch (e) { /* blocked on insecure origins */ }
	const old = $('log-json');
	if (old) old.remove();
	const ta = el('textarea', { id: 'log-json', class: 'offscreen', readonly: true });
	ta.value = text; $('log-msg').after(ta); ta.select();
	if (!ok) try { ok = document.execCommand('copy'); } catch (e) { ok = false; }
	if (ok) ta.remove(); else ta.className = 'logjson';
	$('log-msg').textContent = ok ? 'Copied ' + filteredLog().length + ' events.' : "This browser blocked copying. The JSON is selected below; copy it from there.";
}

// -- reset

async function resetNet() {
	const f = $('reset-msg');
	const flash = (ok, t) => {
		f.hidden = false; f.className = 'flash ' + (ok ? 'ok' : 'bad'); f.textContent = t;
		clearTimeout(resetNet.t);
		resetNet.t = setTimeout(() => { f.hidden = true; }, 4000);
	};
	flash(true, 'Network is clean.');
	const j = await run(null, $('rules-err'), () => optimistic({ scen: null, hide: () => true }, () => api('POST', '/reset')));
	if (!j) flash(false, "Reset didn't go through. " + ($('rules-err').textContent || 'Try again.'));
}

// -- token screen and polling

let useToken = false, creating = false;
const PW_MIN = 8;
function tokenMode(on, create) {
	useToken = on; creating = !on && !!create;
	$('token-help').textContent = on ? 'Enter the API token for this router (option token in /etc/config/netsim). This browser keeps it.'
		: creating ? 'No panel password yet. Create one now; you will use it to sign in from any browser.'
		: 'Enter the panel password for this router. This browser stays signed in.';
	$('token-label').textContent = on ? 'API token' : creating ? 'New password (at least ' + PW_MIN + ' characters)' : 'Password';
	$('token-input').autocomplete = on ? 'off' : creating ? 'new-password' : 'current-password';
	$('token-label2').hidden = $('token-input2').hidden = !creating;
	$('token-input2').required = creating;
	$('token-go').textContent = on ? 'Connect' : creating ? 'Create password' : 'Sign in';
	$('token-mode').textContent = on ? 'Use the password instead' : 'Use the API token instead';
}

// Ask the router whether a panel password exists (POST /login answers 409 password_not_set if not).
async function probePassword() {
	try {
		const r = await fetch('/api/v1/login', { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: '{}', cache: 'no-store' });
		const j = await r.json();
		if (!useToken) tokenMode(false, j && j.error && j.error.code === 'password_not_set');
	} catch (e) { /* router unreachable; the sign-in attempt will say so */ }
}

async function postPassword(body, withToken) {
	const headers = { 'Content-Type': 'application/json', 'X-Netsim-Source': 'panel' };
	if (withToken && token) headers.Authorization = 'Bearer ' + token;
	let res, j = null;
	try {
		res = await fetch('/api/v1/password', { method: 'POST', headers, body: JSON.stringify(body), cache: 'no-store' });
		j = await res.json();
	} catch (e) { throw "Couldn't reach the router."; }
	if (res.ok && j && j.token) return j.token;
	throw (j && j.error && (j.error.code === 'wrong_password' ? 'The current password is wrong.' : j.error.message)) || 'Saving the password failed.';
}

function showToken(message) {
	gen++;
	$('app').hidden = true;
	$('token-screen').hidden = false;
	$('token-msg').textContent = message || '';
	$('token-input').value = $('token-input2').value = '';
	$('token-input').focus();
	probePassword();
}

// Exchange the panel password for the API token (POST /login). Returns the token or throws a message.
async function login(password) {
	let res, j = null;
	try {
		res = await fetch('/api/v1/login', { method: 'POST', headers: { 'Content-Type': 'application/json', 'X-Netsim-Source': 'panel' },
			body: JSON.stringify({ password }), cache: 'no-store' });
		j = await res.json();
	} catch (e) { throw "Couldn't reach the router."; }
	if (res.ok && j && j.token) return j.token;
	const code = j && j.error && j.error.code;
	if (code === 'password_not_set') { tokenMode(true); throw 'No panel password is set on this router yet. Run netsim-passwd on it, or enter the API token.'; }
	if (code === 'wrong_password') throw 'Wrong password.';
	throw (j && j.error && j.error.message) || 'Sign-in failed.';
}

function loop(fn, ms, g) {
	const go = async () => {
		if (g !== gen) return;
		try { await fn(); } catch (e) { /* shown via banner or token screen */ }
		if (g === gen) setTimeout(go, ms);
	};
	go();
}

function start() {
	const g = ++gen;
	$('token-screen').hidden = true;
	$('app').hidden = false;
	resetLog();
	// A poll that started before a change was made or answered may show the old state: skip it.
	loop(async () => { const v = stateVer, s = await api('GET', '/status'); if (v === stateVer && !pend.length) renderStatus(s); }, 2000, g);
	loop(async () => {
		await loadDevices().catch(() => {});
		await loadPresets().catch(() => {});
		// Unreachable and signed-out states have their own banner and screen; show only real refusals here.
		await loadWifi().catch(() => {});
		for (const [f, id, what] of [[loadScens, 'sc-err', 'scenarios'], [loadDhcp, 'dh-pool', 'DHCP']])
			await f().catch((e) => { scJs = dhJs = null; if (e.status) msg($(id), "Couldn't load " + what + ': ' + e.message, 'err'); });
	}, 10000, g);
	loop(pollLog, 2000, g);
	loop(async () => { if (lkOpen.size && !lkForm) await loadLookups().catch(() => {}); }, 5000, g);
}

$('token-form').addEventListener('submit', async (e) => {
	e.preventDefault();
	const t = $('token-input').value;
	if (useToken) {
		if (!/^[A-Za-z0-9._~+/=-]{16,}$/.test(t.trim())) { $('token-msg').textContent = 'A netsim token is at least 16 letters and digits.'; return; }
		token = t.trim();
	} else if (creating) {
		if (t.length < PW_MIN) { $('token-msg').textContent = 'Use at least ' + PW_MIN + ' characters.'; return; }
		if (t !== $('token-input2').value) { $('token-msg').textContent = "The two passwords don't match."; return; }
		$('token-msg').textContent = 'Saving…';
		try { token = await postPassword({ password: t }, false); } catch (msg) { $('token-msg').textContent = msg; return; }
	} else {
		$('token-msg').textContent = 'Signing in…';
		try { token = await login(t); } catch (msg) { $('token-msg').textContent = msg; return; }
	}
	try {
		await api('GET', '/status', null, { quiet401: true });
	} catch (err) {
		if (err.auth) { token = null; $('token-msg').textContent = 'The router refused this token. Check it and try again.'; return; }
		if (err.net) { $('token-msg').textContent = "Couldn't reach the router. Token saved."; }
	}
	try { localStorage.setItem(LS_KEY, token); } catch (e2) { /* not kept */ }
	start();
});

$('token-mode').addEventListener('click', () => { tokenMode(!useToken); $('token-msg').textContent = ''; $('token-input').focus(); if (!useToken) probePassword(); });

$('pw-open').addEventListener('click', () => { $('pw-form').hidden = false; $('pw-msg').textContent = ''; $('pw-cur').focus(); });
$('pw-cancel').addEventListener('click', () => { $('pw-form').hidden = true; $('pw-form').reset(); });
$('pw-form').addEventListener('submit', async (e) => {
	e.preventDefault();
	const n = $('pw-new').value;
	if (n.length < PW_MIN) { $('pw-msg').textContent = 'Use at least ' + PW_MIN + ' characters.'; return; }
	if (n !== $('pw-new2').value) { $('pw-msg').textContent = "The two new passwords don't match."; return; }
	const body = { password: n };
	if ($('pw-cur').value) body.current_password = $('pw-cur').value;
	$('pw-msg').textContent = 'Saving…';
	try { await postPassword(body, true); } catch (msg) { $('pw-msg').textContent = msg; return; }
	$('pw-form').reset();
	$('pw-msg').textContent = 'Password saved.';
	setTimeout(() => { $('pw-form').hidden = true; }, 1500);
});

$('forget').addEventListener('click', () => {
	try { localStorage.removeItem(LS_KEY); } catch (e) { /* ignore */ }
	token = null;
	showToken('Signed out.');
});

// -- wiring

$('reset-btn').addEventListener('click', resetNet);
$('dev-refresh').addEventListener('click', () => run($('dev-refresh'), $('dev-err'), loadDevices));
for (const r of qsa('input[name="dur"]'))
	r.addEventListener('change', () => { $('hold-warn').hidden = r.value !== 'hold' || !r.checked; });
for (const r of qsa('input[name="who"]')) r.addEventListener('change', () => {
	const w = radio('who');
	$('who-devs').hidden = w !== 'pick';
	$('who-dest').hidden = w !== 'dest';
	blockNote();
});
const qIn = (id, f) => $(id).addEventListener('input', () => { f(); qOutputs(); qTouched(); });
qIn('s-lat', () => { dq.lat = +$('s-lat').value; });
qIn('n-lat', () => { dq.lat = Math.max(0, +$('n-lat').value || 0); });
for (const id of ['d-min', 'd-max']) qIn(id, () => { const d = delayFromUniform(Math.max(0, +$('d-min').value || 0), Math.max(0, +$('d-max').value || 0)); dq.lat = d.lat; dq.jit = Math.max(0, d.jit); });
for (const id of ['d-avg', 'd-sd']) qIn(id, () => { const d = delayFromNormal(Math.max(0, +$('d-avg').value || 0), Math.max(0, +$('d-sd').value || 0)); dq.lat = d.lat; dq.jit = d.jit; });
qIn('s-loss', () => { dq.loss = +$('s-loss').value; });
qIn('n-loss', () => { dq.loss = Math.min(100, Math.max(0, Math.round((+$('n-loss').value || 0) * 1e4) / 1e4)); });
for (const k of ['down', 'up']) {
	qIn('s-' + k, () => { qVal[k] = posToKbit($('s-' + k).value); bwShow(k); });
	const typed = () => { qVal[k] = Math.max(0, (+$('n-' + k).value || 0) * +$('u-' + k).value); };
	qIn('n-' + k, typed);
	$('u-' + k).addEventListener('change', () => { typed(); qOutputs(); qTouched(); });
}
for (const r of qsa('input[name="dmode"], input[name="lmode"]')) r.addEventListener('change', () => { qOutputs(); qTouched(); });
for (const i of advSel()) i.addEventListener(i.tagName === 'SELECT' ? 'change' : 'input', () => { qOutputs(); if (selPreset) qTouched(); });
const berSel = $('ber');
for (let n = 3; n <= 12; n++) berSel.append(el('option', { value: '1e-' + n, text: '1 in 10' + sup(n) + ' bits' }));
$('q-apply').addEventListener('click', applyQuality);
$('q-save-open').addEventListener('click', () => { $('save-row').hidden = !$('save-row').hidden; if (!$('save-row').hidden) $('q-name').focus(); });
$('q-save').addEventListener('click', savePreset);
$('q-name').addEventListener('keydown', (e) => { if (e.key === 'Enter') savePreset(); });
$('q-del').addEventListener('click', deletePreset);
for (const id of ['sd-x', 'sd-y']) $(id).addEventListener('input', sdDraw);
for (const r of qsa('input[name="sdmode"]')) r.addEventListener('change', sdDraw);
$('qs-stop').addEventListener('click', quickStop);
$('at-stop').addEventListener('click', () => autoStop('at', 'quick'));
$('us-stop').addEventListener('click', () => autoStop('us', 'uplink'));
$('o-big').addEventListener('click', (e) => outage(e.currentTarget, 'large_packets', { max_bytes: 1400 }));
$('sd-start').addEventListener('click', startDrops);
$('o-drop').addEventListener('click', (e) => outage(e.currentTarget, 'drop'));
$('o-30').addEventListener('click', (e) => outage(e.currentTarget, 'drop', { duration_s: 30 }));
$('o-120').addEventListener('click', (e) => outage(e.currentTarget, 'drop', { duration_s: 120 }));
$('o-blip').addEventListener('click', (e) => outage(e.currentTarget, 'flap', { down_s: 1, up_s: 9 }));
$('o-long').addEventListener('click', (e) => outage(e.currentTarget, 'flap', { down_s: 30, up_s: 30 }));
$('o-short').addEventListener('click', (e) => outage(e.currentTarget, 'random', { min_s: 1, max_s: 3, avg_interval_s: 20 }));
$('o-brown').addEventListener('click', (e) => outage(e.currentTarget, 'brownout'));
$('o-flap').addEventListener('click', (e) => outage(e.currentTarget, 'flap', { down_s: 5, up_s: 5 }));
$('o-rand').addEventListener('click', (e) => outage(e.currentTarget, 'random', { min_s: 2, max_s: 15, avg_interval_s: 60 }));
$('b-go').addEventListener('click', block);
$('log-filter').addEventListener('input', renderLog);
const LOG_KEY = 'netsim.logOpen';
try { $('log-card').open = localStorage.getItem(LOG_KEY) === '1'; } catch (e) { /* closed */ }
$('log-card').addEventListener('toggle', () => { try { localStorage.setItem(LOG_KEY, $('log-card').open ? '1' : ''); } catch (e) { /* not kept */ } renderLog(); });
for (const r of qsa('input[name="dnsm"], input[name="dnsn"]')) r.addEventListener('change', dnsDraw);
$('dns-go').addEventListener('click', startDns);
$('sc-new').addEventListener('click', () => scEdit('', null));
$('sc-cancel').addEventListener('click', () => { $('sc-ed').hidden = true; });
$('sc-save').addEventListener('click', scSave);
$('sc-del').addEventListener('click', scDelete);
for (const r of qsa('input[name="dhm"]')) r.addEventListener('change', () => { $('dh-every-l').hidden = radio('dhm') !== 'every'; });
$('dh-rot').addEventListener('click', rotate);
$('dh-save').addEventListener('click', reserve);
$('dh-cancel').addEventListener('click', dhReset);
$('dh-add').addEventListener('click', () => { dhReset(); $('dh-box').hidden = false; $('dh-add').hidden = true; $('dh-save').textContent = 'Reserve IP'; $('dh-dev').focus(); });
$('dh-find').addEventListener('input', dhList);
$('dh-more').addEventListener('click', () => { dhAll = !dhAll; dhList(); });
$('dh-dev').addEventListener('change', () => {
	const mac = $('dh-dev').value, ip = $('dh-ip');
	$('dh-mac-l').hidden = mac !== '-';
	// Fill in the device's current address (its lease, else what netsim saw), unless one was typed by hand.
	if (!ip.value || ip.dataset.auto) {
		const d = (dh ? dh.leases : []).concat(devices).find((x) => x.mac === mac);
		ip.value = d && d.ip ? d.ip : '';
		if (ip.value) ip.dataset.auto = '1'; else delete ip.dataset.auto;
	}
});
$('dh-ip').addEventListener('input', () => { delete $('dh-ip').dataset.auto; });
$('dh-refresh').addEventListener('click', () => run($('dh-refresh'), $('dh-err'), () => loadDhcp(true)));
$('log-copy').addEventListener('click', copyLog);
$('po-off').addEventListener('click', powerOff);
$('po-on').addEventListener('click', powerOn);
$('up-refresh').addEventListener('click', () => run($('up-refresh'), $('up-err'), async () => { server.uplink = await api('GET', '/uplink'); paint(); }));
for (const r of qsa('input[name="momode"]')) r.addEventListener('change', () => modemMode(r.value));
$('mo-radio').addEventListener('click', (e) => modemRestart(e.currentTarget, 'radio'));
$('mo-reset').addEventListener('click', (e) => modemRestart(e.currentTarget, 'reset'));
$('wf-refresh').addEventListener('click', () => run($('wf-refresh'), $('wf-err'), loadWifi));
$('wf-dbm').addEventListener('input', () => { $('wf-dbm').dataset.touched = '1'; $('wf-dbm-o').textContent = dbmWords(+$('wf-dbm').value); wfPresets(); });
for (const id of ['wf-ban', 'wf-every']) $(id).addEventListener('input', wfPresets);
$('wf-kick').addEventListener('click', kick);
$('wf-power').addEventListener('click', setPower);
$('wf-restart').addEventListener('click', restartWifi);
setInterval(tick, 1000);

qOutputs(); sdDraw(); blockNote(); dnsDraw();

// No token stored: try without one (tools/panel-dev.py adds it). The router answers 401.
if (token) start();
else api('GET', '/status', null, { quiet401: true }).then(() => start(), (e) => showToken(e.net ? "Couldn't reach the router. Enter the token and try again." : ''));

})();

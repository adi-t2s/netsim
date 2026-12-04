// netsim DNS faults (F12, F14) and no-internet Wi-Fi (F13): request validation and the fault responder.
//
// The responder is a small UDP DNS endpoint inside the controller (uloop), bound to the LAN address on
// netsim.main.dns_port (default 5354). nft redirects the target devices' DNS queries to it
// (engine/dns.uc). For each query it finds the newest DNS rule that covers the device and the name:
//   nxdomain / servfail  answer at once with that response code
//   timeout              no answer at all (a timeout for all names is an nft drop instead)
//   slow                 hold the query delay_ms, then pass it to dnsmasq and relay its real answer
//   no rule matches      pass it to dnsmasq straight away
// With block_doh, the well-known DoH resolver names (router/files/doh.json) get NXDOMAIN.
// With fail_pct, a matching query gets the fault only with that probability and is otherwise passed to
// dnsmasq as usual: per query (independent draws), or with sticky per name (FNV-1a of a per-rule random
// seed and the name), so each name keeps working or keeps failing for the rule's life.
// Queries are passed to dnsmasq on the LAN address, port 53, one socket per query.
// Nothing runs while no DNS rule is active.

import * as socket from 'socket';
import { readfile } from 'fs';
import * as uloop from 'uloop';
import * as V from 'netsim.validate';
import * as DnsEngine from 'netsim.dns';

const MODES = [ 'timeout', 'nxdomain', 'servfail', 'slow' ];
const VARIANTS = [ 'default', 'no_dns', 'no_dhcp' ];
const MAX_DOMAINS = 32;
const MAX_PENDING = 256;
const UPSTREAM_TIMEOUT_MS = 5000;

let cfg = null;
let lsock = null, lhandle = null;
let active = [];       // rules the responder serves, newest first
let pending = 0;
let stats = { queries: 0, answered_fault: 0, dropped: 0, delayed: 0, passed: 0 };

export function counters() { return { listening: lsock != null, pending, ...stats }; }

// xorshift32, seeded from the kernel. Good enough to decide which lookups fail; not for secrets.
let rng = 0;
function urandom32() {
	let b = readfile('/dev/urandom', 4) ?? '';
	let v = 0;
	for (let i = 0; i < length(b); i++) v = (v << 8) | ord(b, i);
	return v & 0xffffffff;
}
function rand32() {
	if (!rng) rng = urandom32() || 0x9e3779b9;
	rng = (rng ^ (rng << 13)) & 0xffffffff;
	rng = rng ^ (rng >> 17);
	rng = (rng ^ (rng << 5)) & 0xffffffff;
	return rng;
}

// FNV-1a, 32 bit.
function fnv1a(str) {
	let h = 0x811c9dc5;
	for (let i = 0; i < length(str); i++) h = ((h ^ ord(str, i)) * 16777619) & 0xffffffff;
	return h;
}

export function init(c) { cfg = c; }

// ---- request validation ------------------------------------------------------------

function int_param(body, k, range, def, clamped) {
	if (body[k] == null) return [ def ];
	let r = V.number(body[k], k, range);
	if (type(r) == 'object') return r;
	if (r[1]) push(clamped, k);
	return [ int(r[0] + 0.5) ];
}

// POST /dns. Returns { rule, clamped } or an error object.
export function parse_dns(body) {
	let bad = V.only_keys(body, [ 'mode', 'delay_ms', 'domains', 'block_doh', 'fail_pct', 'sticky', 'target', 'duration_s', 'hold', 'label' ]);
	if (bad) return bad;
	if (body.mode == null) return V.err('missing_field', 'mode is required: ' + join(', ', MODES), 'mode');
	if (index(MODES, body.mode) < 0) return V.err('invalid_value', 'mode must be one of: ' + join(', ', MODES), 'mode');
	let clamped = [];
	let delay = null;
	if (body.mode == 'slow') {
		let d = int_param(body, 'delay_ms', [ 1, 30000 ], 2000, clamped);
		if (type(d) == 'object') return d;
		delay = d[0];
	}
	else if (body.delay_ms != null) return V.err('invalid_value', 'delay_ms only applies to mode slow', 'delay_ms');
	let domains = null;
	if (body.domains != null) {
		if (type(body.domains) != 'array' || !length(body.domains) || length(body.domains) > MAX_DOMAINS)
			return V.err('invalid_value', sprintf('domains must be a list of 1 to %d domain names', MAX_DOMAINS), 'domains');
		domains = [];
		for (let i, d in body.domains) {
			let n = (type(d) == 'string') ? lc(replace(d, /\.$/, '')) : null;
			if (!V.is_domain(n)) return V.err('invalid_value', sprintf('domains[%d] is not a domain name', i), sprintf('domains[%d]', i));
			if (index(domains, n) < 0) push(domains, n);
		}
	}
	if (body.block_doh != null && type(body.block_doh) != 'bool') return V.err('invalid_type', 'block_doh must be true or false', 'block_doh');
	let fail_pct = null;
	if (body.fail_pct != null) {
		let f = int_param(body, 'fail_pct', [ 1, 99 ], null, clamped);
		if (type(f) == 'object') return f;
		fail_pct = f[0];
	}
	if (body.sticky != null && type(body.sticky) != 'bool') return V.err('invalid_type', 'sticky must be true or false', 'sticky');
	if (body.sticky === true && fail_pct == null) return V.err('invalid_value', 'sticky needs fail_pct (which share of names fails)', 'sticky');
	let t = V.target(body.target);
	if (t.error) return t;
	if (t.value.dest) return V.err('invalid_value', 'DNS faults target devices only; list names in domains', 'target.dest');
	let d = V.duration(body);
	if (d.error) return d;
	let lb = V.label(body);
	if (lb.error) return lb;
	let params = { mode: body.mode, delay_ms: delay, domains, block_doh: body.block_doh === true,
		fail_pct, sticky: fail_pct != null ? body.sticky === true : null };
	return { rule: { kind: 'dns', mode: body.mode, target: t.value, params, label: lb.value,
		dns_seed: sprintf('%08x', urandom32()), ...d.value },
		clamped: [ ...clamped, ...d.clamped ] };
}

// POST /outage with mode no_internet (F13). Returns { rule, clamped } or an error object.
export function parse_nointernet(body) {
	let bad = V.only_keys(body, [ 'mode', 'variant', 'target', 'duration_s', 'hold', 'label' ]);
	if (bad) return bad;
	let variant = body.variant ?? 'default';
	if (index(VARIANTS, variant) < 0) return V.err('invalid_value', 'variant must be one of: ' + join(', ', VARIANTS), 'variant');
	let t = V.target(body.target);
	if (t.error) return t;
	if (t.value.dest) return V.err('invalid_value', 'no_internet applies to devices, not destinations', 'target.dest');
	let d = V.duration(body);
	if (d.error) return d;
	let lb = V.label(body);
	if (lb.error) return lb;
	return { rule: { kind: 'outage', mode: 'no_internet', nointernet: true, target: t.value, params: { variant }, label: lb.value, ...d.value },
		clamped: d.clamped };
}

// ---- DNS wire format -------------------------------------------------------------------

// The question of a query: { name, end } (end = offset after QTYPE/QCLASS), or null if malformed.
function question(pkt) {
	let n = length(pkt);
	if (n < 17 || (ord(pkt, 2) & 0x80) || ord(pkt, 4) != 0 || ord(pkt, 5) != 1) return null;
	let i = 12, labels = [];
	while (true) {
		if (i >= n) return null;
		let l = ord(pkt, i);
		if (l == 0) { i++; break; }
		if (l > 63 || i + 1 + l > n || length(labels) > 127) return null;
		push(labels, lc(substr(pkt, i + 1, l)));
		i += 1 + l;
	}
	if (i + 4 > n) return null;
	return { name: join('.', labels), end: i + 4 };
}

// A response carrying only the question and the given response code (3 NXDOMAIN, 2 SERVFAIL).
function rcode_reply(pkt, q, rcode) {
	let b2 = 0x80 | (ord(pkt, 2) & 0x79);   // QR, opcode, RD
	return substr(pkt, 0, 2) + chr(b2, 0x80 | rcode, 0, 1, 0, 0, 0, 0, 0, 0) + substr(pkt, 12, q.end - 12);
}

function covers(domains, name) {
	for (let d in domains)
		if (name == d || (length(name) > length(d) && substr(name, length(name) - length(d) - 1) == '.' + d)) return true;
	return false;
}

// The rule that applies to this device and name, or null.
function decide(ip, name) {
	for (let r in active) {
		if (r.devices != null && index(r.devices, ip) < 0) continue;
		if (r.block_doh && covers(DnsEngine.doh_list().domains, name)) return { mode: 'nxdomain', id: r.id };
		if (r.domains != null && !covers(r.domains, name)) continue;
		if (r.fail_pct != null) {
			let roll = r.sticky ? fnv1a(r.seed + '\n' + name) % 100 : rand32() % 100;
			if (roll >= r.fail_pct) return { mode: 'pass', id: r.id };   // this lookup is answered normally
		}
		return r;
	}
	return null;
}

// ---- passing queries to dnsmasq ------------------------------------------------------------

function pass(pkt, peer) {
	if (pending >= MAX_PENDING || !lsock) { stats.dropped++; return; }
	let s = socket.create(socket.AF_INET, socket.SOCK_DGRAM | socket.SOCK_NONBLOCK | socket.SOCK_CLOEXEC);
	if (!s) return;
	if (!s.connect({ address: cfg.lan_ip, port: 53 }) || s.send(pkt) == null) { s.close(); return; }
	pending++;
	let h = null, t = null, done = false;
	let finish = () => {
		if (done) return;
		done = true;
		h?.delete(); t?.cancel(); s.close(); pending--;
	};
	h = uloop.handle(s, () => {
		let d = s.recv(65535);
		if (d != null && length(d) && lsock) lsock.send(d, 0, peer);
		finish();
	}, uloop.ULOOP_READ);
	t = uloop.timer(UPSTREAM_TIMEOUT_MS, finish);
	stats.passed++;
}

function on_query(pkt, peer) {
	stats.queries++;
	let q = question(pkt);
	if (!q) { pass(pkt, peer); return; }     // not a plain query: dnsmasq decides
	let r = decide(peer.address, q.name);
	if (!r || r.mode == 'pass') { pass(pkt, peer); return; }
	if (r.mode == 'nxdomain' || r.mode == 'servfail') {
		lsock.send(rcode_reply(pkt, q, r.mode == 'nxdomain' ? 3 : 2), 0, peer);
		stats.answered_fault++;
	}
	else if (r.mode == 'timeout')
		stats.dropped++;
	else if (r.mode == 'slow') {
		stats.delayed++;
		uloop.timer(r.delay_ms, () => pass(pkt, peer));
	}
}

function on_readable() {
	for (let i = 0; i < 64 && lsock; i++) {
		let peer = {};
		let d = lsock.recv(65535, 0, peer);
		if (d == null || !length(d)) break;
		on_query(d, { address: peer.address, port: peer.port });
	}
}

let open_error = null;

// SOCK_CLOEXEC on every socket here: the controller forks shells (system/popen, background jobs). Without it a
// long-lived child inherits the listener and keeps 5354 bound after the controller closes it, so the next
// DNS fault fails with "Address in use" (seen on the rig).

function open() {
	if (lsock) return true;
	let s = socket.create(socket.AF_INET, socket.SOCK_DGRAM | socket.SOCK_NONBLOCK | socket.SOCK_CLOEXEC);
	if (!s) { open_error = socket.error(); return false; }
	if (!s.bind({ address: cfg.lan_ip, port: DnsEngine.port() })) {
		open_error = socket.error();     // read before close(), which resets it
		s.close();
		return false;
	}
	lsock = s;
	lhandle = uloop.handle(lsock, on_readable, uloop.ULOOP_READ);
	return true;
}

function close() {
	if (lhandle) { lhandle.delete(); lhandle = null; }
	if (lsock) { lsock.close(); lsock = null; }
}

// rules: the controller's DNS entries (see engine/dns.uc), any order. Starts or stops the responder.
// Returns null, or an error string if the responder can't listen.
let redirect_sig = sprintf('%J', []);

export function update(rules) {
	active = sort(filter(rules ?? [], (r) => DnsEngine.needs_responder(r)), (a, b) => b.seq - a.seq);
	// The redirect is NAT, decided once per flow: a client reusing a source port would keep its old path
	// (around a new fault, or into a closed responder after reset). Forget the DNS flows when it changes.
	let sig = sprintf('%J', map(active, (r) => [ r.id, r.devices ]));
	if (sig != redirect_sig) {
		system('conntrack -D -f ipv4 -p udp --dport 53 >/dev/null 2>&1');
		redirect_sig = sig;
	}
	if (!length(active)) { close(); return null; }
	return open() ? null : sprintf('cannot listen on %s:%d/udp: %s', cfg.lan_ip, DnsEngine.port(), open_error ?? '?');
}

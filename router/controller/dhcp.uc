// netsim DHCP control: F33 IP rotation and F34 reserved IPs.
//
// Reservations are configuration, not active state, so they persist (S5 allows it): `config host`
// sections in /etc/config/dhcp tagged `option netsim '1'`. netsim only ever edits or deletes sections
// carrying that tag, so uninstalling removes exactly those (netsim-uninstall, S7). Changes go through a
// private uci delta directory, so a user's own uncommitted dhcp changes are never committed by netsim.
//
// Rotation is runtime only (engine/dhcp.uc): every step gives each target device a new free address
// from the LAN pool as a dhcp-host entry with a 2-minute lease. dnsmasq NAKs the device's next renewal
// and hands out the new address. A device holding a long lease notices at its next renewal (T1, half
// the lease) or when it reconnects; after that its lease is 2 minutes, so later steps land within ~60 s.
// When the rule ends the entries go and the normal pool and lease time apply from the next renewal.

import * as uloop from 'uloop';
import { cursor } from 'uci';
import { readfile, mkdir } from 'fs';
import * as V from 'netsim.validate';

const UCI_SAVEDIR = '/tmp/netsim/uci';
const LEASE_FILE = '/tmp/dhcp.leases';
const ROTATE_LEASE_S = 120;     // dnsmasq's minimum lease time
const MAX_RESERVATIONS = 128;

let ctx = null;      // { conn, cfg, log(source, action, extra), rules(), reconcile(), now() }
let timer = null;

export function init(c) { ctx = c; }

// ---- addresses ------------------------------------------------------------------------

function ip_num(ip) { let o = split(ip, '.'); return ((+o[0]) << 24) | ((+o[1]) << 16) | ((+o[2]) << 8) | (+o[3]); }
function num_ip(n) { return sprintf('%d.%d.%d.%d', (n >> 24) & 255, (n >> 16) & 255, (n >> 8) & 255, n & 255); }

function rand_int(n) {
	let b = readfile('/dev/urandom', 4);
	return (((ord(b, 0) << 24) | (ord(b, 1) << 16) | (ord(b, 2) << 8) | ord(b, 3)) & 0x7fffffff) % n;
}

function lan_iface() { return cursor().get('netsim', 'main', 'lan_iface') ?? 'lan'; }

// The LAN subnet: { ip, bits, net, bcast } (numbers), from netifd.
function subnet() {
	let st = ctx.conn?.call(sprintf('network.interface.%s', lan_iface()), 'status', {});
	let a = st?.['ipv4-address']?.[0];
	let ip = V.is_ipv4(a?.address) ? a.address : ctx.cfg.lan_ip;
	let bits = (type(a?.mask) == 'int' && a.mask >= 8 && a.mask <= 30) ? a.mask : 24;
	let mask = (0xffffffff << (32 - bits)) & 0xffffffff;
	let net = ip_num(ip) & mask;
	return { ip, bits, net, bcast: net | (~mask & 0xffffffff) };
}

// The DHCP pool as dnsmasq gets it from /etc/config/dhcp: start/limit are offsets in the subnet.
function pool() {
	let c = cursor(), sn = subnet(), sec = null;
	c.foreach('dhcp', 'dhcp', (s) => { if (sec == null && s.interface == lan_iface() && s.ignore != '1') sec = s; });
	let start = int(+(sec?.start ?? 100)), limit = int(+(sec?.limit ?? 150));
	let first = sn.net + start, last = first + limit - 1;
	if (last >= sn.bcast) last = sn.bcast - 1;
	return { first, last, leasetime: sec?.leasetime ?? '12h', sn, configured: sec != null };
}

function leases() {
	let out = [];
	for (let l in split(readfile(LEASE_FILE) ?? '', '\n')) {
		let f = split(l, ' ');
		if (length(f) >= 4 && V.is_mac(f[1]) && V.is_ipv4(f[2]))
			push(out, { mac: lc(f[1]), ip: f[2], hostname: (f[3] == '*') ? null : f[3], expires: +f[0] });
	}
	return out;
}

function iso(s) {
	if (!s) return null;
	let t = gmtime(s);
	return sprintf('%04d-%02d-%02dT%02d:%02d:%02dZ', t.year, t.mon, t.mday, t.hour, t.min, t.sec);
}

// ---- reservations (F34) ------------------------------------------------------------------

function macs_of(s) {
	let m = s.mac;
	if (m == null) return [];
	return map(filter(type(m) == 'array' ? m : split(m, /\s+/), (x) => V.is_mac(x)), lc);
}

function hosts() {
	let out = [];
	cursor().foreach('dhcp', 'host', (s) => push(out, { sid: s['.name'], macs: macs_of(s), ip: s.ip, name: s.name ?? null, netsim: s.netsim == '1' }));
	return out;
}

export function reservations() {
	return map(filter(hosts(), (h) => h.netsim), (h) => ({ mac: h.macs[0], ip: h.ip, name: h.name }));
}

function reserved_macs() {
	let m = {};
	for (let h in hosts()) for (let x in h.macs) m[x] = h.ip ?? true;
	return m;
}

// A private uci delta dir, so nobody else's uncommitted dhcp changes get committed. /tmp/netsim may not
// exist yet on a freshly started controller; uci does not create parents.
function uci_cursor() {
	mkdir('/tmp/netsim');
	mkdir(UCI_SAVEDIR);
	return cursor(null, UCI_SAVEDIR);
}

function dnsmasq_reload() { system('/etc/init.d/dnsmasq reload >/dev/null 2>&1'); }

function path_mac(seg) {
	let mac = lc(replace(seg ?? '', /%3[aA]/g, ':'));
	return V.is_mac(mac) ? mac : null;
}

const HOSTNAME = /^[A-Za-z0-9]([A-Za-z0-9-]{0,30}[A-Za-z0-9])?$/;

export function put_reservation(mac_seg, body, source) {
	let mac = path_mac(mac_seg);
	if (!mac) return { status: 400, body: V.err('invalid_value', 'the path must end in a MAC address, e.g. /dhcp/reservations/aa:bb:cc:dd:ee:ff', 'mac') };
	if (hex(substr(mac, 0, 2)) & 1) return { status: 400, body: V.err('invalid_value', 'a multicast MAC address cannot be reserved', 'mac') };
	let bad = V.only_keys(body, [ 'ip', 'name' ]);
	if (bad) return { status: 400, body: bad };
	if (body.ip == null) return { status: 400, body: V.err('missing_field', 'ip is required', 'ip') };
	if (!V.is_ipv4(body.ip)) return { status: 400, body: V.err('invalid_value', 'ip must be an IPv4 address', 'ip') };
	if (body.name != null && (type(body.name) != 'string' || !match(body.name, HOSTNAME)))
		return { status: 400, body: V.err('invalid_value', 'name must be a host name: 1 to 32 letters, digits or hyphens, not starting or ending with a hyphen', 'name') };
	let sn = subnet(), n = ip_num(body.ip);
	if ((n & ~((1 << (32 - sn.bits)) - 1)) != sn.net || n == sn.net || n == sn.bcast)
		return { status: 400, body: V.err('invalid_value', sprintf('ip must be a host address inside the LAN subnet %s/%d', num_ip(sn.net), sn.bits), 'ip') };
	if (body.ip == sn.ip || body.ip == ctx.cfg.lan_ip)
		return { status: 409, body: V.err('conflict', 'ip is the router\'s own address', 'ip') };

	let mine = null;
	for (let h in hosts()) {
		let same_mac = index(h.macs, mac) >= 0;
		if (same_mac && !h.netsim)
			return { status: 409, body: V.err('conflict', 'this device already has a reservation that netsim did not create; change it in /etc/config/dhcp', 'mac') };
		if (same_mac) { mine = h; continue; }
		if (h.ip == body.ip)
			return { status: 409, body: V.err('conflict', sprintf('ip %s is already reserved for %s', body.ip, h.macs[0] ?? h.name ?? 'another host'), 'ip') };
	}
	let now = time();
	for (let l in leases())
		if (l.ip == body.ip && l.mac != mac && (l.expires == 0 || l.expires > now))
			return { status: 409, body: V.err('conflict', sprintf('ip %s is leased to %s right now', body.ip, l.mac), 'ip') };
	if (!mine && length(reservations()) >= MAX_RESERVATIONS)
		return { status: 409, body: V.err('too_many_reservations', sprintf('at most %d reservations', MAX_RESERVATIONS)) };

	let c = uci_cursor();
	c.load('dhcp');
	let sid = mine?.sid ?? c.add('dhcp', 'host');
	if (sid == null) return { status: 500, body: V.err('uci_error', 'cannot add a host section to /etc/config/dhcp: ' + (c.error() ?? '?')) };
	c.set('dhcp', sid, 'mac', mac);
	c.set('dhcp', sid, 'ip', body.ip);
	if (body.name != null) c.set('dhcp', sid, 'name', body.name);
	else c.delete('dhcp', sid, 'name');
	c.set('dhcp', sid, 'netsim', '1');
	if (!c.save('dhcp') || !c.commit('dhcp')) return { status: 500, body: V.err('uci_error', 'cannot save /etc/config/dhcp: ' + (c.error() ?? '?')) };
	dnsmasq_reload();
	let res = { mac, ip: body.ip, name: body.name ?? null };
	ctx.log(source, 'dhcp.reserve', { ...res, previous: mine ? { ip: mine.ip, name: mine.name } : null });
	return { status: 200, body: res };
}

export function delete_reservation(mac_seg, source) {
	let mac = path_mac(mac_seg);
	if (!mac) return { status: 400, body: V.err('invalid_value', 'the path must end in a MAC address, e.g. /dhcp/reservations/aa:bb:cc:dd:ee:ff', 'mac') };
	let found = filter(hosts(), (h) => index(h.macs, mac) >= 0);
	let mine = filter(found, (h) => h.netsim);
	if (!length(mine)) {
		if (length(found)) return { status: 409, body: V.err('conflict', 'this reservation was not created by netsim; change it in /etc/config/dhcp', 'mac') };
		return { status: 404, body: V.err('not_found', 'no reservation for ' + mac) };
	}
	let c = uci_cursor();
	c.load('dhcp');
	for (let h in mine) c.delete('dhcp', h.sid);
	if (!c.save('dhcp') || !c.commit('dhcp')) return { status: 500, body: V.err('uci_error', 'cannot save /etc/config/dhcp: ' + (c.error() ?? '?')) };
	dnsmasq_reload();
	ctx.log(source, 'dhcp.unreserve', { mac, ip: mine[0].ip, name: mine[0].name });
	return { status: 200, body: { mac, removed: true } };
}

// ---- rotation (F33) ----------------------------------------------------------------------

function rotate_rules() { return filter(values(ctx.rules()), (r) => r.kind == 'dhcp'); }

// The MACs a rotation applies to now. All devices = every device with a lease, except reserved ones.
function targets(r, ls) {
	let out = [];
	if (r.target.devices == null) {
		let resv = reserved_macs(), now = time();
		for (let l in ls) if (!resv[l.mac] && (l.expires == 0 || l.expires > now) && index(out, l.mac) < 0) push(out, l.mac);
		return out;
	}
	return r.target_macs;
}

// Give every target device a new free address in the pool. Returns the number moved.
function step(r) {
	let p = pool(), ls = leases();
	let used = {};
	used[p.sn.ip] = true;
	used[ctx.cfg.lan_ip] = true;
	for (let l in ls) used[l.ip] = true;
	for (let h in hosts()) if (h.ip) used[h.ip] = true;
	for (let o in rotate_rules()) for (let m, ip in (o.assign ?? {})) used[ip] = true;
	let size = p.last - p.first + 1;
	let moved = 0, full = [];
	for (let mac in targets(r, ls)) {
		let ip = null;
		for (let tries = 0; tries < 64 && size > 0; tries++) {
			let cand = num_ip(p.first + rand_int(size));
			if (!used[cand]) { ip = cand; break; }
		}
		if (ip == null)   // crowded pool: walk it
			for (let n = p.first; n <= p.last; n++) if (!used[num_ip(n)]) { ip = num_ip(n); break; }
		if (ip == null) { push(full, mac); continue; }
		used[ip] = true;
		r.assign[mac] = ip;
		moved++;
	}
	r.rotations++;
	r.last_rotation = ctx.now();
	r.params.assignments = r.assign;
	r.params.rotations = r.rotations;
	r.params.last_rotation_at = iso(int(r.last_rotation / 1000));
	return { moved, pool_full: length(full) ? full : null };
}

function tick() {
	timer = null;
	let list = rotate_rules();
	if (!length(list)) return;
	let t = ctx.now(), changed = false;
	for (let r in list) {
		if (r.params.every_s == null || t < r.last_rotation + r.params.every_s * 1000) continue;
		let s = step(r);
		ctx.log('controller', 'dhcp.rotate', { rule: r.id, moved: s.moved, assignments: r.assign, pool_full: s.pool_full, label: r.label });
		changed = true;
	}
	if (changed) ctx.reconcile();
	timer = uloop.timer(1000, tick);
}

function ensure_timer() { if (!timer) timer = uloop.timer(1000, tick); }

// POST /dhcp/rotate. Returns { rule, clamped, moved } or an error object. The first step runs now.
export function parse_rotate(body) {
	let bad = V.only_keys(body, [ 'target', 'every_s', 'duration_s', 'hold', 'label' ]);
	if (bad) return bad;
	let clamped = [];
	let every = null;
	if (body.every_s != null) {
		let e = V.number(body.every_s, 'every_s', [ 60, 3600 ]);
		if (type(e) == 'object') return e;
		if (e[1]) push(clamped, 'every_s');
		every = int(e[0] + 0.5);
	}
	let t = V.target(body.target);
	if (t.error) return t;
	if (t.value.dest) return V.err('invalid_value', 'IP rotation targets devices, not destinations', 'target.dest');
	let d = V.duration(body);
	if (d.error) return d;
	let lb = V.label(body);
	if (lb.error) return lb;
	// Devices given by IP are pinned to their MAC now: their IP is about to change.
	let macs = null;
	if (t.value.devices != null) {
		macs = [];
		let ls = leases();
		for (let i, dv in t.value.devices) {
			let m = V.is_mac(dv) ? dv : null;
			if (!m) for (let l in ls) if (l.ip == dv) m = l.mac;
			if (!m) return V.err('invalid_value', sprintf('target.devices[%d]: %s has no DHCP lease; give the device\'s MAC address', i, dv), sprintf('target.devices[%d]', i));
			if (index(macs, m) < 0) push(macs, m);
		}
	}
	let p = pool();
	if (!p.configured) return V.err('dhcp_off', 'no DHCP pool is configured for the LAN in /etc/config/dhcp');
	let r = { kind: 'dhcp', mode: 'rotate', target: t.value, target_macs: macs, label: lb.value, ...d.value, assign: {}, rotations: 0,
		params: { every_s: every, lease_s: ROTATE_LEASE_S, pool: num_ip(p.first) + '-' + num_ip(p.last) } };
	let s = step(r);
	ensure_timer();
	let warn = null;
	if (!s.moved) warn = 'no target device has a DHCP lease right now; devices are moved at the next rotation step';
	if (s.pool_full) warn = 'the pool has no free address for: ' + join(', ', s.pool_full);
	return { rule: r, clamped: [ ...clamped, ...d.clamped ], moved: s.moved, warning: warn };
}

// dhcp-host lines for the engine, from every active rotation.
export function host_lines(list) {
	let out = [];
	for (let r in list)
		for (let mac, ip in (r.assign ?? {})) push(out, sprintf('%s,%s,%dm', mac, ip, int(ROTATE_LEASE_S / 60)));
	return sort(out);
}

// ---- GET /dhcp --------------------------------------------------------------------------

export function view() {
	let p = pool(), resv = reserved_macs();
	return {
		interface: lan_iface(),
		subnet: sprintf('%s/%d', num_ip(p.sn.net), p.sn.bits),
		router: p.sn.ip,
		pool: { start: num_ip(p.first), end: num_ip(p.last), leasetime: p.leasetime, configured: p.configured },
		leases: map(leases(), (l) => ({ ...l, expires: iso(l.expires), reserved: resv[l.mac] != null })),
		reservations: reservations(),
		rotations: map(rotate_rules(), (r) => ({ rule: r.id, every_s: r.params.every_s, assignments: r.assign, rotations: r.rotations })),
	};
}

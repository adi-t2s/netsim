#!/usr/bin/env ucode
// netsimd: the netsim controller.
//
// Holds the desired state (active rules), validates every change, asks the engine to reconcile
// the kernel to it, runs auto-revert and outage timers, and keeps the event log.
// State lives in RAM only (S5). On start it clears any netsim kernel state (S4).
// Exposed on ubus as object `netsim` (methods `api` and `health`); the HTTP API calls it.

'use strict';

import * as uloop from 'uloop';
import * as ubus from 'ubus';
import { cursor } from 'uci';
import { readfile, popen } from 'fs';
import * as E from 'netsim.engine';
import * as V from 'netsim.validate';
import * as Presets from 'netsim.presets';
import * as Scenarios from 'netsim.scenarios';
import * as Dns from 'netsim.dnsctl';     // F12-F14 DNS faults, F13 no-internet (controller/dns.uc)
import * as Dhcp from 'netsim.dhcp';      // F33 IP rotation, F34 reserved IPs (controller/dhcp.uc)
import * as Wifi from 'netsim.wifi';      // F18 kick, F19 txpower, F31 Wi-Fi restart (controller/wifi.uc), hardware-pending
import * as Uplink from 'netsim.uplinkctl';   // F15-F17, F31 modem restart, F32 radio mode (controller/uplink.uc), hardware-pending
import * as Lookups from 'netsim.lookups';   // GET /lookups: names each device looked up (controller/lookups.uc)
import * as PowerCtl from 'netsim.powerctl';  // F35 turn off (controller/power.uc; bridge/switch/Wi-Fi in engine/power.uc)

const VERSION = '0.1.0';
const LOG_MAX = 1000;
const DOMAIN_REFRESH_MS = 60000;
const MAX_RULES = 64;
const MAX_NAMES = 256;
const HARDWARE_PENDING = { status: 'hardware-pending', note: 'implemented in phase 4, verified only on the real router' };

let cfg = null;
let conn = null;
let rules = {};
let next_id = 1;
let events = [];
let timer = null;
let names = {};   // device names by lower-case MAC, from /etc/config/netsim (configuration, not state)
let tick;   // defined below; schedule() and tick() call each other
let dry_run = false;   // scenario save/run checks: handlers validate, add_rule() applies nothing (see step_call)

// ---- time and helpers ----------------------------------------------------

function now_ms() { let c = clock(); return c[0] * 1000 + int(c[1] / 1000000); }

function iso(ms) {
	if (ms == null) return null;
	let t = gmtime(int(ms / 1000));
	return sprintf('%04d-%02d-%02dT%02d:%02d:%02d.%03dZ', t.year, t.mon, t.mday, t.hour, t.min, t.sec, ms % 1000);
}

function sqrt(x) {
	if (x <= 0) return 0;
	let r = x > 1 ? x : 1.0;
	for (let i = 0; i < 40; i++) r = (r + x / r) / 2;
	return r;
}

function rand01() {
	let b = readfile('/dev/urandom', 4);
	return ((ord(b, 0) << 24) | (ord(b, 1) << 16) | (ord(b, 2) << 8) | ord(b, 3)) / 4294967296.0;
}

function round3(x) { return int(x * 1000 + 0.5) / 1000.0; }

function log_event(source, action, extra) {
	push(events, { ts: iso(now_ms()), source, action, ...(extra ?? {}) });
	if (length(events) > LOG_MAX) splice(events, 0, length(events) - LOG_MAX);
}

function ok(body) { return { status: 200, body }; }
function fail(status, e) { return { status, body: e }; }

// ---- config ----------------------------------------------------------------

function probe_connmark(ifb) {
	let dev = 'nsprobe0';
	system([ 'ip', 'link', 'add', 'name', dev, 'type', 'ifb' ]);
	system([ 'tc', 'qdisc', 'add', 'dev', dev, 'handle', 'ffff:', 'ingress' ]);
	let rc = system([ 'tc', 'filter', 'add', 'dev', dev, 'parent', 'ffff:', 'protocol', 'all', 'prio', '1',
		'u32', 'match', 'u32', '0', '0', 'action', 'connmark' ]);
	system([ 'ip', 'link', 'del', dev ]);
	return rc == 0;
}

function load_config(lan_ip_arg) {
	let c = cursor();
	let g = (o, d) => c.get('netsim', 'main', o) ?? d;
	let devname = (v, d) => (type(v) == 'string' && match(v, /^[A-Za-z0-9_.-]{1,15}$/)) ? v : d;
	let port = (v, d) => { let n = +v; return (n >= 1 && n <= 65535) ? int(n) : d; };

	let conf = {
		lan_dev: devname(g('lan_dev'), 'br-lan'),
		ifb_dev: devname(g('ifb_dev'), 'ifb-netsim'),
		api_port: port(g('api_port'), 8080),
		link_kbit: (+g('link_kbit', 1000000) >= 1000) ? int(+g('link_kbit', 1000000)) : 1000000,
		lan_ip: V.is_ipv4(lan_ip_arg) ? lan_ip_arg : (V.is_ipv4(g('lan_ip')) ? g('lan_ip') : null),
	};
	let ex = [ conf.api_port ];
	let list = g('exempt_tcp_port', [ '22' ]);
	for (let p in (type(list) == 'array' ? list : [ list ])) {
		let n = port(p, null);
		if (n && index(ex, n) < 0) push(ex, n);
	}
	conf.exempt_tcp = ex;
	if (!conf.lan_ip) {
		let st = conn?.call(sprintf('network.interface.%s', g('lan_iface', 'lan')), 'status', {});
		let a = st?.['ipv4-address']?.[0]?.address;
		conf.lan_ip = V.is_ipv4(a) ? a : '192.168.1.1';
	}
	conf.has_connmark = probe_connmark(conf.ifb_dev);
	// br_netfilter (bridge traffic through the firewall) breaks IFB redirects from the bridge.
	conf.br_netfilter = trim(readfile('/proc/sys/net/bridge/bridge-nf-call-iptables') ?? '0') == '1';
	return conf;
}

// ---- devices ---------------------------------------------------------------

function read_lines(path) {
	let s = readfile(path);
	return s ? filter(split(s, '\n'), (l) => length(l)) : [];
}

function arp_table() {
	let out = [];
	let lines = read_lines('/proc/net/arp');
	for (let i = 1; i < length(lines); i++) {
		let f = filter(split(lines[i], /\s+/), (x) => length(x));
		if (length(f) >= 6 && f[5] == cfg.lan_dev && f[2] != '0x0' && f[3] != '00:00:00:00:00:00')
			push(out, { ip: f[0], mac: lc(f[3]) });
	}
	return out;
}

function leases() {
	let out = {};
	for (let l in read_lines('/tmp/dhcp.leases')) {
		let f = split(l, ' ');
		if (length(f) >= 4) out[lc(f[1])] = { ip: f[2], hostname: (f[3] == '*') ? null : f[3] };
	}
	return out;
}

function wireless_macs() {
	let macs = {};
	for (let obj in (conn.list() ?? [])) {
		if (!match(obj, /^hostapd\./)) continue;
		let r = conn.call(obj, 'get_clients', {});
		for (let mac in keys(r?.clients ?? {})) macs[lc(mac)] = true;
	}
	return macs;
}

function devices_list() {
	let arp = arp_table(), ls = leases(), wl = wireless_macs();
	let seen = {}, out = [];
	for (let a in arp) {
		seen[a.mac] = true;
		push(out, { ip: a.ip, mac: a.mac, hostname: ls[a.mac]?.hostname, connection: wl[a.mac] ? 'wireless' : 'wired' });
	}
	for (let mac, l in ls)
		if (!seen[mac]) push(out, { ip: l.ip, mac, hostname: l.hostname, connection: wl[mac] ? 'wireless' : 'wired', note: 'lease only, not seen recently' });
	for (let d in out) d.name = names[d.mac] ?? null;
	for (let d in out)
		d.rules = map(filter(values(rules), (r) => r.target.devices == null || index(r.target.devices, d.ip) >= 0 || index(r.target.devices, d.mac) >= 0), (r) => r.id);
	return out;
}

// Turn the target's device list (IPs and MACs) into IPv4 addresses. null means all devices.
function resolve_devices(list) {
	if (list == null) return { ips: null, unresolved: [] };
	let arp = arp_table(), ls = leases();
	let leased_to = {};
	for (let mac, l in ls) leased_to[l.ip] = mac;
	let ips = [], unresolved = [];
	for (let d in list) {
		if (V.is_ipv4(d)) { if (index(ips, d) < 0) push(ips, d); continue; }
		let found = false;
		// The DHCP lease first: it follows the device to a new address (F33). Then ARP (static IPs),
		// except addresses that are leased to another device now (an old, stale ARP entry).
		if (ls[d]?.ip) { if (index(ips, ls[d].ip) < 0) push(ips, ls[d].ip); found = true; }
		for (let a in arp)
			if (a.mac == d && (leased_to[a.ip] == null || leased_to[a.ip] == d)) { if (index(ips, a.ip) < 0) push(ips, a.ip); found = true; }
		if (!found) push(unresolved, d);
	}
	return { ips, unresolved };
}

// ---- device names ---------------------------------------------------------------
// Stored as `config device` sections (options mac, name) in /etc/config/netsim through the uci cursor.

function load_names() {
	let c = cursor(), out = {};
	c.foreach('netsim', 'device', (s) => {
		let mac = lc(s.mac ?? '');
		if (V.is_mac(mac) && type(V.text(s.name, 'name', 32, true)) == 'string') out[mac] = s.name;
	});
	return out;
}

// Set (name != null) or remove (name == null) the name of mac. Returns true if a section changed.
function store_name(mac, name) {
	let c = cursor(), found = [];
	c.foreach('netsim', 'device', (s) => { if (lc(s.mac ?? '') == mac) push(found, s['.name']); });
	if (name == null) {
		if (!length(found)) return false;
		for (let sid in found) c.delete('netsim', sid);
	}
	else {
		let sid = found[0] ?? c.add('netsim', 'device');
		for (let i = 1; i < length(found); i++) c.delete('netsim', found[i]);
		c.set('netsim', sid, 'mac', mac);
		c.set('netsim', sid, 'name', name);
	}
	c.save('netsim');
	c.commit('netsim');
	return true;
}

// IPv4 -> MAC for devices on the LAN (ARP first, then DHCP leases).
function ip_mac_map() {
	let m = {};
	for (let mac, l in leases()) if (l.ip) m[l.ip] = mac;
	for (let a in arp_table()) m[a.ip] = a.mac;
	return m;
}

// The names of a rule's target devices, keyed as given in the target (IP or MAC). null if none are named.
function device_names(r, ipmac) {
	let devs = r.target?.devices;
	if (devs == null || !length(keys(names))) return null;
	ipmac ??= ip_mac_map();
	let out = null;
	for (let d in devs) {
		let n = names[V.is_mac(d) ? d : ipmac[d]];
		if (n != null) { out ??= {}; out[d] = n; }
	}
	return out;
}

function put_device(mac_seg, body, source) {
	let mac = lc(replace(mac_seg, /%3[aA]/g, ':'));
	if (!V.is_mac(mac)) return fail(400, V.err('invalid_value', 'the path must end in a MAC address, e.g. /devices/aa:bb:cc:dd:ee:ff', 'mac'));
	let bad = V.only_keys(body, [ 'name' ]);
	if (bad) return fail(400, bad);
	if (body.name == null) return fail(400, V.err('missing_field', 'name is required', 'name'));
	let n = V.text(body.name, 'name', 32, true);
	if (type(n) == 'object') return fail(400, n);
	if (names[mac] == null && length(keys(names)) >= MAX_NAMES)
		return fail(409, V.err('too_many_names', sprintf('at most %d devices can be named; remove some names first', MAX_NAMES)));
	let previous = names[mac] ?? null;
	store_name(mac, n);
	names[mac] = n;
	log_event(source, 'device.name', { mac, name: n, previous });
	return ok({ mac, name: n });
}

function delete_device(mac_seg, source) {
	let mac = lc(replace(mac_seg, /%3[aA]/g, ':'));
	if (!V.is_mac(mac)) return fail(400, V.err('invalid_value', 'the path must end in a MAC address, e.g. /devices/aa:bb:cc:dd:ee:ff', 'mac'));
	let previous = names[mac];
	let changed = store_name(mac, null);
	if (previous == null && !changed) return fail(404, V.err('not_found', 'device ' + mac + ' has no name'));
	delete names[mac];
	log_event(source, 'device.name', { mac, name: null, previous: previous ?? null });
	return ok({ mac, name: null });
}

// ---- domains -----------------------------------------------------------------

function resolve_domain(name) {
	// name passed V.is_domain(): only [a-z0-9.-], safe on a command line.
	let p = popen('nslookup ' + name + ' 127.0.0.1 2>/dev/null', 'r');
	if (!p) return [];
	let out = p.read('all') ?? '';
	p.close();
	let ips = [], after_name = false;
	for (let l in split(out, '\n')) {
		if (match(l, /^Name:/)) { after_name = true; continue; }
		let m = after_name ? match(l, /^Address:?\s*([0-9.]+)\s*$/) : null;
		if (m && V.is_ipv4(m[1]) && index(ips, m[1]) < 0) push(ips, m[1]);
	}
	return sort(ips);
}

// ---- rule model ----------------------------------------------------------------

// Turn user-level condition values into per-direction values.
// latency_ms is added round-trip time, split evenly. jitter applies per direction.
// loss_pct is the loss an app sees on a round trip: each direction drops 1 - sqrt(1 - loss).
function normalize(p) {
	let lat = p.latency_ms ?? 0;
	let jit = p.jitter_ms ?? 0;
	let L = p.loss_pct ?? 0;
	// 7 decimals: loss as small as 0.0001 % round trip still reaches netem (its probability is a u32).
	let per_dir = (L >= 100) ? 100 : int((1 - sqrt(1 - L / 100.0)) * 1e9 + 0.5) / 1e7;
	return {
		down_kbit: p.down_kbit ?? 0,
		up_kbit: p.up_kbit ?? 0,
		latency_ms: p.latency_ms ?? ((p.down_latency_ms ?? 0) + (p.up_latency_ms ?? 0)),
		down_latency_ms: p.down_latency_ms ?? lat / 2.0,
		up_latency_ms: p.up_latency_ms ?? lat / 2.0,
		jitter_ms: jit,
		down_jitter_ms: p.down_jitter_ms ?? jit,
		up_jitter_ms: p.up_jitter_ms ?? jit,
		jitter_corr_pct: p.jitter_corr_pct ?? 0,
		loss_pct: L,
		down_loss_pct: p.down_loss_pct ?? per_dir,
		up_loss_pct: p.up_loss_pct ?? per_dir,
		loss_mode: p.loss_mode ?? 'random',
		burst_len: p.burst_len ?? 3,
		corrupt_pct: p.corrupt_pct ?? 0,
		duplicate_pct: p.duplicate_pct ?? 0,
		reorder_pct: p.reorder_pct ?? 0,
		delay_dist: p.delay_dist ?? 'uniform',
		ber: p.ber ?? 0,
	};
}

function direction(a, d) {
	return {
		kbit: a[d + '_kbit'], delay_ms: a[d + '_latency_ms'], jitter_ms: a[d + '_jitter_ms'],
		jitter_corr_pct: a.jitter_corr_pct, loss_pct: a[d + '_loss_pct'], loss_mode: a.loss_mode,
		burst_len: a.burst_len, corrupt_pct: a.corrupt_pct, duplicate_pct: a.duplicate_pct, reorder_pct: a.reorder_pct,
		delay_dist: a.delay_dist, ber: a.ber,
	};
}

function rule_num(r) { return +substr(r.id, 2); }

// Is this rule currently dropping traffic (outage in its "down" phase)?
function is_dropping(r) {
	return r.kind == 'outage' && (r.mode == 'drop' || r.mode == 'large_packets' || ((r.mode == 'flap' || r.mode == 'random') && r.phase == 'down'));
}

function shapes_traffic(r) {
	return r.kind == 'conditions' || (r.kind == 'outage' && r.mode == 'brownout');
}

// Build the engine's input from the active rules.
function effective() {
	let eff = { active: false, shapes: [], drops: [], blocks: [], kills: [], sets: {}, dns: [], dhcp_hosts: [], power: null };
	let list = sort(values(rules), (a, b) => rule_num(a) - rule_num(b));
	let rotations = [];
	for (let r in list) {
		if (r.kind == 'wifi') continue;   // radio-side only (Wifi.update in reconcile); no tc/nft, IPv6 untouched
		if (r.kind == 'uplink') continue; // netifd/modem only (Uplink.update in reconcile); no tc/nft
		eff.active = true;
		if (r.kind == 'dhcp') { push(rotations, r); continue; }   // F33: dnsmasq entries, no nft/tc
		if (r.kind == 'power') { eff.power = PowerCtl.effective(r); continue; }   // F35: bridge table, switch, Wi-Fi
		let dv = resolve_devices(r.target.devices);
		r.unresolved_devices = length(dv.unresolved) ? dv.unresolved : null;
		if (dv.ips != null && !length(dv.ips)) continue;   // its devices are not on the network right now

		if (r.kind == 'dns' || r.nointernet) {   // F12-F14, F13: engine/dns.uc and the responder
			let macs = null;
			if (r.nointernet && r.params.variant == 'no_dhcp' && r.target.devices != null) {
				let ipmac = ip_mac_map();
				macs = [];
				for (let d in r.target.devices) {
					let m = V.is_mac(d) ? d : ipmac[d];
					if (m && index(macs, m) < 0) push(macs, m);
				}
			}
			push(eff.dns, { id: r.id, seq: rule_num(r), kind: r.nointernet ? 'nointernet' : 'dns', mode: r.mode,
				devices: dv.ips, macs, domains: r.params.domains, block_doh: r.params.block_doh,
				delay_ms: r.params.delay_ms, variant: r.params.variant,
				fail_pct: r.params.fail_pct, sticky: r.params.sticky, seed: r.dns_seed });
			continue;
		}

		let dest = r.kind == 'block' ? r.dest : r.target.dest;
		let edest = null;
		if (dest?.ip) edest = { cidrs: [ dest.ip + '/32' ] };
		else if (dest?.cidr) edest = { cidrs: [ dest.cidr ] };
		else if (dest?.domain) {
			let set = 'd' + rule_num(r);
			eff.sets[set] = r.resolved ?? [];
			edest = { set };
		}
		if (edest && r.kind == 'block') { edest.port = r.port; edest.proto = r.proto; }

		if (shapes_traffic(r))
			push(eff.shapes, { id: r.id, seq: rule_num(r), devices: dv.ips, dest_cidrs: edest?.cidrs, dest_set: edest?.set,
				spec: (dv.ips ? 2 : 0) + (edest ? 1 : 0), down: direction(r.applied, 'down'), up: direction(r.applied, 'up') });
		else if (is_dropping(r))
			push(eff.drops, { id: r.id, devices: dv.ips, dest: edest, max_bytes: r.params?.max_bytes });
		else if (r.kind == 'block' && r.mode == 'kill_established')
			push(eff.kills, { id: r.id, devices: dv.ips, dest: edest });
		else if (r.kind == 'block' && r.phase == 'up')
			continue;   // on/off block, in its reachable phase
		else if (r.kind == 'block')
			push(eff.blocks, { id: r.id, devices: dv.ips, dest: edest, mode: r.mode });
	}
	// Most specific target first (device + destination > device > destination > all), newest first on ties.
	eff.shapes = sort(eff.shapes, (a, b) => (b.spec - a.spec) || (b.seq - a.seq));
	for (let i, s in eff.shapes) {
		s.minor = 0x10 + i;
		if (s.dest_set) s.mark = (i + 1) << 16;
	}
	eff.dhcp_hosts = Dhcp.host_lines(rotations);
	return eff;
}

function reconcile() {
	let eff = effective();
	let r = E.apply(cfg, eff);
	let de = Dns.update(eff.dns);   // start, update or stop the DNS fault responder
	if (de && r.ok) r = { ok: false, where: 'dns responder', error: de };
	let we = Wifi.update(values(rules));   // txpower overrides, bans of ended kick rules
	if (we && r.ok) r = { ok: false, where: 'wifi', error: we };
	let ue = Uplink.update(rules);   // interfaces netsim holds down, modem radio and mode
	if (ue && r.ok) r = { ok: false, where: 'uplink', error: ue };
	return { r, eff };
}

// ---- conntrack marking for kill_established (F11) ------------------------------------

function ip_num(ip) { let o = split(ip, '.'); return ((+o[0]) << 24) | ((+o[1]) << 16) | ((+o[2]) << 8) | (+o[3]); }
function in_cidr(ip, cidr) {
	let [ net, bits ] = split(cidr, '/');
	bits = +bits;
	let mask = bits ? ((0xffffffff << (32 - bits)) & 0xffffffff) : 0;
	return (ip_num(ip) & mask) == (ip_num(net) & mask);
}

function local_ips() {
	let out = {};
	let p = popen('ip -4 -o addr show 2>/dev/null', 'r');
	if (!p) return out;
	for (let l in split(p.read('all') ?? '', '\n')) {
		let m = match(l, /inet ([0-9.]+)\//);
		if (m) out[m[1]] = true;
	}
	p.close();
	return out;
}

// Mark the target's open connections to the rule's destination with KILL_BIT; nft then resets them.
// Returns the number of live flows that were newly marked. Connections to or from the router itself
// (API, panel, SSH, DNS) are never counted or marked (S1); they are not forwarded anyway.
function mark_existing_flows(r) {
	let dv = resolve_devices(r.target.devices);
	if (dv.ips != null && !length(dv.ips)) return 0;
	let dests = r.dest.ip ? [ r.dest.ip + '/32' ] : r.dest.cidr ? [ r.dest.cidr ] : map(r.resolved ?? [], (x) => x + '/32');
	let any_dest = length(filter(dests, (c) => match(c, /\/0$/))) > 0;
	let local = local_ips();
	let p = popen('conntrack -L -f ipv4 2>/dev/null', 'r');
	if (!p) return 0;
	let pairs = {}, n = 0;
	for (let l in split(p.read('all') ?? '', '\n')) {
		let s = match(l, /src=([0-9.]+) dst=([0-9.]+)/);
		if (!s || local[s[1]] || local[s[2]]) continue;
		if (dv.ips != null && index(dv.ips, s[1]) < 0) continue;
		let hit = false;
		for (let c in dests) if (in_cidr(s[2], c)) { hit = true; break; }
		if (!hit) continue;
		let mk = match(l, /mark=([0-9]+)/);
		if (mk && (int(mk[1]) & E.KILL_BIT)) continue;           // already cut
		let st = match(l, /^tcp +[0-9]+ +[0-9]+ +([A-Z_]+)/);
		if (st && (st[1] == 'TIME_WAIT' || st[1] == 'CLOSE')) continue;   // finished or already reset
		// Every destination: one update per device, not per pair (a busy LAN has many pairs).
		pairs[any_dest ? s[1] : s[1] + ' ' + s[2]] = [ s[1], any_dest ? null : s[2] ];
		n++;
	}
	p.close();
	// A per-device update also marks that device's flows to the router itself; harmless, as kill rules
	// are in the forward chain only.
	let m = sprintf('0x%x/0x%x', E.KILL_BIT, E.KILL_BIT);
	// conntrack -U prints every updated flow and a count; keep that out of the system log. The addresses
	// matched [0-9.]+ above and m is built here, so the command line holds nothing from a request (S10).
	for (let k, pr in pairs)
		system(sprintf('conntrack -U -f ipv4 -s %s%s -m %s >/dev/null 2>&1', pr[0], pr[1] ? ' -d ' + pr[1] : '', m));
	return n;
}

// ---- timers (S3) ----------------------------------------------------------------

function next_event(r) {
	let t = [ r.expires_at, r.phase_until, r.refresh_at, r.cut_at ];
	let m = null;
	for (let x in t) if (x != null && (m == null || x < m)) m = x;
	return m;
}

// MAC targets follow the device (F33): while a rule names a device by MAC, re-resolve every 2 s and
// re-apply the rules when its address changes (new lease after an IP rotation, or ARP).
let watch_timer = null, watch_sig = null;

function mac_targets() {
	for (let id, r in rules)
		for (let d in (r.target.devices ?? [])) if (V.is_mac(d)) return true;
	return false;
}

function watch_resolved() {
	let s = {};
	for (let id, r in rules) if (r.target.devices != null && r.kind != 'dhcp') s[id] = resolve_devices(r.target.devices).ips;
	return s;
}

function watch() {
	watch_timer = null;
	if (!mac_targets()) { watch_sig = null; return; }
	let now = watch_resolved(), moved = null;
	// Only rules seen last time count: a rule added since then is not a move.
	for (let id, ips in now)
		if (watch_sig?.[id] != null && sprintf('%J', ips) != sprintf('%J', watch_sig[id])) { moved ??= {}; moved[id] = ips; }
	if (moved) {
		let { r } = reconcile();
		log_event('controller', 'device.moved', { resolved: moved });
		if (!r.ok) log_event('controller', 'engine.error', { where: r.where, error: r.error });
	}
	watch_sig = now;
	watch_timer = uloop.timer(2000, watch);
}

function schedule() {
	if (!watch_timer && mac_targets()) { watch_sig = watch_resolved(); watch_timer = uloop.timer(2000, watch); }
	if (timer) { timer.cancel(); timer = null; }
	let next = null;
	for (let id, r in rules) {
		let t = next_event(r);
		if (t != null && (next == null || t < next)) next = t;
	}
	if (next != null) {
		let wait = next - now_ms();
		timer = uloop.timer(wait > 0 ? wait : 1, tick);
	}
}

function advance_phase(r, t) {
	if (r.kind == 'power') PowerCtl.advance(r, t);   // off -> boot_lan -> boot_services
	else if (r.mode == 'flap' || (r.kind == 'block' && r.params?.up_s != null)) {
		r.phase = (r.phase == 'down') ? 'up' : 'down';
		r.phase_until = t + ((r.phase == 'down') ? r.params.down_s : r.params.up_s) * 1000;
	}
	else if (r.mode == 'random') {
		if (r.phase == 'up') {
			r.phase = 'down';
			r.phase_until = t + int((r.params.min_s + rand01() * (r.params.max_s - r.params.min_s)) * 1000);
		}
		else {
			r.phase = 'up';
			// Gaps are uniform in [0.2, 1.8] x the average interval, so the average rate is as requested.
			r.phase_until = t + int(r.params.avg_interval_s * (0.2 + 1.6 * rand01()) * 1000);
		}
	}
	// phase_until may lie past expires_at: the rule expires first. It is kept so a PATCH that
	// extends the rule continues the cycle.
}

tick = function() {
	timer = null;
	let t = now_ms(), changed = false;
	for (let id, r in rules) {
		if (r.expires_at != null && t >= r.expires_at) {
			delete rules[id];
			log_event('controller', 'rule.expired', { rule: id, kind: r.kind, mode: r.mode, label: r.label, device_names: device_names(r) });
			changed = true;
			continue;
		}
		if (r.phase_until != null && t >= r.phase_until) {
			advance_phase(r, t);
			log_event('controller', 'outage.phase', { rule: id, mode: r.mode, phase: r.phase, until: iso(r.phase_until) });
			changed = true;
		}
		if (r.refresh_at != null && t >= r.refresh_at) {
			let ips = resolve_domain(r.target.dest?.domain ?? r.dest?.domain);
			if (sprintf('%J', ips) != sprintf('%J', r.resolved)) {
				r.resolved = ips;
				log_event('controller', 'domain.resolved', { rule: id, ips });
				changed = true;
			}
			r.refresh_at = t + DOMAIN_REFRESH_MS;
		}
		if (r.cut_at != null && t >= r.cut_at) {
			// kill_established with repeat_every_s: cut the connections opened since the last cut.
			let n = mark_existing_flows(r);
			if (n > 0) log_event('controller', 'block.cut', { rule: id, flows_marked: n, label: r.label, device_names: device_names(r) });
			r.cut_at = t + r.params.repeat_every_s * 1000;
		}
	}
	if (changed) {
		let { r } = reconcile();
		if (!r.ok) log_event('controller', 'engine.error', { where: r.where, error: r.error });
	}
	schedule();
};

// ---- views ---------------------------------------------------------------------

function rule_view(r, t, ctr, ipmac) {
	return {
		id: r.id, kind: r.kind, mode: r.mode, source: r.source, preset: r.preset,
		created_at: iso(r.created_at), expires_at: iso(r.expires_at),
		remaining_s: (r.expires_at != null) ? round3((r.expires_at - t) / 1000.0) : null,
		hold: r.hold, target: r.view_target, applied: r.applied, params: r.params,
		phase: r.phase,
		phase_remaining_s: (r.phase_until != null && (r.expires_at == null || r.phase_until <= r.expires_at)) ? round3((r.phase_until - t) / 1000.0) : null,
		dest: r.view_dest, resolved: r.resolved, unresolved_devices: r.unresolved_devices,
		counters: ctr?.[r.id],
		label: r.label ?? null, device_names: device_names(r, ipmac),
	};
}

function status() {
	let t = now_ms();
	let eff = effective();
	let ctr = E.counters(cfg, eff);
	let list = sort(values(rules), (a, b) => rule_num(a) - rule_num(b));
	let ipmac = (length(list) && length(keys(names))) ? ip_mac_map() : {};
	return {
		version: VERSION,
		time: iso(t),
		active: length(list) > 0,
		rules: map(list, (r) => rule_view(r, t, ctr, ipmac)),
		control_counters: ctr.control,
		scenario: Scenarios.view(),
		uplink: Uplink.view(),   // { status: 'hardware-pending', selected, active, uplinks, ... }
		wifi: Wifi.view(),   // { status: 'hardware-pending', radios, ... }
		features: { domain_upload_shaping: cfg.has_connmark, ipv6_forwarding: eff.active ? 'disabled while rules are active' : 'normal',
			power: PowerCtl.features() },
		warnings: cfg.br_netfilter ? [ 'br_netfilter is active (net.bridge.bridge-nf-call-iptables=1): upload shaping will drop traffic. Set it to 0.' ] : [],
		config: { lan_dev: cfg.lan_dev, lan_ip: cfg.lan_ip, api_port: cfg.api_port },
	};
}

// ---- creating rules -------------------------------------------------------------------

function target_view(t) {
	let dest = t.dest ? (t.dest.ip ?? t.dest.cidr ?? t.dest.domain) : null;
	let v = { devices: t.devices ?? 'all' };
	if (dest) v.dest = dest;
	return v;
}

function add_rule(r, source, action, clamped) {
	if (dry_run) return ok({ dry_run: true, clamped });
	if (length(keys(rules)) >= MAX_RULES) return fail(409, V.err('too_many_rules', sprintf('at most %d rules can be active; remove some or reset', MAX_RULES)));
	let t = now_ms();
	r.id = 'r-' + next_id;
	r.source = source;
	r.created_at = t;
	r.expires_at = r.hold ? null : t + r.duration_s * 1000;
	r.view_target = target_view(r.target);
	let domain = r.target.dest?.domain ?? r.dest?.domain;
	if (domain) { r.resolved = resolve_domain(domain); r.refresh_at = t + DOMAIN_REFRESH_MS; }

	rules[r.id] = r;
	let { r: res } = reconcile();
	if (!res.ok) {
		delete rules[r.id];
		reconcile();
		log_event(source, 'engine.error', { where: res.where, error: res.error });
		return fail(500, V.err('engine_error', sprintf('%s rejected the configuration: %s', res.where, res.error)));
	}
	next_id++;
	let flows = null;
	if (r.kind == 'block' && r.mode == 'kill_established') {
		flows = mark_existing_flows(r);
		if (r.params.repeat_every_s != null) r.cut_at = now_ms() + r.params.repeat_every_s * 1000;
	}
	let dnames = device_names(r);

	log_event(source, action, { rule: r.id, mode: r.mode, preset: r.preset, applied: r.applied, params: r.params,
		target: r.view_target, dest: r.view_dest, expires_at: iso(r.expires_at), flows_marked: flows,
		label: r.label, device_names: dnames });
	schedule();
	let body = { id: r.id, applied: r.applied ?? r.params, target: r.view_target, expires_at: iso(r.expires_at), hold: r.hold,
		label: r.label, device_names: dnames, state: status() };
	if (length(clamped)) body.clamped = clamped;
	if (r.view_dest) body.dest = r.view_dest;
	if (r.resolved) body.resolved = r.resolved;
	if (flows != null) body.flows_marked = flows;
	if (r.unresolved_devices) body.warning = 'some devices are not on the network: ' + join(', ', r.unresolved_devices);
	if (domain && !length(r.resolved)) body.warning = 'the domain did not resolve; the rule has no effect until it does (re-checked every 60 s)';
	return ok(body);
}

const COND_ALLOW = [ 'preset', 'overrides', 'target', 'duration_s', 'hold', 'label' ];

function conditions_from(body, allow, base_preset) {
	let preset_name = body.preset ?? base_preset;
	let base = {};
	if (preset_name != null) {
		if (type(preset_name) != 'string') return V.err('invalid_type', 'preset must be a string', 'preset');
		let p = Presets.get(preset_name);
		if (!p) return V.err('unknown_preset', 'no preset named ' + preset_name, 'preset');
		for (let k, v in p) if (V.CONDITION_FIELDS[k] || k == 'loss_mode' || k == 'delay_dist') base[k] = v;
	}
	let clamped = [];
	if (body.overrides != null) {
		let o = V.conditions(body.overrides, 'overrides', null);
		if (o.error) return o;
		for (let k, v in o.value) if (k != 'description') base[k] = v;
		push(clamped, ...o.clamped);
	}
	let d = V.conditions(body, '', allow);
	if (d.error) return d;
	for (let k, v in d.value) if (k != 'description') base[k] = v;
	push(clamped, ...d.clamped);
	return { value: base, preset: preset_name, clamped };
}

function post_conditions(body, source) {
	let c = conditions_from(body, COND_ALLOW, null);
	if (c.error) return fail(400, c);
	if (body.preset == null && !length(keys(c.value))) return fail(400, V.err('missing_field', 'give a preset or at least one condition value', 'preset'));
	let t = V.target(body.target);
	if (t.error) return fail(400, t);
	let d = V.duration(body);
	if (d.error) return fail(400, d);
	let lb = V.label(body);
	if (lb.error) return fail(400, lb);
	return add_rule({ kind: 'conditions', preset: c.preset, applied: normalize(c.value), target: t.value, label: lb.value, ...d.value },
		source, 'conditions.apply', [ ...c.clamped, ...d.clamped ]);
}

function int_field(body, k, range, def, clamped) {
	if (body[k] == null) return [ def ];
	let r = V.number(body[k], k, range);
	if (type(r) == 'object') return r;
	if (r[1]) push(clamped, k);
	return [ r[0] ];
}

function post_outage(body, source) {
	let modes = [ 'drop', 'flap', 'brownout', 'random', 'large_packets' ];
	if (index(modes, body.mode) < 0) return fail(400, V.err('invalid_value', 'mode must be one of: ' + join(', ', modes), 'mode'));
	let common = [ 'mode', 'target', 'duration_s', 'hold', 'label' ];
	let extra = { drop: [], flap: [ 'up_s', 'down_s' ], random: [ 'min_s', 'max_s', 'avg_interval_s' ], brownout: [ 'overrides', 'preset' ], large_packets: [ 'max_bytes' ] }[body.mode];
	let bad = V.only_keys(body, [ ...common, ...extra ]);
	if (bad) return fail(400, bad);
	let t = V.target(body.target);
	if (t.error) return fail(400, t);
	let d = V.duration(body);
	if (d.error) return fail(400, d);
	let lb = V.label(body);
	if (lb.error) return fail(400, lb);
	let clamped = [ ...d.clamped ];
	let r = { kind: 'outage', mode: body.mode, target: t.value, label: lb.value, ...d.value };

	if (body.mode == 'brownout') {
		let c = conditions_from(body, [ ...common, 'preset', 'overrides' ], 'brownout');
		if (c.error) return fail(400, c);
		push(clamped, ...c.clamped);
		r.preset = c.preset;
		r.applied = normalize(c.value);
	}
	else if (body.mode == 'flap') {
		if (body.up_s == null || body.down_s == null) return fail(400, V.err('missing_field', 'flap needs up_s and down_s', body.up_s == null ? 'up_s' : 'down_s'));
		let up = int_field(body, 'up_s', [ 1, 3600 ], null, clamped); if (type(up) == 'object') return fail(400, up);
		let dn = int_field(body, 'down_s', [ 1, 3600 ], null, clamped); if (type(dn) == 'object') return fail(400, dn);
		r.params = { up_s: up[0], down_s: dn[0] };
		r.phase = 'down';
		r.phase_until = now_ms() + dn[0] * 1000;
	}
	else if (body.mode == 'random') {
		let mn = int_field(body, 'min_s', [ 1, 600 ], 2, clamped); if (type(mn) == 'object') return fail(400, mn);
		let mx = int_field(body, 'max_s', [ 1, 600 ], 15, clamped); if (type(mx) == 'object') return fail(400, mx);
		let av = int_field(body, 'avg_interval_s', [ 2, 3600 ], 60, clamped); if (type(av) == 'object') return fail(400, av);
		if (mn[0] > mx[0]) return fail(400, V.err('invalid_value', 'min_s must not be larger than max_s', 'min_s'));
		r.params = { min_s: mn[0], max_s: mx[0], avg_interval_s: av[0] };
		r.phase = 'up';
		r.phase_until = now_ms() + int(av[0] * (0.2 + 1.6 * rand01()) * 1000);
	}
	else if (body.mode == 'large_packets') {
		// Packets bigger than max_bytes vanish without an error (a path-MTU black hole): small requests work,
		// big downloads and uploads stall.
		let mb = int_field(body, 'max_bytes', [ 576, 1480 ], 1400, clamped); if (type(mb) == 'object') return fail(400, mb);
		r.params = { max_bytes: mb[0] };
	}
	else r.params = {};
	return add_rule(r, source, 'outage.start', clamped);
}

function post_block(body, source) {
	let bad = V.only_keys(body, [ 'dest', 'port', 'proto', 'mode', 'target', 'duration_s', 'hold', 'label', 'repeat_every_s', 'down_s', 'up_s' ]);
	if (bad) return fail(400, bad);
	if (body.dest == null) return fail(400, V.err('missing_field', 'dest is required: an IPv4 address, CIDR or domain', 'dest'));
	let dv = V.dest_value(body.dest, 'dest');
	if (dv.error) return fail(400, dv);
	let modes = [ 'blackhole', 'refuse', 'kill_established' ];
	let mode = body.mode ?? 'blackhole';
	if (index(modes, mode) < 0) return fail(400, V.err('invalid_value', 'mode must be one of: ' + join(', ', modes), 'mode'));
	let proto = body.proto ?? 'any';
	if (index([ 'tcp', 'udp', 'any' ], proto) < 0) return fail(400, V.err('invalid_value', 'proto must be tcp, udp or any', 'proto'));
	let port = null;
	if (body.port != null) {
		if (type(body.port) != 'int' || body.port < 1 || body.port > 65535) return fail(400, V.err('invalid_value', 'port must be a whole number from 1 to 65535', 'port'));
		port = body.port;
	}
	let t = V.target(body.target);
	if (t.error) return fail(400, t);
	if (t.value.dest) return fail(400, V.err('invalid_value', 'for /block, give the destination as dest, not target.dest', 'target.dest'));
	let d = V.duration(body);
	if (d.error) return fail(400, d);
	let lb = V.label(body);
	if (lb.error) return fail(400, lb);
	let clamped = [ ...d.clamped ];
	let view_dest = { dest: body.dest, port, proto };
	let params = { mode, ...view_dest };
	if (body.repeat_every_s != null) {
		if (mode != 'kill_established') return fail(400, V.err('invalid_value', 'repeat_every_s only applies to mode kill_established', 'repeat_every_s'));
		let rp = int_field(body, 'repeat_every_s', [ 5, 3600 ], null, clamped);
		if (type(rp) == 'object') return fail(400, rp);
		params.repeat_every_s = int(rp[0] + 0.5);
	}
	else if (mode == 'kill_established') params.repeat_every_s = null;
	// On and off: blocked for down_s, reachable for up_s, repeating (starts blocked).
	let phase = null, phase_until = null;
	if (body.down_s != null || body.up_s != null) {
		if (mode == 'kill_established') return fail(400, V.err('invalid_value', 'down_s and up_s apply to blackhole and refuse; use repeat_every_s with kill_established', body.down_s != null ? 'down_s' : 'up_s'));
		if (body.up_s == null || body.down_s == null) return fail(400, V.err('missing_field', 'on and off needs both down_s and up_s', body.up_s == null ? 'up_s' : 'down_s'));
		let dn = int_field(body, 'down_s', [ 1, 3600 ], null, clamped); if (type(dn) == 'object') return fail(400, dn);
		let up = int_field(body, 'up_s', [ 1, 3600 ], null, clamped); if (type(up) == 'object') return fail(400, up);
		params.down_s = dn[0];
		params.up_s = up[0];
		phase = 'down';
		phase_until = now_ms() + dn[0] * 1000;
	}
	return add_rule({ kind: 'block', mode, dest: dv.value, port, proto, target: t.value, view_dest, params, label: lb.value, phase, phase_until, ...d.value },
		source, 'block.start', clamped);
}

// PATCH /rules/{id}: new deadline now + duration_s, or no deadline with hold: true.
function patch_rule(id, body, source) {
	let r = rules[id];
	if (!r) return fail(404, V.err('not_found', 'no active rule ' + id));
	let bad = V.only_keys(body, [ 'duration_s', 'hold' ]);
	if (bad) return fail(400, bad);
	if (body.hold != null && type(body.hold) != 'bool') return fail(400, V.err('invalid_type', 'hold must be true or false', 'hold'));
	let clamped = [];
	if (body.hold === true) {
		if (body.duration_s != null) return fail(400, V.err('invalid_value', 'give either duration_s or hold: true, not both', 'duration_s'));
		r.hold = true;
		r.duration_s = null;
		r.expires_at = null;
	}
	else {
		if (body.duration_s == null) return fail(400, V.err('missing_field', 'give duration_s (1-3600) or hold: true', 'duration_s'));
		let n = V.number(body.duration_s, 'duration_s', [ 1, V.DURATION_MAX ]);
		if (type(n) == 'object') return fail(400, n);
		if (n[1]) push(clamped, 'duration_s');
		r.hold = false;
		r.duration_s = n[0];
		r.expires_at = now_ms() + int(n[0] * 1000);
	}
	if (r.kind == 'power') {   // off again for duration_s, then the boot; reconcile in case it was booting
		PowerCtl.on_patch(r, now_ms());
		let { r: res } = reconcile();
		if (!res.ok) log_event(source, 'engine.error', { where: res.where, error: res.error });
	}
	schedule();
	log_event(source, 'rule.extend', { rule: id, kind: r.kind, mode: r.mode, expires_at: iso(r.expires_at), hold: r.hold,
		duration_s: r.duration_s, label: r.label, device_names: device_names(r) });
	let res = { id, expires_at: iso(r.expires_at), hold: r.hold, state: status() };
	if (length(clamped)) res.clamped = clamped;
	return ok(res);
}

function reset(source) {
	Scenarios.on_reset(source);   // a reset stops the running scenario (never throws)
	rules = {};
	E.clear(cfg);
	Dns.update([]);   // stop the DNS fault responder
	Wifi.clear();     // lift bans, restore transmit power, bring up radios netsim took down
	Uplink.update({});   // bring uplinks back up, radio on, restore the modem's radio mode (async)
	schedule();
	log_event(source, 'reset', {});
	return ok({ reset: true, state: status() });
}

// ---- API routing ----------------------------------------------------------------------

// A rule built and validated by a feature module (dns.uc, dhcp.uc): { rule, clamped, warning? } or an error.
function post_parsed(p, source, action) {
	if (p.error) return fail(400, p);
	let res = add_rule(p.rule, source, action, p.clamped);
	if (res.status == 200 && p.warning && !res.body.warning) res.body.warning = p.warning;
	return res;
}

// /dhcp, /dhcp/reservations/{mac}, /dhcp/rotate (F33, F34; logic in dhcp.uc)
function dhcp_route(segs, method, body, source) {
	let n = length(segs);
	if (n == 1) return (method == 'GET') ? ok(Dhcp.view()) : fail(405, V.err('method_not_allowed', 'use GET for /dhcp'));
	if (n == 2 && segs[1] == 'rotate')
		return (method == 'POST') ? post_parsed(Dhcp.parse_rotate(body), source, 'dhcp.rotate_start') : fail(405, V.err('method_not_allowed', 'use POST for /dhcp/rotate'));
	if (n == 3 && segs[1] == 'reservations') {
		if (method == 'PUT') return dry_run ? ok({ dry_run: true }) : Dhcp.put_reservation(segs[2], body, source);
		if (method == 'DELETE') return dry_run ? ok({ dry_run: true }) : Dhcp.delete_reservation(segs[2], source);
		return fail(405, V.err('method_not_allowed', 'use PUT or DELETE for /dhcp/reservations/{mac}'));
	}
	return fail(404, V.err('not_found', 'no such endpoint: /' + join('/', segs)));
}

// POST /power (F35, logic in power.uc). "off" adds the power rule; "on" removes it at once (no boot).
// client: the requester's address from uhttpd; its device keeps the API (S1).
function power_route(body, source, client) {
	if (body.state == 'on') {
		let bad = V.only_keys(body, [ 'state' ]);
		if (bad) return fail(400, bad);
		let id = PowerCtl.active_id(rules);
		if (!id) return ok({ removed: null, state: status() });
		let r = rules[id];
		delete rules[id];
		let { r: res } = reconcile();
		schedule();
		log_event(source, 'rule.remove', { rule: id, kind: 'power', label: r.label });
		if (!res.ok) return fail(500, V.err('engine_error', res.error));
		return ok({ removed: id, state: status() });
	}
	if (dry_run) return fail(400, V.err('invalid_value', 'turn off is not a scenario step'));
	let p = PowerCtl.parse(body, client, rules);
	if (p.error) return fail(p.status ?? 400, { error: p.error });
	return post_parsed(p, source, 'power.off');
}

function not_impl(what, phase) {
	return fail(501, V.err('not_implemented', sprintf('%s arrives in phase %d', what, phase)));
}

function api(a) {
	let method = a.method ?? 'GET';
	let segs = filter(split(a.path ?? '/', '/'), (x) => length(x));
	let body = a.body ?? {};
	let source = index([ 'api', 'panel', 'mcp' ], a.source) >= 0 ? a.source : 'api';
	let route = join('/', segs);
	let allow = (m) => (method == m) ? null : fail(405, V.err('method_not_allowed', sprintf('use %s for /%s', m, route)));
	let e;

	switch (segs[0]) {
	case 'status':  return (e = allow('GET')) ?? ok(status());
	case 'devices':
		if (length(segs) == 1) return (e = allow('GET')) ?? ok({ devices: devices_list() });
		if (length(segs) == 2) {
			if (method == 'PUT') return put_device(segs[1], body, source);
			if (method == 'DELETE') return delete_device(segs[1], source);
			return fail(405, V.err('method_not_allowed', 'use PUT or DELETE for /devices/{mac}'));
		}
		break;
	case 'conditions': return (e = allow('POST')) ?? post_conditions(body, source);
	case 'outage':  return (e = allow('POST')) ?? (body.mode == 'no_internet' ? post_parsed(Dns.parse_nointernet(body), source, 'outage.start') : post_outage(body, source));
	case 'block':   return (e = allow('POST')) ?? post_block(body, source);
	case 'reset':   return (e = allow('POST')) ?? reset(source);
	case 'dns':     return (e = allow('POST')) ?? post_parsed(Dns.parse_dns(body), source, 'dns.start');
	case 'dhcp':    return dhcp_route(segs, method, body, source);
	case 'scenarios': return Scenarios.route(method, segs, body, source, a.client);
	case 'uplink':  return Uplink.route(method, segs, body, source);
	case 'wifi':    return Wifi.route(method, segs, body, source, a.client);   // client: S1 guard (requester's own link)
	case 'power':   return (e = allow('POST')) ?? power_route(body, source, a.client);
	case 'lookups':
		if (length(segs) != 1) break;
		if (method == 'DELETE') { Lookups.clear(); return ok({ cleared: true }); }
		if ((e = allow('GET'))) return e;
		let dev = a.query?.device;
		if (dev != null && !(type(dev) == 'string' && V.is_mac(lc(dev)))) return fail(400, V.err('invalid_value', 'device must be a MAC address', 'device'));
		return ok(Lookups.view(dev ? lc(dev) : null));

	case 'presets':
		if (length(segs) == 1) return (e = allow('GET')) ?? ok({ presets: Presets.all() });
		if (length(segs) == 2) {
			if (method == 'PUT') {
				let r = Presets.put(segs[1], body);
				if (r.error) return fail(r.error.code == 'conflict' ? 409 : 400, r);
				log_event(source, 'preset.save', { name: segs[1], params: r.value });
				return ok({ name: segs[1], preset: r.value, clamped: length(r.clamped) ? r.clamped : null });
			}
			if (method == 'DELETE') {
				let r = Presets.del(segs[1]);
				if (r.error) return fail(r.error.code == 'conflict' ? 409 : 404, r);
				log_event(source, 'preset.delete', { name: segs[1] });
				return ok({ deleted: segs[1] });
			}
			if (method == 'GET') {
				let p = Presets.get(segs[1]);
				return p ? ok({ name: segs[1], preset: p }) : fail(404, V.err('not_found', 'no preset named ' + segs[1]));
			}
			return fail(405, V.err('method_not_allowed', 'use GET, PUT or DELETE'));
		}
		break;

	case 'rules':
		if (length(segs) == 1) return (e = allow('GET')) ?? ok({ rules: status().rules });
		if (length(segs) == 2) {
			if (method == 'PATCH') return patch_rule(segs[1], body, source);
			if (method != 'DELETE') return fail(405, V.err('method_not_allowed', 'use PATCH or DELETE for /rules/{id}'));
			let r = rules[segs[1]];
			if (!r) return fail(404, V.err('not_found', 'no active rule ' + segs[1]));
			delete rules[segs[1]];
			let { r: res } = reconcile();
			schedule();
			log_event(source, 'rule.remove', { rule: segs[1], label: r.label, device_names: device_names(r) });
			if (!res.ok) return fail(500, V.err('engine_error', res.error));
			return ok({ removed: segs[1], state: status() });
		}
		break;

	case 'log':
		if ((e = allow('GET'))) return e;
		let since = a.query?.since;
		if (since != null && (type(since) != 'string' || !match(since, /^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d{1,3})?Z$/)))
			return fail(400, V.err('invalid_value', 'since must be an ISO 8601 UTC time, e.g. 2026-12-04T14:32:10.000Z', 'since'));
		return ok({ events: since ? filter(events, (ev) => ev.ts > since) : events });
	}
	return fail(404, V.err('not_found', 'no such endpoint: /' + route));
}

// ---- scenario steps (F24, logic in scenarios.uc) -----------------------------------------
// A step runs an API action through api() itself, so its body gets exactly the endpoint's validation.
// dry: validate only. add_rule() returns early when dry_run is set; a handler that changes anything before
// add_rule must return before that change when dry_run is set, and only then be marked dry_safe.
// Actions that aren't dry_safe are checked when their step runs (a failing step stops the scenario).
const STEP_ACTIONS = {
	conditions:  { method: 'POST', path: '/conditions',  dry_safe: true },
	outage:      { method: 'POST', path: '/outage',      dry_safe: true },
	block:       { method: 'POST', path: '/block',       dry_safe: true },
	dns:         { method: 'POST', path: '/dns',         dry_safe: true },
	dhcp_rotate: { method: 'POST', path: '/dhcp/rotate', dry_safe: true },
	uplink:      { method: 'POST', path: '/uplink',      dry_safe: true },
	// These act at once (or need the requester), so they are checked when their step runs.
	power:        { method: 'POST', path: '/power',         dry_safe: false },
	wifi_kick:    { method: 'POST', path: '/wifi/kick',     dry_safe: false },
	wifi_txpower: { method: 'POST', path: '/wifi/txpower',  dry_safe: false },
	wifi_restart: { method: 'POST', path: '/wifi/restart',  dry_safe: false },
};

function step_call(action, body, source, dry, client) {
	let a = STEP_ACTIONS[action];
	if (!a) return null;
	if (dry && !a.dry_safe) return ok({ dry_run: 'skipped' });
	dry_run = !!dry;
	let res;
	try { res = api({ method: a.method, path: a.path, body, source, client }); }
	catch (ex) { res = fail(500, V.err('internal_error', sprintf('%s', ex))); }
	dry_run = false;
	return res;
}

// ---- main ------------------------------------------------------------------------------

let lan_ip_arg = null;
for (let i = 0; i < length(ARGV); i++) if (ARGV[i] == '--lan-ip') lan_ip_arg = ARGV[i + 1];

uloop.init();
conn = ubus.connect();
if (!conn) die('netsimd: cannot connect to ubus\n');
cfg = load_config(lan_ip_arg);
PowerCtl.init({ cfg, conn, wifi: Wifi, arp: arp_table, wireless: wireless_macs, now: now_ms });   // before E.clear: it undoes a power-off (S4)
E.clear(cfg);   // S4: always start from a clean network
names = load_names();
Dns.init(cfg);
Dhcp.init({ conn, cfg, log: log_event, rules: () => rules, now: now_ms,
	reconcile: () => { let { r } = reconcile(); if (!r.ok) log_event('controller', 'engine.error', { where: r.where, error: r.error }); } });
Wifi.init({ conn, log: log_event, add_rule, rules: () => rules, now: now_ms, iso, status });
Wifi.clear();   // S4: undo what a dead controller left on the radios (markers in /tmp/netsim/wifi)
Uplink.init({ conn, log: log_event, add_rule, rules: () => rules, now: now_ms, iso, status, dry: () => dry_run,
	reconcile: () => { let { r } = reconcile(); if (!r.ok) log_event('controller', 'engine.error', { where: r.where, error: r.error }); } });   // S4/S5: undoes leftovers
Lookups.init({ ipmac: ip_mac_map, lan_ip: () => cfg.lan_ip, names: () => names, now: now_ms, iso, log: log_event });
Scenarios.init({
	call: step_call, actions: () => keys(STEP_ACTIONS), reset, status,
	remove_rule: (id, source) => api({ method: 'DELETE', path: '/rules/' + id, source }),
	has_rule: (id) => rules[id] != null, log: log_event, now: now_ms, iso,
});

conn.publish('netsim', {
	api: {
		args: { method: '', path: '', body: {}, query: {}, source: '', client: '' },
		call: function(req) {
			let res;
			dry_run = false;
			try { res = api(req.args); }
			catch (ex) {
				log_event('controller', 'internal.error', { error: sprintf('%s', ex) });
				res = fail(500, V.err('internal_error', sprintf('%s', ex)));
			}
			return res;
		}
	},
	health: {
		args: {},
		call: function(req) { return { ok: true, version: VERSION, rules: length(keys(rules)) }; }
	}
});

log_event('controller', 'controller.start', { version: VERSION, lan_dev: cfg.lan_dev, lan_ip: cfg.lan_ip, has_connmark: cfg.has_connmark });
uloop.run();

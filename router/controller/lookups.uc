// netsim recent lookups (GET /lookups): which names each LAN device has looked up lately, so a tester can
// pick a backend to block without knowing its address first.
//
// dnsmasq logs its queries to a file in /var/run/dnsmasq/ (the one place its ujail may write), turned on by a
// runtime snippet in its conf-dir. Nothing in /etc/config changes (S11) and /tmp is RAM, so a reboot or
// netsim-uninstall leaves dnsmasq as stock. The controller reads and empties that file every few seconds and
// keeps the last names per device in RAM only (S5). dnsmasq's other messages (DHCP and so on) are passed on
// to the system log, so `logread` still shows them.
//
// Data used: with log-queries=extra every answer line carries the query's serial and the asking device, so the
// controller learns which addresses each name gave that device. Conntrack's byte counters (nf_conntrack_acct)
// for that device's connections to those addresses are added to the name, so the panel can show the names
// that move the most data first. A connection is counted from the start once its address is known (so one
// opened before the lookup counts in full); data in the last few seconds of a connection may be missed. When names share an address
// (CDNs), the data goes to the name looked up most recently.
//
// Limits (documented): devices that use their own encrypted DNS (DoH/DoT) don't show; while a DNS fault rule
// is active, its target devices' queries go through netsim's responder and don't show either.
// Off with `option lookups '0'` in /etc/config/netsim.

import { readfile, writefile, stat, lsdir, popen, unlink } from 'fs';
import { cursor } from 'uci';
import * as uloop from 'uloop';
import { conf_dirs } from 'netsim.dhcp_runtime';

const SNIPPET = 'netsim-lookups.conf';
const LOG = '/var/run/dnsmasq/netsim-lookups.log';
const PER_DEVICE = 40;     // names kept per device
const MAX_DEVICES = 64;
const MAX_READ = 262144;   // bytes read per pass; the rest of a burst is dropped
const EVERY_MS = 3000;
const CT = '/proc/net/nf_conntrack';
const MAX_ADDRS = 256;     // address -> name entries kept per device
const MAX_CT_READ = 1048576;

let ctx = null, enabled = false, timer = null;
let seen = {};   // key (lower-case MAC, or IP when unknown) -> { ip, names: { name: { count, last, bytes } }, addrs: { ip: name } }
let queries = {}; // "serial client" -> queried name, to tie answer lines to their question
let flows = {};   // conntrack flow key -> bytes counted so far

function sh(cmd) {
	let p = popen(cmd + ' 2>&1', 'r');
	let out = p ? (p.read('all') ?? '') : '';
	let code = p ? p.close() : -1;
	return { code, out: trim(out) };
}

function uptime() {
	return +(split(readfile('/proc/uptime') ?? '0', ' ')[0]);
}

// Start times (seconds since boot, 10 ms resolution) of the running dnsmasq daemons (as engine/dhcp.uc).
function dnsmasq_starts() {
	let out = [];
	for (let pid in (lsdir('/proc') ?? [])) {
		if (!match(pid, /^\d+$/)) continue;
		let argv = split(readfile(`/proc/${pid}/cmdline`) ?? '', '\0');
		if (!match(argv[0] ?? '', /(^|\/)dnsmasq$/)) continue;
		let st = readfile(`/proc/${pid}/stat`);
		let rest = st ? split(substr(st, rindex(st, ')') + 2), ' ') : null;
		if (rest && length(rest) > 19) push(out, int(rest[19]) / 100.0);
	}
	return out;
}

// Restart dnsmasq by recreating its procd instance in the background (see engine/dhcp.uc for why not
// `/etc/init.d/dnsmasq restart`). Fixed command line, nothing from a request.
function restart_dnsmasq() {
	system('((ubus -t 5 call service delete \'{"name":"dnsmasq"}\'; /etc/init.d/dnsmasq start) >/dev/null 2>&1 </dev/null &)');
}

// Write the snippet into every dnsmasq conf-dir; restart dnsmasq only if a running one hasn't read it yet.
// The snippet carries its write time on the boot clock and is compared strictly (file mtimes are whole
// seconds, and dhcp.uc also restarts dnsmasq: a daemon started in the same second must not count).
function ensure_on() {
	let dirs = conf_dirs();
	if (!length(dirs)) return 'no dnsmasq conf-dir found under /var/etc';
	let newest = 0;
	for (let d in dirs) {
		let f = d + '/' + SNIPPET;
		let cur = readfile(f) ?? '';
		let m = match(cur, /# written ([0-9.]+)/);
		if (!m || index(cur, 'log-queries=extra') < 0) {
			let now = uptime();
			writefile(f, sprintf('# netsim: remember which names LAN devices look up (runtime only)\n# written %.2f\nlog-queries=extra\nlog-facility=%s\nlog-async=25\n', now, LOG));
			m = [ null, now ];
		}
		if (+m[1] > newest) newest = +m[1];
	}
	for (let t in dnsmasq_starts())
		if (t <= newest) { restart_dnsmasq(); break; }
	return null;
}

function ensure_off() {
	let had = false;
	for (let d in conf_dirs()) {
		let f = d + '/' + SNIPPET;
		if (stat(f)) { unlink(f); had = true; }
	}
	if (had) restart_dnsmasq();
}

// Names worth showing: real host names, not reverse lookups or bare local names.
function useful(name) {
	if (!match(name, /^[a-z0-9_-]+(\.[a-z0-9_-]+)+$/) || length(name) > 253) return false;
	if (match(name, /\.(in-addr|ip6)\.arpa$/)) return false;
	if (match(name, /\.(lan|local|home\.arpa)$/)) return false;
	return true;
}

// Lines that are part of query logging; everything else goes back to the system log.
const QUERY_NOISE = /^(DHCP |query\[|forwarded |reply |cached |cached-stale |config |\/|NODATA|NXDOMAIN|validation |answered |dnssec-|DNSKEY |DS |RRSIG |SERVFAIL |REFUSED |[0-9]+ [0-9.:\/a-f]+ )/;

function pass_to_syslog(by_tag) {
	for (let tag, lines in by_tag) {
		let p = popen(sprintf('logger -t %s', tag), 'w');   // tag is one of two fixed words
		if (!p) continue;
		p.write(join('\n', lines) + '\n');
		p.close();
	}
}

export function ingest() {
	if (!enabled) return;
	let s = stat(LOG);
	if (!s || !s.size) return;
	let txt = readfile(LOG, MAX_READ) ?? '';
	writefile(LOG, '');   // dnsmasq appends (O_APPEND), so emptying the file under it is safe
	let ipmac = ctx.ipmac(), now = ctx.now();
	let other = {};
	for (let l in split(txt, '\n')) {
		// "Dec  4 20:01:02 dnsmasq[1234]: 17 192.168.1.210/52667 query[A] api.example.com from 192.168.1.210"
		let m = match(l, /^[A-Z][a-z]{2} [ 0-9]{2} [0-9:]{8} (dnsmasq(-dhcp)?)\[[0-9]+\]: (.*)$/);
		if (!m) continue;
		let tag = m[1], msg = m[3], serial = null;
		let x = match(msg, /^([0-9]+) ([0-9.]+)\/[0-9]+ (.*)$/);
		if (x) { serial = x[1] + ' ' + x[2]; msg = x[3]; }
		let q = match(msg, /^query\[[A-Za-z0-9]+\] ([^ ]+) from ([0-9]{1,3}(\.[0-9]{1,3}){3})$/);
		if (q) {
			let name = lc(rtrim(q[1], '.')), ip = q[2];
			if (ip == '127.0.0.1' || ip == ctx.lan_ip() || !useful(name)) continue;
			if (serial) {
				if (length(queries) > 1024) queries = {};
				queries[serial] = name;
			}
			let key = ipmac[ip] ?? ip;
			let dev = seen[key];
			if (!dev) {
				if (length(seen) >= MAX_DEVICES) {
					// Forget the device heard from least recently.
					let oldest = null, ot = null;
					for (let k, d in seen) if (ot == null || d.last < ot) { oldest = k; ot = d.last; }
					delete seen[oldest];
				}
				dev = seen[key] = { ip, last: now, names: {}, addrs: {} };
			}
			dev.ip = ip;
			dev.last = now;
			let e = dev.names[name];
			if (e) { e.count++; e.last = now; }
			else {
				dev.names[name] = { count: 1, first: now, last: now, bytes: 0 };
				let ks = keys(dev.names);
				if (length(ks) > PER_DEVICE) {
					let oldest = ks[0];
					for (let k in ks) if (dev.names[k].last < dev.names[oldest].last) oldest = k;
					delete dev.names[oldest];
				}
			}
			continue;
		}
		// "17 192.168.1.210/52667 reply edge.cdn.example.net is 203.0.113.7": an address the asked name gave.
		let a = serial ? match(msg, /^(reply|cached|cached-stale) [^ ]+ is ([0-9]{1,3}(\.[0-9]{1,3}){3})$/) : null;
		if (a) {
			let name = queries[serial], ip = split(serial, ' ')[1];
			let dev = name ? seen[ipmac[ip] ?? ip] : null;
			if (dev && dev.names[name]) {
				if (length(dev.addrs) >= MAX_ADDRS) dev.addrs = {};
				dev.addrs[a[2]] = name;
			}
			continue;
		}
		if (tag == 'dnsmasq-dhcp' || !match(msg, QUERY_NOISE)) {
			if (!other[tag]) other[tag] = [];
			push(other[tag], msg);
		}
	}
	if (length(other)) pass_to_syslog(other);
}

// Add each device's connection bytes (both directions) to the name whose answer gave the address.
export function count_data() {
	if (!enabled || !length(seen)) return;
	let txt = readfile(CT, MAX_CT_READ);
	if (!txt) return;
	let ipmac = ctx.ipmac(), next = {};
	for (let l in split(txt, '\n')) {
		let m = match(l, /^ipv4 +[0-9]+ +([a-z]+) +[0-9]+ .*?src=([0-9.]+) dst=([0-9.]+) sport=([0-9]+) dport=([0-9]+) packets=[0-9]+ bytes=([0-9]+) .*?bytes=([0-9]+)/);
		if (!m) continue;
		let dev = seen[ipmac[m[2]] ?? m[2]];
		let name = dev?.addrs[m[3]];
		if (!name || !dev.names[name]) continue;
		let k = join(' ', [ m[1], m[2], m[4], m[3], m[5] ]);
		let total = +m[6] + +m[7], before = flows[k] ?? 0;
		dev.names[name].bytes += (total >= before) ? total - before : total;
		next[k] = total;
	}
	flows = next;
}

function tick() {
	try { ingest(); count_data(); } catch (e) { ctx.log('controller', 'internal.error', { where: 'lookups', error: sprintf('%s', e) }); }
	timer = uloop.timer(EVERY_MS, tick);
}

// c: { ipmac() -> {ip: mac}, lan_ip() -> string, names() -> {mac: name}, now() -> ms, iso(ms), log }
export function init(c) {
	ctx = c;
	enabled = cursor().get('netsim', 'main', 'lookups') != '0';
	if (enabled) {
		let e = ensure_on();
		if (e) ctx.log('controller', 'engine.error', { where: 'lookups', error: e });
		timer = uloop.timer(EVERY_MS, tick);
	}
	else ensure_off();
}

export function is_enabled() { return enabled; }

// GET /lookups[?device=<mac>]: per device, the names it looked up, newest first.
export function view(device) {
	ingest();
	count_data();
	let names = ctx.names(), ipmac = ctx.ipmac();
	let out = [];
	for (let key, d in seen) {
		let mac = match(key, /^[0-9a-f]{2}(:[0-9a-f]{2}){5}$/) ? key : (ipmac[d.ip] ?? null);
		if (device && mac != device) continue;
		let list = [];
		for (let n, e in d.names) push(list, { name: n, count: e.count, bytes: e.bytes, first_seen: ctx.iso(e.first), last_seen: ctx.iso(e.last), _t: e.last });
		list = sort(list, (a, b) => b._t - a._t);
		for (let x in list) delete x._t;
		push(out, { mac, ip: d.ip, name: mac ? (names[mac] ?? null) : null, last_seen: ctx.iso(d.last), _t: d.last, lookups: list });
	}
	out = sort(out, (a, b) => b._t - a._t);
	for (let x in out) delete x._t;
	return {
		enabled,
		note: enabled ? 'Names each device looked up through the router. Devices that use their own encrypted DNS do not show.'
			: 'Turned off: option lookups is 0 in /etc/config/netsim.',
		devices: out,
	};
}

// Forget everything (DELETE /lookups).
export function clear() { seen = {}; queries = {}; flows = {}; }

// netsim DNS and no-internet engine: nft rules for F12 (DNS faults), F13 (no-internet Wi-Fi) and F14
// (DoH/DoT blocking). They go into the same `inet netsim` table as everything else (S11), so a reset
// or the watchdog's `nft delete table inet netsim` removes them too.
//
// DNS faults: the target devices' DNS queries (udp/53 to any address, so an outside resolver can't be
// used to bypass the fault) are redirected to the fault responder in the controller (netsim.dnsctl),
// which answers NXDOMAIN/SERVFAIL, stays silent, delays, or passes the query on to dnsmasq.
// A timeout for all names is a plain nft drop of the queries instead.
// tcp/53 from targets is refused (reset) while a fault is active: the responder speaks UDP only.
// IPv6 DNS to the router is dropped while any DNS rule is active (the rig has no IPv6; see docs).
//
// Every value written here is a validated IPv4 address, MAC address, CIDR or number (S10).

import { readfile } from 'fs';
import { cursor } from 'uci';

const DOH_FILE = '/usr/share/netsim/doh.json';
const DEFAULT_PORT = 5354;

let doh = null;
let dns_port = null;

function is_ipv4(s) {
	if (type(s) != 'string') return false;
	let m = match(s, /^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$/);
	if (!m) return false;
	for (let i = 1; i <= 4; i++) if (+m[i] > 255) return false;
	return true;
}

function is_cidr(s) {
	let m = (type(s) == 'string') ? match(s, /^([0-9.]+)\/([0-9]{1,2})$/) : null;
	return m != null && is_ipv4(m[1]) && +m[2] <= 32;
}

// The well-known DoH resolvers: { ips: [...], domains: [...] }. Bad entries are skipped.
export function doh_list() {
	if (doh) return doh;
	let j = null;
	try { j = json(readfile(DOH_FILE) ?? '{}'); } catch (e) { j = {}; }
	doh = {
		ips: filter(j?.ips ?? [], (x) => is_ipv4(x) || is_cidr(x)),
		domains: map(filter(j?.domains ?? [], (x) => type(x) == 'string' && match(x, /^[a-z0-9.-]{1,253}$/)), lc),
	};
	return doh;
}

// The port the fault responder listens on (LAN address only). UCI netsim.main.dns_port.
export function port() {
	if (dns_port) return dns_port;
	let v = +(cursor().get('netsim', 'main', 'dns_port') ?? DEFAULT_PORT);
	dns_port = (v >= 1024 && v <= 65535) ? int(v) : DEFAULT_PORT;
	return dns_port;
}

function set_expr(list) {
	return (length(list) == 1) ? list[0] : '{ ' + join(', ', list) + ' }';
}

function line(parts, verdict, id) {
	let p = filter(parts, (x) => x && length(x));
	return sprintf('\t\t%s counter %s comment "%s"', join(' ', p), verdict, id);
}

// Does this DNS rule need the responder (everything except a timeout for every lookup of every name)?
export function needs_responder(r) {
	return r.kind == 'dns' && !(r.mode == 'timeout' && r.domains == null && r.fail_pct == null);
}

// rules: entries built by the controller, each
//   { id, kind: 'dns'|'nointernet', mode, devices: [ips]|null, macs: [macs]|null, domains, block_doh, variant }
// Returns nft lines per chain: pre (filter, before NAT), nat (dstnat), fwd, inp.
export function nft_lines(cfg, rules) {
	let out = { pre: [], nat: [], fwd: [], inp: [], sets: [] };
	if (!length(rules)) return out;
	let lan = sprintf('iifname "%s"', cfg.lan_dev);
	let lan_out = sprintf('oifname "%s"', cfg.lan_dev);
	let any_dns = false, any_doh = false;

	for (let r in rules) {
		let src = r.devices ? 'ip saddr ' + set_expr(r.devices) : '';
		let dst = r.devices ? 'ip daddr ' + set_expr(r.devices) : '';

		if (r.kind == 'nointernet') {
			// F13: devices stay on the LAN (ARP, and DHCP unless variant no_dhcp), nothing is forwarded.
			push(out.fwd, line([ lan, src ], 'drop', r.id));
			push(out.fwd, line([ lan_out, dst ], 'drop', r.id));
			if (r.variant == 'no_dns')
				push(out.pre, line([ lan, src, 'meta l4proto { tcp, udp } th dport 53' ], 'drop', r.id));
			if (r.variant == 'no_dhcp') {
				// Deliberate S2 exception. A device asking for a lease may not have an IP yet: match its MAC.
				let who = r.devices ? (length(r.macs ?? []) ? 'ether saddr ' + set_expr(r.macs) : null) : '';
				if (who != null) push(out.inp, line([ lan, who, 'udp dport 67' ], 'drop', r.id));
			}
			continue;
		}

		any_dns = true;
		if (r.mode == 'timeout' && r.domains == null && r.fail_pct == null)
			// Real timeout: the queries never arrive anywhere.
			push(out.pre, line([ lan, src, 'meta l4proto { tcp, udp } th dport 53' ], 'drop', r.id));
		else {
			push(out.nat, line([ lan, src, 'udp dport 53' ], sprintf('redirect to :%d', port()), r.id));
			push(out.inp, line([ lan, src, 'tcp dport 53' ], 'reject with tcp reset', r.id));
			push(out.fwd, line([ lan, src, 'tcp dport 53' ], 'reject with tcp reset', r.id));
		}
		if (r.block_doh) {
			any_doh = true;
			// DoT (and DNS over QUIC) to anyone; DoH and HTTP/3 to the well-known resolvers.
			push(out.fwd, line([ lan, src, 'tcp dport 853' ], 'reject with tcp reset', r.id));
			push(out.fwd, line([ lan, src, 'udp dport 853' ], 'drop', r.id));
			push(out.fwd, line([ lan, src, 'ip daddr @doh tcp dport 443' ], 'reject with tcp reset', r.id));
			push(out.fwd, line([ lan, src, 'ip daddr @doh udp dport 443' ], 'drop', r.id));
		}
	}
	if (any_dns)
		push(out.inp, line([ lan, 'meta nfproto ipv6 meta l4proto { tcp, udp } th dport 53' ], 'drop', 'dns-ipv6-off'));
	if (any_doh) {
		let ips = doh_list().ips;
		let s = '\tset doh {\n\t\ttype ipv4_addr\n\t\tflags interval\n';
		if (length(ips)) s += sprintf('\t\telements = { %s }\n', join(', ', ips));
		push(out.sets, s + '\t}');
	}
	return out;
}

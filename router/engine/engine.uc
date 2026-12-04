// netsim engine: turns the controller's effective rules into kernel config and applies it.
//
// Download: HTB tree with netem leaves on the LAN bridge egress.
// Upload:   LAN bridge ingress is redirected to an IFB device, shaped the same way.
// Blocks, drops, kills and domain marks: one nftables table, `inet netsim`.
//
// Every apply regenerates the full config from the rules, so applying the same rules twice
// gives the same kernel state. Nothing is installed while no rule is active (N2).
//
// Values written into tc/nft files are validated numbers, IPv4 addresses and CIDRs only (S10).

import { writefile, popen, unlink, mkdir, stat } from 'fs';
import * as DnsNft from 'netsim.dns';           // F12-F14 nft rules (engine/dns.uc)
import * as DhcpRt from 'netsim.dhcp_runtime';  // F33 runtime dnsmasq entries (engine/dhcp.uc)
import * as Power from 'netsim.power';          // F35 turn off: table bridge netsim, switch ports, Wi-Fi (engine/power.uc)

const RUN = '/tmp/netsim';
const MARK_MASK = 0x00ff0000;
export const KILL_BIT = 0x01000000;
// Each shaped class is HTB (classification only, at the link rate) -> netem (delay, jitter, loss)
// -> tbf (the rate cap and the bottleneck buffer). netem holds packets only while they are delayed;
// once due they move to tbf. tbf's buffer is bounded in bytes, as a real link buffer is, and tbf
// splits GRO/GSO packets (up to 64 KB) into MTU-sized segments, so the cap and the drops behave as
// on a link of that speed.
const MAX_DELAY_PKTS = 3000;    // memory guard: the router has 128 MB RAM, ~60 MB free
const BUFFER_MS = 500;
const MIN_BUFFER_BYTES = 4500;  // three full-size packets

// netem queue length: packets in flight during the added delay, counted as 1000-byte packets at twice
// the cap (or the link rate when uncapped), plus 64, at most MAX_DELAY_PKTS.
function delay_limit(d, link_kbit) {
	let kbit = (d.kbit > 0) ? d.kbit * 2 : link_kbit;
	let ms = (d.delay_ms ?? 0) + (d.jitter_ms ?? 0) + 50;
	let n = int(kbit * 125.0 * ms / 1000.0 / 1000.0) + 64;
	return n > MAX_DELAY_PKTS ? MAX_DELAY_PKTS : n;
}

function tbf_args(d) {
	let bytes_s = d.kbit * 125.0;
	let limit = int(bytes_s * BUFFER_MS / 1000.0);
	let burst = int(bytes_s / 100);           // 10 ms of data
	return sprintf('tbf rate %dkbit burst %d limit %d', d.kbit, burst < 1600 ? 1600 : burst,
		limit < MIN_BUFFER_BYTES ? MIN_BUFFER_BYTES : limit);
}

function child_handle(minor) { return sprintf('%x', minor + 0x100); }

let last = { tc: null, nft: null };

function num(x) {
	// Short decimal for tc/nft: 2.5 -> "2.5", 3 -> "3"
	let s = sprintf('%.8f', x);   // 8 decimals: tiny loss/corrupt percentages (e.g. ber 1e-12) still count
	s = replace(s, /0+$/, '');
	return replace(s, /\.$/, '');
}

function run_capture(cmd) {
	// cmd is a fixed command line built from validated values; output is collected for errors.
	let p = popen(cmd + ' 2>&1', 'r');
	if (!p) return { code: -1, out: 'popen failed' };
	let out = p.read('all');
	let code = p.close();
	return { code, out: trim(out ?? '') };
}

function hexminor(n) { return sprintf('%x', n); }

// ---- netem ----------------------------------------------------------------

export function netem_args(d) {
	let a = [];
	if (d.delay_ms > 0 || d.jitter_ms > 0) {
		let s = sprintf('delay %sms', num(d.delay_ms));
		if (d.jitter_ms > 0) {
			s += sprintf(' %sms', num(d.jitter_ms));
			if (d.jitter_corr_pct > 0) s += sprintf(' %s%%', num(d.jitter_corr_pct));
			// Tables in TC_LIB_DIR (set by the init script); validated against V.DELAY_DISTS.
			if (d.delay_dist && d.delay_dist != 'uniform') s += ' distribution ' + d.delay_dist;
		}
		push(a, s);
	}
	if (d.loss_pct > 0) {
		if (d.loss_mode == 'burst' && d.loss_pct < 100) {
			// Simple Gilbert model: every packet lost in the bad state, none in the good state.
			// Mean burst length = 1/r, long-run loss = p/(p+r).
			let r = 100.0 / d.burst_len;
			let L = d.loss_pct / 100.0;
			let p = r * L / (1 - L);
			if (p > 100) p = 100;
			push(a, sprintf('loss gemodel %s%% %s%% 100%% 0%%', num(p), num(r)));
		}
		else
			push(a, sprintf('loss random %s%%', num(d.loss_pct)));
	}
	// Bit error rate -> share of 1500-byte packets with an error: 1 - (1 - ber)^12000. netem flips one bit per
	// corrupted packet, so this matches BER for small rates; an explicit corrupt_pct wins if it is higher.
	let corrupt = d.corrupt_pct ?? 0;
	if (d.ber > 0) {
		let c = (1 - (1 - d.ber) ** 12000) * 100;
		if (c > corrupt) corrupt = c;
	}
	if (corrupt > 0) push(a, sprintf('corrupt %s%%', num(corrupt)));
	if (d.duplicate_pct > 0) push(a, sprintf('duplicate %s%%', num(d.duplicate_pct)));
	if (d.reorder_pct > 0 && d.delay_ms > 0) push(a, sprintf('reorder %s%%', num(d.reorder_pct)));
	return join(' ', a);
}

// ---- tc ---------------------------------------------------------------------

// dir 'down': packets leaving the LAN bridge towards devices (dst = device)
// dir 'up':   packets arriving from devices, seen on the IFB (src = device)
function u32_matches(dir, devices, dest_cidrs) {
	let dev_key = (dir == 'down') ? 'dst' : 'src';
	let far_key = (dir == 'down') ? 'src' : 'dst';
	let devs = devices ?? [ null ];
	let fars = dest_cidrs ?? [ null ];
	let out = [];
	for (let d in devs)
		for (let f in fars) {
			let m = [];
			if (d) push(m, sprintf('match ip %s %s/32', dev_key, d));
			if (f) push(m, sprintf('match ip %s %s', far_key, f));
			if (!length(m)) push(m, 'match u32 0 0');
			push(out, join(' ', m));
		}
	return out;
}

function exempt_filters(dev, dir, cfg) {
	// S1: the router's API, panel and SSH traffic always goes to the control class 1:3.
	// S2: DHCP too. ARP and other non-IP traffic falls through to the default class 1:2.
	let out = [];
	let ip_key = (dir == 'down') ? 'src' : 'dst';
	let port_key = (dir == 'down') ? 'sport' : 'dport';
	for (let p in cfg.exempt_tcp)
		push(out, sprintf('filter add dev %s parent 1: protocol ip prio 1 u32 match ip %s %s/32 match ip protocol 6 0xff match ip %s %d 0xffff flowid 1:3',
			dev, ip_key, cfg.lan_ip, port_key, p));
	push(out, sprintf('filter add dev %s parent 1: protocol ip prio 1 u32 match ip protocol 17 0xff match ip %s %d 0xffff flowid 1:3',
		dev, port_key, (dir == 'down') ? 67 : 67));
	return out;
}

function tc_tree(dev, dir, cfg, shapes) {
	let L = cfg.link_kbit;
	let out = [
		sprintf('qdisc add dev %s root handle 1: htb default 2', dev),
		sprintf('class add dev %s parent 1: classid 1:1 htb rate %dkbit ceil %dkbit quantum 1514', dev, L, L),
		sprintf('class add dev %s parent 1:1 classid 1:2 htb rate %dkbit ceil %dkbit quantum 1514', dev, L, L),
		sprintf('class add dev %s parent 1:1 classid 1:3 htb rate %dkbit ceil %dkbit prio 0 quantum 1514', dev, L, L),
	];
	push(out, ...exempt_filters(dev, dir, cfg));

	for (let i, s in shapes) {
		let minor = hexminor(s.minor);
		let d = s[dir];
		push(out, sprintf('class add dev %s parent 1:1 classid 1:%s htb rate %dkbit ceil %dkbit quantum 1514', dev, minor, L, L));
		push(out, trim(sprintf('qdisc add dev %s parent 1:%s handle %s: netem limit %d %s', dev, minor, minor, delay_limit(d, L), netem_args(d))));
		if (d.kbit > 0)
			push(out, sprintf('qdisc add dev %s parent %s:1 handle %s: %s', dev, minor, child_handle(s.minor), tbf_args(d)));

		let prio = 10 + i;
		if (s.mark) {
			// Domain destination: nft marks the packets, tc matches the mark.
			if (dir == 'down' || cfg.has_connmark)
				push(out, sprintf('filter add dev %s parent 1: protocol ip prio %d handle 0x%x/0x%x fw flowid 1:%s',
					dev, prio, s.mark, MARK_MASK, minor));
		}
		else
			for (let m in u32_matches(dir, s.devices, s.dest_cidrs))
				push(out, sprintf('filter add dev %s parent 1: protocol ip prio %d u32 %s flowid 1:%s', dev, prio, m, minor));
	}
	return out;
}

export function tc_config(cfg, eff) {
	if (!length(eff.shapes)) return null;
	let lines = tc_tree(cfg.lan_dev, 'down', cfg, eff.shapes);
	push(lines, sprintf('qdisc add dev %s handle ffff: ingress', cfg.lan_dev));
	push(lines, sprintf('filter add dev %s parent ffff: protocol all prio 1 u32 match u32 0 0 %saction mirred egress redirect dev %s',
		cfg.lan_dev, cfg.has_connmark ? 'action connmark ' : '', cfg.ifb_dev));
	push(lines, ...tc_tree(cfg.ifb_dev, 'up', cfg, eff.shapes));
	return join('\n', lines) + '\n';
}

// ---- nft --------------------------------------------------------------------

function set_expr(list) {
	return (length(list) == 1) ? list[0] : '{ ' + join(', ', list) + ' }';
}

// Returns [ "ip saddr ... ip daddr ...", reverse ] for a device/destination pair of lists.
function addr_matches(devices, dest) {
	let fwd = [], rev = [];
	if (devices) { push(fwd, 'ip saddr ' + set_expr(devices)); push(rev, 'ip daddr ' + set_expr(devices)); }
	if (dest?.set) { push(fwd, 'ip daddr @' + dest.set); push(rev, 'ip saddr @' + dest.set); }
	else if (dest?.cidrs) { push(fwd, 'ip daddr ' + set_expr(dest.cidrs)); push(rev, 'ip saddr ' + set_expr(dest.cidrs)); }
	return [ join(' ', fwd), join(' ', rev) ];
}

function port_match(dest) {
	if (!dest?.port) return '';
	if (dest.proto == 'tcp' || dest.proto == 'udp') return sprintf('%s dport %d', dest.proto, dest.port);
	return sprintf('meta l4proto { tcp, udp } th dport %d', dest.port);
}

function rule(parts, verdict, id) {
	let p = filter(parts, (x) => x && length(x));
	return sprintf('\t\t%s counter %s comment "%s"', join(' ', p), verdict, id);
}

export function nft_config(cfg, eff) {
	if (!eff.active) return null;
	let fwd = [], inp = [], sets = [];

	for (let name, ips in eff.sets) {
		let s = sprintf('\tset %s {\n\t\ttype ipv4_addr\n\t\tflags interval\n', name);
		if (length(ips)) s += sprintf('\t\telements = { %s }\n', join(', ', ips));
		push(sets, s + '\t}');
	}

	// IPv6 is not impaired by tc filters; forwarded IPv6 is off while netsim is active (documented).
	push(fwd, '\t\tmeta nfproto ipv6 counter drop comment "ipv6-off"');

	for (let d in eff.drops) {
		let [ a, b ] = addr_matches(d.devices, d.dest);
		// large_packets: only packets over max_bytes. Forwarded GRO packets count as their merged size; they
		// are built from full-size segments, which are the ones a smaller path MTU drops anyway.
		let big = d.max_bytes ? sprintf('meta length > %d', d.max_bytes) : '';
		if (!a && !b) {
			push(fwd, rule([ sprintf('iifname "%s"', cfg.lan_dev), big ], 'drop', d.id));
			push(fwd, rule([ sprintf('oifname "%s"', cfg.lan_dev), big ], 'drop', d.id));
		}
		else {
			push(fwd, rule([ a, big ], 'drop', d.id));
			push(fwd, rule([ b, big ], 'drop', d.id));
		}
		if (!d.dest && !d.max_bytes) {
			// Without the internet, name lookups through the router fail too.
			let src = d.devices ? 'ip saddr ' + set_expr(d.devices) : '';
			push(inp, rule([ sprintf('iifname "%s"', cfg.lan_dev), src, 'meta l4proto { tcp, udp } th dport 53' ], 'drop', d.id));
		}
	}

	for (let b in eff.blocks) {
		let [ a ] = addr_matches(b.devices, b.dest);
		let pm = port_match(b.dest);
		if (b.mode == 'blackhole')
			push(fwd, rule([ a, pm ], 'drop', b.id));
		else {
			if (b.dest.proto != 'udp') push(fwd, rule([ a, pm, b.dest.port ? '' : 'meta l4proto tcp' ], 'reject with tcp reset', b.id));
			if (b.dest.proto != 'tcp') push(fwd, rule([ a, pm ], 'reject with icmpx port-unreachable', b.id));
		}
	}

	for (let k in eff.kills) {
		// Flows that existed when the rule was created carry KILL_BIT in their conntrack mark.
		let [ a, b ] = addr_matches(k.devices, k.dest);
		let m = sprintf('ct mark & 0x%x == 0x%x', KILL_BIT, KILL_BIT);
		push(fwd, rule([ m, a, 'meta l4proto tcp' ], 'reject with tcp reset', k.id));
		push(fwd, rule([ m, b, 'meta l4proto tcp' ], 'reject with tcp reset', k.id));
		push(fwd, rule([ m, a ], 'drop', k.id));
		push(fwd, rule([ m, b ], 'drop', k.id));
	}

	for (let s in eff.shapes) {
		if (!s.mark) continue;
		let [ a, b ] = addr_matches(s.devices, { set: s.dest_set });
		let set_mark = sprintf('meta mark set meta mark & 0x%x | 0x%x ct mark set ct mark & 0x%x | 0x%x',
			~MARK_MASK & 0xffffffff, s.mark, ~MARK_MASK & 0xffffffff, s.mark);
		push(fwd, rule([ a ], set_mark, s.id));
		push(fwd, rule([ b ], set_mark, s.id));
	}

	// DNS faults, DoH/DoT blocks and no-internet (engine/dns.uc).
	let dn = DnsNft.nft_lines(cfg, eff.dns ?? []);
	push(fwd, ...dn.fwd);
	push(inp, ...dn.inp);
	push(sets, ...dn.sets);

	let t = 'table inet netsim\ndelete table inet netsim\ntable inet netsim {\n';
	if (length(sets)) t += join('\n', sets) + '\n';
	t += '\tchain forward {\n\t\ttype filter hook forward priority -10; policy accept;\n' + join('\n', fwd) + '\n\t}\n';
	t += '\tchain input {\n\t\ttype filter hook input priority -10; policy accept;\n' + join('\n', inp) + (length(inp) ? '\n' : '') + '\t}\n';
	if (length(dn.pre))
		t += '\tchain prerouting {\n\t\ttype filter hook prerouting priority -160; policy accept;\n' + join('\n', dn.pre) + '\n\t}\n';
	if (length(dn.nat))
		t += '\tchain dstnat {\n\t\ttype nat hook prerouting priority -110; policy accept;\n' + join('\n', dn.nat) + '\n\t}\n';
	t += '}\n';
	return t;
}

// ---- apply / clear ------------------------------------------------------------

// Device names come from validated config ([A-Za-z0-9_.-]); errors (nothing to delete) are expected.
function tc_teardown(cfg) {
	run_capture(sprintf('tc qdisc del dev %s root', cfg.lan_dev));
	run_capture(sprintf('tc qdisc del dev %s ingress', cfg.lan_dev));
	run_capture(sprintf('ip link del %s', cfg.ifb_dev));
}

// Remove every trace of netsim from the kernel. Always succeeds (S6).
export function clear(cfg) {
	tc_teardown(cfg);
	run_capture('nft delete table inet netsim');
	DhcpRt.clear();
	Power.clear(cfg);
	last = { tc: null, nft: null };
}

export function apply(cfg, eff) {
	mkdir(RUN);
	let tc = tc_config(cfg, eff);
	let nft = nft_config(cfg, eff);

	if (nft !== last.nft) {
		if (nft == null)
			run_capture('nft delete table inet netsim');
		else {
			writefile(RUN + '/rules.nft', nft);
			let r = run_capture('nft -f ' + RUN + '/rules.nft');
			if (r.code != 0) { last.nft = null; return { ok: false, where: 'nft', error: r.out }; }
		}
		last.nft = nft;
	}

	if (tc !== last.tc) {
		tc_teardown(cfg);
		if (tc != null) {
			system([ 'ip', 'link', 'add', 'name', cfg.ifb_dev, 'type', 'ifb' ]);
			system([ 'ip', 'link', 'set', cfg.ifb_dev, 'up' ]);
			writefile(RUN + '/tc.batch', tc);
			let r = run_capture('tc -batch ' + RUN + '/tc.batch');
			if (r.code != 0) { tc_teardown(cfg); last.tc = null; return { ok: false, where: 'tc', error: r.out }; }
		}
		last.tc = tc;
	}
	let dh = DhcpRt.apply(eff.dhcp_hosts ?? []);
	if (!dh.ok) return dh;
	let pw = Power.apply(cfg, eff.power);
	if (!pw.ok) return pw;
	return { ok: true };
}

// ---- counters (F28) -------------------------------------------------------------

function tc_json(what, dev) {
	let r = run_capture(sprintf('tc -s -j %s show dev %s', what, dev));
	if (r.code != 0) return [];
	try { return json(r.out) ?? []; } catch (e) { return []; }
}

export function counters(cfg, eff) {
	let res = {};
	let byminor = {}, bychild = {};
	for (let s in eff.shapes) {
		byminor[hexminor(s.minor)] = s.id;
		bychild[child_handle(s.minor)] = s.id;
	}

	for (let dir, dev in { down: cfg.lan_dev, up: cfg.ifb_dev }) {
		let qs = tc_json('qdisc', dev);
		for (let q in qs) {
			if (q.kind != 'netem') continue;
			let id = byminor[replace(q.handle, /:$/, '')];
			if (!id) continue;
			res[id] ??= {};
			res[id][dir] = { sent_packets: q.packets, sent_bytes: q.bytes, dropped: q.drops, backlog_packets: q.qlen };
		}
		// Drops at the bottleneck buffer count towards the same rule.
		for (let q in qs) {
			if (q.kind != 'tbf') continue;
			let id = bychild[replace(q.handle, /:$/, '')];
			if (!id || !res[id]?.[dir]) continue;
			res[id][dir].dropped += q.drops;
		}
		for (let c in tc_json('class', dev)) {
			if (c.handle == '1:3') {
				res.control ??= {};
				res.control[dir] = { sent_packets: c.stats?.packets, dropped: c.stats?.drops };
			}
		}
	}

	if (last.nft) {
		let r = run_capture('nft -j list table inet netsim');
		if (r.code == 0) {
			let j; try { j = json(r.out); } catch (e) { j = null; }
			for (let item in j?.nftables ?? []) {
				let ru = item.rule;
				if (!ru?.comment) continue;
				let c = filter(ru.expr ?? [], (e) => e.counter)[0]?.counter;
				if (!c) continue;
				res[ru.comment] ??= {};
				res[ru.comment].nft_packets = (res[ru.comment].nft_packets ?? 0) + c.packets;
				res[ru.comment].nft_bytes = (res[ru.comment].nft_bytes ?? 0) + c.bytes;
			}
		}
	}
	return res;
}

export function has_state(cfg) {
	// True if any netsim kernel state exists (used by tests and the reset check).
	let r1 = run_capture(sprintf('tc qdisc show dev %s', cfg.lan_dev));
	let r2 = run_capture('nft list table inet netsim');
	return match(r1.out, /htb|ingress|netem/) != null || r2.code == 0;
}

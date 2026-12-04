// netsim "Turn off" (F35, simulated router power-off): the kernel and hardware layer.
//
// Three parts, each undone by clear() (reset, controller start), by the watchdog (S4) and by a reboot (S5):
//   bridge   one nft table, `bridge netsim`, on the LAN bridge's hooks:
//              input   frames to the router itself (DHCP, DNS, ping, ARP, IPv6, routed traffic)
//              forward frames between LAN devices that meet in the bridge (Wi-Fi <-> wired, Wi-Fi <-> Wi-Fi)
//              output  frames from the router (DHCP offers, RAs, ARP replies)
//            The requester's MAC keeps ARP, DHCP and TCP to the router's exempt ports (API, SSH, LuCI: S1).
//   switch   wired LAN ports are switched in hardware: frames between two wired ports never reach the CPU,
//            so nft can't stop them. The ports are disabled at runtime with swconfig (the link drops, as
//            when a router loses power). The LAN ports are found from the switch VLAN that the LAN bridge
//            carries (e.g. br-lan = eth0.1 -> VLAN 1 -> its untagged ports); the CPU port, tagged ports and
//            other VLANs (WAN) are never touched. The requester's port is never disabled.
//   wifi     radios down at runtime: through controller/wifi.uc (radios_down/radios_up, owner "power") when
//            it is loaded, else ubus network.wireless down/up (what `wifi down`/`wifi up` call).
//            netifd re-reads /etc/config/wireless on `up`, so Wi-Fi comes back as configured.
//
// Nothing here edits /etc/config (S11): swconfig changes live in the switch registers until `set apply` from
// the stored config or a reboot, and Wi-Fi state comes from /etc/config/wireless at boot.
// Before any port or radio is changed, /tmp/netsim/power.state lists what to undo, so the watchdog (shell)
// and a restarted controller can restore it. Format, one item per line, values validated:
//   switch <name>     port <n>     wifi
//
// Every value in a command line is a validated switch name ([A-Za-z0-9_.-]), port number, MAC or IPv4 (S10).
// Commands go through `run`, which tests replace with recorded output (rig/fixtures/power).

import { readfile, writefile, unlink, mkdir, popen } from 'fs';

const RUN_DIR = '/tmp/netsim';
const TABLE = 'bridge netsim';

let run = null;          // (command line) -> { code, out }
let bus = null;          // ubus connection, for network.wireless (null: no Wi-Fi control)
let wifi_mod = null;     // controller/wifi.uc (netsim.wifi): radios_down(owner) / radios_up(owner), if present
let state_path = RUN_DIR + '/power.state';
let nft_path = RUN_DIR + '/power.nft';
let cur = { nft: null, sw: null, ports: [], wifi: false };   // what is applied now
let bridge_ok = null;    // cached probe result

function default_run(cmd) {
	let p = popen(cmd + ' 2>&1', 'r');
	if (!p) return { code: -1, out: 'popen failed' };
	let out = p.read('all') ?? '';
	let code = p.close();
	return { code, out: trim(out) };
}

// opts: { run, ubus, wifi, state_path, nft_path } (all optional; tests pass recorded output)
export function init(opts) {
	run = opts?.run ?? default_run;
	bus = opts?.ubus ?? bus;
	wifi_mod = opts?.wifi ?? wifi_mod;
	if (opts?.state_path) state_path = opts.state_path;
	if (opts?.nft_path) nft_path = opts.nft_path;
	bridge_ok = null;
	cur = { nft: null, sw: null, ports: [], wifi: false };
}

function R(cmd) { if (!run) run = default_run; return run(cmd); }

export function valid_switch_name(s) { return type(s) == 'string' && match(s, /^[A-Za-z0-9_.-]{1,15}$/) != null; }
function valid_mac(s) { return type(s) == 'string' && match(s, /^[0-9a-f]{2}(:[0-9a-f]{2}){5}$/) != null; }
function valid_ipv4(s) {
	let m = (type(s) == 'string') ? match(s, /^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$/) : null;
	if (!m) return false;
	for (let i = 1; i <= 4; i++) if (+m[i] > 255) return false;
	return true;
}

// ---- the LAN switch --------------------------------------------------------------------------

// The switch behind the LAN bridge, or null if there is none (e.g. the rig: a plain Linux bridge).
//   { dev, cpu, vids: [..], lan_ports: [..], link: { "<port>": bool }, disabled: { "<port>": bool } }
// want: switch name from config (netsim.main.power_switch), or null to find it.
export function switch_layout(cfg, want) {
	let l = R('swconfig list');
	if (l.code != 0) return null;
	let names = [];
	for (let m in (match(l.out, /Found: ([A-Za-z0-9_.-]+) - /g) ?? [])) push(names, m[1]);
	if (!length(names)) return null;
	let dev = (want != null) ? want : (length(names) == 1 ? names[0] : null);
	if (!valid_switch_name(dev) || index(names, dev) < 0) return { error: want != null ? 'switch ' + want + ' not found' : 'several switches; set netsim.main.power_switch' };

	let h = R(sprintf('swconfig dev %s help', dev));
	let cm = match(h.out, /cpu @ ([0-9]+)/);
	if (!cm) return { error: 'could not read the CPU port of ' + dev };
	let cpu = +cm[1];

	// VLANs the LAN bridge carries: bridge ports named <if>.<vid> (eth0.1 -> 1).
	let br = R(sprintf('ls /sys/class/net/%s/brif', cfg.lan_dev));
	let vids = [];
	for (let p in split(br.code == 0 ? br.out : '', /\s+/)) {
		let m = match(p, /^[A-Za-z0-9_-]+\.([0-9]{1,4})$/);
		if (m && +m[1] >= 1 && +m[1] <= 4094 && index(vids, +m[1]) < 0) push(vids, +m[1]);
	}
	if (!length(vids)) return { error: 'the LAN bridge has no switch VLAN port (' + cfg.lan_dev + ')' };

	let lan = [];
	for (let vid in vids) {
		let v = R(sprintf('swconfig dev %s vlan %d get ports', dev, vid));
		if (v.code != 0) continue;
		for (let t in split(v.out, /\s+/)) {
			let m = match(t, /^([0-9]{1,2})([tu*]?)$/);
			// Untagged members only: tagged members are trunks (the CPU port).
			if (!m || m[2] == 't' || +m[1] == cpu) continue;
			if (index(lan, +m[1]) < 0) push(lan, +m[1]);
		}
	}
	lan = sort(lan, (a, b) => a - b);
	let link = {}, disabled = {};
	for (let p in lan) {
		link['' + p] = match(R(sprintf('swconfig dev %s port %d get link', dev, p)).out, /link:up/) != null;
		disabled['' + p] = trim(R(sprintf('swconfig dev %s port %d get disable', dev, p)).out) == '1';
	}
	return { dev, cpu, vids, lan_ports: lan, link, disabled };
}

function set_ports(dev, ports, disable) {
	if (!length(ports)) return;
	for (let p in ports) R(sprintf('swconfig dev %s port %d set disable %d', dev, p, disable ? 1 : 0));
	R(sprintf('swconfig dev %s set apply', dev));
}

// ---- Wi-Fi ----------------------------------------------------------------------------------

// Radios that are up now: [ names ], or null if there is no Wi-Fi control (no network.wireless on ubus).
export function wifi_radios_up() {
	let s = bus ? bus.call('network.wireless', 'status', {}) : null;
	if (type(s) != 'object') return null;
	let up = [];
	for (let name, r in s) if (r?.up) push(up, name);
	return up;
}

// Through the Wi-Fi module when it is there (it keeps its own watchdog marker and knows which radios other
// features hold down), else ubus network.wireless directly.
function wifi_set(up) {
	if (wifi_mod?.radios_down) {
		if (up) wifi_mod.radios_up('power'); else wifi_mod.radios_down('power', null);
	}
	else if (bus) bus.call('network.wireless', up ? 'up' : 'down', {});
}

// ---- state file (for the watchdog) -------------------------------------------------------------

function write_state() {
	if (!cur.wifi && !length(cur.ports)) { unlink(state_path); return; }
	mkdir(RUN_DIR);
	let s = '';
	if (cur.sw && length(cur.ports)) {
		s += 'switch ' + cur.sw + '\n';
		for (let p in cur.ports) s += sprintf('port %d\n', p);
	}
	if (cur.wifi) s += 'wifi\n';
	writefile(state_path, s);
}

function read_state() {
	let out = { sw: null, ports: [], wifi: false };
	for (let l in split(readfile(state_path) ?? '', '\n')) {
		let m;
		if ((m = match(l, /^switch ([A-Za-z0-9_.-]{1,15})$/))) out.sw = m[1];
		else if ((m = match(l, /^port ([0-9]{1,2})$/))) push(out.ports, +m[1]);
		else if (l == 'wifi') out.wifi = true;
	}
	return out;
}

// ---- the bridge table ---------------------------------------------------------------------------

function line(s) { return '\t\t' + s + '\n'; }

// The `bridge netsim` table for a phase:
//   off            router silent, nothing forwarded, nothing bridged
//   boot_lan       LAN devices can reach each other again; the router is still silent
//   boot_services  the router answers (DHCP, DNS, ping, ARP) but routes nothing yet (no internet)
// admin: { mac, ip } of the requester (S1). exempt: TCP ports on the router that stay open to it.
export function nft_text(cfg, phase, admin, exempt) {
	let mac = admin.mac, lan_ip = cfg.lan_ip;
	let ports = join(', ', map(exempt, (p) => sprintf('%d', p)));
	let C = ' comment "power"';
	let inp = '', fwd = '', out = '';
	// IPv6 is not part of a "booting" router either.
	inp += line('ether type ip6 counter drop' + C);
	out += line('ether type ip6 counter drop' + C);
	if (phase == 'off' || phase == 'boot_lan') {
		inp += line(sprintf('ether saddr %s ether type arp accept', mac));
		inp += line(sprintf('ether saddr %s ip daddr %s tcp dport { %s } accept', mac, lan_ip, ports));
		// The requester keeps its lease, so a long hold can't break S1 when the lease runs out.
		inp += line(sprintf('ether saddr %s udp dport 67 accept', mac));
		inp += line('counter drop' + C);
		out += line('arp operation request accept');           // the router may still look up the requester
		out += line('udp sport 67 udp dport 68 accept');        // answers to the requester's DHCP (others are dropped at input)
		out += line(sprintf('ether daddr %s accept', mac));
		out += line('counter drop' + C);
	}
	else
		// Not routing yet: only traffic for the router itself (and DHCP broadcasts) is taken in.
		inp += line(sprintf('ip daddr != { %s, 255.255.255.255 } counter drop' + C, lan_ip));
	if (phase == 'off') fwd += line('counter drop' + C);
	return 'table ' + TABLE + '\ndelete table ' + TABLE + '\ntable ' + TABLE + ' {\n' +
		'\tchain input {\n\t\ttype filter hook input priority -10; policy accept;\n' + inp + '\t}\n' +
		'\tchain forward {\n\t\ttype filter hook forward priority -10; policy accept;\n' + fwd + '\t}\n' +
		'\tchain output {\n\t\ttype filter hook output priority -10; policy accept;\n' + out + '\t}\n}\n';
}

// Can this kernel load the bridge table? `nft -c` checks it in the kernel without applying it.
// (Without kmod-nft-bridge the check fails with "No such file or directory".)
export function bridge_supported(cfg) {
	if (bridge_ok != null) return bridge_ok;
	mkdir(RUN_DIR);
	let probe = replace(nft_text({ lan_ip: '192.0.2.1' }, 'off', { mac: '02:00:00:00:00:01' }, [ 22 ]), /bridge netsim/g, 'bridge netsim_probe');
	probe = replace(probe, /delete table bridge netsim_probe\n/, '');
	let f = RUN_DIR + '/power-probe.nft';
	writefile(f, probe);
	bridge_ok = R('nft -c -f ' + f).code == 0;
	unlink(f);
	return bridge_ok;
}

// ---- apply / clear -------------------------------------------------------------------------------

// p: null (no power rule) or
//   { id, phase: 'off'|'boot_lan'|'boot_services', requester: { ip, mac }, switch: name|null,
//     cut_ports: [..], wifi_down: bool }
// Returns { ok } or { ok: false, where, error }.
export function apply(cfg, p) {
	if (p != null && (!valid_mac(p.requester?.mac) || !valid_ipv4(p.requester?.ip) || !valid_ipv4(cfg.lan_ip)))
		return { ok: false, where: 'power', error: 'invalid requester or LAN address' };
	let want_nft = p ? nft_text(cfg, p.phase, p.requester, cfg.exempt_tcp) : null;
	let want_ports = (p && p.phase == 'off' && valid_switch_name(p.switch)) ? filter(p.cut_ports ?? [], (x) => type(x) == 'int' && x >= 0 && x < 64) : [];
	let want_wifi = !!(p && p.wifi_down && (p.phase == 'off' || p.phase == 'boot_lan'));

	// Silence first, then cut; on the way back, bring the hardware up first.
	if (want_nft != null && want_nft !== cur.nft) {
		mkdir(RUN_DIR);
		writefile(nft_path, want_nft);
		let r = R('nft -f ' + nft_path);
		if (r.code != 0) return { ok: false, where: 'nft bridge', error: r.out };
		cur.nft = want_nft;
	}

	let up = filter(cur.ports, (x) => index(want_ports, x) < 0);
	let down = filter(want_ports, (x) => index(cur.ports, x) < 0);
	if (length(down)) {
		cur.sw = p.switch;
		cur.ports = [ ...cur.ports, ...down ];
		write_state();                       // before touching the switch
		set_ports(p.switch, down, true);
	}
	if (length(up)) {
		set_ports(cur.sw, up, false);
		cur.ports = filter(cur.ports, (x) => index(up, x) < 0);
		write_state();
	}

	if (want_wifi && !cur.wifi) { cur.wifi = true; write_state(); wifi_set(false); }
	else if (!want_wifi && cur.wifi) { wifi_set(true); cur.wifi = false; write_state(); }

	if (want_nft == null && cur.nft != null) {
		R('nft delete table ' + TABLE);
		cur.nft = null;
	}
	return { ok: true };
}

// Undo everything: what this process applied and what a previous (dead) controller left in the state file.
// Always succeeds (S6).
export function clear(cfg) {
	let st = read_state();
	let sw = cur.sw ?? st.sw;
	let ports = [ ...cur.ports ];
	for (let x in st.ports) if (index(ports, x) < 0) push(ports, x);
	if (valid_switch_name(sw) && length(ports)) set_ports(sw, ports, false);
	if (cur.wifi) wifi_set(true);
	// Left by a dead controller: the Wi-Fi module of this process doesn't know about it; bring every radio
	// up as configured (what boot does).
	else if (st.wifi && bus) bus.call('network.wireless', 'up', {});
	R('nft delete table ' + TABLE);
	unlink(state_path);
	cur = { nft: null, sw: null, ports: [], wifi: false };
}

// What is applied now (for status and tests).
export function current() {
	return { bridge_table: cur.nft != null, switch: cur.sw, ports_disabled: [ ...cur.ports ], wifi_down: cur.wifi };
}

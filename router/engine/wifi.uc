// netsim Wi-Fi hardware layer (F18, F19, F31 Wi-Fi restart). hardware-pending: written against the OpenWrt
// sources of the pinned build (r38717) and unit-tested with recorded command output (rig/fixtures/wifi/);
// not yet exercised on the TL-MR6400's radio.
//
// Every action is a runtime command that a reboot undoes (S11). Nothing here writes /etc/config/wireless.
//   radios        ubus network.wireless status        (netifd: /lib/netifd/wireless-device.uc status())
//   down / up     ubus network.wireless down|up        (= `wifi down`, and `wifi up` minus `network reload`)
//   clients       ubus hostapd.<ifname> get_clients    (hostapd src/ap/ubus.c; `clients` keyed by MAC)
//   kick          ubus hostapd.<ifname> del_client     { addr, reason, deauth, ban_time (ms) }
//   unban         ubus hostapd.<ifname> del_client     { addr, ban_time: 0, ban_only: true } lifts a ban now
//   txpower       iw phy <phy> set txpower fixed <mBm> | auto
//                 netifd sets the same at every radio setup (mac80211.sh: `fixed <txpower>00`, else `auto`),
//                 which is also how the original is restored.
//
// Runtime markers under /tmp/netsim/wifi/ tell the watchdog (netsim-watchdog) what to undo if the controller
// dies (S4): `down` (radios netsim took down), `txpower` ("<phy> <restore spec>"), `bans` ("<hostapd obj> <mac>").
// /tmp is RAM, so a reboot needs none of them (S5).

import { readfile, writefile, unlink, lsdir, mkdir, popen } from 'fs';

export const MARK_DIR = '/tmp/netsim/wifi';
const SAFE_ARG = /^[A-Za-z0-9_.:+-]{1,64}$/;
const IFNAME = /^[A-Za-z0-9_.-]{1,15}$/;
const MAC = /^[0-9a-f]{2}(:[0-9a-f]{2}){5}$/;

let conn = null;
let io = null;

function default_io() {
	return {
		// ubus error() reads and clears the last error: clear it first so a stale one isn't reported.
		call: (obj, method, args) => { conn?.error(); return conn?.call(obj, method, args ?? {}); },
		list: () => conn?.list() ?? [],
		// The error of the last call, or null (checked on the rig: error() returns it once, then null).
		// ubus calls that succeed without a reply return null too, so callers use this, not the result.
		error: () => conn ? conn.error() : 'no ubus connection',
		// argv only; every argument is checked against SAFE_ARG, so joining it for popen is safe (S10).
		run: (argv) => {
			for (let a in argv) if (type(a) != 'string' || !match(a, SAFE_ARG)) return { code: -1, out: 'refused argument' };
			let p = popen(join(' ', argv) + ' 2>&1', 'r');
			if (!p) return { code: -1, out: 'cannot run ' + argv[0] };
			let out = p.read('all') ?? '';
			return { code: p.close(), out };
		},
		readfile, writefile, unlink, lsdir, mkdir,
	};
}

export function init(c) { conn = c; io = default_io(); }

// Tests replace the command layer with recorded output.
export function set_io(o) { io = o; }

// ---- radios ------------------------------------------------------------------------------

// The phy of a radio: from one of its interfaces (sysfs), else from the radio's bus path.
function phy_of(cfg, ifaces) {
	for (let i in ifaces) {
		let n = trim(io.readfile(sprintf('/sys/class/net/%s/phy80211/name', i.ifname)) ?? '');
		if (match(n, IFNAME)) return n;
	}
	let path = cfg?.path;
	if (type(path) == 'string' && match(path, /^[A-Za-z0-9_.:\/-]+$/) && !match(path, /\.\./)) {
		for (let n in (io.lsdir(sprintf('/sys/devices/%s/ieee80211', path)) ?? []))
			if (match(n, IFNAME)) return n;
	}
	return null;
}

// The txpower netifd sets for this radio at setup (mac80211.sh): the radio's own config, unchanged by netsim.
export function restore_spec(cfg) {
	let t = cfg?.txpower;
	if (t != null && match(sprintf('%s', t), /^[0-9]{1,2}$/)) return 'fixed ' + int(+t) + '00';
	return 'auto';
}

// [{ radio, up, pending, disabled, autostart, phy, band, ifaces: [{ section, ifname, mode }], restore }]
export function radios() {
	let st = io.call('network.wireless', 'status', {});
	let out = [];
	for (let name, r in (type(st) == 'object' ? st : {})) {
		if (!match(name, IFNAME) || type(r) != 'object' || type(r.config) != 'object') continue;
		let ifaces = [];
		for (let i in (r?.interfaces ?? []))
			if (type(i?.ifname) == 'string' && match(i.ifname, IFNAME))
				push(ifaces, { section: i.section, ifname: i.ifname, mode: i.config?.mode ?? null });
		push(out, {
			radio: name, up: !!r.up, pending: !!r.pending, disabled: !!r.disabled, autostart: !!r.autostart,
			band: r.config?.band ?? null, phy: phy_of(r.config, ifaces), ifaces, restore: restore_spec(r.config),
		});
	}
	return sort(out, (a, b) => (a.radio < b.radio) ? -1 : (a.radio > b.radio) ? 1 : 0);
}

// Radios that serve clients now: up, with at least one access point interface.
export function serving(list) {
	return filter(list ?? radios(), (r) => r.up && length(filter(r.ifaces, (i) => i.mode == 'ap' || i.mode == null)));
}

// Both return null or an error message. netifd tears down / sets up asynchronously after answering.
export function wireless_down(radio) { io.call('network.wireless', 'down', { device: radio }); return io.error(); }
export function wireless_up(radio) { io.call('network.wireless', 'up', { device: radio }); return io.error(); }

// ---- access points and clients -----------------------------------------------------------

// hostapd's per-BSS ubus objects, e.g. hostapd.phy0-ap0. (The bare `hostapd` object is the global one.)
export function bss_objects() {
	return sort(filter(io.list() ?? [], (o) => match(o, /^hostapd\.[A-Za-z0-9_.-]{1,15}$/) != null));
}

// { mac: [ hostapd objects it is associated with ] } for every client of every BSS.
export function clients() {
	let out = {};
	for (let obj in bss_objects()) {
		let r = io.call(obj, 'get_clients', {});
		for (let mac, c in (r?.clients ?? {})) {
			let m = lc(mac);
			if (!match(m, MAC) || (c?.assoc === false)) continue;
			out[m] ??= [];
			push(out[m], obj);
		}
	}
	return out;
}

// Disconnect mac from obj: Disassociation now, Deauthentication 2 s later (hostapd's ubus deauth queue), so
// the device must authenticate again. ban_ms > 0 also refuses its probe/auth/assoc for that long.
export function kick(obj, mac, reason, ban_ms) {
	let args = { addr: mac, reason, deauth: true };
	if (ban_ms > 0) args.ban_time = ban_ms;
	// del_client sends no reply and returns 0 even for a station it doesn't know, so callers check
	// clients() first. Returns null or the ubus error.
	io.call(obj, 'del_client', args);
	return io.error();
}

export function unban(obj, mac) {
	io.call(obj, 'del_client', { addr: mac, ban_time: 0, ban_only: true });
	return io.error();
}

// The MAC of a LAN address: ARP table first, then DHCP leases. null if unknown.
export function mac_of_ip(ip) {
	if (type(ip) != 'string' || !match(ip, /^[0-9]{1,3}(\.[0-9]{1,3}){3}$/)) return null;
	for (let l in split(io.readfile('/proc/net/arp') ?? '', '\n')) {
		let f = filter(split(l, /\s+/), length);
		if (length(f) >= 4 && f[0] == ip && f[2] != '0x0' && match(lc(f[3]), MAC) && f[3] != '00:00:00:00:00:00') return lc(f[3]);
	}
	for (let l in split(io.readfile('/tmp/dhcp.leases') ?? '', '\n')) {
		let f = split(l, ' ');
		if (length(f) >= 3 && f[2] == ip && match(lc(f[1]), MAC)) return lc(f[1]);
	}
	return null;
}

// ---- transmit power ---------------------------------------------------------------------------

// spec: 'auto' or 'fixed <mBm>'.
export function set_txpower(phy, spec) {
	if (!match(phy ?? '', IFNAME)) return { ok: false, error: 'invalid phy' };
	let argv = [ 'iw', 'phy', phy, 'set', 'txpower', ...split(spec, ' ') ];
	let r = io.run(argv);
	return (r.code == 0) ? { ok: true } : { ok: false, error: trim(r.out) || sprintf('iw exited with %d', r.code) };
}

// Current transmit power of an interface in dBm (`iw dev <if> info`: "txpower 20.00 dBm"), or null.
export function read_txpower(ifname) {
	if (!match(ifname ?? '', IFNAME)) return null;
	let r = io.run([ 'iw', 'dev', ifname, 'info' ]);
	let m = (r.code == 0) ? match(r.out, /txpower ([0-9]+(\.[0-9]+)?) dBm/) : null;
	return m ? +m[1] : null;
}

// Highest power the regulatory domain allows on any usable channel of the phy (`iw phy <phy> info`:
// "* 2412.0 MHz [1] (20.0 dBm)"; disabled channels are skipped). null if unknown.
export function max_dbm(phy) {
	if (!match(phy ?? '', IFNAME)) return null;
	let r = io.run([ 'iw', 'phy', phy, 'info' ]);
	if (r.code != 0) return null;
	let best = null;
	for (let l in split(r.out, '\n')) {
		if (match(l, /disabled/)) continue;
		let m = match(l, /\* [0-9.]+ MHz \[[0-9]+\] \(([0-9]+(\.[0-9]+)?) dBm\)/);
		if (m && (best == null || +m[1] > best)) best = +m[1];
	}
	return best;
}

// ---- markers for the watchdog ------------------------------------------------------------------

export function marker_read(name) {
	return filter(split(io.readfile(MARK_DIR + '/' + name) ?? '', '\n'), (l) => length(l));
}

export function marker_write(name, lines) {
	if (!length(lines)) { io.unlink(MARK_DIR + '/' + name); return; }
	io.mkdir('/tmp/netsim');
	io.mkdir(MARK_DIR);
	io.writefile(MARK_DIR + '/' + name, join('\n', lines) + '\n');
}

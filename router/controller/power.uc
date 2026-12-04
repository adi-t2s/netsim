// netsim "Turn off" (F35): request validation, the requester exemption and the boot sequence.
// The kernel and hardware side is engine/power.uc (module netsim.power).
//
// POST /power {"state": "off", duration_s | hold, boot_s?, label?} creates one rule of kind `power`.
// For its duration the router behaves as if it had no power: no internet, LAN devices can't reach each other,
// the router answers nothing (no DHCP, DNS, ping or ARP; a deliberate S2 exception like F13's variants).
// The device that sent the request (the requester) keeps the API, panel and SSH (S1), and nothing else.
//
// The requester is found from the HTTP client address (uhttpd REMOTE_ADDR) and the ARP table: its MAC is
// exempt in the bridge table. Its switch port is never disabled. rt305x switches have no MAC table to read,
// so the port is netsim.main.admin_port, or else the only LAN port with a link. If the requester is on Wi-Fi,
// the radios stay up (and every wired LAN port can be cut). If neither tells which port it is, the request is
// refused rather than risk cutting the requester off.
//
// Phases (rule.phase):
//   off            everything above, until the deadline (duration_s), or until removed (hold)
//   boot_lan       first half of boot_s: switch ports back up, LAN devices reach each other, router silent
//   boot_services  second half: router answers (DHCP, DNS, ping), Wi-Fi back up, still no internet
// then the rule expires and the network is normal. expires_at is the end of the boot (S3 is judged on it).
// DELETE /rules/{id}, POST /power {"state":"on"} and reset turn the power back on at once (no boot).

import { cursor } from 'uci';
import * as V from 'netsim.validate';
import * as P from 'netsim.power';

const BOOT_DEFAULT = 30;
const BOOT_MAX = 120;

let ctx = null;   // { cfg, conn, wifi (module or null), arp: fn, wireless: fn, now: fn }
let layout_cache = null;   // switch layout for status (see features())

export function init(c) {
	ctx = c;
	P.init({ ubus: c.conn, wifi: c.wifi });
}

function err(status, code, message, field) { return { status, ...V.err(code, message, field) }; }

function uci_admin_port() {
	let v = cursor().get('netsim', 'main', 'admin_port');
	if (v == null || v == '') return null;
	let n = +v;
	return (type(n) == 'int' && n >= 0 && n <= 63) ? n : -1;
}

function uci_switch() {
	let v = cursor().get('netsim', 'main', 'power_switch');
	return (v == null || v == '') ? null : v;
}

export function active_id(rules) {
	for (let id, r in rules) if (r.kind == 'power') return id;
	return null;
}

// Which wired ports to cut, and which one to keep for the requester. Pure (unit-tested with recorded layouts).
// lay: switch_layout(); wireless: the requester is a Wi-Fi client; ap: netsim.main.admin_port (null unset, -1 bad).
// Returns { kept, cut } or { status, error }.
export function choose_ports(lay, wireless, ap) {
	let candidates = filter(lay.lan_ports, (p) => !lay.disabled['' + p]);   // already-disabled ports stay as they are
	let kept = null;
	if (!wireless) {
		if (ap == -1) return err(409, 'bad_config', 'netsim.main.admin_port must be a switch port number');
		if (ap != null) {
			if (index(lay.lan_ports, ap) < 0)
				return err(409, 'bad_config', sprintf('netsim.main.admin_port %d is not a LAN port of %s (LAN ports: %s)', ap, lay.dev, join(' ', lay.lan_ports)));
			if (!lay.link['' + ap])
				return err(409, 'admin_port_mismatch', sprintf('netsim.main.admin_port is %d, but that port has no link; your computer must be on another port. Fix admin_port first', ap));
			kept = ap;
		}
		else {
			let up = filter(candidates, (p) => lay.link['' + p]);
			if (length(up) != 1)
				return err(409, 'admin_port_unknown', sprintf('%d wired LAN ports have a link and this switch can\'t tell which one you are on. ' +
					'Set netsim.main.admin_port to the switch port your computer is plugged into (LAN ports: %s)', length(up), join(' ', lay.lan_ports)));
			kept = up[0];
		}
	}
	return { kept, cut: filter(candidates, (p) => p != kept) };
}

// POST /power with state "off". client: the requester's IPv4 address (from uhttpd).
// Returns { rule, clamped, warning? } or { status, error }.
export function parse(body, client, rules) {
	let bad = V.only_keys(body, [ 'state', 'duration_s', 'hold', 'boot_s', 'label' ]);
	if (bad) return { status: 400, ...bad };
	if (body.state == null) return err(400, 'missing_field', 'state is required: "off" or "on"', 'state');
	if (body.state != 'off') return err(400, 'invalid_value', 'state must be "off" or "on"', 'state');
	let d = V.duration(body);
	if (d.error) return { status: 400, ...d };
	let lb = V.label(body);
	if (lb.error) return { status: 400, ...lb };
	let clamped = [ ...d.clamped ];
	let boot = BOOT_DEFAULT;
	if (body.boot_s != null) {
		let n = V.number(body.boot_s, 'boot_s', [ 0, BOOT_MAX ]);
		if (type(n) == 'object') return { status: 400, ...n };
		if (n[1]) push(clamped, 'boot_s');
		boot = int(n[0] + 0.5);
	}
	if (active_id(rules)) return err(409, 'already_off', 'the router is already turned off (rule ' + active_id(rules) + '); turn it on first');

	let cfg = ctx.cfg;
	// The requester: its MAC from ARP on the LAN bridge. Without it nobody could turn the router back on.
	let mac = null;
	if (V.is_ipv4(client))
		for (let a in ctx.arp()) if (a.ip == client) { mac = a.mac; break; }
	if (!V.is_mac(mac))
		return err(409, 'requester_unknown', 'turn off must be sent from a device on the LAN (the router keeps that device\'s access to the API); ' +
			sprintf('%s is not a LAN device in the ARP table', V.is_ipv4(client) ? client : 'the client address'));
	if (!P.bridge_supported(cfg))
		return err(503, 'not_supported', 'this router can\'t filter its LAN bridge: the kernel lacks nft bridge support (package kmod-nft-bridge, included in the netsim firmware)');

	let wireless = !!ctx.wireless()[mac];
	let warnings = [];

	// Wired ports.
	let sw = uci_switch();
	if (sw != null && !P.valid_switch_name(sw)) return err(409, 'bad_config', 'netsim.main.power_switch is not a valid switch name');
	let lay = P.switch_layout(cfg, sw);
	layout_cache = null;
	let cut = [], kept = null, swname = null;
	if (lay?.error) return err(409, 'switch_unknown', 'can\'t work out the LAN switch ports: ' + lay.error);
	if (lay) {
		swname = lay.dev;
		let c = choose_ports(lay, wireless, uci_admin_port());
		if (c.error) return c;
		kept = c.kept;
		cut = c.cut;
	}

	// Wi-Fi.
	let radios = P.wifi_radios_up();
	let wifi = 'none';
	if (radios != null && length(radios)) {
		if (wireless) {
			wifi = 'kept_up';
			push(warnings, 'you are on Wi-Fi, so Wi-Fi stays up; other Wi-Fi devices stay connected but get nothing (no DHCP, DNS, internet or LAN)');
		}
		else wifi = 'down';
	}
	if (lay == null) push(warnings, 'no switch chip on this LAN (plain bridge): only devices that meet in the router\'s bridge are separated');

	let now = ctx.now();
	let r = {
		kind: 'power', mode: 'off', target: { devices: null }, label: lb.value,
		hold: d.value.hold,
		// add_rule sets expires_at = now + duration_s: the deadline is the end of the boot.
		duration_s: d.value.hold ? null : d.value.duration_s + boot,
		phase: 'off', phase_until: d.value.hold ? null : now + int(d.value.duration_s * 1000),
		params: {
			state: 'off', off_s: d.value.duration_s, boot_s: boot,
			requester: { ip: client, mac, connection: wireless ? 'wireless' : 'wired' },
			switch: swname, kept_port: kept, cut_ports: cut, wifi,
		},
	};
	let res = { rule: r, clamped };
	if (length(warnings)) res.warning = join('; ', warnings);
	return res;
}

// The engine's input for the active power rule, or null.
export function effective(r) {
	return { id: r.id, phase: r.phase, requester: r.params.requester, switch: r.params.switch,
		cut_ports: r.params.cut_ports, wifi_down: r.params.wifi == 'down' };
}

// Phase change at phase_until: off -> boot_lan -> boot_services (the rule then expires).
export function advance(r, t) {
	let half = int(r.params.boot_s * 500);
	if (r.phase == 'off') {
		r.phase = 'boot_lan';
		r.phase_until = t + half;
	}
	else if (r.phase == 'boot_lan') {
		r.phase = 'boot_services';
		r.phase_until = null;      // expires_at ends it
	}
}

// PATCH /rules/{id} on a power rule: off again for duration_s (then the boot), or until removed (hold).
export function on_patch(r, t) {
	r.phase = 'off';
	if (r.hold) { r.phase_until = null; r.expires_at = null; r.params.off_s = null; return; }
	r.phase_until = t + int(r.duration_s * 1000);
	r.params.off_s = r.duration_s;
	r.expires_at = r.phase_until + r.params.boot_s * 1000;
}

// For GET /status features. The switch layout takes about ten swconfig calls, so it is read once
// (and again on every POST /power), not on every status poll.

export function features() {
	let cfg = ctx.cfg;
	if (layout_cache == null) {
		let sw = uci_switch();
		let lay = P.switch_layout(cfg, P.valid_switch_name(sw) ? sw : null);
		layout_cache = lay ? (lay.error ? { error: lay.error } : { dev: lay.dev, lan_ports: lay.lan_ports, admin_port: uci_admin_port() }) : 'none';
	}
	return {
		bridge_filter: P.bridge_supported(cfg),
		switch: layout_cache == 'none' ? null : layout_cache,
		wifi_control: P.wifi_radios_up() != null,
		applied: P.current(),
	};
}

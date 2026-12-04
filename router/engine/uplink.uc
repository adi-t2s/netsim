// netsim uplink command layer (F15-F17, F31, F32). Status: hardware-pending.
//
// Everything that knows about uqmi, netifd's ubus dump and the kernel's default routes lives here, as
// pure parsers plus argv builders, so it can be unit-tested with recorded command output
// (rig/uplink_unit.uc, rig/fixtures/uplink/). The controller (controller/uplink.uc) runs the commands.
//
// Written against (checked 4 Dec 2026):
//  - uqmi in OpenWrt snapshot r38717 (`uqmi` usage text on the router) and its source,
//    git.openwrt.org/project/uqmi.git 7914da4: uqmi/commands-nas.c (signal info, serving system,
//    --set-network-modes builds a NAS "Set System Selection Preference" with the mode mask only),
//    uqmi/commands-dms.c (operating modes).
//  - netifd's qmi proto handler /lib/netifd/proto/qmi.sh on the router (IPv4 runs as a dynamic `<iface>_4`
//    dhcp interface unless `option dhcp 0`; it sets `modes` on every setup when configured).
//  - netifd ubus: network.interface.<name> up / down / status, network.interface dump.
// No value from a request reaches a shell: every argument is one of the fixed tokens below or has passed
// the name/device patterns, and command lines are built with sh_quote() anyway.

// QMI RAT names that `uqmi --set-network-modes` accepts (commands-nas.c, modes[]).
export const UQMI_MODES = [ 'cdma', 'td-scdma', 'gsm', 'umts', 'lte', '5gnr' ];
// netsim's radio modes -> uqmi mode list. auto = everything the modem supports (see base_modes()).
export const RADIO_MODES = { '4g': 'lte', '3g': 'umts' };
export const OPERATING_MODES = [ 'online', 'low_power', 'offline', 'reset' ];

export const IFACE_RE = /^[A-Za-z0-9_]{1,15}$/;
export const DEVICE_RE = /^\/dev\/[A-Za-z0-9_.-]{1,32}$/;

export function sh_quote(s) {
	return "'" + replace('' + s, "'", "'\\''") + "'";
}

export function cmdline(argv) {
	return join(' ', map(argv, sh_quote));
}

// uqmi argv with a response timeout (ms). The device must match DEVICE_RE (checked by the caller).
export function uqmi(dev, args, timeout_ms) {
	return [ 'uqmi', '-s', '-d', dev, '-t', '' + (timeout_ms ?? 2000), ...args ];
}

// ---- parsing uqmi output ------------------------------------------------------------------

// uqmi -s prints JSON: an object, an array, or a quoted string ("Not supported", "online").
// Anything else ("Failed to open device", timeouts) is an error: { error: text }.
export function parse_out(s) {
	let t = trim(s ?? '');
	if (!length(t)) return { error: 'no output' };
	let v = null;
	try { v = json(t); } catch (e) { return { error: substr(t, 0, 200) }; }
	return { value: v };
}

function num(v) { return (type(v) == 'int' || type(v) == 'double') ? v : null; }
function round1(x) { return x == null ? null : int(x * 10 + (x < 0 ? -0.5 : 0.5)) / 10.0; }

// --get-signal-info. LTE: rssi, rsrq, rsrp (dBm/dB), snr (dB, reported as SINR). WCDMA: rssi, ecio.
// With 5G NR EN-DC uqmi prints an array; the LTE anchor is reported, NR is kept as `nr`.
export function signal(s) {
	let p = parse_out(s);
	if (p.error) return { error: p.error };
	let v = p.value;
	if (type(v) == 'string') return { error: v };
	let list = (type(v) == 'array') ? v : [ v ];
	let main = null, nr = null;
	for (let x in list) {
		if (type(x) != 'object') continue;
		if (x.type == '5gnr') nr = x;
		else if (main == null) main = x;
	}
	main ??= nr;
	if (main == null) return { error: 'no signal information' };
	let out = { type: main.type ?? null, rssi: num(main.rssi), rsrq: num(main.rsrq), rsrp: num(main.rsrp),
		sinr: round1(num(main.snr)), ecio: num(main.ecio) };
	if (nr && nr != main) out.nr = { rsrp: num(nr.rsrp), rsrq: num(nr.rsrq), sinr: round1(num(nr.snr)) };
	return out;
}

// --get-serving-system
export function serving(s) {
	let p = parse_out(s);
	if (p.error || type(p.value) != 'object') return { error: p.error ?? p.value };
	let v = p.value;
	let radios = (type(v.radio_interface) == 'array') ? v.radio_interface : [];
	let desc = (type(v.plmn_description) == 'string' && length(v.plmn_description)) ? v.plmn_description : null;
	return {
		registration: v.registration ?? null,
		radio: radios[0] ?? null,
		mcc: num(v.plmn_mcc), mnc: num(v.plmn_mnc),
		operator: desc,
		roaming: (type(v.roaming) == 'bool') ? v.roaming : null,
	};
}

// --get-system-info: service status per RAT that has any service.
export function system_info(s) {
	let p = parse_out(s);
	if (p.error || type(p.value) != 'object') return { error: p.error ?? p.value };
	let out = {};
	for (let rat, x in p.value)
		if (type(x) == 'object' && x.service_status != null && x.service_status != 'none') out[rat] = x.service_status;
	return { service: out };
}

// --get-capabilities: the RATs the modem supports, as uqmi mode names, and netsim's radio modes.
export function capabilities(s) {
	let p = parse_out(s);
	if (p.error || type(p.value) != 'object') return { error: p.error ?? p.value };
	let nets = [];
	for (let n in (p.value.networks ?? [])) {
		let m = (n == 'hdr' || n == 'cdma-1x' || n == 'cdma-1x_evdo') ? 'cdma' : n;
		if (index(UQMI_MODES, m) >= 0 && index(nets, m) < 0) push(nets, m);
	}
	let modes = [ 'auto' ];
	for (let k, v in RADIO_MODES) if (index(nets, v) >= 0) push(modes, k);
	return { networks: nets, radio_modes: modes, sim: p.value.sim ?? null };
}

export function valid_modes(s) {
	if (type(s) != 'string' || !length(s) || length(s) > 64) return false;
	if (s == 'all') return true;
	for (let m in split(s, ',')) if (index(UQMI_MODES, m) < 0) return false;
	return true;
}

// The mode list that means "auto" for this modem: the user's `modes` option on the cellular interface
// if it is valid, else every RAT the modem reports. `all` would also set bits (cdma, 5gnr...) a modem
// may reject, so it is the last resort only when the capabilities are unknown.
export function base_modes(cfg_modes, caps) {
	if (valid_modes(cfg_modes)) return cfg_modes;
	if (length(caps?.networks ?? [])) return join(',', caps.networks);
	return 'all';
}


// --get-device-operating-mode: "online", "low_power", ...
export function operating_mode(s) {
	let p = parse_out(s);
	if (p.error) return { error: p.error };
	return (type(p.value) == 'string' && index([ 'online', 'low_power', 'offline', 'factory_test', 'reset',
		'shutting_down', 'persistent_low_power', 'mode_only_low_power' ], p.value) >= 0) ? { mode: p.value } : { error: '' + p.value };
}

// --uim-get-sim-state. {} (this modem without a SIM) = unknown.
export function sim_state(s) {
	let p = parse_out(s);
	if (p.error || type(p.value) != 'object') return { error: p.error ?? p.value };
	return { card: p.value.card_state ?? null, application: p.value.card_application_state ?? null, pin1: p.value.pin1_status ?? null };
}

// ---- the modem probe ------------------------------------------------------------------------
// One shell job runs these read-only queries and prints each answer after a "@@<option>" line.

export const PROBE = [ '--get-capabilities', '--get-device-operating-mode', '--get-serving-system',
	'--get-system-info', '--get-signal-info', '--uim-get-sim-state' ];

export function probe_script(dev) {
	let parts = [];
	for (let a in PROBE) push(parts, sprintf('echo %s; %s 2>&1', sh_quote('@@' + a), cmdline(uqmi(dev, [ a ], 1500))));
	return join('; ', parts);
}

export function split_probe(text) {
	let out = {}, cur = null;
	for (let l in split(text ?? '', '\n')) {
		let m = match(l, /^@@(--[a-z-]+)$/);
		if (m) { cur = m[1]; out[cur] = ''; continue; }
		if (cur) out[cur] += l + '\n';
	}
	return out;
}

function hint(srv, sys) {
	if (srv.error) return 'the modem did not answer';
	let lim = false;
	for (let rat, st in (sys.service ?? {})) if (st == 'limited' || st == 'limited_regional') lim = true;
	if (srv.registration == 'searching' && lim)
		return 'not registered: emergency-only service. Usually no SIM, a SIM that is not activated, or a PIN is needed';
	if (srv.registration == 'searching') return 'searching for a network: no coverage, or no SIM';
	if (srv.registration == 'registering_denied') return 'the network refused registration (SIM not allowed on this network)';
	return 'not registered (' + (srv.registration ?? 'unknown') + ')';
}

// The modem summary for GET /uplink from a probe's output.
export function modem_summary(text) {
	let sec = split_probe(text);
	let caps = capabilities(sec['--get-capabilities']);
	let opm = operating_mode(sec['--get-device-operating-mode']);
	let srv = serving(sec['--get-serving-system']);
	let sys = system_info(sec['--get-system-info']);
	let sig = signal(sec['--get-signal-info']);
	let sim = sim_state(sec['--uim-get-sim-state']);
	let errors = [];
	for (let k, v in { capabilities: caps, operating_mode: opm, serving_system: srv, signal: sig })
		if (v.error) push(errors, k + ': ' + v.error);
	let registered = srv.registration == 'registered';
	return {
		responding: !caps.error || !opm.error || !srv.error,
		operating_mode: opm.mode ?? null,
		registration: srv.registration ?? null,
		operator: srv.error ? null : { name: srv.operator, mcc: srv.mcc, mnc: srv.mnc, roaming: srv.roaming },
		// The radio technology in use ("lte", "umts"); only meaningful once registered.
		radio: srv.radio ?? null,
		service: sys.service ?? null,
		signal: sig.error ? null : sig,
		sim: sim.error ? null : sim,
		networks: caps.networks ?? null,
		radio_modes: caps.radio_modes ?? null,
		hint: registered ? null : hint(srv, sys),
		errors: length(errors) ? errors : null,
	};
}


// ---- netifd and routes ---------------------------------------------------------------------

// network.interface dump -> { name: entry }
export function dump_index(dump) {
	let out = {};
	for (let x in (dump?.interface ?? [])) if (type(x?.interface) == 'string') out[x.interface] = x;
	return out;
}

function addrs(e) {
	return map(filter(e?.['ipv4-address'] ?? [], (a) => type(a?.address) == 'string'), (a) => a.address + '/' + (a.mask ?? 32));
}

function gateway(e) {
	for (let r in (e?.route ?? []))
		if (r.target == '0.0.0.0' && r.mask == 0) return r.nexthop ?? null;
	return null;
}

// One uplink's state from netifd: the logical interface plus its dynamic children (<name>_4, <name>_6),
// where qmi/ncm protos put the IPv4/IPv6 configuration.
export function iface_state(idx, name) {
	let e = idx[name];
	if (!e) return { up: false, present: false };
	let kids = [ idx[name + '_4'], idx[name + '_6'] ];
	let ipv4 = addrs(e), gw = gateway(e), dev = e.l3_device ?? null, devs = [];
	if (e.l3_device) push(devs, e.l3_device);
	for (let k in kids) {
		if (!k) continue;
		push(ipv4, ...addrs(k));
		gw ??= gateway(k);
		if (k.l3_device && index(devs, k.l3_device) < 0) push(devs, k.l3_device);
		dev ??= k.l3_device;
	}
	let errs = map(e.errors ?? [], (x) => x.code ?? '' + x);
	return {
		present: true, up: !!e.up, pending: !!e.pending, available: e.available ?? null, autostart: e.autostart ?? null,
		proto: e.proto ?? null, device: dev ?? e.device ?? null, l3_devices: devs,
		ipv4, gateway: gw, metric: e.metric ?? null, uptime_s: e.uptime ?? null,
		errors: length(errs) ? errs : null,
	};
}

// `ip -4 route show default` (busybox or iproute2) -> [{ via, dev, metric }], lowest metric first.
export function default_routes(text) {
	let out = [];
	for (let l in split(text ?? '', '\n')) {
		if (!match(l, /^default /)) continue;
		let via = match(l, / via ([0-9.]+)/), dev = match(l, / dev ([^ ]+)/), met = match(l, / metric ([0-9]+)/);
		push(out, { via: via?.[1] ?? null, dev: dev?.[1] ?? null, metric: met ? +met[1] : 0 });
	}
	return sort(out, (a, b) => a.metric - b.metric);
}

// Which uplink carries the default route: the lowest-metric default route whose device belongs to one.
// states: { wan: iface_state, cellular: iface_state }
export function active_uplink(routes, states) {
	for (let r in routes)
		for (let name, st in states)
			if (st.up && index(st.l3_devices ?? [], r.dev) >= 0) return { uplink: name, dev: r.dev, via: r.via, metric: r.metric };
	return null;
}

// netifd's qmi proto errors (proto_notify_error codes in qmi.sh) in plain words.
export const QMI_ERRORS = {
	NO_DEVICE: 'the modem control device does not exist',
	NO_IFACE: 'the modem network device was not found',
	SIM_NOT_INITIALIZED: 'the SIM did not initialise',
	SIM_ILLEGAL_STATE: 'the SIM is absent or in an illegal state',
	PUK_NEEDED: 'the SIM is locked (PUK needed)',
	PIN_TRIES_BELOW_LIMIT: 'too few PIN tries left; netifd will not try the PIN',
	PIN_FAILED: 'the PIN was wrong',
	PIN_NOT_SPECIFIED: 'the SIM needs a PIN (option pincode)',
	PIN_STATUS_FAILED: 'the SIM status could not be read (no SIM?)',
	PLMN_FAILED: 'could not select the configured network (option plmn)',
	NETWORK_REGISTRATION_FAILED: 'the modem did not register on a network',
	NO_CID: 'the modem gave no data client id',
	CALL_FAILED: 'the data call failed (check the APN)',
};

// Unit tests of the uplink command layer (router/engine/uplink.uc) against recorded and synthetic command
// output in rig/fixtures/uplink (see its README). Runs with ucode in the netsim-router image:
//   rig/test_uplink.py runs it, or by hand:
//   docker run --rm -v "$PWD:/src" netsim-router sh -c \
//     'mkdir -p /usr/share/ucode/netsim && cp /src/router/engine/uplink.uc /usr/share/ucode/netsim/ && ucode /src/rig/uplink_unit.uc /src/rig/fixtures/uplink'
// Prints one line per check and "FAILED n" / "ALL OK" at the end; exit code 1 on failure.

'use strict';
import { readfile } from 'fs';
import * as U from 'netsim.uplink';

const DIR = ARGV[0] ?? 'rig/fixtures/uplink';
let failed = 0, n = 0;

function fx(name) { let s = readfile(DIR + '/' + name); if (s == null) die('missing fixture ' + name + '\n'); return s; }

function eq(what, got, want) {
	n++;
	let g = sprintf('%J', got), w = sprintf('%J', want);
	if (g == w) { print('ok   ', what, '\n'); return; }
	failed++;
	print('FAIL ', what, '\n     got:  ', g, '\n     want: ', w, '\n');
}

// ---- uqmi output, recorded on the TL-MR6400 v7 (no SIM) ----
eq('signal lte (hw)', U.signal(fx('hw-signal-lte.txt')), { type: 'lte', rssi: -51, rsrq: -13, rsrp: -86, sinr: 18.6, ecio: null });
eq('signal wcdma (syn)', U.signal(fx('syn-signal-wcdma.txt')), { type: 'wcdma', rssi: -79, rsrq: null, rsrp: null, sinr: null, ecio: -9 });
eq('signal 5G EN-DC array (syn)', U.signal(fx('syn-signal-endc.txt')),
	{ type: 'lte', rssi: -60, rsrq: -10, rsrp: -90, sinr: 12.4, ecio: null, nr: { rsrp: -95, rsrq: -11, sinr: 8.5 } });
eq('signal: no device', U.signal(fx('hw-no-device.txt')), { error: 'Failed to open device' });
eq('signal: "Not supported"', U.signal(fx('hw-pin-status.txt')), { error: 'Not supported' });

eq('serving searching (hw)', U.serving(fx('hw-serving-system-searching.txt')),
	{ registration: 'searching', radio: 'lte', mcc: 234, mnc: 10, operator: null, roaming: true });
eq('serving registered (syn)', U.serving(fx('syn-serving-system-registered.txt')),
	{ registration: 'registered', radio: 'lte', mcc: 234, mnc: 10, operator: 'O2 - UK', roaming: false });
eq('system info limited (hw)', U.system_info(fx('hw-system-info-limited.txt')), { service: { lte: 'limited' } });

let caps = U.capabilities(fx('hw-capabilities.txt'));
eq('capabilities (hw)', caps, { networks: [ 'umts', 'lte' ], radio_modes: [ 'auto', '4g', '3g' ], sim: 'supported' });
eq('base modes from capabilities', U.base_modes(null, caps), 'umts,lte');
eq('base modes from the interface option', U.base_modes('lte,umts', caps), 'lte,umts');
eq('base modes ignore a bad option', U.base_modes('lte;reboot', caps), 'umts,lte');
eq('base modes without capabilities', U.base_modes(null, null), 'all');
eq('valid modes', [ U.valid_modes('lte'), U.valid_modes('all'), U.valid_modes('lte,umts'), U.valid_modes('lte umts'), U.valid_modes(''), U.valid_modes('4g') ],
	[ true, true, true, false, false, false ]);
eq('radio mode map', U.RADIO_MODES, { '4g': 'lte', '3g': 'umts' });

eq('operating mode (hw)', U.operating_mode(fx('hw-operating-mode.txt')), { mode: 'online' });
eq('operating mode: no device', U.operating_mode(fx('hw-no-device.txt')), { error: 'Failed to open device' });
eq('sim state {} (hw)', U.sim_state(fx('hw-uim-sim-state.txt')), { card: null, application: null, pin1: null });

// ---- a whole probe, as the controller's background job prints it ----
let probe = '';
for (let p in [ [ '--get-capabilities', 'hw-capabilities.txt' ], [ '--get-device-operating-mode', 'hw-operating-mode.txt' ],
		[ '--get-serving-system', 'hw-serving-system-searching.txt' ], [ '--get-system-info', 'hw-system-info-limited.txt' ],
		[ '--get-signal-info', 'hw-signal-lte.txt' ], [ '--uim-get-sim-state', 'hw-uim-sim-state.txt' ] ])
	probe += '@@' + p[0] + '\n' + fx(p[1]);
let sum = U.modem_summary(probe);
eq('probe summary: registration', [ sum.registration, sum.radio, sum.operating_mode, sum.responding ], [ 'searching', 'lte', 'online', true ]);
eq('probe summary: operator', sum.operator, { name: null, mcc: 234, mnc: 10, roaming: true });
eq('probe summary: signal', sum.signal.rsrp, -86);
eq('probe summary: no-SIM hint', match(sum.hint, /no SIM/) != null, true);
eq('probe summary: no errors', sum.errors, null);
let dead = '';
for (let a in U.PROBE) dead += '@@' + a + '\n' + fx('hw-no-device.txt');
let ds = U.modem_summary(dead);
eq('probe summary: modem gone', [ ds.responding, ds.signal, ds.hint, length(ds.errors) ], [ false, null, 'the modem did not answer', 4 ]);

// ---- commands ----
eq('uqmi argv', U.uqmi('/dev/cdc-wdm0', [ '--set-network-modes', 'lte' ], 3000),
	[ 'uqmi', '-s', '-d', '/dev/cdc-wdm0', '-t', '3000', '--set-network-modes', 'lte' ]);
eq('cmdline quotes every argument', U.cmdline([ 'uqmi', "a'b", 'x y' ]), "'uqmi' 'a'\\''b' 'x y'");
eq('probe script', match(U.probe_script('/dev/cdc-wdm0'), /^echo '@@--get-capabilities'; 'uqmi' '-s' '-d' '\/dev\/cdc-wdm0' '-t' '1500' '--get-capabilities' 2>&1; /) != null, true);
eq('device pattern', [ match('/dev/cdc-wdm0', U.DEVICE_RE) != null, match('/dev/../x;rm', U.DEVICE_RE) != null, match('/tmp/x', U.DEVICE_RE) != null ], [ true, false, false ]);
eq('iface pattern', [ match('wwan', U.IFACE_RE) != null, match('wan;x', U.IFACE_RE) != null ], [ true, false ]);

// ---- netifd and routes ----
let idx = U.dump_index(json(fx('hw-dump-no-uplink.json')));
eq('dump (hw): interfaces', sort(keys(idx)), [ 'lan', 'loopback', 'wan', 'wan6' ]);
let w = U.iface_state(idx, 'wan');
eq('wan not connected (hw)', [ w.present, w.up, w.pending, w.proto, w.device, w.ipv4, w.gateway ], [ true, false, true, 'dhcp', 'eth0.2', [], null ]);
eq('wwan not configured (hw)', U.iface_state(idx, 'wwan'), { up: false, present: false });
eq('no default route (hw)', U.default_routes(fx('hw-route-default-none.txt')), []);

// Synthetic dump: wan up by DHCP, cellular up as qmi with its IPv4 on the dynamic wwan_4 (qmi.sh default).
let syn = U.dump_index({ interface: [
	{ interface: 'wan', up: true, pending: false, proto: 'dhcp', l3_device: 'eth0.2', device: 'eth0.2', metric: 10, uptime: 50,
	  'ipv4-address': [ { address: '192.0.2.10', mask: 24 } ], route: [ { target: '0.0.0.0', mask: 0, nexthop: '192.0.2.1' } ] },
	{ interface: 'wwan', up: true, pending: false, proto: 'qmi', l3_device: 'wwan0', device: '/dev/cdc-wdm0', metric: 20, uptime: 40,
	  'ipv4-address': [], route: [], data: { cid_4: '10', pdh_4: '12345' } },
	{ interface: 'wwan_4', up: true, dynamic: true, proto: 'dhcp', l3_device: 'wwan0', metric: 20,
	  'ipv4-address': [ { address: '10.64.64.10', mask: 30 } ], route: [ { target: '0.0.0.0', mask: 0, nexthop: '10.64.64.64' } ] },
	{ interface: 'wwan_x', up: false, proto: 'qmi', errors: [ { subsystem: 'qmi', code: 'PIN_STATUS_FAILED' } ] },
] });
let c = U.iface_state(syn, 'wwan');
eq('cellular IPv4 from wwan_4 (syn)', [ c.up, c.ipv4, c.gateway, c.device, c.l3_devices ], [ true, [ '10.64.64.10/30' ], '10.64.64.64', 'wwan0', [ 'wwan0' ] ]);
eq('netifd error codes (syn)', U.iface_state(syn, 'wwan_x').errors, [ 'PIN_STATUS_FAILED' ]);
let rts = U.default_routes(fx('syn-route-default-two.txt'));
eq('default routes by metric (syn)', rts, [ { via: '192.0.2.1', dev: 'eth0.2', metric: 10 }, { via: '10.64.64.64', dev: 'wwan0', metric: 20 } ]);
let states = { wan: U.iface_state(syn, 'wan'), cellular: c };
eq('active uplink = lowest metric', U.active_uplink(rts, states), { uplink: 'wan', dev: 'eth0.2', via: '192.0.2.1', metric: 10 });
states.wan = { ...states.wan, up: false };
eq('failover to cellular when wan is down', U.active_uplink([ rts[1] ], states).uplink, 'cellular');
eq('no uplink', U.active_uplink([], states), null);
eq('qmi error words', U.QMI_ERRORS.CALL_FAILED, 'the data call failed (check the APN)');

print(failed ? sprintf('FAILED %d of %d\n', failed, n) : sprintf('ALL OK (%d checks)\n', n));
exit(failed ? 1 : 0);

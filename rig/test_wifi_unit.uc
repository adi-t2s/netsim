// Unit tests for netsim's Wi-Fi modules (router/engine/wifi.uc = netsim.wifi_hw, router/controller/wifi.uc =
// netsim.wifi) against recorded command output (rig/fixtures/wifi/). The command layer is replaced by a fake
// that serves the fixtures and records every ubus call and command. hardware-pending: this checks the logic
// and the exact commands, not the radio.
//
// Run (rig/test_wifi.py does this): ucode in the netsim-router image, with both modules on the search path.
//   FIX=<fixtures dir> ucode -L '<dir>/*.uc' -L '/usr/lib/ucode/*.so' rig/test_wifi_unit.uc

import * as uloop from 'uloop';
import { readfile } from 'fs';
import * as Hw from 'netsim.wifi_hw';
import * as Wifi from 'netsim.wifi';

const FIX = getenv('FIX') ?? '/src/rig/fixtures/wifi';
let failures = 0, passed = 0;

function fixture(name) { return readfile(FIX + '/' + name) ?? die('missing fixture ' + name); }
function check(cond, what) {
	if (cond) { passed++; return; }
	failures++;
	print('FAIL: ', what, '\n');
}
function eq(a, b, what) { check(sprintf('%J', a) == sprintf('%J', b), sprintf('%s: got %J, want %J', what, a, b)); }

// ---- fake command layer ----------------------------------------------------------------------------

let S;
function fresh(status_fixture, with_ap) {
	S = {
		status: json(fixture(status_fixture)),
		objs: {},
		files: {},
		calls: [],
		runs: [],
		iw_dev: fixture('iw-dev-phy0-ap0-info.FROM-SOURCE.txt'),
		iw_phy: fixture('iw-phy0-info.txt'),
		set_fails: false,
	};
	if (with_ap) S.objs['hostapd.phy0-ap0'] = json(fixture('hostapd.phy0-ap0.get_clients.FROM-SOURCE.json'));
	let list = filter(split(fixture('ubus-list.wifi-off.txt'), '\n'), (l) => length(l) && substr(l, 0, 1) != '#');
	S.list = [ ...list, ...keys(S.objs) ];
}

const io = {
	call: (obj, method, args) => {
		push(S.calls, [ obj, method, args ]);
		if (obj == 'network.wireless' && method == 'status') return S.status;
		if (method == 'get_clients') return S.objs[obj];
		return null;
	},
	list: () => S.list,
	error: () => null,
	run: (argv) => {
		push(S.runs, join(' ', argv));
		if (argv[1] == 'phy' && argv[3] == 'info') return { code: 0, out: S.iw_phy };
		if (argv[1] == 'dev' && argv[3] == 'info') return { code: 0, out: S.iw_dev };
		if (argv[3] == 'set') return S.set_fails ? { code: 1, out: 'command failed: Invalid argument (-22)' } : { code: 0, out: '' };
		return { code: 1, out: 'unexpected' };
	},
	readfile: (p) => {
		if (p == '/sys/class/net/phy0-ap0/phy80211/name') return 'phy0\n';
		return S.files[p];
	},
	writefile: (p, c) => { S.files[p] = c; return length(c); },
	unlink: (p) => { delete S.files[p]; return true; },
	lsdir: (p) => (p == '/sys/devices/platform/10300000.wmac/ieee80211') ? [ 'phy0' ] : null,
	mkdir: (p) => true,
};

// ---- fake controller context ---------------------------------------------------------------------------

let rules = {}, next_id = 1, events = [], t_ms = 1000000;
const ctx = {
	conn: null,
	log: (source, action, extra) => push(events, { source, action, ...(extra ?? {}) }),
	rules: () => rules,
	now: () => t_ms,
	iso: (ms) => sprintf('t%d', ms),
	status: () => ({ fake_status: true }),
	add_rule: (r, source, action, clamped) => {
		r.id = 'r-' + next_id;
		rules[r.id] = r;
		let e = Wifi.update(values(rules));
		if (e) { delete rules[r.id]; Wifi.update(values(rules)); return { status: 500, body: { error: { code: 'engine_error', message: e } } }; }
		next_id++;
		return { status: 200, body: { id: r.id, applied: r.applied ?? r.params, expires_at: 'x', hold: r.hold, clamped } };
	},
};

uloop.init();
Wifi.init(ctx);    // Hw.init(null)
Hw.set_io(io);

function api(method, path, body) { return Wifi.route(method, filter(split(path, '/'), length), body, 'api'); }
function calls(method) { return filter(S.calls, (c) => c[1] == method); }
function reset() { rules = {}; Wifi.clear(); }

// ---- engine: parsing recorded output ---------------------------------------------------------------------

fresh('network.wireless.status.wifi-off.json', false);
let rl = Hw.radios();
eq(length(rl), 1, 'wifi-off: one radio');
eq(rl[0].radio, 'radio0', 'wifi-off: radio name');
eq(rl[0].phy, 'phy0', 'wifi-off: phy from the bus path in sysfs');
eq(rl[0].ifaces, [], 'wifi-off: no interfaces');
eq(rl[0].restore, 'auto', 'wifi-off: no txpower option -> restore auto');
eq(Hw.serving(rl), [], 'wifi-off: no radio serves clients');
eq(Hw.bss_objects(), [], 'wifi-off: the global hostapd object is not a BSS');
eq(Hw.max_dbm('phy0'), 20.0, 'iw phy info: regulatory maximum 20 dBm');
eq(Hw.clients(), {}, 'wifi-off: no clients');

fresh('network.wireless.status.ap-up.FROM-SOURCE.json', true);
rl = Hw.radios();
eq(length(rl), 1, 'ap-up: the _source key is not a radio');
eq(rl[0].ifaces, [ { section: 'default_radio0', ifname: 'phy0-ap0', mode: 'ap' } ], 'ap-up: interface');
eq(rl[0].restore, 'fixed 1700', 'ap-up: txpower 17 in config -> restore "fixed 1700" (as mac80211.sh)');
eq(length(Hw.serving(rl)), 1, 'ap-up: radio0 serves clients');
eq(Hw.bss_objects(), [ 'hostapd.phy0-ap0' ], 'ap-up: one BSS object');
eq(Hw.clients(), { '02:00:5e:10:00:01': [ 'hostapd.phy0-ap0' ], '02:00:5e:10:00:02': [ 'hostapd.phy0-ap0' ] }, 'clients, MACs lower-cased');
eq(Hw.read_txpower('phy0-ap0'), 17.0, 'iw dev info: txpower');
eq(Hw.restore_spec({ txpower: '5' }), 'fixed 500', 'restore spec from a string option');
eq(Hw.restore_spec({ txpower: '5; reboot' }), 'auto', 'restore spec ignores junk');
eq(Hw.set_txpower('phy0; reboot', 'auto').ok, false, 'set_txpower refuses a bad phy name');

// ---- API: Wi-Fi off -> 409 everywhere ------------------------------------------------------------------------

fresh('network.wireless.status.wifi-off.json', false);
let r = api('POST', '/wifi/kick', { mac: '02:00:5e:10:00:01' });
eq([ r.status, r.body.error.code ], [ 409, 'wifi_unavailable' ], 'kick with Wi-Fi off: 409');
r = api('POST', '/wifi/kick', { mac: '02:00:5e:10:00:01', repeat_every_s: 10, duration_s: 60 });
eq(r.status, 409, 'repeated kick with Wi-Fi off: 409');
r = api('POST', '/wifi/txpower', { dbm: 5, duration_s: 60 });
eq([ r.status, r.body.error.code ], [ 409, 'wifi_unavailable' ], 'txpower with Wi-Fi off: 409');
r = api('POST', '/wifi/txpower', { radio: 'radio0', dbm: 5 });
eq(r.status, 409, 'txpower on a named radio without an AP: 409');
r = api('POST', '/wifi/restart', {});
eq(r.status, 409, 'restart with Wi-Fi off: 409');
eq(S.runs, [], 'Wi-Fi off: no iw command ran');
eq(length(calls('down')) + length(calls('del_client')), 0, 'Wi-Fi off: nothing was changed');
eq(api('GET', '/wifi').status, 200, 'GET /wifi with Wi-Fi off');
eq(Wifi.view().available, false, 'view: not available');
eq(Wifi.view().status, 'hardware-pending', 'view: hardware-pending');

// ---- validation (S10) ----------------------------------------------------------------------------------------

fresh('network.wireless.status.ap-up.FROM-SOURCE.json', true);
eq(api('POST', '/wifi/kick', {}).body.error.code, 'missing_field', 'kick needs mac');
eq(api('POST', '/wifi/kick', { mac: 'nope' }).body.error.code, 'invalid_value', 'kick: bad mac');
eq(api('POST', '/wifi/kick', { mac: '02:00:5e:10:00:01', foo: 1 }).body.error.code, 'unknown_field', 'kick: unknown field');
eq(api('POST', '/wifi/kick', { mac: '02:00:5e:10:00:01', repeat_every_s: 'x' }).body.error.code, 'invalid_type', 'kick: repeat type');
eq(api('POST', '/wifi/txpower', {}).body.error.code, 'missing_field', 'txpower needs dbm');
eq(api('POST', '/wifi/txpower', { dbm: '5' }).body.error.code, 'invalid_type', 'txpower: dbm type');
eq(api('POST', '/wifi/txpower', { dbm: 5, radio: 'radio9' }).status, 400, 'txpower: unknown radio');
eq(api('POST', '/wifi/txpower', { dbm: 5, radio: 'r;x' }).status, 400, 'txpower: bad radio name');
eq(api('GET', '/wifi/kick').status, 405, 'GET /wifi/kick: 405');
eq(api('POST', '/wifi/nope', {}).status, 404, 'unknown wifi endpoint');
eq(S.runs, [], 'invalid requests ran nothing');

// ---- F18 kick once ----------------------------------------------------------------------------------------------

r = api('POST', '/wifi/kick', { mac: '02:00:5E:10:00:01' });
eq(r.status, 200, 'kick once: 200');
eq(r.body.id, null, 'kick once: no rule');
eq(r.body.aps, [ 'hostapd.phy0-ap0' ], 'kick once: the AP it was on');
eq(calls('del_client'), [ [ 'hostapd.phy0-ap0', 'del_client', { addr: '02:00:5e:10:00:01', reason: 3, deauth: true } ] ], 'kick once: del_client args');
eq(length(keys(rules)), 0, 'kick once leaves no rule');
r = api('POST', '/wifi/kick', { mac: '02:00:5e:10:00:09' });
eq([ r.status, r.body.error.code ], [ 404, 'not_associated' ], 'kick a MAC that is not connected: 404');

S.calls = [];
r = api('POST', '/wifi/kick', { mac: '02:00:5e:10:00:02', ban_s: 120, reason: 8 });
eq(r.body.ban_s, 60, 'ban_s clamped to 60');
eq(calls('del_client')[0][2], { addr: '02:00:5e:10:00:02', reason: 8, deauth: true, ban_time: 60000 }, 'kick with ban: ban_time in ms');
eq(S.files['/tmp/netsim/wifi/bans'], 'hostapd.phy0-ap0 02:00:5e:10:00:02\n', 'ban marker for the watchdog');
S.calls = [];
reset();
eq(calls('del_client'), [ [ 'hostapd.phy0-ap0', 'del_client', { addr: '02:00:5e:10:00:02', ban_time: 0, ban_only: true } ] ], 'reset lifts the ban');
eq(S.files['/tmp/netsim/wifi/bans'], null, 'reset removes the ban marker');

// ---- F18 repeated kick: a rule ----------------------------------------------------------------------------------

S.calls = [];
r = api('POST', '/wifi/kick', { mac: '02:00:5e:10:00:01', repeat_every_s: 2, duration_s: 60, ban_s: 1 });
eq(r.status, 200, 'repeated kick: 200');
eq(r.body.id, 'r-1', 'repeated kick: a rule');
let kr = rules['r-1'];
eq([ kr.kind, kr.mode, kr.params.repeat_every_s ], [ 'wifi', 'kick', 5 ], 'repeat_every_s clamped to 5');
eq(kr.target.devices, [ '02:00:5e:10:00:01' ], 'kick rule targets the device');
eq(kr.kick_at, t_ms + 5000, 'next kick in 5 s');
eq(length(calls('del_client')), 1, 'first kick right away');
r = api('POST', '/wifi/kick', { mac: '02:00:5e:10:00:07', repeat_every_s: 30, duration_s: 60 });
eq([ r.status, type(r.body.warning) ], [ 200, 'string' ], 'repeated kick of an absent device: rule with a warning');
// The rule ends (expiry or DELETE /rules): the controller removes it and reconciles.
S.calls = [];
delete rules['r-1'];
Wifi.update(values(rules));
eq(calls('del_client'), [ [ 'hostapd.phy0-ap0', 'del_client', { addr: '02:00:5e:10:00:01', ban_time: 0, ban_only: true } ] ], 'rule end lifts its ban');
reset();

// ---- F19 txpower -------------------------------------------------------------------------------------------------

S.runs = [];
r = api('POST', '/wifi/txpower', { dbm: 30, duration_s: 60 });
eq(r.status, 200, 'txpower: 200');
eq(r.body.clamped, [ 'dbm' ], 'txpower: clamped to the regulatory maximum');
eq(r.body.applied, { radio: 'radio0', phy: 'phy0', dbm: 20, restore: 'fixed 1700', reported_dbm: 17.0 }, 'txpower: applied (reported = what iw dev says)');
check(index(S.runs, 'iw phy phy0 set txpower fixed 2000') >= 0, 'txpower: iw phy phy0 set txpower fixed 2000');
eq(S.files['/tmp/netsim/wifi/txpower'], 'phy0 fixed 1700\n', 'txpower marker: how to restore');
S.runs = [];
r = api('POST', '/wifi/txpower', { dbm: 3.4, duration_s: 60 });
eq(r.body.applied.dbm, 3, 'second rule: rounded to whole dBm');
check(index(S.runs, 'iw phy phy0 set txpower fixed 300') >= 0, 'newest rule wins');
S.runs = [];
delete rules[r.body.id];
Wifi.update(values(rules));
eq(S.runs[0], 'iw phy phy0 set txpower fixed 2000', 'removing the newest rule re-applies the older one');
S.runs = [];
rules = {};
Wifi.update(values(rules));
eq(S.runs, [ 'iw phy phy0 set txpower fixed 1700' ], 'expiry restores the radio\'s own setting');
eq(S.files['/tmp/netsim/wifi/txpower'], null, 'marker removed after restore');
S.set_fails = true;
r = api('POST', '/wifi/txpower', { dbm: 5, duration_s: 60 });
eq([ r.status, length(keys(rules)) ], [ 500, 0 ], 'iw failure: 500 and no rule');
S.set_fails = false;

// ---- reset and start: undo markers left by a dead controller (S4, S6) -----------------------------------------------

S.runs = []; S.calls = [];
S.files['/tmp/netsim/wifi/txpower'] = 'phy0 fixed 1700\nbad;line x\n';
S.files['/tmp/netsim/wifi/down'] = 'radio0\n';
S.files['/tmp/netsim/wifi/bans'] = 'hostapd.phy0-ap0 02:00:5e:10:00:05\nhostapd.x;y 02:00:5e:10:00:05\n';
let c = Wifi.clear();
eq(S.runs, [ 'iw phy phy0 set txpower fixed 1700' ], 'clear: restores txpower from the marker, skips bad lines');
eq(calls('up'), [ [ 'network.wireless', 'up', { device: 'radio0' } ] ], 'clear: brings up radios from the marker');
eq(length(calls('del_client')), 1, 'clear: lifts valid bans only');
eq(keys(S.files), [], 'clear: no markers left');

// ---- F31 restart and radios_down / radios_up (for the power-off feature) ---------------------------------------------

S.calls = [];
r = api('POST', '/wifi/restart', {});
eq([ r.status, r.body.restarted, r.body.clients_disconnected ], [ 200, [ 'radio0' ], 2 ], 'restart: radio0, 2 clients');
eq(calls('down'), [ [ 'network.wireless', 'down', { device: 'radio0' } ] ], 'restart: network.wireless down');
eq(S.files['/tmp/netsim/wifi/down'], 'radio0\n', 'restart: down marker while the radio is down');
eq(api('POST', '/wifi/restart', {}).status, 409, 'restart while restarting: 409');
// Power-off takes the radio too; the restart's timer must not bring it back.
eq(Wifi.radios_down('poweroff'), [], 'radios_down while already held: nothing new to take down');
let tm = uloop.timer(2500, () => uloop.end());
uloop.run();
eq(calls('up'), [], 'restart timer does not bring up a radio power-off still holds');
eq(Wifi.is_down(), true, 'is_down while power-off holds it');
eq(Wifi.radios_up('poweroff'), [ 'radio0' ], 'radios_up(poweroff) brings it back');
eq(calls('up'), [ [ 'network.wireless', 'up', { device: 'radio0' } ] ], 'one network.wireless up');
eq(S.files['/tmp/netsim/wifi/down'], null, 'down marker removed');
eq(Wifi.radios_up('poweroff'), [], 'radios_up is idempotent');

S.calls = [];
eq(Wifi.radios_down('poweroff'), [ 'radio0' ], 'radios_down(poweroff)');
eq(api('POST', '/wifi/kick', { mac: '02:00:5e:10:00:01' }).status, 200, 'fake hostapd still lists clients (real hostapd would not)');
eq(api('POST', '/wifi/restart', {}).status, 409, 'restart while powered off: 409');
reset();
eq(calls('up'), [ [ 'network.wireless', 'up', { device: 'radio0' } ] ], 'reset brings the radio up');
eq(Wifi.is_down(), false, 'after reset nothing is down');

// ---- S1: the requester's own Wi-Fi link is never cut -----------------------------------------------------------

function api_from(client, method, path, body) { return Wifi.route(method, filter(split(path, '/'), length), body, 'api', client); }
fresh('network.wireless.status.ap-up.FROM-SOURCE.json', true);
// client 192.168.1.20 is Wi-Fi client 02:00:5e:10:00:01; 192.168.1.30 is wired; 192.168.1.40 is known by lease only (wired).
S.files['/proc/net/arp'] = 'IP address       HW type     Flags       HW address            Mask     Device\n' +
	'192.168.1.20     0x1         0x2         02:00:5e:10:00:01     *        br-lan\n' +
	'192.168.1.30     0x1         0x2         02:00:5e:20:00:09     *        br-lan\n' +
	'192.168.1.50     0x1         0x0         00:00:00:00:00:00     *        br-lan\n';
S.files['/tmp/dhcp.leases'] = '1764900000 02:00:5e:20:00:0a 192.168.1.40 laptop *\n';
eq(Hw.mac_of_ip('192.168.1.20'), '02:00:5e:10:00:01', 'mac_of_ip from ARP');
eq(Hw.mac_of_ip('192.168.1.40'), '02:00:5e:20:00:0a', 'mac_of_ip from a lease');
eq(Hw.mac_of_ip('192.168.1.50'), null, 'incomplete ARP entry is no MAC');
S.calls = []; S.runs = [];
r = api_from('192.168.1.20', 'POST', '/wifi/kick', { mac: '02:00:5E:10:00:01' });
eq([ r.status, r.body.error?.code ], [ 409, 'would_cut_requester' ], 'kick own MAC (single): refused');
r = api_from('192.168.1.20', 'POST', '/wifi/kick', { mac: '02:00:5e:10:00:01', repeat_every_s: 10, duration_s: 30 });
eq([ r.status, r.body.error?.code ], [ 409, 'would_cut_requester' ], 'kick own MAC (repeating): refused');
r = api_from('192.168.1.30', 'POST', '/wifi/kick', { mac: '02:00:5e:20:00:09' });
eq(r.body.error?.code, 'would_cut_requester', 'kicking your own MAC is refused even from a cable (it may also be on Wi-Fi)');
r = api_from('192.168.1.20', 'POST', '/wifi/restart', {});
eq([ r.status, r.body.error?.code ], [ 409, 'would_cut_requester' ], 'restart from a Wi-Fi client: refused');
check(index(r.body.error.message, 'wired') >= 0, 'refusal says to use a wired connection');
r = api_from('192.168.1.20', 'POST', '/wifi/txpower', { dbm: 5, duration_s: 30 });
eq([ r.status, r.body.error?.code ], [ 409, 'would_cut_requester' ], 'txpower 5 dBm from a Wi-Fi client: refused');
r = api_from('192.168.1.20', 'POST', '/wifi/txpower', { dbm: 0.5, duration_s: 30 });
eq(r.status, 409, 'txpower 0.5 dBm from a Wi-Fi client: refused');
eq(length(calls('del_client')) + length(calls('down')) + length(S.runs), 0, 'refusals changed nothing');
eq(length(keys(rules)), 0, 'refusals made no rule');
r = api_from('192.168.1.20', 'POST', '/wifi/txpower', { dbm: 6, duration_s: 30 });
eq(r.status, 200, 'txpower 6 dBm from a Wi-Fi client: allowed');
r = api_from('192.168.1.20', 'POST', '/wifi/kick', { mac: '02:00:5e:10:00:02' });
eq(r.status, 200, 'a Wi-Fi client may kick another device');
r = api_from('192.168.1.30', 'POST', '/wifi/txpower', { dbm: 1, duration_s: 30 });
eq(r.status, 200, 'txpower 1 dBm from a wired requester: allowed');
r = api_from('192.168.1.99', 'POST', '/wifi/txpower', { dbm: 1, duration_s: 30 });
eq(r.status, 200, 'unknown (no ARP entry) requester: allowed');
r = api_from(null, 'POST', '/wifi/kick', { mac: '02:00:5e:10:00:01' });
eq(r.status, 200, 'internal call (scenario step, no client): no guard');
reset();
r = api_from('192.168.1.30', 'POST', '/wifi/restart', {});
eq(r.status, 200, 'restart from a wired requester: allowed');
reset();

print(sprintf('%d passed, %d failed\n', passed, failures));
exit(failures ? 1 : 0);

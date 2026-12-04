// Unit tests for netsim "Turn off" (F35) hardware layer: router/engine/power.uc and the port choice in
// router/controller/power.uc, fed with swconfig output recorded read-only on the TL-MR6400 v7
// (rig/fixtures/power/mr6400v7.json). Commands that would change the switch or Wi-Fi are only recorded.
//
// Run by rig/test_power.py (PowerUnit) in a throwaway netsim-router container:
//   ucode rig/test_power_unit.uc rig/fixtures/power/mr6400v7.json
// Prints one line per check and "OK <n>" at the end; exits 1 on the first failure.

'use strict';

import { readfile, writefile, unlink, stat } from 'fs';
import * as P from 'netsim.power';
import * as C from 'netsim.powerctl';

let rec = json(readfile(ARGV[0])).commands;
let n = 0;

function check(cond, what) {
	n++;
	if (!cond) { print('FAIL ', what, '\n'); exit(1); }
	print('ok   ', what, '\n');
}

let log = [], overrides = {}, nft_check_rc = 0;
function fake_run(cmd) {
	push(log, cmd);
	if (overrides[cmd] != null) return overrides[cmd];
	if (rec[cmd]) return rec[cmd];
	if (match(cmd, /^nft -c -f /)) return { code: nft_check_rc, out: '' };
	if (match(cmd, /^(nft |swconfig dev switch0 (port [0-9]+ set disable [01]|set apply)$)/)) return { code: 0, out: '' };
	return { code: 127, out: 'not recorded: ' + cmd };
}
let ubus_calls = [];
let radios = { radio0: { up: true } };
let fake_ubus = {
	call: function(obj, method, args) {
		push(ubus_calls, obj + ' ' + method);
		if (obj == 'network.wireless' && method == 'status') return radios;
		return {};
	},
};
const STATE = '/tmp/power-unit.state';
const NFT = '/tmp/power-unit.nft';
let cfg = { lan_dev: 'br-lan', lan_ip: '192.168.1.1', exempt_tcp: [ 8080, 22, 80 ] };
let req = { ip: '192.168.1.171', mac: '02:00:00:00:00:aa' };   // made-up MAC (no real MAC in tests)
unlink(STATE);

function fresh() {
	log = []; ubus_calls = []; overrides = {};
	P.init({ run: fake_run, ubus: fake_ubus, state_path: STATE, nft_path: NFT });
}
// The body of one chain in an nft table text (no regex: ucode's regex can't take [^}]).
function chain(t, name) {
	let i = index(t, 'chain ' + name + ' {');
	if (i < 0) return '';
	let rest = substr(t, i);
	return substr(rest, 0, index(rest, '\n\t}'));
}
function writes() { return filter(log, (c) => match(c, / set /) || match(c, /^nft (-f|delete)/)); }

// ---- switch layout from the recorded output ----------------------------------------------------
fresh();
let lay = P.switch_layout(cfg, null);
check(lay?.dev == 'switch0' && lay.cpu == 6, 'layout: switch0, CPU port 6');
check(sprintf('%J', lay.vids) == '[ 1 ]', 'layout: LAN bridge eth0.1 -> VLAN 1');
check(sprintf('%J', lay.lan_ports) == '[ 0, 1, 2 ]', 'layout: LAN ports 0 1 2 (WAN port 3 and CPU port 6 excluded)');
check(lay.link['0'] && !lay.link['1'] && !lay.link['2'], 'layout: link up on port 0 only');
check(!length(writes()), 'layout: read-only (no set commands)');

overrides = { 'swconfig list': { code: 127, out: 'sh: swconfig: not found' } };
check(P.switch_layout(cfg, null) == null, 'layout: no swconfig (the rig) -> no switch');
overrides = {};
check(P.switch_layout(cfg, 'switch9')?.error != null, 'layout: unknown configured switch is an error');

// ---- which ports to cut ------------------------------------------------------------------------------
let c = C.choose_ports(lay, false, null);
check(c.kept == 0 && sprintf('%J', c.cut) == '[ 1, 2 ]', 'ports: wired requester, one link up -> keep 0, cut 1 2');
c = C.choose_ports(lay, false, 0);
check(c.kept == 0 && sprintf('%J', c.cut) == '[ 1, 2 ]', 'ports: admin_port 0 -> keep 0, cut 1 2');
check(C.choose_ports(lay, false, 1).error?.code == 'admin_port_mismatch', 'ports: admin_port without link is refused');
check(C.choose_ports(lay, false, 3).error?.code == 'bad_config', 'ports: admin_port 3 (WAN) is refused');
check(C.choose_ports(lay, false, -1).error?.code == 'bad_config', 'ports: malformed admin_port is refused');
c = C.choose_ports(lay, true, null);
check(c.kept == null && sprintf('%J', c.cut) == '[ 0, 1, 2 ]', 'ports: requester on Wi-Fi -> every wired LAN port can go');
let two = { ...lay, link: { '0': true, '1': true, '2': false } };
check(C.choose_ports(two, false, null).error?.code == 'admin_port_unknown', 'ports: two links and no admin_port -> refused');
c = C.choose_ports(two, false, 1);
check(c.kept == 1 && sprintf('%J', c.cut) == '[ 0, 2 ]', 'ports: two links, admin_port 1 -> keep 1');
let dis = { ...lay, disabled: { '0': false, '1': false, '2': true } };
c = C.choose_ports(dis, false, null);
check(sprintf('%J', c.cut) == '[ 1 ]', 'ports: an already-disabled port is left alone');

// ---- apply: off -> boot_lan -> boot_services -> on ------------------------------------------------------
fresh();
let p = { id: 'r-1', phase: 'off', requester: req, switch: 'switch0', cut_ports: [ 1, 2 ], wifi_down: true };
let r = P.apply(cfg, p);
check(r.ok, 'off: applied');
let w = writes();
check(w[0] == 'nft -f ' + NFT, 'off: bridge table loaded before any port is cut');
check(index(w, 'swconfig dev switch0 port 1 set disable 1') > 0 && index(w, 'swconfig dev switch0 port 2 set disable 1') > 0, 'off: ports 1 and 2 disabled');
check(index(w, 'swconfig dev switch0 set apply') > 0, 'off: switch apply');
check(!length(filter(w, (x) => match(x, /port (0|3|6) set/))), 'off: requester port 0, WAN port 3 and CPU port 6 untouched');
check(index(ubus_calls, 'network.wireless down') >= 0, 'off: Wi-Fi down (network.wireless down)');
check(readfile(STATE) == 'switch switch0\nport 1\nport 2\nwifi\n', 'off: state file for the watchdog');
let t = readfile(NFT);
check(index(chain(t, 'forward'), 'counter drop') >= 0, 'off: bridge forward drops');
check(index(t, 'ether saddr 02:00:00:00:00:aa ip daddr 192.168.1.1 tcp dport { 8080, 22, 80 } accept') >= 0, 'off: requester keeps API, SSH, LuCI (S1)');
check(index(t, 'ether saddr 02:00:00:00:00:aa ether type arp accept') >= 0, 'off: requester keeps ARP');
check(index(t, 'ether daddr 02:00:00:00:00:aa accept') >= 0, 'off: router may answer the requester');
check(substr(chain(t, 'input'), -30) == '\t\tcounter drop comment "power"', 'off: router silent to everyone else');
check(substr(chain(t, 'output'), -30) == '\t\tcounter drop comment "power"', 'off: router sends nothing to anyone else');

log = []; ubus_calls = [];
check(P.apply(cfg, p).ok && !length(writes()) && !length(ubus_calls), 'off: re-apply changes nothing');

log = []; ubus_calls = [];
p.phase = 'boot_lan';
check(P.apply(cfg, p).ok, 'boot_lan: applied');
w = writes();
check(index(w, 'swconfig dev switch0 port 1 set disable 0') >= 0 && index(w, 'swconfig dev switch0 port 2 set disable 0') >= 0, 'boot_lan: ports back on');
check(!length(ubus_calls), 'boot_lan: Wi-Fi still down');
t = readfile(NFT);
check(index(chain(t, 'forward'), 'drop') < 0, 'boot_lan: LAN devices reach each other again');
check(substr(chain(t, 'input'), -30) == '\t\tcounter drop comment "power"', 'boot_lan: router still silent');
check(readfile(STATE) == 'wifi\n', 'boot_lan: state file lists only Wi-Fi');

log = []; ubus_calls = [];
p.phase = 'boot_services';
check(P.apply(cfg, p).ok, 'boot_services: applied');
check(index(ubus_calls, 'network.wireless up') >= 0, 'boot_services: Wi-Fi up');
t = readfile(NFT);
check(index(t, 'ip daddr != { 192.168.1.1, 255.255.255.255 } counter drop') >= 0, 'boot_services: router answers, nothing routed');
check(stat(STATE) == null, 'boot_services: nothing left to undo -> no state file');

log = [];
check(P.apply(cfg, null).ok && index(writes(), 'nft delete table bridge netsim') >= 0, 'on: bridge table deleted');
check(!P.current().bridge_table && !length(P.current().ports_disabled), 'on: nothing applied');

// ---- clear: after a dead controller (state file only) ---------------------------------------------------
fresh();
writefile(STATE, 'switch switch0\nport 1\nport 2\nwifi\nport 6; reboot\n');
P.clear(cfg);
w = writes();
check(index(w, 'swconfig dev switch0 port 1 set disable 0') >= 0 && index(w, 'swconfig dev switch0 port 2 set disable 0') >= 0, 'clear: ports from the state file back on');
check(!length(filter(log, (x) => match(x, /reboot|port 6/))), 'clear: malformed state lines ignored (S10)');
check(index(ubus_calls, 'network.wireless up') >= 0, 'clear: Wi-Fi up');
check(index(w, 'nft delete table bridge netsim') >= 0 && stat(STATE) == null, 'clear: table and state file gone');

// ---- clear while off, through the Wi-Fi module -------------------------------------------------------------
let wcalls = [];
let wifi_mod = { radios_down: (o, r) => push(wcalls, 'down ' + o), radios_up: (o) => push(wcalls, 'up ' + o) };
log = []; ubus_calls = [];
P.init({ run: fake_run, ubus: fake_ubus, wifi: wifi_mod, state_path: STATE, nft_path: NFT });
p.phase = 'off';
P.apply(cfg, p);
P.clear(cfg);
check(sprintf('%J', wcalls) == '[ "down power", "up power" ]', 'wifi module: radios_down/radios_up with owner "power"');
check(index(writes(), 'swconfig dev switch0 port 1 set disable 0') >= 0 && stat(STATE) == null, 'reset while off: ports back, state file gone');

// ---- validation and probe ------------------------------------------------------------------------------------
fresh();
let bad_req = { ip: '1.2.3.4', mac: '02:00:00:00:00:aa; reboot' };
let bad_p = { ...p };
bad_p.requester = bad_req;
check(!P.apply(cfg, bad_p).ok, 'apply: malformed requester MAC rejected (S10)');
check(!length(writes()), 'apply: nothing done for a rejected requester');
nft_check_rc = 1;
check(P.bridge_supported(cfg) == false, 'probe: kernel without nft bridge support -> not supported');
fresh(); nft_check_rc = 0;
check(P.bridge_supported(cfg) == true, 'probe: nft -c accepts the bridge table -> supported');

unlink(NFT);
print('OK ', n, '\n');

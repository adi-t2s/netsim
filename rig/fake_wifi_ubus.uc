// TEST STAND-IN, rig only (the rig has no radio). Publishes the two ubus objects netsim's Wi-Fi layer talks to,
// shaped as on the router (fixtures in rig/fixtures/wifi/): `network.wireless` (netifd: one radio with access point
// phy0-ap0) and `hostapd.phy0-ap0` (hostapd: get_clients lists the MACs given on the command line). Calls that
// would change the radio (down, up, del_client) are only appended to /tmp/fake-wifi.log.
// This checks netsim's API logic and S1 guard end to end; it says nothing about the radio itself.
//   ucode fake_wifi_ubus.uc <client mac> [<client mac>...]

import * as ubus from 'ubus';
import * as uloop from 'uloop';
import { open } from 'fs';

const LOG = '/tmp/fake-wifi.log';
let macs = map(ARGV, lc);

function log(line) {
	let f = open(LOG, 'a');
	f.write(line + '\n');
	f.close();
}

const status = {
	radio0: {
		up: true, pending: false, autostart: true, disabled: false, retry_setup_failed: false,
		config: { type: 'mac80211', band: '2g', channel: '1', htmode: 'HT20', path: 'platform/10300000.wmac' },
		interfaces: [ { section: 'default_radio0', ifname: 'phy0-ap0', config: { mode: 'ap', network: [ 'lan' ] }, vlans: [], stations: [] } ],
	},
};

uloop.init();
let c = ubus.connect();
if (!c) die('no ubus\n');

c.publish('network.wireless', {
	status: { args: { device: '' }, call: (req) => status },
	up:     { args: { device: '' }, call: (req) => { log('up ' + req.args.device); return {}; } },
	down:   { args: { device: '' }, call: (req) => { log('down ' + req.args.device); return {}; } },
});

let clients = {};
for (let m in macs) clients[m] = { auth: true, assoc: true, authorized: true, aid: 1, signal: -50 };

c.publish('hostapd.phy0-ap0', {
	get_clients: { args: {}, call: (req) => ({ freq: 2412, clients }) },
	del_client: {
		args: { addr: '', reason: 0, deauth: false, ban_time: 0, ban_only: false },
		call: (req) => { log('del_client ' + sprintf('%J', req.args)); return {}; },
	},
});

log('ready');
uloop.run();

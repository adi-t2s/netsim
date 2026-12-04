// netsim DHCP runtime engine (F33 IP rotation): runtime-only dhcp-host entries for dnsmasq.
//
// Nothing here touches /etc/config/dhcp (S11). Each dnsmasq instance gets, in its runtime conf-dir
// (OpenWrt default /tmp/dnsmasq.<cfg>.d, bind-mounted into dnsmasq's jail):
//   <conf-dir>/netsim.conf     dhcp-hostsfile=<conf-dir>/netsim/hosts
//   <conf-dir>/netsim/hosts    one "mac,ip,lease" line per rotated device; empty = stock behaviour
// dnsmasq reads conf-dir files only at start (subdirectories are skipped) but re-reads the hosts file
// on SIGHUP. So the snippet stays for the rest of the boot once written (an empty hosts file changes
// nothing), and every rotation change, end, reset or watchdog clear is "rewrite hosts + SIGHUP".
//
// dnsmasq has to be restarted only when the running process started before the snippet existed: the
// first rotation after boot or install. That restart recreates the procd instance (service delete +
// init start) instead of `/etc/init.d/dnsmasq restart`: restart runs stop_service, which deletes the
// init script's "other DHCP server?" probe stamp, and the next start then spends ~3-4 s in udhcpc with
// nothing answering on :53 (measured on the rig: refused/timeouts for 3.5 s). The recreate path keeps the
// stamp and showed no lookup failures. It runs in the background so the controller never stalls.
// A dhcp-host entry with another address makes dnsmasq NAK the device's next renewal
// ("static lease available"); the device then asks again and gets the new address.
// /tmp is RAM, so a reboot is clean (S5); netsim-uninstall removes the snippet.

import { readfile, writefile, mkdir, lsdir, stat, popen } from 'fs';

const SNIPPET = 'netsim.conf';
let last = null;         // lines currently written, joined

function sh(cmd) {
	// Fixed command lines only; nothing from a request reaches them.
	let p = popen(cmd + ' 2>&1', 'r');
	let out = p ? (p.read('all') ?? '') : '';
	let code = p ? p.close() : -1;
	return { code, out: trim(out) };
}

// The conf-dir of each dnsmasq instance, from the configs the init script generated.
export function conf_dirs() {
	let dirs = [];
	for (let f in (lsdir('/var/etc') ?? [])) {
		if (!match(f, /^dnsmasq\.conf\.[A-Za-z0-9_]+$/)) continue;
		let m = match(readfile('/var/etc/' + f) ?? '', /(^|\n)conf-dir=([^,\n]+)/);
		if (m && match(m[2], /^\/tmp\/[A-Za-z0-9_.\/-]+$/) && index(dirs, m[2]) < 0) push(dirs, m[2]);
	}
	return dirs;
}

// SIGHUP through procd: on OpenWrt dnsmasq runs in ujail (own pid namespace); procd signals the jail,
// which passes it on. Signalling the ujail process directly by pid is not safe. No `killall -HUP dnsmasq`
// fallback: while the dnsmasq init script runs, procd may have no dnsmasq service (signal fails) and the
// init script's own process is named "dnsmasq", so killall would kill it mid-start and leave the LAN
// without DHCP and DNS. A dnsmasq that is (re)starting reads the current hosts file anyway.
function hup() {
	sh('ubus -t 3 call service signal \'{"name":"dnsmasq","signal":1}\'');
}

// Seconds since boot, 10 ms resolution: the clock /proc/<pid>/stat start times use.
function uptime() {
	return +(split(readfile('/proc/uptime') ?? '0', ' ')[0]);
}

// Start times (seconds since boot) of the running dnsmasq daemons (not the ujail wrappers).
function dnsmasq_starts() {
	let out = [];
	for (let pid in (lsdir('/proc') ?? [])) {
		if (!match(pid, /^\d+$/)) continue;
		let argv = split(readfile(`/proc/${pid}/cmdline`) ?? '', '\0');
		if (!match(argv[0] ?? '', /(^|\/)dnsmasq$/)) continue;
		let st = readfile(`/proc/${pid}/stat`);
		let rest = st ? split(substr(st, rindex(st, ')') + 2), ' ') : null;
		if (rest && length(rest) > 19) push(out, int(rest[19]) / 100.0);   // field 22: start, in USER_HZ (100) since boot
	}
	return out;
}

// true when every running dnsmasq started after the snippets were written (so it has read them).
// The snippet carries its write time on the boot clock ("# written <uptime>"), 10 ms resolution, compared
// strictly. File mtimes are whole seconds, and other parts of netsim (lookups.uc) also restart dnsmasq:
// a daemon started in the same second just before the snippet was written must not count as loaded
// (seen on the rig: it then never got the hosts file, and SIGHUPs re-read nothing).
function snippets_loaded(dirs) {
	let newest = 0;
	for (let d in dirs) {
		let m = match(readfile(d + '/' + SNIPPET) ?? '', /# written ([0-9.]+)/);
		if (!m) return false;           // missing, or written by an older netsim: rewrite and restart
		if (+m[1] > newest) newest = +m[1];
	}
	for (let t in dnsmasq_starts()) if (t <= newest) return false;
	return true;
}

function write_hosts(dirs, content) {
	for (let d in dirs) {
		mkdir(d + '/netsim');
		writefile(d + '/netsim/hosts', content);
	}
}

export function active() {
	for (let d in conf_dirs()) if (length(readfile(d + '/netsim/hosts') ?? '')) return true;
	return false;
}

// Remove every runtime DHCP change: empty the hosts file and SIGHUP. Always succeeds; fast (no restart).
// The snippet stays: with an empty hosts file it changes nothing, and keeping it saves the next rotation
// a dnsmasq restart.
export function clear() {
	let had = false;
	for (let d in conf_dirs()) {
		if (length(readfile(d + '/netsim/hosts') ?? '')) {
			had = true;
			writefile(d + '/netsim/hosts', '');
		}
	}
	if (had) hup();
	last = '';
}

// lines: [ "aa:bb:cc:dd:ee:ff,192.168.1.150,2m", ... ] (validated by the controller). Idempotent.
export function apply(lines) {
	let content = length(lines) ? join('\n', lines) + '\n' : '';
	if (content === last) return { ok: true };
	if (content == '') { clear(); return { ok: true }; }

	let dirs = conf_dirs();
	if (!length(dirs)) return { ok: false, where: 'dnsmasq', error: 'no dnsmasq conf-dir found under /var/etc' };
	write_hosts(dirs, content);
	for (let d in dirs)
		if (!match(readfile(d + '/' + SNIPPET) ?? '', /# written [0-9.]+/))
			writefile(d + '/' + SNIPPET, sprintf('# netsim IP rotation (runtime only; an empty hosts file changes nothing)\n# written %.2f\ndhcp-hostsfile=%s/netsim/hosts\n', uptime(), d));
	if (snippets_loaded(dirs))
		hup();
	else
		system('((ubus -t 5 call service delete \'{"name":"dnsmasq"}\'; /etc/init.d/dnsmasq start) >/dev/null 2>&1 </dev/null &)');
	last = content;
	return { ok: true };
}

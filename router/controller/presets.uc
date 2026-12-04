// Presets: built-in ones ship in /usr/share/netsim/presets.json (editable JSON).
// Custom presets live in /etc/netsim/presets.json and survive reboots (F23).

import { readfile, writefile, mkdir, rename } from 'fs';
import * as V from 'netsim.validate';

const BUILTIN = '/usr/share/netsim/presets.json';
const CUSTOM_DIR = '/etc/netsim';
const CUSTOM = CUSTOM_DIR + '/presets.json';

function load_file(path) {
	let s = readfile(path);
	if (!s) return {};
	try { let j = json(s); return (type(j) == 'object') ? j : {}; } catch (e) { return {}; }
}

export function builtin() { return load_file(BUILTIN); }
export function custom() { return load_file(CUSTOM); }

export function all() {
	let out = {};
	for (let k, v in builtin()) out[k] = { ...v, builtin: true };
	for (let k, v in custom()) out[k] = { ...v, builtin: false };
	return out;
}

export function get(name) { return all()[name]; }

function save(c) {
	mkdir(CUSTOM_DIR);
	writefile(CUSTOM + '.tmp', sprintf('%.J\n', c));
	rename(CUSTOM + '.tmp', CUSTOM);
}

export function put(name, body) {
	if (!V.is_name(name)) return V.err('invalid_value', 'preset names are 1-32 characters: a-z, 0-9, _ and -', 'name');
	if (builtin()[name]) return V.err('conflict', 'built-in presets cannot be changed; save under another name', 'name');
	let r = V.conditions(body, '', null);
	if (r.error) return r;
	let c = custom();
	c[name] = r.value;
	save(c);
	return { value: r.value, clamped: r.clamped };
}

export function del(name) {
	if (builtin()[name]) return V.err('conflict', 'built-in presets cannot be deleted', 'name');
	let c = custom();
	if (!c[name]) return V.err('not_found', 'no custom preset named ' + name, 'name');
	delete c[name];
	save(c);
	return { value: true };
}

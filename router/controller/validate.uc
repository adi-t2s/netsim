// Input validation for the netsim API (S10).
// Unknown fields, wrong types and malformed strings are rejected (4xx, nothing changes).
// Numbers outside their documented range are clamped, and the clamped fields are reported.

export const DURATION_DEFAULT = 300;
export const DURATION_MAX = 3600;

export function err(code, message, field) {
	return { error: { code, message, field } };
}

export function is_ipv4(s) {
	if (type(s) != 'string') return false;
	let m = match(s, /^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$/);
	if (!m) return false;
	for (let i = 1; i <= 4; i++) if (+m[i] > 255 || (length(m[i]) > 1 && substr(m[i], 0, 1) == '0')) return false;
	return true;
}

export function parse_cidr(s) {
	if (type(s) != 'string') return null;
	let m = match(s, /^([0-9.]+)\/([0-9]{1,2})$/);
	if (!m || !is_ipv4(m[1]) || +m[2] > 32) return null;
	// Normalise to the network address so tc/nft accept it.
	let o = map(split(m[1], '.'), (x) => +x);
	let ip = (o[0] << 24) | (o[1] << 16) | (o[2] << 8) | o[3];
	let bits = +m[2];
	let mask = bits ? ((0xffffffff << (32 - bits)) & 0xffffffff) : 0;
	ip = ip & mask;
	return sprintf('%d.%d.%d.%d/%d', (ip >> 24) & 255, (ip >> 16) & 255, (ip >> 8) & 255, ip & 255, bits);
}

export function is_mac(s) {
	return type(s) == 'string' && match(s, /^[0-9a-fA-F]{2}(:[0-9a-fA-F]{2}){5}$/) != null;
}

export function is_domain(s) {
	return type(s) == 'string' && length(s) <= 253 &&
		match(s, /^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z][a-z0-9-]{0,61}[a-z0-9]$/) != null;
}

export function is_name(s) {
	return type(s) == 'string' && match(s, /^[a-z0-9][a-z0-9_-]{0,31}$/) != null;
}

// Numeric fields shared by presets, conditions and brownout overrides.
export const CONDITION_FIELDS = {
	down_kbit:        [ 0, 1000000 ],
	up_kbit:          [ 0, 1000000 ],
	latency_ms:       [ 0, 10000 ],
	down_latency_ms:  [ 0, 5000 ],
	up_latency_ms:    [ 0, 5000 ],
	jitter_ms:        [ 0, 5000 ],
	down_jitter_ms:   [ 0, 5000 ],
	up_jitter_ms:     [ 0, 5000 ],
	jitter_corr_pct:  [ 0, 100 ],
	loss_pct:         [ 0, 100 ],
	down_loss_pct:    [ 0, 100 ],
	up_loss_pct:      [ 0, 100 ],
	burst_len:        [ 1, 100 ],
	corrupt_pct:      [ 0, 100 ],
	duplicate_pct:    [ 0, 100 ],
	reorder_pct:      [ 0, 100 ],
	// Bit error rate, e.g. 1e-6. netem has no BER: the engine turns it into a per-packet corruption rate.
	ber:              [ 0, 0.001 ],
};
export const LOSS_MODES = [ 'random', 'burst' ];
// Shape of the jitter around the delay. uniform = netem's default; constant delay = jitter 0.
export const DELAY_DISTS = [ 'uniform', 'normal', 'pareto', 'paretonormal' ];

// Check a number field; returns [value, clamped] or an error object.
export function number(v, field, range) {
	if (type(v) != 'int' && type(v) != 'double') return err('invalid_type', field + ' must be a number', field);
	if (v != v) return err('invalid_value', field + ' is not a number', field);
	let c = v;
	if (c < range[0]) c = range[0];
	if (c > range[1]) c = range[1];
	return [ c, c != v ];
}

// Validate a set of condition fields (preset, overrides, or direct values).
// allow: extra non-numeric keys permitted in this object.
export function conditions(obj, path, allow) {
	if (type(obj) != 'object') return err('invalid_type', path + ' must be an object', path);
	let out = {}, clamped = [];
	for (let k, v in obj) {
		let f = path ? path + '.' + k : k;
		if (allow && index(allow, k) >= 0) continue;
		if (k == 'loss_mode') {
			if (index(LOSS_MODES, v) < 0) return err('invalid_value', 'loss_mode must be "random" or "burst"', f);
			out.loss_mode = v;
			continue;
		}
		if (k == 'delay_dist') {
			if (index(DELAY_DISTS, v) < 0) return err('invalid_value', 'delay_dist must be "uniform", "normal", "pareto" or "paretonormal"', f);
			out.delay_dist = v;
			continue;
		}
		if (k == 'description') {
			if (type(v) != 'string' || length(v) > 200) return err('invalid_value', 'description must be a string of up to 200 characters', f);
			out.description = v;
			continue;
		}
		let range = CONDITION_FIELDS[k];
		if (!range) return err('unknown_field', 'unknown field ' + f, f);
		let r = number(v, f, range);
		if (type(r) == 'object') return r;
		// Bandwidth caps below 8 kbit/s (other than 0 = no cap) are raised to 8.
		if ((k == 'down_kbit' || k == 'up_kbit') && r[0] > 0 && r[0] < 8) r = [ 8, true ];
		out[k] = r[0];
		if (r[1]) push(clamped, f);
	}
	return { value: out, clamped };
}

// A destination: IPv4 address, CIDR or domain name.
export function dest_value(v, field) {
	if (is_ipv4(v)) return { value: { ip: v } };
	let c = parse_cidr(v);
	if (c) return { value: { cidr: c } };
	if (type(v) == 'string' && is_domain(lc(v))) return { value: { domain: lc(v) } };
	return err('invalid_value', field + ' must be an IPv4 address, CIDR or domain name', field);
}

export function target(t, path) {
	path ??= 'target';
	if (t == null) return { value: { devices: null, dest: null } };
	if (type(t) != 'object') return err('invalid_type', 'target must be an object', path);
	let devices = null, dest = null;
	for (let k, v in t) {
		if (k == 'devices') {
			if (v == null) continue;
			if (type(v) != 'array' || !length(v) || length(v) > 32) return err('invalid_value', 'target.devices must be a list of 1 to 32 IPv4 or MAC addresses', path + '.devices');
			devices = [];
			for (let i, d in v) {
				if (is_ipv4(d)) push(devices, d);
				else if (is_mac(d)) push(devices, lc(d));
				else return err('invalid_value', sprintf('target.devices[%d] is not an IPv4 or MAC address', i), sprintf('%s.devices[%d]', path, i));
			}
		}
		else if (k == 'dest') {
			if (v == null) continue;
			let d = dest_value(v, path + '.dest');
			if (d.error) return d;
			dest = d.value;
		}
		else return err('unknown_field', 'unknown field ' + path + '.' + k, path + '.' + k);
	}
	return { value: { devices, dest } };
}

export function duration(body) {
	let hold = body.hold;
	if (hold != null && type(hold) != 'bool') return err('invalid_type', 'hold must be true or false', 'hold');
	if (hold === true) return { value: { hold: true, duration_s: null }, clamped: [] };
	if (body.duration_s == null) return { value: { hold: false, duration_s: DURATION_DEFAULT }, clamped: [] };
	let r = number(body.duration_s, 'duration_s', [ 1, DURATION_MAX ]);
	if (type(r) == 'object') return r;
	return { value: { hold: false, duration_s: r[0] }, clamped: r[1] ? [ 'duration_s' ] : [] };
}

export function only_keys(obj, keys) {
	for (let k in obj)
		if (index(keys, k) < 0) return err('unknown_field', 'unknown field ' + k, k);
	return null;
}

// Free text shown to people (rule labels, device names). Valid UTF-8, no control characters,
// 1 to max characters, not only spaces. no_quotes also rejects ", ' and \.
// Returns the string or an error object. Text never reaches a shell; it is stored in JSON and UCI only.
export function text(v, field, max, no_quotes) {
	let bad = err('invalid_value', sprintf('%s must be 1 to %d printable characters%s', field, max,
		no_quotes ? ', without quotes or backslashes' : ''), field);
	if (type(v) != 'string') return err('invalid_type', field + ' must be a string', field);
	let n = length(v), chars = 0, blank = true;
	for (let i = 0; i < n; ) {
		let b = ord(v, i);
		if (b < 0x80) {
			if (b < 0x20 || b == 0x7f) return bad;
			if (no_quotes && (b == 0x22 || b == 0x27 || b == 0x5c)) return bad;
			if (b != 0x20) blank = false;
			i++;
		}
		else {
			let len = (b >= 0xc2 && b <= 0xdf) ? 2 : (b >= 0xe0 && b <= 0xef) ? 3 : (b >= 0xf0 && b <= 0xf4) ? 4 : 0;
			if (!len || i + len > n) return bad;
			for (let j = 1; j < len; j++) {
				let c = ord(v, i + j);
				if (c < 0x80 || c > 0xbf) return bad;
			}
			let c1 = ord(v, i + 1);
			if ((b == 0xc2 && c1 < 0xa0) ||                // C1 control characters
			    (b == 0xe0 && c1 < 0xa0) || (b == 0xf0 && c1 < 0x90) ||   // overlong forms
			    (b == 0xed && c1 > 0x9f) || (b == 0xf4 && c1 > 0x8f))     // surrogates, beyond U+10FFFF
				return bad;
			blank = false;
			i += len;
		}
		chars++;
	}
	if (chars < 1 || chars > max || blank) return bad;
	return v;
}

// Optional rule label: null or 1-64 printable characters.
export function label(body) {
	if (body.label == null) return { value: null };
	let t = text(body.label, 'label', 64, false);
	return (type(t) == 'object') ? t : { value: t };
}

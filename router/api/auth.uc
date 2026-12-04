// Panel password: a salted, iterated SHA-256 hash in /etc/config/netsim (option password_hash).
// Format: v1$<rounds>$<salt hex>$<hash hex>. The password itself is never stored.
// Used by the API (POST /login) and by /usr/sbin/netsim-passwd.

import { sha256 } from 'digest';
import { open } from 'fs';

export const ROUNDS = 5000;
export const MIN_LENGTH = 8;

export function derive(password, salt, rounds) {
	let h = sha256(salt + ':' + password);
	for (let i = 1; i < rounds; i++) h = sha256(h + salt);
	return h;
}

export function random_hex(bytes) {
	let f = open('/dev/urandom', 'r');
	let raw = f.read(bytes);
	f.close();
	let s = '';
	for (let i = 0; i < length(raw); i++) s += sprintf('%02x', ord(raw, i));
	return s;
}

export function make_hash(password) {
	let salt = random_hex(16);
	return sprintf('v1$%d$%s$%s', ROUNDS, salt, derive(password, salt, ROUNDS));
}

// Constant-time string comparison.
export function same(a, b) {
	if (type(a) != 'string' || type(b) != 'string' || length(a) != length(b)) return false;
	let d = 0;
	for (let i = 0; i < length(a); i++) d |= ord(a, i) ^ ord(b, i);
	return d == 0;
}

export function check(password, stored) {
	let m = match(stored ?? '', /^v1\$([0-9]+)\$([0-9a-f]{32})\$([0-9a-f]{64})$/);
	if (!m || type(password) != 'string') return false;
	let rounds = +m[1];
	if (rounds < 1 || rounds > 100000) return false;
	return same(derive(password, m[2], rounds), m[3]);
}

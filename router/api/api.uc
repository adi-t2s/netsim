{%
// netsim HTTP API: uhttpd ucode handler mounted at /api/v1.
// Checks the bearer token (S9), parses JSON, and forwards to the controller over ubus.
// uhttpd runs each request in a forked child, so the ubus connection is opened per request.

import { connect } from 'ubus';
import { cursor } from 'uci';
import { readfile, writefile, mkdir } from 'fs';
import * as Auth from 'netsim.auth';

const MAX_BODY = 65536;
const REASON = {
	'200': 'OK', '400': 'Bad Request', '401': 'Unauthorized', '404': 'Not Found', '405': 'Method Not Allowed',
	'409': 'Conflict', '413': 'Payload Too Large', '429': 'Too Many Requests', '500': 'Internal Server Error', '501': 'Not Implemented',
	'503': 'Service Unavailable',
};

function send(status, obj) {
	uhttpd.send(sprintf('Status: %d %s\r\nContent-Type: application/json\r\nCache-Control: no-store\r\n\r\n',
		status, REASON[status] ?? ''));
	uhttpd.send(sprintf('%J\n', obj));
}

function error(status, code, message, field) {
	send(status, { error: { code, message, field } });
}

// Constant-time string comparison.
function same(a, b) {
	if (type(a) != 'string' || type(b) != 'string' || length(a) != length(b)) return false;
	let d = 0;
	for (let i = 0; i < length(a); i++) d |= ord(a, i) ^ ord(b, i);
	return d == 0;
}

function authorized(env) {
	let token = cursor().get('netsim', 'main', 'token');
	if (!token || length(token) < 16) return false;
	let m = match(env.HTTP_AUTHORIZATION ?? '', /^Bearer ([A-Za-z0-9._~+\/=-]+)$/);
	return m != null && same(m[1], token);
}

// ---- panel password (POST /login) -------------------------------------------------------------
// Exchanges the panel password for the API token. The hash check takes ~0.4 s on the router; after
// LOGIN_MAX_FAILS wrong passwords in a row, logins are refused for LOGIN_LOCK_S seconds. Kept in /tmp (S5).
const LOGIN_STATE = '/tmp/netsim/login.json';
const LOGIN_MAX_FAILS = 5;
const LOGIN_LOCK_S = 60;

function login_state() {
	let s = null;
	try { s = json(readfile(LOGIN_STATE) ?? 'null'); } catch (e) { s = null; }
	return type(s) == 'object' ? s : { fails: 0, until: 0 };
}

function login_save(s) {
	mkdir('/tmp/netsim');
	writefile(LOGIN_STATE, sprintf('%J', s));
}

function login(env) {
	if (env.REQUEST_METHOD != 'POST') return error(405, 'method_not_allowed', 'use POST /login');
	let c = cursor();
	let stored = c.get('netsim', 'main', 'password_hash');
	if (!stored)
		return error(409, 'password_not_set', 'no panel password is set on this router; run netsim-passwd on it, or use the API token');
	let s = login_state();
	if (s.until > time())
		return error(429, 'too_many_attempts', sprintf('too many wrong passwords; try again in %d s', s.until - time()));
	let len = +(env.CONTENT_LENGTH ?? 0);
	if (len <= 0 || len > 1024) return error(400, 'invalid_value', 'send {"password": "..."}', 'password');
	let body = null;
	try { body = json(uhttpd.recv(len)); } catch (e) { body = null; }
	if (type(body) != 'object' || type(body.password) != 'string' || !length(body.password) || length(body.password) > 256)
		return error(400, 'invalid_value', 'send {"password": "..."}', 'password');
	if (!Auth.check(body.password, stored)) {
		s.fails = (s.fails ?? 0) + 1;
		if (s.fails >= LOGIN_MAX_FAILS) { s.fails = 0; s.until = time() + LOGIN_LOCK_S; }
		login_save(s);
		return error(401, 'wrong_password', 'wrong password', 'password');
	}
	if (s.fails || s.until) login_save({ fails: 0, until: 0 });
	let token = c.get('netsim', 'main', 'token');
	if (!token) return error(503, 'controller_unavailable', 'the router has no API token yet');
	send(200, { token });
}

// POST /password {password, current_password?}: set the panel password.
// No password set yet: anyone on the LAN may create it (first-time setup from the panel); returns the token.
// Password already set: needs the API token AND the current password.
function set_password(env) {
	if (env.REQUEST_METHOD != 'POST') return error(405, 'method_not_allowed', 'use POST /password');
	let c = cursor();
	let stored = c.get('netsim', 'main', 'password_hash');
	if (stored && !authorized(env))
		return error(401, 'unauthorized', 'a password is already set: send the API token and current_password to change it');
	let len = +(env.CONTENT_LENGTH ?? 0);
	if (len <= 0 || len > 1024) return error(400, 'invalid_value', 'send {"password": "..."}', 'password');
	let body = null;
	try { body = json(uhttpd.recv(len)); } catch (e) { body = null; }
	if (type(body) != 'object') return error(400, 'invalid_json', 'the request body must be a JSON object');
	for (let k in body)
		if (k != 'password' && k != 'current_password') return error(400, 'unknown_field', 'unknown field ' + k, k);
	let p = body.password;
	if (type(p) != 'string' || length(p) < Auth.MIN_LENGTH || length(p) > 256)
		return error(400, 'invalid_value', sprintf('password must be %d to 256 characters', Auth.MIN_LENGTH), 'password');
	if (stored) {
		let s = login_state();
		if (s.until > time())
			return error(429, 'too_many_attempts', sprintf('too many wrong passwords; try again in %d s', s.until - time()));
		if (!Auth.check(body.current_password, stored)) {
			s.fails = (s.fails ?? 0) + 1;
			if (s.fails >= LOGIN_MAX_FAILS) { s.fails = 0; s.until = time() + LOGIN_LOCK_S; }
			login_save(s);
			return error(401, 'wrong_password', 'the current password is wrong', 'current_password');
		}
	}
	c.set('netsim', 'main', 'password_hash', Auth.make_hash(p));
	c.commit('netsim');
	send(200, { ok: true, token: c.get('netsim', 'main', 'token') });
}

function parse_query(qs) {
	let q = {};
	for (let kv in split(qs ?? '', '&')) {
		if (!length(kv)) continue;
		let i = index(kv, '=');
		let k = uhttpd.urldecode(i < 0 ? kv : substr(kv, 0, i));
		q[k] = (i < 0) ? '' : uhttpd.urldecode(substr(kv, i + 1));
	}
	return q;
}

global.handle_request = function(env) {
	let method = env.REQUEST_METHOD;
	let path = env.PATH_INFO ?? '/';
	if (path == '') path = '/';

	if (path == '/health') {
		let conn = connect();
		let h = conn ? conn.call('netsim', 'health', {}) : null;
		return send(h ? 200 : 503, { status: h ? 'ok' : 'controller_down', version: h?.version ?? null });
	}

	if (path == '/login')
		return login(env);
	if (path == '/password')
		return set_password(env);

	if (!authorized(env))
		return error(401, 'unauthorized', 'missing or wrong token: send Authorization: Bearer <token>');

	let body = {};
	let len = +(env.CONTENT_LENGTH ?? 0);
	if (len > MAX_BODY) return error(413, 'too_large', 'request body is limited to 64 KB');
	if (len > 0) {
		let raw = uhttpd.recv(len);
		try { body = json(raw); }
		catch (e) { return error(400, 'invalid_json', 'the request body is not valid JSON'); }
		if (type(body) != 'object') return error(400, 'invalid_json', 'the request body must be a JSON object');
	}

	// uhttpd passes non-standard request headers only in env.headers (lower-case names).
	let source = lc(env.headers?.['x-netsim-source'] ?? 'api');
	if (!match(source, /^[a-z0-9_-]{1,32}$/)) source = 'api';
	let conn = connect();
	// client: the caller's address, so POST /power can keep that device's access (S1). Set by uhttpd itself.
	let client = env.REMOTE_ADDR ?? '';
	let res = conn ? conn.call('netsim', 'api', { method, path, body, query: parse_query(env.QUERY_STRING), source, client }) : null;
	if (!res) return error(503, 'controller_unavailable', 'the netsim controller is not running');
	send(res.status ?? 500, res.body ?? {});
};
%}

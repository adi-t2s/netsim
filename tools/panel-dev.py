#!/usr/bin/env python3
"""Develop the netsim web panel on this computer.

Serves router/www from disk at http://127.0.0.1:8090 and forwards /api/v1/* to a router,
adding the Authorization header from a token file, so the panel works without typing the token.

    tools/panel-dev.py --router http://192.168.1.1:8080 --token-file ~/.netsim-token

Python 3 standard library only. Listens on 127.0.0.1 only. The token is never printed.
"""

import argparse
import http.server
import os
import posixpath
import sys
import urllib.error
import urllib.parse
import urllib.request

WWW = os.path.normpath(os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', 'router', 'www'))
TYPES = {'.html': 'text/html; charset=utf-8', '.js': 'text/javascript; charset=utf-8',
         '.css': 'text/css; charset=utf-8', '.svg': 'image/svg+xml', '.json': 'application/json'}
PASS_HEADERS = ('Content-Type', 'X-Netsim-Source')


def make_handler(router, token):
    class Handler(http.server.BaseHTTPRequestHandler):
        server_version = 'netsim-panel-dev'

        def log_message(self, fmt, *args):
            sys.stderr.write('%s %s\n' % (self.command, fmt % args))

        def _send(self, status, body, ctype):
            self.send_response(status)
            self.send_header('Content-Type', ctype)
            self.send_header('Content-Length', str(len(body)))
            self.send_header('Cache-Control', 'no-store')
            self.end_headers()
            if self.command != 'HEAD':
                self.wfile.write(body)

        def _static(self):
            path = urllib.parse.urlsplit(self.path).path
            rel = posixpath.normpath(urllib.parse.unquote(path)).lstrip('/')
            if rel in ('', '.'):
                rel = 'index.html'
            full = os.path.normpath(os.path.join(WWW, rel))
            if not full.startswith(WWW + os.sep) or not os.path.isfile(full):
                return self._send(404, b'not found\n', 'text/plain')
            with open(full, 'rb') as f:
                body = f.read()
            self._send(200, body, TYPES.get(os.path.splitext(full)[1], 'application/octet-stream'))

        def _proxy(self):
            url = router.rstrip('/') + self.path
            length = int(self.headers.get('Content-Length') or 0)
            data = self.rfile.read(length) if length > 0 else None
            req = urllib.request.Request(url, data=data, method=self.command)
            for h in PASS_HEADERS:
                if self.headers.get(h):
                    req.add_header(h, self.headers[h])
            # The token file wins, so a stale token kept by the browser cannot lock you out.
            # Without --token-file, the panel's own header is passed through.
            auth = ('Bearer ' + token) if token else self.headers.get('Authorization')
            if auth:
                req.add_header('Authorization', auth)
            try:
                with urllib.request.urlopen(req, timeout=10) as r:
                    body, status, ctype = r.read(), r.status, r.headers.get('Content-Type', 'application/json')
            except urllib.error.HTTPError as e:
                body, status, ctype = e.read(), e.code, e.headers.get('Content-Type', 'application/json')
            except (urllib.error.URLError, OSError) as e:
                # Look like an unreachable router to the panel.
                sys.stderr.write('router unreachable: %s\n' % getattr(e, 'reason', e))
                self.close_connection = True
                return
            self._send(status, body, ctype)

        def _route(self):
            if self.path.startswith('/api/v1/') or self.path == '/api/v1':
                self._proxy()
            elif self.command in ('GET', 'HEAD'):
                self._static()
            else:
                self._send(405, b'method not allowed\n', 'text/plain')

        do_GET = do_HEAD = do_POST = do_PUT = do_PATCH = do_DELETE = _route

    return Handler


def main():
    ap = argparse.ArgumentParser(description='Serve the netsim panel locally and proxy the API to a router.')
    ap.add_argument('--router', default='http://192.168.1.1:8080', help='router base URL (default %(default)s)')
    ap.add_argument('--token-file', help='file holding the API token; without it the panel asks for one')
    ap.add_argument('--port', type=int, default=8090, help='local port (default %(default)s)')
    a = ap.parse_args()
    token = None
    if a.token_file:
        with open(os.path.expanduser(a.token_file)) as f:
            token = f.read().strip()
        if not token:
            sys.exit('token file is empty')
    srv = http.server.ThreadingHTTPServer(('127.0.0.1', a.port), make_handler(a.router, token))
    print('panel: http://127.0.0.1:%d/  api -> %s  token: %s' % (a.port, a.router, 'from file' if token else 'none'))
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        pass


if __name__ == '__main__':
    main()

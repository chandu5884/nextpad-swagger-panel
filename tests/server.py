"""Test servers without CORS headers: 8941 is the API, 8942 is another site."""
import json, threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

class Handler(BaseHTTPRequestHandler):
    def reply(self, status, body=b'', headers=()):
        self.send_response(status)
        for k, v in headers: self.send_header(k, v)
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def handle_any(self):
        body = self.rfile.read(int(self.headers.get('Content-Length') or 0))
        if self.path == '/empty': return self.reply(204)
        if self.path == '/missing': return self.reply(404, b'{"gone":true}', [('Content-Type', 'application/json')])
        if self.path == '/binary': return self.reply(200, bytes(range(256)), [('Content-Type', 'application/octet-stream')])
        if self.path == '/cookie': return self.reply(200, b'{}', [('Set-Cookie', 'sid=kept'), ('Content-Type', 'application/json')])
        if self.path == '/away': return self.reply(302, headers=[('Location', 'http://127.0.0.1:8942/echo')])
        if self.path == '/near': return self.reply(302, headers=[('Location', '/echo')])
        if self.path == '/to-file': return self.reply(302, headers=[('Location', 'file:///etc/hosts')])
        echo = {'method': self.command, 'path': self.path, 'port': self.server.server_port,
                'headers': {k.lower(): v for k, v in self.headers.items()}, 'body': body.decode('latin-1')}
        self.reply(200, json.dumps(echo).encode(), [('Content-Type', 'application/json')])

    do_GET = do_POST = do_PUT = do_DELETE = do_PATCH = do_OPTIONS = handle_any
    def log_message(self, *args): pass

other = ThreadingHTTPServer(('127.0.0.1', 8942), Handler)
threading.Thread(target=other.serve_forever, daemon=True).start()
print('ready', flush=True)
ThreadingHTTPServer(('127.0.0.1', 8941), Handler).serve_forever()

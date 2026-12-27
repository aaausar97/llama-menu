"""Run a test against a private HTTP listener and a freshly released loopback port."""
import json
import os
from pathlib import Path
import socket
import socketserver
import subprocess
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler

root = Path(sys.argv[1])
model_id = ' fixture/alias.gguf '


class Probe(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        status, body = 200, b'{"status":"ok"}'
        if self.path in ('/v1/models', '/role-limit-models/v1/models', '/role-limit-reply/v1/models',
                          '/role-stall/v1/models', '/role-redirect/v1/models'):
            body = json.dumps({'data': [{'id': model_id}]}).encode()
            if self.path.startswith('/role-limit-models/'):
                body += b' ' * (64 * 1024)
            self.send_response(status)
            self.end_headers()
            self.wfile.write(body)
            return
        if self.path == '/redirect/health':
            self.send_response(302)
            self.send_header('Location', '/followed')
            self.end_headers()
            return
        if self.path in ('/followed', '/role-followed'):
            (root / self.path[1:]).touch()
        elif self.path in ('/stall/health', '/cancel/health'):
            marker = root / self.path.split('/')[1]
            marker.touch()
            self.connection.settimeout(5)
            if not self.connection.recv(1):
                marker.with_suffix('.closed').touch()
            return
        elif self.path == '/health':
            with (root / 'control').open('a') as log:
                print('health', file=log)
            home = root / 'home'
            if (home / 'occupied').exists():
                status = 401
            elif (home / 'gate').exists():
                # Only the startup request waits. Reports must finish before release.
                if not (home / 'loading').exists():
                    (home / 'loading').touch()
                    status, body = 503, b'{"error":{"message":"Loading model"}}'
                elif not (home / 'waiting').exists():
                    (home / 'waiting').touch()
                    for _ in range(500):
                        if (home / 'ready').exists():
                            break
                        time.sleep(.01)
        else:
            status = 404
        self.send_response(status)
        self.end_headers()
        self.wfile.write(body)

    def do_POST(self):
        payload = json.loads(self.rfile.read(int(self.headers['Content-Length'])))
        assert payload['model'] == model_id, payload
        if self.path == '/role-followed':
            (root / 'role-followed').touch()
            self.send_error(500)
            return
        if self.path == '/role-redirect/v1/chat/completions':
            self.send_response(307)
            self.send_header('Location', '/role-followed')
            self.end_headers()
            return
        if self.path == '/role-stall/v1/chat/completions':
            marker = root / 'role-stall'
            marker.touch()
            self.connection.settimeout(5)
            if not self.connection.recv(1):
                marker.with_suffix('.closed').touch()
            return
        if self.path in ('/v1/chat/completions', '/v1/embeddings'):
            with (root / 'role-hits').open('a') as log:
                print(self.path, file=log)
        if self.path == '/v1/embeddings':
            assert isinstance(payload['input'], str) and 0 < len(payload['input']) <= 16, payload
            body = b'{"data":[{"index":0,"embedding":[0.7,-0.25]}]}'
        else:
            assert self.path in ('/v1/chat/completions', '/role-limit-reply/v1/chat/completions'), self.path
            assert payload['max_tokens'] == 1 and payload['stream'] is False, payload
            assert len(payload['messages']) == 1 and payload['messages'][0]['role'] == 'user', payload
            body = b'{"object":"chat.completion","choices":[{"index":0,"message":{"role":"assistant","content":"x"}}]}'
            if self.path.startswith('/role-limit-reply/'):
                body += b' ' * (256 * 1024)
        self.send_response(200)
        self.end_headers()
        self.wfile.write(body)


with socket.socket(socket.AF_INET6) as raw, socket.socket(socket.AF_INET6) as offline6, \
        socket.socket() as offline, socketserver.ThreadingTCPServer(('127.0.0.1', 0), Probe) as server:
    raw.bind(('::1', 0))
    raw.listen()
    offline6.bind(('::1', 0))
    collision, free6 = raw.getsockname()[1], offline6.getsockname()[1]
    offline6.close()
    offline.bind(('127.0.0.1', 0))
    server.daemon_threads = True
    threading.Thread(target=server.serve_forever, daemon=True).start()
    port, refused = server.server_address[1], offline.getsockname()[1]
    assert 11434 not in (port, refused)
    # Darwin drops SYNs to a bound but non-listening socket instead of refusing.
    offline.close()
    os.environ.update(PROBE_URL=f'http://127.0.0.1:{port}', REFUSED_URL=f'http://127.0.0.1:{refused}',
                      COLLISION_PORT=str(collision), FREE_IPV6_PORT=str(free6))
    profile = f'''(version 1)(allow default)(deny network*)(deny signal)
        (allow signal (target self) (target children))
        (allow network-bind (local tcp "localhost:{collision}") (local tcp "localhost:{free6}") (local tcp "localhost:{refused}"))
        (allow network-inbound (local tcp "localhost:{collision}") (local tcp "localhost:{free6}") (local tcp "localhost:{refused}"))
        (allow network-outbound (remote tcp "localhost:{port}") (remote tcp "localhost:{refused}")
                                (remote tcp "localhost:{collision}") (remote tcp "localhost:{free6}"))'''
    sys.exit(subprocess.call(['/usr/bin/sandbox-exec', '-p', profile, *sys.argv[2:]]))

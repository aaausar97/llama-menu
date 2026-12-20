"""Run a test against a private HTTP listener and a freshly released loopback port."""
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


class Probe(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        status, body = 200, b'{"status":"ok"}'
        if self.path == '/redirect/health':
            self.send_response(302)
            self.send_header('Location', '/followed')
            self.end_headers()
            return
        if self.path == '/followed':
            (root / 'followed').touch()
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

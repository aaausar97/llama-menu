"""Exercise CLI ownership, spawn and Bearer probes using only private HTTP fixtures."""
import json
import os
from pathlib import Path
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

KEY = 'fixture_only_Llama_Backend_0123456789'
HOME = Path(os.environ.get('FIXTURE_HOME', sys.argv[1]))
MODEL_ID = ' fixture/advertised:model.gguf '


class Wire(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        key = self.server.key
        auth = self.headers.get('Authorization')
        if self.server.external or self.path == '/health':
            if auth is not None:
                (HOME / 'unexpected-auth').touch()
        status = 200
        if self.path == '/health':
            if not self.server.external and (HOME / 'loading').exists():
                status, body = 503, b'Loading'
            else:
                body = b'{"status":"ok"}'
        elif self.path == '/props':
            credential = 'missing' if auth is None else 'correct' if auth == f'Bearer {key}' else 'wrong'
            with (HOME / 'props-hits').open('a') as log:
                print(credential, file=log)
            if key is not None and not self.server.ignore_auth and (
                    credential != 'correct' or (HOME / 'deny-correct').exists()):
                status, body = 403, b'Unauthorized'
            else:
                body = b'{"total_slots":1,"model_path":"fixture.gguf"}'
        elif self.path == '/v1/models':
            self.record_role_request(auth)
            body = json.dumps({'data': [{'id': MODEL_ID}]}).encode()
        elif not self.server.ignore_auth and key is not None and auth != f'Bearer {key}':
            status, body = 401, b'Unauthorized'
        elif self.path == '/metrics':
            with (HOME / 'metrics-hits').open('a') as log:
                print('metrics', file=log)
            body = b'llamacpp:tokens_predicted_total 42\n'
        else:
            status, body = 404, b'Not found'
        self.send_response(status)
        self.end_headers()
        self.wfile.write(body)

    def record_role_request(self, auth):
        if self.server.external or auth != (None if self.server.key is None else f'Bearer {self.server.key}'):
            (HOME / 'unexpected-auth').touch()
        with (HOME / 'role-hits').open('a') as log:
            print(self.path, file=log)

    def do_POST(self):
        self.record_role_request(self.headers.get('Authorization'))
        payload = json.loads(self.rfile.read(int(self.headers['Content-Length'])))
        role = self.server.role
        assert payload['model'] == MODEL_ID, payload
        status = 200
        if self.path == '/v1/chat/completions':
            assert payload['max_tokens'] == 1 and payload['stream'] is False, payload
            assert len(payload['messages']) == 1 and payload['messages'][0]['role'] == 'user', payload
            if role == 'broken':
                body = {'error': {'message': f'private fixture diagnostic {KEY}'}}
            else:
                body = {'object': 'chat.completion', 'choices': [
                    {'index': 0, 'message': {'role': 'assistant', 'content': 'x'}, 'finish_reason': 'length'}]}
        elif self.path == '/v1/embeddings':
            assert isinstance(payload['input'], str) and 0 < len(payload['input']) <= 16, payload
            assert role == 'embeddings'
            body = {'object': 'list', 'data': [{'object': 'embedding', 'index': 0, 'embedding': [0.2, -1, 0]}]}
        else:
            status, body = 404, {}
        self.send_response(status)
        self.end_headers()
        self.wfile.write(json.dumps(body).encode())


def serve():
    args = sys.argv[2:]
    host, port = args[args.index('--host') + 1], int(args[args.index('--port') + 1])
    assert host == '127.0.0.1' and port != 11434
    key = os.environ.get('LLAMA_API_KEY')
    print(f'noisy fixture stdout: {key}', flush=True)
    print(f'noisy fixture stderr: {key}', file=sys.stderr, flush=True)
    rebind = HOME / 'rebind'
    rebound = HOME / 'rebound'
    ignore_auth = os.environ.get('FIXTURE_IGNORE_AUTH') == '1'
    native = any(n.startswith(('LLAMA_ARG_', 'AIP_')) or n in (
        'LLAMA_SERVER_CHILD_ROLE', 'LLAMA_SERVER_ROUTER_PORT') for n in os.environ)
    while True:
        with ThreadingHTTPServer((host, port), Wire) as server:
            server.key, server.external = key, False
            server.ignore_auth = ignore_auth
            server.role = os.environ.get('FIXTURE_ROLE', 'chat')
            server.timeout = 0.05
            (HOME / 'child.json').write_text(json.dumps({
                'pid': os.getpid(), 'native': native, 'key_in_argv': any(KEY in a for a in args),
                'ignores_auth': ignore_auth, 'received_key': key == KEY,
                'term_blocked': signal.SIGTERM in signal.pthread_sigmask(signal.SIG_BLOCK, []),
                'jinja': '--jinja' in args, 'restricted': any(a in args for a in ('--tools', '--ui-mcp-proxy')),
            }))
            if rebind.exists():
                rebind.unlink()
                rebound.touch()
            while not rebind.exists():
                server.handle_request()


def verify():
    helper, child = HOME / 'llama-launch', HOME / 'dummy-server'
    root = Path(__file__).resolve().parents[1]
    for wrapper in ('llama', 'models'):
        (HOME / wrapper).write_bytes((root / wrapper).read_bytes())
    child.write_text('#!/bin/bash\nexec /usr/bin/python3 "$FIXTURE_SCRIPT" --child "$@"\n')
    child.chmod(0o700)
    model = 'Qwen_Qwen3.5-9B-Q4_K_M.gguf'
    (HOME / model).touch()
    with socket.socket() as free:
        free.bind(('127.0.0.1', 0))
        port = free.getsockname()[1]
    assert port != 11434
    url = f'http://127.0.0.1:{port}'
    env = dict(os.environ, HOME=str(HOME), FIXTURE_HOME=str(HOME), FIXTURE_SCRIPT=str(Path(__file__).resolve()),
               LLAMA_MODELS_DIR=str(HOME), LLAMA_SERVER_BIN=str(child), LLAMA_SERVER_PORT=str(port), PROBE_URL=url,
               FIXTURE_IGNORE_AUTH='0',
               LLAMA_ARG_HOST='0.0.0.0', LLAMA_ARG_PORT='11434', LLAMA_ARG_TOOLS='all', LLAMA_ARG_AGENT='1',
               LLAMA_ARG_UI_MCP_PROXY='1', LLAMA_ARG_LOG_FILE=str(HOME / 'forbidden.log'), LLAMA_API_KEY='ambient-key',
               LLAMA_SERVER_ROUTER_PORT='11434', LLAMA_SERVER_CHILD_ROLE='download', AIP_MODE='PREDICTION', AIP_HTTP_PORT='11434')

    def run(command, *args, timeout=10, **overrides):
        if command == 'wire-test':
            argv = [helper, command, *args]
        elif command in ('serve', 'list', 'current'):
            argv = ['/bin/bash', HOME / 'models', command, *args]
        else:
            argv = ['/bin/bash', HOME / 'llama', command, *args]
        # A local-mode child legitimately inherits these files after the launcher exits.
        with tempfile.TemporaryFile() as out, tempfile.TemporaryFile() as err:
            result = subprocess.run(argv, env=dict(env, **overrides), stdout=out, stderr=err, timeout=timeout)
            out.seek(0)
            err.seek(0)
            output = out.read().decode() + err.read().decode()
            assert KEY not in output and 'private fixture diagnostic' not in output, 'secret diagnostic escaped to output'
            return result.returncode, output

    def ok(*args, **settings):
        code, output = run(*args, **settings)
        if code:
            owner = HOME / '.llama-menu/owner'
            state = owner.read_bytes() if owner.exists() else None
            info = process() if (HOME / 'child.json').exists() else None
            raise AssertionError(f'{output}\nOwner state: {state!r}\nFixture: {info}')
        return output

    def reject(message, *args, **settings):
        code, output = run(*args, **settings)
        assert code != 0 and message in output, f'expected refusal: {message} (exit {code}): {output}'

    def process():
        return json.loads((HOME / 'child.json').read_text())

    try:
        code, output = run('start', LLAMA_SERVER_ALLOW_REMOTE='0', FIXTURE_ROLE='broken')
        assert code != 0 and '/v1/chat/completions' in output and 'Server ready' not in output, (
            f'local start did not refuse a healthy but unusable chat backend (exit {code}): {output}')
        assert (HOME / 'role-hits').read_text().splitlines() == ['/v1/models', '/v1/chat/completions']
        assert ok('status', LLAMA_SERVER_ALLOW_REMOTE='0').strip() == 'Not running'
        print('PASS: local CLI rejects and reaps a healthy backend with an invalid chat response')
        loading = HOME / 'loading'
        loading.touch()
        hits = (HOME / 'role-hits').read_bytes()
        local = ok('start', LLAMA_SERVER_ALLOW_REMOTE='0', timeout=30)
        assert 'Server still loading (loading)' in local and 'Server ready' not in local, local
        local_pid = process()['pid']
        status = ok('status')
        assert 'CLI server (loading)' in status and f'PID: {local_pid} ' in status, status
        loading.unlink()
        listing = ok('list')
        assert 'CLI server (role not verified)' in listing and f'PID: {local_pid} ' in listing, listing
        assert (HOME / 'role-hits').read_bytes() == hits, 'loading or models list ran a role probe'
        status = ok('status')
        assert 'CLI server (ready)' in status and f'PID: {local_pid} ' in status, status
        assert (HOME / 'role-hits').read_bytes()[len(hits):].splitlines() == [b'/v1/models', b'/v1/chat/completions']
        assert 'CLI server (ready)' in ok('status')
        print('PASS: local startup timeout preserves the loading child; only explicit status proves and caches the role')
        reject('LLAMA_SERVER_ALLOW_REMOTE', 'restart', LLAMA_SERVER_ALLOW_REMOTE='true')
        assert 'noisy fixture stdout: None' in local and 'noisy fixture stderr: None' in local
        assert not process()['native'], 'inherited native vars reached real local-mode child'
        assert not process()['term_blocked'], 'SIGTERM was blocked in the managed child'
        hits = (HOME / 'role-hits').read_bytes()
        assert hits.splitlines()[-2:] == [b'/v1/models', b'/v1/chat/completions']
        for mode in ('missing', 'empty', 'denied', 'supervisor-denied', 'short', 'space', 'comma', 'control', 'invalid-utf8'):
            reject('Keychain', 'restart', LLAMA_SERVER_ALLOW_REMOTE='1', FIXTURE_CREDENTIAL=mode)
            assert process()['pid'] == local_pid and f'PID: {local_pid} ' in ok('status')
        for host in ('0.0.0.0', '::', '192.0.2.1'):
            reject('LLAMA_SERVER_HOST', 'restart', LLAMA_SERVER_ALLOW_REMOTE='1', LLAMA_SERVER_HOST=host)
            reject('LLAMA_SERVER_HOST', 'serve', model, LLAMA_SERVER_ALLOW_REMOTE='1', LLAMA_SERVER_HOST=host)
            assert process()['pid'] == local_pid and f'PID: {local_pid} ' in ok('status')
        print('PASS: invalid opt-in, missing/denied/malformed keys (including supervisor denial), and non-loopback binds leave the owned child running')
        assert (HOME / 'role-hits').read_bytes() == hits, 'local status reran inference'
        (HOME / 'rebind').touch()
        deadline = time.monotonic() + 2
        while not (HOME / 'rebound').exists() and time.monotonic() < deadline:
            time.sleep(0.01)
        assert (HOME / 'rebound').exists(), 'fixture did not rebind the listener'
        status = ok('status')
        assert 'CLI server (role not verified)' in status and f'PID: {local_pid} ' in status, status
        assert (HOME / 'role-hits').read_bytes() == hits, 'status tried to verify the replacement socket'
        print('PASS: local readiness seal is not reused after a same-process socket rebind')

        with ThreadingHTTPServer(('127.0.0.1', 0), Wire) as external:
            external.key, external.external = None, True
            external.ignore_auth = False
            thread = threading.Thread(target=external.serve_forever, daemon=True)
            thread.start()
            try:
                occupied = str(external.server_port)
                reject('occupied', 'restart', LLAMA_SERVER_ALLOW_REMOTE='1', LLAMA_SERVER_PORT=occupied)
                assert process()['pid'] == local_pid
                assert 'external/unverified' in ok('status', LLAMA_SERVER_ALLOW_REMOTE='1', LLAMA_SERVER_PORT=occupied)
            finally:
                external.shutdown()
                thread.join()

        for args, role, path in ((('restart',), 'chat', 'chat/completions'),
                                 (('serve', model), 'embeddings', 'embeddings')):
            hits = (HOME / 'role-hits').read_bytes()
            output = ok(*args, LLAMA_SERVER_ALLOW_REMOTE='1', FIXTURE_ROLE=role, LLAMA_SERVER_ROLE=role)
            assert 'noisy fixture' not in output and f'Server ready on {url}' in output, output
            verified_hits = (HOME / 'role-hits').read_bytes()
            assert verified_hits[len(hits):].splitlines() == [b'/v1/models', f'/v1/{path}'.encode()]
            child_info = process()
            assert child_info['jinja'] == (role == 'chat')
            assert not any(child_info[k] for k in ('native', 'key_in_argv', 'restricted'))
            for command in ('status', 'list'):
                status = ok(command, LLAMA_SERVER_ALLOW_REMOTE='0')
                assert 'CLI server (ready)' in status and 'authenticated loopback' in status, status
                assert f'(/v1/{path})' in status, status
            hits = (HOME / 'props-hits').read_bytes()
            for command in ('status', 'list'):
                status = ok(command, FIXTURE_CREDENTIAL='denied')
                assert 'backend authentication not verified' in status and 'authenticated loopback' not in status, status
            assert ok('current', FIXTURE_CREDENTIAL='denied').strip() == model
            assert (HOME / 'props-hits').read_bytes() == hits, 'missing credential or current triggered a proof'
            deny = HOME / 'deny-correct'
            deny.touch()
            try:
                for command in ('status', 'list'):
                    status = ok(command)
                    assert 'backend authentication not verified' in status and 'authenticated loopback' not in status
                    assert '— ready' not in status and f'PID: {child_info["pid"]} ' in status, status
            finally:
                deny.unlink()
            snapshot = bytes.fromhex(subprocess.check_output(
                ['/usr/bin/xattr', '-px', 'com.llama-menu.status', HOME / '.llama-menu/owner'], text=True))
            assert KEY.encode() not in snapshot and json.loads(snapshot)['authenticated'] is True
            assert KEY.encode() not in (HOME / '.llama-menu/owner').read_bytes()
            seal = bytes.fromhex(subprocess.check_output(
                ['/usr/bin/xattr', '-px', 'com.llama-menu.role', HOME / '.llama-menu/owner'], text=True))
            assert KEY.encode() not in seal and MODEL_ID.encode() not in seal
            assert (HOME / 'role-hits').read_bytes() == verified_hits, 'auth status reran inference'
            print(ok('wire-test', url, str(child_info['pid'])).strip())
        assert (HOME / 'metrics-hits').read_text().splitlines() == ['metrics', 'metrics'], 'mismatched socket received metrics'
        assert not (HOME / 'unexpected-auth').exists() and not (HOME / 'forbidden.log').exists()
        print('PASS: both CLI auth paths suppress noisy child output; no key in argv or ownership state, no credential on health/preflight/discovery')

        ok('stop')
        code, output = run('start', LLAMA_SERVER_ALLOW_REMOTE='1', FIXTURE_ROLE='broken')
        assert code != 0 and '/v1/chat/completions' in output and 'Server ready' not in output, output
        assert ok('status', LLAMA_SERVER_ALLOW_REMOTE='0').strip() == 'Not running'
        print('PASS: authenticated CLI rejects and reaps a healthy backend with an invalid chat response')
        hits = (HOME / 'role-hits').read_bytes()
        for args in (('start',), ('serve', model)):
            (HOME / 'child.json').unlink()
            (HOME / 'props-hits').write_text('')
            code, output = run(*args, LLAMA_SERVER_ALLOW_REMOTE='1', FIXTURE_IGNORE_AUTH='1')
            info = process()
            assert info['ignores_auth'] and info['received_key'], 'expected a newly launched auth-ignoring child with the fixture key'
            assert code != 0 and 'backend authentication not verified' in output and 'Server ready' not in output, (
                f'{args[0]} did not refuse the auth-ignoring backend (exit {code}): {output}')
            assert 'noisy fixture' not in output, output
            assert (HOME / 'props-hits').read_text().splitlines() == ['missing'], 'key sent to auth-ignoring backend'
            assert (HOME / 'role-hits').read_bytes() == hits, 'role probed before authentication proof'
            try:
                os.kill(info['pid'], 0)
            except ProcessLookupError:
                pass
            else:
                raise AssertionError(f'{args[0]} returned without reaping the refused child')
            assert ok('status', LLAMA_SERVER_ALLOW_REMOTE='0').strip() == 'Not running'
        assert not (HOME / 'unexpected-auth').exists() and not (HOME / 'forbidden.log').exists()
        print('PASS: both CLI auth paths refuse and reap a backend that ignores its key')
    finally:
        run('stop')


if sys.argv[1] == '--child':
    serve()
else:
    verify()

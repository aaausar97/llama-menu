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
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

KEY = 'fixture_only_Llama_Backend_0123456789'
HOME = Path(os.environ.get('FIXTURE_HOME', sys.argv[1]))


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
            body = b'{"data":[{"id":"fixture"}]}'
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


def serve():
    args = sys.argv[2:]
    host, port = args[args.index('--host') + 1], int(args[args.index('--port') + 1])
    assert host == '127.0.0.1' and port != 11434
    key = os.environ.get('LLAMA_API_KEY')
    print(f'noisy fixture stdout: {key}', flush=True)
    print(f'noisy fixture stderr: {key}', file=sys.stderr, flush=True)
    with ThreadingHTTPServer((host, port), Wire) as server:
        server.key, server.external = key, False
        server.ignore_auth = os.environ.get('FIXTURE_IGNORE_AUTH') == '1'
        native = any(n.startswith(('LLAMA_ARG_', 'AIP_')) or n in (
            'LLAMA_SERVER_CHILD_ROLE', 'LLAMA_SERVER_ROUTER_PORT') for n in os.environ)
        (HOME / 'child.json').write_text(json.dumps({
            'pid': os.getpid(), 'native': native, 'key_in_argv': any(KEY in a for a in args),
            'ignores_auth': server.ignore_auth, 'received_key': key == KEY,
            'term_blocked': signal.SIGTERM in signal.pthread_sigmask(signal.SIG_BLOCK, []),
            'jinja': '--jinja' in args, 'restricted': any(a in args for a in ('--tools', '--ui-mcp-proxy')),
        }))
        server.serve_forever()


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

    def run(command, *args, **overrides):
        if command == 'wire-test':
            argv = [helper, command, *args]
        elif command in ('serve', 'list', 'current'):
            argv = ['/bin/bash', HOME / 'models', command, *args]
        else:
            argv = ['/bin/bash', HOME / 'llama', command, *args]
        # A local-mode child legitimately inherits these files after the launcher exits.
        with tempfile.TemporaryFile() as out, tempfile.TemporaryFile() as err:
            result = subprocess.run(argv, env=dict(env, **overrides), stdout=out, stderr=err, timeout=10)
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

    needs_stop = True
    try:
        local = ok('start', LLAMA_SERVER_ALLOW_REMOTE='0')
        local_pid = process()['pid']
        reject('LLAMA_SERVER_ALLOW_REMOTE', 'restart', LLAMA_SERVER_ALLOW_REMOTE='true')
        assert 'noisy fixture stdout: None' in local and 'noisy fixture stderr: None' in local
        assert not process()['native'], 'inherited native vars reached real local-mode child'
        assert not process()['term_blocked'], 'SIGTERM was blocked in the managed child'
        for mode in ('missing', 'empty', 'denied', 'supervisor-denied', 'short', 'space', 'comma', 'control', 'invalid-utf8'):
            reject('Keychain', 'restart', LLAMA_SERVER_ALLOW_REMOTE='1', FIXTURE_CREDENTIAL=mode)
            assert process()['pid'] == local_pid and f'PID: {local_pid} ' in ok('status')
        for host in ('0.0.0.0', '::', '192.0.2.1'):
            reject('LLAMA_SERVER_HOST', 'restart', LLAMA_SERVER_ALLOW_REMOTE='1', LLAMA_SERVER_HOST=host)
            reject('LLAMA_SERVER_HOST', 'serve', model, LLAMA_SERVER_ALLOW_REMOTE='1', LLAMA_SERVER_HOST=host)
            assert process()['pid'] == local_pid and f'PID: {local_pid} ' in ok('status')
        print('PASS: invalid opt-in, missing/denied/malformed keys (including supervisor denial), and non-loopback binds leave the owned child running')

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

        for args in (('restart',), ('serve', model)):
            output = ok(*args, LLAMA_SERVER_ALLOW_REMOTE='1')
            assert 'noisy fixture' not in output and f'Server ready on {url}' in output, output
            child_info = process()
            assert child_info['jinja'] and not any(child_info[k] for k in ('native', 'key_in_argv', 'restricted'))
            for command in ('status', 'list'):
                status = ok(command, LLAMA_SERVER_ALLOW_REMOTE='0')
                assert 'CLI server (ready)' in status and 'authenticated loopback' in status, status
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
            print(ok('wire-test', url, str(child_info['pid'])).strip())
        assert (HOME / 'metrics-hits').read_text().splitlines() == ['metrics', 'metrics'], 'mismatched socket received metrics'
        assert not (HOME / 'unexpected-auth').exists() and not (HOME / 'forbidden.log').exists()
        print('PASS: both CLI auth paths suppress noisy child output; no key in argv or ownership state, no credential on health/preflight/discovery')

        ok('stop')
        needs_stop = False
        for args in (('start',), ('serve', model)):
            (HOME / 'child.json').unlink()
            (HOME / 'props-hits').write_text('')
            needs_stop = True
            code, output = run(*args, LLAMA_SERVER_ALLOW_REMOTE='1', FIXTURE_IGNORE_AUTH='1')
            info = process()
            assert info['ignores_auth'] and info['received_key'], 'expected a newly launched auth-ignoring child with the fixture key'
            assert code != 0 and 'backend authentication not verified' in output and 'Server ready' not in output, (
                f'{args[0]} did not refuse the auth-ignoring backend (exit {code}): {output}')
            assert 'noisy fixture' not in output, output
            assert (HOME / 'props-hits').read_text().splitlines() == ['missing'], 'key sent to auth-ignoring backend'
            try:
                os.kill(info['pid'], 0)
            except ProcessLookupError:
                needs_stop = False
            else:
                raise AssertionError(f'{args[0]} returned without reaping the refused child')
            assert ok('status', LLAMA_SERVER_ALLOW_REMOTE='0').strip() == 'Not running'
        assert not (HOME / 'unexpected-auth').exists() and not (HOME / 'forbidden.log').exists()
        print('PASS: both CLI auth paths refuse and reap a backend that ignores its key')
    finally:
        if needs_stop:
            run('stop')


if sys.argv[1] == '--child':
    serve()
else:
    verify()

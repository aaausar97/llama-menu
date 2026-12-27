"""Private executable fixtures. Only these PIDs can be inspected by the test builds."""
import contextlib
import os
from pathlib import Path
import re
import shutil
import socket
import subprocess
import sys
import threading
import unittest

root = Path(sys.argv[1]).resolve()
helper = root / 'llama-launch'
other = root / 'not-llama-server'
shutil.copy2(root / 'llama-server', other)
children = []


def bound(port=0, host='127.0.0.1', *, v6only=None, reuseport=False):
    sock = socket.socket(socket.AF_INET6 if ':' in host else socket.AF_INET)
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    if v6only is not None:
        sock.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, v6only)
    if reuseport:
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEPORT, 1)
    sock.bind((host, port))
    assert sock.getsockname()[1] != 11434
    return sock


@contextlib.contextmanager
def spawn(*sockets, binary='llama-server', **env):
    fds = [sock.fileno() for sock in sockets]
    proc = subprocess.Popen([root / binary, *map(str, fds)], pass_fds=fds, env=dict(os.environ, **env))
    children.append(proc.pid)
    os.environ['FIXTURE_PIDS'] = ','.join(map(str, children))
    try:
        yield proc.pid
    finally:
        proc.terminate()
        proc.wait(timeout=3)
        children.remove(proc.pid)
        os.environ['FIXTURE_PIDS'] = ','.join(map(str, children))


def report(command='status'):
    return subprocess.check_output([helper, command], text=True, timeout=6).strip()


def menu_observability():
    results = []
    (root / 'fixture.gguf').touch()
    shutil.copy2('models', root / 'models')
    metrics, models = root / 'metrics', root / 'models.json'
    initial = ('llamacpp:predicted_tokens_seconds 19\nllamacpp:prompt_tokens_seconds 64\n'
               'llamacpp:tokens_predicted_total 23\nllamacpp:prompt_tokens_total 101\n'
               'llamacpp:requests_processing 0\nllamacpp:requests_deferred 2\n')
    for kind in ('gui', 'cli'):
        metrics.write_text(initial)
        models.write_text('{"data":[{"id":" advertised/opaque:β "}]}\n')
        home = root / kind
        home.mkdir(mode=0o700)
        with bound() as spare:
            port = spare.getsockname()[1]
        fixture = dict(os.environ, HOME=str(home), CFFIXED_USER_HOME=str(home), LLAMA_MODELS_DIR=str(root),
                       LLAMA_SERVER_BIN=str(root / 'llama-server'), LLAMA_SERVER_HOST='127.0.0.1',
                       LLAMA_SERVER_PORT=str(port), MENU_FIXTURE='1',
                       METRICS_FILE=str(metrics), MODELS_FILE=str(models), FIXTURE_PIDS='',
                       CLOSE_AFTER=str(root / f'{kind}-close'), PATH='/usr/bin:/bin',
                       PROBE_URL=f'http://127.0.0.1:{port}')
        for name in ('READY_GATE', 'BLOCK_PROOF', 'AUTH_VIOLATION'):
            fixture.pop(name, None)
        if kind == 'gui':
            fixture.update(READY_GATE=str(root / 'ready'), BLOCK_PROOF=str(root / 'block-proof'),
                           AUTH_VIOLATION=str(root / 'auth-violation'))
        try:
            if kind == 'cli':
                launch = subprocess.check_output(['/bin/bash', root / 'models', 'serve', 'fixture.gguf'],
                                                 env=fixture, text=True, timeout=10)
                assert f'Server ready on http://127.0.0.1:{port}' in launch, launch
                status = subprocess.check_output([helper, 'status'], env=fixture, text=True, timeout=6)
                fixture['FIXTURE_PIDS'] = re.search(r'CLI server \(ready\).*?PID: (\d+)', status, re.S)[1]
            results.append(subprocess.run([root / 'menu-observability', kind], env=fixture, timeout=25).returncode)
        finally:
            if kind == 'cli':
                subprocess.run([helper, 'stop'], env=fixture, check=True, timeout=6)
    return not any(results)


def owned_direct(hosts, port):
    results = []
    for host in hosts:
        with bound(port, host):
            pass
        home = root / host
        home.mkdir(mode=0o700)
        metrics, models, requests = home / 'metrics', home / 'models.json', home / 'requests'
        ready = home / 'ready'
        ready.touch()
        (home / 'fixture.gguf').touch()
        models.write_text('{"data":[{"id":"direct-fixture"}]}')
        fixture = dict(os.environ, HOME=str(home), CFFIXED_USER_HOME=str(home),
                       LLAMA_MODELS_DIR=str(home), LLAMA_SERVER_BIN=str(root / 'llama-server'),
                       LLAMA_SERVER_HOST=host, LLAMA_SERVER_PORT=str(port), FIXTURE_PIDS='',
                       MENU_FIXTURE='1', MENU_DIRECT_HOST=host, MENU_DIRECT_LOG=str(requests),
                       METRICS_FILE=str(metrics), MODELS_FILE=str(models), READY_GATE=str(ready),
                       MENU_METRICS_STATUS=str(home / 'metrics-status'), PATH='/usr/bin:/bin')
        for name in ('BLOCK_PROOF', 'AUTH_VIOLATION', 'CLOSE_AFTER'):
            fixture.pop(name, None)
        stop = threading.Event()

        def advance():
            sample = 0
            while not stop.is_set():
                sample += 1
                staged = metrics.with_suffix('.next')
                staged.write_text(f'llamacpp:predicted_tokens_seconds {sample}\n'
                                  f'llamacpp:tokens_predicted_total {100 * sample}\n')
                staged.replace(metrics)
                if stop.wait(0.5):
                    return

        producer = threading.Thread(target=advance)
        producer.start()
        try:
            results.append(subprocess.run([root / 'menu-observability', 'direct'],
                                          env=fixture, timeout=48).returncode)
        finally:
            stop.set()
            producer.join()
        routes = requests.read_text().splitlines() if requests.exists() else []
        print(f'{host}:{port} owned fixture HTTP: {routes}', flush=True)
    return not any(results)


if len(sys.argv) == 5 and sys.argv[2] == '--owned-direct':
    sys.exit(not owned_direct(('127.0.0.1', sys.argv[3]), int(sys.argv[4])))


if sys.argv[2:] == ['--menu-only']:
    sys.exit(not menu_observability())


def profile_fixture(mode):
    home = root / mode
    home.mkdir(mode=0o700)
    for name in ('chat.gguf', 'nomic-embed-text-v1.5.Q4_K_M.gguf', 'reject.gguf'):
        (home / name).touch()
    with bound() as chat, bound() as embed, bound() as other_port, bound() as collision:
        ports = [sock.getsockname()[1] for sock in (chat, embed, other_port, collision)]
        for sock in (chat, embed, other_port):
            sock.close()
        collision.listen()
        with spawn(collision, binary=other.name) as pid:
            collision.close()
            fixture = dict(os.environ, HOME=str(home), CFFIXED_USER_HOME=str(home),
                           LLAMA_MODELS_DIR=str(home), LLAMA_SERVER_BIN=str(root / 'llama-server'),
                           LLAMA_SERVER_HOST='127.0.0.1', LLAMA_SERVER_PORT=str(ports[0]),
                           EMBEDDINGS_PORT=str(ports[1]), OTHER_PORT=str(ports[2]),
                           COLLISION_PORT=str(ports[3]), COLLISION_PID=str(pid), PROFILE_FIXTURE=str(home),
                           PATH='/usr/bin:/bin')
            fixture.pop('CLOSE_AFTER', None)
            if mode == 'profile-ui':
                controlled = home / 'controlled-llama-server'
                shutil.copy2(root / 'llama-server', controlled)
                fixture['CONTROLLED_SERVER'] = str(controlled)
                fixture['AUTH_VIOLATION'] = str(home / 'auth-violation')
            return subprocess.run([root / 'menu-observability', mode], env=fixture, timeout=35).returncode


if sys.argv[2:] in (['--profile'], ['--wrong-role'], ['--profile-ui']):
    sys.exit(profile_fixture(sys.argv[2][2:]))


mapped_loopback = '::ffff:127.0.0.1'


def mapped_listener():
    log = root / 'mapped-request'
    with bound(host=mapped_loopback, v6only=0) as mapped:
        mapped.listen()
        port = mapped.getsockname()[1]
        with spawn(mapped, REQUEST_LOG=str(log)) as pid:
            mapped.close()
            status = report()
            expected = f'External (read-only)  PID: {pid}  127.0.0.1:{port} — ready'
            observed = log.exists()
            assert status == expected and observed, f'{status}\nProbe observed: {observed}'


def mixed_family_listeners():
    v4_log, v6_log = root / 'mixed-v4-request', root / 'mixed-v6-request'
    with bound(reuseport=True) as ipv4:
        port = ipv4.getsockname()[1]
        with bound(port, mapped_loopback, v6only=0, reuseport=True) as mapped:
            ipv4.listen()
            mapped.listen()
            with spawn(ipv4, REQUEST_LOG=str(v4_log)) as v4, spawn(mapped, REQUEST_LOG=str(v6_log)) as v6:
                ipv4.close()
                mapped.close()
                status = report()
                expected = [f'External (read-only)  PID: {pid}  127.0.0.1:{port} — unknown'
                            for pid in (v4, v6)]
                v4_seen, v6_seen = v4_log.exists(), v6_log.exists()
                assert sorted(status.splitlines()) == sorted(expected) and not (v4_seen or v6_seen), (
                    f'{status}\nRequests observed: IPv4={v4_seen}, mapped IPv6={v6_seen}')
                # Try stale, formerly unique metrics targets for both owners.
                for pid in (v4, v6):
                    subprocess.run([root / 'inventory-tests', str(pid), 'shared'], check=True)
                assert not (v4_log.exists() or v6_log.exists()), 'metrics sent to a mixed-family listener'


with bound() as offline:
    url = f'http://127.0.0.1:{offline.getsockname()[1]}'
os.environ.update(PROBE_URL=url, PREFLIGHT_URL=url, HOME=str(root), LLAMA_MODELS_DIR=str(root))
mapped_tests = unittest.TestSuite(unittest.FunctionTestCase(case)
                                 for case in (mapped_listener, mixed_family_listeners))
mapped_result = unittest.TextTestRunner(verbosity=2).run(mapped_tests)
with bound() as first:
    first.listen()
    port = first.getsockname()[1]
    with spawn(first) as pid:
        first.close()
        status = report()
        assert f'127.0.0.1:{port}' in status and str(pid) in status and 'read-only' in status, status
        assert 'ready' in status and status.count(f':{port}') == 1, status
        print('PASS: independent non-default listener:', status)
        subprocess.run([root / 'inventory-tests', str(pid)], check=True)
        with bound() as second, bound(host='::1') as sixth, bound() as unrelated, bound() as raw:
            for sock in (second, sixth, unrelated, raw):
                sock.listen()
            marker = root / 'unexpected'
            with spawn(second, sixth) as multi, spawn(unrelated, binary=other.name, REQUEST_LOG=str(marker)) as foreign, \
                    spawn(raw, RAW='1') as invalid, spawn() as idle:
                status = report()
                assert status == report('current') and report('list-status') == '\0' + status + '\0', status
                assert status.count(f'PID: {multi} ') == 2 and status.count('ready') == 3, status
                assert f'[::1]:{sixth.getsockname()[1]}' in status and f':{second.getsockname()[1]}' in status
                assert f'PID: {foreign} ' not in status and not marker.exists(), status
                assert f'PID: {idle}  no observed listener — unknown' in status, status
                line = next(s for s in status.splitlines() if f'PID: {invalid} ' in s)
                assert 'ready' not in line and 'tokens' not in status and 'Model:' not in status, status
                assert subprocess.run([helper, 'stop'], stderr=subprocess.PIPE).returncode != 0
                assert report() == status
                print('PASS: multiple processes/listeners, IPv6, unrelated HTTP, raw TCP, no listener, NUL reports and refused stop')
        with bound() as shared:
            shared.listen()
            with spawn(shared) as one, spawn(shared) as two:
                status = report()
                for owner in (one, two):
                    assert f'PID: {owner}  127.0.0.1:{shared.getsockname()[1]} — unknown' in status, status
                print('PASS: coincident listener owners never inherit readiness')
            log = root / 'mixed-request'
            with spawn(shared, REQUEST_LOG=str(log)) as named, \
                    spawn(shared, binary=other.name, REQUEST_LOG=str(log)) as hidden:
                mixed = report()
                expected = f'PID: {named}  127.0.0.1:{shared.getsockname()[1]} — unknown'
                assert f'PID: {hidden} ' not in mixed, mixed
                assert expected in mixed and not log.exists(), mixed
                subprocess.run([root / 'inventory-tests', str(named), 'shared'], check=True)
                assert not log.exists(), 'metrics sent to a shared listener'
            with spawn(shared, REQUEST_LOG=str(log)) as sole:
                assert f'PID: {sole}  127.0.0.1:{shared.getsockname()[1]} — ready' in report()
                assert log.exists(), 'request marker did not record the unique probe'
                print('PASS: mixed owners hidden and unprobed, unique listener probed')
    assert 'Not running' in report()
    with bound(port) as restarted:
        restarted.listen()
        with spawn(restarted) as new:
            status = report()
            assert f'PID: {new} ' in status and f'PID: {pid} ' not in status and f':{port} — ready' in status, status
            print('PASS: exit and restart at the same endpoint')

with bound(host='::1') as unverified:
    unverified.listen()
    marker = root / 'unverified-request'
    port = unverified.getsockname()[1]
    with spawn(unverified, binary=other.name, REQUEST_LOG=str(marker)):
        os.environ.update(LLAMA_SERVER_HOST='::1', LLAMA_SERVER_PORT=str(port))
        try:
            status = report()
            assert f'Endpoint [::1]:{port}' in status and 'external/unverified' in status and marker.exists(), status
            os.environ['LLAMA_SERVER_PORT'] = ''
            status = report()
            assert 'LLAMA_SERVER_PORT' in status and 'external/unverified' not in status, status
        finally:
            del os.environ['LLAMA_SERVER_HOST'], os.environ['LLAMA_SERVER_PORT']
    print('PASS: configured IPv6 fallback is probed and labeled; invalid settings are reported')

model = 'fixture.gguf'
(root / model).touch()
marker = root / 'close'
with bound() as spare:
    launch_port = str(spare.getsockname()[1])
os.environ.update(LLAMA_SERVER_BIN=str(other), CLOSE_AFTER=str(marker))
with bound() as responder:
    responder.listen()
    with spawn(responder, binary=other.name, CLOSE_AFTER=''):
        os.environ['PROBE_URL'] = f'http://127.0.0.1:{responder.getsockname()[1]}'
        try:
            launch = subprocess.check_output([helper, 'models-serve', model], text=True, timeout=25,
                                             env=dict(os.environ, LLAMA_SERVER_PORT=launch_port))
            endpoint = re.search(r'Server ready on http://(127.0.0.1:\d+)', launch)
            assert endpoint and endpoint[1] != '127.0.0.1:11434', launch
            status = report()
            assert 'CLI server (ready)' in status and endpoint[1] in status and 'external/unverified' in status, status
            assert report('current') == model and report('list-status').startswith(str(root / model) + '\0')
            os.environ.update(LLAMA_SERVER_HOST='::1', LLAMA_SERVER_PORT='')
            try:
                status = report()
                assert 'LLAMA_SERVER_PORT' in status and endpoint[1] in status and 'CLI server (ready)' in status, status
                assert report('current') == model
            finally:
                del os.environ['LLAMA_SERVER_HOST'], os.environ['LLAMA_SERVER_PORT']
            with bound() as independent:
                independent.listen()
                with spawn(independent, CLOSE_AFTER='') as external:
                    label = f'External (read-only)  PID: {external} '
                    assert label in report()
                    path, listing, end = report('list-status').split('\0')
                    assert path == str(root / model) and label in listing and end == ''
                    current = report('current')
                    assert current == model, current
                    print('PASS: owned current single-line with multi-row status/list-status')
            marker.touch()
            status = report()
            assert 'CLI server (' in status and 'ready' not in status and model in status, status
            assert report('current') == model
        finally:
            subprocess.run([helper, 'stop'], check=True)
        assert 'external/unverified' in report()
        print('PASS: exact alternate child, actual startup URL, ownership independent of readiness and fallback')

menu_result = menu_observability()
profile_results = [profile_fixture(mode) for mode in ('wrong-role', 'profile', 'profile-ui')]
sys.exit(not (menu_result and mapped_result.wasSuccessful() and not any(profile_results)))

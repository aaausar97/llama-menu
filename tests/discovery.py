"""Private executable fixtures. Only these PIDs can be inspected by the test builds."""
import contextlib
import json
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
    assert sock.getsockname()[1] not in (8081, 11434)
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


if sys.argv[2:] == ['--selection-ui']:
    with bound() as spare:
        port = spare.getsockname()[1]
    sys.exit(not owned_direct(('127.0.0.1',), port))


if len(sys.argv) == 5 and sys.argv[2] == '--owned-direct':
    sys.exit(not owned_direct(('127.0.0.1', sys.argv[3]), int(sys.argv[4])))


if sys.argv[2:] == ['--menu-only']:
    sys.exit(not menu_observability())


def host_port_fixture(mode='host-port'):
    home = root / mode
    home.mkdir(mode=0o700)
    (home / 'fixture.gguf').touch()
    if mode == 'lifecycle-ui':
        (home / 'alternate.gguf').touch()
        (home / 'nomic-embed-text-v1.5.Q4_K_M.gguf').touch()
    # Hold all assignments simultaneously, including the IPv4 side of the
    # IPv6 port, so the negative probe has a distinct, unused destination.
    with bound() as old, bound() as early, bound() as late, bound() as spare:
        v6_port = spare.getsockname()[1]
        with bound(v6_port, '::1', v6only=1):
            ports = [s.getsockname()[1] for s in (old, early, late, spare)]
    fixture = dict(HOME=str(home), CFFIXED_USER_HOME=str(home), TMPDIR=str(root),
                   PATH='/usr/bin:/bin', LLAMA_MODELS_DIR=str(home),
                   LLAMA_SERVER_BIN=str(root / 'llama-server'), HOST_PORT_FIXTURE=str(home),
                   SENTINEL_BIN=str(other))
    if mode == 'lifecycle-ui':
        fixture['PROFILE_FIXTURE'] = str(home)
        (home / 'embed-ready').touch()
    fixture.update(zip(('OLD_PORT', 'EARLY_PORT', 'LATE_PORT', 'V6_PORT'), map(str, ports)))
    return subprocess.run([root / 'menu-observability', mode], env=fixture, timeout=55).returncode


if sys.argv[2:] in (['--host-port'], ['--lifecycle-ui']):
    sys.exit(host_port_fixture(sys.argv[2][2:]))


def check_refresh_trace(stderr, enabled, *, canary=False):
    events = [json.loads(line) for line in stderr.splitlines() if line.startswith('{"elapsed_ms":')]
    if not enabled:
        assert not events, 'trace emitted without exact launch opt-in'
        return
    assert events, 'no trace JSONL with LLAMA_MENU_REFRESH_TRACE=1'
    assert len(events) <= 256
    times = [record['elapsed_ms'] for record in events]
    assert times == sorted(times) and times[0] == 0 and times[-1] < 60_000
    assert all(set(record) == {'elapsed_ms', 'event'} and len(record['event']) == 1 for record in events)
    rows = [(record['elapsed_ms'], *next(iter(record['event'].items()))) for record in events]
    roles = {'chat', 'embeddings', 'external', 'unknown'}
    lanes = {'primary', 'secondary', 'external'}
    schema = {
        'tick': {'origin': {'timer', 'check', 'manual', 'launch'}, 'lane': lanes, 'role': roles,
                 'state': {'scheduled', 'inFlight', 'stopping', 'changing', 'inactive'}},
        'inventory': {'state': {'owned', 'ownerMissing', 'unowned'},
                      'selection': {'none', 'ambiguous', 'owned', 'external'},
                      'readiness': {'unknown', 'loading', 'ready', 'failed'}},
        'auth': {'state': {'notConfigured', 'publicOnly', 'notEligible', 'verified', 'unverified', 'changed'}},
        'roleProof': {'state': {'verified', 'failed', 'cancelled'}},
        'scrapeStart': {},
        'scrapeComplete': {'outcome': {'success', 'cancelled', 'timeout', 'authentication', 'unsupported', 'invalid', 'failed'}},
        'apply': {'state': {'live', 'reset', 'stale', 'unsupported', 'unavailable', 'discarded',
                            'authentication', 'notReported', 'checking', 'ambiguous'}},
        'shown': {'state': {'open', 'closed'}},
        'viewport': {'lane': lanes, 'role': roles, 'observation': {'publication', 'cooldown'},
                     'state': {'visible', 'clipped', 'noLayout', 'hidden', 'absent'}},
    }
    for elapsed, kind, payload in rows:
        assert type(elapsed) is int and elapsed >= 0
        enums = schema[kind]
        extra = set()
        if kind not in ('shown', 'viewport', 'tick') or 'poll' in payload:
            assert type(payload['poll']) is int and payload['poll'] > 0
            extra.add('poll')
        if kind in ('shown', 'viewport'):
            surface = payload['surface']
            assert set(surface) == {'popover', 'view'}
            assert all(type(value) is int and 0 < value <= 256 for value in surface.values())
            assert surface['popover'] != surface['view']
            extra.add('surface')
        if kind == 'viewport' and payload['state'] == 'visible':
            assert type(payload['decode']) is int and payload['decode'] >= 0
            extra.add('decode')
        if kind == 'scrapeComplete' and payload['outcome'] == 'success':
            sample = payload['sample']
            assert set(sample) <= {'n_decode_total', 'prompt_tokens_total', 'prompt_tokens_seconds'}
            for name, value in sample.items():
                assert type(value) in (int, float) and value >= 0
                assert name == 'prompt_tokens_seconds' or type(value) is int
            extra.add('sample')
        assert set(payload) == enums.keys() | extra, (kind, payload)
        assert all(payload[name] in values for name, values in enums.items())
    first, *reopens = [p for _, kind, p in rows if kind == 'shown' and p['state'] == 'open']
    assert all(p['surface'] == first['surface'] for p in reopens)
    assert rows[0][1] == 'shown'
    assert not any('trace-filename-canary' in line or '918273645' in line
                   for line in stderr.splitlines() if line.startswith('{"elapsed_ms":')), 'multiline model error forged a trace value'
    if canary:
        canary_open = max(i for i, (_, kind, p) in enumerate(rows) if kind == 'shown' and p['state'] == 'open')
        canary_viewports = [p for _, kind, p in rows[canary_open:] if kind == 'viewport' and p['observation'] == 'cooldown']
        assert any(p['lane'] == 'primary' and p['role'] == 'chat' and p['state'] == 'absent'
                   for p in canary_viewports), 'Chat without a telemetry row was not absent'
        assert any(p['lane'] == 'secondary' and p['role'] == 'embeddings' and p['state'] == 'visible' and p['decode'] == 4
                   for p in canary_viewports), 'multiline error hid or replaced the real Embeddings decode'
        print('PASS: multiline model error neither forged a trace value nor hid the tagged Embeddings decode')
        return
    assert reopens
    paired_open = next(i for i, (_, kind, p) in enumerate(rows[1:], 1)
                       if kind == 'shown' and p['state'] == 'open')
    paired_close = next(i for i in range(paired_open + 1, len(rows)) if rows[i][1] == 'shown')
    assert rows[paired_close][2]['state'] == 'closed'
    previous = paired_open
    for decode in (0, 3, 4):
        matching = [(index, p) for index, (_, kind, p) in
                    enumerate(rows[previous + 1:paired_close], previous + 1)
                    if kind == 'viewport' and p['lane'] == 'secondary' and p['role'] == 'embeddings'
                    and p['state'] == 'visible' and p['decode'] == decode]
        assert matching, f'no viewport-backed embeddings decode {decode}'
        index, viewport = matching[0]
        assert viewport['surface'] == first['surface']
        expected = ['tick', 'inventory', 'auth', 'roleProof', 'scrapeStart', 'scrapeComplete', 'apply']
        stages = [(kind, p) for _, kind, p in rows[:index]
                  if kind in expected and p.get('poll') == viewport['poll']]
        # Launch may report inventory/auth while waiting for the listener;
        # the stock timer polls must still have exactly one of each stage.
        origin = stages[0][1]['origin']
        chain = stages[:1] + stages[-6:] if decode == 0 and origin == 'launch' else stages
        assert [kind for kind, _ in chain] == expected, stages
        assert origin == 'timer' or (decode == 0 and origin == 'launch'), stages
        assert stages[-2][1]['sample']['n_decode_total'] == decode
        assert stages[-1][1]['state'] == 'live'
        previous = index
    assert any(kind == 'tick' and p['state'] == 'inFlight' for _, kind, p in rows)
    assert any(kind == 'viewport' and p['observation'] == 'cooldown' and p['state'] == 'clipped'
               for _, kind, p in rows)
    assert any(kind == 'viewport' and p['state'] == 'hidden' for _, kind, p in rows)
    assert any(kind == 'viewport' and p['state'] == 'absent' for _, kind, p in rows)
    samples = [p['sample'] for _, kind, p in rows if kind == 'scrapeComplete' and 'sample' in p]
    assert {'n_decode_total': 5, 'prompt_tokens_total': 34, 'prompt_tokens_seconds': 0} in samples
    assert {'n_decode_total': 6, 'prompt_tokens_seconds': 42} in samples
    assert {'n_decode_total': 7, 'prompt_tokens_total': 35} in samples
    reset_scrape = next(p for _, kind, p in rows if kind == 'scrapeComplete'
                        and p.get('sample') == {'n_decode_total': 1, 'prompt_tokens_total': 3,
                                                'prompt_tokens_seconds': 999})
    assert any(kind == 'apply' and p['poll'] == reset_scrape['poll'] and p['state'] == 'reset'
               for _, kind, p in rows)

    single_live = next((i for i, (_, kind, p) in enumerate(rows)
                        if kind == 'viewport' and p['lane'] == 'primary' and p['role'] == 'embeddings'
                        and p['state'] == 'visible' and p['decode'] == 4), None)
    assert single_live is not None, 'no visible single Embeddings decode before stop'
    live_poll = rows[single_live][2]['poll']
    assert any(kind == 'apply' and p['poll'] == live_poll and p['state'] == 'live'
               for _, kind, p in rows[:single_live]), 'single Embeddings decode did not come from a live apply'
    shown_after_live = (i for i in range(single_live + 1, len(rows)) if rows[i][1] == 'shown')
    closed = next(shown_after_live, None)
    assert closed is not None and rows[closed][2]['state'] == 'closed', 'expected close after single live viewport'
    reopened = next(shown_after_live, None)
    assert reopened is not None and rows[reopened][2]['state'] == 'open', 'expected reopen after single live close'
    boundary = next((i for i in range(closed + 1, len(rows))
                     if (rows[i][1] == 'tick' and rows[i][2]['lane'] == 'primary'
                         and rows[i][2]['state'] == 'scheduled')
                     or (i > reopened and rows[i][1] == 'shown')), None)
    assert boundary is not None, 'no primary scheduled tick or later shown after single live close'
    stopped = [p for _, kind, p in rows[reopened + 1:boundary]
               if kind == 'viewport' and p['lane'] == 'primary' and p['role'] == 'unknown'
               and p['state'] == 'absent']
    assert stopped, 'no reopened Stopped viewport before the next primary poll'
    assert all('poll' not in p for p in stopped), (
        f'reopened Stopped viewport must not carry a poll (prior live Embeddings poll {live_poll}): {stopped}')
    print('PASS: reopened Stopped viewport has no poll before the next primary poll')
    print(f'PASS: trace JSONL, {len(rows)} bounded events, decode 0→3→4 in one open view, stable surface across reopen')


def profile_fixture(mode):
    result = run_profile_fixture(mode)
    # Give the passive multiline check its own process, home and bounded trace.
    if result == 0 and mode == 'profile-ui' and os.environ.get('CAPTURE_BASELINE') != '1':
        return run_profile_fixture('profile-canary')
    return result


def run_profile_fixture(mode):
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
            if mode == 'server-logs':
                broken = home / 'unspawnable'
                broken.write_text('#!/nonexistent-fixture-interpreter\n')
                broken.chmod(0o700)
                fixture.update(SERVER_LOG_FIXTURE=str(home), UNSPAWNABLE_SERVER=str(broken),
                               AUTH_VIOLATION=str(home / 'auth-violation'))
                with (home / 'app-stdout').open('wb') as out, (home / 'app-stderr').open('wb') as err:
                    result = subprocess.run([root / 'menu-observability', mode], env=fixture,
                                            timeout=25, stdout=out, stderr=err)
                stdout, stderr = ((home / name).read_bytes() for name in ('app-stdout', 'app-stderr'))
                if result.returncode:
                    # Don't echo arbitrary child output even on the red build.
                    for line in stdout.splitlines():
                        if line.startswith(b'FAIL: '):
                            print(line.decode())
                    return result.returncode
                for raw in (b'raw-log-canary', b'fake-log-fixture-key', b'main: loading model',
                            b'POST /v1/chat/completions', b'main: starting the main loop...'):
                    assert raw not in stdout and raw not in stderr, 'child output escaped GUI capture'
                sys.stdout.buffer.write(stdout)
                print('PASS: GUI stdout/stderr did not echo child lines in either auth mode')
                return 0
            if mode in ('profile-ui', 'profile-canary', 'server-memory'):
                controlled = home / 'controlled-llama-server'
                shutil.copy2(root / 'llama-server', controlled)
                fixture['CONTROLLED_SERVER'] = str(controlled)
                fixture['AUTH_VIOLATION'] = str(home / 'auth-violation')
            if mode == 'server-memory':
                fixture['SERVER_MEMORY_FIXTURE'] = str(home)
                fixture.pop('LLAMA_MENU_REFRESH_TRACE', None)
                fixture.pop('CAPTURE_BASELINE', None)
            if mode not in ('profile-ui', 'profile-canary'):
                # Wrong-role also exercises six independent guarded child lifecycles.
                return subprocess.run([root / 'menu-observability', mode], env=fixture,
                                      timeout=75 if mode == 'wrong-role' else 35).returncode
            trace_enabled = fixture.get('LLAMA_MENU_REFRESH_TRACE') == '1'
            baseline = fixture.get('CAPTURE_BASELINE') == '1'
            stderr_path = home / 'menu-stderr'
            if trace_enabled and not baseline:
                fixture['PROFILE_TRACE_LOG'] = str(stderr_path)
            try:
                with stderr_path.open('wb') as log:
                    result = subprocess.run([root / 'menu-observability', mode], env=fixture,
                                            timeout=35, stderr=log)
            finally:
                stderr = stderr_path.read_text()
                sys.stderr.write(stderr)
            if result.returncode == 0 and not baseline:
                check_refresh_trace(stderr, trace_enabled, canary=mode == 'profile-canary')
            return result.returncode


if sys.argv[2:] in (['--profile'], ['--wrong-role'], ['--profile-ui'], ['--server-logs'], ['--server-memory']):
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
profile_results = [profile_fixture(mode) for mode in ('wrong-role', 'profile', 'profile-ui', 'server-memory')]
host_port_results = [host_port_fixture(mode) for mode in ('host-port', 'lifecycle-ui')]
sys.exit(not (menu_result and mapped_result.wasSuccessful() and not any(profile_results + host_port_results)))

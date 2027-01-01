import ast
from contextlib import redirect_stdout
import io
import json
from pathlib import Path
import unittest


# Load the real checker without running discovery's executable fixtures.
source = Path(__file__).with_name('discovery.py')
checker = next(node for node in ast.parse(source.read_text()).body
               if isinstance(node, ast.FunctionDef) and node.name == 'check_refresh_trace')
namespace = {'json': json}
exec(compile(ast.Module(body=[checker], type_ignores=[]), str(source), 'exec'), namespace)
check_refresh_trace = namespace['check_refresh_trace']


SURFACE = {'popover': 1, 'view': 2}


def shown(state):
    return {'shown': dict(state=state, surface=SURFACE)}


def viewport(state, lane='primary', role='unknown', **extra):
    return {'viewport': dict(state=state, lane=lane, role=role, surface=SURFACE,
                             observation='cooldown', **extra)}


def tick(lane, state='scheduled', role='embeddings', **extra):
    return {'tick': dict(origin='timer', lane=lane, role=role, state=state, **extra)}


def scrape(poll, decode, *, lane='secondary', state='live', **sample):
    return [tick(lane, poll=poll),
            {'inventory': dict(poll=poll, state='owned', selection='owned', readiness='ready')},
            {'auth': dict(poll=poll, state='notConfigured')},
            {'roleProof': dict(poll=poll, state='verified')},
            {'scrapeStart': dict(poll=poll)},
            {'scrapeComplete': dict(poll=poll, outcome='success', sample=dict(n_decode_total=decode, **sample))},
            {'apply': dict(poll=poll, state=state)}]


def trace(*tail):
    rows = [shown('open'), viewport('absent'), shown('closed'), viewport('hidden'), shown('open'),
            tick('secondary', 'inFlight'), viewport('clipped', 'secondary', 'embeddings', poll=1)]
    for poll, decode in enumerate((0, 3, 4), 1):
        rows.extend(scrape(poll, decode))
        rows.append(viewport('visible', 'secondary', 'embeddings', poll=poll, decode=decode))
    rows.extend(scrape(4, 5, prompt_tokens_total=34, prompt_tokens_seconds=0))
    rows.extend(scrape(5, 6, prompt_tokens_seconds=42))
    rows.extend(scrape(6, 7, prompt_tokens_total=35))
    rows.extend(scrape(7, 1, state='reset', prompt_tokens_total=3, prompt_tokens_seconds=999))
    rows.extend((shown('closed'), shown('open')))
    rows.extend(scrape(8, 4, lane='primary'))
    rows.append(viewport('visible', 'primary', 'embeddings', poll=8, decode=4))
    rows.extend(tail)
    return '\n'.join(json.dumps(dict(elapsed_ms=i, event=row)) for i, row in enumerate(rows))


class RefreshTraceTest(unittest.TestCase):
    def check_stopped(self, *tail):
        with redirect_stdout(io.StringIO()):
            check_refresh_trace(trace(*tail), enabled=True)

    def test_trace_ends_at_first_primary_scheduled_tick(self):
        self.check_stopped(shown('closed'), shown('open'), viewport('absent'), tick('primary'))

    def test_shown_is_the_only_boundary(self):
        self.check_stopped(shown('closed'), shown('open'), viewport('absent'), shown('closed'))

    def test_earliest_boundary_wins_in_either_order(self):
        scheduled, later_shown = tick('primary'), shown('closed')
        for first, second in ((scheduled, later_shown), (later_shown, scheduled)):
            with self.subTest(first=first):
                self.check_stopped(shown('closed'), shown('open'), viewport('absent'),
                                   first, viewport('absent', poll=8), second)
                with self.assertRaisesRegex(AssertionError, 'no reopened Stopped viewport'):
                    self.check_stopped(shown('closed'), shown('open'),
                                       first, viewport('absent'), second)

    def test_missing_boundary_is_not_eof(self):
        with self.assertRaisesRegex(AssertionError, 'no primary scheduled tick or later shown'):
            self.check_stopped(shown('closed'), shown('open'), viewport('absent'),
                               tick('secondary'), tick('primary', 'inFlight'))

    def test_missing_or_malformed_close_reopen_order(self):
        for states, expected in (((), 'close'), (('open', 'closed'), 'close'),
                                 (('closed',), 'reopen'), (('closed', 'closed', 'open'), 'reopen')):
            with self.subTest(states=states):
                with self.assertRaisesRegex(AssertionError, f'expected {expected} after single live'):
                    self.check_stopped(*(shown(state) for state in states), tick('primary'))

    def test_stopped_viewport_must_not_carry_the_live_poll(self):
        with self.assertRaisesRegex(AssertionError, 'must not carry a poll.*prior live Embeddings poll 8'):
            self.check_stopped(shown('closed'), shown('open'), viewport('absent', poll=8), tick('primary'))

    def test_stopped_viewport_is_required(self):
        with self.assertRaisesRegex(AssertionError, 'no reopened Stopped viewport'):
            self.check_stopped(shown('closed'), shown('open'), tick('primary'))

    def test_scheduled_tick_before_reopen_is_the_boundary(self):
        with self.assertRaisesRegex(AssertionError, 'no reopened Stopped viewport'):
            self.check_stopped(shown('closed'), tick('primary'), shown('open'),
                               viewport('absent'), shown('closed'))


if __name__ == '__main__':
    unittest.main()

from contextlib import redirect_stderr
import hashlib
import io
import json
import os
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch
from urllib.error import HTTPError
from urllib.parse import parse_qs, urlsplit

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / '.github'))

SHA = 'a' * 40
VERSION = 'v1.1.0'
REPO = 'aaausar97/llama-menu'
ROOT = f'/repos/{REPO}'
WORKFLOW = '.github/workflows/main-push.yml'


class Response(io.BytesIO):
    def __init__(self, value, status=200, headers=None):
        super().__init__(value if isinstance(value, bytes) else json.dumps(value).encode())
        self.status = status
        self.headers = headers or {}


class Fixture:
    def __init__(self, module):
        self.identity = {'full_name': REPO, 'id': 7}
        self.workflow = {'id': 11, 'path': WORKFLOW, 'state': 'active'}
        self.runs = [self.run(10), self.run(9, conclusion='failure')]
        self.main = SHA
        self.tags = []
        self.drafts = []
        self.assets = {}
        self.bytes = {}
        self.posts = []
        self.reads = []
        self.pages = {}
        self.on_upload = lambda: None
        self.redirect = 'https://release-assets.githubusercontent.com/fixture?signature=mock'
        self.auth = module.Api('mock', open_request=self.open)

    def run(self, number, **fields):
        return dict({'id': 100 + number, 'run_number': number, 'run_attempt': 1,
                     'path': WORKFLOW, 'workflow_id': 11, 'event': 'push', 'head_sha': SHA,
                     'head_branch': 'main', 'repository': self.identity, 'head_repository': self.identity,
                     'status': 'completed', 'conclusion': 'success'}, **fields)

    def open(self, request, timeout):
        url = urlsplit(request.full_url)
        path = url.path
        query = parse_qs(url.query)
        if url.netloc == 'release-assets.githubusercontent.com':
            assert request.get_header('Authorization') is None
            return Response(self.bytes[int(path.split('/')[-1])])
        assert request.get_header('Authorization') == 'Bearer mock'
        if request.get_method() == 'POST':
            self.posts.append(path)
            if path == ROOT + '/releases':
                item = dict(json.loads(request.data), id=31)
                self.drafts.append(item)
                self.assets[31] = []
                return Response(item, 201)
            assert url.netloc == 'uploads.github.com' and path == ROOT + '/releases/31/assets'
            data = request.data.read()
            name, = query['name']
            ident = 1001 + len(self.assets[31])
            item = {'id': ident, 'name': name, 'state': 'uploaded', 'size': len(data),
                    'digest': 'sha256:' + hashlib.sha256(data).hexdigest()}
            self.assets[31].append(item)
            self.bytes[ident] = data
            self.on_upload()
            return Response(item, 201)
        self.reads.append(path)
        if (path, query.get('page', ['1'])[0]) in self.pages:
            return self.pages[path, query.get('page', ['1'])[0]]()
        if path == ROOT:
            return Response(self.identity)
        if path == ROOT + '/git/ref/heads/main':
            return Response({'ref': 'refs/heads/main', 'object': {'type': 'commit', 'sha': self.main}})
        if path == ROOT + f'/git/matching-refs/tags/{VERSION}':
            return Response(self.tags)
        if path == ROOT + '/actions/workflows/main-push.yml':
            return Response(self.workflow)
        if path == ROOT + '/actions/workflows/11/runs':
            assert {k: query[k] for k in ('branch', 'event', 'head_sha')} == {
                'branch': ['main'], 'event': ['push'], 'head_sha': [SHA]}
            return Response({'total_count': len(self.runs), 'workflow_runs': self.runs})
        if path == ROOT + '/releases':
            return Response(self.drafts)
        tail = path.removeprefix(ROOT + '/releases/')
        if tail.startswith('assets/'):
            ident = int(tail.split('/')[1])
            assert request.get_header('Accept') == 'application/octet-stream'
            redirect = self.redirect.replace('/fixture?', f'/fixture/{ident}?')
            raise HTTPError(request.full_url, 302, '', {'Location': redirect}, io.BytesIO())
        if tail.endswith('/assets'):
            return Response(self.assets[int(tail.split('/')[0])])
        return Response(next(draft for draft in self.drafts if draft['id'] == int(tail)))


class DraftTest(unittest.TestCase):
    def setUp(self):
        import release_draft
        from release_package import asset_names, notes
        self.module = release_draft
        self.fixture = Fixture(release_draft)
        self.env = {'GITHUB_REPOSITORY': REPO, 'GITHUB_ACTOR': 'aaausar97',
                    'GITHUB_TRIGGERING_ACTOR': 'aaausar97', 'GITHUB_REF': 'refs/heads/main',
                    'GITHUB_EVENT_NAME': 'workflow_dispatch', 'GITHUB_SHA': SHA,
                    'GITHUB_WORKFLOW_SHA': SHA,
                    'GITHUB_WORKFLOW_REF': f'{REPO}/.github/workflows/release.yml@refs/heads/main'}
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.directory = Path(tmp.name)
        names = asset_names(VERSION)
        data = dict(zip(names, (b'fake binary ZIP', b'fake source ZIP', notes(VERSION, SHA).encode())))
        for name, content in data.items():
            (self.directory / name).write_bytes(content)
        manifest = ''.join(f'{hashlib.sha256(content).hexdigest()}  {name}\n'
                           for name, content in data.items()).encode()
        (self.directory / 'SHA256SUMS').write_bytes(manifest)
        self.digest = hashlib.sha256(manifest).hexdigest()

    def gate(self):
        return self.module.gate(self.fixture.auth, self.env, VERSION, SHA)

    def write(self):
        return self.module.write_draft(self.fixture.auth, self.env, VERSION, SHA,
                                       self.directory, self.digest)

    def test_positive_gate_create_exact_draft_and_verified_noop(self):
        self.assertEqual(self.gate(), 110)
        self.assertEqual(self.fixture.posts, [])
        self.assertEqual(self.write(), (31, True))
        item, = self.fixture.drafts
        self.assertTrue(item['draft'])
        self.assertEqual(item['tag_name'], VERSION)
        self.assertEqual(item['target_commitish'], SHA)
        self.assertIn(self.digest, item['body'])
        self.assertEqual(set(self.fixture.bytes.values()), {file.read_bytes() for file in self.directory.iterdir()})
        self.assertEqual(len(self.fixture.posts), 5)
        self.assertEqual(self.write(), (31, False))
        self.assertEqual(len(self.fixture.posts), 5)

    def test_cli_dry_summary_does_not_contact_github_and_write_requires_opt_in(self):
        argv = ['release_draft.py', 'summary', VERSION, SHA, '--bundle', str(self.directory)]
        summary = self.directory.parent / (self.directory.name + '-summary')
        output = self.directory.parent / (self.directory.name + '-output')
        self.addCleanup(summary.unlink, missing_ok=True)
        self.addCleanup(output.unlink, missing_ok=True)
        env = {**self.env, 'GITHUB_STEP_SUMMARY': str(summary), 'GITHUB_OUTPUT': str(output),
               'GH_TOKEN': 'mock', 'DRAFT_OPT_IN': 'false'}
        with (patch.object(sys, 'argv', argv), patch.dict(os.environ, env, clear=True),
              patch.object(self.module, 'git', return_value=f'{SHA}\n'.encode()),
              patch.object(self.module, 'Api', return_value=self.fixture.auth) as api):
            self.module.main()
            api.assert_not_called()
            self.assertEqual(output.read_text(), f'digest={self.digest}\n')
            self.assertIn(f'{self.digest}  SHA256SUMS', summary.read_text())
            argv[1] = 'write'
            argv.extend(['--digest', self.digest])
            stderr = io.StringIO()
            with redirect_stderr(stderr), self.assertRaises(SystemExit):
                self.module.main()
            self.assertIn('opt-in', stderr.getvalue())
            self.assertFalse(self.fixture.reads)
            self.assertFalse(self.fixture.posts)

    def test_gate_rejects_wrong_context_tip_run_and_latest_attempt(self):
        for key in self.env.copy():
            good = self.env[key]
            with self.subTest(key=key), self.assertRaises(ValueError):
                self.env[key] = 'wrong'
                self.gate()
            self.env[key] = good
        self.fixture.main = 'b' * 40
        with self.assertRaisesRegex(ValueError, 'main'):
            self.gate()
        self.fixture.main = SHA
        for bad in ({'event': 'pull_request'}, {'head_sha': 'b' * 40}, {'head_branch': 'dev'},
                    {'path': '.github/workflows/ci.yml'}, {'workflow_id': 3}, {'repository': {'id': 999}},
                    {'head_repository': {'id': 999}}, {'conclusion': 'failure'}, {'status': 'in_progress'}):
            with self.subTest(bad=bad), self.assertRaises(ValueError):
                self.fixture.runs = [self.fixture.run(9), self.fixture.run(10, **bad)]
                self.gate()
        self.fixture.runs = []
        with self.assertRaises(ValueError):
            self.gate()
        self.assertFalse(self.fixture.posts)

    def test_pagination_finds_later_collision_and_stops_on_incomplete_or_hostile_links(self):
        path = ROOT + '/releases'
        entries = [{'id': n, 'tag_name': f'old-{n}', 'draft': True,
                    'name': None, 'target_commitish': 'main', 'body': None} for n in range(1, 101)]
        link = '<https://api.github.com/repositories/7/releases?per_page=100&page=2>; rel="next"'
        collision = dict(entries[0], id=101, tag_name=VERSION)
        self.fixture.pages[path, '2'] = lambda: Response([collision])
        for headers in ({'Link': link}, {}, {'Link': link.replace('api.github.com', 'example.invalid')},
                        {'Link': link.replace('page=2', 'page=3')}, {'Link': link + ', ' + link},
                        {'Link': link + ', broken'}, {'Link': link.replace('next', 'last')}):
            self.fixture.pages[path, '1'] = lambda: Response(entries, headers=headers)
            with self.subTest(headers=headers), self.assertRaises(ValueError):
                self.write()
        self.fixture.pages[path, '1'] = lambda: Response(entries[:5], headers={'Link': link})
        with self.assertRaises(ValueError):
            self.write()
        self.assertFalse(self.fixture.posts)

    def test_rejects_existing_tag_and_duplicate_or_published_drafts(self):
        self.fixture.tags = [{'ref': f'refs/tags/{VERSION}'}]
        with self.assertRaisesRegex(ValueError, 'tag'):
            self.write()
        self.fixture.tags = []
        self.write()
        item = self.fixture.drafts[0]
        self.fixture.drafts.append(dict(item, id=32))
        with self.assertRaisesRegex(ValueError, 'collision'):
            self.write()
        self.fixture.drafts.pop()
        item['draft'] = False
        with self.assertRaisesRegex(ValueError, 'draft'):
            self.write()
        self.assertEqual(len(self.fixture.posts), 5)

    def test_never_resumes_partial_upload_and_checks_main_before_next_write(self):
        self.fixture.on_upload = lambda: setattr(self.fixture, 'main', 'c' * 40)
        with self.assertRaisesRegex(ValueError, 'main'):
            self.write()
        self.assertEqual(len(self.fixture.posts), 2)
        self.fixture.main = SHA
        with self.assertRaisesRegex(ValueError, 'asset'):
            self.write()
        self.assertEqual(len(self.fixture.posts), 2)

    def test_stops_at_first_corrupt_upload_even_if_metadata_hash_matches(self):
        self.fixture.on_upload = lambda: self.fixture.bytes.update({1001: b'X' * len(self.fixture.bytes[1001])})
        with self.assertRaisesRegex(ValueError, 'hash'):
            self.write()
        self.assertEqual(len(self.fixture.posts), 2)

    def test_remote_bytes_and_redirect_are_verified_without_using_reported_digest_alone(self):
        self.write()
        self.fixture.bytes[1001] = b'X' * len(self.fixture.bytes[1001])
        with self.assertRaisesRegex(ValueError, 'hash'):
            self.write()
        self.fixture.redirect = 'https://example.invalid/file'
        with self.assertRaisesRegex(ValueError, 'redirect'):
            self.write()
        self.assertEqual(len(self.fixture.posts), 5)

    def test_latest_exact_run_is_selected_across_pages(self):
        path = ROOT + '/actions/workflows/11/runs'
        headers = {'Link': ('<https://api.github.com/repositories/7/actions/workflows/11/runs?'
                            f'head_sha={SHA}&event=push&branch=main&per_page=100&page=2>; rel="next"')}
        first = [self.fixture.run(n) for n in range(1, 101)]
        self.fixture.pages[path, '1'] = lambda: Response({'total_count': 101, 'workflow_runs': first},
                                                         headers=headers)
        self.fixture.pages[path, '2'] = lambda: Response({'total_count': 101, 'workflow_runs': [self.fixture.run(101)]})
        self.assertEqual(self.gate(), 201)
        self.assertFalse(self.fixture.posts)

    def test_incomplete_content_length_is_rejected_even_when_json_parses(self):
        path = ROOT + '/releases'
        for headers in ({'Content-Length': '12'}, {'Content-Length': '1'},
                        {'Content-Length': 'invalid'}, {'Content-Length': '2, 2'}):
            self.fixture.pages[path, '1'] = lambda: Response(b'[]', headers=headers)
            with self.subTest(headers=headers):
                with self.assertRaisesRegex(ValueError, 'Content-Length'):
                    self.write()
                self.assertFalse(self.fixture.posts)

    def test_malformed_run_and_release_pages_and_tampered_bundle_stop_before_write(self):
        path = ROOT + '/actions/workflows/11/runs'
        self.fixture.pages[path, '1'] = lambda: Response({'total_count': 2, 'workflow_runs': [self.fixture.run(10)]})
        with self.assertRaisesRegex(ValueError, 'incomplete'):
            self.write()
        self.fixture.pages.clear()
        path = ROOT + '/releases'
        for data in (b'{"bad":1,"bad":2}', [{'id': 6}], [False], {'message': 'bad'}):
            self.fixture.pages[path, '1'] = lambda: Response(data)
            with self.assertRaises(ValueError):
                self.write()
        self.fixture.pages.clear()
        (self.directory / 'SHA256SUMS').write_bytes(b'bad')
        with self.assertRaisesRegex(ValueError, 'manifest'):
            self.write()
        self.assertFalse(self.fixture.posts)


if __name__ == '__main__':
    unittest.main()

from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

SCRIPT = Path(__file__).resolve().parents[1] / 'scripts/cleanup-ticket-branch.py'
BRANCH = 'ci/t_1234abcd'


class CleanupTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.repo = Path(tmp.name) / 'repo'
        self.repo.mkdir()
        self.git('init', '-q', '-b', 'main')
        self.git('config', 'user.name', 'Fixture')
        self.git('config', 'user.email', 'fixture@example.invalid')
        (self.repo / 'tracked').write_text('initial\n')
        self.git('add', 'tracked')
        self.git('commit', '-qm', 'base')
        self.tip = self.git('rev-parse', 'HEAD')
        self.git('branch', 'dev')
        self.git('branch', BRANCH)

    def git(self, *args, cwd=None):
        return subprocess.check_output(['git', '-C', cwd or self.repo, *args], text=True).strip()

    def cleanup(self, *args, ok=False):
        result = subprocess.run([sys.executable, '-B', SCRIPT, *args], cwd=self.repo,
                                text=True, capture_output=True)
        if ok:
            self.assertEqual(result.returncode, 0, result.stderr)
        else:
            self.assertNotEqual(result.returncode, 0, result.stdout)
        return result.stdout if ok else result.stderr

    def test_preview_then_delete_only_exact_merged_branch(self):
        self.git('branch', 'ci/t_deadbeef')
        preview = self.cleanup('preview', BRANCH, ok=True)
        self.assertIn(self.tip, preview)
        self.assertEqual(self.git('rev-parse', f'refs/heads/{BRANCH}'), self.tip)
        self.assertIn('deleted', self.cleanup('apply', BRANCH, self.tip, ok=True))
        remaining = self.git('for-each-ref', '--format=%(refname:short)', 'refs/heads').splitlines()
        self.assertEqual(remaining, ['ci/t_deadbeef', 'dev', 'main'])
        self.assertEqual((self.repo / 'tracked').read_text(), 'initial\n')
        self.assertEqual(self.git('status', '--porcelain'), '')

    def test_rejects_stale_tip_disallowed_names_and_non_ancestral_branch(self):
        self.assertIn('tip', self.cleanup('apply', BRANCH, 'a' * 40))
        self.assertIn('SHA', self.cleanup('apply', BRANCH, self.tip[:12]))
        for name in ('main', 'dev', 'ci/t_abcdef', 'ci/t_ABCDEF12', 'other/t_deadbeef', '../main'):
            with self.subTest(name=name):
                self.assertIn('ticket branch', self.cleanup('apply', name, self.tip))
        self.git('switch', '-q', BRANCH)
        self.git('commit', '--allow-empty', '-qm', 'not promoted')
        tip = self.git('rev-parse', 'HEAD')
        self.git('switch', '-q', 'main')
        self.assertIn('ancestor', self.cleanup('apply', BRANCH, tip))
        self.assertEqual(self.git('rev-parse', BRANCH), tip)
        self.git('branch', '-f', 'dev', tip)
        self.assertIn('dev', self.cleanup('preview', BRANCH, ok=True))
        self.cleanup('apply', BRANCH, tip, ok=True)

    def test_rejects_checkout_anywhere_and_dirty_worktrees(self):
        self.git('switch', '-q', BRANCH)
        self.assertIn('checked out', self.cleanup('apply', BRANCH, self.tip))
        self.git('switch', '-q', 'main')
        linked = self.repo.parent / 'linked worktree'
        self.git('worktree', 'add', '-q', linked, BRANCH)
        self.assertIn('checked out', self.cleanup('apply', BRANCH, self.tip))
        self.git('switch', '-q', 'dev', cwd=linked)
        (linked / 'untracked fixture').write_text('dirty\n')
        self.assertIn('dirty', self.cleanup('apply', BRANCH, self.tip))
        (linked / 'untracked fixture').unlink()
        (self.repo / 'tracked').write_text('changed\n')
        self.assertIn('dirty', self.cleanup('apply', BRANCH, self.tip))
        self.assertEqual(self.git('rev-parse', BRANCH), self.tip)


if __name__ == '__main__':
    unittest.main()

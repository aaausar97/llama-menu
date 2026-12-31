#!/usr/bin/env python3
"""Preview or delete one merged local ci/t_<8 hex digits> branch."""

import argparse
import os
from pathlib import Path
import re
import subprocess

GIT = ('git', '--no-optional-locks', '--no-replace-objects', '-c', 'core.fsmonitor=false',
       '-c', 'core.hooksPath=/dev/null')
BASES = ('refs/heads/main', 'refs/heads/dev')
SHA = r'[0-9a-f]{40}'


def git(repo, *args, check=True):
    return subprocess.run([*GIT, '-C', repo, *args], stdout=subprocess.PIPE, check=check)


def common_dir(repo):
    raw = git(repo, 'rev-parse', '--path-format=absolute', '--git-common-dir').stdout
    return Path(os.fsdecode(raw.removesuffix(b'\n'))).resolve(strict=True)


def check_worktrees(repo, ref):
    common = common_dir(repo)
    raw = git(repo, 'worktree', 'list', '--porcelain', '-z').stdout
    blocks = raw.split(b'\0\0')
    if len(blocks) < 2 or blocks.pop() != b'':
        raise ValueError('incomplete worktree list')
    for block in blocks:
        first, *fields = block.split(b'\0')
        if not first.startswith(b'worktree ') or not first[9:]:
            raise ValueError('malformed worktree list')
        path = Path(os.fsdecode(first[9:]))
        if b'branch ' + ref.encode('ascii') in fields:
            raise ValueError(f'{ref.removeprefix("refs/heads/")} is checked out in {path}')
        if (b'bare' in fields or any(field.startswith(b'prunable') for field in fields)
                or not path.is_dir() or common_dir(path) != common):
            raise ValueError(f'cannot verify worktree {path}')
        if git(path, 'status', '--porcelain=v1', '--untracked-files=all', '--ignore-submodules=none').stdout:
            raise ValueError(f'dirty worktree: {path}')


def merged(repo, ref, expected):
    rows = git(repo, 'for-each-ref', '--format=%(refname)%00%(objectname)%00%(objecttype)%00%(symref)',
               ref, *BASES).stdout.splitlines()
    refs = {}
    for row in rows:
        name, oid, kind, sym = row.decode('utf-8', 'surrogateescape').split('\0')
        if not sym and kind == 'commit' and re.fullmatch(SHA, oid):
            refs[name] = oid
    tip = refs.get(ref)
    if tip is None or (expected is not None and expected != tip):
        raise ValueError('ticket branch tip is missing, symbolic or has changed')
    for base in BASES:
        if (base_tip := refs.get(base)) is not None:
            env = {**os.environ, 'GIT_GRAFT_FILE': '/dev/null'}
            result = subprocess.run([*GIT, '-C', repo, 'merge-base', '--is-ancestor', tip, base_tip], env=env)
            if result.returncode == 0:
                return tip, base, base_tip
            if result.returncode != 1:
                result.check_returncode()
    raise ValueError('ticket branch tip is not an ancestor of local main or dev')


def delete(repo, ref, tip, base, base_tip):
    with subprocess.Popen([*GIT, '-C', repo, 'update-ref', '--stdin'], text=True,
                          stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as transaction:
        def send(commands, acks):
            transaction.stdin.write(commands)
            transaction.stdin.flush()
            for ack in acks:
                if transaction.stdout.readline() != f'{ack}: ok\n':
                    transaction.stdin.close()
                    error = transaction.stderr.read().strip()
                    raise ValueError(f'ref transaction stopped: {error or ack}')

        try:
            send(f'start\noption no-deref\nverify {base} {base_tip}\n'
                 f'option no-deref\ndelete {ref} {tip}\nprepare\n', ('start', 'prepare'))
            check_worktrees(repo, ref)
            send('commit\n', ('commit',))
        finally:
            # EOF aborts an uncommitted transaction and releases the ref locks.
            transaction.stdin.close()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest='mode', required=True)
    for mode in ('preview', 'apply'):
        command = commands.add_parser(mode)
        command.add_argument('branch')
        if mode == 'apply':
            command.add_argument('expected_tip')
    args = parser.parse_args()
    try:
        if not re.fullmatch(r'ci/t_[a-f0-9]{8}', args.branch):
            raise ValueError('expected a ticket branch named ci/t_<8 lowercase hex digits>')
        expected = getattr(args, 'expected_tip', None)
        if expected is not None and not re.fullmatch(SHA, expected):
            raise ValueError('expected the full lowercase tip SHA from preview')
        repo, ref = Path.cwd(), f'refs/heads/{args.branch}'
        check_worktrees(repo, ref)
        tip, base, base_tip = merged(repo, ref, expected)
        if args.mode == 'apply':
            delete(repo, ref, tip, base, base_tip)
        action = 'deleted' if args.mode == 'apply' else 'eligible'
        print(f'{action}: {args.branch} {tip} (ancestor of local {base.removeprefix("refs/heads/")})')
    except (ValueError, OSError, subprocess.CalledProcessError) as error:
        parser.exit(1, f'cleanup stopped: {error}\n')


if __name__ == '__main__':
    main()

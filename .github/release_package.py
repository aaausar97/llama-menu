#!/usr/bin/env python3
"""Build and verify release inputs without touching the checkout."""

import argparse
import hashlib
import os
from pathlib import Path
import platform
import plistlib
import re
import shutil
import stat
import subprocess
import tarfile
import tempfile
import zipfile

LICENSE_HASH = '5f8268594dbf386a625db79d45c4a959de155c26cd6a3e18dbe7f567df1d84e1'
COPYRIGHT = b'Copyright (c) 2026 Negative Space Holdings'
HEX_SHA = r'[0-9a-f]{40}'
HEX_DIGEST = r'[0-9a-f]{64}'
MAX_ASSET = 2**31 - 1


def validate_version(version):
    if not re.fullmatch(r'v(?:1\.[1-9][0-9]*|(?:[2-9]|[1-9][0-9]+)\.(?:0|[1-9][0-9]*))\.(?:0|[1-9][0-9]*)', version):
        raise ValueError('expected a stable version v1.1.0 or later')


def validate(version, sha):
    validate_version(version)
    if not re.fullmatch(HEX_SHA, sha):
        raise ValueError('expected a full lowercase commit SHA')


def asset_names(version):
    return (f'llama-menu-{version}-macos-arm64.zip', f'llama-menu-{version}-source.zip',
            'RELEASE-NOTES.md', 'SHA256SUMS')


def notes(version, sha):
    binary, source, _, sums = asset_names(version)
    return (f'# llama-menu {version}\n\n'
            f'Source commit: `{sha}`\n\n'
            f'- `{binary}`: macOS 14+ arm64 app (ad-hoc signed, not notarized) and CLI.\n'
            f'- `{source}`: tracked source from that commit.\n'
            f'- Both ZIPs include the MIT license. Verify them with `{sums}`.\n')


def sha256(path):
    with path.open('rb') as stream:
        return hashlib.file_digest(stream, 'sha256').hexdigest()


def check_license(data):
    if hashlib.sha256(data).hexdigest() != LICENSE_HASH or COPYRIGHT not in data.splitlines():
        raise ValueError('root LICENSE does not match the approved MIT license')


def git(repo, *args, stdout=subprocess.PIPE):
    return subprocess.run(['git', '--no-replace-objects', '-C', repo,
                           '-c', 'core.attributesFile=/dev/null', *args], check=True, stdout=stdout,
                          env={**os.environ, 'GIT_ATTR_NOSYSTEM': '1', 'TZ': 'UTC'}).stdout


def bundle(directory, version, sha, expected_digest):
    """Check flat, regular assets against the build's manifest digest; never extract them."""
    validate(version, sha)
    names = asset_names(version)
    paths = {name: directory / name for name in names}
    if directory.is_symlink() or {p.name for p in directory.iterdir()} != set(names):
        raise ValueError('unexpected release bundle files')
    for path in paths.values():
        info = path.lstat()
        if not stat.S_ISREG(info.st_mode) or not 0 < info.st_size <= MAX_ASSET:
            raise ValueError(f'invalid release asset: {path.name}')
    manifest = paths['SHA256SUMS']
    manifest_size = sum(67 + len(name) for name in names[:-1])
    if manifest.stat().st_size != manifest_size:
        raise ValueError('invalid manifest size')
    data = manifest.read_bytes()
    digest = hashlib.sha256(data).hexdigest()
    if digest != expected_digest:
        raise ValueError('manifest digest does not match the build output')
    expected_notes = notes(version, sha).encode()
    note = paths['RELEASE-NOTES.md']
    if note.stat().st_size != len(expected_notes) or note.read_bytes() != expected_notes:
        raise ValueError('release notes do not match the approved version and SHA')
    hashes = {}
    for name, line in zip(names[:-1], data.decode('ascii').splitlines(), strict=True):
        match = re.fullmatch(f'({HEX_DIGEST})  {re.escape(name)}', line)
        if not match or sha256(paths[name]) != match[1]:
            raise ValueError(f'manifest or asset hash mismatch: {name}')
        hashes[name] = match[1]
    return paths, {**hashes, manifest.name: digest}


def binary_zip(destination, root):
    # Set stable ordering, timestamps and Unix modes, without macOS metadata.
    with zipfile.ZipFile(destination, 'w', compression=zipfile.ZIP_DEFLATED) as archive:
        for path in sorted(root.rglob('*')):
            mode = path.lstat().st_mode
            if stat.S_ISDIR(mode):
                continue
            if not stat.S_ISREG(mode):
                raise ValueError(f'unexpected file type in build output: {path.name}')
            entry = zipfile.ZipInfo(path.relative_to(root).as_posix())
            entry.external_attr = (0o100755 if mode & 0o111 else 0o100644) << 16
            entry.compress_type = zipfile.ZIP_DEFLATED
            with path.open('rb') as src, archive.open(entry, 'w') as dst:
                shutil.copyfileobj(src, dst)


def package(repo, version, sha, parent):
    validate(version, sha)
    if git(repo, 'cat-file', '-t', sha) != b'commit\n':
        raise ValueError('approved SHA is not a commit')
    entry = git(repo, 'ls-tree', sha, '--', 'LICENSE')
    if not re.fullmatch(rb'100(?:644|755) blob [0-9a-f]+\tLICENSE\n', entry):
        raise ValueError('approved commit must track a regular root LICENSE')
    check_license(git(repo, 'show', f'{sha}:LICENSE'))
    attributes = Path(os.fsdecode(git(repo, 'rev-parse', '--path-format=absolute',
                                      '--git-path', 'info/attributes').removesuffix(b'\n')))
    if os.path.lexists(attributes):
        raise ValueError('remove local info/attributes overrides before archiving')
    if platform.system() != 'Darwin' or platform.machine() != 'arm64':
        raise ValueError('packaging requires native macOS arm64')
    prefix = f'llama-menu-{version}'
    parent = parent.resolve()
    out = parent / prefix
    if os.path.lexists(out):
        raise FileExistsError(out)
    parent.mkdir(parents=True, exist_ok=True)
    binary, source, note, sums = asset_names(version)

    def build(stage):
        src, built, extracted, home, temp = (stage / p for p in ('src', 'built', 'extracted', 'home', 'tmp'))
        src.mkdir()
        home.mkdir()
        temp.mkdir()
        with tempfile.TemporaryFile() as archive:
            git(repo, 'archive', '--format=tar', sha, stdout=archive)
            archive.seek(0)
            with tarfile.open(fileobj=archive) as tree:
                tree.extractall(src, filter='data')
        if not (src / 'LICENSE').is_file() or (src / 'LICENSE').is_symlink():
            raise ValueError('root LICENSE is missing from the source archive')
        license_data = (src / 'LICENSE').read_bytes()
        check_license(license_data)
        with (stage / source).open('wb') as stream:
            git(repo, 'archive', '--format=zip', f'--prefix={prefix}/', sha, stdout=stream)
        with zipfile.ZipFile(stage / source) as archive:
            check_license(archive.read(f'{prefix}/LICENSE'))

        # Change the template only in the archive checkout, before build.sh signs it.
        plist = src / 'resources/llama-menu.app/Contents/Info.plist'
        with plist.open('rb') as stream:
            values = plistlib.load(stream)
        values.update(CFBundleVersion=version[1:], CFBundleShortVersionString=version[1:])
        with plist.open('wb') as stream:
            plistlib.dump(values, stream)
        env = {'PATH': '/usr/bin:/bin', 'HOME': str(home), 'CFFIXED_USER_HOME': str(home),
               'TMPDIR': str(temp), 'CLANG_MODULE_CACHE_PATH': str(temp / 'module-cache')}
        subprocess.run(['/bin/bash', 'build.sh', built], cwd=src, env=env, check=True)
        subprocess.run(['/usr/bin/codesign', '--force', '--sign', '-', '--timestamp=none',
                        built / 'llama-launch'], check=True)
        (built / 'LICENSE').write_bytes(license_data)
        binary_zip(stage / binary, built)
        subprocess.run(['/usr/bin/ditto', '-x', '-k', stage / binary, extracted], check=True)
        extracted_license = extracted / 'LICENSE'
        if (extracted_license.is_symlink() or not extracted_license.is_file()
                or extracted_license.read_bytes() != license_data):
            raise ValueError('extracted binary ZIP LICENSE does not match the approved license')
        app = extracted / 'llama-menu.app'
        subprocess.run(['/usr/bin/codesign', '--verify', '--deep', '--strict', app], check=True)
        subprocess.run(['/usr/bin/codesign', '--verify', '--strict', extracted / 'llama-launch'], check=True)
        for executable in (app / 'Contents/MacOS/llama-menu', extracted / 'llama-launch'):
            arch = subprocess.run(['/usr/bin/lipo', '-archs', executable], text=True,
                                  capture_output=True, check=True).stdout.strip()
            if arch != 'arm64':
                raise ValueError(f'{executable.name} is not arm64-only')
        (stage / note).write_text(notes(version, sha), encoding='utf-8')
        (stage / sums).write_text(''.join(f'{sha256(stage / name)}  {name}\n'
                                          for name in (binary, source, note)), encoding='ascii')

    with (tempfile.TemporaryDirectory(prefix='.release-', dir=parent) as first,
          tempfile.TemporaryDirectory(prefix='.release-', dir=parent) as second):
        stage, repeat = Path(first), Path(second)
        build(stage)
        build(repeat)
        # Each manifest hashes the normalized signed ZIP, source ZIP and notes.
        if (stage / sums).read_bytes() != (repeat / sums).read_bytes():
            raise ValueError('release builds are not reproducible: SHA256SUMS differ')
        out.mkdir()  # exclusive, including racing callers
        linked = []
        try:
            for name in (binary, source, note, sums):
                os.link(stage / name, out / name)
                linked.append(name)
        except OSError:
            for name in linked:
                (out / name).unlink()
            out.rmdir()
            raise
    return out


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('version')
    parser.add_argument('sha')
    parser.add_argument('output_parent', type=Path)
    args = parser.parse_args()
    try:
        print(package(Path(__file__).resolve().parents[1], args.version, args.sha, args.output_parent))
    except (ValueError, OSError, subprocess.CalledProcessError, KeyError, tarfile.TarError,
            zipfile.BadZipFile, plistlib.InvalidFileException) as error:
        parser.exit(1, f'packaging failed: {error}\n')


if __name__ == '__main__':
    main()

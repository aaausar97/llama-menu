import hashlib
from pathlib import Path
import plistlib
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch
import zipfile

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / '.github'))


class PackageTest(unittest.TestCase):
    def setUp(self):
        import release_package
        self.package = release_package
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.repo = Path(tmp.name)
        self.license = b'MIT License\n\nCopyright (c) 2026 Negative Space Holdings\n'
        self.git('init', '-q', '--template=')
        self.git('config', 'user.name', 'Fixture')
        self.git('config', 'user.email', 'fixture@example.invalid')
        self.plist = Path('resources/llama-menu.app/Contents/Info.plist')
        (self.repo / self.plist).parent.mkdir(parents=True)
        (self.repo / self.plist).write_bytes(plistlib.dumps({'CFBundleVersion': '1.0'}))
        (self.repo / 'build.sh').write_text('# fixture build\n')
        (self.repo / 'LICENSE').write_bytes(self.license)
        self.sha = self.commit()
        self.expected = hashlib.sha256(self.license).hexdigest()

    def git(self, *args):
        return subprocess.check_output(['git', '-C', self.repo, *args], text=True).strip()

    def commit(self):
        self.git('add', '.')
        self.git('commit', '-qm', 'fixture')
        return self.git('rev-parse', 'HEAD')

    def build(self, parent, sha=None, arch='arm64', bad_signature=False, second_app=b'app'):
        verified = []
        builds = set()

        def tools(args, **kwargs):
            if args[0] == '/bin/bash':
                cwd = kwargs['cwd']
                self.assertEqual((cwd / 'build.sh').read_text(), '# fixture build\n')
                plist = (cwd / self.plist).read_bytes()
                self.assertEqual(plistlib.loads(plist), {'CFBundleVersion': '1.1.0',
                                                       'CFBundleShortVersionString': '1.1.0'})
                out = Path(args[2])
                paths = {cwd, out, Path(kwargs['env']['HOME']), Path(kwargs['env']['TMPDIR'])}
                self.assertTrue(builds.isdisjoint(paths))
                binary = second_app if builds else b'app'
                builds.update(paths)
                app = out / 'llama-menu.app/Contents'
                (app / 'MacOS').mkdir(parents=True)
                (app / 'Info.plist').write_bytes(plist)
                (app / 'MacOS/llama-menu').write_bytes(binary)
                (out / 'llama-launch').write_bytes(b'cli')
                (out / 'llama-launch').chmod(0o755)
            elif args[0] == '/usr/bin/ditto':
                with zipfile.ZipFile(args[3]) as archive:
                    archive.extractall(args[4])
            elif args[0] == '/usr/bin/codesign':
                path = Path(args[-1])
                self.assertTrue(path.exists())
                if '--verify' in args:
                    self.assertIn('extracted', path.parts)
                    verified.append(path.name)
                    if bad_signature and path.name == 'llama-launch':
                        raise subprocess.CalledProcessError(1, args)
                else:
                    self.assertIn('built', path.parts)
                    self.assertEqual(path.name, 'llama-launch')
            elif args[0] == '/usr/bin/lipo':
                self.assertIn('extracted', Path(args[-1]).parts)
                self.assertTrue(Path(args[-1]).is_file())
                return subprocess.CompletedProcess(args, 0, arch + '\n')
            else:
                return run(args, **kwargs)
            return subprocess.CompletedProcess(args, 0)

        run = subprocess.run
        with (patch.object(self.package, 'LICENSE_HASH', self.expected),
              patch.object(self.package.platform, 'system', return_value='Darwin'),
              patch.object(self.package.platform, 'machine', return_value='arm64'),
              patch.object(self.package.subprocess, 'run', side_effect=tools)):
            output = self.package.package(self.repo, 'v1.1.0', sha or self.sha, self.repo / parent)
            self.assertCountEqual(verified, ['llama-menu.app', 'llama-launch'] * 2)
            return output

    def test_exact_clean_source_embeds_license_and_versions_and_bundle_validates(self):
        (self.repo / 'LICENSE').write_text('dirty')
        (self.repo / 'build.sh').write_text('dirty')
        out = self.build('output')
        self.assertEqual(out.name, 'llama-menu-v1.1.0')
        names = self.package.asset_names('v1.1.0')
        first = {p.name: p.read_bytes() for p in out.iterdir()}
        self.assertEqual(set(first), set(names))
        self.assertEqual(first, {p.name: p.read_bytes() for p in self.build('other').iterdir()})
        for name, member in [(names[0], 'LICENSE'), (names[1], out.name + '/LICENSE')]:
            with zipfile.ZipFile(out / name) as archive:
                self.assertEqual(archive.read(member), self.license)
                if name == names[0]:
                    self.assertTrue((archive.getinfo('llama-launch').external_attr >> 16) & 0o111)
                else:
                    self.assertEqual(plistlib.loads(archive.read(f'{out.name}/{self.plist}'))['CFBundleVersion'], '1.0')
        digest = hashlib.sha256(first['SHA256SUMS']).hexdigest()
        self.package.bundle(out, 'v1.1.0', self.sha, digest)
        self.assertIn(self.sha.encode(), first['RELEASE-NOTES.md'])
        with self.assertRaises(FileExistsError):
            self.build('output')
        (out / names[0]).write_bytes(b'changed')
        with self.assertRaisesRegex(ValueError, 'hash'):
            self.package.bundle(out, 'v1.1.0', self.sha, digest)
        with self.assertRaisesRegex(ValueError, 'manifest'):
            self.package.bundle(out, 'v1.1.0', self.sha, '0' * 64)

    def test_missing_wrong_and_excluded_license_fail(self):
        (self.repo / 'LICENSE').unlink()
        missing = self.commit()
        (self.repo / 'LICENSE').write_text('wrong license')
        incorrect = self.commit()
        for sha in (missing, incorrect):
            with self.subTest(sha=sha), self.assertRaisesRegex(ValueError, 'LICENSE'):
                self.build('output', sha)
        self.expected = hashlib.sha256(b'wrong license').hexdigest()
        with self.assertRaisesRegex(ValueError, 'LICENSE'):
            self.build('output', incorrect)
        (self.repo / 'LICENSE').write_bytes(self.license)
        self.expected = hashlib.sha256(self.license).hexdigest()
        (self.repo / '.gitattributes').write_text('LICENSE export-ignore\n')
        with self.assertRaisesRegex(ValueError, 'LICENSE'):
            self.build('output', self.commit())

    def test_divergent_second_app_fails_without_version_directory(self):
        with self.assertRaisesRegex(ValueError, 'not reproducible'):
            self.build('output', second_app=b'alt')
        self.assertFalse((self.repo / 'output/llama-menu-v1.1.0').exists())

    def test_non_arm64_fails_without_version_directory(self):
        with self.assertRaisesRegex(ValueError, 'arm64'):
            self.build('output', arch='arm64 x86_64')
        self.assertFalse((self.repo / 'output/llama-menu-v1.1.0').exists())

    def test_bad_extracted_signature_and_local_archive_overrides_fail(self):
        with self.assertRaises(subprocess.CalledProcessError):
            self.build('output', bad_signature=True)
        self.assertFalse((self.repo / 'output/llama-menu-v1.1.0').exists())
        attributes = self.repo / '.git/info/attributes'
        attributes.parent.mkdir(exist_ok=True)
        attributes.write_text('build.sh export-ignore\n')
        with self.assertRaisesRegex(ValueError, 'info/attributes'):
            self.build('output')

    def test_version_and_sha_are_canonical(self):
        for version in ('v1.1.0', 'v1.9.100', 'v2.0.0'):
            self.package.validate(version, self.sha)
        for version in ('1.1.0', 'v1.0.99', 'v0.9.0', 'v1.01.0', 'v1.1.00', 'v1.1.0-rc.1',
                        'v1.1.0+1', 'v1.1.0\n', 'v２.0.0'):
            with self.subTest(version=version), self.assertRaises(ValueError):
                self.package.validate(version, self.sha)
        for sha in ('HEAD', self.sha[:12], self.sha.upper(), 'a' * 41):
            with self.subTest(sha=sha), self.assertRaises(ValueError):
                self.package.validate('v1.1.0', sha)


if __name__ == '__main__':
    unittest.main()

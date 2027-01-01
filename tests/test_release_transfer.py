import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / '.github'))


class TransferTest(unittest.TestCase):
    def test_authenticated_ciphertext_round_trip_and_tamper(self):
        import release_transfer
        from release_package import asset_names
        with tempfile.TemporaryDirectory() as scratch:
            root = Path(scratch)
            key, cert = root / 'fixture.key', root / 'fixture.pem'
            openssl = shutil.which('openssl')
            self.assertIsNotNone(openssl, 'OpenSSL 3+ is required on PATH')
            version = subprocess.check_output([openssl, 'version'], text=True)
            self.assertRegex(version, r'^OpenSSL (?:[3-9]|[1-9][0-9]+)\.')
            subprocess.run([openssl, 'req', '-x509', '-newkey', 'rsa:2048', '-nodes',
                            '-subj', '/CN=offline-release-fixture', '-days', '1',
                            '-keyout', key, '-out', cert], check=True, capture_output=True)
            names = asset_names('v1.1.0')
            src = root / 'source'
            src.mkdir()
            for name in names:
                (src / name).write_bytes(os.urandom(1024))
            sealed = root / 'sealed'
            release_transfer.transfer('seal', 'v1.1.0', src, sealed, cert.read_text(), openssl)
            self.assertEqual({p.name for p in sealed.iterdir()}, {f'{name}.cms' for name in names})
            for name in names:
                self.assertNotIn((src / name).read_bytes(), (sealed / f'{name}.cms').read_bytes())
            opened = root / 'opened'
            release_transfer.transfer('open', 'v1.1.0', sealed, opened, key.read_text(), openssl)
            self.assertEqual({p.name: p.read_bytes() for p in opened.iterdir()},
                             {p.name: p.read_bytes() for p in src.iterdir()})
            member = sealed / f'{names[0]}.cms'
            data = member.read_bytes()
            middle = len(data) // 2
            for corrupt in (data[:middle], data[:middle] + bytes([data[middle] ^ 1]) + data[middle + 1:]):
                member.write_bytes(corrupt)
                with self.assertRaises(subprocess.CalledProcessError):
                    release_transfer.transfer('open', 'v1.1.0', sealed, root / 'tampered', key.read_text(), openssl)
                self.assertFalse((root / 'tampered').exists())


if __name__ == '__main__':
    unittest.main()

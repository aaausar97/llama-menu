#!/usr/bin/env python3
"""Transfer only encrypted assets through public Actions artifact storage."""

import argparse
import os
from pathlib import Path
import stat
import subprocess
import tempfile

from release_package import MAX_ASSET, asset_names, validate_version


def transfer(mode, version, source, destination, pem, openssl):
    validate_version(version)
    sealing = mode == 'seal'
    names = asset_names(version)
    encrypted = tuple(name + '.cms' for name in names)
    inputs, outputs = (names, encrypted) if sealing else (encrypted, names)
    if source.is_symlink() or {p.name for p in source.iterdir()} != set(inputs):
        raise ValueError('unexpected transfer files')
    if os.path.lexists(destination):
        raise FileExistsError(destination)
    if not pem:
        raise ValueError('missing transfer certificate or private key')
    with tempfile.TemporaryDirectory(prefix='.transfer-', dir=destination.parent) as tmp:
        stage = Path(tmp)
        result = stage / 'result'
        result.mkdir(mode=0o700)
        material = stage / 'material.pem'
        material.write_text(pem, encoding='ascii')
        material.chmod(0o600)
        if sealing:
            command = ['-encrypt', '-aes-256-gcm', '-stream', '-outform', 'DER',
                       '-recip', material, '-keyopt', 'rsa_padding_mode:oaep', '-keyopt', 'rsa_oaep_md:sha256']
        else:
            command = ['-decrypt', '-inform', 'DER', '-inkey', material]
        for src, dst in zip(inputs, outputs, strict=True):
            path = source / src
            info = path.lstat()
            if not stat.S_ISREG(info.st_mode) or not 0 < info.st_size <= MAX_ASSET + (1 << 20):
                raise ValueError('invalid transfer file')
            # In open mode OpenSSL can emit partial output before authentication
            # fails. Keep it private until *every* decryption has succeeded.
            reply = subprocess.run([openssl, 'cms', '-binary', *command, '-in', path, '-out', result / dst],
                                   capture_output=True)
            reply.check_returncode()
        result.rename(destination)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('mode', choices=('seal', 'open'))
    parser.add_argument('version')
    parser.add_argument('source', type=Path)
    parser.add_argument('destination', type=Path)
    parser.add_argument('--openssl', required=True)
    args = parser.parse_args()
    try:
        transfer(args.mode, args.version, args.source, args.destination,
                 os.environ.pop('RELEASE_TRANSFER_PEM', ''), args.openssl)
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        parser.exit(1, f'encrypted transfer failed: {error}\n')


if __name__ == '__main__':
    main()

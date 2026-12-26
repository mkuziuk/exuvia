#!/usr/bin/env python3
"""Build this repository's network-free GUI fixtures with explicit toolchains."""
import argparse
import hashlib
import gzip
import io
import json
from pathlib import Path, PurePosixPath
import struct
import subprocess
import tarfile
import tempfile

ROOT = Path(__file__).resolve().parents[1]


def tar_bytes(files):
    output = io.BytesIO()
    with tarfile.open(fileobj=output, mode='w') as archive:
        directories = {str(parent) for name in files for parent in PurePosixPath(name).parents}
        for name in sorted(directories, key=lambda value: (value.count('/'), value)):
            info = tarfile.TarInfo(name if name == '.' else './' + name)
            info.type, info.mode, info.mtime = tarfile.DIRTYPE, 0o755, 0
            archive.addfile(info)
        for name, (data, mode) in files.items():
            info = tarfile.TarInfo(name)
            info.size, info.mode, info.mtime = len(data), mode, 0
            archive.addfile(info, io.BytesIO(data))
    # GzipFile fixes the OS byte across Python versions and host systems.
    compressed = io.BytesIO()
    with gzip.GzipFile(fileobj=compressed, mode='wb', compresslevel=9, mtime=0) as stream:
        stream.write(output.getvalue())
    return compressed.getvalue()


def linux():
    control = b'''Package: exuvia-fixture
Version: 1.0.0
Architecture: all
Maintainer: exuvia
Depends: python3, python3-gi, gir1.2-gtk-3.0
Description: Owned exuvia GUI acceptance fixture without network access
'''
    desktop = b'''[Desktop Entry]
Type=Application
Name=exuvia-fixture
Exec=/usr/bin/python3 /usr/share/exuvia-fixture/fixture.py
Terminal=false
Categories=Utility;
'''
    members = {'debian-binary': b'2.0\n',
               'control.tar.gz': tar_bytes({'./control': (control, 0o644)}),
               'data.tar.gz': tar_bytes({
                   './usr/share/applications/exuvia-fixture.desktop': (desktop, 0o644),
                   './usr/share/exuvia-fixture/fixture.py': ((ROOT / 'tests/fixtures/linux/fixture.py').read_bytes(), 0o644)})}
    output = ROOT / 'dist/linux/exuvia-fixture_1.0.0_all.deb'
    output.parent.mkdir(parents=True, exist_ok=True)
    with output.open('wb') as archive:
        archive.write(b'!<arch>\n')
        for name, data in members.items():
            archive.write(f'{name + "/":<16}{0:<12}{0:<6}{0:<6}{"100644":<8}{len(data):<10}`\n'.encode())
            archive.write(data)
            if len(data) % 2:
                archive.write(b'\n')
    return output


def windows(dotnet, architecture):
    project = ROOT / 'tests/fixtures/windows/ExuviaFixture.csproj'
    version = subprocess.check_output([str(dotnet), '--version'], cwd=project.parent, text=True).strip()
    if version != '8.0.419':
        raise RuntimeError('fixture requires .NET SDK 8.0.419')
    with tempfile.TemporaryDirectory(prefix='exuvia-fixture-') as temporary:
        subprocess.run([str(dotnet), 'publish', str(project), '--configuration', 'Release',
                        '--runtime', 'win-' + architecture, '--self-contained', 'true',
                        '--output', temporary, '--nologo', '--verbosity', 'minimal',
                        '-p:PlatformTarget=' + ('x64' if architecture == 'x64' else 'ARM64'),
                        '-p:BaseIntermediateOutputPath=' + str(ROOT / '.tools/fixture-build' / architecture / 'obj') + '/',
                        '-p:BaseOutputPath=' + str(ROOT / '.tools/fixture-build' / architecture / 'bin') + '/',
                        '-p:ContinuousIntegrationBuild=true', '-p:Deterministic=true'],
                       cwd=project.parent, check=True)
        source = Path(temporary) / 'ExuviaFixture.exe'
        if list(Path(temporary).iterdir()) != [source]:
            raise RuntimeError('expected one self-contained executable')
        data = source.read_bytes()
        offset = struct.unpack_from('<I', data, 0x3c)[0]
        machine = 0x8664 if architecture == 'x64' else 0xaa64
        if data[:2] != b'MZ' or data[offset:offset+4] != b'PE\0\0' or struct.unpack_from('<H', data, offset+4)[0] != machine:
            raise RuntimeError('fixture PE architecture mismatch')
        output = ROOT / ('dist/windows-x64' if architecture == 'x64' else 'dist/windows') / 'ExuviaFixture.exe'
        output.parent.mkdir(parents=True, exist_ok=True)
        output.write_bytes(data)
        return output


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('--platform', choices=['linux', 'windows'], required=True)
    parser.add_argument('--architecture', choices=['x64', 'arm64'], default='x64')
    parser.add_argument('--dotnet', type=Path, default=Path.home() / '.dotnet/dotnet')
    args = parser.parse_args()
    artifact = linux() if args.platform == 'linux' else windows(args.dotnet, args.architecture)
    print(json.dumps({'artifact': str(artifact), 'sha256': hashlib.sha256(artifact.read_bytes()).hexdigest()}))

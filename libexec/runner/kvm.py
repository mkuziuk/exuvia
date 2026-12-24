#!/usr/bin/env python3
"""Account-owned, bounded JSON interface to disposable libvirt guests.

The SSH client never supplies a host path, domain XML, or shell command. Domain
ownership is checked against both the durable record and live libvirt XML.
"""
import contextlib
import ctypes
import fcntl
import hashlib
import ipaddress
import json
import os
from pathlib import Path
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import uuid
import xml.etree.ElementTree as ET

PROTOCOL = 1
ROOT = Path('/var/lib/maclab')
NETWORK = 'maclab'
SUBNET = ipaddress.ip_network('192.168.153.0/24')
LEASE_SECONDS = 900
MAX_RUN_SECONDS = 7200
ID = re.compile(r'[A-Za-z0-9][A-Za-z0-9._-]{0,127}\Z')
OWNER_NS = 'urn:maclab:runner:1'


class Blocked(RuntimeError):
    pass


class Interrupted(RuntimeError):
    """Cancellation must escape readiness loops that retry Blocked errors."""


def check(value, message):
    if not value:
        raise Blocked(message)


def publish_directory(source, destination):
    """Atomically publish a reservation, even if an empty destination races us."""
    # os.rename can replace an existing empty directory. Both the Linux
    # worker and the macOS host tests require an exclusive rename.
    libc = ctypes.CDLL(None, use_errno=True)
    old, new = os.fsencode(source), os.fsencode(destination)
    if sys.platform == 'darwin':
        result = libc.renamex_np(old, new, 4)  # RENAME_EXCL
    elif sys.platform == 'linux' and hasattr(libc, 'renameat2'):
        result = libc.renameat2(-100, old, -100, new, 1)  # AT_FDCWD, RENAME_NOREPLACE
    else:
        raise Blocked('worker filesystem requires exclusive directory rename')
    if result:
        error = ctypes.get_errno()
        raise OSError(error, os.strerror(error), str(destination))


def run_owner(request):
    owner = request.get('owner')
    try:
        check(isinstance(owner, str) and str(uuid.UUID(owner)) == owner, 'invalid owner UUID')
    except ValueError as error:
        raise Blocked('invalid owner UUID') from error
    return owner


def sha256(path):
    h = hashlib.sha256()
    with open(path, 'rb') as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b''):
            h.update(chunk)
    return h.hexdigest()


def payload_sha256():
    # Include all deployed code, including baked guest helpers and media pins.
    root = Path(__file__).resolve().parents[2]
    h = hashlib.sha256()
    for directory in ('bin', 'libexec', 'config'):
        for path in sorted((root / directory).rglob('*')):
            if path.is_file() and '__pycache__' not in path.parts and path.suffix != '.pyc':
                h.update(str(path.relative_to(root)).encode() + b'\0')
                h.update(bytes.fromhex(sha256(path)))
    return h.hexdigest()


def command(argv, timeout=60):
    try:
        p = subprocess.run(argv, capture_output=True, text=True, timeout=timeout,
                           env={**os.environ, 'LC_ALL': 'C', 'LANG': 'C'})
    except (OSError, subprocess.TimeoutExpired) as error:
        raise Blocked(f'{argv[0]} unavailable or timed out') from error
    check(p.returncode == 0, f'{argv[0]} failed: {p.stderr.strip()[:1500]}')
    return p.stdout.strip()


LOADED_PAYLOAD_SHA256 = payload_sha256()


class Runner:
    def __init__(self, root=ROOT, execute=command, now=time.time):
        self.root, self.execute, self.now = Path(root), execute, now
        self.safe(self.root)
        self.root.mkdir(mode=0o711, parents=True, exist_ok=True)
        for leaf in ('runs', 'vms', 'templates', 'retired'):
            self.safe(self.root / leaf).mkdir(mode=0o711, exist_ok=True)
            os.chmod(self.root / leaf, 0o711)

    def safe(self, path):
        path = Path(path)
        check(path.is_absolute(), 'runner path is not absolute')
        for part in (path, *path.parents):
            check(not part.is_symlink(), f'symlink in runner path: {part}')
        return path

    def write(self, path, value):
        path = self.safe(path)
        temporary = path.with_name(path.name + '.tmp-' + uuid.uuid4().hex)
        try:
            with open(temporary, 'x', encoding='utf-8') as stream:
                os.chmod(temporary, 0o600)
                json.dump(value, stream, sort_keys=True)
                stream.flush()
                os.fsync(stream.fileno())
            os.replace(temporary, path)
            self.sync_directory(path.parent)
        finally:
            temporary.unlink(missing_ok=True)

    @staticmethod
    def sync_directory(directory):
        fd = os.open(directory, os.O_RDONLY)
        try:
            os.fsync(fd)
        finally:
            os.close(fd)

    @contextlib.contextmanager
    def reservation(self, destination):
        # A crash while building the directory must leave the final name
        # absent. Use the same filesystem even if VM storage is a mount.
        with tempfile.TemporaryDirectory(prefix='.prepare-', dir=destination.parent) as stage:
            path = Path(stage) / destination.name
            path.mkdir(mode=0o700)
            yield path
            publish_directory(path, destination)
            self.sync_directory(destination.parent)

    def read(self, path):
        try:
            with open(self.safe(path), encoding='utf-8') as stream:
                return json.load(stream)
        except (OSError, ValueError) as error:
            raise Blocked(f'unreadable runner record: {path}') from error

    @contextlib.contextmanager
    def locked(self):
        with open(self.safe(self.root / 'control.lock'), 'a') as stream:
            fcntl.flock(stream, fcntl.LOCK_EX)
            yield

    def virsh(self, *args):
        return self.execute(['virsh', '--connect', 'qemu:///system', *args])

    def inventory(self):
        output = self.virsh('list', '--all', '--uuid')
        identities = output.splitlines() if output else []
        check(all(str(uuid.UUID(x)) == x for x in identities), 'invalid libvirt inventory')
        return identities

    def domain_names(self):
        output = self.virsh('list', '--all', '--name')
        return output.splitlines() if output else []

    def record_path(self, run_id):
        check(isinstance(run_id, str) and ID.fullmatch(run_id), 'invalid run ID')
        return self.safe(self.root / 'runs' / run_id / 'state.json')

    def cancellation_path(self, record):
        # A leading dot cannot collide with a legal run ID. A single file in
        # runs/ can be atomically published and synced without claiming a VM.
        return self.safe(record.parent.with_name('.cancelled-' + record.parent.name + '.json'))

    def record(self, request):
        s = self.read(self.record_path(request.get('run_id')))
        check(s['run_id'] == request['run_id'] and s['owner'] == request.get('owner'),
              'run ownership mismatch')
        check(s['platform'] in ('linux', 'windows'), 'invalid recorded platform')
        check(request.get('platform', s['platform']) == s['platform'], 'persisted platform mismatch')
        expected = ('maclab2-run-linux-' if s['platform'] == 'linux' else 'maclab-run-windows-') + s['run_id']
        check(s['vm_name'] == expected, 'recorded VM identity mismatch')
        check(str(uuid.UUID(s['uuid'])) == s['uuid'], 'invalid recorded domain UUID')
        check(s['vm_dir'] == str(self.root / 'vms' / s['run_id']), 'recorded VM path mismatch')
        vm_dir = self.safe(s['vm_dir'])
        if 'vm_directory' in s and vm_dir.exists():
            check(vm_dir.is_dir() and s['vm_directory'] == self.directory_id(vm_dir),
                  'VM directory ownership mismatch')
        return s

    @staticmethod
    def directory_id(path):
        metadata = path.stat()
        return [metadata.st_dev, metadata.st_ino]

    def save(self, s):
        self.write(self.record_path(s['run_id']), s)

    def available_slot(self):
        active = self.safe(self.root / 'active.json')
        check(not active.exists(), 'worker already has an active run or template operation')
        return active

    def claim(self, owner):
        self.write(self.available_slot(), {'owner': owner})

    def release(self, owner):
        path = self.root / 'active.json'
        if path.exists():
            check(self.read(path)['owner'] == owner, 'active ownership mismatch')
            path.unlink()

    def template(self, platform):
        check(platform in ('linux', 'windows'), 'unsupported KVM platform')
        directory = self.safe(self.root / 'templates' / (platform + '-x64-v1'))
        m = self.read(directory / 'manifest.json')
        check(m.get('platform') == platform and m.get('architecture') == 'x86_64'
              and m.get('verified') is True, 'template has not passed verification')
        from templates import baked_hash, firmware_for
        check(m.get('baked_sha256') == baked_hash(platform), 'template helpers are stale; rebuild the KVM template')
        check(m.get('firmware') == str(firmware_for(platform)), 'template firmware selection is stale; rebuild the template')
        check(sha256(m['firmware']) == m.get('firmware_sha256'), 'host firmware changed; re-verify the template')
        for leaf in ('disk.qcow2', 'nvram.fd'):
            check(sha256(self.safe(directory / leaf)) == m.get('files', {}).get(leaf),
                  f'template fingerprint mismatch: {leaf}')
        return directory, m

    def doctor(self, request):
        check(os.uname().sysname == 'Linux' and os.uname().machine == 'x86_64', 'worker must run x86_64 Linux')
        check(os.access('/dev/kvm', os.R_OK | os.W_OK), '/dev/kvm is unavailable')
        version = self.virsh('version')
        check('QEMU' in version, 'libvirt QEMU is unavailable')
        self.inventory()
        network = ET.fromstring(self.virsh('net-dumpxml', NETWORK))
        check(network.find('ip').get('address') == '192.168.153.1', 'unexpected maclab network')
        check('Active:         yes' in self.virsh('net-info', NETWORK), 'maclab network is inactive')
        self.execute(['systemctl', '--user', 'is-active', 'maclab-reap.timer'])
        check(self.execute(['systemctl', '--user', 'show', 'maclab-reap.service', '--property=Result', '--value']) == 'success',
              'the last guest expiry service invocation failed')
        self.execute(['systemctl', 'is-active', 'maclab-firewall.service'])
        result = {'architecture': 'x86_64', 'hypervisor': 'kvm', 'host': os.uname().nodename}
        if request.get('platform'):
            directory, manifest = self.template(request['platform'])
            result.update(template=str(directory), manifest=manifest,
                          template_sha256=sha256(directory / 'manifest.json'))
        return result

    def xml(self, s, disk, nvram, firmware, *, media=(), stop_on_reboot=False):
        d = ET.Element('domain', type='kvm')
        ET.SubElement(d, 'name').text = s['vm_name']
        ET.SubElement(d, 'uuid').text = s['uuid']
        md = ET.SubElement(d, 'metadata')
        ET.SubElement(md, '{' + OWNER_NS + '}owner', run=s['run_id'], owner=s['owner'])
        ET.SubElement(d, 'memory', unit='MiB').text = str(s.get('memory_mib', 8192))
        ET.SubElement(d, 'vcpu', placement='static').text = '2'
        osxml = ET.SubElement(d, 'os')
        ET.SubElement(osxml, 'type', arch='x86_64', machine='q35').text = 'hvm'
        loader = ET.SubElement(osxml, 'loader', readonly='yes', type='pflash')
        if s['platform'] == 'windows':
            loader.set('secure', 'yes')
        loader.text = str(firmware)
        ET.SubElement(osxml, 'nvram').text = str(nvram)
        ET.SubElement(osxml, 'boot', dev='hd')
        if media:
            ET.SubElement(osxml, 'boot', dev='cdrom')
        features = ET.SubElement(d, 'features')
        ET.SubElement(features, 'acpi')
        ET.SubElement(features, 'apic')
        if s['platform'] == 'windows':
            ET.SubElement(features, 'smm', state='on')
            hyperv = ET.SubElement(features, 'hyperv', mode='custom')
            for name in ('relaxed', 'vapic', 'vpindex', 'synic', 'stimer'):
                ET.SubElement(hyperv, name, state='on')
            ET.SubElement(hyperv, 'spinlocks', state='on', retries='8191')
        ET.SubElement(d, 'cpu', mode='host-passthrough', check='none', migratable='off')
        clock = ET.SubElement(d, 'clock', offset='localtime' if s['platform'] == 'windows' else 'utc')
        if s['platform'] == 'windows':
            # Synthetic clocks avoid Windows' expensive emulated HPET fallback.
            ET.SubElement(clock, 'timer', name='hypervclock', present='yes')
        ET.SubElement(d, 'on_poweroff').text = 'destroy'
        ET.SubElement(d, 'on_reboot').text = 'destroy' if stop_on_reboot else 'restart'
        ET.SubElement(d, 'on_crash').text = 'destroy'
        devices = ET.SubElement(d, 'devices')
        drive = ET.SubElement(devices, 'disk', type='file', device='disk')
        # Buffered I/O gives Btrfs ownership of write buffers until checksums
        # and data reach disk. cache=none previously produced checksum failures.
        # writeback still honors guest flushes; never use cache=unsafe.
        ET.SubElement(drive, 'driver', name='qemu', type='qcow2', cache='writeback', io='threads')
        ET.SubElement(drive, 'source', file=str(disk))
        ET.SubElement(drive, 'target', dev='sda', bus='sata')
        for index, path in enumerate(media):
            cd = ET.SubElement(devices, 'disk', type='file', device='cdrom')
            ET.SubElement(cd, 'driver', name='qemu', type='raw')
            ET.SubElement(cd, 'source', file=str(path))
            ET.SubElement(cd, 'target', dev='sd' + chr(ord('b') + index), bus='sata')
            ET.SubElement(cd, 'readonly')
        net = ET.SubElement(devices, 'interface', type='network')
        ET.SubElement(net, 'mac', address=s['mac'])
        ET.SubElement(net, 'source', network=NETWORK)
        ET.SubElement(net, 'model', type='e1000e' if s['platform'] == 'windows' else 'virtio')
        ET.SubElement(devices, 'input', type='tablet', bus='usb')
        ET.SubElement(devices, 'controller', type='usb', model='qemu-xhci')
        video = ET.SubElement(devices, 'video')
        model = ET.SubElement(video, 'model', type='vga', vram='65536', heads='1', primary='yes', edid='on')
        ET.SubElement(model, 'resolution', x='1440', y='900')
        graphics = ET.SubElement(devices, 'graphics', type='vnc', autoport='yes', listen='127.0.0.1')
        ET.SubElement(graphics, 'listen', type='address', address='127.0.0.1')
        serial = ET.SubElement(devices, 'serial', type='file')
        ET.SubElement(serial, 'source', path=str(Path(s['vm_dir']) / 'serial.log'))
        ET.SubElement(serial, 'target', port='0')
        if s['platform'] == 'windows':
            tpm = ET.SubElement(devices, 'tpm', model='tpm-crb')
            ET.SubElement(tpm, 'backend', type='emulator', version='2.0', persistent_state='no')
        # No shared filesystems, clipboard channel, audio, passthrough, or guest agent.
        return ET.tostring(d, encoding='unicode')

    def assert_domain(self, s):
        xml = ET.fromstring(self.virsh('dumpxml', s['uuid']))
        owner = xml.find('metadata/{' + OWNER_NS + '}owner')
        check(xml.findtext('name') == s['vm_name'] and xml.findtext('uuid') == s['uuid']
              and owner is not None and owner.get('run') == s['run_id']
              and owner.get('owner') == s['owner'], 'live domain ownership mismatch')
        source = xml.find("devices/disk[@device='disk']/source")
        check(source is not None and source.get('file') == str(Path(s['vm_dir']) / 'disk.qcow2'),
              'live domain disk mismatch')
        check(xml.findtext('os/nvram') == str(Path(s['vm_dir']) / 'nvram.fd'), 'live domain NVRAM mismatch')
        interfaces = xml.findall('devices/interface')
        check(len(interfaces) == 1 and interfaces[0].find('mac').get('address') == s['mac']
              and interfaces[0].find('source').get('network') == NETWORK, 'live domain network mismatch')
        check(len(xml.findall("devices/disk[@device='disk']")) == 1, 'unexpected extra guest disk')
        check(not any(xml.find('devices/' + tag) is not None for tag in ('filesystem', 'sound', 'hostdev', 'channel')),
              'unexpected host integration in live domain')

    def up(self, request):
        platform, owner, run_id = request.get('platform'), run_owner(request), request.get('run_id')
        lease_seconds = request.get('lease_seconds', LEASE_SECONDS)
        check(type(lease_seconds) is int and 60 <= lease_seconds <= 3600, 'invalid lease duration')
        record = self.record_path(run_id)
        check(not record.parent.exists(), 'remote run ID already exists')
        check(not self.cancellation_path(record).exists(), 'remote start was cancelled')
        directory, manifest = self.template(platform)
        check(sha256(directory / 'manifest.json') == request.get('template_sha256'), 'selected template changed')
        name = ('maclab2-run-linux-' if platform == 'linux' else 'maclab-run-windows-') + run_id
        vm_dir = self.safe(self.root / 'vms' / run_id)
        check(not vm_dir.exists() and name not in self.domain_names(), 'VM destination already exists')
        self.available_slot()
        s = {'run_id': run_id, 'platform': platform, 'owner': owner, 'uuid': str(uuid.uuid4()),
             'vm_name': name, 'vm_dir': str(vm_dir),
             'status': 'creating', 'created_at': self.now(),
             'lease_seconds': lease_seconds, 'expires_at': self.now() + lease_seconds, 'max_expires_at': self.now() + MAX_RUN_SECONDS,
             'mac': '52:54:00:' + ':'.join(f'{x:02x}' for x in os.urandom(3)),
             'template_sha256': request['template_sha256'], 'memory_mib': 4096 if platform == 'windows' else 3072}
        # Under control.lock, publish the complete record before the empty
        # VM directory. Its inode is preserved across the exclusive rename.
        with self.reservation(vm_dir) as disk, self.reservation(record.parent) as run:
            s['vm_directory'] = self.directory_id(disk)
            self.write(run / record.name, s)
        self.claim('run:' + run_id)
        try:
            os.chmod(vm_dir, 0o711)
            self.execute(['qemu-img', 'create', '-f', 'qcow2', '-F', 'qcow2', '-b',
                          str(directory / 'disk.qcow2'), str(vm_dir / 'disk.qcow2')])
            shutil.copyfile(directory / 'nvram.fd', vm_dir / 'nvram.fd')
            xml_path = vm_dir / 'domain.xml'
            xml_path.write_text(self.xml(s, vm_dir / 'disk.qcow2', vm_dir / 'nvram.fd', manifest['firmware']))
            self.virsh('define', str(xml_path))
            self.assert_domain(s)
            self.execute(['systemctl', '--user', 'start', 'maclab-awake.service'])
            self.virsh('start', s['uuid'])
            s['status'] = 'starting'
            self.save(s)
            return s
        except Exception:
            # Retain the reservation on every uncertain failure. The reaper and
            # client can clean it using the same durable owner and domain proof.
            s['status'] = 'cleanup_failed'
            self.save(s)
            raise

    def state(self, request, renew=True):
        s = self.record(request)
        if s['status'] in ('deleted', 'kept'):
            return s
        if self.now() >= s['expires_at']:
            return self.down(request)
        check(self.read(self.root / 'active.json')['owner'] == 'run:' + s['run_id'], 'active run mismatch')
        if renew:
            s['expires_at'] = min(self.now() + s['lease_seconds'], s['max_expires_at'])
        if s['uuid'] in self.inventory():
            self.assert_domain(s)
            s['power'] = self.virsh('domstate', s['uuid'])
            # Exact MAC plus one live, bounded DHCP lease. Never pick a first match.
            rows = self.virsh('net-dhcp-leases', NETWORK, '--mac', s['mac']).splitlines()
            ips = []
            s.pop('ip', None)
            for row in rows:
                fields = row.split()
                if len(fields) >= 5 and fields[2].lower() == s['mac']:
                    if s['platform'] == 'linux' and (len(fields) < 7 or fields[6].lower() != '01:' + s['mac']):
                        continue
                    expiry = time.mktime(time.strptime(' '.join(fields[:2]), '%Y-%m-%d %H:%M:%S'))
                    ip = ipaddress.ip_interface(fields[4]).ip
                    if expiry > self.now() and ip in SUBNET:
                        ips.append(str(ip))
            check(len(ips) <= 1, 'ambiguous guest DHCP leases')
            if ips:
                s['ip'] = ips[0]
        self.save(s)
        return s

    def qemu_absent(self, s):
        # Supplement libvirt with the exact QEMU UUID, never a name substring.
        for path in Path('/proc').glob('[0-9]*/cmdline'):
            try:
                args = path.read_bytes().split(b'\0')
            except FileNotFoundError:
                continue
            except PermissionError as error:
                raise Blocked('cannot prove QEMU process absence') from error
            if b'-uuid' in args:
                index = args.index(b'-uuid')
                check(index + 1 >= len(args) or args[index + 1] != s.get('uuid', '').encode(), 'owned QEMU process still exists')
            if b'-name' in args:
                index = args.index(b'-name')
                if index + 1 < len(args):
                    name = args[index + 1].split(b',')[0].removeprefix(b'guest=')
                    check(name != s['vm_name'].encode(), 'named QEMU process still exists')

    def down(self, request):
        # A disconnected controller's down can reach the lock before its up.
        # Never release a slot or delete anything for an unrecorded request.
        record = self.record_path(request.get('run_id'))
        if not record.exists():
            platform = request.get('platform')
            check(platform in ('linux', 'windows'), 'missing persisted platform')
            run_id = request['run_id']
            identity = {'run_id': run_id, 'owner': run_owner(request), 'platform': platform}
            fence = self.cancellation_path(record)
            if fence.exists():
                check(self.read(fence) == identity, 'cancelled run ownership mismatch')
            name = ('maclab2-run-linux-' if platform == 'linux' else 'maclab-run-windows-') + run_id
            check(not record.parent.exists() and name not in self.domain_names()
                  and not self.safe(self.root / 'vms' / run_id).exists(), 'unrecorded run assets exist')
            active = self.root / 'active.json'
            check(not active.exists() or self.read(active)['owner'] != 'run:' + run_id, 'unrecorded run still owns the host')
            self.qemu_absent({'vm_name': name})
            # Under the same control lock as up, persist the reservation before
            # reporting absence. Repeat the sync on a retry after a lost reply.
            self.write(fence, identity)
            return {**identity, 'status': 'deleted', 'cleanup_proof': {
                'domain_absent': True, 'qemu_absent': True, 'disk_absent': True,
                'never_created': True, 'start_fenced': True}}
        s = self.record(request)
        if s['status'] == 'deleted':
            check(s['uuid'] not in self.inventory() and s['vm_name'] not in self.domain_names()
                  and not Path(s['vm_dir']).exists(), 'deleted run reappeared')
            self.qemu_absent(s)
            # A crash can split the durable deletion proof from slot release.
            # A later owner may already be using the same worker.
            active = self.root / 'active.json'
            owner = 'run:' + s['run_id']
            if active.exists() and self.read(active)['owner'] == owner:
                self.release(owner)
            return s
        try:
            active = self.root / 'active.json'
            check(not active.exists() or self.read(active)['owner'] == 'run:' + s['run_id'],
                  'another run owns the worker; retained-guest cleanup must wait')
            if s['uuid'] in self.inventory():
                self.assert_domain(s)
                if self.virsh('domstate', s['uuid']) != 'shut off':
                    self.virsh('destroy', s['uuid'])
                check(self.virsh('domstate', s['uuid']) == 'shut off', 'domain did not stop')
                self.qemu_absent(s)
                if request.get('keep'):
                    s['status'] = 'kept'
                    self.save(s)
                    self.execute(['systemctl', '--user', 'stop', 'maclab-awake.service'])
                    self.release('run:' + s['run_id'])
                    return s
                args = ['undefine', s['uuid'], '--nvram']
                if s['platform'] == 'windows':
                    args.append('--tpm')
                self.virsh(*args)
            check(not request.get('keep'), 'cannot retain a missing domain')
            check(s['uuid'] not in self.inventory() and s['vm_name'] not in self.domain_names(),
                  'domain remains registered or its name was reused')
            self.qemu_absent(s)
            path = self.safe(s['vm_dir'])
            if path.exists():
                if 'vm_directory' in s:
                    check(s['vm_directory'] == self.directory_id(path), 'VM directory changed during cleanup')
                check(not any(p.is_symlink() for p in path.rglob('*')), 'symlink in VM assets')
                shutil.rmtree(path)
            check(not path.exists() and s['uuid'] not in self.inventory(), 'VM deletion unproven')
            self.execute(['systemctl', '--user', 'stop', 'maclab-awake.service'])
            s.update(status='deleted', deleted_at=self.now(), cleanup_proof={
                'domain_absent': True, 'qemu_absent': True, 'disk_absent': True})
            self.save(s)
            self.release('run:' + s['run_id'])
            return s
        except Exception:
            # Never overwrite a durable terminal decision if releasing
            # the slot fails. A retry must respect the retained clone.
            if s['status'] not in ('kept', 'deleted'):
                s['status'] = 'cleanup_failed'
                self.save(s)
            raise

    def reap(self):
        path = self.root / 'active.json'
        if not path.exists():
            return {'reaped': []}
        owner = self.read(path)['owner']
        if owner.startswith('run:'):
            run_id = owner[4:]
            s = self.read(self.record_path(run_id))
            if self.now() >= s['expires_at']:
                request = {'run_id': run_id, 'owner': s['owner']}
                if s['status'] == 'kept':
                    # The worker may have died after saving retention but
                    # before releasing its slot. Only finish that release.
                    s = self.record(request)
                    check(s['uuid'] in self.inventory(), 'retained domain missing')
                    self.assert_domain(s)
                    check(self.virsh('domstate', s['uuid']) == 'shut off', 'retained domain not stopped')
                    self.qemu_absent(s)
                    self.execute(['systemctl', '--user', 'stop', 'maclab-awake.service'])
                    self.release(owner)
                else:
                    self.down(request)
                return {'reaped': [run_id]}
        return {'reaped': []}

    def handle(self, request):
        check(isinstance(request, dict) and request.get('protocol') == PROTOCOL, 'runner protocol mismatch')
        action = request.get('action')
        if action == 'hello':
            return {'protocol': PROTOCOL, 'payload_sha256': payload_sha256(), 'host': os.uname().nodename}
        with self.locked():
            check(payload_sha256() == LOADED_PAYLOAD_SHA256, 'runner was redeployed while waiting; reconnect')
            if action in ('doctor', 'up', 'template-prepare', 'template-verify'):
                check(request.get('payload_sha256') == LOADED_PAYLOAD_SHA256, 'runner code differs; redeploy before proceeding')
            if action == 'doctor':
                return self.doctor(request)
            if action == 'up':
                return self.up(request)
            if action == 'state':
                return self.state(request)
            if action == 'down':
                return self.down(request)
            if action == 'reap':
                return self.reap()
            if action in ('template-prepare', 'template-verify'):
                from templates import prepare, verify
                return (prepare if action == 'template-prepare' else verify)(self, request)
        raise Blocked('unknown runner action')


def main():
    os.umask(0o077)
    def interrupted(signum, frame):
        raise Interrupted('runner interrupted by signal ' + str(signum))
    for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        signal.signal(sig, interrupted)
    try:
        raw = sys.stdin.buffer.read(65537)
        check(len(raw) <= 65536, 'request exceeds size limit')
        request = json.loads(raw)
        result = Runner().handle(request)
        print(json.dumps({'success': True, 'protocol': PROTOCOL, 'result': result}))
    except (Blocked, Interrupted, ValueError, KeyError, OSError, ET.ParseError) as error:
        print(json.dumps({'success': False, 'protocol': PROTOCOL, 'error': str(error)}))
        return 2
    return 0


if __name__ == '__main__':
    if sys.argv[1:] == ['--fingerprint']:
        print(payload_sha256())
    else:
        sys.modules.setdefault('kvm', sys.modules[__name__])
        sys.exit(main())

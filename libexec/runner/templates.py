"""KVM golden-image preparation. Every temporary domain is stopped in finally.

prepare leaves a stopped candidate. verify boots that candidate, repeats the UI
proof, shuts it down, and only then replaces the active template. Old templates
are retained. Installation media and baked helper contents are fingerprinted.
"""
import base64
import json
import os
from pathlib import Path
import re
import shlex
import shutil
import tarfile
import time
import uuid

from kvm import Blocked, check, command, sha256, SUBNET

SOURCE = Path(__file__).resolve().parents[2]
FIRMWARE = Path('/usr/share/edk2/x64/OVMF_CODE.4m.fd')
WINDOWS_FIRMWARE = Path('/usr/share/edk2/x64/OVMF_CODE.secboot.4m.fd')
VARS = Path('/usr/share/edk2/x64/OVMF_VARS.4m.fd')


def firmware_for(platform):
    check(platform in ('linux', 'windows'), 'unsupported firmware platform')
    return WINDOWS_FIRMWARE if platform == 'windows' else FIRMWARE


def baked_hash(platform):
    import hashlib
    h = hashlib.sha256()
    files = list((SOURCE / 'libexec/guest' / platform).glob('*'))
    if platform == 'windows':
        files = [SOURCE / 'libexec/guest/windows/provision-template.ps1']
        files += list((SOURCE / 'libexec/template/kvm').glob('*windows*'))
        files += [SOURCE / 'libexec/template/kvm/autounattend.xml']
    else:
        files += [SOURCE / 'libexec/template/kvm/linux-probe.py']
    # Pin only inputs for this guest; unrelated host edits do not stale images.
    pins = json.loads((SOURCE / 'config/kvm-inputs.json').read_text())
    selected = {k: pins[k] for k in (('ubuntu',) if platform == 'linux' else ('windows', 'winapp'))}
    h.update(json.dumps(selected, sort_keys=True).encode())
    for path in sorted(files):
        if path.is_file():
            h.update(path.name.encode() + b'\0' + bytes.fromhex(sha256(path)))
    return h.hexdigest()


def download(runner, name):
    pin = json.loads((SOURCE / 'config/kvm-inputs.json').read_text())[name]
    check(re.fullmatch('[0-9a-f]{64}', pin['sha256']), f'{name} media checksum is not pinned')
    directory = runner.safe(runner.root / 'downloads')
    directory.mkdir(mode=0o755, exist_ok=True)
    destination = runner.safe(directory / pin['filename'])
    if destination.exists():
        check(sha256(destination) == pin['sha256'], f'{name} cached input checksum mismatch')
        return destination
    temporary = destination.with_name(destination.name + '.partial-' + uuid.uuid4().hex)
    try:
        runner.execute(['curl', '--fail', '--location', '--retry', '3', '--silent', '--show-error',
                        '--output', str(temporary), pin['url']], timeout=3600)
        check(sha256(temporary) == pin['sha256'], f'{name} downloaded input checksum mismatch')
        os.chmod(temporary, 0o644)
        os.rename(temporary, destination)
    finally:
        temporary.unlink(missing_ok=True)
    return destination


def runner_key(runner):
    directory = runner.safe(runner.root / 'keys')
    directory.mkdir(mode=0o700, exist_ok=True)
    key = runner.safe(directory / 'id_ed25519')
    if not key.exists():
        check(not key.with_suffix('.pub').exists(), 'orphan runner public key')
        runner.execute(['ssh-keygen', '-q', '-t', 'ed25519', '-N', '', '-C', 'exuvia-kvm-guest', '-f', str(key)])
    check(key.with_suffix('.pub').is_file(), 'runner public key is missing')
    return key


def ssh(runner, s, *args, timeout=60):
    argv = ['ssh', '-T', '-i', str(runner_key(runner)), '-o', 'IdentitiesOnly=yes',
            '-o', 'BatchMode=yes', '-o', 'ConnectTimeout=5', '-o', 'StrictHostKeyChecking=accept-new',
            '-o', 'UserKnownHostsFile=' + str(Path(s['vm_dir']) / 'known_hosts'), 'admin@' + s['ip']]
    if s['platform'] == 'windows':
        check(len(args) == 1, 'Windows template command must be one PowerShell source')
        encoded = base64.b64encode(args[0].encode('utf-16le')).decode()
        argv += ['powershell.exe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand ' + encoded]
    else:
        argv += [shlex.join(args)]
    return runner.execute(argv, timeout=timeout)


def discover_ip(runner, s):
    import ipaddress
    candidates = []
    for row in runner.virsh('net-dhcp-leases', 'exuvia', '--mac', s['mac']).splitlines():
        fields = row.split()
        if len(fields) >= 5 and fields[2].lower() == s['mac']:
            if s['platform'] == 'linux' and (len(fields) < 7 or fields[6].lower() != '01:' + s['mac']):
                continue
            expiry = time.mktime(time.strptime(' '.join(fields[:2]), '%Y-%m-%d %H:%M:%S'))
            ip = ipaddress.ip_interface(fields[4]).ip
            if expiry > time.time() and ip in SUBNET:
                candidates.append(str(ip))
    check(len(candidates) <= 1, 'ambiguous template DHCP leases')
    return candidates[0] if candidates else None


def wait_ready(runner, s, provisioning=False):
    deadline = time.monotonic() + (2400 if provisioning else 300)
    last = 'no guest DHCP lease'
    while time.monotonic() < deadline:
        try:
            ip = discover_ip(runner, s)
            if ip:
                s['ip'] = ip
                if s['platform'] == 'linux':
                    value = ssh(runner, s, 'cat', '/var/lib/exuvia-provisioned.json')
                else:
                    value = ssh(runner, s, "Get-Content -Raw C:\\ProgramData\\exuvia\\provisioned.json")
                check(json.loads(value)['success'] is True, 'guest provisioning not complete')
                return
        except (Blocked, ValueError, KeyError) as error:
            last = str(error)
        time.sleep(5)
    raise Blocked('template readiness timed out: ' + last)


def stop(runner, s):
    if s['uuid'] not in runner.inventory():
        check(s['vm_name'] not in runner.domain_names(), 'template name belongs to another domain')
        runner.qemu_absent(s)
        return
    runner.assert_domain(s)
    if runner.virsh('domstate', s['uuid']) != 'shut off':
        runner.virsh('destroy', s['uuid'])
    check(runner.virsh('domstate', s['uuid']) == 'shut off', 'template did not stop')
    runner.qemu_absent(s)
    args = ['undefine', s['uuid'], '--keep-nvram']
    if s['platform'] == 'windows':
        args.append('--tpm')
    runner.virsh(*args)
    check(s['uuid'] not in runner.inventory(), 'template definition remains')


def clean_shutdown(runner, s):
    if s['platform'] == 'linux':
        ssh(runner, s, 'sudo', '/usr/bin/systemctl', 'poweroff')
    else:
        ssh(runner, s, 'Stop-Computer -Force')
    deadline = time.monotonic() + 120
    while time.monotonic() < deadline:
        if runner.virsh('domstate', s['uuid']) == 'shut off':
            return
        time.sleep(2)
    raise Blocked('template clean shutdown timed out')


def finish_maintenance(runner, s, platform):
    # A failed UI proof can follow successful provisioning by milliseconds.
    # Give the guest a chance to flush its files before retaining the candidate.
    try:
        if s and s.get('provisioning_ready') and s['uuid'] in runner.inventory():
            runner.assert_domain(s)
            if runner.virsh('domstate', s['uuid']) != 'shut off':
                try:
                    clean_shutdown(runner, s)
                except Blocked:
                    pass  # Unreachable guests still need bounded forced cleanup.
    finally:
        if s:
            stop(runner, s)
        runner.execute(['systemctl', '--user', 'stop', 'exuvia-awake.service'])
        runner.release('template:' + platform)


def finish_windows_install_boot(runner, s, tools_iso):
    # The no-prompt install DVD must disappear at the first installer reboot.
    # Libvirt's on_reboot=destroy stops that boot before the DVD can run again.
    deadline = time.monotonic() + 1800
    while time.monotonic() < deadline:
        runner.assert_domain(s)
        if runner.virsh('domstate', s['uuid']) == 'shut off':
            runner.qemu_absent(s)
            stage = Path(s['vm_dir'])
            xml = runner.xml(s, stage / 'disk.qcow2', stage / 'nvram.fd',
                             firmware_for('windows'), media=[tools_iso])
            (stage / 'domain.xml').write_text(xml)
            runner.virsh('define', str(stage / 'domain.xml'))
            runner.assert_domain(s)
            s['installer_ejected'] = True
            runner.write(stage / 'state.json', s)
            runner.virsh('start', s['uuid'])
            return
        time.sleep(3)
    raise Blocked('Windows installer did not reach its first reboot')


def linux_seed(runner, directory, public_key):
    key = runner_key(runner)
    source = SOURCE / 'libexec/guest/linux'
    files = []
    for name in ('provision-template.sh', 'exuvia-linux-ui.py', 'install-artifact.sh', 'type-secret.sh'):
        files.append({'path': '/root/exuvia/' + name, 'permissions': '0755', 'encoding': 'b64',
                      'content': base64.b64encode((source / name).read_bytes()).decode()})
    files.extend([
        {'path': '/root/exuvia/controller.pub', 'permissions': '0600', 'content': public_key + '\n'},
        {'path': '/root/exuvia/runner.pub', 'permissions': '0600', 'content': key.with_suffix('.pub').read_text()},
        {'path': '/usr/local/libexec/exuvia/template-probe.py', 'permissions': '0755',
         'content': (SOURCE / 'libexec/template/kvm/linux-probe.py').read_text()},
        {'path': '/etc/sudoers.d/exuvia-template', 'permissions': '0440',
         'content': 'admin ALL=(root) NOPASSWD: /usr/bin/systemctl poweroff\n'}])
    config = {'hostname': 'exuvia-linux', 'ssh_pwauth': False,
              'users': [{'name': 'admin', 'primary_group': 'admin', 'shell': '/bin/bash', 'groups': ['adm', 'sudo'],
                         'lock_passwd': True, 'sudo': 'ALL=(ALL) NOPASSWD:ALL',
                         'ssh_authorized_keys': [public_key, key.with_suffix('.pub').read_text().strip()]}],
              'write_files': files,
              'runcmd': [['bash', '-euc', '''
bash /root/exuvia/provision-template.sh /root/exuvia/controller.pub /root/exuvia/exuvia-linux-ui.py /root/exuvia/install-artifact.sh /root/exuvia/type-secret.sh
cat /root/exuvia/runner.pub >> /home/admin/.ssh/authorized_keys
sed -i '/^admin /d' /etc/sudoers.d/90-cloud-init-users
systemctl set-default graphical.target
printf '%s' '{"success":true,"architecture":"x86_64"}' > /var/lib/exuvia-provisioned.json
''']],
              'power_state': {'mode': 'reboot', 'timeout': 30, 'condition': True}}
    seed = directory / 'seed'
    seed.mkdir()
    (seed / 'user-data').write_text('#cloud-config\n' + json.dumps(config))
    (seed / 'meta-data').write_text('instance-id: exuvia-' + uuid.uuid4().hex + '\n')
    (seed / 'network-config').write_text(json.dumps({'version': 2, 'ethernets': {'exuvia': {
        'match': {'name': 'en*'}, 'dhcp4': True, 'dhcp6': False, 'dhcp-identifier': 'mac'}}}))
    output = directory / 'seed.iso'
    runner.execute(['xorriso', '-as', 'mkisofs', '-quiet', '-V', 'cidata', '-J', '-r', '-o', str(output), str(seed)])
    os.chmod(output, 0o644)
    return [output]


def windows_media(runner, directory, public_key):
    source = download(runner, 'windows')
    boot_iso = runner.root / 'downloads/windows-noprompt.iso'
    boot_proof = boot_iso.with_suffix('.json')
    source_hash = sha256(source)
    if boot_iso.exists():
        proof = runner.read(boot_proof)
        check(proof['source_sha256'] == source_hash and proof['sha256'] == sha256(boot_iso), 'modified boot ISO checksum mismatch')
    else:
        tree = directory / 'install-media'
        tree.mkdir()
        # Microsoft's ISO contains the installation tree only in UDF; its
        # ISO9660 view is a README stub. Extract with pinned portable 7-Zip.
        archive = download(runner, 'sevenzip')
        extractor = directory / '7zz'
        with tarfile.open(archive) as bundle:
            member = bundle.getmember('7zz')
            check(member.isfile() and member.size < 20 * 1024 * 1024, 'invalid pinned ISO extractor')
            with open(extractor, 'xb') as output:
                output.write(bundle.extractfile(member).read())
        os.chmod(extractor, 0o700)
        runner.execute([str(extractor), 'x', '-y', '-tUdf', '-o' + str(tree), str(source)], timeout=600)
        check((tree / 'efi/microsoft/boot/efisys_noprompt.bin').is_file(), 'Windows ISO has no unattended EFI boot image')
        runner.execute(['xorriso', '-as', 'mkisofs', '-iso-level', '3', '-J', '-joliet-long',
                        '-V', 'EXUVIA_WIN_X64', '-e', 'efi/microsoft/boot/efisys_noprompt.bin',
                        '-no-emul-boot', '-o', str(boot_iso), str(tree)], timeout=600)
        os.chmod(boot_iso, 0o644)
        runner.write(boot_proof, {'source_sha256': source_hash, 'sha256': sha256(boot_iso)})
        for path in tree.rglob('*'):
            check(not path.is_symlink(), 'unexpected symlink in Windows installation media')
            if path.is_dir():
                os.chmod(path, 0o700)
        os.chmod(tree, 0o700)
        shutil.rmtree(tree)
    # Libvirt may retain ownership of previously attached media. Its verified,
    # world-readable cache can be reused without attempting another chmod.
    bundle = directory / 'bundle'
    bundle.mkdir()
    (bundle / 'controller.pub').write_text(public_key + '\n')
    (bundle / 'runner.pub').write_text(runner_key(runner).with_suffix('.pub').read_text())
    shutil.copyfile(download(runner, 'winapp'), bundle / 'winappcli-x64.zip')
    for name in ('bridge-client.ps1', 'interactive-runner.ps1', 'install-artifact.ps1'):
        shutil.copyfile(SOURCE / 'libexec/guest/windows' / name, bundle / name)
    shutil.copyfile(SOURCE / 'libexec/guest/windows/provision-template.ps1', bundle / 'guest-provision-template.ps1')
    for src, dst in (('prepare-windows.ps1', 'prepare-guest.ps1'), ('verify-windows.ps1', 'verify-template.ps1'),
                     ('init-windows.ps1', 'init-windows.ps1'), ('autounattend.xml', 'autounattend.xml')):
        shutil.copyfile(SOURCE / 'libexec/template/kvm' / src, bundle / dst)
    iso = directory / 'tools.iso'
    runner.execute(['xorriso', '-as', 'mkisofs', '-quiet', '-J', '-r', '-V', 'EXUVIATOOLS', '-o', str(iso), str(bundle)])
    os.chmod(iso, 0o644)
    return [boot_iso, iso]


def linux_proof(runner, s):
    uid = ssh(runner, s, 'id', '-u', 'admin')
    check(uid.isdigit(), 'invalid guest user ID')
    env = ['env', 'DISPLAY=:0', 'XAUTHORITY=/home/admin/.Xauthority', 'XDG_SESSION_TYPE=x11',
           'XDG_RUNTIME_DIR=/run/user/' + uid, 'DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/' + uid + '/bus']
    deadline = time.monotonic() + 240
    last = ''
    while time.monotonic() < deadline:
        try:
            health = json.loads(ssh(runner, s, *env, '/usr/local/bin/exuvia-linux-ui', 'health', '--json'))
            data = health['data']
            check(data.get('profile_writable') is True, 'Linux admin profile write probe failed')
            check(health['success'] and all(data[x] for x in ('atspi', 'capture', 'input'))
                  and data['resolution'] == '1440x900', 'Linux UI health failed')
            break
        except (Blocked, KeyError, ValueError) as error:
            last = str(error)
            time.sleep(3)
    else:
        raise Blocked('Linux GUI did not become ready: ' + last)
    ssh(runner, s, *env, 'sh', '-c', 'nohup /usr/bin/python3 /usr/local/libexec/exuvia/template-probe.py >/tmp/exuvia-probe.log 2>&1 </dev/null &')
    time.sleep(3)
    ui = [*env, '/usr/local/bin/exuvia-linux-ui']
    selector = ['--app', 'template-probe.py', '--window-title', 'Exuvia Template Probe']
    snapshot = json.loads(ssh(runner, s, *ui, 'see', *selector, '--json', '--path', '/tmp/exuvia-template.png'))
    entries = [x for x in snapshot['data']['ui_elements'] if x.get('label') == 'Template input' or x.get('name') == 'Template input']
    check(len(entries) == 1, 'template input is ambiguous')
    ssh(runner, s, *ui, 'click', *selector, '--element-id', entries[0]['id'], '--json')
    marker = 'exuvia x64 template verified'
    ssh(runner, s, *ui, 'type', marker, *selector, '--json')
    snapshot = json.loads(ssh(runner, s, *ui, 'see', *selector, '--json', '--path', '/tmp/exuvia-template.png'))
    # Functional snapshots intentionally omit editable values for secret safety.
    # Read only this fixed, non-secret template fixture's exact text interface.
    readback = ssh(runner, s, *env, 'python3', '-c', '''
import gi
gi.require_version('Atspi', '2.0')
from gi.repository import Atspi
root = Atspi.get_desktop(0)
apps = [root.get_child_at_index(i) for i in range(root.get_child_count())]
apps = [app for app in apps if app.get_name() == 'template-probe.py']
assert len(apps) == 1
def walk(node):
    yield node
    for i in range(node.get_child_count()):
        yield from walk(node.get_child_at_index(i))
entries = [node for node in walk(apps[0]) if node.get_name() == 'Template input']
assert len(entries) == 1
print(Atspi.Text.get_text(entries[0], 0, -1))
''')
    runner.write(Path(s['vm_dir']) / 'input-proof.json', {'snapshot': snapshot, 'observed': readback})
    check(readback == marker, 'template input marker was not observed')
    pixels = ssh(runner, s, 'identify', '-format', '%wx%h %k %[fx:standard_deviation]', '/tmp/exuvia-template.png').split()
    check(len(pixels) == 3 and int(pixels[1]) > 16
          and float(pixels[2]) > 0.005, 'template window capture is blank')
    ssh(runner, s, 'pkill', '-f', '^/usr/bin/python3 /usr/local/libexec/exuvia/template-probe.py$')
    return {'success': True, 'architecture': ssh(runner, s, 'uname', '-m'), 'health': health,
            'uiProof': {'input': True, 'markerObserved': True, 'capture': pixels}, 'snapshot': snapshot}


def prove(runner, s):
    if s['platform'] == 'linux':
        proof = linux_proof(runner, s)
        guest_png = '/tmp/exuvia-template.png'
    else:
        proof = json.loads(ssh(runner, s, "& C:\\ProgramData\\exuvia\\verify-template.ps1", timeout=240))
        check(proof['success'] and proof['architecture'] == 'AMD64' and proof['uiProof']['markerObserved'], 'Windows UI proof failed')
        license = proof['license']
        check(license['status'] == 1 or (license['status'] in (2, 3, 6) and license['graceMinutesRemaining'] > 0),
              'Windows evaluation is not activated or has expired')
        guest_png = 'C:/Windows/Temp/exuvia-template-notepad.png'
    destination = Path(s['vm_dir']) / 'verification.png'
    runner.execute(['scp', '-O', '-i', str(runner_key(runner)), '-o', 'IdentitiesOnly=yes',
                    '-o', 'BatchMode=yes', '-o', 'StrictHostKeyChecking=yes',
                    '-o', 'UserKnownHostsFile=' + str(Path(s['vm_dir']) / 'known_hosts'),
                    'admin@' + s['ip'] + ':' + guest_png, str(destination)], timeout=60)
    proof['screenshot'] = {'file': 'verification.png', 'sha256': sha256(destination)}
    return proof


def prepare(runner, request):
    platform = request.get('platform')
    check(platform in ('linux', 'windows'), 'unsupported template platform')
    public_key = request.get('public_key', '')
    check(re.fullmatch(r'ssh-ed25519 [A-Za-z0-9+/=]+(?: [^\r\n]*)?', public_key), 'invalid controller public key')
    final = runner.safe(runner.root / 'templates' / (platform + '-x64-v1'))
    stage = runner.safe(final.with_name(final.name + '.staging'))
    if stage.exists():
        check(request.get('replace') is True, 'template staging exists; --replace retains it before rebuilding')
        old = runner.read(stage / 'state.json')
        check(old['vm_dir'] == str(stage) and old['platform'] == platform, 'failed candidate identity mismatch')
        check(old['uuid'] not in runner.inventory() and old['vm_name'] not in runner.domain_names(), 'failed candidate still has a domain')
        runner.qemu_absent(old)
        check(not (runner.root / 'active.json').exists(), 'an active operation blocks candidate replacement')
        stage.rename(runner.root / 'retired' / (stage.name + '-' + uuid.uuid4().hex))
    check(not final.exists() or request.get('replace') is True, 'template exists; --replace is required')
    runner.doctor({'platform': None})
    # Resolve and verify input bytes before reserving the laptop for a build.
    image = download(runner, 'ubuntu' if platform == 'linux' else 'windows')
    runner.claim('template:' + platform)
    s = None
    try:
        stage.mkdir(mode=0o711)
        os.chmod(stage, 0o711)
        s = {'run_id': 'template-' + platform, 'owner': str(uuid.uuid4()), 'uuid': str(uuid.uuid4()),
             'vm_name': 'exuvia-template-' + platform + '-x64-v1-staging', 'vm_dir': str(stage),
             'platform': platform, 'memory_mib': 4096 if platform == 'windows' else 3072,
             'mac': '52:54:00:' + ':'.join(f'{x:02x}' for x in os.urandom(3)),
             'baked_sha256': baked_hash(platform),
             'controller_public_key_sha256': __import__('hashlib').sha256(public_key.encode()).hexdigest()}
        check(s['vm_name'] not in runner.domain_names(), 'template domain already exists')
        runner.write(stage / 'state.json', s)
        disk = stage / 'disk.qcow2'
        if platform == 'linux':
            runner.execute(['qemu-img', 'convert', '-f', 'qcow2', '-O', 'qcow2', str(image), str(disk)], timeout=300)
            runner.execute(['qemu-img', 'resize', str(disk), '40G'])
            media = linux_seed(runner, stage, public_key)
        else:
            runner.execute(['qemu-img', 'create', '-f', 'qcow2', str(disk), '64G'])
            media = windows_media(runner, stage, public_key)
        shutil.copyfile(VARS, stage / 'nvram.fd')
        (stage / 'serial.log').touch(mode=0o644)
        os.chmod(stage / 'serial.log', 0o644)
        xml = runner.xml(s, disk, stage / 'nvram.fd', firmware_for(platform), media=media,
                         stop_on_reboot=platform == 'windows')
        (stage / 'domain.xml').write_text(xml)
        runner.virsh('define', str(stage / 'domain.xml'))
        runner.assert_domain(s)
        runner.execute(['systemctl', '--user', 'start', 'exuvia-awake.service'])
        runner.virsh('start', s['uuid'])
        if platform == 'windows':
            finish_windows_install_boot(runner, s, media[1])
        wait_ready(runner, s, provisioning=True)
        # Linux cloud-init reboots after provisioning; wait for that reboot.
        if platform == 'linux':
            time.sleep(35)
            wait_ready(runner, s)
        s['provisioning_ready'] = True
        runner.write(stage / 'state.json', s)
        proof = prove(runner, s)
        clean_shutdown(runner, s)
        runner.write(stage / 'prepare-proof.json', proof)
        runner.write(stage / 'state.json', s)
        return {'prepared': str(stage), 'platform': platform, 'architecture': 'x86_64'}
    finally:
        finish_maintenance(runner, s, platform)


def verify(runner, request):
    platform = request.get('platform')
    check(platform in ('linux', 'windows'), 'unsupported template platform')
    final = runner.safe(runner.root / 'templates' / (platform + '-x64-v1'))
    stage = runner.safe(final.with_name(final.name + '.staging'))
    check(stage.is_dir(), 'no prepared KVM candidate')
    check(not final.exists() or request.get('replace') is True, 'template exists; --replace is required')
    s = runner.read(stage / 'state.json')
    check(s.get('baked_sha256') == baked_hash(platform), 'candidate provisioning inputs are stale')
    check(s['vm_dir'] == str(stage) and s['platform'] == platform, 'candidate identity mismatch')
    runner.claim('template:' + platform)
    try:
        check(s['vm_name'] not in runner.domain_names(), 'template domain already exists')
        firmware = firmware_for(platform)
        (stage / 'domain.xml').write_text(runner.xml(s, stage / 'disk.qcow2', stage / 'nvram.fd', firmware))
        runner.virsh('define', str(stage / 'domain.xml'))
        runner.execute(['systemctl', '--user', 'start', 'exuvia-awake.service'])
        runner.virsh('start', s['uuid'])
        wait_ready(runner, s)
        proof = prove(runner, s)
        clean_shutdown(runner, s)
        stop(runner, s)
        manifest = {'platform': platform, 'architecture': 'x86_64', 'verified': True,
                    'verified_at': time.time(), 'baked_sha256': baked_hash(platform),
                    'controller_public_key_sha256': s['controller_public_key_sha256'],
                    'firmware': str(firmware), 'firmware_sha256': sha256(firmware),
                    'files': {name: sha256(stage / name) for name in ('disk.qcow2', 'nvram.fd')}, 'proof': proof}
        runner.write(stage / 'manifest.json', manifest)
        # Libvirt runs as a separate account and must be able to read the base.
        for name in ('disk.qcow2', 'nvram.fd'):
            os.chmod(stage / name, 0o444)
        retired = None
        if final.exists():
            retired = runner.root / 'retired' / (final.name + '-' + uuid.uuid4().hex)
            final.rename(retired)
        try:
            stage.rename(final)
        except Exception:
            if retired:
                retired.rename(final)
            raise
        return {'verified': str(final), 'manifest': manifest, 'retired': str(retired) if retired else None}
    finally:
        # After activation its stopped domain is already absent; do not touch
        # the renamed assets when proving that absence again.
        finish_maintenance(runner, s, platform)

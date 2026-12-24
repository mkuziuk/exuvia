#!/usr/bin/env python3
"""VM-free tests of remote ownership and cleanup failure behavior."""
import json
import base64
from pathlib import Path
import sys
import tempfile
import unittest
import uuid
import xml.etree.ElementTree as ET
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'libexec/runner'))
import kvm
import templates


class FakeLibvirt:
    def __init__(self):
        self.domains = {}
        self.calls = []
        self.fail = None
        self.leases = ''

    def __call__(self, argv, timeout=60):
        self.calls.append(argv)
        if argv[0] == 'qemu-img':
            Path(argv[-1]).write_bytes(b'owned overlay')
            return ''
        if argv[0] == 'systemctl':
            return 'active'
        assert argv[:3] == ['virsh', '--connect', 'qemu:///system']
        args = argv[3:]
        action = args[0]
        if action == self.fail:
            raise kvm.Blocked('injected ' + action + ' failure')
        if action == 'list':
            if args[-1] == '--uuid':
                return '\n'.join(self.domains)
            return '\n'.join(ET.fromstring(d['xml']).findtext('name') for d in self.domains.values())
        if action == 'define':
            xml = Path(args[1]).read_text()
            identity = ET.fromstring(xml).findtext('uuid')
            self.domains[identity] = {'xml': xml, 'state': 'shut off'}
            return identity
        if action == 'dumpxml':
            return self.domains[args[1]]['xml']
        if action == 'start':
            self.domains[args[1]]['state'] = 'running'
        elif action == 'domstate':
            return self.domains[args[1]]['state']
        elif action == 'destroy':
            self.domains[args[1]]['state'] = 'shut off'
        elif action == 'undefine':
            del self.domains[args[1]]
        elif action == 'net-dhcp-leases':
            return self.leases
        else:
            raise AssertionError(args)
        return ''


def fake_worker(root, hypervisor, now):
    """Keep the worker's real locking and on-disk state across mock SSH calls."""
    runner = kvm.Runner(root / 'state', hypervisor, now)
    runner.qemu_absent = lambda state: None
    template = root / 'template'
    if not template.exists():
        template.mkdir()
        (template / 'disk.qcow2').write_bytes(b'immutable base')
        (template / 'nvram.fd').write_bytes(b'firmware variables')
        (template / 'manifest.json').write_text('{}')
    runner.template = lambda platform: (template, {'firmware': '/pinned/firmware.fd'})
    return runner


class RunnerTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name).resolve()
        self.clock = 1000
        self.hypervisor = FakeLibvirt()
        self.runner = fake_worker(self.root, self.hypervisor, lambda: self.clock)
        self.template = self.root / 'template'
        self.request = {'run_id': 'run-A_1', 'owner': str(uuid.uuid4()), 'platform': 'linux',
                        'template_sha256': kvm.sha256(self.template / 'manifest.json')}

    def start(self, **changes):
        return self.runner.up({**self.request, **changes})

    def test_complete_lifecycle_preserves_base(self):
        s = self.start()
        self.assertEqual(s['status'], 'starting')
        self.assertEqual(s['memory_mib'], 3072)
        result = self.runner.down(self.request)
        self.assertEqual(result['status'], 'deleted')
        self.assertFalse(self.hypervisor.domains)
        self.assertFalse(Path(s['vm_dir']).exists())
        self.assertFalse((self.runner.root / 'active.json').exists())
        self.assertEqual((self.template / 'disk.qcow2').read_bytes(), b'immutable base')
        self.assertEqual(self.runner.down(self.request)['status'], 'deleted')

    def test_duplicate_run_never_changes_existing_assets(self):
        s = self.start()
        disk = Path(s['vm_dir']) / 'disk.qcow2'
        disk.write_bytes(b'existing run data')
        with self.assertRaises(kvm.Blocked):
            self.start()
        self.assertEqual(disk.read_bytes(), b'existing run data')
        self.assertEqual(len(self.hypervisor.domains), 1)

    def test_cancellation_escapes_template_readiness_retry(self):
        state = {'platform': 'windows'}
        with patch.object(templates, 'discover_ip', return_value='192.168.153.10'), \
                patch.object(templates, 'ssh', side_effect=kvm.Interrupted('cancelled')) as ssh, \
                patch.object(templates.time, 'sleep') as sleep:
            with self.assertRaises(kvm.Interrupted):
                templates.wait_ready(self.runner, state, provisioning=True)
        self.assertEqual(ssh.call_count, 1)
        sleep.assert_not_called()

    def test_windows_template_ssh_allows_trusted_scripts_per_process(self):
        state = {'platform': 'windows', 'vm_dir': str(self.root), 'ip': '192.168.153.10'}
        source = r'& C:\ProgramData\maclab\verify-template.ps1'
        with patch.object(templates, 'runner_key', return_value=self.root / 'key'), \
                patch.object(self.runner, 'execute', return_value='proof') as execute:
            self.assertEqual(templates.ssh(self.runner, state, source), 'proof')
        command = execute.call_args.args[0][-1]
        self.assertIn('-ExecutionPolicy Bypass -EncodedCommand ', command)
        self.assertEqual(base64.b64decode(command.split()[-1]).decode('utf-16le'), source)

    def test_prepared_candidate_failure_requests_clean_shutdown(self):
        state = self.start(platform='windows')
        state['provisioning_ready'] = True
        self.runner.release('run:' + state['run_id'])
        self.runner.claim('template:windows')
        def shutdown(runner, state):
            self.hypervisor.domains[state['uuid']]['state'] = 'shut off'
        with patch.object(templates, 'clean_shutdown', side_effect=shutdown) as clean:
            templates.finish_maintenance(self.runner, state, 'windows')
        clean.assert_called_once()
        self.assertFalse(any('destroy' in call for call in self.hypervisor.calls))
        self.assertFalse(self.hypervisor.domains)
        self.assertFalse((self.runner.root / 'active.json').exists())

    def test_failed_clean_shutdown_still_stops_and_releases_candidate(self):
        state = self.start(platform='windows')
        state['provisioning_ready'] = True
        self.runner.release('run:' + state['run_id'])
        self.runner.claim('template:windows')
        with patch.object(templates, 'clean_shutdown', side_effect=kvm.Blocked('unreachable')):
            templates.finish_maintenance(self.runner, state, 'windows')
        self.assertTrue(any('destroy' in call for call in self.hypervisor.calls))
        self.assertFalse(self.hypervisor.domains)
        self.assertFalse((self.runner.root / 'active.json').exists())

    def test_interrupted_shutdown_still_stops_and_releases_candidate(self):
        state = self.start(platform='windows')
        state['provisioning_ready'] = True
        self.runner.release('run:' + state['run_id'])
        self.runner.claim('template:windows')
        with patch.object(templates, 'clean_shutdown', side_effect=kvm.Interrupted('cancelled')):
            with self.assertRaises(kvm.Interrupted):
                templates.finish_maintenance(self.runner, state, 'windows')
        self.assertFalse(self.hypervisor.domains)
        self.assertFalse((self.runner.root / 'active.json').exists())

    def test_guest_disks_use_buffered_io_with_flushes(self):
        for platform in ('linux', 'windows'):
            with self.subTest(platform=platform):
                state = self.start(platform=platform, run_id='buffered-' + platform)
                xml = ET.fromstring(self.hypervisor.domains[state['uuid']]['xml'])
                driver = xml.find("devices/disk[@device='disk']/driver")
                self.assertEqual(driver.get('cache'), 'writeback')
                self.assertEqual(driver.get('io'), 'threads')
                self.runner.down({'owner': state['owner'], 'run_id': state['run_id']})

    def test_windows_first_reboot_removes_only_installation_media(self):
        s = self.start(platform='windows')
        tools_iso = self.root / 'tools.iso'
        tools_iso.write_bytes(b'provisioning tools')
        first_boot = ET.fromstring(self.runner.xml(
            s, Path(s['vm_dir']) / 'disk.qcow2', Path(s['vm_dir']) / 'nvram.fd',
            '/firmware', media=[self.root / 'install.iso', tools_iso], stop_on_reboot=True))
        self.assertEqual(first_boot.findtext('on_reboot'), 'destroy')
        self.hypervisor.domains[s['uuid']]['state'] = 'shut off'
        templates.finish_windows_install_boot(self.runner, s, tools_iso)
        actual = ET.fromstring(self.hypervisor.domains[s['uuid']]['xml'])
        self.assertEqual(actual.findtext('on_reboot'), 'restart')
        self.assertEqual([d.find('source').get('file') for d in actual.findall("devices/disk[@device='cdrom']")],
                         [str(tools_iso)])
        self.assertEqual(self.hypervisor.domains[s['uuid']]['state'], 'running')
        self.assertTrue(json.loads((Path(s['vm_dir']) / 'state.json').read_text())['installer_ejected'])

    def test_windows_first_reboot_requires_qemu_absence(self):
        s = self.start(platform='windows')
        self.hypervisor.domains[s['uuid']]['state'] = 'shut off'
        old_xml = self.hypervisor.domains[s['uuid']]['xml']
        with patch.object(self.runner, 'qemu_absent', side_effect=kvm.Blocked('still running')):
            with self.assertRaises(kvm.Blocked):
                templates.finish_windows_install_boot(self.runner, s, self.root / 'tools.iso')
        self.assertEqual(self.hypervisor.domains[s['uuid']]['xml'], old_xml)
        self.assertEqual(self.hypervisor.domains[s['uuid']]['state'], 'shut off')

    def test_interruption_at_either_directory_publication_is_recoverable(self):
        publish = kvm.publish_directory
        for area in ('runs', 'vms'):
            request = {**self.request, 'run_id': 'stop-after-' + area}
            target = self.runner.root / area / request['run_id']

            def interrupted(source, destination):
                publish(source, destination)
                if destination == target:
                    raise SystemExit

            with self.subTest(area=area), patch.object(kvm, 'publish_directory', interrupted):
                with self.assertRaises(SystemExit):
                    self.runner.up(request)
                self.assertTrue(target.is_dir())
                self.assertFalse((self.runner.root / 'active.json').exists())
                worker = fake_worker(self.root, self.hypervisor, lambda: self.clock)
                with self.assertRaisesRegex(kvm.Blocked, 'ownership mismatch'):
                    worker.down({**request, 'owner': str(uuid.uuid4())})
                self.assertEqual(worker.down(request)['status'], 'deleted')
                self.assertFalse((self.runner.root / 'vms' / request['run_id']).exists())
        self.assertFalse(any(call[0] == 'qemu-img' for call in self.hypervisor.calls))

    def test_directory_publication_preserves_a_racing_empty_destination(self):
        destination = self.runner.root / 'vms' / self.request['run_id']
        with self.assertRaises(FileExistsError):
            with self.runner.reservation(destination) as prepared:
                (prepared / 'staged').touch()
                destination.mkdir()
                identity = self.runner.directory_id(destination)
        self.assertEqual(self.runner.directory_id(destination), identity)
        self.assertEqual(list(destination.iterdir()), [])

    def interrupt_claim(self):
        claim = self.runner.claim

        def stop_after_claim(owner):
            claim(owner)
            raise SystemExit

        with patch.object(self.runner, 'claim', side_effect=stop_after_claim):
            with self.assertRaises(SystemExit):
                self.start(lease_seconds=60)
        self.assertFalse(any(call[0] == 'qemu-img' for call in self.hypervisor.calls))
        return fake_worker(self.root, self.hypervisor, lambda: self.clock)

    def test_interrupted_claim_preserves_owner_and_expires_after_restart(self):
        worker = self.interrupt_claim()
        with self.assertRaisesRegex(kvm.Blocked, 'ownership mismatch'):
            worker.down({**self.request, 'owner': str(uuid.uuid4())})
        with self.assertRaisesRegex(kvm.Blocked, 'active run'):
            worker.up({**self.request, 'run_id': 'other'})
        self.assertFalse(worker.record_path('other').parent.exists())
        self.assertEqual(worker.reap(), {'reaped': []})
        self.clock += 61
        with patch.object(worker, 'qemu_absent', side_effect=kvm.Blocked('still running')):
            with self.assertRaises(kvm.Blocked):
                worker.reap()
        self.assertEqual(worker.reap(), {'reaped': [self.request['run_id']]})
        self.assertEqual(worker.down(self.request)['status'], 'deleted')
        self.assertEqual(self.start(run_id='other')['status'], 'starting')

    def test_interrupted_claim_does_not_authorize_replacement_assets(self):
        worker = self.interrupt_claim()
        disk = Path(worker.record(self.request)['vm_dir'])
        disk.rename(self.root / 'original')
        disk.mkdir()
        (disk / 'foreign').write_text('must remain')
        with self.assertRaisesRegex(kvm.Blocked, 'directory ownership'):
            worker.down(self.request)
        self.assertEqual((disk / 'foreign').read_text(), 'must remain')
        self.assertTrue((worker.root / 'active.json').exists())
        disk.rename(self.root / 'foreign')
        (self.root / 'original').rename(disk)
        self.assertEqual(worker.down(self.request)['status'], 'deleted')
        self.assertFalse((worker.root / 'active.json').exists())

    def test_reap_releases_only_the_deleted_runs_residual_slot(self):
        s = self.start()
        with patch.object(self.runner, 'release', side_effect=SystemExit):
            with self.assertRaises(SystemExit):
                self.runner.down(self.request)
        self.assertEqual(self.runner.record(self.request)['status'], 'deleted')
        self.clock = s['expires_at'] + 1
        with patch.object(self.runner, 'qemu_absent', side_effect=kvm.Blocked('still running')):
            with self.assertRaises(kvm.Blocked):
                self.runner.reap()
        self.assertEqual(self.runner.reap(), {'reaped': [s['run_id']]})
        self.start(run_id='later', owner=str(uuid.uuid4()))
        self.assertEqual(self.runner.down(self.request)['status'], 'deleted')
        self.assertEqual(self.runner.read(self.runner.root / 'active.json')['owner'], 'run:later')

    def test_reap_rechecks_retained_guest_without_deleting_it(self):
        s = self.start(lease_seconds=60)
        with patch.object(self.runner, 'release', side_effect=SystemExit):
            with self.assertRaises(SystemExit):
                self.runner.down({**self.request, 'keep': True})
        worker = fake_worker(self.root, self.hypervisor, lambda: self.clock)
        self.assertEqual(worker.record(self.request)['status'], 'kept')
        self.assertEqual(worker.reap(), {'reaped': []})
        self.clock += 61
        domain = self.hypervisor.domains[s['uuid']]
        domain['state'] = 'running'
        with self.assertRaises(kvm.Blocked):
            worker.reap()
        self.assertEqual(domain['state'], 'running')
        domain['state'] = 'shut off'
        with patch.object(worker, 'qemu_absent', side_effect=kvm.Blocked('still running')):
            with self.assertRaises(kvm.Blocked):
                worker.reap()
        self.assertTrue((worker.root / 'active.json').exists())
        self.assertEqual(worker.reap(), {'reaped': [s['run_id']]})
        self.assertFalse((worker.root / 'active.json').exists())
        self.assertEqual(worker.record(self.request)['status'], 'kept')
        self.assertIn(s['uuid'], self.hypervisor.domains)
        self.assertEqual((Path(s['vm_dir']) / 'disk.qcow2').read_bytes(), b'owned overlay')
        self.assertEqual(worker.down(self.request)['status'], 'deleted')

    def test_missing_domain_cannot_silently_turn_keep_into_delete(self):
        s = self.start()
        del self.hypervisor.domains[s['uuid']]
        with self.assertRaisesRegex(kvm.Blocked, 'cannot retain'):
            self.runner.down({**self.request, 'keep': True})
        self.assertTrue((Path(s['vm_dir']) / 'disk.qcow2').exists())
        self.assertEqual(self.runner.down(self.request)['status'], 'deleted')

    def test_failed_release_does_not_revoke_retention(self):
        s = self.start(lease_seconds=60)
        with patch.object(self.runner, 'release', side_effect=OSError('busy')):
            with self.assertRaises(OSError):
                self.runner.down({**self.request, 'keep': True})
        self.clock += 61
        self.assertEqual(self.runner.reap(), {'reaped': [s['run_id']]})
        self.assertEqual(self.runner.record(self.request)['status'], 'kept')
        self.assertIn(s['uuid'], self.hypervisor.domains)

    def test_deleted_record_rechecks_reused_domain_name(self):
        s = self.start()
        xml = self.hypervisor.domains[s['uuid']]['xml']
        self.runner.down(self.request)
        other_uuid = str(uuid.uuid4())
        self.hypervisor.domains[other_uuid] = {
            'xml': xml.replace(s['uuid'], other_uuid), 'state': 'shut off'}
        with self.assertRaises(kvm.Blocked):
            self.runner.down(self.request)
        self.assertIn(other_uuid, self.hypervisor.domains)

    def test_linux_and_windows_share_one_host_slot(self):
        self.start()
        with self.assertRaises(kvm.Blocked):
            self.start(platform='windows', run_id='other')
        self.assertFalse((self.runner.root / 'runs/other').exists())

    def test_wrong_owner_cannot_stop_guest(self):
        s = self.start()
        with self.assertRaises(kvm.Blocked):
            self.runner.down({**self.request, 'owner': str(uuid.uuid4())})
        self.assertEqual(self.hypervisor.domains[s['uuid']]['state'], 'running')

    def test_wrong_platform_cannot_stop_guest(self):
        s = self.start()
        with self.assertRaises(kvm.Blocked):
            self.runner.down({**self.request, 'platform': 'windows'})
        self.assertEqual(self.hypervisor.domains[s['uuid']]['state'], 'running')

    def test_changed_mac_blocks_lease_and_cleanup(self):
        s = self.start()
        self.hypervisor.domains[s['uuid']]['xml'] = self.hypervisor.domains[s['uuid']]['xml'].replace(s['mac'], '52:54:00:11:22:33')
        with self.assertRaises(kvm.Blocked):
            self.runner.state(self.request)
        with self.assertRaises(kvm.Blocked):
            self.runner.down(self.request)
        self.assertTrue(Path(s['vm_dir']).exists())

    def test_expired_state_cannot_revive_guest(self):
        s = self.start(lease_seconds=60)
        self.clock += 61
        self.assertEqual(self.runner.state(self.request)['status'], 'deleted')
        self.assertFalse(self.hypervisor.domains)

    def test_invalid_lease_does_not_reserve_host(self):
        for lease in (True, '900', 59, 3601):
            with self.subTest(lease=lease), self.assertRaises(kvm.Blocked):
                self.start(lease_seconds=lease)
        self.assertFalse((self.runner.root / 'active.json').exists())

    def test_linux_uses_configured_dhcp_client_identity(self):
        s = self.start()
        self.hypervisor.leases = '\n'.join([
            f'2099-01-01 00:00:00 {s["mac"]} ipv4 192.168.153.12/24 old ff:old-duid',
            f'2099-01-01 00:00:00 {s["mac"]} ipv4 192.168.153.13/24 maclab 01:{s["mac"]}',
        ])
        self.assertEqual(self.runner.state(self.request)['ip'], '192.168.153.13')
        self.hypervisor.leases += f'\n2099-01-01 00:00:00 {s["mac"]} ipv4 192.168.153.14/24 maclab 01:{s["mac"]}'
        with self.assertRaises(kvm.Blocked):
            self.runner.state(self.request)

    def test_missing_lease_clears_previously_recorded_ip(self):
        s = self.start()
        s['ip'] = '192.168.153.20'
        self.runner.save(s)
        self.assertNotIn('ip', self.runner.state(self.request))

    def test_missing_record_still_requires_process_absence(self):
        def unproven(_):
            raise kvm.Blocked('QEMU still exists')
        self.runner.qemu_absent = unproven
        with self.assertRaises(kvm.Blocked):
            self.runner.down(self.request)

    def test_live_metadata_mismatch_blocks_deletion(self):
        s = self.start()
        xml = self.hypervisor.domains[s['uuid']]['xml']
        self.hypervisor.domains[s['uuid']]['xml'] = xml.replace(s['owner'], str(uuid.uuid4()))
        with self.assertRaises(kvm.Blocked):
            self.runner.down(self.request)
        self.assertTrue(Path(s['vm_dir']).exists())
        self.assertTrue((self.runner.root / 'active.json').exists())

    def test_inventory_failure_is_not_absence(self):
        s = self.start()
        self.hypervisor.fail = 'list'
        with self.assertRaises(kvm.Blocked):
            self.runner.down(self.request)
        self.assertTrue(Path(s['vm_dir']).exists())
        self.assertEqual(self.runner.record(self.request)['status'], 'cleanup_failed')

    def test_process_failure_preserves_disk_and_lock(self):
        s = self.start()
        def still_running(_):
            raise kvm.Blocked('QEMU remains')
        self.runner.qemu_absent = still_running
        with self.assertRaises(kvm.Blocked):
            self.runner.down(self.request)
        self.assertTrue(Path(s['vm_dir']).exists())
        self.assertTrue((self.runner.root / 'active.json').exists())

    def test_symlink_in_owned_directory_blocks_cleanup(self):
        s = self.start()
        outside = self.root / 'outside'
        outside.write_text('untouched')
        (Path(s['vm_dir']) / 'unexpected').symlink_to(outside)
        with self.assertRaises(kvm.Blocked):
            self.runner.down(self.request)
        self.assertEqual(outside.read_text(), 'untouched')
        self.assertTrue(Path(s['vm_dir']).exists())

    def test_expired_run_is_reaped_without_controller(self):
        s = self.start()
        self.clock = s['expires_at'] + 1
        self.assertEqual(self.runner.reap(), {'reaped': [s['run_id']]})
        self.assertEqual(self.runner.record(self.request)['status'], 'deleted')

    def test_heartbeat_does_not_extend_hard_deadline(self):
        s = self.start()
        s['max_expires_at'] = self.clock + 300
        self.runner.save(s)
        self.clock += 100
        self.assertEqual(self.runner.state(self.request)['expires_at'], 1300)

    def test_start_failure_is_recoverable_through_same_cleanup(self):
        self.hypervisor.fail = 'start'
        with self.assertRaises(kvm.Blocked):
            self.start()
        self.assertEqual(self.runner.record(self.request)['status'], 'cleanup_failed')
        self.hypervisor.fail = None
        self.assertEqual(self.runner.down(self.request)['status'], 'deleted')

    def test_preexisting_vm_destination_is_never_deleted(self):
        path = self.runner.root / 'vms' / self.request['run_id']
        path.mkdir()
        (path / 'user-data').write_text('owned by someone else')
        with self.assertRaises(kvm.Blocked):
            self.start()
        with self.assertRaises(kvm.Blocked):
            self.runner.down(self.request)
        self.assertEqual((path / 'user-data').read_text(), 'owned by someone else')

    def test_cancellation_reserves_the_id_across_worker_restarts(self):
        for platform in ('linux', 'windows'):
            request = {**self.request, 'platform': platform, 'run_id': 'late-' + platform, 'protocol': 1}
            start = {**request, 'action': 'up', 'payload_sha256': kvm.LOADED_PAYLOAD_SHA256}
            stop = {**request, 'action': 'down', 'keep': False}
            proof = self.runner.handle(stop)
            self.assertIs(proof['cleanup_proof']['never_created'], True)
            self.assertIs(proof['cleanup_proof']['start_fenced'], True)
            self.clock += kvm.MAX_RUN_SECONDS + 1
            restarted = fake_worker(self.root, self.hypervisor, lambda: self.clock)
            self.assertEqual(restarted.handle(stop), proof)
            with self.assertRaisesRegex(kvm.Blocked, 'cancelled'):
                restarted.handle(start)
            self.assertFalse((self.runner.root / 'runs' / request['run_id']).exists())
        self.assertFalse((self.runner.root / 'active.json').exists())
        self.assertFalse(self.hypervisor.domains)
        self.assertFalse(any(call[0] == 'qemu-img' for call in self.hypervisor.calls))

    def test_cancellation_checks_owner_and_preserves_another_active_lease(self):
        live = self.start(run_id='another', owner=str(uuid.uuid4()), platform='windows')
        for owner in (None, '', 'not-a-uuid'):
            with self.assertRaises(kvm.Blocked):
                self.runner.down({**self.request, 'owner': owner})
        proof = self.runner.down(self.request)
        for change in ({'owner': str(uuid.uuid4())}, {'platform': 'windows'}):
            with self.assertRaisesRegex(kvm.Blocked, 'ownership mismatch'):
                self.runner.down({**self.request, **change})
        self.assertEqual(self.runner.down(self.request), proof)
        self.assertEqual(self.runner.record(live), live)
        self.assertEqual(self.runner.read(self.runner.root / 'active.json')['owner'], 'run:another')
        self.clock = live['expires_at'] + 1
        self.assertEqual(self.runner.reap(), {'reaped': ['another']})
        with self.assertRaisesRegex(kvm.Blocked, 'cancelled'):
            self.start()

    def test_cancellation_sync_failure_must_be_retried_and_absence_rechecked(self):
        with patch.object(kvm.os, 'fsync', side_effect=[None, OSError('directory sync failed')]):
            with self.assertRaises(OSError):
                self.runner.down(self.request)
        with self.assertRaisesRegex(kvm.Blocked, 'cancelled'):
            self.start()
        with patch.object(kvm.os, 'fsync', wraps=kvm.os.fsync) as sync:
            self.assertTrue(self.runner.down(self.request)['cleanup_proof']['start_fenced'])
            self.assertEqual(sync.call_count, 2)
        path = self.runner.root / 'vms' / self.request['run_id']
        path.mkdir()
        with self.assertRaisesRegex(kvm.Blocked, 'unrecorded run assets'):
            self.runner.down(self.request)
        self.assertTrue(path.is_dir())

    def test_cancellation_cannot_take_over_an_unrecorded_slot_or_follow_a_link(self):
        run_id = self.request['run_id']
        record = self.runner.record_path(run_id)
        fence = self.runner.cancellation_path(record)
        self.runner.claim('run:' + run_id)
        with self.assertRaisesRegex(kvm.Blocked, 'still owns'):
            self.runner.down(self.request)
        self.assertFalse(fence.exists())
        self.assertEqual(self.runner.read(self.runner.root / 'active.json')['owner'], 'run:' + run_id)
        self.runner.release('run:' + run_id)
        outside = self.root / 'outside'
        fence.symlink_to(outside)
        with self.assertRaisesRegex(kvm.Blocked, 'symlink'):
            self.runner.down(self.request)
        with self.assertRaisesRegex(kvm.Blocked, 'symlink'):
            self.start()
        self.assertTrue(fence.is_symlink())
        self.assertFalse(outside.exists())

    def test_domain_xml_has_private_tpm_no_host_shares(self):
        s = self.start(platform='windows')
        xml = ET.fromstring(self.hypervisor.domains[s['uuid']]['xml'])
        self.assertEqual(s['memory_mib'], 4096)
        self.assertEqual(xml.find('devices/tpm/backend').get('type'), 'emulator')
        self.assertEqual(xml.find('os/loader').get('secure'), 'yes')
        self.assertEqual(xml.find('features/smm').get('state'), 'on')
        self.assertEqual(xml.find('devices/graphics').get('listen'), '127.0.0.1')
        for tag in ('filesystem', 'sound', 'hostdev', 'channel'):
            self.assertIsNone(xml.find('devices/' + tag))

    def test_host_paths_and_invalid_ids_are_rejected(self):
        for run_id in ('../outside', '-flag', 'a/b', 'a;id', ''):
            with self.subTest(run_id=run_id), self.assertRaises(kvm.Blocked):
                self.start(run_id=run_id)
        self.assertFalse(self.hypervisor.domains)


if __name__ == '__main__':
    unittest.main()

#!/usr/bin/env python3
"""Exercise the Exuvia launcher's process boundary without starting a VM."""
from copy import deepcopy
import hashlib
import json
import os
from pathlib import Path
import runpy
import shutil
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
SCRIPTS = ROOT / 'skills/exuvia/scripts'
launcher = runpy.run_path(str(SCRIPTS / 'run.py'))
verify_video = launcher['verify_video']
FIXTURE_SHA256 = hashlib.sha256(b'fixture').hexdigest()
STAMP = '2026-01-02T03:04:05Z'
UNUSED = {'status': 'unused'}
OMITTED = {'status': 'omitted'}
SAVED = {'status': 'saved', 'path': 'evidence/recording.mp4', 'bytes': 5,
         'sha256': hashlib.sha256(b'video').hexdigest()}


class LauncherTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix='exuvia scripts ')
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name).resolve()
        self.repo = self.root / 'app $(touch unwanted)'
        self.repo.mkdir()
        (self.repo / 'test protocol.md').write_text('Owned fixture test.\n')
        (self.repo / 'App file.exe').write_bytes(b'fixture')
        (self.repo / 'App.deb').write_bytes(b'fixture')
        (self.repo / 'App.AppImage').write_bytes(b'fixture')
        (self.repo / 'App.zip').write_bytes(b'fixture')
        self.harness = self.root / 'exuvia'
        for filename in ('bin/exuvia', 'docs/runner.md', 'tests/run-result.schema.json'):
            path = self.harness / filename
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text('{}')
        self.controller = self.harness / 'target/release/exuvia'
        self.controller.parent.mkdir(parents=True)
        self.controller.touch(mode=0o700)
        self.output = self.root / 'executor output'
        self.codex = self.root / 'fake codex'
        self.fake()

    def fake(self, exit_code=0, result='verified', cleanup='deleted', run_fields=None, result_fields=None,
             recording=None, installation=None, guest=None):
        write_result = f'output.write_text({result!r})\n' if result is not None else ''
        if result == 'verified':
            write_result = (
                'launch = json.loads((output.parent / "launch.json").read_text())\n'
                'run = pathlib.Path(launch["state_dir"]) / "runs" / launch["run_id"]\n'
                'run.mkdir(parents=True)\n'
                'identity = {k: launch[k] for k in ("platform", "run_id")}\n'
                'platform, run_id = launch["platform"], launch["run_id"]\n'
                'arch = "aarch64" if platform == "linux" else "arm64"\n'
                f'stamp = {STAMP!r}\n'
                'guest = dict(architecture=arch, ready_at=stamp, guest_version="Fixture")\n'
                f'guest.update({guest or {}!r})\n'
                'session = dict(vm_start_at=stamp, guest=guest, finished_at=stamp)\n'
                f'installed = dict(artifact=launch["artifact"], sha256={FIXTURE_SHA256!r}, token="App",\n'
                '                 architecture="arm64", started_at=stamp, installed_at=stamp)\n'
                'if platform == "windows":\n'
                '    installed.update(transferred_sha256=installed["sha256"], x64_emulated=False, artifact_type="portable-exe")\n'
                f'installed.update({installation or {}!r})\n'
                'app = dict(status="launched", installation=installed,\n'
                '           setup=dict(status="confirmed", requested_at=stamp, completed_at=stamp),\n'
                '           launch=dict(app="App", token="App", launched_at=stamp))\n'
                f'state = dict(identity, status={cleanup!r}, outcome="PASS", result_dir=str(run), state_schema=2,\n'
                '             application=app, session=session, started_at=stamp, credentials=dict(status="unused"),\n'
                '             repo=launch["repo"], execution_host="local",\n'
                '             expected_architecture=arch, vm_name=f"exuvia-run-{platform}-{run_id}",\n'
                '             launch_label="" if platform == "windows" else f"com.exuvia.run.{platform}.{run_id}",\n'
                '             hypervisor="fusion" if platform == "windows" else "tart")\n'
                'state["result_directory"] = dict(dev=str(run.stat().st_dev), ino=str(run.stat().st_ino))\n'
                f'state.update({run_fields or {}!r})\n'
                '(run / "evidence").mkdir()\n'
                f'recording = {recording!r}\n'
                'if recording is not None:\n'
                '    (run / "evidence/recording.mp4").write_bytes(recording)\n'
                'if state.get("video") == {"status": "omitted"}:\n'
                '    (run / ".video").mkdir()\n'
                '    (run / ".video/stopped").touch()\n'
                '    (run / ".video/discard").touch()\n'
                '(run / "state.json").write_text(json.dumps(state))\n'
                'verdict = dict(identity, status="PASS")\n'
                'if launch["platform"] == "windows":\n'
                '    verdict["artifact"] = dict(architecture="arm64", sha256=installed["sha256"])\n'
                f'verdict.update({result_fields or {}!r})\n'
                'for name in ("report", "timeline"):\n'
                '    doc = run / (name + ".md")\n'
                '    doc.write_text("Fixture")\n'
                '    verdict[name + "_path"] = str(doc)\n'
                'output.write_text(json.dumps(verdict))\n')
        self.codex.write_text(
            '#!' + sys.executable + '\n'
            'import json, os, pathlib, sys\n'
            'args = sys.argv[1:]\n'
            'output = pathlib.Path(args[args.index("-o") + 1])\n'
            'record = {"argv": args, "prompt": sys.stdin.read(), "cwd": os.getcwd(), '
            '"session": os.getsid(0), "pid": os.getpid(), "harness": os.environ.get("EXUVIA_HOME"), '
            '"state_dir": os.environ.get("EXUVIA_STATE_DIR")}\n'
            '(output.parent / "observed.json").write_text(json.dumps(record))\n'
            'print(json.dumps({"type":"item.completed","item":{"type":"agent_message","text":"Fixture inspected."}}))\n'
            'print("fixture stderr", file=sys.stderr)\n'
            + write_result
            + f'sys.exit({exit_code})\n')
        self.codex.chmod(0o700)

    def launch(self, *extra, saved=True, platform='windows', artifact='App file.exe'):
        return subprocess.run([
            sys.executable, str(SCRIPTS / 'run.py'), '--repo', str(self.repo),
            '--platform', platform, *(['--protocol', 'test protocol.md'] if saved else []),
            '--artifact', artifact, '--harness', str(self.harness),
            '--output-dir', str(self.output), '--codex-bin', str(self.codex), *extra,
        ], capture_output=True, text=True, timeout=10,
           env={**os.environ, 'EXUVIA_HOME': str(self.root / 'other checkout'),
                'EXUVIA_STATE_DIR': str(self.harness / '.state')})

    def status(self):
        result = subprocess.run([
            sys.executable, str(SCRIPTS / 'status.py'), str(self.output),
            '--wait-seconds', '5',
        ], capture_output=True, text=True, timeout=10, check=True)
        return json.loads(result.stdout)

    def test_unbuilt_controller_blocks_execution_but_allows_preview(self):
        self.controller.unlink()
        self.assertEqual(self.launch('--dry-run').returncode, 0)
        result = self.launch()
        self.assertEqual(result.returncode, 2)
        self.assertIn('cargo build --locked --release', result.stderr)
        self.assertFalse(self.output.exists())
        self.controller.touch(mode=0o600)
        self.assertEqual(self.launch().returncode, 2)
        self.assertFalse(self.output.exists())

    def test_repo_skill_and_launcher_use_their_own_checkout(self):
        skill = ROOT / '.agents/skills/exuvia'
        self.assertTrue(skill.is_symlink())
        self.assertFalse(Path(os.readlink(skill)).is_absolute())
        self.assertTrue(skill.samefile(SCRIPTS.parent))
        self.assertTrue((skill / 'SKILL.md').is_file())
        self.assertEqual((skill / 'run-result.schema.json').read_bytes(),
                         (ROOT / 'tests/run-result.schema.json').read_bytes())
        home = self.root / 'empty home'
        home.mkdir()
        # macOS Python can otherwise create ~/Library/Caches in this empty home.
        env = dict(os.environ, HOME=str(home), PYTHONDONTWRITEBYTECODE='1')
        env.pop('EXUVIA_STATE_DIR', None)
        for scripts in (SCRIPTS, skill / 'scripts'):
            with self.subTest(scripts=scripts):
                result = subprocess.run([
                    sys.executable, str(scripts / 'run.py'), '--dry-run', '--repo', '.',
                    '--platform', 'linux', '--linux-x64', '--record-video',
                    '--artifact', 'App.deb', '--codex-bin', str(self.codex),
                ], cwd=self.repo, env=env, capture_output=True, text=True, timeout=10, check=True)
                plan = json.loads(result.stdout)
                self.assertEqual(plan['harness'], str(ROOT))
                cli_state = subprocess.check_output([ROOT / 'bin/exuvia', 'state-dir'], env=env, text=True)
                self.assertEqual(plan['state_dir'], cli_state.rstrip('\n'))
                self.assertEqual(plan['repo'], str(self.repo))
                self.assertIn(json.dumps(str(ROOT / 'docs/runner.md')), plan['prompt'])
                self.assertIn(str(ROOT / 'tests/run-result.schema.json'), plan['argv'])
                self.assertFalse(Path(plan['output_dir']).exists())
        self.assertEqual(list(home.iterdir()), [])

    def install_skill(self, home, *args):
        return subprocess.run([ROOT / 'bin/install-skill', *args], cwd=self.repo,
                              env=dict(os.environ, HOME=str(home)), capture_output=True,
                              text=True, timeout=10)

    def test_installer_links_this_checkout_once_from_another_directory(self):
        home = self.root / 'user home'
        home.mkdir()
        link = home / '.agents/skills/exuvia'
        self.assertEqual(self.install_skill(home, '--help').returncode, 0)
        self.assertFalse((home / '.agents').exists())
        first = self.install_skill(home)
        self.assertEqual(first.returncode, 0, first.stderr)
        self.assertEqual(Path(os.readlink(link)), SCRIPTS.parent)
        inode = link.lstat().st_ino
        repeat = self.install_skill(home)
        self.assertEqual(repeat.returncode, 0, repeat.stderr)
        self.assertEqual(link.lstat().st_ino, inode)
        preview = subprocess.run([
            sys.executable, link / 'scripts/run.py', '--dry-run', '--repo', '.',
            '--platform', 'linux', '--artifact', 'App.deb', '--codex-bin', self.codex,
        ], cwd=self.repo, env=dict(os.environ, HOME=str(home)), capture_output=True,
           text=True, timeout=10, check=True)
        self.assertEqual(json.loads(preview.stdout)['harness'], str(ROOT))

    def test_installer_preserves_unrelated_destinations_including_dangling_links(self):
        for kind in ('directory', 'file', 'other link', 'dangling link'):
            with self.subTest(kind=kind):
                home = self.root / kind
                target = home / 'unrelated'
                link = home / '.agents/skills/exuvia'
                link.parent.mkdir(parents=True)
                if kind == 'directory':
                    link.mkdir()
                    (link / 'SKILL.md').write_text('keep')
                elif kind == 'file':
                    link.write_text('keep')
                else:
                    if kind == 'other link':
                        target.mkdir()
                        (target / 'SKILL.md').write_text('keep')
                    link.symlink_to(target, target_is_directory=True)
                inode = link.lstat().st_ino
                result = self.install_skill(home)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(str(link), result.stderr)
                self.assertEqual(link.lstat().st_ino, inode)
                if kind.endswith('link'):
                    self.assertEqual(Path(os.readlink(link)), target)
                if kind == 'dangling link':
                    self.assertFalse(target.exists())
                elif kind == 'file':
                    self.assertEqual(link.read_text(), 'keep')
                else:
                    self.assertEqual(list(link.iterdir()), [link / 'SKILL.md'])
                    self.assertEqual((link / 'SKILL.md').read_text(), 'keep')

    def test_controller_launcher_preserves_checkout_cwd_and_arguments(self):
        wrapper = self.harness / 'bin/exuvia'
        shutil.copy2(ROOT / 'bin/exuvia', wrapper)
        (self.harness / 'libexec').mkdir()
        shutil.copy2(ROOT / 'libexec/state-dir.zsh', self.harness / 'libexec')
        self.controller.unlink()
        link = self.repo / 'linked cli'
        link.symlink_to(os.path.relpath(wrapper, self.repo))
        env = os.environ.copy()
        for key in ('EXUVIA_HOME', 'EXUVIA_STATE_DIR'):
            env.pop(key, None)

        def invoke(*args, **overrides):
            return subprocess.run(['./linked cli', *args], cwd=self.repo, text=True,
                                  capture_output=True, env={**env, **overrides}, timeout=10)

        self.assertEqual(invoke('state-dir').stdout, f'{self.harness}/.state\n')
        missing = invoke('status')
        self.assertEqual(missing.returncode, 2)
        self.assertEqual(missing.stderr, f'BLOCKED: build the Exuvia controller in {self.harness} '
                         'with cargo build --locked --release --target-dir target\n')

        controller = self.controller
        controller.write_text('#!/bin/sh\nprintf "%s\\n" "$EXUVIA_HOME" "$EXUVIA_STATE_DIR" "$PWD" "$@"\nexit 17\n')
        controller.chmod(0o755)
        args = ['--', '', '*.deb', '$(touch unwanted)']
        result = invoke(*args)
        self.assertEqual(result.returncode, 17)
        self.assertEqual(result.stdout.splitlines(),
                         [str(self.harness), str(self.harness / '.state'), str(self.repo), *args])
        self.assertFalse((self.repo / 'unwanted').exists())

        # A dangling state pointer must never select fresh locks.
        (self.harness / 'config').mkdir()
        (self.harness / 'config/state-dir.local').symlink_to('missing')
        self.assertEqual(invoke('status').returncode, 2)
        alternate = self.root / 'other checkout'
        alternate.symlink_to(self.harness, target_is_directory=True)
        selected = invoke('status', EXUVIA_HOME=str(alternate), EXUVIA_STATE_DIR='chosen state')
        self.assertEqual(selected.stdout.splitlines(), [str(alternate), 'chosen state', str(self.repo), 'status'])

    def test_existing_state_is_pinned_for_cli_and_launcher(self):
        # Exercise the bootstrap wrapper before the controller is built.
        self.controller.unlink()
        env = dict(os.environ, EXUVIA_HOME=str(self.harness))
        env.pop('EXUVIA_STATE_DIR', None)
        config = self.harness / 'config'
        config.mkdir()
        (self.harness / 'libexec').mkdir()
        for name in ('config/pins.zsh', 'libexec/state-dir.zsh', 'bin/exuvia'):
            shutil.copy2(ROOT / name, self.harness / name)
        location = config / 'state-dir.local'
        original = self.root / 'verified state'
        original.mkdir()
        symlink = self.root / 'alias'
        symlink.symlink_to(original, target_is_directory=True)
        cli = [self.harness / 'bin/exuvia', 'state-dir']
        launch = [sys.executable, SCRIPTS / 'run.py', '--repo', self.repo, '--harness', self.harness,
                  '--platform', 'linux', '--artifact', 'App.deb', '--codex-bin', self.codex]
        for value in (None, original, 'relative', self.root / 'missing', symlink, '/', ''):
            with self.subTest(value=value):
                if value is not None:
                    location.write_text(str(value) + '\n')
                shell = subprocess.run(cli, env=env, capture_output=True, text=True)
                preview = subprocess.run([*launch, '--dry-run'], env=env, capture_output=True, text=True)
                if value is None or value == original:
                    expected = str(value or self.harness / '.state')
                    self.assertEqual(shell.stdout.strip(), expected)
                    plan = json.loads(preview.stdout)
                    self.assertEqual(plan['state_dir'], expected)
                    self.assertEqual(Path(plan['output_dir']).parent, Path(expected) / 'executors')
                    self.assertFalse(Path(plan['output_dir']).exists())
                else:
                    self.assertEqual((shell.returncode, preview.returncode), (2, 2))
        self.assertFalse((self.harness / '.state').exists())
        location.write_text(str(original) + '\n')
        self.controller.touch(mode=0o700)
        self.fake(run_fields={'linux_x64': False})
        subprocess.run([*launch, '--foreground', '--output-dir', self.output], env=env,
                       capture_output=True, text=True, timeout=10, check=True)
        record = json.loads((self.output / 'observed.json').read_text())
        self.assertEqual(record['state_dir'], str(original))

    def test_standalone_copy_uses_current_users_conventional_checkout(self):
        home = self.root / 'another user'
        copied = home / '.agents/skills/exuvia/scripts/run.py'
        copied.parent.mkdir(parents=True)
        shutil.copyfile(SCRIPTS / 'run.py', copied)
        conventional = home / 'Projects/exuvia'
        shutil.copytree(self.harness, conventional)
        result = subprocess.run([
            sys.executable, str(copied), '--dry-run', '--repo', '.', '--platform', 'linux',
            '--artifact', 'App.deb', '--codex-bin', str(self.codex),
        ], cwd=self.repo, env=dict(os.environ, HOME=str(home)), capture_output=True,
           text=True, timeout=10, check=True)
        self.assertEqual(json.loads(result.stdout)['harness'], str(conventional))

    def test_background_defaults_and_literal_paths(self):
        launched = self.launch()
        self.assertEqual(launched.returncode, 0, launched.stderr)
        info = json.loads(launched.stdout)
        state = self.status()
        self.assertEqual(state['state'], 'completed')
        self.assertEqual(state['result']['status'], 'PASS')
        observed = json.loads((self.output / 'observed.json').read_text())
        args = observed['argv']
        self.assertEqual(args[args.index('--model') + 1], 'gpt-6-astra')
        self.assertEqual(args[args.index('--effort') + 1], 'low')
        self.assertEqual(args[-1], '-')
        self.assertEqual(observed['cwd'], str(self.repo))
        self.assertEqual(observed['harness'], str(self.harness))
        self.assertIn(json.dumps(str(self.repo / 'App file.exe')), observed['prompt'])
        self.assertIn('platform windows', observed['prompt'])
        self.assertIn('desktop_screenshot', observed['prompt'])
        self.assertIn('timeline add --name', observed['prompt'])
        self.assertNotIn('--record-video', observed['prompt'])
        self.assertNotIn('video', state['run'])
        self.assertEqual(observed['session'], info['worker_pid'])
        self.assertNotEqual(observed['session'], observed['pid'])
        self.assertEqual(state['recent'], ['Fixture inspected.'])
        self.assertIn('fixture stderr', (self.output / 'codex.err').read_text())
        self.assertEqual(self.output.stat().st_mode & 0o777, 0o700)
        self.assertFalse((self.repo / 'unwanted').exists())

    def test_overrides_and_foreground(self):
        launched = self.launch('--foreground', '--model', 'chosen-model', '--reasoning', 'high',
                               '--codex-bin', os.path.relpath(self.codex))
        self.assertEqual(launched.returncode, 0, launched.stderr)
        state = self.status()
        self.assertEqual((state['model'], state['reasoning']), ('chosen-model', 'high'))
        args = json.loads((self.output / 'observed.json').read_text())['argv']
        self.assertEqual(args[args.index('--model') + 1], 'chosen-model')
        self.assertEqual(args[args.index('--effort') + 1], 'high')

    def test_video_request_only_affects_new_run(self):
        for platform, artifact, flags in [('macos', 'App.zip', []), ('windows', 'App file.exe', []),
                                          ('linux', 'App.deb', []), ('linux', 'App.AppImage', ['--linux-x64'])]:
            with self.subTest(platform=platform, flags=flags):
                launched = self.launch('--dry-run', '--record-video', *flags, platform=platform, artifact=artifact,
                                       saved=platform == 'windows')
                self.assertEqual(launched.returncode, 0, launched.stderr)
                plan = json.loads(launched.stdout)
                self.assertTrue(plan['record_video'])
                target = ' '.join([platform, *flags, '--record-video'])
                self.assertIn('new-run --platform ' + target + ' --run-id ' + plan['run_id'], plan['prompt'])
                self.assertEqual(plan['prompt'].count('--record-video'), 1)
                self.assertEqual('before the first app observation' in plan['prompt'], platform == 'macos')
                self.assertIn('CLEANUP=deleted', plan['prompt'])
                self.assertIn('status --run-id ' + plan['run_id'], plan['prompt'])
                self.assertNotIn('--record-video', plan['argv'])
                if plan['generated_protocol']:
                    self.assertIn('guest-only video', plan['generated_protocol'])
                self.assertFalse(self.output.exists())

    def test_video_pass_requires_saved_file_or_confirmed_secret_omission(self):
        used = dict(alias='fixture', used_at=STAMP, field=FIXTURE_SHA256)
        pending = dict(status='pending', uses=[used])
        cleared = dict(status='cleared', uses=[dict(used, cleared_at=STAMP)])
        for name, metadata, credentials, recording, valid in [
                ('saved', SAVED, UNUSED, b'video', True),
                ('omitted', OMITTED, OMITTED, None, True),
                ('pending', OMITTED, pending, None, True),
                ('cleared', OMITTED, cleared, None, True),
                ('missing-file', SAVED, UNUSED, None, False),
                ('corrupted', SAVED, UNUSED, b'VIDEO', False),
                ('no-digest', {k: v for k, v in SAVED.items() if k != 'sha256'}, UNUSED, b'video', False),
                ('failed', {'status': 'failed'}, UNUSED, None, False),
                ('missing-state', None, UNUSED, None, False),
                ('invalid-omission', OMITTED, 'true', None, False),
                ('retained', OMITTED, OMITTED, b'video', False),
                ('saved-secret', SAVED, pending, b'video', False)]:
            with self.subTest(name=name):
                self.output = self.root / name
                self.fake(run_fields={'credentials': credentials, 'video': metadata}, recording=recording)
                launched = self.launch('--record-video', '--foreground')
                self.assertEqual(launched.returncode, 0 if valid else 2, launched.stderr)
                status = self.status()
                self.assertTrue(status['record_video'])
                if valid:
                    self.assertEqual(status['run']['video'], {k: v for k, v in metadata.items() if k != 'sha256'})
                    self.assertEqual(status['result']['status'], 'PASS')
                else:
                    self.assertNotIn('result', status)
                    self.assertIn('video', status['process']['error'])
                    if metadata == SAVED and credentials != UNUSED:
                        self.assertNotIn('path', status['run']['video'])

    def test_video_rejects_bad_metadata_and_unsafe_files(self):
        state = dict(result_dir=str(self.root), credentials=UNUSED, video=SAVED)
        path = self.root / SAVED['path']
        path.parent.mkdir()
        with self.assertRaises(ValueError):
            verify_video(dict(state, credentials=OMITTED, video={'status': 'omitted', 'path': '../recording.mp4'}))
        path.write_bytes(b'video')
        for changes in [{'path': '../recording.mp4'}, {'path': str(path)}, {'bytes': 4},
                        {'bytes': 5.0}, {'sha256': SAVED['sha256'].upper()},
                        {'status': 'recording'}, {'status': 'requested'}]:
            with self.subTest(changes=changes), self.assertRaises(ValueError):
                verify_video(dict(state, video={**SAVED, **changes}))
        path.write_bytes(b'')
        with self.assertRaises(ValueError):
            verify_video(dict(state, video={**SAVED, 'bytes': 0}))
        path.unlink()
        path.mkdir()
        with self.assertRaises(ValueError):
            verify_video(dict(state, video={**SAVED, 'bytes': path.stat().st_size}))
        path.rmdir()
        other = self.root / 'other'
        other.mkdir()
        copy = other / path.name
        copy.write_bytes(b'video')
        path.symlink_to(copy)
        with self.assertRaises(ValueError):
            verify_video(state)
        copy.unlink()
        with self.assertRaises(ValueError):
            verify_video(dict(state, credentials=OMITTED, video=OMITTED))
        path.unlink()
        path.parent.rmdir()
        copy.write_bytes(b'video')
        path.parent.symlink_to(other)
        with self.assertRaises(ValueError):
            verify_video(state)

    def test_video_checks_the_entire_recording(self):
        data = b'a' * (1024 * 1024) + b'b'
        path = self.root / SAVED['path']
        path.parent.mkdir()
        path.write_bytes(data)
        video = dict(SAVED, bytes=len(data), sha256=hashlib.sha256(data).hexdigest())
        state = dict(result_dir=str(self.root), credentials=UNUSED, video=video)
        verify_video(state)
        with path.open('r+b') as out:
            out.seek(-1, os.SEEK_END)
            out.write(b'c')
        with self.assertRaises(ValueError):
            verify_video(state)

    def test_secret_omission_rejects_temporary_media(self):
        state = dict(result_dir=str(self.root), credentials=OMITTED, video=OMITTED)
        work = self.root / '.video'
        work.mkdir()
        with self.assertRaises(ValueError):
            verify_video(state)
        (work / 'discard').touch()
        with self.assertRaises(ValueError):
            verify_video(state)
        (work / 'stopped').touch()
        verify_video(state)
        with self.assertRaises(ValueError):
            verify_video(dict(state, video=dict(SAVED, status='omitted')))
        for name in ('partial.mp4', 'frame.png', 'failure.json', 'complete'):
            media = work / name
            media.write_bytes(b'video')
            with self.subTest(name=name), self.assertRaises(ValueError):
                verify_video(state)
            media.unlink()
            media.symlink_to(work / 'missing')
            with self.subTest(dangling=name), self.assertRaises(ValueError):
                verify_video(state)
            media.unlink()
        (work / 'discard').unlink()
        (work / 'stopped').unlink()
        work.rmdir()
        work.symlink_to(self.repo)
        with self.assertRaises(ValueError):
            verify_video(state)

    def test_linux_x64_requires_linux(self):
        for platform in ('windows', 'macos'):
            with self.subTest(platform=platform):
                launched = self.launch('--linux-x64', platform=platform)
                self.assertEqual(launched.returncode, 2)
                self.assertIn('--linux-x64 requires --platform linux', launched.stderr)
                self.assertFalse(self.output.exists())

    def test_linux_x64_launch_and_status(self):
        for filename, arch, saved in [('App.deb', 'amd64', True), ('App.AppImage', 'x86_64', False)]:
            with self.subTest(filename=filename):
                self.output = self.root / arch
                self.fake(run_fields=dict(linux_x64=True),
                          installation=dict(architecture=arch, x64_emulated=True, transferred_sha256=FIXTURE_SHA256),
                          result_fields={'artifact': {'architecture': arch, 'sha256': FIXTURE_SHA256}})
                launched = self.launch('--linux-x64', '--foreground', saved=saved,
                                       platform='linux', artifact=filename)
                self.assertEqual(launched.returncode, 0, launched.stderr)
                launch = json.loads((self.output / 'launch.json').read_text())
                prompt = json.loads((self.output / 'observed.json').read_text())['prompt']
                self.assertTrue(launch['linux_x64'])
                self.assertIn('new-run --platform linux --linux-x64 --run-id ' + launch['run_id'], prompt)
                self.assertEqual(prompt.count('--linux-x64'), 1)
                self.assertIn('Rosetta', prompt)
                self.assertIn('application.installation.transferred_sha256', prompt)
                self.assertIn('application.installation.x64_emulated', prompt)
                if not saved:
                    self.assertIn('Rosetta', Path(launch['protocol']).read_text())
                status = self.status()
                self.assertEqual(status['result']['status'], 'PASS')
                self.assertTrue(status['linux_x64'])
                self.assertTrue(status['run']['linux_x64'])
                self.assertTrue(status['run']['x64_emulated_smoke'])
                self.assertEqual(status['run']['artifact_architecture'], arch)

    def test_native_linux_remains_the_default(self):
        self.fake(run_fields={'linux_x64': False})
        launched = self.launch('--foreground', platform='linux', artifact='App.deb')
        self.assertEqual(launched.returncode, 0, launched.stderr)
        self.assertNotIn('--linux-x64', (self.output / 'prompt.txt').read_text())
        self.assertFalse(self.status()['linux_x64'])
        self.assertIs(self.status()['run']['linux_x64'], False)

    def test_pinned_local_mac_and_remote_linux_verdicts(self):
        self.assertEqual(self.launch('--foreground', platform='macos', artifact='App.zip').returncode, 0)
        self.assertEqual(self.status()['result']['status'], 'PASS')
        self.output = self.root / 'remote'
        self.fake(run_fields=dict(execution_host='runner', hypervisor='kvm', linux_x64=False,
                                  expected_architecture='x86_64'),
                  guest={'architecture': 'x86_64'},
                  installation=dict(architecture='amd64', transferred_sha256=FIXTURE_SHA256),
                  result_fields={'artifact': {'architecture': 'amd64', 'sha256': FIXTURE_SHA256}})
        self.assertEqual(self.launch('--foreground', platform='linux', artifact='App.deb').returncode, 0)
        self.assertEqual(self.status()['result']['status'], 'PASS')

    def test_native_linux_requires_explicit_mode_and_no_emulation_receipt(self):
        for i, (fields, receipt) in enumerate([({}, {}), ({'linux_x64': 0}, {}), ({'linux_x64': None}, {}),
                                              ({'linux_x64': False}, {'x64_emulated': False}),
                                              ({'linux_x64': False}, {'x64_emulated': True})]):
            with self.subTest(fields=fields, receipt=receipt):
                self.output = self.root / str(i)
                self.fake(run_fields=fields, installation=receipt)
                launched = self.launch('--foreground', platform='linux', artifact='App.deb')
                self.assertEqual(launched.returncode, 2)
                self.assertNotIn('result', self.status())

    def test_linux_rejects_mismatched_mode_and_architecture(self):
        translated = dict(architecture='amd64', x64_emulated=True, transferred_sha256=FIXTURE_SHA256)
        for name, mode, guest, changes, result_arch in [
                ('unrequested', True, {}, {}, 'amd64'),
                ('fallback', False, {}, {'x64_emulated': False}, 'amd64'),
                ('missing-proof', True, {}, {'x64_emulated': False}, 'amd64'),
                ('invalid-proof', 'true', {}, {}, 'amd64'),
                ('wrong-guest', True, {'architecture': 'x86_64'}, {}, 'amd64'),
                ('wrong-package', True, {}, {'architecture': 'all'}, 'all'),
                ('wrong-verdict', True, {}, {}, 'arm64')]:
            with self.subTest(name=name):
                self.output = self.root / name
                self.fake(run_fields={'linux_x64': mode}, guest=guest, installation={**translated, **changes},
                          result_fields={'artifact': {'architecture': result_arch, 'sha256': FIXTURE_SHA256}})
                flags = [] if name == 'unrequested' else ['--linux-x64']
                launched = self.launch('--foreground', *flags, platform='linux', artifact='App.deb')
                self.assertEqual(launched.returncode, 2)
                status = self.status()
                self.assertEqual(status['state'], 'executor_failed')
                self.assertNotIn('result', status)
                self.assertIn('Linux', status['process']['error'])

    def test_windows_pass_matches_installed_and_reported_bytes_and_architecture(self):
        wrong = '0' * 64
        for key, changed, verdict in [
                ('missing-proof', {'transferred_sha256': None}, {}),
                ('wrong-transfer', {'transferred_sha256': wrong}, {}),
                ('wrong-receipt', {'sha256': wrong}, {}),
                ('wrong-verdict', {}, {'sha256': wrong}),
                ('wrong-arch', {}, {'architecture': 'x64'})]:
            with self.subTest(key=key):
                self.output = self.root / key
                artifact = {'architecture': 'arm64', 'sha256': FIXTURE_SHA256, **verdict}
                self.fake(installation=changed, result_fields={'artifact': artifact})
                self.assertEqual(self.launch('--foreground').returncode, 2)
                state = self.status()
                self.assertNotIn('result', state)
                self.assertIn('Windows', state['process']['error'])

    def test_linux_x64_requires_guest_and_result_checksums_matching_input(self):
        wrong = '0' * 64
        for name, transferred, reported in [('unverified', None, FIXTURE_SHA256),
                                            ('wrong-transfer', wrong, FIXTURE_SHA256),
                                            ('wrong-verdict', FIXTURE_SHA256, wrong),
                                            ('different-input', wrong, wrong)]:
            with self.subTest(name=name):
                self.output = self.root / name
                fields = dict(architecture='amd64', x64_emulated=True)
                if transferred is not None:
                    fields['transferred_sha256'] = transferred
                self.fake(run_fields={'linux_x64': True}, installation=fields,
                          result_fields={'artifact': {'architecture': 'amd64', 'sha256': reported}})
                launched = self.launch('--foreground', '--linux-x64', platform='linux', artifact='App.deb')
                self.assertEqual(launched.returncode, 2)
                status = self.status()
                self.assertNotIn('result', status)
                self.assertIn('checksum', status['process']['error'])

    def test_smoke_creates_a_private_local_request_and_tracks_its_run(self):
        launched = self.launch('--app-name', 'App', '--foreground', saved=False)
        self.assertEqual(launched.returncode, 0, launched.stderr)
        launch = json.loads((self.output / 'launch.json').read_text())
        self.assertEqual(launch['mode'], 'smoke')
        self.assertEqual(Path(launch['protocol']), self.output / 'request.md')
        self.assertIn('App', Path(launch['protocol']).read_text())
        self.assertFalse((self.repo / 'request.md').exists())
        self.assertIn(launch['run_id'], (self.output / 'prompt.txt').read_text())
        state = self.harness / '.state/runs' / launch['run_id'] / 'state.json'
        state.write_text('')
        self.assertNotIn('run', self.status())
        state.write_text('{"status":"deleted","execution_host":"local","secret_aliases":["omit"]}')
        self.assertEqual(self.status()['run'], {'status': 'deleted', 'execution_host': 'local'})

    def test_one_off_requires_scope_and_windows_name(self):
        for args in ([], ['--mode', 'regression'], ['--mode', 'investigate', '--app-name', 'App'],
                     ['--app-name', '--silent'], ['--artifact', 'test protocol.md']):
            with self.subTest(args=args):
                self.assertEqual(self.launch(*args, saved=False).returncode, 2)
                self.assertFalse(self.output.exists())
        launched = self.launch('--mode', 'investigate', '--request', 'Reproduce a blank settings page.',
                               '--app-name', 'App', '--dry-run', saved=False)
        self.assertEqual(launched.returncode, 0, launched.stderr)
        self.assertIn('blank settings page', json.loads(launched.stdout)['generated_protocol'])
        self.assertFalse(self.output.exists())

    def test_executor_failure_has_no_fabricated_verdict(self):
        self.fake(exit_code=7, result=None)
        launched = self.launch('--foreground')
        self.assertEqual(launched.returncode, 7)
        state = self.status()
        self.assertEqual(state['state'], 'executor_failed')
        self.assertEqual(state['process']['exit_code'], 7)
        self.assertNotIn('result', state)

    def test_zero_exit_with_invalid_result_is_failure(self):
        for result in ('not JSON', '[]', '{"status":"UNKNOWN"}', '{"status":"FAIL","status":"SKIPPED"}'):
            with self.subTest(result=result):
                self.output = self.root / ('invalid-' + str(len(result)))
                self.fake(result=result)
                launched = self.launch('--foreground')
                self.assertEqual(launched.returncode, 2, launched.stderr)
                state = self.status()
                self.assertEqual(state['state'], 'executor_failed')
                self.assertIn('error', state['process'])

    def test_pass_requires_matching_run_and_proven_cleanup(self):
        for scenario in ('other-run', 'cleanup_failed'):
            with self.subTest(scenario=scenario):
                self.output = self.root / scenario
                if scenario == 'other-run':
                    self.fake(result='{"status":"PASS_WITH_RETRY","run_id":"other"}')
                else:
                    self.fake(cleanup=scenario)
                self.assertEqual(self.launch('--foreground').returncode, 2)
                state = self.status()
                self.assertEqual(state['state'], 'executor_failed')
                self.assertNotIn('result', state)
                self.assertNotIn('verdict', state['process'])

    def test_verify_pass_requires_current_state_and_original_evidence(self):
        self.assertEqual(self.launch('--foreground').returncode, 0)
        request = json.loads((self.output / 'launch.json').read_text())
        result = json.loads((self.output / 'result.json').read_text())
        run = Path(result['report_path']).parent
        path = run / 'state.json'
        original = path.read_text()
        state = json.loads(original)
        for bad in [
                '{"status":"running",' + original[1:],
                json.dumps(dict(state, recovery_only=True)),
                json.dumps(dict(state, recovery_only=False)),
                json.dumps(dict(state, identity_schema=2)),
                json.dumps(dict(state, state_schema=True)),
                json.dumps(dict(state, state_schema=1)),
                json.dumps(dict(state, state_schema=2.0)),
                json.dumps(dict(state, state_schema=3)),
                json.dumps(dict(state, vm_name='other')),
                json.dumps(dict(state, launch_label='wrong')),
                json.dumps(dict(state, linux_x64=False)),
                json.dumps(dict(state, execution_host='runner')),
                json.dumps(dict(state, hypervisor='tart')),
                json.dumps(dict(state, expected_architecture='x86_64')),
                json.dumps(dict(state, repo='other')),
                json.dumps(dict(state, result_directory={'dev': '0', 'ino': '0'})),
                *(json.dumps({k: v for k, v in state.items() if k != key}) for key in
                  ('platform', 'state_schema', 'execution_host', 'hypervisor', 'vm_name', 'launch_label',
                   'session', 'application', 'credentials'))]:
            with self.subTest(state=bad), self.assertRaises((ValueError, OSError)):
                path.write_text(bad)
                launcher['verify_pass'](request, result)
        path.write_text(original)
        for name in ('report.md', 'timeline.md', 'state.json'):
            doc = run / name
            other = doc.rename(run / (name + '.other'))
            doc.symlink_to(other)
            with self.subTest(link=name), self.assertRaises((ValueError, OSError)):
                launcher['verify_pass'](request, result)
            doc.unlink()
            other.rename(doc)
        launcher['verify_pass'](request, result)

    def test_status_requires_current_state_and_a_verified_result_digest(self):
        self.assertEqual(self.launch('--foreground').returncode, 0)
        launch = json.loads((self.output / 'launch.json').read_text())
        run = Path(launch['state_dir']) / 'runs' / launch['run_id'] / 'state.json'
        process = self.output / 'process.json'
        for path, key in [(run, 'state_schema'), (run, 'execution_host'), (process, 'result_sha256')]:
            with self.subTest(missing=key):
                original = path.read_text()
                record = json.loads(original)
                del record[key]
                path.write_text(json.dumps(record))
                current = self.status()
                self.assertNotIn('result', current)
                self.assertIn('result_error', current)
                path.write_text(original)
        self.assertEqual(self.status()['result']['status'], 'PASS')

    def test_incomplete_nested_receipts_never_support_a_pass(self):
        self.assertEqual(self.launch('--foreground').returncode, 0)
        request = json.loads((self.output / 'launch.json').read_text())
        result = json.loads((self.output / 'result.json').read_text())
        path = Path(request['state_dir']) / 'runs' / request['run_id'] / 'state.json'
        original = json.loads(path.read_text())
        for field, value in [
                ('session.vm_start_at', ''), ('session.finished_at', None), ('session.guest', []),
                ('session.guest.ready_at', None), ('session.guest.architecture', 'x86_64'),
                ('application.installation', []), ('application.installation.artifact', 'other'),
                ('application.installation.installed_at', None), ('application.launch.token', 'stale'),
                ('application.launch.app', ''), ('application.launch.launched_at', None),
                ('application.setup.completed_at', None), ('application.setup.status', 'requested'),
                ('application.setup.status', 'relaunch_required'),
                *(('application.status', stage) for stage in ('idle', 'preparing', 'installing', 'installed', 'launching')),
                *(('credentials.status', stage) for stage in ('pending', 'cleared', 'entering', 'clearing', 'unsafe'))]:
            with self.subTest(field=field, value=value), self.assertRaises(ValueError):
                state = deepcopy(original)
                keys, target = field.split('.'), state
                for key in keys[:-1]:
                    target = target[key]
                target[keys[-1]] = value
                launcher['verify_record'](request, result, state)
        app = original['application']
        app['setup'] = {'status': 'manual'}
        launcher['verify_record'](request, result, original)
        app['status'] = 'installed'
        del app['launch']
        launcher['verify_record'](request, result, original)

    def test_status_reads_current_milestones_and_hides_superseded_builds(self):
        self.assertEqual(self.launch('--foreground').returncode, 0)
        summary = self.status()['run']
        for key in ('ready_at', 'installed_at', 'app_launched_at', 'finished_at'):
            self.assertEqual(summary[key], STAMP)
        self.assertEqual(summary['architecture'], 'arm64')
        request = json.loads((self.output / 'launch.json').read_text())
        path = Path(request['state_dir']) / 'runs' / request['run_id'] / 'state.json'
        record = json.loads(path.read_text())
        previous = record['application']['installation']
        record['application'] = dict(status='installing', previous=previous, installer_exited=False,
                                     started_at=STAMP, setup={'status': 'manual'})
        record['credentials'] = dict(status='entering', uses=[dict(alias='private-alias')])
        path.write_text(json.dumps(record))
        current = self.status()
        self.assertNotIn('result', current)
        self.assertNotIn('private-alias', json.dumps(current))
        for name in ('installed_at', 'app_launched_at', 'artifact_architecture', 'x64_emulated_smoke'):
            self.assertNotIn(name, current['run'])

    def test_status_cannot_promote_a_failed_result_after_completion(self):
        self.fake(result='{"status":"FAIL","summary":"Visible assertion failed"}')
        self.assertEqual(self.launch('--foreground').returncode, 0)
        path = self.output / 'result.json'
        original = path.read_bytes()
        for status in ('FAIL', 'PASS'):
            path.write_text(json.dumps({'status': status, 'summary': 'Replaced'}))
            current = self.status()
            self.assertNotIn('result', current)
            self.assertIn('changed', current['result_error'])
        path.write_bytes(original)
        self.assertEqual(self.status()['result']['status'], 'FAIL')

    def test_refuses_existing_output(self):
        self.output.mkdir()
        marker = self.output / 'keep'
        marker.write_text('existing evidence')
        launched = self.launch()
        self.assertEqual(launched.returncode, 2)
        self.assertEqual(marker.read_text(), 'existing evidence')
        self.assertEqual(list(self.output.iterdir()), [marker])

    def test_dry_run_creates_nothing(self):
        launched = self.launch('--dry-run')
        self.assertEqual(launched.returncode, 0, launched.stderr)
        self.assertEqual(json.loads(launched.stdout)['reasoning'], 'low')
        self.assertFalse(self.output.exists())

    def test_application_failure_is_completed_executor(self):
        self.fake(result='{"status":"FAIL","summary":"Visible assertion failed"}')
        self.assertEqual(self.launch('--foreground').returncode, 0)
        state = self.status()
        self.assertEqual(state['state'], 'completed')
        self.assertEqual(state['result']['status'], 'FAIL')


if __name__ == '__main__':
    unittest.main()

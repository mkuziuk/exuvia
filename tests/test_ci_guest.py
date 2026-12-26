"""Exercise the local CI handoff without starting a guest or contacting GitHub."""

import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tarfile
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "libexec"))
import ci_guest as guest

SHA = "a" * 40


class HostSuiteRunnerTests(unittest.TestCase):
    def test_isolates_homes_and_reports_each_failure(self):
        with tempfile.TemporaryDirectory() as name:
            root = Path(name)
            tests = root / "tests"
            tests.mkdir()
            (tests / "ok.py").write_text("import os\nprint(os.environ['HOME'])\n")
            (tests / "fail.zsh").write_text('print -r -- "$HOME"\nexit 7\n')
            result = subprocess.run(
                [sys.executable, str(guest.ROOT / "tests/run-suites.py"), "ok.py", "fail.zsh"],
                cwd=root, env={**os.environ, "HOME": name}, capture_output=True, text=True,
                timeout=15,
            )
            self.assertEqual(result.returncode, 1)
            self.assertIn("Failed host suites: fail.zsh", result.stderr)
            self.assertIn("exit 7)", result.stdout)
            homes = {Path(p) for p in result.stdout.splitlines() if p.startswith("/")}
            self.assertEqual(len(homes), 2)
            for home in homes:
                self.assertEqual(home.parent, root)
                self.assertFalse(home.exists())


class GuestTests(unittest.TestCase):
    def setUp(self):
        self.commands = []
        self.state = "created"
        self.failures = set()
        self.final_state = "deleted"
        self.transfers = {}
        for name, substitute in (
            ("_source_archive", lambda sha, path: path.write_text(sha)),
            ("_bundle_tools", lambda path, source: path.write_bytes(b"tools")),
        ):
            mock = patch.object(guest, name, side_effect=substitute)
            mock.start()
            self.addCleanup(mock.stop)
        process = patch.object(guest.subprocess, "run", side_effect=self.invoke)
        process.start()
        self.addCleanup(process.stop)

    def invoke(self, command, **options):
        exe, action, flag, run_id, *args = command
        self.assertEqual(exe, str(guest.ROOT / "bin/exuvia"))
        self.assertEqual(flag, "--run-id")
        self.assertTrue(options["check"])
        self.assertNotIn("GH_TOKEN", options["env"])
        self.assertNotIn("SSH_AUTH_SOCK", options["env"])
        self.commands.append((action, run_id, args))
        if action in self.failures or any(script in self.failures for script in args):
            raise subprocess.CalledProcessError(2, command)
        if action == "new-run":
            self.assertEqual(args, ["--repo", str(guest.ROOT), "--platform", "macos"])
        elif action == "up":
            self.state = "running"
        elif action == "push":
            src, dst = args
            self.assertEqual(dst, f"/private/tmp/{run_id}/{Path(src).name}")
            self.transfers[Path(src).name] = Path(src).read_bytes()
        elif action == "status":
            return subprocess.CompletedProcess(command, 0, stdout=json.dumps({
                "run_id": run_id, "status": self.state, "platform": "macos",
                "execution_host": "local", "hypervisor": "tart",
            }))
        elif action in ("down", "cleanup"):
            self.state = self.final_state
        elif action == "exec":
            self.assertEqual(args[0], "--")
        else:
            self.fail(f"unexpected action {action}")

    def actions(self):
        return [action for action, _, _ in self.commands]

    def test_preflight_handoff_and_deletion(self):
        with patch.dict(os.environ, GH_TOKEN="test", SSH_AUTH_SOCK="/invalid"):
            with guest.prepared_guest(SHA, 123) as run_suite:
                self.assertEqual(self.transfers, {"source.tar": SHA.encode(), "tools.tar.gz": b"tools"})
                self.assertIn(guest.PREFLIGHT, self.commands[-1][2])
                self.assertEqual(self.commands[-1][2][-2:],
                                 [hashlib.sha256(data).hexdigest() for data in self.transfers.values()])
                run_suite()
                self.assertIn(guest.SUITE, self.commands[-1][2])
                self.assertIn("tests/run-host-tests.zsh --prebuilt", guest.SUITE)
        self.assertEqual(len({run_id for _, run_id, _ in self.commands}), 1)
        self.assertEqual(self.actions(), ["new-run", "up", "status", "exec", "push",
                                         "push", "exec", "exec", "down", "status"])

    def test_hosted_worker_claims_job_during_preparation(self):
        with guest.prepared_guest(SHA, 123):
            pass
        self.assertFalse(any(guest.SUITE in args for _, _, args in self.commands))
        self.assertEqual(self.actions()[-2:], ["down", "status"])

    def test_rejects_revisions_and_bad_job_ids_before_reserving(self):
        for sha, job in [("HEAD", 123), ("--help", 123), (SHA, "../bad")]:
            with self.assertRaises(ValueError), guest.prepared_guest(sha, job):
                self.fail("unexpected guest")
        self.assertFalse(self.commands)

    def test_busy_or_already_rolled_back_guest_is_never_deleted(self):
        for failure, state in [("new-run", "created"), ("up", "created"), ("up", "deleted")]:
            self.failures, self.state = {failure}, state
            with self.assertRaises(subprocess.CalledProcessError), guest.prepared_guest(SHA, 123):
                self.fail("unexpected guest")
        self.assertNotIn("down", self.actions())
        self.assertNotIn("cleanup", self.actions())

    def test_startup_transfer_preflight_and_suite_failures_clean_up(self):
        for failure in ("up", "push", guest.PREFLIGHT, guest.SUITE):
            self.failures, self.state = {failure}, "starting"
            with self.assertRaises(subprocess.CalledProcessError), guest.prepared_guest(SHA, 123) as run:
                self.assertEqual(failure, guest.SUITE)
                run()
            self.assertEqual(self.actions()[-2:], ["down", "status"])

    def test_interrupted_handoff_retries_failed_teardown(self):
        self.failures.add("down")
        with self.assertRaises(KeyboardInterrupt), guest.prepared_guest(SHA, 123):
            raise KeyboardInterrupt
        self.assertEqual(self.actions()[-3:], ["down", "cleanup", "status"])

    def test_no_pass_without_deletion_proof(self):
        self.final_state = "cleanup_failed"
        with self.assertRaises(RuntimeError), guest.prepared_guest(SHA, 123) as run:
            run()


class PayloadTests(unittest.TestCase):
    def test_bad_digest_aborts_before_extraction(self):
        with tempfile.TemporaryDirectory() as work:
            root = Path(work).resolve()
            for name in ("source.tar", "tools.tar.gz"):
                (root / name).write_bytes(b"altered")
            result = subprocess.run(["/bin/zsh", "-efc", guest.PREFLIGHT, "ci",
                                     work, "a" * 64, "b" * 64], capture_output=True)
            self.assertNotEqual(result.returncode, 0)
            self.assertFalse((root / "source").exists())
            self.assertFalse((root / "tools").exists())

    def test_media_archive_follows_only_referenced_libraries(self):
        with tempfile.TemporaryDirectory() as work:
            root = Path(work).resolve()
            for name in ("bin/ffmpeg", "bin/ffprobe", "lib/a.dylib", "lib/b.dylib", "lib/unused.dylib"):
                path = root / name
                path.parent.mkdir(exist_ok=True)
                path.write_bytes(b"binary")

            def otool(argv, **kwargs):
                dep = "b" if argv[-1].endswith("a.dylib") else "a"
                return f"file:\n\t{root}/lib/{dep}.dylib (compatibility version 1)\n\t/usr/lib/libc.dylib\n"

            bundle = root / "tools.tar.gz"
            binaries = {"exuvia": root / "bin/ffmpeg", "exuvia-tests": root / "bin/ffprobe"}
            with patch.object(guest, "BREW", root), patch.object(subprocess, "check_output", otool), \
                    patch.object(guest, "_controller_files", return_value=binaries):
                guest._bundle_tools(bundle, root / "source.tar")
            with tarfile.open(bundle) as archive:
                self.assertEqual(set(archive.getnames()), {
                    "ffmpeg", "ffprobe", "ffmpeg.bin", "ffprobe.bin", "a.dylib", "b.dylib",
                    "exuvia", "exuvia-tests",
                })
                self.assertTrue(all(entry.isfile() and entry.mode == 0o755 for entry in archive))

    def test_controller_build_consumes_only_transferred_sources(self):
        with tempfile.TemporaryDirectory() as work:
            root = Path(work).resolve()
            source = root / "source.tar"
            script = root / "build-controller.zsh"
            script.write_text("""set -eu
[[ -z ${GH_TOKEN:-} && -z ${SSH_AUTH_SOCK:-} && -z ${RUSTFLAGS:-} ]]
mkdir -p target/release
print -r -- archived > target/release/exuvia
print -r -- tests > target/release/exuvia-tests
""")
            with tarfile.open(source, "w") as archive:
                archive.add(script, arcname="tests/build-controller.zsh")
            script.write_text("exit 1")
            with patch.dict(os.environ, GH_TOKEN="test", SSH_AUTH_SOCK="/invalid", RUSTFLAGS="bad"):
                binaries = guest._controller_files(source)
            self.assertEqual({name: path.read_text().strip() for name, path in binaries.items()},
                             {"exuvia": "archived", "exuvia-tests": "tests"})


if __name__ == "__main__":
    unittest.main()

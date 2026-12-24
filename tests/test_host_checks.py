"""Exercise the hosted/local handoff without GitHub or a VM."""
import contextlib
import io
from pathlib import Path
import subprocess
import sys
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "libexec"))
import host_checks as ci

SHA = "a" * 40


class TransportTests(unittest.TestCase):
    def setUp(self):
        stack = contextlib.ExitStack()
        self.addCleanup(stack.close)
        stack.enter_context(contextlib.redirect_stderr(io.StringIO()))
        self.sleep = stack.enter_context(patch.object(ci.time, "sleep"))
        self.send = stack.enter_context(patch.object(ci.subprocess, "run"))
        self.timeout = subprocess.CalledProcessError(1, ["gh"], stderr="net/http: TLS handshake timeout")

    def test_interrupted_reads_recover(self):
        self.send.side_effect = [self.timeout, subprocess.TimeoutExpired(["gh"], 30),
                                 subprocess.CompletedProcess(["gh"], 0, stdout='{"id": 20}')]
        self.assertEqual(ci.api("actions/jobs/20"), {"id": 20})
        self.assertEqual([call.args[0] for call in self.sleep.call_args_list], [2, 4])

    def test_read_retries_are_bounded(self):
        self.send.side_effect = subprocess.CalledProcessError(1, ["gh"], stderr="gh: Bad Gateway (HTTP 502)")
        with self.assertRaises(subprocess.CalledProcessError):
            ci.api("actions/jobs/20")
        self.assertEqual(self.send.call_count, 3)

    def test_permission_errors_stop_immediately(self):
        self.send.side_effect = subprocess.CalledProcessError(1, ["gh"], stderr="gh: Forbidden (HTTP 403)")
        with self.assertRaises(subprocess.CalledProcessError):
            ci.api("user")
        self.send.assert_called_once()

    def test_ambiguous_writes_are_never_retried(self):
        self.send.side_effect = self.timeout
        for path in ("actions/runs/10/cancel", f"statuses/{SHA}", "actions/workflows/host-tests.yml/dispatches"):
            self.send.reset_mock()
            with self.assertRaises(subprocess.CalledProcessError):
                ci.api(path, {})
            self.send.assert_called_once()
        self.sleep.assert_not_called()


class HandoffTests(unittest.TestCase):
    def setUp(self):
        self.head = SHA
        self.run = dict(id=10, path=".github/workflows/host-tests.yml", event="push",
                        actor={"id": ci.OWNER_ID}, head_branch="main", head_sha=SHA,
                        repository={"id": ci.REPO_ID}, head_repository={"id": ci.REPO_ID},
                        run_attempt=1, status="queued", conclusion=None)
        self.job = dict(id=20, run_id=10, name="host", head_sha=SHA, run_attempt=1,
                        labels=["macos-26"], runner_id=0, runner_name="", steps=[],
                        created_at="2026-01-01T00:00:00Z", status="queued", conclusion=None,
                        html_url="https://github.com/mkuziuk/exuvia/actions/runs/10/job/20")
        self.notes, self.events, self.statuses = [], [], []
        self.after_setup = self.after_cancel = self.on_wait = lambda: None
        self.failure = None
        stack = contextlib.ExitStack()
        self.addCleanup(stack.close)
        stack.enter_context(contextlib.redirect_stdout(io.StringIO()))
        stack.enter_context(patch.object(ci, "api", self.api))
        stack.enter_context(patch.object(ci.time, "sleep", self.sleep))
        self.now = stack.enter_context(patch.object(ci.time, "time", return_value=1767225720))

    def sleep(self, seconds):
        self.events.append(seconds)
        self.assertLess(len(self.events), 20)
        self.now.return_value += seconds
        self.on_wait()

    def complete(self, outcome, job=None):
        self.run.update(status="completed", conclusion=outcome)
        self.job.update(status="completed", conclusion=job or outcome)

    def api(self, path, body=None):
        if body is None:
            return {
                "git/ref/heads/main": {"object": {"sha": self.head}},
                "actions/runs/10": self.run,
                "actions/runs/10/attempts/1/jobs": {"jobs": [self.job]},
                "actions/jobs/20": self.job,
                "check-runs/20/annotations": self.notes,
                f"commits/{SHA}/statuses?per_page=100": self.statuses,
            }[path]
        if path == "actions/runs/10/cancel":
            self.events.append("cancel")
            self.complete("cancelled")
            self.after_cancel()
        elif path == f"statuses/{SHA}":
            self.events.append(body["state"])
            self.statuses.insert(0, dict(body, creator={"id": ci.OWNER_ID}))
        else:
            self.assertEqual(path, "actions/workflows/host-tests.yml/dispatches")
            self.assertEqual(body, {"ref": "main", "inputs": {"local_job": "20"}})
            self.events.append("verify")
        return {}

    def record(self, action):
        self.events.append(action)
        if self.failure == action:
            raise RuntimeError(action)

    @contextlib.contextmanager
    def prepare(self, sha, job_id):
        self.assertEqual((sha, job_id), (SHA, 20))
        try:
            self.record("setup")
            self.after_setup()
            yield lambda: self.record("suite")
        finally:
            self.record("cleanup")

    def check(self):
        ci.check(SHA, 10, 120, self.prepare)

    def test_wait_then_pass_only_after_cleanup(self):
        self.now.return_value -= 1
        self.check()
        self.assertEqual(self.events, [8, "setup", "cancel", "pending", "suite",
                                      "cleanup", "success", "verify"])
        ci.verify_result(SHA, 20)

    def test_hosted_success_never_runs_locally(self):
        self.complete("success")
        self.check()
        self.assertEqual(self.events, [])

    def test_assignment_during_preparation_keeps_hosted_run(self):
        self.after_setup = lambda: self.job.update(status="in_progress", runner_id=88)
        self.on_wait = lambda: self.complete("success")
        self.check()
        self.assertEqual(self.events, ["setup", "cleanup", 8])

    def test_unavailable_guest_preserves_hosted_queue(self):
        self.failure = "setup"
        with self.assertRaises(RuntimeError):
            self.check()
        self.assertEqual(self.events, ["setup", "cleanup"])

    def test_late_assignment_blocks_local_work(self):
        self.after_cancel = lambda: self.job.update(steps=[{"name": "Checkout"}])
        with self.assertRaises(ci.Blocked):
            self.check()
        self.assertEqual(self.events, ["setup", "cancel", "cleanup"])

    def test_completed_capacity_failure_requires_explicit_annotation(self):
        self.complete("failure", "cancelled")
        with self.assertRaises(ci.Blocked):
            self.check()
        self.notes.append({"message": ci.CAPACITY})
        self.check()
        self.assertEqual(self.events, ["setup", "pending", "suite", "cleanup", "success", "verify"])
        ci.verify_result(SHA, 20)

    def test_manual_cancellation_or_failed_tests_block_local_work(self):
        for conclusion in ("cancelled", "failure"):
            self.complete(conclusion)
            with self.assertRaises(ci.Blocked):
                self.check()
        self.assertFalse(self.events)

    def test_assigned_runner_precludes_capacity_fallback(self):
        self.job.update(runner_id=23)
        self.on_wait = lambda: self.complete("failure", "cancelled")
        self.notes.append({"message": ci.CAPACITY})
        with self.assertRaises(ci.Blocked):
            self.check()
        self.assertEqual(self.events, [8])

    def test_stale_head_never_cancels(self):
        self.after_setup = lambda: setattr(self, "head", "b" * 40)
        with self.assertRaises(ci.Blocked):
            self.check()
        self.assertEqual(self.events, ["setup", "cleanup"])

    def test_other_sources_are_rejected(self):
        for target, key, value in [(self.run, "actor", {"id": 4}), (self.run, "event", "pull_request"),
                                   (self.run, "head_repository", {"id": 4}), (self.run, "head_sha", "b"*40),
                                   (self.job, "run_attempt", 2), (self.job, "labels", ["self-hosted"])]:
            with patch.dict(target, {key: value}), self.assertRaises(ci.Blocked):
                self.check()
        self.assertFalse(self.events)

    def test_suite_failure_is_reported(self):
        self.failure = "suite"
        with self.assertRaises(RuntimeError):
            self.check()
        self.assertEqual(self.events[-3:], ["suite", "cleanup", "failure"])

    def test_failed_cleanup_cannot_pass(self):
        self.failure = "cleanup"
        with self.assertRaises(RuntimeError):
            self.check()
        self.assertEqual(self.events[-3:], ["suite", "cleanup", "failure"])

    def test_verifier_rejects_stale_untrusted_or_unrelated_results(self):
        self.check()
        for change in ({"state": "failure"}, {"creator": {"id": 1}}, {"target_url": "elsewhere"}):
            self.statuses.insert(0, {**self.statuses[-2], **change})
            with self.assertRaises(ci.Blocked):
                ci.verify_result(SHA, 20)
        self.job.update(runner_name="hosted")
        with self.assertRaisesRegex(ci.Blocked, "unassigned"):
            ci.verify_result(SHA, 20)


if __name__ == "__main__":
    unittest.main()

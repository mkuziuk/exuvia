"""Exercise recorder shutdown with isolated processes. No real guest or keys."""

import fcntl
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import unittest
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "libexec"))
import video


class RecorderLifetime(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.directory = self.root / ".video"
        self.directory.mkdir()
        self.movie = self.root / "recording.mp4"

    def wait_for(self, marker):
        deadline = time.monotonic() + 5
        while not marker.exists() and time.monotonic() < deadline:
            time.sleep(0.01)
        self.assertTrue(marker.exists(), marker)

    def test_only_exact_unused_policy_allows_capture_or_publication(self):
        state = self.root / "state.json"
        (self.root / "evidence").mkdir()
        record = dict(result_dir=str(self.root.resolve()), run_id=self.root.name, status="running",
                      platform="linux", execution_host="local", hypervisor="tart",
                      video={"status": "requested"})
        with mock.patch.object(video, "start", return_value={}) as start, \
                mock.patch.object(video, "stop", return_value={}) as stop, \
                mock.patch.object(video, "verify_saved") as verify, mock.patch("builtins.print"):
            for policy in [None, False, [], "unused", {}, {"status": "unknown"},
                           {"status": "unused", "uses": []}, {"status": "omitted"},
                           {"status": "pending"}, {"status": "cleared"}]:
                with self.subTest(policy=policy):
                    state.write_text(json.dumps(dict(record, credentials=policy)))
                    with self.assertRaises(video.RecordingError):
                        video.control("start", state, [])
                    with self.assertRaises(video.RecordingError):
                        video.control("check", state, [])
                    stop.reset_mock()
                    video.control("stop", state, [])
                    stop.assert_called_once_with(mock.ANY, mock.ANY, True)
            for suffix in ["", ', "credentials":{"status":"pending","status":"unused"}',
                           ', "credentials":null, "credentials":{"status":"unused"}']:
                state.write_text(json.dumps(record)[:-1] + suffix + "}")
                with self.assertRaises(video.RecordingError):
                    video.control("start", state, [])
            start.assert_not_called()
            verify.assert_not_called()
            state.write_text(json.dumps(dict(record, credentials={"status": "unused"})))
            video.control("start", state, [])
            start.assert_called_once()
            stop.reset_mock()
            video.control("stop", state, [])
            stop.assert_called_once_with(mock.ANY, mock.ANY, False)

    def test_disconnect_immediately_after_last_frame_is_not_a_clean_stop(self):
        command = [sys.executable, "-c", (
            'import sys; sys.stdin.readline(); sys.stdout.buffer.write(bytes.fromhex("ffd8ffd9")); sys.exit(255)'
        )]
        with (self.directory / "lock").open("xb") as lock:
            source = video.ssh_frames(command, lock.fileno())
            self.assertEqual(next(source), b"\xff\xd8\xff\xd9")
            with self.assertRaises(ValueError):
                source.close()

    def test_interruption_without_a_diagnostic_cannot_certify_shutdown(self):
        # KeyboardInterrupt bypasses the normal Exception diagnostic handler.
        # The lifetime lock can be free even though capture never acknowledged.
        with (self.directory / "lock").open("xb") as lock, \
                mock.patch.object(video, "encode", side_effect=KeyboardInterrupt):
            with self.assertRaises(KeyboardInterrupt):
                video.worker(self.directory, "linux", lock.fileno(), [])
        self.assertFalse((self.directory / "failure.json").exists())
        self.assertFalse((self.directory / "stopped").exists())
        with self.assertRaises(ValueError):
            video.stop(self.directory, self.movie, True)

    def test_windows_frame_boundaries_and_limits(self):
        # A JPEG may contain an embedded preview. The transport must consume
        # the complete advertised frame, even when an inner EOI ends a read.
        frame = b"\xff\xd8" + b"x" * 65532 + b"\xff\xd9" + b"tail\xff\xd9"
        packet = b"F" + len(frame).to_bytes(4, "little") + frame
        with tempfile.TemporaryFile() as output:
            output.write(packet * 2)
            output.seek(0)
            source = mock.Mock(stdout=output)
            for _ in range(2):
                self.assertEqual(video.windows_frame(source, time.monotonic() + 1), frame)
        for invalid in [b"X", b"F\x04", b"F\x00\x00\x00\x00", b"F\xff\xff\xff\xff",
                        b"F\x04\x00\x00\x00ab", b"F\x04\x00\x00\x00abcd"]:
            with self.subTest(packet=invalid), tempfile.TemporaryFile() as output:
                output.write(invalid)
                output.seek(0)
                with self.assertRaises(video.RecordingError):
                    video.windows_frame(mock.Mock(stdout=output), time.monotonic() + 1)

    def test_windows_stop_drains_inflight_frames_and_requires_ack_at_frame_boundary(self):
        frame = b"\xff\xd8\x00\xff\xd9"
        packet = b"F" + len(frame).to_bytes(4, "little") + frame
        for reply, code in [(packet * 2 + b"\0", 0), (packet, 0), (packet[:-2] + b"\0", 0),
                            (b"X\0", 0), (b"\0", 1)]:
            with self.subTest(reply=reply, code=code), tempfile.TemporaryFile() as lock:
                command = [sys.executable, "-c", f"""
import sys, time
from pathlib import Path
action, token = sys.argv[-1].split(' -Command ')[1].split(' -VideoId ')
signal = Path(sys.argv[1]) / token
if action == 'exuvia-video-stop':
    signal.touch()
    sys.exit({code})
assert action == 'exuvia-video' and sys.stdin.buffer.read() == b''
out = sys.stdout.buffer
out.write(b"V" + (4242).to_bytes(4, "little"))
out.write({packet!r})
out.flush()
deadline = time.monotonic() + 3
while not signal.exists() and time.monotonic() < deadline:
    time.sleep(0.01)
assert signal.exists()
out.write({reply!r})
""", self.root, "bridge -Command exuvia-video"]
                source = video.ssh_frames(command, lock.fileno(), windows=True, directory=self.directory)
                self.assertEqual(next(source), frame)
                session = json.loads((self.directory / "console").read_text())
                self.assertEqual(session["pid"], 4242)
                self.assertRegex(session["id"], "^[a-f0-9]{32}$")
                if reply == packet * 2 + b"\0":
                    source.close()
                else:
                    with self.assertRaises(video.RecordingError):
                        source.close()
                self.assertFalse((self.directory / "console").exists())

    def test_rejects_unverified_console_before_accepting_frames(self):
        for header in (b"F" + bytes(4), b"V" + bytes(4), b"V" + b"\xff" * 4):
            with self.subTest(header=header), tempfile.TemporaryFile() as lock:
                cmd = [sys.executable, "-c", f"import sys; sys.stdout.buffer.write({header!r})",
                       "bridge -Command exuvia-video"]
                frames = video.ssh_frames(cmd, lock.fileno(), windows=True, directory=self.directory)
                with self.assertRaisesRegex(video.RecordingError, "ssh-console-invalid"):
                    next(frames)
                self.assertFalse((self.directory / "console").exists())

    def test_killing_worker_does_not_authorize_credentials_during_a_capture(self):
        # The stand-in for ssh can finish a frame after its parent exits.
        # It holds the recording lock itself until it can no longer write.
        capture = self.root / "capture.py"
        capture.write_text("""
import sys, time
from pathlib import Path
control = Path(__file__).parent / '.video'
(control / 'started').touch()
deadline = time.monotonic() + 5
while time.monotonic() < deadline and not (control / 'release').exists():
    time.sleep(0.01)
(control / 'done').touch()
""")
        path = self.directory / "lock"
        with path.open("xb") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            child = subprocess.Popen(
                [sys.executable, video.__file__, "worker", self.directory, "windows",
                 str(lock.fileno()), sys.executable, capture, "bridge -Command exuvia-video"],
                pass_fds=(lock.fileno(),), stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )
        try:
            self.wait_for(self.directory / "started")
            child.kill()
            child.wait(timeout=5)
            with path.open("rb+") as observer, self.assertRaises(BlockingIOError):
                fcntl.flock(observer, fcntl.LOCK_EX | fcntl.LOCK_NB)
        finally:
            video.close_process(child)
            (self.directory / "release").touch()
        self.wait_for(self.directory / "done")
        with self.assertRaises(ValueError):
            video.stop(self.directory, self.movie, True)
        self.assertFalse(self.movie.exists())


if __name__ == "__main__":
    unittest.main()

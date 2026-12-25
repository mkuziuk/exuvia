#!/usr/bin/env python3
"""A run-owned, silent guest recorder. Only the controlling CLI updates state."""

import fcntl
import hashlib
import json
import os
from pathlib import Path
import secrets
import select
import shlex
import stat
import subprocess as sp
import sys
import time

FFMPEG = os.environ.get("EXUVIA_FFMPEG_BIN", "ffmpeg")
FFPROBE = os.environ.get("EXUVIA_FFPROBE_BIN", "ffprobe")
MOVIE = "evidence/recording.mp4"
MAX_FRAME = 16 * 1024 * 1024
MAX_BYTES = 2 * 1024**3
MAX_SECONDS = 7200
FRAME_TIMEOUT = 12

# One key-only SSH stream carries all frames. macOS and Linux respond to
# individual requests. The Windows console bridge paces its own stream.
LINUX_CAPTURE = """
import sys
import gi
gi.require_version("Gdk", "3.0")
from gi.repository import Gdk
root = Gdk.get_default_root_window()
for request in sys.stdin.buffer:
    if request == b"stop\\n":
        sys.stdout.buffer.write(b"\\0")
        sys.stdout.buffer.flush()
        sys.exit(0)
    if request != b"frame\\n":
        sys.exit(1)
    pixels = Gdk.pixbuf_get_from_window(root, 0, 0, root.get_width(), root.get_height())
    ok, frame = pixels.save_to_bufferv("jpeg", ["quality"], ["85"])
    if not ok:
        sys.exit(1)
    sys.stdout.buffer.write(frame)
    sys.stdout.buffer.flush()
"""
MAC_CAPTURE = """
while IFS= read -r request; do
    if [ "$request" = stop ]; then printf '\\000'; exit 0; fi
    [ "$request" = frame ] || exit 1
    /usr/bin/env "PEEKABOO_BRIDGE_SOCKET=$2" "$1" image --mode screen --screen-index 0 \
        --format jpg --path - --bridge-socket "$2" </dev/null || exit 1
done
"""


class RecordingError(ValueError):
    """Only fixed, recorder-owned reason codes may leave the media process."""


def require(condition, reason="unverified-recording"):
    if not condition:
        raise RecordingError(reason)


def unique_fields(pairs):
    fields = dict(pairs)
    require(len(fields) == len(pairs))
    return fields


def read_metadata(path):
    # Recovery can encounter a malformed control file. Never wait for a
    # writer, follow a link, or allocate an unbounded JSON document.
    with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), "rb") as stream:
        require(stat.S_ISREG(os.fstat(stream.fileno()).st_mode))
        data = stream.read(16385)
        require(len(data) <= 16384)
        return json.loads(data, object_pairs_hook=unique_fields)


def close_process(process):
    if process.poll() is None:
        process.terminate()
        try:
            process.wait(2)
        except sp.TimeoutExpired:
            process.kill()
            process.wait()


def read_chunk(source, size, deadline, stage, received):
    remaining = deadline - time.monotonic()
    require(remaining > 0 and select.select([source.stdout], [], [], remaining)[0],
            f"ssh-{stage}-timeout-after-{received}-bytes")
    chunk = os.read(source.stdout.fileno(), min(size, 65536))
    if not chunk:
        raise RecordingError(f"ssh-disconnected-exit-{source.wait(3)}")
    return chunk


def read_exact(source, size, deadline, stage):
    data = bytearray()
    while len(data) < size:
        data.extend(read_chunk(source, size - len(data), deadline, stage, len(data)))
    return data


def windows_frame(source, deadline, stopping=False):
    # Keep the interactive pipe's bounded byte count across Windows OpenSSH.
    tag = read_exact(source, 1, deadline, "stop" if stopping else "frame")
    if stopping and tag == b"\0":
        return None
    require(tag == b"F", "ssh-frame-invalid")
    size = int.from_bytes(read_exact(source, 4, deadline, "capture"), "little")
    require(4 <= size <= 4 * 1024**2, "ssh-frame-size")
    frame = read_exact(source, size, deadline, "payload")
    require(frame.startswith(b"\xff\xd8") and frame.endswith(b"\xff\xd9"), "ssh-frame-format")
    return frame


def stop_windows(source, command, lock):
    # Windows OpenSSH does not reliably forward stdin after capture starts.
    # Signal the verified bridge out of band and keep draining complete frames
    # until the console process acknowledges the stop on the original stream.
    with sp.Popen(command, stdin=sp.DEVNULL, stdout=sp.DEVNULL, pass_fds=(lock,)) as signal:
        try:
            deadline = time.monotonic() + 10
            while windows_frame(source, deadline, stopping=True) is not None:
                require(signal.poll() in (None, 0), "ssh-stop-command")
            require(signal.wait(3) == 0, "ssh-stop-command")
        finally:
            close_process(signal)


def ssh_frames(command, lock, windows=False, directory=None):
    if windows:
        require(command[-1].endswith(" -Command exuvia-video"))
        session_id = secrets.token_hex(16)
        suffix = " -VideoId " + session_id
        stop_command = [*command[:-1], command[-1] + "-stop" + suffix]
        command = [*command[:-1], command[-1] + suffix]
    with sp.Popen(command, stdin=sp.DEVNULL if windows else sp.PIPE,
                  stdout=sp.PIPE, bufsize=0, pass_fds=(lock,)) as source:
        received = 0
        console_path = None
        try:
            if windows:
                # The verified guest client has checked the console pipe's
                # owner. Bind UI requests to that same process for this run.
                header = read_exact(source, 5, time.monotonic() + FRAME_TIMEOUT, "console")
                pid = int.from_bytes(header[1:], "little")
                require(header[0:1] == b"V" and 0 < pid < 2**31, "ssh-console-invalid")
                if directory is not None:
                    with (directory / "console").open("x") as console:
                        console_path = directory / "console"
                        json.dump({"id": session_id, "pid": pid}, console)
            while True:
                deadline = time.monotonic() + FRAME_TIMEOUT
                if windows:
                    frame = windows_frame(source, deadline)
                else:
                    source.stdin.write(b"frame\n")
                    frame = bytearray()
                    while not frame.endswith(b"\xff\xd9"):
                        chunk = read_chunk(source, 65536, deadline, "frame", len(frame))
                        require(len(frame) + len(chunk) <= MAX_FRAME, "ssh-frame-oversize")
                        frame.extend(chunk)
                        require(len(frame) < 2 or frame.startswith(b"\xff\xd8"), "ssh-frame-format")
                received += 1
                yield frame
        except RecordingError as error:
            error.frames_received = received
            raise
        except GeneratorExit:
            # Require a positive acknowledgement *and* clean SSH exit.
            # EOF without confirmation is insufficient for credential entry.
            if windows:
                stop_windows(source, stop_command, lock)
            else:
                try:
                    source.stdin.write(b"stop\n")
                except BrokenPipeError as error:
                    raise RecordingError("ssh-stop-unconfirmed") from error
                source.stdin.close()
                require(select.select([source.stdout], [], [], 3)[0], "ssh-stop-timeout")
                require(source.stdout.read(1) == b"\0", "ssh-stop-unconfirmed")
            code = source.wait(3)
            require(code == 0, f"ssh-disconnected-exit-{code}")
        finally:
            close_process(source)
            if console_path is not None:
                console_path.unlink(missing_ok=True)


def write_frame(encoder, frame):
    data = memoryview(frame)
    deadline = time.monotonic() + FRAME_TIMEOUT
    while data:
        remaining = deadline - time.monotonic()
        require(remaining > 0 and select.select([], [encoder.stdin], [], remaining)[1], "encoder-stalled")
        try:
            data = data[os.write(encoder.stdin.fileno(), data):]
        except BlockingIOError:
            continue


def encode(directory, platform, source, lock):
    fps = {"linux": 8, "windows": 8, "macos": 3}[platform]
    partial = directory / "partial.mp4"
    inputs = [FFMPEG, "-hide_banner", "-nostdin", "-loglevel", "error", "-xerror",
              "-f", "image2pipe", "-framerate", str(fps), "-c:v", "mjpeg", "-i", "pipe:0"]
    previous = next(source)
    # A transport returning arbitrary bytes must not pass the readiness gate.
    decoded = sp.run([*inputs, "-frames:v", "1", "-f", "null", "-"], input=previous,
                     timeout=5, pass_fds=(lock,))
    require(decoded.returncode == 0, "first-frame-decode")
    command = [*inputs, "-an", "-vf", "scale=trunc(iw/2)*2:trunc(ih/2)*2",
               "-pix_fmt", "yuv420p", "-c:v", "libx264", "-threads", "2",
               "-preset", "veryfast", "-crf", "20", "-movflags", "+faststart", "-n", partial]
    with sp.Popen(command, stdin=sp.PIPE, bufsize=0, pass_fds=(lock,)) as encoder:
        try:
            os.set_blocking(encoder.stdin.fileno(), False)
            start = time.monotonic()
            write_frame(encoder, previous)
            count = 1
            (directory / "ready").touch(exist_ok=False)
            while not (directory / "stop").exists():
                time.sleep(max(0, start + count / fps - time.monotonic()))
                if (directory / "stop").exists():
                    break
                frame = next(source)
                elapsed = time.monotonic() - start
                require(elapsed < MAX_SECONDS and (not partial.exists() or partial.stat().st_size < MAX_BYTES))
                # Hold the last known screen across a slow capture. Never
                # backdate a newly observed state into the preceding gap.
                while count < int(elapsed * fps):
                    if (directory / "discard").exists():
                        return 0
                    write_frame(encoder, previous)
                    count += 1
                write_frame(encoder, frame)
                previous = frame
                count += 1
            encoder.stdin.close()
            require(encoder.wait(10) == 0, "encoding")
        finally:
            close_process(encoder)
    return count


def movie_digest(movie):
    sha = hashlib.sha256()
    with os.fdopen(os.open(movie, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), "rb") as stream:
        require(stat.S_ISREG(os.fstat(stream.fileno()).st_mode))
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            sha.update(chunk)
    return sha.hexdigest()


def probe(movie):
    info = movie.lstat()
    require(stat.S_ISREG(info.st_mode) and 0 < info.st_size <= MAX_BYTES)
    output = sp.run([FFPROBE, "-v", "error", "-show_entries",
                     "stream=codec_type,codec_name,width,height,nb_frames,duration",
                     "-of", "json", movie], timeout=5, check=True, capture_output=True)
    require(not output.stderr)
    stream, = json.loads(output.stdout)["streams"]
    require(stream["codec_type"] == "video" and stream["codec_name"] == "h264")
    require(stream["width"] > 0 and stream["height"] > 0 and float(stream["duration"]) > 0)
    return dict(status="saved", path=MOVIE, bytes=info.st_size, sha256=movie_digest(movie),
                frames=int(stream["nb_frames"]),
                duration_seconds=float(stream["duration"]), width=stream["width"], height=stream["height"])


def verify_saved(movie, metadata):
    info = movie.lstat()
    require(stat.S_ISREG(info.st_mode) and 0 < info.st_size <= MAX_BYTES)
    require(metadata["status"] == "saved" and metadata["path"] == MOVIE)
    require(metadata["bytes"] == info.st_size and metadata["sha256"] == movie_digest(movie))


def worker(directory, platform, lock, command):
    source = ssh_frames(command, lock, windows=platform == "windows", directory=directory)
    partial = directory / "partial.mp4"
    try:
        try:
            count = encode(directory, platform, source, lock)
        finally:
            source.close()
        # A positive marker requires both normal encoder shutdown and an
        # acknowledged guest stop. Interrupts and a missing diagnostic must
        # never be mistaken for permission to retrieve a credential.
        (directory / "stopped").touch(exist_ok=False)
        if (directory / "discard").exists():
            return
        metadata = probe(partial)
        require(metadata["frames"] == count)
        with (directory / "complete").open("x") as receipt:
            json.dump(metadata, receipt)
    except Exception as error:
        # Detached workers have no terminal. Store a short diagnostic without
        # any command lines, guest output, paths, or captured image data.
        reason = str(error) if isinstance(error, RecordingError) else type(error).__name__
        if isinstance(error, OSError):
            reason += f"-errno-{error.errno}"
        with (directory / "failure.json").open("x") as diagnostic:
            json.dump({"platform": platform, "reason": reason,
                       "frames_received": getattr(error, "frames_received", None),
                       "first_frame": (directory / "ready").exists()}, diagnostic)
        raise
    finally:
        if not (directory / "complete").exists():
            partial.unlink(missing_ok=True)


def start(directory, platform, args):
    if platform == "linux":
        command = [*args, shlex.join(["/usr/bin/env", "DISPLAY=:0", "XAUTHORITY=/home/admin/.Xauthority",
                                      "/usr/bin/python3", "-u", "-c", LINUX_CAPTURE, "exuvia-video"])]
    elif platform == "macos":
        command = [*args[:-2], shlex.join(["/bin/sh", "-c", MAC_CAPTURE, "exuvia-video", *args[-2:]])]
    else:
        require(platform == "windows" and args and args[-1].endswith(" -Command exuvia-video"))
        command = args
    directory.mkdir(mode=0o700)
    # Hold the lifetime lock across exec. Stop never reads a PID or signals a
    # process found in run metadata. A missing worker cannot certify a movie.
    with (directory / "lock").open("xb") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        child = sp.Popen([sys.executable, __file__, "worker", directory, platform, str(lock.fileno()), *command],
                         pass_fds=(lock.fileno(),), start_new_session=True,
                         stdin=sp.DEVNULL, stdout=sp.DEVNULL, stderr=sp.DEVNULL)
    deadline = time.monotonic() + FRAME_TIMEOUT + 8
    try:
        while child.poll() is None and time.monotonic() < deadline:
            if (directory / "ready").exists():
                metadata = {"status": "recording"}
                if platform == "windows":
                    metadata["console"] = read_metadata(directory / "console")
                return metadata
            time.sleep(0.05)
        raise ValueError("recorder did not become ready")
    except BaseException:
        (directory / "stop").touch()
        raise


def stop(directory, movie, discard):
    require(directory.is_dir() and not directory.is_symlink())
    if discard:
        (directory / "discard").touch()
    (directory / "stop").touch()
    # An outstanding frame, encoder flush and both SSH exits are bounded.
    deadline = time.monotonic() + FRAME_TIMEOUT + 30
    with os.fdopen(os.open(directory / "lock", os.O_RDWR | os.O_NOFOLLOW), "rb+") as lock:
        while True:
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                break
            except BlockingIOError:
                require(time.monotonic() < deadline)
                time.sleep(0.05)
        partial = directory / "partial.mp4"
        stopped = directory / "stopped"
        require(stopped.is_file() and not stopped.is_symlink(), "capture-unconfirmed")
        if discard:
            require(not os.path.lexists(movie))
            for name in ("partial.mp4", "frame.png", "complete"):
                (directory / name).unlink(missing_ok=True)
            require(not (directory / "failure.json").exists(), "capture-unconfirmed")
            return {"status": "omitted"}
        require(not (directory / "discard").exists())
        metadata = read_metadata(directory / "complete")
        if partial.exists():
            verify_saved(partial, metadata)
            # Never overwrite existing evidence, even on an interrupted retry.
            if not os.path.lexists(movie):
                os.link(partial, movie)
            require(not movie.is_symlink() and movie.samefile(partial))
            partial.unlink()
        else:
            verify_saved(movie, metadata)
        return metadata


def control(action, state_path, args):
    state = json.loads(state_path.read_text(), object_pairs_hook=unique_fields)
    result = Path(state["result_dir"])
    movie = result / MOVIE
    require(result.name == state_path.parent.name == state["run_id"])
    require(result.is_absolute() and movie.parent.resolve(strict=True) == movie.parent)
    directory = result / ".video"
    video = state["video"]
    credentials = state.get("credentials")
    unused = credentials == {"status": "unused"}
    if action == "start":
        require(state["status"] == "running" and unused)
        require(video == {"status": "requested"} and not os.path.lexists(movie))
        require(state["execution_host"] == "local" and state["hypervisor"] in ("tart", "fusion"))
        print(json.dumps(start(directory, state["platform"], args)))
        return
    # Discard must still work during ownership-only cleanup of damaged state.
    if action == "discard":
        print(json.dumps(stop(directory, movie, True)))
    elif action == "stop" and video.get("status") in ("requested", "recording", "failed"):
        print(json.dumps(stop(directory, movie, not unused)))
    else:
        require(action in ("check", "stop"))
        if unused:
            verify_saved(movie, video)
        else:
            require(isinstance(credentials, dict) and credentials.get("status") in
                    ("omitted", "entering", "pending", "clearing", "cleared", "unsafe"))
            require(video == {"status": "omitted"} and not os.path.lexists(movie))
            require(directory.is_dir() and not directory.is_symlink())
            require(all(stat.S_ISREG((directory / name).lstat().st_mode) for name in ("stopped", "discard")))
            require(all(not os.path.lexists(directory / name)
                        for name in ("partial.mp4", "frame.png", "complete", "failure.json")))
        print(json.dumps(video))


if __name__ == "__main__":
    os.umask(0o077)
    try:
        if sys.argv[1] == "worker":
            worker(Path(sys.argv[2]), sys.argv[3], int(sys.argv[4]), sys.argv[5:])
        else:
            control(sys.argv[1], Path(sys.argv[2]), sys.argv[3:])
    except (OSError, KeyError, TypeError, ValueError, sp.SubprocessError, StopIteration):
        sys.exit(2)

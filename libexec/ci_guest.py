"""Run one committed set of host checks inside a disposable local Mac."""

import hashlib
import io
import json
import os
from contextlib import contextmanager
from pathlib import Path
import re
import subprocess
import tarfile
import tempfile
import uuid


ROOT = Path(__file__).resolve().parents[1]
BREW = Path("/opt/homebrew")
PROGRAMS = ("ffmpeg", "ffprobe")

# run-host-tests.zsh clears the environment for every test. Set dyld's search
# path only in the two wrappers, immediately before executing the media tools.
WRAPPER = b'''#!/bin/sh
export DYLD_LIBRARY_PATH="${0%/*}"
exec "$0.bin" "$@"
'''


def _media_files():
    pending = [BREW / "bin" / name for name in PROGRAMS]
    files = {}
    while pending:
        path = pending.pop()
        resolved = path.resolve(strict=True)
        if not resolved.is_relative_to(BREW) or not resolved.is_file():
            raise RuntimeError(f"Unexpected media dependency: {path}")
        name = path.name
        if name in files:
            if files[name] != resolved:
                raise RuntimeError(f"Ambiguous media library: {name}")
            continue
        files[name] = resolved
        listing = subprocess.check_output(["/usr/bin/otool", "-L", str(resolved)], text=True)
        for line in listing.splitlines()[1:]:
            dep = line.strip().split(" (compatibility version ", 1)[0]
            if dep.startswith(("/usr/lib/", "/System/Library/")):
                continue
            if not dep.startswith(f"{BREW}/") or not dep.endswith(".dylib"):
                raise RuntimeError(f"Unsupported media dependency: {dep}")
            pending.append(Path(dep))
    return files


def _host_environment():
    # Keep GitHub credentials, SSH agents and caller overrides out of builds
    # and guest operations.
    return {key: os.environ[key] for key in ("HOME", "PATH", "LANG", "TMPDIR") if key in os.environ}


def _controller_files(source):
    # The caller admits only a reviewed owner push. Build the exact archive
    # being transferred, independently of any existing local target directory.
    build = source.parent / "build"
    build.mkdir()
    subprocess.run(["/usr/bin/tar", "-xf", str(source), "-C", str(build)], check=True)
    subprocess.run(["/bin/zsh", "tests/build-controller.zsh"], cwd=build, env=_host_environment(),
                   check=True, stdin=subprocess.DEVNULL)
    return {name: build / "target/release" / name for name in ("exuvia", "exuvia-tests")}


def _bundle_tools(destination, source):
    # Ship file contents under the install names dyld expects. Do not copy
    # symlinks, Homebrew directories, extended attributes or host ownership.
    with tarfile.open(destination, "w:gz", compresslevel=1) as archive:
        for name, path in {**_media_files(), **_controller_files(source)}.items():
            if name in PROGRAMS:
                wrapper = tarfile.TarInfo(name)
                wrapper.size, wrapper.mode = len(WRAPPER), 0o755
                archive.addfile(wrapper, io.BytesIO(WRAPPER))
                name += ".bin"
            entry = tarfile.TarInfo(name)
            entry.size, entry.mode = path.stat().st_size, 0o755
            with path.open("rb") as stream:
                archive.addfile(entry, stream)


def _source_archive(sha, destination):
    git = ["git", "--no-replace-objects", "-C", str(ROOT)]
    if subprocess.check_output([*git, "cat-file", "-t", sha], text=True).strip() != "commit":
        raise ValueError("Host checks require an exact commit")
    subprocess.run([*git, "archive", "--format=tar", "-o", str(destination), sha, "--"], check=True)


def _exuvia(run_id, action, *args):
    # Do not pass GitHub credentials, an SSH agent, or a caller's tool
    # overrides into the harness. Its own checkout controls the state root.
    command = [str(ROOT / "bin/exuvia"), action, "--run-id", run_id, *args]
    result = subprocess.run(command, cwd=ROOT, env=_host_environment(), stdin=subprocess.DEVNULL,
                            stdout=subprocess.PIPE if action == "status" else None,
                            text=True, check=True, timeout=1200 if action == "exec" else None)
    if action == "status":
        record = json.loads(result.stdout)
        if (record.get("run_id"), record.get("platform"), record.get("execution_host"),
                record.get("hypervisor")) != (run_id, "macos", "local", "tart"):
            raise RuntimeError(f"Unexpected CI run identity for {run_id}")
        return record["status"]


def _teardown(run_id, started):
    # A refused up can leave a created record for a pre-existing, unowned VM.
    # An initialization failure can also have rolled back the clone already.
    if not started and _exuvia(run_id, "status") in ("created", "deleted"):
        return
    try:
        _exuvia(run_id, "down")
    except subprocess.CalledProcessError:
        _exuvia(run_id, "cleanup")
    if _exuvia(run_id, "status") != "deleted":
        raise RuntimeError(f"Could not prove deletion of CI guest {run_id}")


GUEST_PATH = 'export PATH="$1/tools:/usr/bin:/bin:/usr/sbin:/sbin"'
PREFLIGHT = GUEST_PATH + r'''
cd "$1"
printf '%s  source.tar\n%s  tools.tar.gz\n' "$2" "$3" | /usr/bin/shasum -a 256 -c -
mkdir source tools
tar -xf source.tar -C source
tar -xzf tools.tar.gz -C tools
test -f source/tests/run-host-tests.zsh
test "$(uname -sm)" = "Darwin arm64"
mkdir -p source/target/release
mv tools/exuvia tools/exuvia-tests source/target/release/
source/bin/exuvia --version
source/target/release/exuvia-tests --list > /dev/null
git --version
python3 -c 'import sys; sys.exit(0 if sys.version_info >= (3, 9) else "Python 3.9+ required")'
/usr/bin/jq --version
ffmpeg -nostdin -v error -f lavfi -i color=size=16x16 -frames:v 1 -c:v libx264 probe.mp4
test "$(ffprobe -v error -show_entries stream=codec_name -of csv=p=0 probe.mp4)" = h264
'''
SUITE = GUEST_PATH + '''
cd "$1/source"
exec zsh tests/run-host-tests.zsh --prebuilt
'''


@contextmanager
def prepared_guest(sha, job_id):
    """Yield the test command after preflight and prove deletion on context exit."""
    if not re.fullmatch(r"[a-f0-9]{40}", sha) or not re.fullmatch(r"[1-9][0-9]{0,19}", str(job_id)):
        raise ValueError("Expected a full commit SHA and numeric job ID")
    run_id = f"ci-{job_id}-{uuid.uuid4().hex}"
    remote = f"/private/tmp/{run_id}"

    def execute(script, *args):
        _exuvia(run_id, "exec", "--", "/bin/zsh", "-efc", script, "ci", remote, *args)

    def run_suite():
        execute(SUITE)

    with tempfile.TemporaryDirectory(prefix="exuvia-ci-") as directory:
        source = Path(directory) / "source.tar"
        tools = Path(directory) / "tools.tar.gz"
        _source_archive(sha, source)
        _bundle_tools(tools, source)
        started = False
        _exuvia(run_id, "new-run", "--repo", str(ROOT), "--platform", "macos")
        try:
            _exuvia(run_id, "up")
            started = True
            if _exuvia(run_id, "status") != "running":
                raise RuntimeError(f"CI guest {run_id} did not start")
            _exuvia(run_id, "exec", "--", "/bin/mkdir", "-m", "700", remote)
            digests = []
            for archive in (source, tools):
                digests.append(hashlib.sha256(archive.read_bytes()).hexdigest())
                _exuvia(run_id, "push", str(archive), f"{remote}/{archive.name}")
            execute(PREFLIGHT, *digests)
            yield run_suite
        finally:
            _teardown(run_id, started)

#!/usr/bin/env python3
"""Wait for this main push, then use an isolated Mac only for unassigned jobs."""
import argparse
from datetime import datetime
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import time

ROOT = Path(__file__).resolve().parents[1]
REPO = "mkuziuk/exuvia"
REPO_ID = 1510300810
OWNER_ID = 33465753
WORKFLOW = "host-tests.yml"
CONTEXT = "Exuvia / Local Mac"
CAPACITY = "The job was not acquired by Runner of type hosted even after multiple attempts"


class Blocked(RuntimeError):
    pass


def require(condition, message):
    if not condition:
        raise Blocked(message)


def api(path, body=None):
    """Use the host's gh session. Never pass it to the guest."""
    command = ["gh", "api", "--hostname", "github.com", "-H",
               "X-GitHub-Api-Version: 2026-03-10"]
    if path != "user":
        path = f"repos/{REPO}/{path}"
    if body is not None:
        command += ["--method", "POST", "--input", "-"]
    # A connection timeout can mean that GitHub processed a write but the
    # response was lost. Never repeat cancellations, status posts or dispatches.
    for attempt in range(3):
        try:
            result = subprocess.run(command + [path], timeout=30, text=True, check=True,
                                    capture_output=True,
                                    input=json.dumps(body) if body is not None else None)
            return json.loads(result.stdout) if result.stdout.strip() else {}
        except (subprocess.CalledProcessError, subprocess.TimeoutExpired) as error:
            message = str(error.stderr or "")
            transient = isinstance(error, subprocess.TimeoutExpired) or any(
                hint in message.lower() for hint in (
                    "timeout", "timed out", "connection reset", "unexpected eof",
                    "http 500", "http 502", "http 503", "http 504"))
            if body is not None or not transient or attempt == 2:
                if message:
                    print(message.rstrip(), file=sys.stderr)
                raise
            delay = 2 ** (attempt + 1)
            print(f"GitHub read interrupted. Retrying in {delay}s.", file=sys.stderr)
            time.sleep(delay)


def git(*args):
    return subprocess.check_output(["git", *args], cwd=ROOT, text=True).strip()


def require_head(sha):
    require(api("git/ref/heads/main")["object"]["sha"] == sha,
            "The pushed main commit changed. Run bin/check-host on the new commit.")


def find_push(sha):
    for _ in range(12):
        result = api(f"actions/workflows/{WORKFLOW}/runs?event=push&branch=main&head_sha={sha}")
        if result["workflow_runs"]:
            require(result["total_count"] == 1, "Ambiguous main push. Supply --run-id.")
            return result["workflow_runs"][0]["id"]
        time.sleep(5)
    raise Blocked("No host workflow found for this main push.")


def read_job(sha, run_id, expected=None):
    """Pin the repository, event, source, attempt and job across the handoff."""
    run = api(f"actions/runs/{run_id}")
    require(run["id"] == run_id and run["path"] == f".github/workflows/{WORKFLOW}"
            and run["event"] == "push" and run["head_branch"] == "main"
            and run["head_sha"] == sha and run["repository"]["id"] == REPO_ID
            and run["head_repository"]["id"] == REPO_ID and run["actor"]["id"] == OWNER_ID,
            "Expected the owner's Host tests push for this exact main commit.")
    attempt = run["run_attempt"]
    jobs = api(f"actions/runs/{run_id}/attempts/{attempt}/jobs")["jobs"]
    if not jobs and expected is None and run["status"] != "completed":
        return None
    matches = [j for j in jobs if j["name"] == "host"]
    require(len(matches) == 1 and all(j["name"] == "host" or j["conclusion"] == "skipped"
                                      for j in jobs), "Unexpected host workflow jobs.")
    job = matches[0]
    require(job["run_id"] == run_id and job["head_sha"] == sha
            and job["run_attempt"] == attempt and job["labels"] == ["macos-26"]
            and (expected is None or expected == job["id"]),
            "The Mac job or workflow attempt changed.")
    return run, job


def unassigned(job):
    return (job["runner_id"] in (0, None) and job["runner_name"] in ("", None)
            and job["steps"] == [])


def capacity_failure(run, job):
    return (run["status"] == "completed" and run["conclusion"] == "failure"
            and job["status"] == "completed" and job["conclusion"] == "cancelled"
            and unassigned(job) and any(note["message"] == CAPACITY
                                        for note in api(f"check-runs/{job['id']}/annotations")))


def queued(run, job):
    return (run["status"] in ("queued", "in_progress") and job["status"] == "queued"
            and job["conclusion"] is None and unassigned(job))


def wait_for_mac(sha, run_id, seconds):
    deadline = time.monotonic() + 40 * 60
    job_id = None
    assigned = False
    while time.monotonic() < deadline:
        record = read_job(sha, run_id, job_id)
        if record:
            run, job = record
            job_id = job["id"]
            if not unassigned(job):
                assigned = True
            if run["status"] == "completed":
                if not assigned and capacity_failure(run, job):
                    return job
                require(run["conclusion"] == job["conclusion"] == "success",
                        "Hosted run did not pass. No capacity fallback for a test failure or manual cancellation.")
                return None
            if not assigned and queued(run, job):
                since = datetime.fromisoformat(job["created_at"].replace("Z", "+00:00")).timestamp()
                if time.time() - since >= seconds:
                    return job
        time.sleep(8)
    raise Blocked("Timed out waiting for the hosted run. Check GitHub before retrying.")


def confirm_stopped(sha, job, cancelled):
    run, current = read_job(sha, job["run_id"], job["id"])
    if run["status"] != "completed" or current["status"] != "completed":
        return False
    require((cancelled and run["conclusion"] == current["conclusion"] == "cancelled"
             and unassigned(current)) or capacity_failure(run, current),
            "No proof that GitHub left the Mac job unassigned.")
    return True


def handoff(sha, job):
    """Wait for guest readiness first. Never send a second cancellation."""
    require_head(sha)
    run, latest = read_job(sha, job["run_id"], job["id"])
    if capacity_failure(run, latest):
        return True
    if not queued(run, latest):
        return False
    print("Local Mac ready. Cancelling the unassigned hosted job.", flush=True)
    api(f"actions/runs/{job['run_id']}/cancel", {})
    for _ in range(45):
        if confirm_stopped(sha, job, True):
            return True
        time.sleep(2)
    raise Blocked("GitHub did not confirm cancellation. Local tests did not start.")


def publish(sha, job, state, description):
    api(f"statuses/{sha}", {"state": state, "context": CONTEXT,
                            "description": description, "target_url": job["html_url"]})


def verify_result(sha, job_id):
    """GitHub-side check. Trust only the owner's latest status for this exact job."""
    require_head(sha)
    job = api(f"actions/jobs/{job_id}")
    require(job["id"] == job_id and job["head_sha"] == sha and confirm_stopped(sha, job, True),
            "Local report does not match the hosted job.")
    statuses = api(f"commits/{sha}/statuses?per_page=100")
    report = next((s for s in statuses if s["context"] == CONTEXT), None)
    require(report and report["creator"]["id"] == OWNER_ID and report["state"] == "success"
            and report["target_url"] == job["html_url"], "Missing verified owner result.")
    print(f"Verified the local Mac result for {sha} and unassigned job {job_id}.")


def check(sha, run_id, seconds, prepare):
    print(f"https://github.com/{REPO}/actions/runs/{run_id}", flush=True)
    job = wait_for_mac(sha, run_id, seconds)
    if not job:
        print("Hosted Mac passed.")
        return
    require_head(sha)
    print("No hosted runner assigned. Preparing a disposable Mac.", flush=True)
    switched = False
    try:
        with prepare(sha, job["id"]) as run_suite:
            if handoff(sha, job):
                switched = True
                require_head(sha)
                publish(sha, job, "pending", "Running host tests in a disposable Mac.")
                run_suite()
        if not switched:
            print("GitHub took the job during setup. Keeping the hosted result.")
            require(wait_for_mac(sha, run_id, 840) is None, "Hosted check did not run.")
            return
        require_head(sha)
        require(confirm_stopped(sha, job, True), "Hosted job changed during the local run.")
    except BaseException:
        if switched:
            publish(sha, job, "failure", "Local checks or verified cleanup did not complete.")
        raise
    publish(sha, job, "success", "Host suite and replay passed. Disposable Mac deletion verified.")
    print("Local Mac passed and was deleted.", flush=True)
    # A separate read-only Actions job verifies the owner status and source job.
    response = api(f"actions/workflows/{WORKFLOW}/dispatches",
                   {"ref": "main", "inputs": {"local_job": str(job["id"])}})
    print(response.get("html_url", f"https://github.com/{REPO}/actions"))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--run-id", type=int, help="GitHub main push run ID (default: current HEAD)")
    parser.add_argument("--wait-seconds", type=int, default=os.getenv("EXUVIA_MAC_WAIT_SECONDS", "120"),
                        help="Hosted assignment window from job creation, 0 to 840 seconds (default: 120)")
    parser.add_argument("--verify-result", type=int, help=argparse.SUPPRESS)
    args = parser.parse_args()
    require(0 <= args.wait_seconds <= 840, "Use a wait between 0 and 840 seconds.")
    sha = git("rev-parse", "HEAD")
    if args.verify_result is not None:
        verify_result(sha, args.verify_result)
        return
    require(git("branch", "--show-current") == "main" and not git("status", "--porcelain"),
            "Use a clean checkout of the pushed main branch.")
    require(api("user")["id"] == OWNER_ID, "The repository owner must run the Mac fallback.")
    require_head(sha)
    from ci_guest import prepared_guest
    check(sha, args.run_id or find_push(sha), args.wait_seconds, prepared_guest)


if __name__ == "__main__":
    def interrupt(*_):
        raise KeyboardInterrupt

    signal.signal(signal.SIGTERM, interrupt)
    try:
        main()
    except (RuntimeError, KeyError, OSError, ValueError, subprocess.SubprocessError) as error:
        sys.exit(f"Host checks stopped. {error}")

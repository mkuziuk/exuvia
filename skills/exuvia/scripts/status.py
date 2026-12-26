#!/usr/bin/env python3
"""Show an Exuvia executor's state and recent progress without contacting a guest."""
import argparse
import json
import os
from pathlib import Path
import time

from run import read_record, receipt, verify_record


def progress(record):
    """Project public milestones only, including while a guest is starting."""
    session = receipt(record, 'session')
    guest = receipt(session, 'guest')
    application = receipt(record, 'application')
    installed = receipt(application, 'installation')
    launch = receipt(application, 'launch')
    fields = {k: record[k] for k in (
        'status', 'result_dir', 'execution_host', 'hypervisor', 'linux_x64', 'outcome', 'collected_at'
    ) if k in record}
    fields.update(architecture=guest.get('architecture'), ready_at=guest.get('ready_at'),
                  artifact_architecture=installed.get('architecture'), installed_at=installed.get('installed_at'),
                  x64_emulated_smoke=installed.get('x64_emulated'), app_launched_at=launch.get('launched_at'),
                  finished_at=session.get('finished_at'))
    return {k: v for k, v in fields.items() if isinstance(v, (str, bool))}


def status(directory, count):
    launch, _ = read_record(directory / 'launch.json')
    process_file = directory / 'process.json'
    process = read_record(process_file)[0] if process_file.exists() else {}
    launcher_file = directory / 'launcher.json'
    launcher = read_record(launcher_file)[0] if launcher_file.exists() else {}
    worker_pid = process.get('worker_pid', launcher.get('worker_pid'))
    state = 'starting'
    if process.get('finished_at'):
        state = 'completed' if process.get('exit_code') == 0 else 'executor_failed'
    elif worker_pid:
        try:
            os.kill(worker_pid, 0)
            state = 'running'
        except ProcessLookupError:
            state = 'interrupted'
        except PermissionError:
            state = 'unknown'
    value = {k: launch[k] for k in ('output_dir', 'platform', 'model', 'reasoning')}
    if launch['platform'] == 'linux':
        value['linux_x64'] = launch.get('linux_x64')
    if launch.get('record_video'):
        value['record_video'] = True
    value.update(state=state, process=process)
    record = None
    if 'run_id' in launch and 'state_dir' in launch:
        value.update(run_id=launch['run_id'], mode=launch.get('mode'))
        run = Path(launch['state_dir']) / 'runs' / launch['run_id'] / 'state.json'
        try:
            record, _ = read_record(run)
        except (OSError, ValueError):
            # The executor may still be reserving and writing the initial run.
            pass
        if isinstance(record, dict):
            value['run'] = progress(record)
            video = record.get('video')
            if (launch.get('record_video') and isinstance(video, dict)
                    and video.get('status') in ('requested', 'recording', 'saved', 'omitted', 'failed')):
                # Expose only recording progress and the fixed evidence path.
                details = {'status': video['status']}
                if (video['status'] == 'saved' and record.get('credentials') == {'status': 'unused'}
                        and video.get('path') == 'evidence/recording.mp4' and type(video.get('bytes')) is int):
                    details.update(path=video['path'], bytes=video['bytes'])
                value['run']['video'] = details
    result = directory / 'result.json'
    if state == 'completed':
        try:
            data, digest = read_record(result)
            if data.get('status') != process.get('verdict') or digest != process.get('result_sha256'):
                raise ValueError('Result changed after verification')
            if data['status'] in ('PASS', 'PASS_WITH_RETRY'):
                verify_record(launch, data, record)
            value['result'] = {k: data.get(k) for k in ('status', 'summary', 'run_id', 'report_path', 'timeline_path')}
        except (OSError, ValueError, KeyError, TypeError) as error:
            value['result_error'] = str(error)
    recent = []
    events = directory / 'codex.jsonl'
    if events.exists() and count:
        # A partial last JSONL line is normal while Codex writes an event.
        for line in events.read_text(errors='replace').splitlines():
            try:
                event = json.loads(line)
            except ValueError:
                continue
            if not isinstance(event, dict):
                continue
            item = event.get('item', {})
            if not isinstance(item, dict):
                item = {}
            if item.get('type') == 'agent_message':
                recent.append(item.get('text', '')[-1600:])
            elif event.get('type') in ('error', 'turn.failed'):
                recent.append(event)
        value['recent'] = recent[-count:]
    return value


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('output_dir', type=Path)
    parser.add_argument('--events', type=int, default=3, choices=range(0, 11))
    parser.add_argument('--wait-seconds', type=int, default=0, choices=range(0, 61),
                        help='Wait up to 60 seconds for completion')
    args = parser.parse_args()
    deadline = time.monotonic() + args.wait_seconds
    directory = args.output_dir.expanduser().resolve()
    while True:
        value = status(directory, 0)
        if value['state'] not in ('starting', 'running') or time.monotonic() >= deadline:
            if args.events:
                value = status(directory, args.events)
            print(json.dumps(value, indent=2))
            return 0
        time.sleep(min(1, max(0, deadline - time.monotonic())))


if __name__ == '__main__':
    raise SystemExit(main())

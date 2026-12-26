#!/usr/bin/env python3
"""VM-free contract tests for Windows UI execution and normalization.

Controller tests use the public CLI with a temporary run and a fake SSH
endpoint. No hypervisor, PowerShell, WinApp, or GUI session is required.
"""

from __future__ import annotations

import base64
import hashlib
import json
import os
from pathlib import Path, PureWindowsPath
import re
import shutil
import subprocess
import sys
import tempfile
import unittest


sys.dont_write_bytecode = True

ROOT = Path(__file__).resolve().parents[1]
WINDOWS_BRIDGE_CLIENT = ROOT / "libexec" / "guest" / "windows" / "bridge-client.ps1"
WINDOWS_INTERACTIVE_RUNNER = (
    ROOT / "libexec" / "guest" / "windows" / "interactive-runner.ps1"
)
WINDOWS_TEMPLATE_VERIFY = (
    ROOT / "libexec" / "template" / "windows" / "verify-template.ps1"
)
WINDOWS_TEMPLATE_PREPARE = (
    ROOT / "libexec" / "template" / "windows" / "prepare-guest.ps1"
)
WINDOWS_TEMPLATE_BOOTSTRAP = (
    ROOT / "libexec" / "template" / "windows" / "bootstrap-template.zsh"
)
WINDOWS_GUEST_PROVISION = (
    ROOT / "libexec" / "guest" / "windows" / "provision-template.ps1"
)
WINDOWS_INSTALLER = ROOT / "libexec" / "guest" / "windows" / "install-artifact.ps1"
WINDOWS_FIXTURE = ROOT / "tests" / "fixtures" / "windows"
WINDOWS_FIXTURE_BUILD = ROOT / "tests" / "create-windows-acceptance-fixture.ps1"


class WindowsUiContractTests(unittest.TestCase):
    harness = ROOT
    maxDiff = None

    def setUp(self) -> None:
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name).resolve()
        self.argv = self.root / "argv"
        self.state = self.root / "state/runs/fixture-run/state.json"
        repo = self.root / "repo"
        repo.mkdir()
        (self.root / "config").mkdir()
        (self.root / "config/id_ed25519").touch(mode=0o600)
        ssh = self.root / "ssh"
        ssh.write_text(r"""#!/bin/sh
set -eu
printf '%s\n' "$@" > "$MOCK_EXUVIA_ROOT/argv"
cat "$MOCK_EXUVIA_ROOT/reply"
exit "$MOCK_BRIDGE_STATUS"
""")
        ssh.chmod(0o700)
        self.env = dict(
            HOME=str(self.root),
            PATH=os.environ["PATH"],
            LANG="en_US.UTF-8",
            EXUVIA_HOME=str(self.harness),
            EXUVIA_TARGETS_FILE=str(self.harness / "config/targets.local.json"),
            EXUVIA_STATE_DIR=str(self.root / "state"),
            EXUVIA_RESULTS_DIR=str(self.root / "results"),
            EXUVIA_CONFIG_DIR=str(self.root / "config"),
            EXUVIA_SSH_BIN=str(ssh),
            EXUVIA_SCP_BIN=str(ROOT / "tests/mocks/scp-recording"),
            EXUVIA_VMCLI_BIN=str(ROOT / "tests/mocks/vmcli"),
            EXUVIA_VMRUN_BIN=str(ROOT / "tests/mocks/vmrun"),
            EXUVIA_SECURITY_BIN=str(ROOT / "tests/mocks/security"),
            MOCK_EXUVIA_ROOT=str(self.root),
        )
        result = self.cli("new-run", "--repo", str(repo), "--platform", "windows")
        self.assertEqual(result.returncode, 0, result.stderr)
        record = json.loads(self.state.read_text())
        self.result = Path(record["result_dir"])
        at = record["started_at"]
        record.update(ip="192.0.2.20", status="running", start_requested_at=at, session={
            "vm_start_at": at,
            "guest": {"ready_at": at, "architecture": record["expected_architecture"],
                      "guest_version": "Windows 11 Pro"},
        })
        # This fixture starts after the mock helper upload. The real upload
        # and its guest-side hash failures are covered by test_windows_exuvia.
        base = PureWindowsPath(r"C:\ProgramData\exuvia")
        record["windows_runtime_helpers"] = []
        for name in ("bridge-client.ps1", "install-artifact.ps1", "interactive-runner.ps1"):
            fixed = name == "interactive-runner.ps1"
            directory = base if fixed else base / "runs" / record["run_id"] / "helpers"
            record["windows_runtime_helpers"].append({
                "source": name,
                "placement": "fixed" if fixed else "run-owned",
                "guest_path": str(directory / name),
                "sha256": "a" * 64,
            })
        self.state.write_text(json.dumps(record))
        slot = self.root / "state/active/windows"
        slot.mkdir(parents=True)
        (slot / "owner").write_text("run:fixture-run\n")

    def cli(
        self, command: str, *args: str, reply: str = "", status: int = 0
    ) -> subprocess.CompletedProcess[str]:
        (self.root / "reply").write_text(reply)
        return subprocess.run(
            [self.harness / "bin/exuvia", command, "--run-id", "fixture-run", *args],
            cwd=self.harness,
            env=dict(self.env, MOCK_BRIDGE_STATUS=str(status)),
            text=True,
            capture_output=True,
            timeout=30,
        )

    @staticmethod
    def bridge_reply(output: object, success: bool = True) -> dict:
        return {
            "success": success,
            "exitCode": 0 if success else 1,
            "session": {"sessionId": 1, "activeConsoleSessionId": 1,
                        "pid": 4242, "user": r"DESKTOP\admin"},
            "output": output,
        }

    def run_normalizer(
        self, command: str, payload: object, success: bool = True
    ) -> subprocess.CompletedProcess[str]:
        args = [command]
        if command == "see":
            path = r"C:\Windows\Temp\fixture.png"
            args.extend(["--app", "Fixture", "--path", path])
            payload = self.observation(payload, path)
        return self.cli(
            "ui", "--", *args, "--json",
            reply=json.dumps(self.bridge_reply(payload, success)), status=0 if success else 1,
        )

    @staticmethod
    def observation(tree: dict, path: str) -> dict:
        window = tree["windows"][0]
        shot = dict(hwnd=window["hwnd"], windowTitle=window["title"],
                    filePath=path, width=1426, height=893, processId=5150)
        desktop = dict(path=str(PureWindowsPath(path).with_suffix(".desktop.png")),
                       width=1440, height=900)
        return dict(hwnd=window["hwnd"], title=window["title"], desktop=desktop,
                    inspect=json.dumps(tree), screenshot=json.dumps(shot))

    def normalized(self, command: str, payload: object, success: bool = True) -> dict:
        result = self.run_normalizer(command, payload, success)
        self.assertEqual(result.returncode, 0 if success else 1, result.stderr)
        return json.loads(result.stdout)

    def powershell_payload(self) -> str:
        args = self.argv.read_text().splitlines()
        encoded = args[args.index("-EncodedCommand") + 1]
        return base64.b64decode(encoded).decode("utf-16le")

    def encoded_argv_from_payload(self, payload: str) -> list[str]:
        match = re.search(r"FromBase64String\('([A-Za-z0-9+/=]+)'\)", payload)
        self.assertIsNotNone(match, payload)
        return base64.b64decode(match.group(1), validate=True).decode("utf-8").split("\0")

    def bridge_request(self) -> dict:
        args = self.encoded_argv_from_payload(self.powershell_payload())
        return json.loads(base64.b64decode(args[args.index("-RequestBase64") + 1]))

    def test_powershell_argv_round_trips_without_interpolation(self) -> None:
        sentinel = "'; Write-Output EXUVIA_INJECTION_SENTINEL; #"
        argv = [
            r"C:\ProgramData\exuvia\winapp.exe",
            "ui",
            "inspect",
            "",
            "title with spaces",
            sentinel,
            "snowman ☃ and emoji U0001f9ea",
            "$env:USERPROFILE",
            "line one\nline two",
        ]
        result = self.cli("exec", "--", *argv)
        self.assertEqual(result.returncode, 0, result.stderr)
        payload = self.powershell_payload()
        self.assertEqual(self.encoded_argv_from_payload(payload), argv)
        self.assertNotIn(sentinel, payload)
        self.assertNotIn("EXUVIA_INJECTION_SENTINEL", payload)
        self.assertIn("[Convert]::FromBase64String", payload)
        self.assertIn("[ScriptBlock]::Create($source)", payload)
        self.assertIn("& $exe @rest", payload)

    def test_powershell_argv_requires_a_command(self) -> None:
        result = self.cli("exec", "--")
        self.assertEqual(result.returncode, 64)
        self.assertFalse(self.argv.exists())
        self.assertTrue(result.stderr)
        self.assertEqual(result.stdout, "")

    def test_verified_helper_uses_one_interpreter_and_literal_named_arguments(self) -> None:
        literal = "task 'name' $false – two words"
        self.env["EXUVIA_WINDOWS_BRIDGE_TASK_NAME"] = literal
        reply = self.bridge_reply({"invoked": True})
        result = self.cli("ui", "--", "invoke", reply=json.dumps(reply))
        self.assertEqual(result.returncode, 0, result.stderr)
        payload = self.powershell_payload()
        args = self.encoded_argv_from_payload(payload)
        self.assertEqual(args[0], r"C:\ProgramData\exuvia\runs\fixture-run\helpers\bridge-client.ps1")
        self.assertNotIn("powershell.exe", args)
        self.assertNotIn(literal, payload)
        self.assertEqual(args[args.index("-TaskName") + 1], literal)
        self.assertIn("& $exe @named", payload)
        self.assertNotIn("[ScriptBlock]::Create", payload)

    def test_inspect_normalizes_v05_nested_elements_without_losing_raw_shape(self) -> None:
        payload = {
            "depth": 4,
            "interactive": True,
            "windows": [
                {
                    "hwnd": 42,
                    "title": "Exuvia Fixture",
                    "className": "WindowsForms10.Window",
                    "elementCount": 2,
                    "elements": [
                        {
                            "selector": "fixture-root",
                            "automationId": "fixture-root",
                            "name": "Fixture root",
                            "controlType": "Pane",
                            "children": [
                                {
                                    "selector": "fixture-password",
                                    "automationId": "fixture-password",
                                    "name": "Password",
                                    "controlType": "Edit",
                                    "isPassword": True,
                                    "isEnabled": True,
                                    "isOffscreen": False,
                                    "boundingRectangle": {
                                        "x": 10,
                                        "y": 20,
                                        "width": 300,
                                        "height": 24,
                                    },
                                }
                            ],
                        }
                    ],
                }
            ],
        }
        result = self.normalized("inspect", payload)
        self.assertEqual(result["success"], True)
        self.assertEqual(result["platform"], "windows")
        self.assertEqual(result["command"], "inspect")
        self.assertEqual(result["data"]["windows"], payload["windows"])
        self.assertEqual(result["data"]["depth"], 4)
        self.assertEqual(result["data"]["interactive"], True)
        root = payload["windows"][0]["elements"][0]
        self.assertEqual(result["data"]["ui_elements"][0]["raw"],
                         {k: v for k, v in root.items() if k != "children"})
        self.assertEqual(result["data"]["ui_elements"][1]["raw"], root["children"][0])
        self.assertEqual(result["data"]["window_title"], "Exuvia Fixture")
        self.assertRegex(result["data"]["snapshot_id"], r"^windows-fixture-run-")
        secure = result["data"]["ui_elements"][1]
        self.assertEqual(secure["id"], "fixture-password")
        self.assertEqual(secure["selector"], "fixture-password")
        self.assertEqual(secure["automation_id"], "fixture-password")
        self.assertEqual(secure["role_description"], "secure text field")
        self.assertIs(secure["is_actionable"], True)
        self.assertEqual(secure["window_hwnd"], 42)

    def test_winapp_flat_bounds_preserve_enabled_and_visible_controls(self) -> None:
        # The local WinApp fixture supplies coordinates directly on each node.
        bounds = {"x": 596, "y": 399, "width": 352, "height": 23}
        field = dict(bounds, type="Edit", selector="fixture-input", automationId="fixture-input",
                     isEnabled=True, isOffscreen=False)
        nodes = [field, dict(field, isEnabled=False), dict(field, isOffscreen=True)]
        payload = {"windows": [{"hwnd": 42, "title": "Fixture", "elements": nodes}]}
        for command in ("see", "inspect"):
            result = self.normalized(command, payload)
            self.assertEqual(result["command"], command)
            self.assertEqual(result["data"]["windows"], payload["windows"])
            controls = result["data"]["ui_elements"]
            self.assertEqual(controls[0]["bounds"], bounds)
            self.assertEqual([c["is_actionable"] for c in controls], [True, False, False])

    def test_inspect_survives_non_object_nodes_in_the_uia_tree(self) -> None:
        """A UIA tree is not uniformly objects, and one string killed the run.

        Notepad's full tree carries descendants that are bare strings. The
        normalizer walked children unconditionally and then indexed every node
        for boundingRectangle, so a single string aborted the whole thing and
        `see` returned "WinApp inspect JSON could not be normalized". It
        reproduced only without --interactive — precisely the form
        docs/runner.md prescribes for a checkpoint capture, so the documented
        Windows UI step was the broken one.
        """
        payload = {
            "windows": [
                {
                    "hwnd": 7,
                    "title": "Untitled - Notepad",
                    "elements": [
                        {
                            "selector": "root",
                            "automationId": "root",
                            "name": "Root",
                            "controlType": "Window",
                            "isEnabled": True,
                            "boundingRectangle": {"x": 0, "y": 0, "width": 800, "height": 600},
                            "children": [
                                "a bare string child",
                                {
                                    "selector": "edit",
                                    "automationId": "edit",
                                    "name": "Text editor",
                                    "controlType": "Edit",
                                    "isEnabled": True,
                                    "boundingRectangle": {"x": 1, "y": 2, "width": 10, "height": 20},
                                },
                            ],
                        }
                    ],
                }
            ]
        }
        result = self.normalized("inspect", payload)
        self.assertIs(result["success"], True)
        selectors = [element["selector"] for element in result["data"]["ui_elements"]]
        # The string is skipped; the real elements either side of it survive.
        self.assertEqual(selectors, ["root", "edit"])

    def test_inspect_does_not_treat_legacy_id_as_a_public_selector(self) -> None:
        payload = {
            "windows": [
                {
                    "hwnd": 1,
                    "title": "One",
                    "elements": [
                        {
                            "id": "legacy-hash-only",
                            "automationId": "stable-field",
                            "isPassword": True,
                            "isEnabled": True,
                            "boundingRectangle": {"x": 1, "y": 1, "width": 10, "height": 10},
                        }
                    ],
                },
                {"hwnd": 2, "title": "Two", "elements": []},
            ]
        }
        ambiguous = self.run_normalizer("inspect", payload)
        self.assertEqual(ambiguous.returncode, 2)
        self.assertEqual(ambiguous.stdout, "")
        self.assertIsNone(json.loads(self.state.read_text()).get("windows_hwnd"))
        payload["windows"].pop()
        result = self.normalized("inspect", payload)
        element = result["data"]["ui_elements"][0]
        self.assertEqual(element["selector"], "")
        self.assertEqual(element["id"], "")
        self.assertIs(element["is_actionable"], False)
        self.assertNotEqual(element["role_description"], "secure text field")
        self.assertEqual(result["data"]["window_title"], "One")

    def test_deep_accessibility_trees_survive_inspection_and_saved_observations(self) -> None:
        # Each nested group consumes an object and an array in the wire JSON.
        nodes = [{"selector": name} for name in ("input", "cancel", "save")]
        for i in range(65):
            nodes = [{"selector": f"group-{i}", "children": nodes}]
        tree = {"windows": [{"hwnd": 42, "title": "Fixture", "elements": nodes}]}
        for command in ("inspect", "see"):
            result = self.normalized(command, tree)
            self.assertEqual(result["data"]["windows"], tree["windows"])
            self.assertEqual(len(result["data"]["ui_elements"]), 68)
            self.assertEqual(result["data"]["ui_elements"][-1]["selector"], "save")

        path = r"C:\Windows\Temp\exuvia-fixture-run-deep.png"
        reply = self.bridge_reply(self.observation(tree, path))
        observed = self.cli("observe", "--name", "deep", "--app", "Fixture",
                            reply=json.dumps(reply))
        self.assertEqual(observed.returncode, 0, observed.stderr)
        summary = json.loads(observed.stdout)
        self.assertEqual(len(summary["controls"]) + summary["remaining"], 68)
        saved = json.loads(Path(summary["accessibility"]).read_text())
        self.assertEqual(saved["data"]["windows"], tree["windows"])
        controls = saved["data"]["ui_elements"]
        self.assertEqual([e["raw"]["selector"] for e in controls],
                         [f"group-{i}" for i in reversed(range(65))] + ["input", "cancel", "save"])
        self.assertTrue(all("children" not in e["raw"] for e in controls))

    def test_nested_inspection_rejects_duplicate_keys_and_excess_depth(self) -> None:
        path = r"C:\Windows\Temp\fixture.png"
        tree = {"windows": [{"hwnd": 42, "title": "Fixture", "elements": []}]}
        output = self.observation(tree, path)
        output["inspect"] = output["inspect"].replace('"hwnd": 42', '"hwnd": 31, "hwnd": 42')
        duplicate = self.cli("ui", "--", "see", "--app", "Fixture", "--path", path,
                             reply=json.dumps(self.bridge_reply(output)))
        self.assertEqual(duplicate.returncode, 2)
        nodes = []
        for _ in range(140):
            nodes = [{"children": nodes}]
        tree["windows"][0]["elements"] = nodes
        for command in ("inspect", "see"):
            result = self.run_normalizer(command, tree)
            self.assertEqual(result.returncode, 2)
            self.assertEqual(result.stdout, "")
        self.assertIsNone(json.loads(self.state.read_text()).get("windows_hwnd"))

    def test_password_role_cannot_be_asserted_by_a_control_label(self) -> None:
        field = dict(selector="password", automationId="password", isPassword=True,
                     controlType="Secure Text Field", width=120, height=20)
        nodes = [dict(field, isPassword=False), dict(field, selector="other"), field]
        tree = {"windows": [{"hwnd": 42, "title": "Fixture", "elements": nodes}]}
        elements = self.normalized("inspect", tree)["data"]["ui_elements"]
        self.assertEqual([e["role_description"] == "secure text field" for e in elements],
                         [False, False, True])

    def test_inspected_window_is_bound_once_for_subsequent_actions(self) -> None:
        self.normalized("inspect", {"windows": [{"hwnd": 42, "title": "Fixture"}]})
        self.argv.unlink()
        for target in (("-a", "Other"), ("--app=Other",), ("-w", "43"), ("--window:43",),
                       ("-w", "42", "--window", "42"), ("--",)):
            with self.subTest(target=target):
                result = self.cli("ui", "--", "invoke", "Save", *target)
                self.assertEqual(result.returncode, 2)
                self.assertFalse(self.argv.exists())
        for target in ((), ("-w", "42")):
            result = self.cli("ui", "--", "invoke", "Save", *target,
                              reply=json.dumps(self.bridge_reply({"invoked": True})))
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(self.bridge_request()["arguments"],
                             ["invoke", "Save", "-w", "42", "--json"])

    def test_v05_command_schemas_remain_under_normalized_data(self) -> None:
        cases = {
            "list-windows": (
                [{"hwnd": 42, "title": "Exuvia Fixture", "processId": 7}],
                {"windows": [{"hwnd": 42, "title": "Exuvia Fixture", "processId": 7}]},
            ),
            "search": (
                {"matchCount": 1, "hasMore": False, "matches": [{"selector": "fixture-status"}]},
                {"matchCount": 1, "hasMore": False, "matches": [{"selector": "fixture-status"}]},
            ),
            "wait-for": (
                {"found": True, "waitedMs": 37, "timedOut": False, "element": {"selector": "fixture-status"}},
                {"found": True, "waitedMs": 37, "timedOut": False, "element": {"selector": "fixture-status"}},
            ),
            "screenshot": (
                {"filePath": r"C:\Windows\Temp\proof.png", "width": 1440, "height": 900,
                 "processId": 7, "windowTitle": "Exuvia Fixture", "hwnd": 42},
                {"filePath": r"C:\Windows\Temp\proof.png", "width": 1440, "height": 900,
                 "processId": 7, "windowTitle": "Exuvia Fixture", "hwnd": 42},
            ),
            "invoke": ({"invoked": True, "selector": "fixture-change-state"},
                       {"invoked": True, "selector": "fixture-change-state"}),
            "click": ({"clicked": True, "selector": "fixture-change-state"},
                      {"clicked": True, "selector": "fixture-change-state"}),
        }
        for command, (raw, expected_data) in cases.items():
            with self.subTest(command=command):
                result = self.normalized(command, raw)
                self.assertIs(result["success"], True)
                self.assertEqual(result["platform"], "windows")
                self.assertEqual(result["command"], command)
                if command == "list-windows":
                    self.assertEqual(result["data"]["windows"], expected_data["windows"])
                    self.assertIn("snapshot_id", result["data"])
                else:
                    self.assertEqual(result["data"], expected_data)

    def install_fixture(self, token: str) -> None:
        record = json.loads(self.state.read_text())
        at = record["started_at"]
        record["application"] = {
            "status": "installed", "setup": {"status": "manual"},
            "installation": {
                "artifact": str(self.root / "fixture.msi"), "token": token,
                "sha256": "a" * 64, "transferred_sha256": "a" * 64,
                "architecture": "x64", "artifact_type": "msi", "x64_emulated": True,
                "started_at": at, "installed_at": at,
            },
        }
        self.state.write_text(json.dumps(record))

    def test_launch_allows_a_slow_window_query_within_its_budget(self) -> None:
        # One console task performs the launch and all read-only probes.
        # The guest leaves time for the response and allows a cold query.
        runner = WINDOWS_INTERACTIVE_RUNNER.read_text(encoding="utf-8")
        self.assertIn("$now.AddSeconds(30)", runner)
        launch = runner.split("        'launch' {", 1)[1].split("        'readiness' {", 1)[0]
        self.assertIn("Resolve-AllowedExecutable", launch)
        self.assertIn("-WaitForWindow -Probes $probes", launch)
        self.assertIn("$window.processId -ne $process.Id", launch)
        self.assertNotIn(".Kill(", launch)
        token = r"C:\ProgramData\exuvia\runs\fixture-run\apps\Fixture.exe"
        self.install_fixture(token)
        probes = [
            {"timeout_seconds": 30, "bridge_status": 0, "window_count": count}
            for count in (0, 1)
        ]
        output = {
            "processId": 5150, "filePath": token,
            "probes": [probes[0], dict(probes[1], title="omit me")],
            "window": {"hwnd": 42, "processId": 5150, "title": "Fixture"},
        }
        completed = self.cli(
            "ui", "--timeout", "60", "--", "app", "launch", token,
            "--wait-until-ready", "--json", reply=json.dumps(self.bridge_reply(output)),
        )
        self.assertEqual(completed.returncode, 0, completed.stderr)
        self.assertEqual(json.loads(completed.stdout)["data"]["hwnd"], "42")
        application = json.loads(self.state.read_text())["application"]
        self.assertEqual(application["status"], "launched")
        self.assertEqual(application["launch"]["token"], token)
        self.assertEqual(application["launch"]["app"], "5150")
        args = self.encoded_argv_from_payload(self.powershell_payload())
        self.assertEqual(args[args.index("-TimeoutMs") + 1], "60000")
        request = self.bridge_request()
        self.assertEqual(request["action"], "launch")
        self.assertEqual(request["arguments"], [token])
        lines = (self.result / "windows-launch-probes.jsonl").read_text().splitlines()
        self.assertEqual([json.loads(line) for line in lines],
                         [dict(probe, process_id=5150) for probe in probes])

    def test_failed_launch_records_only_numeric_probes_and_no_window(self) -> None:
        probe = {"timeout_seconds": 10, "bridge_status": 1, "window_count": 0}
        token = r"C:\Program Files\Fixture.exe"
        self.install_fixture(token)
        output = {"processId": 5150, "probes": [dict(probe, title="omit me"),
                                                dict(probe, window_count="omit me")]}
        result = self.cli(
            "ui", "--", "app", "launch", token,
            "--wait-until-ready", "--json",
            reply=json.dumps(self.bridge_reply(output, success=False)), status=1,
        )
        self.assertEqual(result.returncode, 2)
        self.assertNotIn("omit me", result.stdout + result.stderr)
        self.assertIsNone(json.loads(self.state.read_text()).get("windows_hwnd"))
        application = json.loads(self.state.read_text())["application"]
        self.assertEqual(application["status"], "launching")
        self.assertEqual(application["token"], token)
        self.assertNotIn("launch", application)
        log = (self.result / "windows-launch-probes.jsonl").read_text()
        self.assertEqual(json.loads(log), dict(probe, process_id=5150))

    def test_value_wrapper_rejects_inconsistent_counts(self) -> None:
        for payload in ({"value": [], "Count": 1}, {"value": [1], "Count": "1"}):
            completed = self.run_normalizer("list-windows", payload)
            self.assertNotEqual(completed.returncode, 0)
            self.assertEqual(completed.stdout, "")
            self.assertRegex(completed.stderr, "(inconsistent WinApp value wrapper|invalid WinApp Count)")

    def test_winapp_error_is_nested_and_invalid_json_is_rejected(self) -> None:
        raw = {"error": {"code": "element_not_found", "message": "No exact match"}}
        result = self.normalized("search", raw, success=False)
        self.assertIs(result["success"], False)
        self.assertEqual(result["error"], raw["error"])
        self.assertEqual(result["data"], raw)

        invalid_schema = self.run_normalizer("inspect", "not-an-object")
        self.assertNotEqual(invalid_schema.returncode, 0)
        self.assertEqual(invalid_schema.stdout, "")

        for reply, status in (("{not-json", 0), ("17", 1), ("[]", 1)):
            malformed = self.cli("ui", "--", "inspect", reply=reply, status=status)
            self.assertEqual(malformed.returncode, 2)
            self.assertEqual(malformed.stdout, "")

    def test_typed_action_output_omits_values(self) -> None:
        sentinel = "WINDOWS-TYPED-SENTINEL-83f52"
        for command in ("set-value", "send-keys"):
            with self.subTest(command=command):
                result = self.normalized(
                    command,
                    {"success": True, "value": sentinel, "text": sentinel, "selector": "fixture-input"},
                )
                rendered = json.dumps(result)
                self.assertNotIn(sentinel, rendered)
                self.assertEqual(result["data"].get("value_omitted"), True)

                failure = self.normalized(
                    command, {"error": {"message": sentinel}, "text": sentinel}, success=False,
                )
                self.assertNotIn(sentinel, json.dumps(failure))
                self.assertIs(failure["data"]["value_omitted"], True)

    def test_platform_ui_rejects_missing_and_unknown_commands_before_bridge(self) -> None:
        for args, status in (((), 64), (("not-a-winapp-command",), 2)):
            with self.subTest(args=args):
                result = self.cli("ui", "--", *args)
                self.assertEqual(result.returncode, status)
                self.assertTrue(result.stderr)
                self.assertFalse(self.argv.exists())

    def test_bridge_requires_the_actual_active_user_and_a_successful_exit(self) -> None:
        for changes in ({"user": r"DESKTOP\other"}, {"pid": 0}, {"sessionId": 2}):
            reply = self.bridge_reply({"invoked": True})
            reply["session"].update(changes)
            self.assertEqual(self.cli("ui", "--", "invoke", reply=json.dumps(reply)).returncode, 2)
        for changes in ({"success": False}, {"exitCode": 12}, {"error": {"code": "failed"}}):
            reply = dict(self.bridge_reply({"invoked": True}), **changes)
            self.assertEqual(self.cli("ui", "--", "invoke", reply=json.dumps(reply)).returncode, 2)

    def test_blocked_installs_retain_msi_log_until_secret_use(self) -> None:
        self.env.update(EXUVIA_SSH_BIN=str(ROOT / "tests/mocks/ssh-windows"),
                        MOCK_WINDOWS_PE_ARCH="invalid")
        artifact = self.root / "fixture.msi"
        artifact.write_bytes(b"mock MSI")
        blocked = self.cli("install", "--artifact", str(artifact))
        self.assertEqual(blocked.returncode, 2, blocked.stderr)
        log = self.result / "install/msiexec.log"
        self.assertTrue(log.is_file())
        self.assertIn("C:/ProgramData/exuvia/runs/fixture-run/install/msiexec.log",
                      (self.root / "scp-commands").read_text())
        record = json.loads(self.state.read_text())
        record["credentials"] = {
            "status": "pending",
            "uses": [{"alias": "fixture.password", "used_at": record["started_at"], "field": "a" * 64}],
        }
        self.state.write_text(json.dumps(record))
        collected = self.cli("collect", "--app", "Fixture")
        self.assertEqual(collected.returncode, 0, collected.stderr)
        self.assertFalse(log.exists())
        self.assertEqual(self.cli("install", "--artifact", str(artifact)).returncode, 2)
        self.assertFalse(log.exists())


class WindowsGuestContractTests(unittest.TestCase):
    @unittest.skipUnless(shutil.which("pwsh"), "optional PowerShell verification")
    def test_pipe_readers_keep_exact_binary_frames_and_reject_truncation(self) -> None:
        for path in (WINDOWS_BRIDGE_CLIENT, WINDOWS_INTERACTIVE_RUNNER):
            source = path.read_text(encoding="utf-8")
            start = source.index("function Read-Exact(")
            end = source.index("\n}", source.index("function Read-Frame(")) + 2
            script = r"""
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$TimeoutMs = 1000
$MaximumFrameBytes = 4096
""" + source[start:end] + r"""
function Read-TestFrame([byte[]] $Bytes) {
    $stream = [IO.MemoryStream]::new($Bytes)
    try { return Read-Frame $stream $MaximumFrameBytes } finally { $stream.Dispose() }
}
foreach ($size in 0, 1, 4, 4096) {
    $data = [byte[]]::new($size)
    [Random]::new(123).NextBytes($data)
    $frame = Read-TestFrame ([BitConverter]::GetBytes([uint32] $size) + $data)
    if ($frame -isnot [byte[]] -or [Convert]::ToBase64String($frame) -cne [Convert]::ToBase64String($data)) {
        throw "frame mismatch at $size bytes"
    }
}
foreach ($bad in @([byte[]](3,0), [byte[]](2,0,0,0,1), [byte[]](1,16,0,0))) {
    try { $null = Read-TestFrame $bad } catch {
        if ($_.Exception.Message -match 'closed before|size limit') { continue }
        throw
    }
    throw 'accepted invalid frame'
}
foreach ($op in 0, 1, 255) {
    $stream = [IO.MemoryStream]::new([byte[]] @($op))
    if ((Read-Exact $stream 1)[0] -ne $op) { throw 'wrong control byte' }
    $stream.Dispose()
}
"""
            with self.subTest(helper=path.name):
                result = subprocess.run(
                    ["pwsh", "-NoProfile", "-NonInteractive", "-Command", script],
                    text=True, capture_output=True, timeout=15,
                )
                self.assertEqual(result.returncode, 0, result.stderr)

    def test_readiness_owns_the_fixed_fixture_and_checks_it_before_input(self) -> None:
        runner = WINDOWS_INTERACTIVE_RUNNER.read_text(encoding="utf-8")
        proof = runner.split("        'readiness' {", 1)[1].split("        'see' {", 1)[0]
        self.assertIn(r"Resolve-AllowedExecutable 'C:\ProgramData\exuvia\runs\template\apps\notepad.exe'", proof)
        before_input, after_input = proof.split("@('click',", 1)
        self.assertIn("WaitForInputIdle($remaining)", before_input)
        self.assertIn("Get-ObservationWindow 'notepad' '' $deadline -WaitForWindow", before_input)
        self.assertIn("$window.processId -ne $process.Id", before_input)
        self.assertIn("$inspected[0].hwnd -cne $hwnd", before_input)
        self.assertRegex(after_input, r"finally\s*\{[\s\S]*\$process\.Kill\(\)[\s\S]*\$process\.Dispose\(\)")
        sample = "Get-ReadinessVariance $imagePath $shape.width $shape.height"
        self.assertLess(after_input.index("$process.Dispose()"), after_input.index(sample))
        self.assertIn("variance = $variance", after_input)
        image_proof = runner.split("function Get-ReadinessVariance(", 1)[1].split("\n}", 1)[0]
        for required in (
            "FileAttributes]::ReparsePoint",
            "$item.Length -lt 1024",
            "System.Drawing",
            "$bitmap.Width -ne $ExpectedWidth",
            "$bitmap.Height -ne $ExpectedHeight",
            "$bitmap.GetPixel($x, $y).ToArgb()",
            "$colors.Count -le 1",
            "$bitmap.Dispose()",
        ):
            with self.subTest(image_proof=required):
                self.assertIn(required, image_proof)

    def test_secret_helper_uses_in_memory_uia_value_pattern_only(self) -> None:
        client = WINDOWS_BRIDGE_CLIENT.read_text(encoding="utf-8")
        runner = WINDOWS_INTERACTIVE_RUNNER.read_text(encoding="utf-8")
        source = "\n".join((client, runner))
        for required in (
            "[Console]::In.ReadLine()",
            "UTF8Encoding",
            "GetBytes",
            "AutomationElement",
            "AutomationId",
            "IsPassword",
            "IsEnabled",
            "BoundingRectangle",
            "ValuePattern",
            "SetValue",
        ):
            with self.subTest(required=required):
                self.assertIn(required, source)
        # Only the pre-install Notepad proof may use the literal input marker.
        # It never reads a secret frame. Keep the prohibition everywhere else.
        before, proof = runner.split("        'readiness' {", 1)
        proof, after = proof.split("        'see' {", 1)
        self.assertIn("$marker = 'exuvia windows per-run proof ' + $parts[0]", proof)
        self.assertIn("'send-keys', $marker, '--verbatim', '--via', 'send-input'", proof)
        self.assertEqual(proof.lower().count("send-keys"), 1)
        self.assertNotRegex(proof.lower(), r"\$secret|read-frame|valuepattern")
        for token in ("send-keys", "--verbatim"):
            self.assertNotIn(token, (client + before + after).lower())
        self.assertFalse(
            (WINDOWS_BRIDGE_CLIENT.parent / "type-secret.ps1").exists(),
            "the obsolete WinApp/SendKeys secret helper must not return",
        )

    def test_secret_helper_rejects_ambiguous_windows_exactly(self) -> None:
        runner = WINDOWS_INTERACTIVE_RUNNER.read_text(encoding="utf-8")
        self.assertRegex(runner, r"\$windowMatches\.Count\s+-ne\s+1")
        self.assertRegex(runner, r"\$fields\.Count\s+-ne\s+1")
        self.assertIn("AutomationIdProperty", runner)
        self.assertNotIn("NameProperty", runner, "password fields require a stable AutomationId")

    def test_bridge_pipe_is_one_shot_local_and_least_privilege(self) -> None:
        source = WINDOWS_INTERACTIVE_RUNNER.read_text(encoding="utf-8")
        self.assertIn("WindowsIdentity]::GetCurrent()", source)
        self.assertRegex(source, r"(?:S-1-5-18|WellKnownSidType\.LocalSystemSid)")
        self.assertNotIn("S-1-5-32-544", source, "BUILTIN Administrators is too broad")
        self.assertNotIn("BuiltinAdministratorsSid", source)
        self.assertIn("PIPE_REJECT_REMOTE_CLIENTS", source)
        self.assertIn("FILE_FLAG_FIRST_PIPE_INSTANCE", source)
        self.assertRegex(source, r"pipeMode\s*=.*PIPE_REJECT_REMOTE_CLIENTS")
        self.assertRegex(source, r"CreateNamedPipe\([^;]*pipeMode,\s*1,", re.DOTALL)

    def test_bridge_contains_process_launches_to_approved_roots(self) -> None:
        source = WINDOWS_INTERACTIVE_RUNNER.read_text(encoding="utf-8")
        self.assertIn("$argv = @(Get-ValidatedArgv $request.argv)", source)
        self.assertIn("$uiArgv = @(Get-ValidatedArgv $request.argv)", source)
        self.assertIn("[IO.Path]::GetFullPath", source)
        self.assertIn("$env:ProgramData", source)
        self.assertIn("'exuvia\\runs'", source)
        self.assertIn("StartsWith(", source)
        self.assertIn("OrdinalIgnoreCase", source)
        self.assertIn("Get-Item -LiteralPath $canonical", source)
        self.assertIn("PSIsContainer", source)
        self.assertIn("ReparsePoint", source)
        self.assertRegex(
            source,
            r"'exec'\s*\{[\s\S]*Resolve-AllowedExecutable[\s\S]*ExuviaInteractiveNative\]::Start",
        )

    def test_interactive_task_checks_its_own_console_before_observation(self) -> None:
        runner = WINDOWS_INTERACTIVE_RUNNER.read_text(encoding="utf-8")
        clear = runner.index("if (-not $videoWorker -and -not [ExuviaInteractiveNative]::ClearTaskConsole())")
        self.assertLess(clear, runner.index("$pipe = [ExuviaInteractiveNative]::CreateServer($PipeName,"))
        self.assertIn("IntPtr window = GetConsoleWindow();", runner)
        self.assertIn("return !IsWindowVisible(window);", runner)
        self.assertLess(runner.index("$capture = Invoke-ObservationStep @('screenshot'"),
                        runner.index("$output.desktop = Save-ObservationDesktop $imagePath"))

    def test_recorded_ui_binds_both_pipes_to_the_verified_console(self) -> None:
        client = WINDOWS_BRIDGE_CLIENT.read_text(encoding="utf-8")
        runner = WINDOWS_INTERACTIVE_RUNNER.read_text(encoding="utf-8")
        self.assertNotIn("Set-ScheduledTask", client)
        self.assertIn("$server -ne $ConsolePid", client)
        self.assertIn("$server -ne $workerPid", client)
        self.assertIn("$response.session.pid -ne $workerPid", client)
        self.assertIn("$worker.SessionId -ne $sessionId", client)
        allowed = "$command -notin @('launch', 'winapp', 'see', 'health')"
        self.assertIn(allowed, runner)
        self.assertIn(allowed, client.replace("$Command", "$command"))
        helper = runner.split("public static Process StartUiWorker", 1)[1].split("public static int Start", 1)[0]
        self.assertIn(r'C:\ProgramData\exuvia\interactive-runner.ps1', helper)
        self.assertIn("info.CreateNoWindow = true", helper)
        self.assertIn("CreateNoWindow = redirect", runner)
        self.assertIn("Process.Start(StartInfo(argv, false))", runner)
        self.assertIn("Process.Start(StartInfo(argv, true))", runner)

    @unittest.skipUnless(shutil.which("pwsh"), "optional PowerShell verification")
    def test_portable_install_requires_matching_bytes_in_the_run(self) -> None:
        # A synthetic PE header is read and copied. No binary is launched.
        data = bytearray(1024)
        data[:2] = b"MZ"
        data[60] = 128
        data[128:134] = b"PE\0\0\x64\xaa"
        digest = hashlib.sha256(data).hexdigest()
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name).resolve() / "Program Data"
        run = root / "exuvia/runs/fixture"
        staging = run / "staging"
        staging.mkdir(parents=True)
        external = run / "staging2"
        external.mkdir()
        (staging / "redirect").symlink_to(external, target_is_directory=True)
        for folder in (external, staging):
            (folder / "test.exe").write_bytes(data)
        installed = run / "apps/Fixture.exe"
        for folder, expected, code in ((staging, "0" * 64, 2), (external, digest, 65),
                                      (staging / "redirect", digest, 65), (staging, digest, 0)):
            with self.subTest(path=folder, code=code):
                result = subprocess.run(
                    ["pwsh", "-NoProfile", "-NonInteractive", "-File", WINDOWS_INSTALLER,
                     "-RunId", "fixture", "-AppName", "Fixture", "-Artifact", folder / "test.exe",
                     "-ExpectedSha256", expected],
                    env={**os.environ, "ProgramData": str(root), "PROCESSOR_ARCHITECTURE": "ARM64"},
                    capture_output=True, text=True, timeout=15,
                )
                self.assertEqual(result.returncode, code, result.stderr)
                self.assertEqual(installed.exists(), code == 0)
                if code == 0:
                    self.assertEqual(installed.read_bytes(), data)
                    self.assertIn("ARTIFACT_SHA256=" + digest, result.stdout.splitlines())

    def test_portable_install_root_matches_bridge_and_msi_uses_installer_identity(self) -> None:
        installer = WINDOWS_INSTALLER.read_text(encoding="utf-8")
        runner = WINDOWS_INTERACTIVE_RUNNER.read_text(encoding="utf-8")
        self.assertRegex(
            installer,
            r"(?i)Join-Path\s+\$env:ProgramData\s+\"exuvia\\runs\\\$RunId\\apps\"",
        )
        self.assertIn("$env:ProgramData", runner)
        self.assertIn("'exuvia\\runs'", runner)
        self.assertIn("Get-MsiMetadata", installer)
        self.assertIn("ProductCode", installer)
        self.assertIn("ProductName", installer)
        self.assertIn("ExecutableNames", installer)
        self.assertIn("Get-MsiInstallRoots", installer)
        self.assertIn("'ProductInfo'", installer)
        self.assertIn("'InstallLocation'", installer)
        self.assertIn("Windows\\CurrentVersion\\Uninstall", installer)
        self.assertIn("$properties.PSObject.Properties['DisplayName']", installer)
        self.assertIn("$properties.PSObject.Properties['InstallLocation']", installer)
        self.assertNotIn("$properties.DisplayName", installer)
        self.assertNotIn("$properties.InstallLocation", installer)
        self.assertIn("Resolve-MsiExecutable", installer)
        self.assertIn("$env:ProgramFiles", installer)

    def test_msi_install_captures_a_verbose_windows_installer_log(self) -> None:
        installer = WINDOWS_INSTALLER.read_text(encoding="utf-8")
        runner_doc = (ROOT / "docs" / "runner.md").read_text(encoding="utf-8")
        # The fixed contract keeps /i /qn /norestart in that order and adds only
        # the logging flag; anything else would be an inferred install switch.
        self.assertRegex(
            installer,
            r"(?s)-ArgumentList\s+@\(\s*'/i',.*?\$artifactPath.*?"
            r"'/qn',\s*'/norestart',\s*'/l\*v',.*?\$installLog.*?\)",
        )
        # msiexec.exe is a GUI-subsystem binary, so PowerShell's call operator
        # returns before the install finishes and the resolver then probes a
        # half-installed machine -- reporting a correct package as missing once
        # the payload is large enough to lose the race. The wait is the contract,
        # and the exit code has to come from the process rather than from a
        # $LASTEXITCODE that msiexec never sets.
        self.assertIn(
            r'Start-Process -FilePath "$env:SystemRoot\System32\msiexec.exe"',
            installer,
        )
        self.assertIn("-Wait -PassThru", installer)
        self.assertIn("$installerExitCode = $installerProcess.ExitCode", installer)
        self.assertNotIn("$global:LASTEXITCODE = 0", installer)
        self.assertIn("New-MsiInstallLogPath", installer)
        self.assertRegex(
            installer,
            r"(?i)Join-Path\s+\$env:ProgramData\s+\"exuvia\\runs\\\$Id\\install\"",
        )
        self.assertIn('[Console]::Out.WriteLine("MSI_LOG=$installLog")', installer)
        self.assertIn("msiexec /i <artifact> /qn /norestart /l*v <run-owned log path>", runner_doc)

    def test_blocked_msi_resolution_reports_registration_and_a_bounded_search(self) -> None:
        installer = WINDOWS_INSTALLER.read_text(encoding="utf-8")
        # "installer locations: <none>" could not distinguish an unregistered
        # product from one registered without InstallLocation.
        for required in (
            "Get-MsiRegistrationReport",
            "Get-MsiProductProperties",
            "'InstallLocation', 'InstallSource', 'VersionString', 'AssignmentType'",
            "'0' { 'per-user' }",
            "'1' { 'per-machine' }",
            "Software\\WOW6432Node\\Microsoft\\Windows\\CurrentVersion\\Uninstall",
            "HKEY_CURRENT_USER\\Software\\Microsoft\\Windows\\CurrentVersion\\Uninstall",
            "'DisplayVersion'",
            "'<unset>'",
            "'<empty>'",
        ):
            with self.subTest(registration=required):
                self.assertIn(required, installer)
        # The whole-disk fallback must be bounded by time, must not follow
        # junctions, and must not silently exclude the entire volume.
        for required in (
            "Find-ExecutablesOutsideRoots",
            "[ValidateRange(5, 300)]",
            "[int] $DiskSearchSeconds = 60",
            "[System.Diagnostics.Stopwatch]::StartNew()",
            "$stopwatch.Elapsed.TotalSeconds -ge $BudgetSeconds",
            "Test-ReparsePointPath",
            "FileAttributes]::ReparsePoint",
            "Windows\\WinSxS",
            "$normalizedRoot.Length -le 2",
        ):
            with self.subTest(search=required):
                self.assertIn(required, installer)
        blocked = installer.split("$logText = ", 1)[1]
        for required in (
            "$registrationText",
            "disk search: $searchText",
            "verbose installer log: $logText",
        ):
            with self.subTest(message=required):
                self.assertIn(required, blocked)

    def test_requested_app_name_is_tried_before_the_declared_executable_set(self) -> None:
        installer = WINDOWS_INSTALLER.read_text(encoding="utf-8")
        resolver = installer.split("function Resolve-MsiExecutable(", 1)[1]
        # The requested name must be its own name set and must come first,
        # otherwise a package declaring several executables resolves to more
        # than one candidate even when the install is completely correct.
        self.assertIn("$nameSets += , @($requestedName)", resolver)
        self.assertIn("$nameSets += , @($installerNames)", resolver)
        self.assertLess(
            resolver.index("$nameSets += , @($requestedName)"),
            resolver.index("$nameSets += , @($installerNames)"),
        )
        self.assertIn("foreach ($names in $nameSets)", resolver)
        # Install roots still outrank Program Files within each name set.
        self.assertLess(
            resolver.index("$fromInstallRoots = @(Find-ExecutablePaths $installRoots $names)"),
            resolver.index("$fromProgramFiles = @(Find-ExecutablePaths $programFilesRoots $names)"),
        )
        self.assertIn("requested app name: $requestedText", resolver)
        self.assertNotIn("$preferredNames += ($RequestedAppName + '.exe')", installer)

    def test_runner_launch_allowlist_matches_the_installer_program_files_roots(self) -> None:
        installer = WINDOWS_INSTALLER.read_text(encoding="utf-8")
        runner = WINDOWS_INTERACTIVE_RUNNER.read_text(encoding="utf-8")

        def roots(source: str, *anchors: str) -> list[str]:
            body = source
            for anchor in anchors:
                self.assertIn(anchor, body)
                body = body.split(anchor, 1)[1]
            collected: list[str] = []
            for line in body.splitlines()[1:]:
                stripped = line.strip()
                if stripped.startswith(")"):
                    break
                collected.append(stripped.rstrip(","))
            return collected

        expected = [
            "$env:ProgramFiles",
            "${env:ProgramFiles(x86)}",
            "$env:ProgramW6432",
            "(Join-Path $env:SystemDrive 'Program Files')",
            "(Join-Path $env:SystemDrive 'Program Files (x86)')",
            "(Join-Path $env:SystemDrive 'Program Files (Arm)')",
        ]
        self.assertEqual(
            roots(installer, "function Get-ProgramFilesRoots {", "return @("), expected
        )
        self.assertEqual(
            roots(runner, "function Resolve-AllowedExecutable", "$programFilesRoots = @("),
            expected,
        )
        for required in (
            "$env:ProgramW6432",
            "(Join-Path $env:SystemDrive 'Program Files')",
            "(Join-Path $env:SystemDrive 'Program Files (x86)')",
            "(Join-Path $env:SystemDrive 'Program Files (Arm)')",
        ):
            with self.subTest(root=required):
                self.assertIn(required, runner)

    def test_template_verifier_proves_resolution_and_nonblank_pixels(self) -> None:
        source = WINDOWS_TEMPLATE_VERIFY.read_text(encoding="utf-8")
        bootstrap = WINDOWS_TEMPLATE_BOOTSTRAP.read_text(encoding="utf-8")
        self.assertRegex(
            source,
            r"(?i)((?:width|CurrentHorizontalResolution)[^\n]*(?:-eq|-ne)\s*1440|1440[^\n]*(?:width|CurrentHorizontalResolution))",
        )
        self.assertRegex(
            source,
            r"(?i)((?:height|CurrentVerticalResolution)[^\n]*(?:-eq|-ne)\s*900|900[^\n]*(?:height|CurrentVerticalResolution))",
        )
        self.assertRegex(source, r"(?i)(GetPixel|nonblank|pixel\w*\s*(?:count|proof))")
        for required in (
            "send-input",
            "wait-for",
            "--value",
            "get-value",
            "'-w', $hwnd",
            "$markerValue.text -cne $marker",
            "unlocked = $markerObserved",
            "markerObserved = $markerObserved",
        ):
            with self.subTest(required=required):
                self.assertIn(required, source)
        self.assertIn(".uiProof.markerObserved == true", bootstrap)
        self.assertIn(
            '"$EXUVIA_HOME/libexec/template/windows/verify-template.ps1"',
            bootstrap,
        )
        self.assertIn(
            "-File C:/Windows/Temp/exuvia-verify-template.ps1",
            bootstrap,
        )
        self.assertNotIn(
            "unlocked = ([int]$health.session.sessionId -eq [int]$health.session.activeConsoleSessionId)",
            source,
        )

    def test_template_helpers_are_pipeline_safe_and_race_free(self) -> None:
        client = WINDOWS_BRIDGE_CLIENT.read_text(encoding="utf-8")
        provision = WINDOWS_GUEST_PROVISION.read_text(encoding="utf-8")
        bootstrap = WINDOWS_TEMPLATE_BOOTSTRAP.read_text(encoding="utf-8")
        self.assertIn("Write-Output ($publicResponse | ConvertTo-Json", client)
        self.assertIn("Write-Output (([ordered] @{", provision)
        self.assertNotIn("[Console]::Out.WriteLine", client)
        self.assertNotIn("[Console]::Out.WriteLine", provision)
        launch, wait = client.split("$taskExitDeadline =", 1)
        self.assertNotRegex(client, r"\b(?:Get|Start)-ScheduledTask\b")
        self.assertIn("New-Object -ComObject Schedule.Service", launch)
        self.assertIn("$scheduler.Connect()", launch)
        self.assertIn(r"$scheduler.GetFolder($TaskPath.TrimEnd('\'))", launch)
        self.assertIn('$task.Path -ine "$TaskPath$TaskName"', launch)
        self.assertIn("[int] $task.State -ne 3", launch)
        self.assertIn("-not $task.Definition.Settings.AllowDemandStart", launch)
        self.assertEqual(client.count("$task.Run($null)"), 1)
        self.assertIn("$state = [int] $folder.GetTask($TaskName).State", wait)
        self.assertIn("if ($state -eq 3) { break }", wait)
        self.assertIn("$state -notin 2, 4", wait)
        self.assertIn("[DateTime]::UtcNow -ge $taskExitDeadline", wait)
        self.assertIn("cmd.exe /d /c exit 0", bootstrap)
        self.assertNotIn("-Command '$true'", bootstrap)

    def test_template_probe_cleanup_requires_all_absence_proofs(self) -> None:
        bootstrap = WINDOWS_TEMPLATE_BOOTSTRAP.read_text(encoding="utf-8")
        cleanup = bootstrap.split("cleanup_probe() {", 1)[1].split(
            "probe_confirmed_stopped() {", 1
        )[0]
        for required in (
            '[[ -z "$process_output" ]]',
            '[[ -z "$probe_vmx" || ( ! -e "$probe_vmx" && ! -L "$probe_vmx" ) ]]',
            '[[ ! -e "$probe_root" && ! -L "$probe_root" ]]',
            "probe_absent_from_running_inventory || return 1",
            'listing=$("$vmrun" -T fusion list 2>/dev/null) || return 1',
        ):
            with self.subTest(required=required):
                self.assertIn(required, cleanup)
        self.assertLess(
            cleanup.index('[[ ! -e "$probe_root" && ! -L "$probe_root" ]] || return 1'),
            cleanup.index('probe_root=""'),
        )
        self.assertLess(
            cleanup.index("probe_absent_from_running_inventory || return 1"),
            cleanup.index('probe_vmx=""'),
        )

    def test_template_replacement_builds_beside_the_live_template_and_swaps(self) -> None:
        """Replacement must not be able to damage the template it replaces.

        It used to full-clone the current image first so there was something to
        restore to, which cost 14-27GB per attempt and retained it forever. The
        build now happens in a staging directory and is activated by renaming it
        into the pinned path, so the live template is untouched until the last
        step and the backup-and-restore machinery has no reason to exist.
        """
        source = WINDOWS_TEMPLATE_BOOTSTRAP.read_text(encoding="utf-8")
        self.assertIn("--replace", source)
        self.assertIn("prepare_staging", source)
        self.assertIn("activate_staging", source)
        # The outgoing template is renamed aside, never cloned and never deleted.
        self.assertIn("template-retired", source)
        self.assertRegex(source, r'/bin/mv "\$template_root" "\$final_root"')
        for gone in (
            "create_replacement_backup",
            "replacement-backup-clone.log",
            "previous_snapshot_uid",
            "replacement_backup",
            "template-backups",
        ):
            with self.subTest(removed=gone):
                self.assertNotIn(gone, source)

    def test_template_build_supervises_the_guest_without_fusion_registration(self) -> None:
        """Power query is not proof that the build's guest is running.

        vmcli answers only for VMs the Fusion service registered, and a template
        build has produced a guest that boots and installs while Power query
        still reports it off. Reading that as "finished" snapshots a blank disk
        as the golden image, so supervision is anchored on the exact vmware-vmx
        process, and completion additionally requires a DHCP lease, which cannot
        appear before VMware Tools installs.
        """
        source = WINDOWS_TEMPLATE_BOOTSTRAP.read_text(encoding="utf-8")
        self.assertIn("start_and_prove_running", source)
        self.assertIn('windows_fusion_vmx_processes "$template_vmx"', source)
        self.assertIn("windows_fusion_lease_ip", source)
        self.assertIn(
            "powered off without ever obtaining a DHCP lease",
            source,
        )
        # Build media must not survive into the image: every clone would
        # otherwise depend on the 5GB installer ISO staying on disk.
        self.assertIn("detach_build_media", source)
        self.assertLess(
            source.index("detach_build_media\n"),
            source.index("Snapshot Take"),
        )

    def test_windows_servicing_must_finish_before_snapshot(self) -> None:
        source = WINDOWS_TEMPLATE_BOOTSTRAP.read_text(encoding="utf-8")
        # Exercise the actual supervisor through shutdown, with only the exact
        # VM, device and SSH operations replaced. No bootstrap top-level code.
        def function(name: str) -> str:
            return source.split(f"{name}() {{", 1)[1].split("\n}", 1)[0]

        script = """
            set -euo pipefail
            template_root=$1 logs_dir=$1 template_vmx=fixture vmcli_bin=/usr/bin/true
            EXUVIA_WINDOWS_ISO_BUILD=26100.1742 EXUVIA_WINDOWS_DISPLAY=1440x900
            build_id=current previous_ubr=2000
            windows_fusion_vmx_processes() { if (( poll < 3 )); then print running; fi }
            windows_fusion_vmx_identity() { print mock-mac; }
            windows_fusion_lease_ip() { print 192.0.2.1; }
            windows_fusion_app_running() { true; }
            windows_fusion_power_state() { print off; }
            build_ssh() {
              [[ $1 == 192.0.2.1 ]] || return 1
              case "$2" in
                Get-Content*) print -r -- "$report" ;;
                Set-Content*exuvia-serviced-current*) [[ "$ack" == yes ]] ;;
                *) return 1 ;;
              esac
            }
        """
        script += "windows_update_receipt() {" + function("windows_update_receipt") + "\n}\n"
        script += "await_guest_shutdown() {" + function("await_guest_shutdown").replace(
            "/bin/sleep 20", "true"
        ) + "\n}\nawait_guest_shutdown 1"
        proof = dict(
            source="Windows Update", currentBuild="26100", ubr=2010, edition="IoTEnterpriseSEval",
            checkedAt="2026-01-01T00:00:00Z", pending=0, rebootRequired=False,
            installed=2, restarts=1, scans=2,
        )
        receipt = dict(stage="2", build_id="current", state="provisioned", servicing=proof)
        cases = [
            ("success", receipt), ("unacknowledged", receipt),
            ("no proof", {}), ("stale", dict(receipt, build_id="old")),
            ("failed", dict(receipt, state="failed")), ("ambiguous", [receipt, receipt]),
        ]
        for field, value in (
            ("pending", 1), ("rebootRequired", True), ("scans", 0), ("source", "unknown"),
            ("currentBuild", "26200"), ("ubr", 1742), ("ubr", 1900), ("ubr", "2010"),
        ):
            cases.append((f"{field}={value}", dict(receipt, servicing={**proof, field: value})))
        for name, response in cases:
            with self.subTest(case=name), tempfile.TemporaryDirectory() as root:
                report = json.dumps(response)
                if isinstance(response, list):
                    report = "\n".join(map(json.dumps, response))
                result = subprocess.run(
                    ["/bin/zsh", "-f", "-c", script, "supervisor", root],
                    env=dict(PATH="/usr/bin:/bin", report=report,
                             ack="no" if name == "unacknowledged" else "yes"),
                    text=True, capture_output=True, timeout=5,
                )
                saved = Path(root) / "windows-update.json"
                if name == "success":
                    self.assertEqual(result.returncode, 0, result.stderr)
                    self.assertEqual(json.loads(saved.read_text()), dict(proof, build_id="current"))
                else:
                    self.assertNotEqual(result.returncode, 0, result.stdout)
                    self.assertFalse(saved.exists())

    @unittest.skipUnless(shutil.which("pwsh"), "optional PowerShell verification")
    def test_clone_receipt_requires_readable_reboot_checks(self) -> None:
        source = WINDOWS_TEMPLATE_BOOTSTRAP.read_text(encoding="utf-8")
        function = source[source.index("clone_update_check() {"):source.index("\nverify() {")]
        check = subprocess.check_output(
            ["/bin/zsh", "-efuc", function + "\nclone_update_check"], text=True,
        )
        # A failed check followed by a successful Get-Content used to leave
        # an apparently valid receipt and a zero exit status over OpenSSH.
        registry = """
            function Get-Item($LiteralPath) {
                if ($case -eq 'denied') { Write-Error 'no access' }
                if ($case -eq 'missing') { return $null }
                $key = [PSCustomObject]@{ name = $LiteralPath }
                Add-Member -InputObject $key -MemberType ScriptMethod -Name GetSubKeyNames -Value {
                    if ($case -eq 'wu' -and $this.name.EndsWith('Auto Update')) { return 'RebootRequired' }
                    if ($case -eq 'cbs' -and $this.name.EndsWith('Component Based Servicing')) { return 'RebootPending' }
                    return 'other'
                }
                $key
            }
            function Get-Content($LiteralPath, [switch] $Raw) {
                if ($case -eq 'unreadable') { Write-Error 'no content' }
                'receipt'
            }
        """
        for case in ("clean", "denied", "missing", "wu", "cbs", "unreadable"):
            with self.subTest(case=case):
                result = subprocess.run(
                    ["pwsh", "-NoProfile", "-NonInteractive", "-Command", f"$case='{case}'\n{registry}{check}"],
                    text=True, capture_output=True, timeout=15,
                )
                self.assertEqual(result.returncode == 0, case == "clean", result.stderr)
                self.assertEqual(result.stdout.strip(), "receipt" if case == "clean" else "")

    def test_windows_servicing_keeps_the_elevated_task_only_across_updates(self) -> None:
        folder = WINDOWS_TEMPLATE_BOOTSTRAP.parent
        driver = (folder / "autounattend-provision.ps1").read_text(encoding="utf-8")
        updates = (folder / "service-windows.ps1").read_text(encoding="utf-8")
        steps = [
            "if (-not $prepareSucceeded)", "service-windows.ps1", "if ($servicing.rebootRequired)",
            "Unregister-ScheduledTask", "Write-Status -State 'provisioned'", "Stop-Computer -Force",
        ]
        positions = [driver.index(step) for step in steps]
        self.assertEqual(positions, sorted(positions))
        self.assertIn("IsAssigned=1 and BrowseOnly=0", updates)
        self.assertIn("-not $update.EulaAccepted", updates)
        self.assertNotIn(".AcceptEula(", updates)
        self.assertIn("$update.InstallationBehavior.CanRequestUserInput", updates)
        self.assertIn("$Result.GetUpdateResult($i)", updates)

    def test_interrupted_staging_only_releases_a_proven_idle_reservation(self) -> None:
        source = WINDOWS_TEMPLATE_BOOTSTRAP.read_text(encoding="utf-8")
        cleanup = source[source.index("staging_confirmed_stopped() {"):source.index("trap cleanup_process EXIT")]
        script = cleanup + """
            set -euo pipefail
            state_dir=$1 staging_parent=$1/templates/windows/.staging-fixture
            EXUVIA_WINDOWS_TEMPLATE_NAME=fixture
            reservation_claimed=true reservation_must_persist=false
            expected=$staging_parent/fixture.vmwarevm/fixture.vmx
            mkdir -p "${expected:h}"
            touch "$expected"
            cleanup_probe() { true; }
            windows_fusion_vmx_processes() {
              [[ $1 == "$expected" && $mode != bad-inventory ]] || return 1
              if [[ $mode == running ]]; then print 123; fi
            }
            windows_fusion_app_running() { [[ $mode != unavailable ]]; }
            windows_fusion_power_state() {
              [[ $1 == "$expected" ]] || return 1
              if [[ $mode == on ]]; then print on; else print off; fi
            }
            release_template_reservation() { print released; }
            release_command_lock() { print unlocked; }
            cleanup_process
        """
        for mode in ("off", "running", "on", "bad-inventory", "unavailable"):
            with self.subTest(mode=mode), tempfile.TemporaryDirectory() as root:
                result = subprocess.run(
                    ["/bin/zsh", "-f", "-c", script, "cleanup", root],
                    env=dict(PATH="/usr/bin:/bin", mode=mode),
                    text=True, capture_output=True, timeout=5,
                )
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual("released" in result.stdout, mode == "off")
                self.assertIn("unlocked", result.stdout)
                self.assertEqual("reservation retained" in result.stderr, mode != "off")

    def test_windows_path_carries_no_fusion_credential(self) -> None:
        """No vTPM means no Fusion encryption, which means no password at all."""
        fusion = (ROOT / "libexec" / "windows-fusion.zsh").read_text(encoding="utf-8")
        pins = (ROOT / "config" / "pins.zsh").read_text(encoding="utf-8")
        self.assertNotIn("keychain_secret_stream", fusion)
        self.assertNotIn("EXUVIA_WINDOWS_FUSION_PASSWORD_ALIAS", pins)
        # Fusion is gated on a floor plus a live capability probe, never on one
        # exact build that an auto-update would invalidate.
        self.assertIn("EXUVIA_FUSION_MIN_BUNDLE_VERSION", pins)
        self.assertNotIn("EXUVIA_FUSION_BUILD", pins)
        self.assertIn("windows_fusion_capabilities", fusion)
        self.assertIn("windows_fusion_version_at_least", fusion)

    def test_template_preparation_covers_public_ssh_and_classic_notepad_resources(self) -> None:
        prepare = WINDOWS_TEMPLATE_PREPARE.read_text(encoding="utf-8")
        verify = WINDOWS_TEMPLATE_VERIFY.read_text(encoding="utf-8")
        self.assertRegex(
            prepare,
            r"Set-NetFirewallRule\s+-Name\s+'OpenSSH-Server-In-TCP'[^\n]+-Profile\s+Any",
        )
        self.assertIn("System32\\en-US\\notepad.exe.mui", prepare)
        self.assertIn("$toolsKey.PSObject.Properties['DisplayVersion']", verify)

    def test_disposable_console_account_remains_usable_in_old_clones(self) -> None:
        prepare = WINDOWS_TEMPLATE_PREPARE.read_text(encoding="utf-8")
        verify = WINDOWS_TEMPLATE_VERIFY.read_text(encoding="utf-8")
        bootstrap = WINDOWS_TEMPLATE_BOOTSTRAP.read_text(encoding="utf-8")
        self.assertIn("Set-LocalUser -Name 'admin' -PasswordNeverExpires $true", prepare)
        self.assertIn("$consoleUser.PasswordExpires -ne $false", verify)
        self.assertIn(".session.passwordExpires == false", bootstrap)

    def test_secret_clear_uses_the_same_pipe_and_value_pattern(self) -> None:
        client = WINDOWS_BRIDGE_CLIENT.read_text(encoding="utf-8")
        runner = WINDOWS_INTERACTIVE_RUNNER.read_text(encoding="utf-8")
        self.assertIn("secret-clear", client)
        self.assertIn("'secret-clear'", runner)
        self.assertIn("ValuePattern", runner)
        self.assertIn("$pattern.SetValue('')", runner)

    def test_fixture_pins_the_exact_dotnet_sdk(self) -> None:
        configuration = json.loads(
            (WINDOWS_FIXTURE / "global.json").read_text(encoding="utf-8")
        )
        self.assertEqual(
            configuration,
            {
                "sdk": {
                    "version": "8.0.419",
                    "rollForward": "disable",
                    "allowPrerelease": False,
                }
            },
        )

    def test_fixture_is_single_file_self_contained_arm64(self) -> None:
        project = (WINDOWS_FIXTURE / "ExuviaFixture.csproj").read_text(
            encoding="utf-8"
        )
        for setting in (
            "<RuntimeIdentifier>win-arm64</RuntimeIdentifier>",
            "<PlatformTarget>ARM64</PlatformTarget>",
            "<SelfContained>true</SelfContained>",
            "<PublishSingleFile>true</PublishSingleFile>",
            "<AssemblyName>ExuviaFixture</AssemblyName>",
            "<IncludeSourceRevisionInInformationalVersion>false</IncludeSourceRevisionInInformationalVersion>",
            "<GenerateRepositoryUrlAttribute>false</GenerateRepositoryUrlAttribute>",
            "<EnableDefaultCompileItems>false</EnableDefaultCompileItems>",
            '<Compile Include="Program.cs" />',
        ):
            with self.subTest(setting=setting):
                self.assertIn(setting, project)

    def test_fixture_build_blocks_without_exact_sdk_and_validates_pe_machine(self) -> None:
        source = WINDOWS_FIXTURE_BUILD.read_text(encoding="utf-8")
        self.assertIn("$PinnedSdk = '8.0.419'", source)
        self.assertIn("--list-sdks", source)
        self.assertRegex(source, r"function Exit-Blocked[\s\S]*?BLOCKED:[\s\S]*?exit 2")
        self.assertIn("0x5a4d", source)
        self.assertIn("0x00004550", source)
        self.assertIn("0xaa64", source)
        self.assertIn("--runtime win-arm64", source)

    def test_fixture_tree_contains_no_built_binary_artifacts(self) -> None:
        forbidden = {".exe", ".dll", ".pdb", ".msi", ".appx", ".msix"}
        binaries = [path for path in WINDOWS_FIXTURE.rglob("*") if path.suffix.lower() in forbidden]
        self.assertEqual(binaries, [])

    def test_fixture_protocol_uses_exact_selectors_and_states(self) -> None:
        source = (WINDOWS_FIXTURE / "Program.cs").read_text(encoding="utf-8")
        for expected in (
            "Exuvia Fixture", "fixture-status", "fixture-input", "fixture-change-state",
            "exuvia fixture ready", "exuvia fixture changed: ",
        ):
            self.assertIn(f'"{expected}"', source)
        protocols = ROOT / "tests/exuvia"
        for path in (WINDOWS_FIXTURE / "protocol.md", protocols / "windows.md", protocols / "windows-x64.md"):
            protocol = path.read_text(encoding="utf-8")
            self.assertIn("ExuviaFixture.exe", protocol)
            for expected in (
                "Exuvia Fixture", "fixture-status", "fixture-input",
                "fixture-change-state", "exuvia fixture ready", "accepted", "exuvia fixture changed: accepted",
            ):
                with self.subTest(path=path.name, expected=expected):
                    self.assertIn(f"`{expected}`", protocol)


if __name__ == "__main__":
    unittest.main(verbosity=2)

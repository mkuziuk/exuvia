#!/usr/bin/env python3
"""VM-free contract tests for Windows UI execution and normalization.

The suite exercises only deterministic host helpers.  It does not require
Fusion, Windows, PowerShell, WinApp, or a GUI session.
"""

from __future__ import annotations

import base64
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import unittest


sys.dont_write_bytecode = True

ROOT = Path(__file__).resolve().parents[1]
RUNNER = ROOT / "bin" / "exuvia"
WINDOWS_ADAPTER = ROOT / "libexec" / "platform" / "windows.zsh"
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
    maxDiff = None

    def run_runner_function(
        self, function: str, *args: str
    ) -> subprocess.CompletedProcess[str]:
        """Load Exuvia without its final main call, then invoke one helper."""
        with tempfile.TemporaryDirectory() as directory:
            temporary = Path(directory)
            env = os.environ.copy()
            env.update(
                {
                    "MACLAB_HOME": str(ROOT),
                    "MACLAB_STATE_DIR": str(temporary / "state"),
                    "MACLAB_RESULTS_DIR": str(temporary / "results"),
                    "MACLAB_CONFIG_DIR": str(temporary / "config"),
                    "MACLAB_TEST_RUNNER": str(RUNNER),
                }
            )
            script = r'''
eval "$(/usr/bin/sed '$d' "$MACLAB_TEST_RUNNER")"
"$@"
'''
            return subprocess.run(
                ["/bin/zsh", "-c", script, "maclab-test", function, *args],
                cwd=ROOT,
                env=env,
                text=True,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                check=False,
            )

    def run_normalizer(
        self, command: str, payload: object, success: bool = True
    ) -> subprocess.CompletedProcess[str]:
        env = os.environ.copy()
        env.update(
            {
                "MACLAB_JQ_BIN": "/usr/bin/jq",
                "MACLAB_STATE_DIR": "/tmp/maclab-windows-ui-contract-state",
                "MACLAB_TEST_WINDOWS_ADAPTER": str(WINDOWS_ADAPTER),
            }
        )
        script = r'''
source "$MACLAB_TEST_WINDOWS_ADAPTER"
_windows_normalize_winapp fixture-run "$1" "$2"
'''
        return subprocess.run(
            ["/bin/zsh", "-c", script, "windows-normalize", command, str(success).lower()],
            cwd=ROOT,
            env=env,
            input=json.dumps(payload, separators=(",", ":")),
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            check=False,
        )

    def normalized(self, command: str, payload: object, success: bool = True) -> dict:
        result = self.run_normalizer(command, payload, success)
        self.assertEqual(result.returncode, 0, result.stderr)
        return json.loads(result.stdout)

    def decode_powershell_payload(self, encoded: str) -> str:
        return base64.b64decode(encoded).decode("utf-16le")

    def encoded_argv_from_payload(self, payload: str) -> list[str]:
        match = re.search(r"\$encoded = @\((.*?)\);", payload)
        self.assertIsNotNone(match, payload)
        encoded_values = re.findall(r"'([A-Za-z0-9+/=]*)'", match.group(1))
        return [base64.b64decode(value).decode("utf-8") for value in encoded_values]

    def test_powershell_argv_round_trips_without_interpolation(self) -> None:
        sentinel = "'; Write-Output MACLAB_INJECTION_SENTINEL; #"
        argv = [
            r"C:\ProgramData\maclab\winapp.exe",
            "ui",
            "inspect",
            "",
            "title with spaces",
            sentinel,
            "snowman ☃ and emoji U0001f9ea",
            "$env:USERPROFILE",
            "line one\nline two",
        ]
        result = self.run_runner_function("windows_powershell_encoded_argv", *argv)
        self.assertEqual(result.returncode, 0, result.stderr)
        payload = self.decode_powershell_payload(result.stdout.strip())
        self.assertEqual(self.encoded_argv_from_payload(payload), argv)
        self.assertNotIn(sentinel, payload)
        self.assertNotIn("MACLAB_INJECTION_SENTINEL", payload)
        self.assertIn("[Convert]::FromBase64String", payload)
        self.assertIn("[ScriptBlock]::Create($source)", payload)
        self.assertIn("& $exe @rest", payload)

    def test_powershell_argv_requires_a_command(self) -> None:
        result = self.run_runner_function("windows_powershell_encoded_argv")
        self.assertEqual(result.returncode, 64)
        self.assertIn("requires a command", result.stderr)
        self.assertEqual(result.stdout, "")

    def test_inspect_normalizes_v05_nested_elements_without_losing_raw_shape(self) -> None:
        payload = {
            "depth": 4,
            "interactive": True,
            "windows": [
                {
                    "hwnd": 42,
                    "title": "Maclab Fixture",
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
        self.assertEqual(result["data"]["window_title"], "Maclab Fixture")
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
        result = self.normalized("inspect", payload)
        element = result["data"]["ui_elements"][0]
        self.assertEqual(element["selector"], "")
        self.assertEqual(element["id"], "")
        self.assertIs(element["is_actionable"], False)
        self.assertNotEqual(element["role_description"], "secure text field")
        self.assertEqual(result["data"]["window_title"], "")

    def test_v05_command_schemas_remain_under_normalized_data(self) -> None:
        cases = {
            "list-windows": (
                [{"hwnd": 42, "title": "Maclab Fixture", "processId": 7}],
                {"windows": [{"hwnd": 42, "title": "Maclab Fixture", "processId": 7}]},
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
                 "processId": 7, "windowTitle": "Maclab Fixture", "hwnd": 42},
                {"filePath": r"C:\Windows\Temp\proof.png", "width": 1440, "height": 900,
                 "processId": 7, "windowTitle": "Maclab Fixture", "hwnd": 42},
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
        with tempfile.TemporaryDirectory() as directory:
            script = r'''
set -uo pipefail
export MACLAB_STATE_DIR="$2/state"
export MACLAB_HOME="${1:A:h:h:h}"
source "$1"
export MACLAB_JQ_BIN=/usr/bin/jq
export MACLAB_TEST_RESULT="$2"
state_get() { print -r -- "$MACLAB_TEST_RESULT"; }
state_set() { :; }
fail() { print -u2 -r -- "$1"; exit "${2:-2}"; }
_windows_bridge_call() {
  [[ "$3" == launch && $2 == 60 ]] || return 1
  print -r -- '{"success":true,"exitCode":0,"session":{"sessionId":1,"activeConsoleSessionId":1},
    "output":{"processId":5150,"filePath":"C:\\ProgramData\\maclab\\runs\\fixture\\apps\\Fixture.exe",
    "probes":[{"timeout_seconds":30,"bridge_status":0,"window_count":0},
              {"timeout_seconds":30,"bridge_status":0,"window_count":1,"title":"omit me"}],
    "window":{"hwnd":42,"processId":5150,"title":"Fixture"}}}'
}
platform_ui fixture 60 app launch 'C:\ProgramData\maclab\runs\fixture\apps\Fixture.exe' --wait-until-ready --json
'''
            completed = subprocess.run(
                ["/bin/zsh", "-c", script, "test", str(WINDOWS_ADAPTER), directory],
                text=True, capture_output=True, timeout=5,
            )
            self.assertEqual(completed.returncode, 0, completed.stderr)
            self.assertEqual(json.loads(completed.stdout)["data"]["hwnd"], "42")
            probes = [json.loads(line) for line in
                      (Path(directory) / "windows-launch-probes.jsonl").read_text().splitlines()]
            self.assertEqual(probes, [
                {"process_id": 5150, "timeout_seconds": 30, "bridge_status": 0, "window_count": count}
                for count in (0, 1)
            ])

    def test_value_wrapper_rejects_inconsistent_counts(self) -> None:
        for payload in ({"value": [], "Count": 1}, {"value": [1], "Count": "1"}):
            completed = subprocess.run(
                ["/bin/zsh", "-c",
                 'MACLAB_HOME="${1:A:h:h:h}"; MACLAB_STATE_DIR=/tmp; source "$1"; '
                 'MACLAB_JQ_BIN=/usr/bin/jq; _windows_unwrap_winapp_output',
                 "test", str(WINDOWS_ADAPTER)],
                input=json.dumps(payload), text=True, capture_output=True,
            )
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

        env = os.environ.copy()
        env.update(
            {
                "MACLAB_JQ_BIN": "/usr/bin/jq",
                "MACLAB_STATE_DIR": "/tmp/maclab-windows-ui-contract-state",
                "MACLAB_TEST_WINDOWS_ADAPTER": str(WINDOWS_ADAPTER),
            }
        )
        malformed = subprocess.run(
            ["/bin/zsh", "-c", 'source "$MACLAB_TEST_WINDOWS_ADAPTER"; _windows_normalize_winapp run inspect true'],
            cwd=ROOT,
            env=env,
            input="{not-json",
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            check=False,
        )
        self.assertNotEqual(malformed.returncode, 0)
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

    def test_platform_ui_rejects_missing_and_unknown_commands_before_bridge(self) -> None:
        env = os.environ.copy()
        env.update(
            {
                "MACLAB_JQ_BIN": "/usr/bin/jq",
                "MACLAB_STATE_DIR": "/tmp/maclab-windows-ui-contract-state",
                "MACLAB_TEST_WINDOWS_ADAPTER": str(WINDOWS_ADAPTER),
            }
        )
        script = r'''
fail() { print -u2 -r -- "$1"; exit ${2:-1}; }
source "$MACLAB_TEST_WINDOWS_ADAPTER"
platform_ui fixture-run 15 "$@"
'''
        for args, expected_status, message in (
            ((), 64, "command is required"),
            (("not-a-winapp-command",), 2, "unsupported WinApp UI command"),
        ):
            with self.subTest(args=args):
                result = subprocess.run(
                    ["/bin/zsh", "-c", script, "windows-ui", *args],
                    cwd=ROOT,
                    env=env,
                    text=True,
                    stdout=subprocess.PIPE,
                    stderr=subprocess.PIPE,
                    check=False,
                )
                self.assertEqual(result.returncode, expected_status)
                self.assertIn(message, result.stderr)

    def test_readiness_owns_the_fixed_fixture_and_checks_it_before_input(self) -> None:
        runner = WINDOWS_INTERACTIVE_RUNNER.read_text(encoding="utf-8")
        proof = runner.split("        'readiness' {", 1)[1].split("        'see' {", 1)[0]
        self.assertIn(r"Resolve-AllowedExecutable 'C:\ProgramData\maclab\runs\template\apps\notepad.exe'", proof)
        before_input, after_input = proof.split("@('click',", 1)
        self.assertIn("WaitForInputIdle($remaining)", before_input)
        self.assertIn("Get-ObservationWindow 'notepad' '' $deadline -WaitForWindow", before_input)
        self.assertIn("$window.processId -ne $process.Id", before_input)
        self.assertIn("$inspected[0].hwnd -cne $hwnd", before_input)
        self.assertRegex(after_input, r"finally\s*\{[\s\S]*\$process\.Kill\(\)[\s\S]*\$process\.Dispose\(\)")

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
        self.assertIn("$marker = 'maclab windows per-run proof ' + $parts[0]", proof)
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
        self.assertIn("'maclab\\runs'", source)
        self.assertIn("StartsWith(", source)
        self.assertIn("OrdinalIgnoreCase", source)
        self.assertIn("Get-Item -LiteralPath $canonical", source)
        self.assertIn("PSIsContainer", source)
        self.assertIn("ReparsePoint", source)
        self.assertRegex(
            source,
            r"'exec'\s*\{[\s\S]*Resolve-AllowedExecutable[\s\S]*MaclabInteractiveNative\]::Start",
        )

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
        self.assertIn(r'C:\ProgramData\maclab\interactive-runner.ps1', helper)
        self.assertIn("info.CreateNoWindow = true", helper)
        self.assertIn("CreateNoWindow = redirect", runner)
        self.assertIn("Process.Start(StartInfo(argv, false))", runner)
        self.assertIn("Process.Start(StartInfo(argv, true))", runner)

    def test_portable_install_root_matches_bridge_and_msi_uses_installer_identity(self) -> None:
        installer = WINDOWS_INSTALLER.read_text(encoding="utf-8")
        runner = WINDOWS_INTERACTIVE_RUNNER.read_text(encoding="utf-8")
        self.assertRegex(
            installer,
            r"(?i)Join-Path\s+\$env:ProgramData\s+\"maclab\\runs\\\$RunId\\apps\"",
        )
        self.assertIn("$env:ProgramData", runner)
        self.assertIn("'maclab\\runs'", runner)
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
        adapter = WINDOWS_ADAPTER.read_text(encoding="utf-8")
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
            r"(?i)Join-Path\s+\$env:ProgramData\s+\"maclab\\runs\\\$Id\\install\"",
        )
        self.assertIn('[Console]::Out.WriteLine("MSI_LOG=$installLog")', installer)
        # The log is evidence for the blocked path, so the host must retain it
        # before platform_install fails out.
        self.assertIn(
            r"""remote_install_log='C:\ProgramData\maclab\runs\'"$run_id"'\install\msiexec.log'""",
            adapter,
        )
        pull_index = adapter.index('platform_pull "$run_id" "$remote_install_log"')
        fail_index = adapter.index('(( code == 0 )) || fail "$output" "$code"')
        self.assertLess(pull_index, fail_index)
        # A secret-bearing run must not retain it, exactly like the other
        # Windows evidence collect already suppresses.
        purge = adapter.split("_windows_purge_sensitive_evidence() {", 1)[1].split("}", 1)[0]
        self.assertIn('"$result/install/msiexec.log"', purge)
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
            '"$MACLAB_HOME/libexec/template/windows/verify-template.ps1"',
            bootstrap,
        )
        self.assertIn(
            "-File C:/Windows/Temp/maclab-verify-template.ps1",
            bootstrap,
        )
        platform = WINDOWS_ADAPTER.read_text(encoding="utf-8")
        image_proof = (
            ROOT / "libexec" / "guest" / "windows" / "prove-image.ps1"
        ).read_text(encoding="utf-8")
        self.assertIn("libexec/guest/windows/prove-image.ps1", platform)
        self.assertIn('-File "$proof_script"', platform)
        self.assertIn("windows-pixel-variance.stderr.log", platform)
        for required in (
            "FileAttributes]::ReparsePoint",
            "System.Drawing",
            "$bitmap.Width -ne $ExpectedWidth",
            "$bitmap.Height -ne $ExpectedHeight",
            "$colors.Count -le 1",
        ):
            with self.subTest(image_proof=required):
                self.assertIn(required, image_proof)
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
        self.assertIn("$taskExitDeadline", client)
        self.assertRegex(client, r"Get-ScheduledTask[^\n]+\.State\)\s+-eq\s+'Running'")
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

    def test_windows_path_carries_no_fusion_credential(self) -> None:
        """No vTPM means no Fusion encryption, which means no password at all."""
        fusion = (ROOT / "libexec" / "windows-fusion.zsh").read_text(encoding="utf-8")
        pins = (ROOT / "config" / "pins.zsh").read_text(encoding="utf-8")
        adapter = WINDOWS_ADAPTER.read_text(encoding="utf-8")
        self.assertNotIn("keychain_secret_stream", fusion)
        self.assertNotIn("MACLAB_WINDOWS_FUSION_PASSWORD_ALIAS", pins)
        self.assertNotIn("fusion.vm-password", adapter)
        self.assertNotIn("encryption_authorization", adapter)
        # Fusion is gated on a floor plus a live capability probe, never on one
        # exact build that an auto-update would invalidate.
        self.assertIn("MACLAB_FUSION_MIN_BUNDLE_VERSION", pins)
        self.assertNotIn("MACLAB_FUSION_BUILD", pins)
        self.assertIn("windows_fusion_capabilities", fusion)
        self.assertIn("windows_fusion_version_at_least", fusion)

    def test_clone_start_registers_with_the_fusion_service(self) -> None:
        """A clone started without --soft is invisible to its own teardown proof.

        vmcli spawns a vmware-vmx the Fusion service never registers, so
        Power query reports it off and vmrun list omits it. Two of the three
        deletion proofs would then pass on a guest that is still running.
        """
        adapter = WINDOWS_ADAPTER.read_text(encoding="utf-8")
        self.assertIn('Power Start --soft', adapter)
        self.assertNotRegex(adapter, r'Power Start(?! --soft)')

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
        project = (WINDOWS_FIXTURE / "MaclabFixture.csproj").read_text(
            encoding="utf-8"
        )
        for setting in (
            "<RuntimeIdentifier>win-arm64</RuntimeIdentifier>",
            "<PlatformTarget>ARM64</PlatformTarget>",
            "<SelfContained>true</SelfContained>",
            "<PublishSingleFile>true</PublishSingleFile>",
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
        protocol = (WINDOWS_FIXTURE / "protocol.md").read_text(encoding="utf-8")
        for expected in (
            "`Maclab Fixture`",
            "`fixture-status`",
            "`fixture-input`",
            "`fixture-change-state`",
            "`maclab fixture ready`",
            "`accepted`",
            "`maclab fixture changed: accepted`",
        ):
            with self.subTest(expected=expected):
                self.assertIn(expected, protocol)


if __name__ == "__main__":
    unittest.main(verbosity=2)

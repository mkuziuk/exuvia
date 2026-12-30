#!/usr/bin/env python3
"""Host-only contract tests for the Linux guest UI helper.

These tests deliberately run without GI, AT-SPI, or an X server.  They cover
the command surface, normalized dependency failures, argument validation, and
the rule that typed values must never appear in output.  Guest integration is
covered separately by template verification and live acceptance.
"""

from __future__ import annotations

import ast
import argparse
import contextlib
import importlib.util
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

sys.dont_write_bytecode = True


ROOT = Path(__file__).resolve().parents[1]
HELPER = ROOT / "libexec" / "guest" / "linux" / "exuvia-linux-ui.py"


def load_helper_module():
    spec = importlib.util.spec_from_file_location("exuvia_linux_ui_under_test", HELPER)
    if spec is None or spec.loader is None:
        raise RuntimeError(f"could not load {HELPER}")
    module = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = module
    spec.loader.exec_module(module)
    return module


UI = load_helper_module()


def client_info(x=100, y=200, width=300):
    return subprocess.CompletedProcess([], 0, (
        f"  Absolute upper-left X:  {x}\n  Absolute upper-left Y:  {y}\n"
        "  Relative upper-left X:  14\n  Relative upper-left Y:  49\n"
        f"  Width: {width}\n  Height: 32\n"
    ), "")


def client(x=100, y=200, *, xid="42", pid=123, width=300):
    return {"id": xid, "pid": pid, "bounds": {"x": x, "y": y, "width": width, "height": 32}}


class FakeRect:
    x = 100
    y = 200
    width = 300
    height = 32


class FakeComponent:
    def get_extents(self, _coord_type):
        return FakeRect()


class FakeNode:
    def __init__(self, name: str, role: str, children=(), process_id: int = 0):
        self._name = name
        self._role = role
        self._children = list(children)
        self._process_id = process_id

    def get_name(self):
        return self._name

    def get_role_name(self):
        return self._role

    def get_process_id(self):
        return self._process_id

    def get_child_count(self):
        return len(self._children)

    def get_child_at_index(self, index):
        return self._children[index]

    def get_component_iface(self):
        return FakeComponent()

    def get_action_iface(self):
        return None

    def get_state_set(self):
        return FakeStateSet()

    def clear_cache(self):
        pass


class FakeStateSet:
    def contains(self, _state):
        return True


class FakeAtspi:
    class CoordType:
        SCREEN = "screen"

    class StateType:
        SHOWING = "showing"
        VISIBLE = "visible"
        FOCUSABLE = "focusable"
        FOCUSED = "focused"
        EDITABLE = "editable"


class LinuxUiContractTests(unittest.TestCase):
    maxDiff = None

    def run_helper(self, *args: str) -> subprocess.CompletedProcess[str]:
        env = os.environ.copy()
        # The host test intentionally proves that a guest-only dependency
        # failure is returned as data, rather than a traceback.  -I also keeps
        # user site packages from accidentally supplying gi on a developer box.
        return subprocess.run(
            [sys.executable, "-I", str(HELPER), *args],
            cwd=ROOT,
            env=env,
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            check=False,
        )

    def json_stdout(self, result: subprocess.CompletedProcess[str]) -> dict:
        self.assertTrue(result.stdout.strip(), result)
        try:
            value = json.loads(result.stdout)
        except json.JSONDecodeError as error:
            self.fail(f"stdout was not one JSON document: {error}: {result.stdout!r}")
        self.assertIsInstance(value, dict)
        return value

    def test_source_compiles_and_does_not_use_a_shell(self) -> None:
        source = HELPER.read_text(encoding="utf-8")
        tree = ast.parse(source, filename=str(HELPER))
        compile(tree, str(HELPER), "exec")
        for node in ast.walk(tree):
            if not isinstance(node, ast.Call):
                continue
            for keyword in node.keywords:
                if keyword.arg == "shell":
                    self.assertNotEqual(
                        getattr(keyword.value, "value", None),
                        True,
                        "guest observations must never be interpolated into a shell command",
                    )

    def test_element_schema_maps_password_role_to_secure_field(self) -> None:
        node = FakeNode("Password", "password_text")
        payload = UI.element_json(UI.NodeRef(node, (0, 1, 4)), FakeAtspi)
        self.assertEqual(
            payload,
            {
                "id": "atspi:0/0/1/4",
                "name": "Password",
                "role": "password text",
                "role_description": "secure text field",
                "is_actionable": True,
                "bounds": {"x": 100, "y": 200, "width": 300, "height": 32},
            },
        )

    def test_element_paths_are_strict_and_resolved_against_a_fresh_tree(self) -> None:
        leaf = FakeNode("Leaf", "button")
        root = FakeNode("Desktop", "desktop", [FakeNode("App", "application", [leaf])])
        resolved = UI.resolve_element(root, "atspi:0/0/0")
        self.assertIs(resolved.node, leaf)
        self.assertEqual(resolved.element_id, "atspi:0/0/0")
        for invalid in ("", "atspi:1/0", "atspi:0/-1", "atspi:0/1/", "atspi:0/1;id"):
            with self.subTest(element_id=invalid), self.assertRaises(UI.UiError) as raised:
                UI.parse_element_id(invalid)
            self.assertEqual(raised.exception.code, "invalid_element_id")

    def test_exact_app_and_window_selection_rejects_ambiguity(self) -> None:
        window = FakeNode("Fixture Window", "frame")
        app = FakeNode("Fixture", "application", [window])
        selected = UI.select_app(FakeNode("Desktop", "desktop", [app]), "Fixture")
        self.assertIs(selected.node, app)
        self.assertIs(UI.select_window(selected, FakeAtspi, "Fixture Window").node, window)

        duplicate_root = FakeNode("Desktop", "desktop", [app, app])
        with self.assertRaises(UI.UiError) as raised:
            UI.select_app(duplicate_root, "Fixture")
        self.assertEqual(raised.exception.code, "ambiguous_app")

        two_windows = UI.NodeRef(
            FakeNode(
                "Fixture",
                "application",
                [window, FakeNode("Fixture Window", "dialog")],
            ),
            (0,),
        )
        with self.assertRaises(UI.UiError) as raised:
            UI.select_window(two_windows, FakeAtspi, "Fixture Window")
        self.assertEqual(raised.exception.code, "ambiguous_window")
        self.assertEqual(
            raised.exception.details["candidates"],
            [
                {
                    "id": "atspi:0/0/0",
                    "title": "Fixture Window",
                    "role": "frame",
                    "pid": 0,
                    "bounds": {"x": 100, "y": 200, "width": 300, "height": 32},
                },
                {
                    "id": "atspi:0/0/1",
                    "title": "Fixture Window",
                    "role": "dialog",
                    "pid": 0,
                    "bounds": {"x": 100, "y": 200, "width": 300, "height": 32},
                },
            ],
        )
        selected_window = UI.select_window(
            two_windows,
            FakeAtspi,
            "Fixture Window",
            "atspi:0/0/1",
        )
        self.assertEqual(selected_window.element_id, "atspi:0/0/1")

    def test_explicit_atspi_window_id_resolves_duplicate_x11_titles_without_ordering(self) -> None:
        window = UI.NodeRef(
            FakeNode("Fixture Window", "frame", process_id=222),
            (0, 0),
        )
        app = UI.NodeRef(FakeNode("Fixture", "application", [window.node]), (0,))

        def completed(stdout: str = "", returncode: int = 0):
            return subprocess.CompletedProcess([], returncode, stdout, "")

        def fake_run_quiet(argv, **_kwargs):
            if argv[:4] == ["xdotool", "search", "--onlyvisible", "--name"]:
                return completed("100\n200\n")
            if argv[:2] == ["xdotool", "getwindowname"]:
                return completed("Fixture Window\n")
            if argv[:3] == ["xwininfo", "-stats", "-id"]:
                return client_info(100 if argv[-1] == "100" else 500)
            if argv[:2] == ["xdotool", "getwindowpid"]:
                return completed("111\n" if argv[-1] == "100" else "222\n")
            if argv == ["xprop", "-root", "_NET_CLIENT_LIST"]:
                return completed("_NET_CLIENT_LIST:  no such atom on any window.\n")
            self.fail(f"unexpected xdotool call: {argv}")

        with mock.patch.object(UI, "run_quiet", side_effect=fake_run_quiet):
            self.assertEqual(UI.x11_client(FakeAtspi, app, window, True)["id"], "200")

    def test_x11_window_selection_filters_mutter_frames_through_ewmh_clients(self) -> None:
        window = UI.NodeRef(FakeNode("Probe Window", "frame", process_id=222), (0, 0))
        app = UI.NodeRef(FakeNode("Fixture", "application", [window.node]), (0,))

        def completed(stdout: str = "", returncode: int = 0):
            return subprocess.CompletedProcess([], returncode, stdout, "")

        def shared_xdotool(argv):
            if argv[:4] == ["xdotool", "search", "--onlyvisible", "--name"]:
                return completed("100\n200\n")
            if argv[:2] == ["xdotool", "getwindowname"]:
                return completed("Probe Window\n")
            if argv[:3] == ["xwininfo", "-stats", "-id"]:
                return client_info()
            if argv[:2] == ["xdotool", "getwindowpid"]:
                return completed("999\n" if argv[-1] == "100" else "222\n")
            return None

        def mutter_frame_and_client(argv, **_kwargs):
            result = shared_xdotool(argv)
            if result is not None:
                return result
            if argv == ["xprop", "-root", "_NET_CLIENT_LIST"]:
                return completed("_NET_CLIENT_LIST(WINDOW): window id # 0xc8\n")
            self.fail(f"unexpected window lookup call: {argv}")

        with mock.patch.object(UI, "run_quiet", side_effect=mutter_frame_and_client):
            self.assertEqual(UI.x11_client(FakeAtspi, app, window, False)["id"], "200")

        def two_real_clients(argv, **_kwargs):
            result = shared_xdotool(argv)
            if result is not None:
                return result
            if argv == ["xprop", "-root", "_NET_CLIENT_LIST"]:
                return completed("_NET_CLIENT_LIST(WINDOW): window id # 0x64, 0xc8\n")
            self.fail(f"unexpected window lookup call: {argv}")

        with (
            mock.patch.object(UI, "run_quiet", side_effect=two_real_clients),
            self.assertRaises(UI.UiError) as raised,
        ):
            UI.x11_client(FakeAtspi, app, window, False)
        self.assertEqual(raised.exception.code, "ambiguous_window")

        def no_ewmh_property(argv, **_kwargs):
            result = shared_xdotool(argv)
            if result is not None:
                return result
            if argv == ["xprop", "-root", "_NET_CLIENT_LIST"]:
                return completed("_NET_CLIENT_LIST:  no such atom on any window.\n")
            self.fail(f"unexpected window lookup call: {argv}")

        with (
            mock.patch.object(UI, "run_quiet", side_effect=no_ewmh_property),
            self.assertRaises(UI.UiError) as raised,
        ):
            UI.x11_client(FakeAtspi, app, window, False)
        self.assertEqual(raised.exception.code, "ambiguous_window")

    def test_same_process_chooser_ids_with_missing_origins_cannot_choose_a_client(self) -> None:
        dialogs = [FakeNode("Open", "dialog", process_id=123) for _ in range(2)]
        for node in dialogs:
            node.get_component_iface = lambda: mock.Mock(
                get_extents=lambda _: argparse.Namespace(x=0, y=0, width=300, height=32)
            )
        root = FakeNode("Desktop", "desktop", [FakeNode("Portal", "application", dialogs)])
        for index, other_pid in ((0, 123), (1, 123), (0, 0), (1, 0), (0, None), (1, None)):
            clients = [client(0, 0)]
            if other_pid is not None:
                clients.append(client(400, 0, xid="43", pid=other_pid))
            args = UI.build_parser().parse_args([
                "click", "--app", "Portal", "--window-title", "Open",
                "--window-id", f"atspi:0/0/{index}", "--coords", "25,15", "--snapshot-id", "unused",
            ])
            with (
                self.subTest(index=index, other_pid=other_pid),
                mock.patch.object(UI, "load_atspi", return_value=FakeAtspi),
                mock.patch.object(UI, "desktop_root", return_value=root),
                mock.patch.object(UI, "x11_window_candidates", return_value=clients),
                mock.patch.object(UI, "ewmh_client_window_ids", return_value={"42", "43"}),
                mock.patch.object(UI, "require_success") as run,
            ):
                with self.assertRaises(UI.UiError) as raised:
                    UI.cmd_click(args)
                self.assertEqual(raised.exception.code, "ambiguous_window")
                run.assert_not_called()

    def test_same_process_windows_require_distinct_matching_geometry(self) -> None:
        dialogs = [FakeNode("Open", "dialog", process_id=123) for _ in range(2)]
        app = UI.NodeRef(FakeNode("Portal", "application", dialogs), (0,))
        windows = list(UI.direct_children(app))
        clients = [client(400, xid="43"), client()]
        with (
            mock.patch.object(UI, "x11_window_candidates", return_value=clients),
            mock.patch.object(UI, "ewmh_client_window_ids", return_value={"42", "43"}),
        ):
            # Two identical nonzero AT-SPI positions could both match XID 42.
            for window in windows:
                with self.assertRaises(UI.UiError) as raised:
                    UI.x11_client(FakeAtspi, app, window, True)
                self.assertEqual(raised.exception.code, "ambiguous_window")
            dialogs[1].get_component_iface = lambda: mock.Mock(
                get_extents=lambda _: argparse.Namespace(x=400, y=200, width=300, height=32)
            )
            self.assertEqual(
                [UI.x11_client(FakeAtspi, app, window, True)["id"] for window in windows],
                ["42", "43"],
            )

    def test_see_persists_the_explicit_window_identity(self) -> None:
        window = UI.NodeRef(FakeNode("Fixture Window", "frame"), (0, 2))
        target = (FakeAtspi, FakeNode("Desktop", "desktop"), None, window)
        with (
            mock.patch.object(UI, "selected_tree", return_value=target),
            mock.patch.object(UI, "x11_client", return_value=client()),
            mock.patch.object(UI, "client_geometry", return_value=client()["bounds"]),
            mock.patch.object(UI, "capture_x11"),
        ):
            payload = UI.cmd_see(
                argparse.Namespace(
                    app="Fixture",
                    window_title="Fixture Window",
                    window_id="atspi:0/2",
                    path="/tmp/fixture.png",
                )
            )
        self.assertEqual(payload["window_id"], "atspi:0/0/2")
        self.assertEqual(payload["window_title"], "Fixture Window")
        self.assertEqual(payload["x11_client"], client())

    def test_see_rejects_movement_during_capture(self) -> None:
        window = UI.NodeRef(FakeNode("Fixture", "frame"), (0, 0))
        args = argparse.Namespace(app="Fixture", path="/tmp/fixture.png")
        with (
            mock.patch.object(UI, "selected_tree", return_value=(FakeAtspi, None, None, window)),
            mock.patch.object(UI, "x11_client", return_value=client()),
            mock.patch.object(UI, "capture_x11"),
            mock.patch.object(UI, "client_geometry", return_value=client(120)["bounds"]),
            self.assertRaises(UI.UiError) as raised,
        ):
            UI.cmd_see(args)
        self.assertEqual(raised.exception.code, "window_changed")

    def test_shell_startup_window_cannot_win_a_launch_race(self) -> None:
        def app(name, pid):
            return FakeNode(name, "application", [FakeNode("Window", "frame")], process_id=pid)

        shell, editor = app("gjs", 123), app("editor-process", 456)
        views = iter([[], [shell], [shell, editor]])

        def desktop(_atspi):
            return FakeNode("Desktop", "desktop", next(views))

        def cgroup(path):
            if str(path) == "/proc/456/cgroup":
                return "0::/user.slice/exuvia-app-demo.service\n"
            return "0::/user.slice/exuvia-app-demo.service-other\n"

        with (
            mock.patch.object(UI, "resolve_launch_token", return_value=(["/bin/wrapper"], "Editor")),
            mock.patch.object(UI, "load_atspi", return_value=FakeAtspi),
            mock.patch.object(UI, "safe_unit_name", return_value="exuvia-app-demo"),
            mock.patch.object(UI, "desktop_root", side_effect=desktop),
            mock.patch.object(UI, "require_success", return_value=""),
            mock.patch.object(UI.time, "sleep"),
            mock.patch.object(Path, "read_text", autospec=True, side_effect=cgroup),
        ):
            payload = UI.cmd_launch(
                argparse.Namespace(launch_token="desktop:fixture", wait_until_ready=True, timeout=1)
            )
        self.assertEqual(payload["app"], "editor-process")

    def test_ambiguous_launch_reports_the_competing_applications_and_windows(self) -> None:
        first = FakeNode(
            "Fixture",
            "application",
            [FakeNode("Main", "frame", process_id=101)],
            process_id=101,
        )
        second = FakeNode(
            "Fixture",
            "application",
            [FakeNode("Helper", "dialog", process_id=202)],
            process_id=202,
        )
        root = FakeNode("Desktop", "desktop", [first, second])
        with (
            mock.patch.object(UI, "resolve_launch_token", return_value=(["fixture"], "Fixture")),
            mock.patch.object(UI, "load_atspi", return_value=FakeAtspi),
            mock.patch.object(UI, "desktop_root", return_value=root),
            mock.patch.object(UI, "require_success", return_value="") as run,
            self.assertRaises(UI.UiError) as raised,
        ):
            UI.cmd_launch(
                argparse.Namespace(
                    launch_token="desktop:fixture",
                    wait_until_ready=True,
                    timeout=1,
                )
            )
        overview, launch = [call.args[0] for call in run.call_args_list]
        self.assertEqual(overview[-3:], ["org.gnome.Shell", "OverviewActive", "<false>"])
        self.assertEqual(launch[0], "systemd-run")
        self.assertEqual(raised.exception.code, "ambiguous_launch")
        candidates = raised.exception.details["candidates"]
        self.assertEqual([candidate["id"] for candidate in candidates], ["atspi:0/0", "atspi:0/1"])
        self.assertEqual([candidate["pid"] for candidate in candidates], [101, 202])
        self.assertEqual(candidates[0]["windows"][0]["title"], "Main")
        self.assertEqual(candidates[1]["windows"][0]["title"], "Helper")

    def test_structured_error_details_are_emitted_in_the_error_payload(self) -> None:
        class FakeParser:
            def parse_args(self, _argv):
                return argparse.Namespace(
                    handler=lambda _args: UI.fail(
                        "ambiguous_window",
                        "two candidates",
                        candidates=[{"id": "atspi:0/0/1"}],
                    )
                )

        output = io.StringIO()
        with (
            mock.patch.object(UI, "build_parser", return_value=FakeParser()),
            contextlib.redirect_stdout(output),
        ):
            self.assertEqual(UI.main([]), 1)
        payload = json.loads(output.getvalue())
        self.assertEqual(
            payload["error"]["candidates"],
            [{"id": "atspi:0/0/1"}],
        )

    def test_help_exposes_the_complete_one_shot_command_surface(self) -> None:
        result = self.run_helper("--help")
        self.assertEqual(result.returncode, 0, result.stderr)
        for command in ("health", "windows", "app", "see", "search", "click", "type", "set-text", "scroll"):
            self.assertIn(command, result.stdout)
        see_help = self.run_helper("see", "--help")
        self.assertEqual(see_help.returncode, 0, see_help.stderr)
        self.assertIn("--window-id", see_help.stdout)

    def test_missing_atspi_is_a_normalized_json_failure(self) -> None:
        result = self.run_helper("health", "--json")
        self.assertNotEqual(result.returncode, 0)
        payload = self.json_stdout(result)
        self.assertIs(payload.get("success"), False)
        self.assertIsInstance(payload.get("error"), dict)
        self.assertIsInstance(payload["error"].get("code"), str)
        self.assertTrue(payload["error"]["code"])
        self.assertIsInstance(payload["error"].get("message"), str)
        self.assertTrue(payload["error"]["message"])
        self.assertNotIn("Traceback", result.stdout + result.stderr)

    def test_profile_probe_creates_and_removes_an_app_config_as_the_desktop_user(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            config = Path(directory) / ".config"
            uid = os.geteuid()
            self.assertFalse(UI.profile_writable(config, uid))
            config.mkdir()
            self.assertTrue(UI.profile_writable(config, uid))
            self.assertEqual(list(config.iterdir()), [])
            self.assertFalse(UI.profile_writable(config, uid + 1))
            link = config.with_name("link")
            link.symlink_to(config)
            self.assertFalse(UI.profile_writable(link, uid))
            with mock.patch.object(Path, "write_bytes", side_effect=PermissionError):
                self.assertFalse(UI.profile_writable(config, uid))
            self.assertEqual(list(config.iterdir()), [])

    def test_health_success_has_the_exact_normalized_schema(self) -> None:
        desktop = FakeNode("Desktop", "desktop", [FakeNode("Fixture", "application")])

        def fake_require_success(argv, **_kwargs):
            if argv[0] == "xdpyinfo":
                return "  dimensions:    1440x900 pixels (381x238 millimeters)\n"
            return "42\n"

        with (
            mock.patch.object(UI, "load_atspi", return_value=FakeAtspi),
            mock.patch.object(UI, "desktop_root", return_value=desktop),
            mock.patch.object(
                UI, "require_success", side_effect=fake_require_success
            ) as require_success,
            mock.patch.object(UI, "capture_x11"),
            mock.patch.object(UI, "profile_writable", return_value=True) as profile,
            mock.patch("pwd.getpwnam", return_value=mock.Mock(pw_uid=1000)),
            mock.patch.dict(os.environ, {"DISPLAY": ":0", "XDG_SESSION_TYPE": "x11"}),
        ):
            payload = UI.cmd_health(argparse.Namespace())
        profile.assert_called_once_with(Path("/home/admin/.config"), 1000)
        require_success.assert_any_call(
            ["xdotool", "mousemove_relative", "--sync", "0", "0"],
            code="input_unavailable",
        )
        self.assertFalse(
            any(
                call.args and call.args[0] == ["xdotool", "getactivewindow"]
                for call in require_success.call_args_list
            )
        )
        self.assertEqual(
            payload,
            {
                "session_type": "x11",
                "display": ":0",
                "atspi": True,
                "capture": True,
                "input": True,
                "profile_writable": True,
                "resolution": "1440x900",
            },
        )

    def test_see_snapshot_matches_the_secret_validator_contract(self) -> None:
        field = FakeNode("Password", "password_text")
        window = FakeNode("Fixture Window", "frame", [field])
        window_ref = UI.NodeRef(window, (0, 0))
        target = (FakeAtspi, FakeNode("Desktop", "desktop"), None, window_ref)
        args = argparse.Namespace(
            app="Fixture", window_title="Fixture Window", path="/tmp/fixture.png"
        )
        with (
            mock.patch.object(UI, "selected_tree", return_value=target),
            mock.patch.object(UI, "x11_client", return_value=client()),
            mock.patch.object(UI, "client_geometry", return_value=client()["bounds"]),
            mock.patch.object(UI, "capture_x11") as capture,
        ):
            payload = UI.cmd_see(args)
        self.assertRegex(payload["snapshot_id"], r"^sha256:[0-9a-f]{64}$")
        self.assertEqual(payload["app"], "Fixture")
        self.assertEqual(payload["window_title"], "Fixture Window")
        self.assertEqual(payload["image_path"], "/tmp/fixture.png")
        self.assertEqual(payload["ui_elements"][1]["id"], "atspi:0/0/0/0")
        self.assertEqual(payload["ui_elements"][1]["role_description"], "secure text field")
        self.assertIs(payload["ui_elements"][1]["is_actionable"], True)
        capture.assert_called_once_with("42", "/tmp/fixture.png")

    def test_typed_value_is_omitted_even_when_the_action_fails(self) -> None:
        secret = "linux-ui-secret-sentinel-97b1"
        result = self.run_helper("type", secret, "--app", "Fixture", "--json")
        self.assertNotEqual(result.returncode, 0)
        payload = self.json_stdout(result)
        self.assertIs(payload.get("success"), False)
        self.assertNotIn(secret, result.stdout)
        self.assertNotIn(secret, result.stderr)

    def test_invalid_launch_token_is_rejected_without_running_it(self) -> None:
        sentinel = "not-a-supported-launch-token-8c32"
        result = self.run_helper(
            "app", "launch", sentinel, "--wait-until-ready", "--json"
        )
        self.assertNotEqual(result.returncode, 0)
        payload = self.json_stdout(result)
        self.assertIs(payload.get("success"), False)
        self.assertIn("error", payload)

    def test_exec_launch_token_requires_an_absolute_executable_file(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            executable = Path(directory) / "Fixture.AppImage"
            executable.write_bytes(b"fixture")
            executable.chmod(0o755)
            argv, app_name = UI.resolve_launch_token(f"exec:{executable}")
            self.assertEqual(argv, [str(executable)])
            self.assertEqual(app_name, "Fixture.AppImage")
        for token in ("exec:relative.AppImage", "desktop:../escape", "https://example.invalid/app"):
            with self.subTest(token=token), self.assertRaises(UI.UiError) as raised:
                UI.resolve_launch_token(token)
            self.assertIn(raised.exception.code, {"invalid_launch_token", "desktop_entry_not_found"})

    def test_desktop_launch_token_accepts_a_space_in_the_entry_id(self) -> None:
        # A desktop entry ID can include a space in its filename.
        with tempfile.TemporaryDirectory() as directory:
            applications = Path(directory) / "applications"
            applications.mkdir()
            (applications / "Example Editor.desktop").write_text(
                "[Desktop Entry]\nType=Application\nName=Example Editor\n"
                "Exec=example-editor\n",
                encoding="utf-8",
            )
            previous = os.environ.get("XDG_DATA_DIRS")
            os.environ["XDG_DATA_DIRS"] = directory
            try:
                resolved = UI.desktop_entry_path("Example Editor")
                self.assertEqual(resolved, applications / "Example Editor.desktop")
                for token in ("../escape", "sub/entry", ".hidden", " leading"):
                    with self.subTest(token=token), self.assertRaises(UI.UiError) as raised:
                        UI.desktop_entry_path(token)
                    self.assertEqual(raised.exception.code, "invalid_launch_token")
            finally:
                if previous is None:
                    os.environ.pop("XDG_DATA_DIRS", None)
                else:
                    os.environ["XDG_DATA_DIRS"] = previous

    def test_scroll_direction_and_amount_are_validated_by_the_cli(self) -> None:
        for invalid_args in (
            ("scroll", "--direction", "sideways", "--amount", "1", "--app", "Fixture", "--json"),
            ("scroll", "--direction", "down", "--amount", "0", "--app", "Fixture", "--json"),
            ("scroll", "--direction", "down", "--amount", "-1", "--app", "Fixture", "--json"),
        ):
            with self.subTest(args=invalid_args):
                result = self.run_helper(*invalid_args)
                self.assertNotEqual(result.returncode, 0)

    def test_clear_and_literal_text_are_mutually_exclusive(self) -> None:
        secret = "must-not-be-echoed-during-validation-5c10"
        result = self.run_helper(
            "type", secret, "--clear", "--app", "Fixture", "--json"
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertNotIn(secret, result.stdout)
        self.assertNotIn(secret, result.stderr)

    def test_window_activation_without_keyboard_focus_never_sends_input(self) -> None:
        window = UI.NodeRef(FakeNode("Target", "frame"), (0, 0))
        target = (FakeAtspi, None, None, window)
        for focus in ("", "43\n", "42\n43\n"):
            with (
                self.subTest(focus=focus),
                mock.patch.object(UI, "selected_tree", return_value=target),
                mock.patch.object(UI, "x11_client", return_value=client()),
                mock.patch.object(UI, "require_success", return_value=focus) as run,
            ):
                with self.assertRaises(UI.UiError) as raised:
                    UI.cmd_type(argparse.Namespace(clear=False, text="never-send"))
                self.assertEqual(raised.exception.code, "window_focus_failed")
                self.assertNotIn("never-send", repr(run.call_args_list))

    def test_reused_password_path_must_still_point_to_a_visible_password(self) -> None:
        field = FakeNode("Field", "text")
        frame = FakeNode("Target", "frame", [field])
        target = (FakeAtspi, FakeNode("Desktop", "desktop", [frame]), None, UI.NodeRef(frame, (0,)))
        args = argparse.Namespace(element_id="atspi:0/0/0", require_password=True)
        with (
            mock.patch.object(UI, "selected_tree", return_value=target),
            mock.patch.object(UI, "activate_window") as activate,
            mock.patch.object(UI, "is_visible", return_value=False) as visible,
        ):
            for role, shown in [("text", True), ("password text", False)]:
                field._role = role
                visible.return_value = shown
                with self.assertRaisesRegex(UI.UiError, "password"):
                    UI.cmd_click(args)
            activate.assert_not_called()

    def test_guest_keyboard_uses_stdin_only_and_preserves_input_bytes(self) -> None:
        helper = HELPER.with_name("type-secret.sh").read_text()
        # Substitute only guest binaries. The marker is synthetic and exercises
        # both whitespace and multibyte input without accessing a Keychain.
        commands = """
focus() { [[ "$*" == *--require-password* ]] && ! read -r unexpected; }
keyboard() {
    if [[ $1 == key ]]; then ! read -r unexpected; return; fi
    [[ "$*" == "type --clearmodifiers --delay 1 --file -" ]] || exit 73
    /bin/cat >&3
}
exec 3>&1
"""
        script = commands + helper.replace("/usr/local/bin/exuvia-linux-ui", "focus").replace("/usr/bin/xdotool", "keyboard")
        self.assertNotIn('/usr/bin/printf', script)
        marker = "  -λ $0 #\\  ".encode()
        for data, code in [(marker + b"\n", 0), (b"\n", 13), (b"a\nb\n", 13), (b"\xff\n", 13)]:
            with self.subTest(code=code):
                result = subprocess.run(
                    ["/bin/bash", "-c", script, "guest", "type", "app", "title", "atspi:0/1", "5", "6"],
                    input=data, capture_output=True, check=False,
                )
                self.assertEqual((result.returncode, result.stdout), (code, marker if code == 0 else b""))

    def test_editable_click_proves_focus_instead_of_invoking_default_action(self) -> None:
        for role in ("entry", "password text", "text"):
            field = FakeNode("Field", role)
            field.get_action_iface = mock.Mock()
            component = mock.Mock()
            field.get_component_iface = lambda: component
            field.clear_cache = mock.Mock()
            frame = FakeNode("Target", "frame", [field])
            root = FakeNode("Desktop", "desktop", [frame])
            args = argparse.Namespace(element_id="atspi:0/0/0")
            target = (FakeAtspi, root, None, UI.NodeRef(frame, (0,)))
            with (
                self.subTest(role=role),
                mock.patch.object(UI, "selected_tree", return_value=target),
                mock.patch.object(UI, "activate_window", return_value="42"),
                mock.patch.object(UI, "require_success", return_value="42\n"),
            ):
                # GTK 4 can report the correct focused editor but reject
                # GrabFocus for a control that already has the insertion point.
                component.grab_focus.return_value = False
                self.assertEqual(UI.cmd_click(args)["element_id"], args.element_id)
                component.grab_focus.assert_not_called()
                field.clear_cache.assert_called_once()
                component.grab_focus.return_value = True
                with mock.patch.object(UI, "state_contains", side_effect=[False, True]):
                    self.assertEqual(UI.cmd_click(args)["element_id"], args.element_id)
                component.grab_focus.assert_called_once()
                for reported in (True, False):
                    component.grab_focus.return_value = reported
                    with (
                        mock.patch.object(UI, "state_contains", return_value=False),
                        mock.patch.object(UI.time, "sleep"),
                        self.assertRaisesRegex(UI.UiError, "focus"),
                    ):
                        UI.cmd_click(args)
                field.get_action_iface.assert_not_called()

    def test_failed_semantic_action_never_replays_as_a_pointer_click(self) -> None:
        row = FakeNode("Home", "list item")
        action = mock.Mock()
        action.get_n_actions.return_value = 1
        action.do_action.return_value = False
        row.get_action_iface = lambda: action
        window = FakeNode("Open", "dialog", [row])
        target = (FakeAtspi, FakeNode("Desktop", "desktop", [window]), None, UI.NodeRef(window, (0,)))
        with (
            mock.patch.object(UI, "selected_tree", return_value=target),
            mock.patch.object(UI, "activate_window", return_value="42"),
            mock.patch.object(UI, "click_point") as click,
            self.assertRaises(UI.UiError) as raised,
        ):
            UI.cmd_click(argparse.Namespace(element_id="atspi:0/0/0"))
        self.assertEqual(raised.exception.code, "action_failed")
        action.do_action.assert_called_once_with(0)
        click.assert_not_called()

    def test_client_origin_ignores_frame_offset_and_rejects_ambiguous_values(self) -> None:
        reply = client_info()
        with mock.patch.object(UI, "run_quiet", return_value=reply) as query:
            self.assertEqual(UI.client_geometry("42"), {"x": 100, "y": 200, "width": 300, "height": 32})
            query.assert_called_once_with(["xwininfo", "-stats", "-id", "42"])
            reply.stdout += "  Absolute upper-left X:  114\n"
            self.assertEqual(UI.client_geometry("42")["width"], 0)

    def test_pointer_fallback_rejects_bogus_portal_bounds(self) -> None:
        row = FakeNode("Home", "list item")
        window = FakeNode("Open", "dialog", [row], process_id=123)
        root = FakeNode("Desktop", "desktop", [window])
        target = (FakeAtspi, root, None, UI.NodeRef(window, (0,)))
        args = argparse.Namespace(element_id="atspi:0/0/0")
        for x, y, width, height in ((0, 0, 76, 36), (110, 211, 0, 2), (400, 200, 10, 10)):
            row.get_component_iface = lambda: mock.Mock(
                get_extents=lambda _: argparse.Namespace(x=x, y=y, width=width, height=height)
            )
            with (
                self.subTest(x=x, y=y),
                mock.patch.object(UI, "selected_tree", return_value=target),
                mock.patch.object(UI, "activate_window", return_value="42"),
                mock.patch.object(UI, "run_quiet", return_value=client_info()),
                mock.patch.object(UI, "require_success") as run,
                self.assertRaises(UI.UiError) as raised,
            ):
                UI.cmd_click(args)
            self.assertEqual(raised.exception.code, "element_not_actionable")
            self.assertFalse(any(c.args[0][1] in ("click", "mousemove") for c in run.call_args_list))

    def test_explicit_coords_use_a_focused_verified_client_only(self) -> None:
        window = UI.NodeRef(FakeNode("Open", "dialog", process_id=123), (0,))
        target = (FakeAtspi, None, None, window)
        snapshot_id = UI.snapshot(FakeAtspi, window, "Portal", client())["snapshot_id"]
        for coords, pid, occupant, focus, final_x, accepted in (
            ("25,15", "123", "42", "42", 100, True),
            ("300,15", "123", "42", "42", 100, False),
            ("25,15", "124", "42", "42", 100, False),
            ("25,15", "123", "99", "42", 100, False),
            ("25,15", "123", "42", "99", 100, False),
            # The pointer still hits the focused client, now at (15, 15).
            ("25,15", "123", "42", "42", 110, False),
        ):
            args = UI.build_parser().parse_args([
                "click", "--app", "Portal", "--window-id", window.element_id, "--coords", coords,
                "--snapshot-id", snapshot_id,
            ])

            def xdotool(argv, **kwargs):
                return {
                    "getdisplaygeometry": "1440 900",
                    "windowactivate": "",
                    "getwindowpid": pid,
                    "getmouselocation": f"X=125\nY=215\nWINDOW={occupant}\n",
                    "getwindowfocus": focus, "click": "", "mousemove": "",
                }[argv[1]]

            with (
                self.subTest(coords=coords, pid=pid, occupant=occupant, focus=focus, final_x=final_x),
                mock.patch.object(UI, "selected_tree", return_value=target),
                mock.patch.object(UI, "x11_client", return_value=client()),
                mock.patch.object(UI, "run_quiet", side_effect=[client_info(), client_info(x=final_x)]),
                mock.patch.object(UI, "require_success", side_effect=xdotool) as run,
            ):
                if accepted:
                    UI.cmd_click(args)
                    run.assert_any_call(["xdotool", "mousemove", "--window", "42", "25", "15"],
                                        code="pointer_move_failed")
                else:
                    with self.assertRaises(UI.UiError):
                        UI.cmd_click(args)
                self.assertEqual(sum(c.args[0][1] == "click" for c in run.call_args_list), int(accepted))

    def test_coordinate_click_checks_the_capture_before_and_after_activation(self) -> None:
        window = UI.NodeRef(FakeNode("Open", "dialog", process_id=123), (0, 0))
        app = UI.NodeRef(FakeNode("Portal", "application", [window.node]), (0,))
        args = UI.build_parser().parse_args([
            "click", "--app", "Portal", "--window-id", window.element_id, "--coords", "270,15",
        ])
        replies = {"getdisplaygeometry": "1440 900", "windowactivate": "", "getwindowfocus": "42"}
        for observed, before, after, reason in (
            (None, client(), client(), "invalid_coords"),
            (client(-80), client(-80), client(), "element_not_actionable"),
            (client(y=-10), client(y=-10), client(), "element_not_actionable"),
            (client(1150), client(1150), client(), "element_not_actionable"),
            (client(y=875), client(y=875), client(), "element_not_actionable"),
            (client(-80), client(), client(), "window_changed"),
            (client(), client(xid="43"), client(xid="43"), "window_changed"),
            (client(), client(width=600), client(width=600), "window_changed"),
            (client(), client(), client(width=600), "window_changed"),
            (client(), client(), client(120), "window_changed"),
        ):
            args.snapshot_id = UI.snapshot(FakeAtspi, window, args.app, observed)["snapshot_id"] if observed else None
            with (
                self.subTest(observed=observed, before=before, after=after),
                mock.patch.object(UI, "selected_tree", return_value=(FakeAtspi, None, app, window)),
                mock.patch.object(UI, "x11_window_candidates", return_value=[before]),
                mock.patch.object(UI, "client_geometry", return_value=after["bounds"]),
                mock.patch.object(UI, "require_success", side_effect=lambda argv, **_: replies[argv[1]]) as run,
            ):
                with self.assertRaises(UI.UiError) as raised:
                    UI.cmd_click(args)
                self.assertEqual(raised.exception.code, reason)
                calls = [c.args[0][1] for c in run.call_args_list]
                self.assertEqual("windowactivate" in calls, observed == before and before != after and reason == "window_changed")
                self.assertNotIn("mousemove", calls)
                self.assertNotIn("click", calls)

    def test_set_text_never_activates_a_sole_client_with_the_wrong_or_missing_pid(self) -> None:
        field = FakeNode("Name", "text")
        window = FakeNode("Save", "dialog", [field], process_id=123)
        root = FakeNode("Desktop", "desktop", [FakeNode("Portal", "application", [window])])
        args = UI.build_parser().parse_args([
            "set-text", "example", "--app", "Portal", "--window-id", "atspi:0/0/0",
            "--element-id", "atspi:0/0/0/0",
        ])
        for pid in (999, 0):
            with (
                self.subTest(pid=pid),
                mock.patch.object(UI, "load_atspi", return_value=FakeAtspi),
                mock.patch.object(UI, "desktop_root", return_value=root),
                mock.patch.object(UI, "x11_window_candidates", return_value=[client(pid=pid)]),
                mock.patch.object(UI, "require_success") as run,
                self.assertRaises(UI.UiError) as raised,
            ):
                UI.cmd_set_text(args)
            self.assertEqual(raised.exception.code, "window_identity_unavailable")
            run.assert_not_called()

    def test_set_text_replaces_only_a_focused_editable_nonsecret_field_and_checks_readback(self) -> None:
        text = "/home/admin/Résumé 1.pdf"
        args = UI.build_parser().parse_args([
            "set-text", text, "--app", "Portal", "--window-id", "atspi:0/0",
            "--element-id", "atspi:0/0/0",
        ])
        for role, focused, readback, accepted in (
            ("text", True, text, True), ("entry", True, text, True),
            ("entry", True, text + "df", False), ("entry", True, text[:-1] + "x", False),
            ("entry", False, text, False), ("password text", True, text, False),
        ):
            field = FakeNode("Location", role)
            field.get_state_set = lambda: mock.Mock(contains=lambda state: state != "focused" or focused)
            field.get_editable_text_iface = mock.Mock()
            field.get_text_iface = mock.Mock()
            frame = FakeNode("Open", "dialog", [field])
            root = FakeNode("Desktop", "desktop", [frame])
            atspi = mock.Mock(StateType=FakeAtspi.StateType, CoordType=FakeAtspi.CoordType)
            atspi.EditableText.set_text_contents.return_value = True
            # GTK4 entries clamp an end offset of -1 to zero. A bounded
            # read alone also misses any completion suffix past its end.
            atspi.Text.get_text.side_effect = lambda _node, start, end: readback[start:max(0, end)]
            atspi.Text.get_character_count.return_value = len(readback)
            target = (atspi, root, None, UI.NodeRef(frame, (0,)))
            with (
                self.subTest(role=role, focused=focused, accepted=accepted),
                mock.patch.object(UI, "selected_tree", return_value=target),
                mock.patch.object(UI, "activate_window", return_value="42"),
                mock.patch.object(UI, "check_focus"),
                mock.patch.object(UI, "require_success") as run,
                mock.patch.object(UI.time, "sleep"),
            ):
                if accepted:
                    self.assertNotIn(text, json.dumps(UI.cmd_set_text(args)))
                else:
                    with self.assertRaises(UI.UiError) as raised:
                        UI.cmd_set_text(args)
                    self.assertNotIn(text, str(raised.exception))
                self.assertEqual(atspi.EditableText.set_text_contents.call_count,
                                 int(focused and role != "password text"))
                run.assert_not_called()

    def test_type_and_scroll_return_only_normalized_action_metadata(self) -> None:
        window = UI.NodeRef(FakeNode("Fixture Window", "frame"), (0, 0))
        target = (FakeAtspi, FakeNode("Desktop", "desktop"), None, window)
        calls = []

        def fake_require_success(argv, **_kwargs):
            calls.append(list(argv))
            return ""

        with (
            mock.patch.object(UI, "selected_tree", return_value=target),
            mock.patch.object(UI, "activate_window", return_value="42") as activate,
            mock.patch.object(UI, "require_success", side_effect=fake_require_success),
        ):
            typed = UI.cmd_type(
                argparse.Namespace(app="Fixture", window_title=None, clear=False, text="sensitive")
            )
            scrolled = UI.cmd_scroll(
                argparse.Namespace(app="Fixture", window_title=None, direction="down", amount=3)
            )

        self.assertEqual(typed, {"action": "type", "value_omitted": True})
        self.assertNotIn("sensitive", json.dumps(typed))
        self.assertIn(["xdotool", "type", "--clearmodifiers", "--delay", "1", "--file", "-"], calls)
        self.assertNotIn("sensitive", repr(calls))
        self.assertEqual(scrolled, {"action": "scroll", "direction": "down", "amount": 3})
        self.assertEqual(activate.call_count, 2)
        self.assertIn(
            ["xdotool", "click", "--repeat", "3", "5"],
            calls,
        )


if __name__ == "__main__":
    unittest.main(verbosity=2)

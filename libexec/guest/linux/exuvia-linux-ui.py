#!/usr/bin/env python3
"""One-shot AT-SPI/X11 UI helper for exuvia's Linux guest."""

from __future__ import annotations

import argparse
import configparser
import hashlib
import json
import os
import pwd
import re
import shlex
import subprocess
import sys
import tempfile
import time
from dataclasses import dataclass
from pathlib import Path
from typing import Any, Iterable, NoReturn, Sequence


class UiError(Exception):
    def __init__(self, code: str, message: str, details: dict[str, Any] | None = None):
        super().__init__(message)
        self.code = code
        self.message = message
        self.details = details or {}


def emit(payload: dict[str, Any]) -> None:
    print(json.dumps(payload, ensure_ascii=False, separators=(",", ":")))


def fail(code: str, message: str, **details: Any) -> NoReturn:
    raise UiError(code, message, details)


def run_quiet(argv: Sequence[str], *, timeout: float = 15, text: str | None = None) -> subprocess.CompletedProcess[str]:
    try:
        return subprocess.run(
            list(argv),
            stdin=subprocess.DEVNULL if text is None else None,
            input=text,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            timeout=timeout,
            check=False,
        )
    except FileNotFoundError:
        fail("tool_not_found", f"required tool is unavailable: {argv[0]}")
    except subprocess.TimeoutExpired:
        fail("tool_timeout", f"tool timed out: {argv[0]}")


def require_success(argv: Sequence[str], *, code: str, timeout: float = 15, text: str | None = None) -> str:
    result = run_quiet(argv, timeout=timeout, text=text)
    if result.returncode != 0:
        if text is not None:
            fail(code, f"{argv[0]} failed")
        detail = result.stderr.strip().splitlines()
        suffix = f": {detail[-1]}" if detail else ""
        fail(code, f"{argv[0]} failed{suffix}")
    return result.stdout


def load_atspi() -> Any:
    try:
        import gi  # type: ignore

        gi.require_version("Atspi", "2.0")
        from gi.repository import Atspi  # type: ignore
    except (ImportError, ValueError) as exc:
        fail("atspi_unavailable", f"AT-SPI could not be initialized: {exc}")
    return Atspi


def safe_call(default: Any, function: Any, *args: Any) -> Any:
    try:
        value = function(*args)
        return default if value is None else value
    except Exception:
        return default


def accessible_name(node: Any) -> str:
    return str(safe_call("", node.get_name))


def role_name(node: Any) -> str:
    return str(safe_call("unknown", node.get_role_name)).lower().replace("_", " ")


def process_id(node: Any) -> int:
    getter = getattr(node, "get_process_id", None)
    if getter is None:
        return 0
    value = safe_call(0, getter)
    try:
        return max(0, int(value))
    except (TypeError, ValueError):
        return 0


def child_count(node: Any) -> int:
    count = safe_call(0, node.get_child_count)
    try:
        return max(0, int(count))
    except (TypeError, ValueError):
        return 0


def child_at(node: Any, index: int) -> Any | None:
    return safe_call(None, node.get_child_at_index, index)


def get_bounds(node: Any, Atspi: Any) -> dict[str, int]:
    component = safe_call(None, node.get_component_iface)
    if component is None:
        return {"x": 0, "y": 0, "width": 0, "height": 0}
    rect = safe_call(None, component.get_extents, Atspi.CoordType.SCREEN)
    if rect is None:
        return {"x": 0, "y": 0, "width": 0, "height": 0}
    return {
        "x": int(getattr(rect, "x", 0)),
        "y": int(getattr(rect, "y", 0)),
        "width": max(0, int(getattr(rect, "width", 0))),
        "height": max(0, int(getattr(rect, "height", 0))),
    }


def state_contains(node: Any, state: Any) -> bool:
    states = safe_call(None, node.get_state_set)
    return bool(states is not None and safe_call(False, states.contains, state))


def is_visible(node: Any, Atspi: Any) -> bool:
    bounds = get_bounds(node, Atspi)
    if bounds["width"] <= 0 or bounds["height"] <= 0:
        return False
    showing = getattr(Atspi.StateType, "SHOWING", None)
    visible = getattr(Atspi.StateType, "VISIBLE", None)
    return bool(
        (showing is None or state_contains(node, showing))
        and (visible is None or state_contains(node, visible))
    )


@dataclass(frozen=True)
class NodeRef:
    node: Any
    path: tuple[int, ...]

    @property
    def element_id(self) -> str:
        suffix = "".join(f"/{part}" for part in self.path)
        return f"atspi:0{suffix}"


def desktop_root(Atspi: Any) -> Any:
    count = int(safe_call(0, Atspi.get_desktop_count))
    if count < 1:
        fail("desktop_not_found", "AT-SPI reported no desktop root")
    root = safe_call(None, Atspi.get_desktop, 0)
    if root is None:
        fail("desktop_not_found", "AT-SPI desktop root is unavailable")
    return root


def direct_children(ref: NodeRef) -> Iterable[NodeRef]:
    for index in range(child_count(ref.node)):
        node = child_at(ref.node, index)
        if node is not None:
            yield NodeRef(node, ref.path + (index,))


def walk(ref: NodeRef, *, max_nodes: int = 10000, max_depth: int = 64) -> Iterable[NodeRef]:
    pending = [ref]
    seen = 0
    while pending:
        current = pending.pop()
        seen += 1
        if seen > max_nodes:
            fail("tree_too_large", "AT-SPI tree exceeds the safe node limit")
        yield current
        if len(current.path) >= max_depth:
            continue
        children = list(direct_children(current))
        pending.extend(reversed(children))


def select_app(root: Any, name: str) -> NodeRef:
    matches = [ref for ref in direct_children(NodeRef(root, ())) if accessible_name(ref.node) == name]
    if not matches:
        fail("app_not_found", f"no AT-SPI application exactly matches {name!r}")
    if len(matches) != 1:
        fail(
            "ambiguous_app",
            f"more than one AT-SPI application exactly matches {name!r}",
            candidates=[application_candidate_json(ref, None) for ref in matches],
        )
    return matches[0]


WINDOW_ROLES = {"alert", "dialog", "file chooser", "frame", "window"}


def top_level_windows(app: NodeRef, Atspi: Any) -> list[NodeRef]:
    children = list(direct_children(app))
    role_matches = [ref for ref in children if role_name(ref.node) in WINDOW_ROLES and is_visible(ref.node, Atspi)]
    return role_matches or [ref for ref in children if is_visible(ref.node, Atspi)]


def window_candidate_json(ref: NodeRef, Atspi: Any) -> dict[str, Any]:
    candidate = {
        "id": ref.element_id,
        "title": accessible_name(ref.node),
        "role": role_name(ref.node),
        "pid": process_id(ref.node),
    }
    if Atspi is not None:
        candidate["bounds"] = get_bounds(ref.node, Atspi)
    return candidate


def application_candidate_json(ref: NodeRef, Atspi: Any) -> dict[str, Any]:
    candidate = {
        "id": ref.element_id,
        "name": accessible_name(ref.node),
        "role": role_name(ref.node),
        "pid": process_id(ref.node),
    }
    if Atspi is not None:
        candidate["windows"] = [
            window_candidate_json(window, Atspi)
            for window in top_level_windows(ref, Atspi)
        ]
    return candidate


def select_window(app: NodeRef, Atspi: Any, title: str | None, window_id: str | None = None) -> NodeRef:
    candidates = top_level_windows(app, Atspi)
    if title is not None:
        candidates = [ref for ref in candidates if accessible_name(ref.node) == title]
    if window_id is not None:
        parse_element_id(window_id)
        candidates = [ref for ref in candidates if ref.element_id == window_id]
    if not candidates:
        labels = []
        if title is not None:
            labels.append(f"titled {title!r}")
        if window_id is not None:
            labels.append(f"with ID {window_id!r}")
        label = f" {' '.join(labels)}" if labels else ""
        fail("window_not_found", f"no visible top-level window{label} was found")
    if len(candidates) != 1:
        label = f" titled {title!r}" if title is not None else ""
        fail(
            "ambiguous_window",
            f"more than one visible top-level window{label} was found",
            candidates=[window_candidate_json(ref, Atspi) for ref in candidates],
        )
    return candidates[0]


def parse_element_id(element_id: str) -> tuple[int, ...]:
    if not re.fullmatch(r"atspi:0(?:/[0-9]+)*", element_id):
        fail("invalid_element_id", "element ID is not a deterministic AT-SPI hierarchy path")
    suffix = element_id[len("atspi:0") :]
    return tuple(int(part) for part in suffix.split("/") if part)


def resolve_element(root: Any, element_id: str) -> NodeRef:
    path = parse_element_id(element_id)
    node = root
    traversed: list[int] = []
    for index in path:
        if index >= child_count(node):
            fail("element_not_found", f"element no longer exists: {element_id}")
        node = child_at(node, index)
        if node is None:
            fail("element_not_found", f"element no longer exists: {element_id}")
        traversed.append(index)
    return NodeRef(node, tuple(traversed))


def ensure_descendant(element: NodeRef, window: NodeRef) -> None:
    if element.path[: len(window.path)] != window.path:
        fail("element_window_mismatch", "element does not belong to the selected app window")


def client_geometry(xid: str) -> dict[str, int]:
    # xdotool getwindowgeometry can count Mutter's frame offset twice.
    # Use the absolute client origin, matching import -window and mousemove --window.
    result = run_quiet(["xwininfo", "-stats", "-id", xid])
    fields = ("Absolute upper-left X", "Absolute upper-left Y", "Width", "Height")
    values = {}
    for key, field in zip(("x", "y", "width", "height"), fields):
        matches = re.findall(rf"^ +{field}: +(-?[0-9]+)$", result.stdout, re.MULTILINE)
        if result.returncode or len(matches) != 1:
            return {"x": 0, "y": 0, "width": 0, "height": 0}
        values[key] = int(matches[0])
    return values


def x11_window_candidates(title: str) -> list[dict[str, Any]]:
    if not title:
        fail("window_identity_unavailable", "selected window has no title for exact X11 resolution")
    pattern = f"^{re.escape(title)}$"
    output = require_success(
        ["xdotool", "search", "--onlyvisible", "--name", pattern],
        code="window_not_found",
    )
    ids = list(dict.fromkeys(line.strip() for line in output.splitlines() if line.strip()))
    exact: list[dict[str, Any]] = []
    for xid in ids:
        if not xid.isdigit():
            continue
        result = run_quiet(["xdotool", "getwindowname", xid])
        if result.returncode != 0 or result.stdout.rstrip("\n") != title:
            continue
        geometry = client_geometry(xid)
        pid = 0
        pid_result = run_quiet(["xdotool", "getwindowpid", xid])
        if pid_result.returncode == 0 and pid_result.stdout.strip().isdigit():
            pid = int(pid_result.stdout.strip())
        exact.append({"id": xid, "title": title, "pid": pid, "bounds": geometry})
    if not exact:
        fail("window_not_found", f"no visible X11 window exactly matches {title!r}")
    return exact


def ewmh_client_window_ids() -> set[str] | None:
    result = run_quiet(["xprop", "-root", "_NET_CLIENT_LIST"])
    if result.returncode != 0 or "no such atom" in result.stdout.lower():
        return None
    if "_NET_CLIENT_LIST" not in result.stdout:
        return None
    return {
        str(int(value, 16))
        for value in re.findall(r"0x[0-9A-Fa-f]+", result.stdout)
    }


def x11_client(Atspi: Any, app: NodeRef, window: NodeRef, explicit: bool) -> dict[str, Any]:
    title = accessible_name(window.node)
    candidates = x11_window_candidates(title)
    if len(candidates) > 1:
        client_ids = ewmh_client_window_ids()
        if client_ids is not None:
            candidates = [
                candidate
                for candidate in candidates
                if str(candidate["id"]) in client_ids
            ]
            if not candidates:
                fail("window_not_found", f"no visible X11 client window exactly matches {title!r}")
    # A missing PID is not evidence that a same-title client belongs to
    # another process. Even a sole candidate must match the selected app.
    expected_pid = process_id(window.node)
    if len(candidates) > 1 and (not explicit or any(c["pid"] <= 0 for c in candidates)):
        fail("ambiguous_window", "cannot distinguish same-title X11 clients", candidates=candidates)
    matches = [c for c in candidates if c["pid"] == expected_pid]
    if expected_pid <= 0 or not matches:
        fail("window_identity_unavailable", "X11 client does not match the accessible window process")
    peers = [ref for ref in top_level_windows(app, Atspi)
             if accessible_name(ref.node) == title and process_id(ref.node) in (0, expected_pid)]
    if (len(peers) == len(matches) == 1 and peers[0].path == window.path
            and process_id(peers[0].node) == expected_pid):
        return matches[0]
    # Require a one-to-one mapping in both directions. Some portals give
    # every dialog identical bounds or the placeholder origin (0, 0).
    if not explicit or len(peers) != len(matches):
        fail("ambiguous_window", "the accessible windows and X11 clients do not correspond")
    selected = None
    for peer in peers:
        bounds = get_bounds(peer.node, Atspi)
        exact = [client for client in matches if client["bounds"] == bounds]
        if (len(exact) != 1 or process_id(peer.node) != expected_pid
                or (bounds["x"], bounds["y"]) == (0, 0)
                or bounds["width"] <= 0 or bounds["height"] <= 0):
            fail("ambiguous_window", "cannot map each accessible window to a distinct X11 client")
        matches.remove(exact[0])
        if peer.path == window.path:
            selected = exact[0]
    if selected is None:
        fail("window_not_found", "the selected accessible window disappeared")
    return selected


def check_focus(xid: str) -> None:
    # _NET_ACTIVE_WINDOW can still name our application while the shell
    # owns keyboard input. Check the actual X11 focus before sending keys.
    focused = require_success(["xdotool", "getwindowfocus"], code="window_focus_failed")
    if focused.strip() != xid:
        fail("window_focus_failed", "the selected X11 window does not have keyboard focus")


def activate_client(client: dict[str, Any]) -> str:
    xid = client["id"]
    require_success(
        ["xdotool", "windowactivate", "--sync", xid],
        code="window_activation_failed",
    )
    check_focus(xid)
    return xid


def activate_window(Atspi: Any, app: NodeRef, window: NodeRef, explicit: bool) -> str:
    return activate_client(x11_client(Atspi, app, window, explicit))


def action_count(node: Any) -> int:
    action = safe_call(None, node.get_action_iface)
    if action is None:
        return 0
    try:
        return max(0, int(safe_call(0, action.get_n_actions)))
    except (TypeError, ValueError):
        return 0


TEXT_ROLES = {"entry", "password text", "text"}


def element_json(ref: NodeRef, Atspi: Any) -> dict[str, Any]:
    role = role_name(ref.node)
    role_description = "secure text field" if role == "password text" else role
    focusable = getattr(Atspi.StateType, "FOCUSABLE", None)
    editable = getattr(Atspi.StateType, "EDITABLE", None)
    bounds = get_bounds(ref.node, Atspi)
    actionable = bool(
        action_count(ref.node) > 0
        or role in TEXT_ROLES
        or (focusable is not None and state_contains(ref.node, focusable))
        or (editable is not None and state_contains(ref.node, editable))
    ) and bounds["width"] > 0 and bounds["height"] > 0
    return {
        "id": ref.element_id,
        "name": accessible_name(ref.node),
        "role": role,
        "role_description": role_description,
        "is_actionable": actionable,
        "bounds": bounds,
    }


def selected_tree(args: argparse.Namespace) -> tuple[Any, Any, NodeRef, NodeRef]:
    Atspi = load_atspi()
    root = desktop_root(Atspi)
    app = select_app(root, args.app)
    window = select_window(app, Atspi, args.window_title, getattr(args, "window_id", None))
    return Atspi, root, app, window


def capture_x11(xid: str, path: str) -> None:
    if not path:
        fail("invalid_image_path", "image path must not be empty")
    target = Path(path)
    if target.exists() and not target.is_file():
        fail("invalid_image_path", "image path does not name a regular file")
    require_success(["import", "-window", xid, path], code="capture_failed", timeout=30)
    try:
        header = target.read_bytes()[:8]
        size = target.stat().st_size
    except OSError as exc:
        fail("capture_failed", f"captured image is unavailable: {exc}")
    if size <= 8 or header != b"\x89PNG\r\n\x1a\n":
        fail("capture_failed", "capture did not produce a nonempty PNG")


def profile_writable(config: Path, uid: int) -> bool:
    # Probe the default profile as the actual desktop user, without repairing
    # a clone or leaving an application directory behind.
    try:
        if uid == 0 or os.geteuid() != uid or config.is_symlink() or config.stat().st_uid != uid:
            return False
        with tempfile.TemporaryDirectory(dir=config, prefix=".exuvia-profile-") as directory:
            (Path(directory) / "settings").write_bytes(b"probe")
        return True
    except OSError:
        return False


def cmd_health(_args: argparse.Namespace) -> dict[str, Any]:
    Atspi = load_atspi()
    root = desktop_root(Atspi)
    apps = list(direct_children(NodeRef(root, ())))
    if not apps:
        fail("atspi_unready", "AT-SPI desktop has no top-level application")

    resolution = ""
    xdpyinfo = require_success(["xdpyinfo"], code="x11_unavailable")
    match = re.search(r"dimensions:\s+(\d+x\d+)\s+pixels", xdpyinfo)
    if match:
        resolution = match.group(1)
    if not resolution:
        fail("resolution_unavailable", "X11 display resolution could not be determined")

    require_success(
        ["xdotool", "mousemove_relative", "--sync", "0", "0"],
        code="input_unavailable",
    )
    capture_ok = False
    temp_name = ""
    try:
        with tempfile.NamedTemporaryFile(prefix="exuvia-health-", suffix=".png", delete=False) as temp:
            temp_name = temp.name
        capture_x11("root", temp_name)
        capture_ok = True
    finally:
        if temp_name:
            try:
                os.unlink(temp_name)
            except FileNotFoundError:
                pass

    return {
        "session_type": os.environ.get("XDG_SESSION_TYPE", "").lower() or "x11",
        "display": os.environ.get("DISPLAY", ""),
        "atspi": True,
        "capture": capture_ok,
        "input": True,
        "profile_writable": profile_writable(Path("/home/admin/.config"), pwd.getpwnam("admin").pw_uid),
        "resolution": resolution,
    }


def cmd_windows(_args: argparse.Namespace) -> dict[str, Any]:
    Atspi = load_atspi()
    root = desktop_root(Atspi)
    applications = [
        application_candidate_json(ref, Atspi)
        for ref in direct_children(NodeRef(root, ()))
        if accessible_name(ref.node) and top_level_windows(ref, Atspi)
    ]
    client_ids = ewmh_client_window_ids()
    return {
        "applications": applications,
        "ewmh_client_ids": None if client_ids is None else sorted(client_ids, key=int),
    }


def desktop_entry_path(entry_id: str) -> Path:
    # Desktop entry IDs are filenames, and a space is legal in one — "Stock
    # Tracker.desktop" is what a Tauri .deb installs. The previous character class
    # rejected exactly that, so install-artifact.sh emitted desktop:Stock Tracker
    # and this refused the harness's own token. What actually has to be excluded is
    # anything that could escape the applications directory this ID is joined onto.
    if (
        not entry_id
        or entry_id.startswith(".")
        or "/" in entry_id
        or "\\" in entry_id
        or "\x00" in entry_id
        or entry_id != entry_id.strip()
    ):
        fail("invalid_launch_token", "desktop entry ID contains unsupported characters")
    filename = entry_id if entry_id.endswith(".desktop") else f"{entry_id}.desktop"
    data_home = Path(os.environ.get("XDG_DATA_HOME", str(Path.home() / ".local/share")))
    data_dirs = [Path(item) for item in os.environ.get("XDG_DATA_DIRS", "/usr/local/share:/usr/share").split(":") if item]
    matches = [base / "applications" / filename for base in [data_home, *data_dirs]]
    matches = [path for path in matches if path.is_file()]
    if not matches:
        fail("desktop_entry_not_found", f"desktop entry was not found: {filename}")
    if len(matches) != 1:
        fail("ambiguous_desktop_entry", f"desktop entry exists in more than one data directory: {filename}")
    return matches[0]


def resolve_launch_token(token: str) -> tuple[list[str], str]:
    if token.startswith("exec:"):
        path = Path(token[len("exec:") :])
        if not path.is_absolute() or not path.is_file() or not os.access(path, os.X_OK):
            fail("invalid_launch_token", "exec token must name one absolute executable file")
        return [str(path)], path.name
    if not token.startswith("desktop:"):
        fail("invalid_launch_token", "launch token must start with desktop: or exec:")

    path = desktop_entry_path(token[len("desktop:") :])
    parser = configparser.ConfigParser(interpolation=None, strict=True)
    try:
        parser.read(path, encoding="utf-8")
        section = parser["Desktop Entry"]
        raw_exec = section["Exec"]
    except (OSError, KeyError, configparser.Error) as exc:
        fail("invalid_desktop_entry", f"desktop entry cannot be resolved: {exc}")
    try:
        parts = shlex.split(raw_exec, posix=True)
    except ValueError as exc:
        fail("invalid_desktop_entry", f"desktop Exec is invalid: {exc}")
    argv: list[str] = []
    for part in parts:
        if part in {"%f", "%F", "%u", "%U", "%i"}:
            continue
        if part == "%c":
            argv.append(section.get("Name", path.stem))
            continue
        if part == "%k":
            argv.append(str(path))
            continue
        argv.append(part.replace("%%", "%"))
    if not argv or any(re.search(r"%[A-Za-z]", part) for part in argv):
        fail("invalid_desktop_entry", "desktop Exec contains unsupported field codes")
    return argv, section.get("Name", path.stem)


def safe_unit_name(token: str) -> str:
    run_id = os.environ.get("EXUVIA_RUN_ID", "")
    suffix = run_id if re.fullmatch(r"[A-Za-z0-9_.-]+", run_id) else hashlib.sha256(token.encode()).hexdigest()[:16]
    return f"exuvia-app-{suffix}"


def belongs_to_launch(node: Any, unit: str) -> bool:
    # A wrapper can start an application whose AT-SPI name matches neither
    # the desktop file nor its executable. Require the transient systemd unit,
    # including for a child process. A new desktop notification is unrelated.
    pid = process_id(node)
    if pid <= 0:
        return False
    try:
        groups = Path(f"/proc/{pid}/cgroup").read_text()
    except (OSError, UnicodeError):
        return False
    return any(
        line.startswith("0::/") and f"{unit}.service" in line.split("/")
        for line in groups.splitlines()
    )


def cmd_launch(args: argparse.Namespace) -> dict[str, Any]:
    argv, expected_app = resolve_launch_token(args.launch_token)
    unit = safe_unit_name(args.launch_token)
    Atspi = load_atspi()
    desktop_root(Atspi)  # Check the session before starting any process.
    # The login overview can intercept keystrokes as desktop searches even
    # after an application has mapped its window. Leave it before launch.
    require_success(
        ["gdbus", "call", "--session", "--dest", "org.gnome.Shell", "--object-path",
         "/org/gnome/Shell", "--method", "org.freedesktop.DBus.Properties.Set",
         "org.gnome.Shell", "OverviewActive", "<false>"],
        code="overview_unavailable",
    )
    require_success(
        ["systemd-run", "--user", "--collect", "--unit", unit, "--", *argv],
        code="launch_failed",
        timeout=30,
    )
    # GTK often registers the executable basename instead of the desktop name.
    expected_names = {expected_app, os.path.basename(argv[0])}
    launched_app = expected_app
    if args.wait_until_ready:
        deadline = time.monotonic() + args.timeout
        while True:
            try:
                root = desktop_root(Atspi)
                visible_apps = [
                    ref
                    for ref in direct_children(NodeRef(root, ()))
                    if accessible_name(ref.node) and top_level_windows(ref, Atspi)
                ]
                exact = [ref for ref in visible_apps if accessible_name(ref.node) in expected_names]
                matches = exact or [ref for ref in visible_apps if belongs_to_launch(ref.node, unit)]
            except UiError:
                matches = []
            if len(matches) == 1:
                launched_app = accessible_name(matches[0].node)
                break
            if len(matches) > 1:
                fail(
                    "ambiguous_launch",
                    "launch exposed more than one candidate AT-SPI application",
                    candidates=[application_candidate_json(ref, Atspi) for ref in matches],
                )
            if time.monotonic() >= deadline:
                fail("launch_timeout", f"application did not expose one visible AT-SPI window within {args.timeout:g} seconds")
            time.sleep(0.25)
    return {"action": "launch", "unit": unit, "app": launched_app}


def snapshot(Atspi: Any, window: NodeRef, app: str, client: dict[str, Any]) -> dict[str, Any]:
    elements = [element_json(ref, Atspi) for ref in walk(window)]
    bounds = get_bounds(window.node, Atspi)
    digest_input = {
        "app": app,
        "window_id": window.element_id,
        "window_title": accessible_name(window.node),
        "window_bounds": bounds,
        "x11_client": client,
        "ui_elements": elements,
    }
    digest = hashlib.sha256(
        json.dumps(digest_input, ensure_ascii=False, sort_keys=True, separators=(",", ":")).encode("utf-8")
    ).hexdigest()
    return {"snapshot_id": f"sha256:{digest}", **digest_input}


def cmd_see(args: argparse.Namespace) -> dict[str, Any]:
    Atspi, _root, app, window = selected_tree(args)
    client = x11_client(Atspi, app, window, getattr(args, "window_id", None) is not None)
    capture_x11(client["id"], args.path)
    if client_geometry(client["id"]) != client["bounds"]:
        fail("window_changed", "the X11 client moved or resized during capture")
    return {**snapshot(Atspi, window, args.app, client), "image_path": args.path}


def cmd_search(args: argparse.Namespace) -> dict[str, Any]:
    Atspi, _root, _app, window = selected_tree(args)
    if args.name is None and args.role is None:
        fail("invalid_search", "search requires --name and/or --role")
    matches: list[NodeRef] = []
    for ref in walk(window):
        if args.name is not None and accessible_name(ref.node) != args.name:
            continue
        if args.role is not None and role_name(ref.node) != args.role.lower().replace("_", " "):
            continue
        matches.append(ref)
    if not matches:
        fail("element_not_found", "no element exactly matches the search")
    if len(matches) != 1:
        fail("ambiguous_element", "more than one element exactly matches the search")
    return {"element": element_json(matches[0], Atspi)}


def check_visible_client(geometry: dict[str, int]) -> None:
    # ImageMagick clips off-screen captures and can shift the image origin.
    display = require_success(["xdotool", "getdisplaygeometry"], code="resolution_unavailable")
    size = re.fullmatch(r"([0-9]+)\s+([0-9]+)", display.strip())
    if (not size or geometry["x"] < 0 or geometry["y"] < 0
            or geometry["width"] <= 0 or geometry["height"] <= 0
            or geometry["x"] + geometry["width"] > int(size[1])
            or geometry["y"] + geometry["height"] > int(size[2])):
        fail("element_not_actionable", "coordinate clicks require a fully visible X11 client")


def click_point(window: NodeRef, xid: str, *, coords: str | None = None,
                captured: dict[str, int] | None = None, bounds: dict[str, int] | None = None) -> None:
    # Some GTK portal trees return (0, 0) for every control, despite positive
    # sizes. Never treat those missing screen coordinates as the GNOME hot corner.
    geometry = client_geometry(xid)
    if coords is not None and geometry != captured:
        fail("window_changed", "the X11 client moved or resized during activation. Observe again")
    if bounds is not None:
        if (bounds["width"] <= 0 or bounds["height"] <= 0
                or (bounds["x"] == 0 and bounds["y"] == 0)):
            fail("element_not_actionable", "element has no reliable screen position")
        x = bounds["x"] + bounds["width"] // 2 - geometry["x"]
        y = bounds["y"] + bounds["height"] // 2 - geometry["y"]
    else:
        if not coords or not re.fullmatch(r"[0-9]{1,6},[0-9]{1,6}", coords):
            fail("invalid_coords", "expected window-relative X,Y")
        x, y = map(int, coords.split(","))
    if not (0 <= x < geometry["width"] and 0 <= y < geometry["height"]):
        fail("element_not_actionable", "click point falls outside the selected X11 client")
    pid = process_id(window.node)
    if pid <= 0 or require_success(["xdotool", "getwindowpid", xid], code="window_identity_unavailable").strip() != str(pid):
        fail("window_identity_unavailable", "X11 client does not match the accessible window process")
    require_success(["xdotool", "mousemove", "--window", xid, str(x), str(y)], code="pointer_move_failed")
    pointer = require_success(["xdotool", "getmouselocation", "--shell"], code="pointer_move_failed")
    values = dict(re.findall(r"^(X|Y|WINDOW)=([0-9]+)$", pointer, re.MULTILINE))
    if values != {"X": str(geometry["x"] + x), "Y": str(geometry["y"] + y), "WINDOW": xid}:
        fail("pointer_move_failed", "pointer is not at the requested point on the selected X11 client")
    # A chooser can move or resize on hover while keeping focus and the
    # pointer inside the same client. Its old screen position is then stale.
    if client_geometry(xid) != geometry:
        fail("pointer_move_failed", "the selected X11 client moved or resized before the click")
    check_focus(xid)
    require_success(["xdotool", "click", "1"], code="click_failed")


def cmd_click(args: argparse.Namespace) -> dict[str, Any]:
    Atspi, root, app, window = selected_tree(args)
    if getattr(args, "coords", None) is not None:
        if not args.window_id or not args.snapshot_id or args.require_password:
            fail("invalid_coords", "coordinate clicks require --window-id and --snapshot-id for a nonsecret target")
        client = x11_client(Atspi, app, window, True)
        check_visible_client(client["bounds"])
        if snapshot(Atspi, window, args.app, client)["snapshot_id"] != args.snapshot_id:
            fail("window_changed", "the selected client or accessibility snapshot changed. Observe again")
        xid = activate_client(client)
        click_point(window, xid, coords=args.coords, captured=client["bounds"])
        return {"action": "click", "window_id": window.element_id, "coords": args.coords}
    if getattr(args, "snapshot_id", None) is not None:
        fail("invalid_coords", "--snapshot-id is only valid with --coords")
    element = resolve_element(root, args.element_id)
    ensure_descendant(element, window)

    role = role_name(element.node)
    if getattr(args, "require_password", False) and (
        role != "password text" or not is_visible(element.node, Atspi)
    ):
        fail("field_changed", "the selected control is no longer a visible password field")
    xid = activate_window(Atspi, app, window, getattr(args, "window_id", None) is not None)
    if role in TEXT_ROLES:
        # A GTK entry's default action can submit the form. It does not
        # establish focus. Prove the exact field and window before returning.
        # Some editors do not implement GrabFocus. They can still prove an
        # existing caret, or gain focus asynchronously on window activation.
        for attempt in range(11):
            if attempt:
                time.sleep(0.025)
            element.node.clear_cache()
            if state_contains(element.node, Atspi.StateType.FOCUSED):
                check_focus(xid)
                return {"action": "click", "element_id": element.element_id}
            if not attempt:
                component = safe_call(None, element.node.get_component_iface)
                if component is not None:
                    safe_call(False, component.grab_focus)
        fail("field_focus_failed", "the selected text field does not have focus")

    action = safe_call(None, element.node.get_action_iface)
    if action is not None and action_count(element.node) > 0:
        if not safe_call(False, action.do_action, 0):
            fail("action_failed", "could not confirm the element action")
    else:
        element.node.clear_cache()
        if not is_visible(element.node, Atspi):
            fail("element_not_actionable", "element is not visible")
        click_point(window, xid, bounds=get_bounds(element.node, Atspi))
    return {"action": "click", "element_id": element.element_id}


def cmd_set_text(args: argparse.Namespace) -> dict[str, Any]:
    """Replace a nonsecret field once, without key-by-key chooser completion."""
    Atspi, root, app, window = selected_tree(args)
    element = resolve_element(root, args.element_id)
    ensure_descendant(element, window)
    xid = activate_window(Atspi, app, window, args.window_id is not None)

    def check_field() -> None:
        element.node.clear_cache()
        if (role_name(element.node) not in {"text", "entry"} or not is_visible(element.node, Atspi)
                or not state_contains(element.node, Atspi.StateType.EDITABLE)
                or not state_contains(element.node, Atspi.StateType.FOCUSED)):
            fail("field_changed", "expected a focused, editable, non-password text field")
        check_focus(xid)

    check_field()
    editable = safe_call(None, element.node.get_editable_text_iface)
    text = safe_call(None, element.node.get_text_iface)
    if editable is None or text is None:
        fail("field_not_editable", "cannot replace and verify the selected field")
    if not safe_call(False, Atspi.EditableText.set_text_contents, editable, args.text):
        fail("set_text_failed", "could not replace the field contents")
    # Check again after GTK has had a chance to process completion. Never
    # submit the form, replay the action or echo either string in a receipt.
    time.sleep(0.25)
    check_field()
    # GTK 4.14 editable fields clamp GetText's -1 end offset to zero.
    # Use character offsets and check the full length separately so a
    # completion suffix beyond the requested range cannot pass unnoticed.
    length = len(args.text)
    if (safe_call(None, Atspi.Text.get_text, text, 0, length) != args.text
            or safe_call(None, Atspi.Text.get_character_count, text) != length):
        fail("text_mismatch", "the field does not contain the exact requested text")
    return {"action": "set-text", "element_id": element.element_id, "value_omitted": True}


def cmd_type(args: argparse.Namespace) -> dict[str, Any]:
    Atspi, _root, app, window = selected_tree(args)
    if args.clear and args.text is not None:
        fail("invalid_type", "type accepts either text or --clear, not both")
    if not args.clear and args.text is None:
        fail("invalid_type", "type requires text or --clear")
    activate_window(Atspi, app, window, getattr(args, "window_id", None) is not None)
    if args.clear:
        require_success(
            ["xdotool", "key", "--clearmodifiers", "ctrl+a", "BackSpace"],
            code="clear_failed",
        )
    else:
        require_success(
            ["xdotool", "type", "--clearmodifiers", "--delay", "1", "--file", "-"],
            text=args.text,
            code="type_failed",
            timeout=30,
        )
    return {"action": "type", "value_omitted": True}


def cmd_scroll(args: argparse.Namespace) -> dict[str, Any]:
    Atspi, _root, app, window = selected_tree(args)
    if args.amount < 1 or args.amount > 100:
        fail("invalid_scroll", "scroll amount must be between 1 and 100")
    activate_window(Atspi, app, window, getattr(args, "window_id", None) is not None)
    button = "4" if args.direction == "up" else "5"
    require_success(
        ["xdotool", "click", "--repeat", str(args.amount), button],
        code="scroll_failed",
    )
    return {"action": "scroll", "direction": args.direction, "amount": args.amount}


def add_target_args(parser: argparse.ArgumentParser) -> None:
    parser.add_argument("--app", required=True)
    parser.add_argument("--window-title")
    parser.add_argument("--window-id")
    parser.add_argument("--json", action="store_true")


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(prog="exuvia-linux-ui")
    sub = parser.add_subparsers(dest="command", required=True)

    health = sub.add_parser("health")
    health.add_argument("--json", action="store_true")
    health.set_defaults(handler=cmd_health)

    windows = sub.add_parser("windows")
    windows.add_argument("--json", action="store_true")
    windows.set_defaults(handler=cmd_windows)

    app = sub.add_parser("app")
    app_sub = app.add_subparsers(dest="app_command", required=True)
    launch = app_sub.add_parser("launch")
    launch.add_argument("launch_token")
    launch.add_argument("--wait-until-ready", action="store_true")
    launch.add_argument("--timeout", type=float, default=60)
    launch.add_argument("--json", action="store_true")
    launch.set_defaults(handler=cmd_launch)

    see = sub.add_parser("see")
    add_target_args(see)
    see.add_argument("--path", required=True)
    see.set_defaults(handler=cmd_see)

    search = sub.add_parser("search")
    add_target_args(search)
    search.add_argument("--name")
    search.add_argument("--role")
    search.set_defaults(handler=cmd_search)

    click = sub.add_parser("click")
    add_target_args(click)
    point = click.add_mutually_exclusive_group(required=True)
    point.add_argument("--element-id")
    point.add_argument("--coords", help="window-relative X,Y from the exact client screenshot")
    click.add_argument("--snapshot-id", help="snapshot_id from the observation used for --coords")
    click.add_argument("--require-password", action="store_true")
    click.set_defaults(handler=cmd_click)

    set_text = sub.add_parser("set-text")
    add_target_args(set_text)
    set_text.add_argument("--element-id", required=True)
    set_text.add_argument("text")
    set_text.set_defaults(handler=cmd_set_text)

    type_parser = sub.add_parser("type")
    add_target_args(type_parser)
    type_parser.add_argument("text", nargs="?")
    type_parser.add_argument("--clear", action="store_true")
    type_parser.set_defaults(handler=cmd_type)

    scroll = sub.add_parser("scroll")
    add_target_args(scroll)
    scroll.add_argument("--direction", required=True, choices=("up", "down"))
    scroll.add_argument("--amount", required=True, type=int)
    scroll.set_defaults(handler=cmd_scroll)

    return parser


def main(argv: Sequence[str] | None = None) -> int:
    try:
        args = build_parser().parse_args(argv)
        if hasattr(args, "timeout") and args.timeout <= 0:
            fail("invalid_timeout", "timeout must be greater than zero")
        data = args.handler(args)
        emit({"success": True, "data": data})
        return 0
    except UiError as exc:
        emit({"success": False, "error": {"code": exc.code, "message": exc.message, **exc.details}})
        return 1
    except KeyboardInterrupt:
        emit({"success": False, "error": {"code": "interrupted", "message": "operation was interrupted"}})
        return 130
    except Exception:
        # Public failures stay normalized. Avoid reflecting untrusted UI or
        # external-tool content from an unexpected exception.
        emit({"success": False, "error": {"code": "internal_error", "message": "unexpected UI helper failure"}})
        return 1


if __name__ == "__main__":
    sys.exit(main())

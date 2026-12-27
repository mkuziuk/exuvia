//! Peekaboo's guest desktop setup, consent renewal and exact-window focus checks.

mod gesture;
mod notifications;

use super::{
    checkpoint::{Checkpoint, Snapshot, same_id},
    evidence, first, posix_ui, send_ui,
};
use crate::{Error, Outcome, Result, Run, check_interrupted, timeline};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::{fs::File, thread, time::Duration};

const CENTER: &str = "UserNotificationCenter";
const RENEWAL: &str = "“Peekaboo” is requesting to bypass the system private window picker and directly access your screen and audio.";

#[derive(Deserialize)]
struct Reply {
    success: bool,
    #[serde(default)]
    data: Value,
    #[serde(default)]
    error: Value,
}

fn saved_ui(run: &Run, name: &str, timeout: u64, args: &[&str]) -> Result<Reply> {
    check_interrupted()?;
    let filename = format!("{name}.json");
    let path = evidence(run, &filename)?;
    let result = send_ui(run, timeout, args, Some(&filename));
    let bytes = super::ui_bytes(&result);
    check_interrupted()?;
    let mut reply: Reply = crate::json::parse_ui(bytes)
        .ok()
        .and_then(|v| crate::json::object(&v))
        .ok_or_else(|| {
            let reason = result
                .as_ref()
                .err()
                .map_or("invalid UI response", |error| error.message.as_str());
            Error::blocked(format!("{reason}; see {}", path.display()))
        })?;
    reply.success &= result.is_ok();
    Ok(reply)
}

pub(super) fn ui(run: &Run, timeout: u64, args: &[&str]) -> Result<Vec<u8>> {
    let gesture = matches!(args[0], "drag" | "swipe");
    if gesture && args.contains(&"--foreground") {
        return crate::transport::with_timeout(Duration::from_secs(timeout), || {
            gesture::dispatch(run, timeout, args)
        });
    }
    let mut verify_click = None;
    if (gesture
        || (matches!(args[0], "click" | "type" | "scroll" | "hotkey" | "press")
            && args.contains(&"--foreground")))
        && args.contains(&"--no-auto-focus")
    {
        let app = option(args, "--app")?;
        let title = option(args, "--window-title")?;
        let window = option(args, "--window-id")?;
        if !app.is_empty() && !window.is_empty() {
            prepare_target(run, app, title, window, args[0])?;
            if args[0] == "click" && args.contains(&"--json") {
                verify_click = Some((app, window));
            }
        }
    }

    let bytes = bridge(run, timeout, args)?;
    if let Some((app, window)) = verify_click {
        let response = crate::json::parse_ui(&bytes)?;
        if response["success"] != true
            || response["data"]["targetApp"] != app
            || !same_id(&response["data"]["targetWindowId"], window)
        {
            return Err(Error::blocked(
                "macOS click was not delivered to the requested app and window",
            ));
        }
    }
    Ok(bytes)
}

fn bridge(run: &Run, timeout: u64, args: &[&str]) -> Result<Vec<u8>> {
    // Both observation and subsequent actions must use the GUI-owned snapshot store.
    let socket = format!("PEEKABOO_BRIDGE_SOCKET={}", run.config.bridge);
    let mut command = vec!["/usr/bin/env", &socket, &run.config.peekaboo];
    command.extend_from_slice(args);
    if !args.contains(&"--bridge-socket") {
        command.extend(["--bridge-socket", &run.config.bridge]);
    }
    posix_ui(run, timeout, &command)
}

pub(super) fn capture_desktop(run: &Run, path: &str) -> Result<Option<(u64, u64)>> {
    // Image mode leaves the exact-window accessibility snapshot intact.
    let args = [
        "image",
        "--mode",
        "screen",
        "--screen-index",
        "0",
        "--format",
        "png",
        "--path",
        path,
    ];
    ui(run, run.config.ui_timeout()?, &args)
        .map_err(|_| Error::blocked("could not capture the macOS desktop"))?;
    desktop_size(run)
}

fn desktop_size(run: &Run) -> Result<Option<(u64, u64)>> {
    // Tart chooses the Mac display size. When start captured the login
    // desktop, require the same dimensions for every app checkpoint.
    let setup = evidence(run, "setup-desktop.png")?;
    if !setup.try_exists()? {
        return Ok(None);
    }
    if !setup.is_file() {
        return Err(Error::blocked("expected a regular desktop screenshot"));
    }
    let mut decoder = png::Decoder::new(std::io::BufReader::new(File::open(setup)?));
    let info = decoder
        .read_header_info()
        .map_err(|_| Error::blocked("invalid desktop screenshot"))?;
    Ok(Some((info.width.into(), info.height.into())))
}

fn option<'a>(args: &[&'a str], flag: &str) -> Result<&'a str> {
    let mut positions = args.iter().enumerate().filter(|(_, arg)| **arg == flag);
    let Some((pos, _)) = positions.next() else {
        return Ok("");
    };
    if positions.next().is_some() || pos + 1 == args.len() {
        return Err(Error::usage(format!("expected one value for {flag}")));
    }
    Ok(args[pos + 1])
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub(super) enum Stage {
    Desktop,
    Prelaunch,
    Focus,
}

pub(super) fn can_renew(run: &Run) -> Result<bool> {
    Ok(!evidence(run, "consent-before.json")?.try_exists()? && run.state()?.confirmed_nonsecret())
}

fn desktop_clear(data: &Snapshot) -> bool {
    data.is_dialog == Some(false)
        && data
            .application_name
            .as_deref()
            .is_some_and(|app| !app.is_empty() && app != CENTER)
}

fn unique<T>(mut matches: impl Iterator<Item = T>) -> Option<T> {
    let item = matches.next()?;
    matches.next().is_none().then_some(item)
}

fn system_app<'a>(apps: &'a Value, bundle: &str, path: &str, policy: &str) -> Option<&'a Value> {
    let list = apps["data"]["applications"].as_array()?;
    let app = unique(list.iter().filter(|app| app["bundleIdentifier"] == bundle))?;
    (apps["success"] == true && app["bundlePath"] == path && app["activationPolicy"] == policy)
        .then_some(app)
}

// On Tahoe, AccessibilityUIServer can own focus indefinitely after login.
// Only the windowless system accessory merits a Finder window. Never change
// focus on the strength of a display name or an ambiguous inventory.
fn login_finder_pid(reply: &Value) -> Option<u64> {
    let apps = reply["data"]["applications"].as_array()?;
    if reply["success"] != true
        || apps.iter().any(|app| {
            !app["isActive"].is_boolean()
                || app["name"] == CENTER
                || app["bundleIdentifier"] == "com.apple.UserNotificationCenter"
        })
    {
        return None;
    }
    let owner = unique(apps.iter().filter(|app| app["isActive"] == true))?;
    if owner["bundleIdentifier"] != "com.apple.AccessibilityUIServer"
        || owner["bundlePath"] != "/System/Library/CoreServices/AccessibilityUIServer.app"
        || owner["activationPolicy"] != "accessory"
        || owner["windowCount"] != 0
    {
        return None;
    }
    let finder = system_app(
        reply,
        "com.apple.finder",
        "/System/Library/CoreServices/Finder.app",
        "regular",
    )?;
    finder["processIdentifier"].as_u64().filter(|&pid| pid > 0)
}

fn prepare_desktop(run: &Run) -> Result<bool> {
    let timeout = run.config.ui_timeout()?;
    let apps = send_ui(
        run,
        timeout,
        &["list", "apps", "--json"],
        Some("setup-apps.json"),
    )?;
    let apps = crate::json::parse_ui(&apps.bytes)?;
    let state = run.state()?;
    run.check_guest(&state)?;
    if !state.confirmed_nonsecret() || state.launch().is_some() {
        return Err(Error::blocked(
            "expected a fresh guest desktop before application setup",
        ));
    }
    notifications::dismiss(run, &apps, timeout)?;
    let Some(pid) = login_finder_pid(&apps) else {
        return Ok(false);
    };
    // This is guest setup. Dispatch directly to Peekaboo so Finder can never
    // issue a product launch receipt or change the recorded installer token.
    let args = [
        "app",
        "launch",
        "com.apple.finder",
        "--wait-until-ready",
        "--json",
    ];
    let write = super::reserve_ui(run, "setup-finder.json")?;
    let result = ui(run, timeout, &args).map(super::UiOutput::raw);
    write(super::ui_bytes(&result))?;
    let reply = crate::json::parse_ui(&result?.bytes)?;
    if reply["success"] != true
        || reply["data"]["action"] != "launch"
        || reply["data"]["bundle_id"] != "com.apple.finder"
        || reply["data"]["pid"] != pid
        || reply["data"]["is_ready"] != true
    {
        return Err(Error::blocked("could not confirm the guest Finder process"));
    }
    Ok(true)
}

pub(super) fn setup(run: &Run, stage: Stage) -> Result<()> {
    let name = match stage {
        Stage::Desktop => "setup-desktop",
        Stage::Prelaunch => "setup-prelaunch",
        Stage::Focus => "setup-focus",
    };
    let checkpoint = Checkpoint::new(run, name)?;
    let opened_finder = stage == Stage::Desktop && prepare_desktop(run)?;
    let screen = checkpoint.capture(&["--mode", "screen"])?;
    if stage != Stage::Focus && desktop_clear(&screen) {
        if stage == Stage::Prelaunch {
            return Ok(());
        }
        // The snapshot identifies the active app. A separate updater or
        // other overlay can still be visible on the desktop.
        let description = if opened_finder {
            if screen.application_name.as_deref() != Some("Finder") {
                return Err(Error::blocked(
                    "expected Finder in the fresh desktop capture",
                ));
            }
            "Opened the guest Finder after a windowless login. Accessibility identified Finder as the active app."
        } else {
            "Captured the guest desktop before installation."
        };
        return attach(run, "Desktop ready", description, Outcome::Pass, name);
    }
    if screen.application_name.as_deref() != Some(CENTER)
        || screen.is_dialog != Some(true)
        || !can_renew(run)?
    {
        return Err(Error::blocked(format!(
            "unexpected guest dialog; inspect evidence/{name}.png"
        )));
    }
    let before =
        Checkpoint::new(run, "consent-before")?.capture(&["--mode", "screen", "--app", CENTER])?;
    let (snapshot, button) = renewal_target(&before).ok_or_else(|| {
        Error::blocked("unrecognized capture dialog; inspect evidence/consent-before.png")
    })?;
    attach(
        run,
        "Peekaboo consent",
        "Identified the guest capture renewal and its unique Allow button.",
        Outcome::Pass,
        "consent-before",
    )?;
    let allow = saved_ui(
        run,
        "consent-allow",
        run.config.ui_timeout()?,
        &[
            "click",
            "--app",
            CENTER,
            "--on",
            button,
            "--snapshot",
            snapshot,
            "--json",
        ],
    )?;
    if !allow.success {
        return Err(Error::blocked("guest capture permission action failed"));
    }
    let after = Checkpoint::new(run, "consent-after")?.capture(&["--mode", "screen"])?;
    if !desktop_clear(&after) {
        return Err(Error::blocked("guest capture dialog did not clear"));
    }
    attach(
        run,
        "Desktop ready",
        "Confirmed the guest capture dialog disappeared.",
        Outcome::Pass,
        "consent-after",
    )
}

fn attach(run: &Run, title: &str, description: &str, status: Outcome, name: &str) -> Result<()> {
    timeline::add(
        &run.id,
        run.results()?,
        title,
        description,
        status,
        timeline::Evidence {
            screenshot: format!("evidence/{name}.png"),
            accessibility: format!("evidence/{name}.json"),
            ..Default::default()
        },
    )
}

fn dialog_target<'a>(
    data: &'a Snapshot,
    app: &str,
    element: &'a Value,
) -> Option<(&'a str, &'a str)> {
    let digits = |s: &str| !s.is_empty() && s.bytes().all(|n| n.is_ascii_digit());
    let snapshot = data.snapshot_id.as_str();
    let (a, b) = snapshot.split_once('-')?;
    let id = element["id"].as_str()?;
    if data.application_name.as_deref() != Some(app)
        || data.is_dialog != Some(true)
        || !digits(a)
        || !digits(b)
        || element["is_actionable"] != true
        || !digits(id.strip_prefix("elem_")?)
        || data.ui_elements.iter().filter(|e| e["id"] == id).count() != 1
    {
        return None;
    }
    Some((snapshot, id))
}

fn renewal_target(data: &Snapshot) -> Option<(&str, &str)> {
    let elements = &data.ui_elements;
    unique(
        elements
            .iter()
            .filter(|e| e["role"] == "other" && e["label"] == RENEWAL),
    )?;
    let button = unique(
        elements
            .iter()
            .filter(|e| e["role"] == "button" && e["label"] == "Allow"),
    )?;
    dialog_target(data, CENTER, button)
}

#[derive(Serialize, PartialEq, Eq)]
struct Window {
    id: u64,
    front: bool,
    #[serde(skip)]
    bounds: Option<[[u32; 2]; 2]>,
}

fn select_window(list: &Value, title: &str, id: &str) -> Option<Window> {
    if list["success"] != true {
        return None;
    }
    let visible = list["data"]["windows"].as_array()?.iter().filter(|w| {
        let name = first([&w["title"], &w["window_title"]])
            .as_str()
            .unwrap_or_default();
        let titled = if title.is_empty() {
            !id.is_empty() || !name.is_empty() || w["subrole"] == "AXStandardWindow"
        } else {
            name == title
        };
        titled
            && first([&w["isOnScreen"], &w["is_on_screen"]]) == true
            && w["isMinimized"] != true
            && w["is_minimized"] != true
            && w["layer"] == 0
            && (id.is_empty() || same_id(&w["window_id"], id))
    });
    let selected = unique(visible)?;
    let id = selected["window_id"].as_u64().filter(|&id| id > 0)?;
    let front = first([&selected["isFrontmost"], &selected["is_frontmost"]]) == true
        && first([&selected["isKeyWindow"], &selected["is_key"]]) == true;
    let bounds = if selected["screenIndex"] == 0 && selected["isOffScreen"] != true {
        Deserialize::deserialize(&selected["bounds"]).ok()
    } else {
        None
    };
    Some(Window { id, front, bounds })
}

fn target_window(run: &Run, app: &str, title: &str, id: &str) -> Result<Window> {
    let bytes = super::ui(
        run,
        run.config.ui_timeout()?,
        &["list", "windows", "--app", app, "--json"],
    )?;
    select_window(&crate::json::parse_ui(&bytes)?, title, id).ok_or_else(|| {
        Error::blocked(
            "expected one visible app window; check list windows and use an exact target",
        )
    })
}

// A renewal can steal focus between observation and a click. Never resolve
// it during typing, after credential entry or by replaying the input.
pub(super) fn prepare_target(
    run: &Run,
    app: &str,
    title: &str,
    id: &str,
    action: &str,
) -> Result<u64> {
    let selected = target_window(run, app, title, id)?;
    if !selected.front {
        if matches!(action, "observe" | "click")
            && can_renew(run)?
            && run
                .state()?
                .launch()
                .is_some_and(|launch| launch.app == app)
        {
            setup(run, Stage::Focus)?;
            activate(run, app, Some(selected.id))?;
            if !target_window(run, app, title, &selected.id.to_string())?.front {
                return Err(Error::blocked("the app window did not regain focus"));
            }
        } else if action != "observe" {
            return Err(Error::blocked(
                "requested macOS window does not own keyboard focus",
            ));
        }
    }
    Ok(selected.id)
}

pub(super) fn activate(run: &Run, app: &str, original: Option<u64>) -> Result<()> {
    // At launch there is no selected window yet. A late renewal during
    // observation or input must retain the pre-renewal window identity.
    let mut renewed = original.is_some();
    loop {
        let name = if renewed { "reactivate" } else { "activate" };
        let reply = saved_ui(
            run,
            name,
            run.config.ui_timeout()?,
            &["app", "switch", "--to", app, "--verify", "--json"],
        )?;
        if reply.success {
            return Ok(());
        }
        match reply.error["message"].as_str() {
            Some("App switch verification failed: frontmost is UserNotificationCenter")
                if !renewed && can_renew(run)? =>
            {
                // This is only a hint to capture. setup verifies the full, fresh dialog.
                setup(run, Stage::Focus)?;
                renewed = true;
            }
            Some("App switch verification failed: frontmost is Finder") => {
                return verify_focus(run, app, renewed, original);
            }
            _ => {
                return Err(Error::blocked(format!(
                    "could not activate the launched app; see evidence/{name}.json"
                )));
            }
        }
    }
}

fn confirmed(run: &Run, window: &Window) -> Result<()> {
    let file = File::create_new(evidence(run, "focus-confirmed.json")?)?;
    serde_json::to_writer(file, window)?;
    Ok(())
}

fn verify_focus(run: &Run, app: &str, renewed: bool, mut original: Option<u64>) -> Result<()> {
    // Finder may be frontmost briefly after renewal. Track one stable window
    // across polling, the optional focus retry and final verification.
    for delay in [250, 500, 1000] {
        check_interrupted()?;
        thread::sleep(Duration::from_millis(delay));
        let Ok(current) = target_window(run, app, "", "") else {
            continue;
        };
        if *original.get_or_insert(current.id) != current.id {
            return Err(Error::blocked(
                "the application window changed during activation",
            ));
        }
        if current.front {
            return confirmed(run, &current);
        }
    }

    let id = original
        .filter(|_| renewed)
        .ok_or_else(|| Error::blocked("could not confirm application focus"))?;
    if !run.state()?.confirmed_nonsecret() {
        return Err(Error::blocked("cannot retry focus after credential entry"));
    }
    let before = Checkpoint::new(run, "focus-before-retry")?.capture(&["--mode", "screen"])?;
    if before.application_name.as_deref() != Some("Finder") || before.is_dialog != Some(false) {
        return Err(Error::blocked(
            "expected a non-dialog Finder desktop before retry",
        ));
    }
    let current = target_window(run, app, "", "")?;
    if current.id != id || current.front {
        return Err(Error::blocked(
            "the application window changed before focus retry",
        ));
    }
    attach(
        run,
        "App activation",
        "Finder retained focus after the capture renewal.",
        Outcome::Blocked,
        "focus-before-retry",
    )?;
    let reply = saved_ui(
        run,
        "focus-retry",
        run.config.ui_timeout()?,
        &[
            "window",
            "focus",
            "--app",
            app,
            "--window-id",
            &id.to_string(),
            "--verify",
            "--json",
        ],
    )?;
    if !reply.success {
        return Err(Error::blocked("window focus retry failed"));
    }
    let focused = target_window(run, app, "", "")?;
    if focused.id != id || !focused.front {
        return Err(Error::blocked(
            "could not confirm focus on the original window",
        ));
    }
    confirmed(run, &focused)?;
    timeline::add(
        &run.id,
        run.results()?,
        "App activation retry",
        "Confirmed that the original application window now has keyboard focus.",
        Outcome::PassWithRetry,
        timeline::Evidence {
            accessibility: "evidence/focus-confirmed.json".into(),
            ..Default::default()
        },
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn finder_requires_a_single_windowless_system_accessory_at_login() {
        let owner = json!({
            "name":"Accessibility", "bundleIdentifier":"com.apple.AccessibilityUIServer",
            "bundlePath":"/System/Library/CoreServices/AccessibilityUIServer.app",
            "isActive":true, "activationPolicy":"accessory", "windowCount":0
        });
        let finder = json!({
            "bundleIdentifier":"com.apple.finder","bundlePath":"/System/Library/CoreServices/Finder.app",
            "isActive":false,"activationPolicy":"regular","processIdentifier":396
        });
        let reply = json!({"success":true,"data":{"applications":[owner, finder]}});
        assert_eq!(login_finder_pid(&reply), Some(396));
        for (index, key, value) in [
            (0, "windowCount", json!(1)),
            (0, "isActive", json!(false)),
            (0, "bundleIdentifier", json!("test.fake")),
            (0, "bundlePath", json!("/tmp/AccessibilityUIServer.app")),
            (1, "bundlePath", json!("/tmp/Finder.app")),
            (1, "isActive", json!(true)),
            (1, "processIdentifier", json!(0)),
        ] {
            let mut changed = reply.clone();
            changed["data"]["applications"][index][key] = value;
            assert_eq!(login_finder_pid(&changed), None);
        }
        for extra in [owner, finder, json!({"name":CENTER,"isActive":false})] {
            let mut changed = reply.clone();
            changed["data"]["applications"]
                .as_array_mut()
                .unwrap()
                .push(extra);
            assert_eq!(login_finder_pid(&changed), None);
        }
    }

    #[test]
    fn permission_requires_a_unique_button_and_exact_snapshot() {
        let dialog = json!({
            "snapshot_id":"12-03", "application_name":CENTER, "is_dialog":true,
            "ui_elements":[
                {"id":"elem_5", "role":"other", "label":RENEWAL},
                {"id":"elem_4","role":"button","label":"Allow","is_actionable":true}
            ]
        });
        let capture = serde_json::from_value(dialog.clone()).unwrap();
        assert_eq!(renewal_target(&capture), Some(("12-03", "elem_4")));
        for (path, value) in [
            ("/snapshot_id", json!("12-03-1")),
            ("/is_dialog", json!(false)),
            ("/application_name", json!("Finder")),
            ("/ui_elements/0/label", json!(format!("{RENEWAL} "))),
            ("/ui_elements/1/is_actionable", json!(false)),
            ("/ui_elements/1/id", json!("elem_5")),
            ("/ui_elements/1/id", json!("elem_")),
        ] {
            let mut altered = dialog.clone();
            *altered.pointer_mut(path).unwrap() = value;
            assert_eq!(
                renewal_target(&serde_json::from_value(altered).unwrap()),
                None
            );
        }
    }

    #[test]
    fn frontmost_windows_still_need_keyboard_focus() {
        let list = json!({"success":true,"data":{"windows":[
            {"window_id":3,"window_title":"Reader","is_on_screen":true,"is_frontmost":true,"is_key":false,"layer":0}
        ]}});
        assert!(!select_window(&list, "Reader", "3").unwrap().front);
        assert!(select_window(&list, "Reader", "4").is_none());
    }
}

//! Both hypervisors must pass the same interactive console, real input,
//! window identity and screenshot checks before publishing readiness.
use crate::{
    Error, Result, Run, append_log, atomic_write, check_interrupted, safe_relative, transport,
    windows, workflow, write_json,
};
use serde_json::{Value, json};
use std::time::{Duration, Instant};

fn expired_logon(console: &Value) -> bool {
    console["passwordExpired"] == true
        && console["logonUI"] == true
        && console["explorerSessions"] == json!([])
}

/// The console bridge and helper proofs are common to both Windows guests.
/// Only a local clone permits Fusion diagnostics or a console capture.
pub fn prepare_console(run: &Run, local: Option<&dyn Fn() -> Result<Value>>) -> Result<()> {
    windows::ship_helpers(run).map_err(|error| match local {
        Some(_) => Error::blocked("the current Windows run-time guest helpers could not be shipped to the clone and proven"),
        None => error,
    })?;
    let mut deadline = crate::lifecycle::Deadline::new(run.config.session_timeout()?);
    let started = Instant::now();
    let mut expiry_probe = local;
    while deadline.next_attempt()? {
        let remaining = deadline.remaining();
        // Give the bridge the last fractional second. The outer deadline
        // still bounds the full request, including SSH and lease renewal.
        let timeout = (remaining.as_secs() + 1).min(15);
        match transport::with_timeout(remaining, || windows::health(run, timeout)) {
            Ok(health) if !deadline.remaining().is_zero() => {
                return write_json(&run.results()?.join("windows-bridge-ready.json"), &health);
            }
            Ok(_) => break,
            Err(error) if local.is_some() => append_log(
                &run.results()?.join("windows-bridge.log"),
                format!(
                    "InteractiveToken health exit {}: {}\n",
                    error.code, error.message
                )
                .as_bytes(),
            ),
            Err(_) => (),
        }
        check_interrupted()?;
        // A couple of quick failures are normal while the desktop starts.
        // Probe once after five seconds, within the same retry budget.
        if started.elapsed() >= Duration::from_secs(5)
            && let Some(diagnose) = expiry_probe.take()
            && let Ok(console) = transport::with_timeout(deadline.remaining(), diagnose)
            && expired_logon(&console)
        {
            return Err(Error::blocked(
                "Windows guest admin logon expired before InteractiveToken startup (see windows-console.json)",
            ));
        }
    }
    check_interrupted()?;
    let Some(diagnose) = local else {
        return Err(Error::blocked(
            "Windows console bridge did not become ready",
        ));
    };
    let _ = diagnose();
    Err(Error::blocked(
        "the InteractiveToken bridge did not match the active admin console session (see windows-console.json and windows-bridge.log)",
    ))
}

struct Proof {
    window: Value,
    capture: Value,
    tree: Value,
    launch: Value,
    width: u64,
    height: u64,
}

impl Proof {
    // WinApp's nested replies travel as strings so PowerShell cannot truncate
    // a deep UIA tree. A window title may change after typing the marker.
    fn parse(output: &Value, marker: &str, image: &str) -> Result<Self> {
        let invalid = || Error::blocked("inconsistent-input-or-capture");
        let nested = |key: &str| -> Result<Value> {
            crate::json::parse_ui(output[key].as_str().ok_or_else(invalid)?.as_bytes())
                .map_err(|_| invalid())
        };
        let launch = &output["launch"];
        let pid = launch["processId"].as_u64().unwrap_or_default();
        if pid == 0 || launch["filePath"] != r"C:\ProgramData\exuvia\runs\template\apps\notepad.exe"
        {
            return Err(Error::blocked("launch-process-id"));
        }
        let window = &output["window"];
        let tree = nested("inspect")?;
        let wait = nested("wait")?;
        let capture = nested("screenshot")?;
        let title = window["title"]
            .as_str()
            .filter(|s| !s.trim().is_empty())
            .ok_or_else(invalid)?;
        let hwnd = windows::hwnd(&window["hwnd"]).map_err(|_| invalid())?;
        let [inspected] = tree["windows"].as_array().ok_or_else(invalid)?.as_slice() else {
            return Err(invalid());
        };
        let path = capture
            .get("filePath")
            .filter(|p| !p.is_null())
            .unwrap_or(&capture["path"]);
        if window["processId"] != pid
            || capture["processId"] != pid
            || windows::hwnd(&inspected["hwnd"]).map_err(|_| invalid())? != hwnd
            || windows::hwnd(&capture["hwnd"]).map_err(|_| invalid())? != hwnd
            || inspected["title"] != title
            || path != image
            || wait["found"] != true
            || wait.get("timedOut").is_some_and(|v| v != false)
            || nested("value")?["text"] != marker
        {
            return Err(invalid());
        }
        // WinApp can exclude up to 64 pixels of chrome from either dimension.
        let dimension = |field: &str| -> Result<u64> {
            let outer = window[field].as_u64().ok_or_else(invalid)?;
            capture[field]
                .as_u64()
                .filter(|n| {
                    (1..=16_384).contains(n)
                        && outer.checked_sub(*n).is_some_and(|delta| delta <= 64)
                })
                .ok_or_else(invalid)
        };
        let width = dimension("width")?;
        let height = dimension("height")?;
        Ok(Self {
            window: window.clone(),
            capture,
            tree,
            launch: launch.clone(),
            width,
            height,
        })
    }

    fn valid_variance(&self, variance: &Value) -> bool {
        variance["nonblank"] == true
            && variance["sampledColors"].as_u64().is_some_and(|n| n > 1)
            && variance["width"] == self.width
            && variance["height"] == self.height
    }
}

fn fixture(run: &Run) -> Result<()> {
    let variance_log = run.results()?.join("windows-pixel-variance.stderr.log");
    let response = match windows::bridge(run, 45, "readiness", &[&run.id], None) {
        Ok(response) => response,
        Err(err) => {
            let body = crate::json::parse(&err.stdout).unwrap_or_default();
            let error = &body["error"];
            let step = match (error["code"].as_str(), error["message"].as_str()) {
                (Some("readiness_failed"), Some(step @ ("launch-fixture" | "fixture-window"))) => {
                    step
                }
                (Some("readiness_failed"), Some("pixel-variance")) => {
                    let detail = error["detail"]
                        .as_str()
                        .unwrap_or("guest pixel proof failed");
                    atomic_write(&variance_log, detail.as_bytes())?;
                    "pixel-variance"
                }
                _ => "interactive-proof",
            };
            return Err(Error::blocked(step));
        }
    };
    let image = format!(r"C:\ProgramData\exuvia\runs\{}\readiness.png", run.id);
    let marker = format!("exuvia windows per-run proof {}", run.id);
    let proof = Proof::parse(&response["output"], &marker, &image)?;
    write_json(
        &run.results()?.join("windows-ui-readiness-list.json"),
        &json!([proof.window]),
    )?;
    write_json(
        &run.results()?.join("windows-ui-readiness-capture.json"),
        &proof.capture,
    )?;
    let variance = &response["output"]["variance"];
    atomic_write(&variance_log, b"")?;
    if !proof.valid_variance(variance) {
        return Err(Error::blocked("pixel-variance-schema"));
    }
    write_json(&run.results()?.join("windows-capture-ready.json"), variance)?;
    // Guest sampling and an independently transferred, decodable PNG are
    // both required. Neither can stand in for the other.
    let destination = safe_relative(run.results()?, "evidence/windows-readiness.png")?;
    workflow::pull_png(run, &image, &destination, Some((proof.width, proof.height)))
        .map_err(|_| Error::blocked("pull-screenshot"))?;
    if destination.symlink_metadata()?.len() < 1024 {
        return Err(Error::blocked("local-screenshot"));
    }
    // The guest already closed this fixture. Never publish its HWND as a target.
    let mut normalized = windows::normalize(run, "inspect", proof.tree, true)?;
    normalized["command"] = json!("readiness");
    normalized["data"]["screenshot"] = proof.capture;
    normalized["data"]["launch"] = proof.launch;
    normalized["data"]["input_proof"] = json!({
        "click":true,"send_input":true,"unlocked_console":true,
        "marker_observed":true,"nonblank":true,"pixel_variance":true
    });
    write_json(&run.results()?.join("windows-ui-ready.json"), &normalized)
}

/// Also used by the remote Windows guest after its own (non-Fusion) boot.
pub fn readiness(run: &Run) -> Result<()> {
    let log = run.results()?.join("windows-ui-readiness.log");
    atomic_write(&log, b"")?;
    fixture(run)
        .inspect_err(|e| append_log(&log, format!("FAILED_STEP={}\n", e.message).as_bytes()))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn expired_password_needs_a_blocked_logon_and_no_desktop() {
        let console = json!({"passwordExpired":true,"logonUI":true,"explorerSessions":[]});
        assert!(expired_logon(&console));
        for (field, value) in [
            ("passwordExpired", json!(false)),
            ("logonUI", json!(false)),
            ("explorerSessions", json!([1])),
            ("explorerSessions", Value::Null),
        ] {
            let mut observed = console.clone();
            observed[field] = value;
            assert!(!expired_logon(&observed));
        }
    }

    fn reply() -> Value {
        json!({
            "launch":{"processId":12, "filePath":r"C:\ProgramData\exuvia\runs\template\apps\notepad.exe"},
            "window":{"processId":12,"hwnd":"0x2a","title":"Notepad","width":1440,"height":900},
            "inspect":r#"{"windows":[{"hwnd":"0x2a","title":"Notepad"}]}"#,
            "screenshot":r#"{"hwnd":"0x2a","processId":12,"windowTitle":"*Notepad","width":1426,"height":893,"path":"image.png"}"#,
            "value":r#"{"text":"typed"}"#, "wait":r#"{"found":true,"timedOut":false}"#
        })
    }

    #[test]
    fn sampling_must_match_the_exact_capture_dimensions() {
        let proof = Proof::parse(&reply(), "typed", "image.png").unwrap();
        let valid = json!({"nonblank":true,"sampledColors":2,"width":1426,"height":893});
        assert!(proof.valid_variance(&valid));
        assert!(!proof.valid_variance(&Value::Null));
        for (field, value) in [
            ("nonblank", json!(false)),
            ("sampledColors", json!(1)),
            ("sampledColors", json!("2")),
            ("width", json!(1440)),
            ("height", json!(900)),
        ] {
            let mut observed = valid.clone();
            observed[field] = value;
            assert!(!proof.valid_variance(&observed));
        }
    }

    #[test]
    fn marker_needs_a_matching_process_window_and_screenshot() {
        let parse = |v| Proof::parse(&v, "typed", "image.png");
        assert!(parse(reply()).is_ok());
        for (field, value) in [
            (
                "inspect",
                r#"{"windows":[{"hwnd":"0x2b","title":"Notepad"}]}"#,
            ),
            ("wait", r#"{"found":true,"timedOut":true}"#),
            ("value", r#"{"text":"old"}"#),
            (
                "screenshot",
                r#"{"hwnd":"0x2a","processId":12,"path":"image.png","width":1,"height":893}"#,
            ),
        ] {
            let mut raw = reply();
            raw[field] = json!(value);
            assert!(parse(raw).is_err(), "{field}");
        }
    }
}

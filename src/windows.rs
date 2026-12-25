//! Windows guest protocol. The controller communicates only via the key-only
//! transport. Fusion and KVM use the same InteractiveToken bridge.
mod helpers;
mod install;
mod normalize;
mod readiness;
mod ui;

use crate::{Error, Result, Run, env_or, pins, transport};
use base64::{Engine, engine::general_purpose::STANDARD};
use serde_json::{Value, json};

pub use helpers::{Helper, helper, ship_helpers};
pub use install::{check_artifact, emulation, install};
pub use normalize::normalize;
pub use readiness::{prepare_console, readiness};
pub use ui::{confirm_observation, ui};

const GUEST_ROOT: &str = r"C:\ProgramData\maclab";
const BRIDGE: &str = "bridge-client.ps1";
const INSTALLER: &str = "install-artifact.ps1";
const RUNNER: &str = "interactive-runner.ps1";

/// Reject UNC paths, device paths, alternate streams and traversal before
/// interpreting a guest path on this non-Windows host.
fn absolute_path(path: &str) -> bool {
    matches!(path.as_bytes(), [drive, b':', b'\\' | b'/', ..] if drive.is_ascii_alphabetic())
        && !path[3..].contains([':', '*', '?', '"', '<', '>', '|'])
        && !path.chars().any(char::is_control)
        && path[3..]
            .split(['\\', '/'])
            .all(|p| !p.trim_matches([' ', '.']).is_empty() && !p.ends_with(' '))
}

/// OpenSSH for Windows expects forward slashes. Permit only the restricted
/// alphabet used by run files, never shell syntax or glob patterns.
pub fn scp_path(path: &str) -> Result<String> {
    if absolute_path(path)
        && path
            .bytes()
            .skip(3)
            .all(|b| b.is_ascii_alphanumeric() || b" ._\\/-".contains(&b))
    {
        return Ok(path.replace('\\', "/"));
    }
    Err(Error::blocked(
        "expected a safe absolute Windows guest path",
    ))
}

/// WinApp emits either a numeric HWND or a decimal/hexadecimal string.
/// Keep the exact spelling for all subsequent actions and comparisons.
pub fn hwnd(handle: &Value) -> Result<String> {
    let invalid = || Error::blocked("invalid Windows window handle");
    if let Some(number) = handle.as_u64().filter(|n| *n > 0) {
        return Ok(number.to_string());
    }
    checked_hwnd(handle.as_str().ok_or_else(invalid)?)
}

pub fn checked_hwnd(text: &str) -> Result<String> {
    let invalid = || Error::blocked("invalid Windows window handle");
    let number = match text.strip_prefix("0x") {
        Some(hex) if hex.bytes().all(|c| c.is_ascii_hexdigit()) => u64::from_str_radix(hex, 16),
        None if !text.starts_with('0') && text.bytes().all(|c| c.is_ascii_digit()) => text.parse(),
        _ => return Err(invalid()),
    };
    number.ok().filter(|n| *n > 0).ok_or_else(invalid)?;
    Ok(text.to_owned())
}

pub fn active_session(response: &Value) -> Result<u64> {
    let session = &response["session"];
    session["sessionId"]
        .as_u64()
        .filter(|&id| (1..u32::MAX as u64).contains(&id) && session["activeConsoleSessionId"] == id)
        .ok_or_else(|| Error::blocked("Windows bridge did not prove the active console session"))
}

// The recorder's console is only for ordinary UI calls. Secrets always
// require a fresh one-shot task, after discarding all recording data.
fn console<'a>(
    state: &'a crate::state::RunState,
    action: &str,
) -> Result<Option<(&'a str, String)>> {
    let Some(crate::video::Video::Recording { console }) = &state.video else {
        return Ok(None);
    };
    if matches!(action, "secret-type" | "secret-clear") || !state.confirmed_nonsecret() {
        return Err(Error::blocked(
            "action unavailable during Windows recording",
        ));
    }
    if !matches!(action, "launch" | "winapp" | "see" | "health") {
        return Ok(None);
    }
    let invalid = || Error::blocked("invalid recorded Windows console");
    let c = console.as_ref().ok_or_else(invalid)?;
    if c.id.len() != 32
        || !c
            .id
            .bytes()
            .all(|c| c.is_ascii_hexdigit() && !c.is_ascii_uppercase())
        || !(1..=i32::MAX as u32).contains(&c.pid)
    {
        return Err(invalid());
    }
    Ok(Some((&c.id, c.pid.to_string())))
}

/// The base64 request contains only public arguments. The optional credential
/// travels directly to SSH stdin and is never part of the command or errors.
pub fn bridge(
    run: &Run,
    timeout: u64,
    action: &str,
    args: &[&str],
    input: Option<&[u8]>,
) -> Result<Value> {
    let secret = matches!(action, "secret-type" | "secret-clear");
    if (action == "secret-type") != input.is_some()
        || input.is_some_and(|s| !(2..=4097).contains(&s.len()) || !s.ends_with(b"\n"))
    {
        return Err(Error::blocked("invalid bridge credential request"));
    }
    let state = run.state()?;
    let client = helpers::resolve(&run.id, state.windows_runtime_helpers.as_deref(), BRIDGE)?;
    let root = env_or("MACLAB_WINDOWS_GUEST_ROOT", GUEST_ROOT);
    let winapp = env_or("MACLAB_WINDOWS_UI", &format!(r"{root}\winapp.exe"));
    let expected_user = transport::user(run, &state)?;
    let request = STANDARD.encode(serde_json::to_vec(&json!({
        "version":1, "action":action, "arguments":args, "winappPath":winapp
    }))?);
    let task_path = env_or("MACLAB_WINDOWS_BRIDGE_TASK_PATH", r"\Maclab\");
    let task_name = env_or("MACLAB_WINDOWS_BRIDGE_TASK_NAME", "Interactive");
    let pipe = env_or("MACLAB_WINDOWS_BRIDGE_PIPE", "maclab-interactive-v1");
    let timeout = timeout.min(60);
    let millis = (timeout * 1000).to_string();
    let mut command = vec![&client, "-RequestBase64", &request, "-TimeoutMs", &millis];
    // The verified client reads winappPath from the request. Pass only
    // overrides for its other defaults to keep the SSH command short.
    for (flag, value, default) in [
        ("-TaskPath", task_path.as_str(), r"\Maclab\"),
        ("-TaskName", task_name.as_str(), "Interactive"),
        ("-PipeName", pipe.as_str(), "maclab-interactive-v1"),
        ("-ExpectedUser", expected_user, "admin"),
    ] {
        if value != default {
            command.extend([flag, value]);
        }
    }
    let console = console(&state, action)?;
    if let Some((id, pid)) = &console {
        command.extend(["-ConsoleId", *id, "-ConsolePid", pid.as_str()]);
    }
    // Console readiness has one outer session budget. Other calls allow SSH
    // to deliver a final response after the guest's action timer expires.
    let outer = if action == "health" {
        timeout
    } else {
        timeout + 5
    };
    let output = transport::windows_helper(run, &command, outer, input)?;
    if !output.status.success() {
        let error = Error::new(
            output.status.code().unwrap_or(1),
            "interactive Windows bridge failed",
        );
        return Err(if secret {
            error
        } else {
            error.with_stdout(output.stdout)
        });
    }
    let response = if action == "winapp" {
        crate::json::parse_ui(&output.stdout)
    } else {
        crate::json::parse(&output.stdout)
    }
    .map_err(|_| Error::blocked("invalid Windows bridge response"))?;
    active_session(&response)?;
    let session = &response["session"];
    if response["success"] != true
        || response["exitCode"] != 0
        || !response["error"].is_null()
        || !session["pid"]
            .as_u64()
            .is_some_and(|pid| (1..=i32::MAX as u64).contains(&pid))
        || !session["user"]
            .as_str()
            .and_then(|s| s.rsplit('\\').next())
            .is_some_and(|s| s.eq_ignore_ascii_case(expected_user))
    {
        return Err(Error::blocked("Windows bridge did not confirm success"));
    }
    Ok(response)
}

pub fn health(run: &Run, timeout: u64) -> Result<Value> {
    let response = bridge(run, timeout, "health", &[], None)?;
    let output = &response["output"];
    let valid_acl = output["pipeAclSids"].as_array().is_some_and(|sids| {
        sids.len() == 2
            && sids.iter().any(|sid| sid == "S-1-5-18")
            && sids.iter().any(|sid| {
                sid.as_str()
                    .and_then(|s| s.strip_prefix("S-1-5-21-"))
                    .is_some_and(|suffix| suffix.split('-').all(|id| id.parse::<u32>().is_ok()))
            })
    });
    if output["interactive"] != true
        || output["pipeFirstInstance"] != true
        || output["pipeRejectRemoteClients"] != true
        || output["pipeInstances"] != 1
        || !valid_acl
        || !output["winappVersion"].as_str().is_some_and(|s| {
            s.split(|c: char| !c.is_ascii_digit() && c != '.')
                .any(|v| v == pins::WINAPP_VERSION)
        })
    {
        return Err(Error::blocked(
            "InteractiveToken bridge health proof failed",
        ));
    }
    Ok(response)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn scp_uses_a_single_drive_qualified_path() {
        assert_eq!(
            scp_path(r"C:\Program Files\Example\file.txt").unwrap(),
            "C:/Program Files/Example/file.txt"
        );
        for unsafe_path in [
            "C:relative",
            r"\\server\share",
            "C:/Temp/file:stream",
            "C:/Temp/../outside",
            "C:/Temp/.. /outside",
            "C:/Temp//file",
            "C:/Temp/*.png",
            "C:/Temp/file\nmore",
        ] {
            assert!(scp_path(unsafe_path).is_err(), "{unsafe_path}");
        }
    }

    #[test]
    fn window_handles_preserve_spelling_and_must_be_nonzero_integers() {
        assert_eq!(hwnd(&json!("0x00aB")).unwrap(), "0x00aB");
        assert_eq!(hwnd(&json!(42)).unwrap(), "42");
        for invalid in [
            json!(0),
            json!(-1),
            json!(1.5),
            json!("0x0"),
            json!("0x"),
            json!("02"),
            json!("+1"),
            json!("18446744073709551616"),
        ] {
            assert!(hwnd(&invalid).is_err(), "{invalid}");
        }
    }

    #[test]
    fn only_a_proven_recording_console_accepts_ui_calls_and_never_credentials() {
        use crate::video::{Console, Video};
        let recording = |id: &str, pid| {
            Some(Video::Recording {
                console: Some(Console { id: id.into(), pid }),
            })
        };
        let id = "0123456789abcdef0123456789abcdef";
        let mut state = crate::state::RunState::for_test();
        state.secret_bearing = Some(false);
        state.video = recording(id, 4242);
        assert_eq!(
            console(&state, "see").unwrap(),
            Some((id, "4242".to_owned()))
        );
        assert!(console(&state, "secret-type").is_err());
        assert!(console(&state, "secret-clear").is_err());
        state.secret_bearing = Some(true);
        assert!(console(&state, "health").is_err());
        state.secret_bearing = Some(false);
        assert!(
            serde_json::from_value::<Video>(json!({
                "status":"recording","console":{"id":id,"pid":1.25}
            }))
            .is_err()
        );
        state.video = recording(id, u32::MAX);
        assert!(console(&state, "launch").is_err());
        state.video = recording("bad", 42);
        assert!(console(&state, "winapp").is_err());
        state.video = Some(Video::Omitted {});
        assert_eq!(console(&state, "secret-type").unwrap(), None);
    }
}

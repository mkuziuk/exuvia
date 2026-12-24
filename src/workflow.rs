//! Workflow shortcuts share the same adapters as the individual commands.
//! A successful driver action never supplies the product verdict.

mod artifact;
mod checkpoint;
mod macos;

pub use artifact::check_start_artifact;
pub use checkpoint::{checkpoint_name, observe, pull_png};

use crate::{
    Error, Outcome, Platform, Result, Run, Status, atomic_write, check_interrupted, install,
    lifecycle, now, safe_relative, tart, transport, windows,
};
use serde::{
    Deserialize,
    de::{DeserializeOwned, IgnoredAny},
};
use serde_json::{Value, json};
use std::fs::File;
use std::io::{self, Write};
use std::path::{Path, PathBuf};

pub fn start(run: &Run, artifact: &Path, app_name: &str) -> Result<()> {
    if !artifact.try_exists()? {
        return Err(Error::usage(format!(
            "artifact does not exist: {}",
            artifact.display()
        )));
    }
    check_start_artifact(run, artifact, app_name)?;
    check_interrupted()?;
    lifecycle::up(run)?;

    // A normal installer/driver failure leaves the guest available for
    // inspection. A signal ends this controller's work, so tear down the
    // acquired guest even when a subprocess returned its own error first.
    let launch = install_and_launch(run, artifact, app_name);
    let mut failure = match check_interrupted() {
        Err(interrupted) => interrupted,
        Ok(()) => match writeln!(io::stdout(), "APP={}", launch?) {
            Ok(()) => return Ok(()),
            Err(error) => error.into(),
        },
    };
    let _ = run.event(
        "Start interrupted",
        "The controller lost contact with the caller during application setup.",
        Outcome::Blocked,
    );
    let _ = run.update(json!({"blocked_reason":"Application setup was interrupted."}));
    if let Err(cleanup) = lifecycle::down(run, false) {
        failure.message = format!("{failure}. Cleanup failed: {cleanup}");
    }
    Err(failure)
}

fn install_and_launch(run: &Run, artifact: &Path, app_name: &str) -> Result<String> {
    if run.platform == Platform::Macos {
        macos::setup(run, macos::Stage::Desktop)?;
    }

    check_interrupted()?;
    let installed = install(run, artifact, app_name);
    check_interrupted()?;
    let installed =
        installed.map_err(|error| Error::blocked(format!("installation failed: {error}")))?;
    let token = installed_field(&installed, "INSTALLED_APP=")?;
    run.update(json!({"installed_app":token}))?;

    // A renewal triggered by the first capture can arrive during installation.
    if run.platform == Platform::Macos && macos::can_renew(run)? {
        macos::setup(run, macos::Stage::Prelaunch)?;
    }
    let reply = saved_ui::<Value>(
        run,
        "launch",
        60,
        &["app", "launch", token, "--wait-until-ready", "--json"],
    )?;
    if !reply.success {
        return Err(Error::blocked(format!(
            "launch failed; see {}/evidence/launch.json",
            run.result.display()
        )));
    }
    let app = launched_app(&reply.data.unwrap_or_default())?;
    run.update(json!({"launched_app":app}))?;
    if run.platform == Platform::Macos {
        macos::activate(run, &app, None)?;
    }
    check_interrupted()?;
    run.event(
        "App launched",
        "Launched the installed app and waited for the driver to report readiness.",
        Outcome::Pass,
    )?;
    Ok(app)
}

pub(crate) fn installed_field<'a>(output: &'a str, prefix: &str) -> Result<&'a str> {
    let mut tokens = output.lines().filter_map(|line| line.strip_prefix(prefix));
    match (tokens.next(), tokens.next()) {
        (Some(token), None) if !token.trim().is_empty() && !token.contains(['\r', '\0']) => {
            Ok(token)
        }
        _ => Err(Error::blocked(format!(
            "expected exactly one {prefix} value from the installer"
        ))),
    }
}

fn launched_app(data: &Value) -> Result<String> {
    let id = first([&data["app_name"], &data["app"], &data["processId"]]);
    match id {
        Value::String(app) if !app.trim().is_empty() && !app.contains(['\r', '\n', '\0']) => {
            Ok(app.clone())
        }
        Value::Number(pid) if pid.as_u64().is_some_and(|id| id > 0) => Ok(pid.to_string()),
        _ => Err(Error::blocked("launch did not identify one app")),
    }
}

pub fn ui(run: &Run, timeout: u64, args: &[&str]) -> Result<Vec<u8>> {
    check_interrupted()?;
    if args.is_empty() || !(1..=999).contains(&timeout) {
        return Err(Error::usage(
            "expected a UI command and a timeout of 1–999 seconds",
        ));
    }
    if run.status()? != Status::Running {
        return Err(Error::blocked("ui requires a running guest"));
    }
    let launch = args.starts_with(&["app", "launch"]);
    let mut response = match run.platform {
        Platform::Macos => macos::ui(run, timeout, args),
        Platform::Linux => linux_ui(run, timeout, args),
        Platform::Windows => windows::ui(run, timeout, args),
    };
    check_interrupted()?;
    if launch && args.contains(&"--json") {
        // A successful SSH exit alone does not confirm the driver launched an app.
        response = response.and_then(|bytes| match serde_json::from_slice::<Reply>(&bytes) {
            Ok(reply) if reply.success => Ok(bytes),
            _ => Err(Error::blocked("guest failed to confirm launch").with_stdout(bytes)),
        });
    }
    if response.is_err() {
        // Diagnostics are best effort. Preserve the driver's status and stdout.
        let _ = failed_ui(run, launch);
    } else if launch {
        run.update(json!({"app_launched":true, "app_launched_at":now()}))?;
    }
    response
}

fn linux_ui(run: &Run, timeout: u64, args: &[&str]) -> Result<Vec<u8>> {
    let mut prefix = tart::linux_env(run)?;
    prefix.push(format!("MACLAB_RUN_ID={}", run.id));
    prefix.push(tart::linux_ui());
    let mut command: Vec<_> = prefix.iter().map(String::as_str).collect();
    command.extend_from_slice(args);
    posix_ui(run, timeout, &command)
}

fn posix_ui(run: &Run, timeout: u64, command: &[&str]) -> Result<Vec<u8>> {
    check_interrupted()?;
    let output = transport::output(run, command, Some(timeout))?;
    let _ = io::stderr().write_all(&output.stderr);
    if !output.status.success() {
        return Err(
            Error::new(output.status.code().unwrap_or(1), "guest UI command failed")
                .with_stdout(output.stdout),
        );
    }
    Ok(output.stdout)
}

fn failed_ui(run: &Run, launch: bool) -> Result<()> {
    check_interrupted()?;
    if !launch && run.state()?["app_launched"] != true {
        return Ok(());
    }
    if run.secret_bearing()? {
        atomic_write(
            &evidence(run, "post-launch-evidence-skipped.txt")?,
            b"Post-launch screenshot and window inventory were suppressed because this run entered a Keychain credential.\n",
        )?;
        return run.event(
            "Post-launch UI blocked",
            "The UI command failed after launch; visual and window-list evidence were suppressed because the run is secret-bearing.",
            Outcome::Blocked,
        );
    }

    if run.platform == Platform::Linux {
        let mut index = 0;
        run.modify(|state| {
            let count = state
                .get("ui_failure_evidence_count")
                .map_or(Some(0), Value::as_u64);
            index = count
                .and_then(|n| n.checked_add(1))
                .ok_or_else(|| Error::blocked("invalid evidence count"))?;
            state["ui_failure_evidence_count"] = json!(index);
            Ok(())
        })?;
        tart::blocked_evidence(run, index)?;
    }
    Ok(())
}

fn evidence(run: &Run, file: &str) -> Result<PathBuf> {
    safe_relative(&run.result, &format!("evidence/{file}"))
        .map_err(|_| Error::blocked(format!("unsafe evidence path: {file}")))
}

#[derive(Deserialize)]
struct Reply<T = IgnoredAny> {
    success: bool,
    data: Option<T>,
    #[serde(default)]
    error: Value,
}

// Reserve before sending the command. Keep the driver's complete response
// even when it fails, so a failed activation can be diagnosed without replay.
fn saved_ui<T: DeserializeOwned>(
    run: &Run,
    name: &str,
    timeout: u64,
    args: &[&str],
) -> Result<Reply<T>> {
    check_interrupted()?;
    let path = evidence(run, &format!("{name}.json"))?;
    let mut file = File::create_new(&path)
        .map_err(|e| Error::blocked(format!("could not reserve {}: {e}", path.display())))?;
    let result = ui(run, timeout, args);
    let bytes = match &result {
        Ok(bytes) => bytes,
        Err(error) => &error.stdout,
    };
    file.write_all(bytes)?;
    check_interrupted()?;
    let mut reply: Reply<T> = serde_json::from_slice(bytes).map_err(|_| {
        let reason = result
            .as_ref()
            .err()
            .map_or("invalid UI response", |error| error.message.as_str());
        Error::blocked(format!("{reason}; see {}", path.display()))
    })?;
    reply.success &= result.is_ok();
    Ok(reply)
}

fn first<const N: usize>(values: [&Value; N]) -> &Value {
    values
        .into_iter()
        .find(|value| !value.is_null())
        .unwrap_or(&Value::Null)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn exact_installer_token_preserves_spaces_and_rejects_multiple_results() {
        let output = "log\r\nINSTALLED_APP=C:\\Program Files\\Demo.exe\r\nARCHITECTURE=x64\r\n";
        assert_eq!(
            installed_field(output, "INSTALLED_APP=").unwrap(),
            r"C:\Program Files\Demo.exe"
        );
        assert_eq!(installed_field(output, "ARCHITECTURE=").unwrap(), "x64");
        for bad in [
            "missing",
            "INSTALLED_APP=",
            "INSTALLED_APP=   ",
            "INSTALLED_APP=a\nINSTALLED_APP=b",
            "INSTALLED_APP=a\rB",
        ] {
            assert!(installed_field(bad, "INSTALLED_APP=").is_err());
        }
    }

    #[test]
    fn launch_identity_cannot_add_an_output_line() {
        assert_eq!(launched_app(&json!({"processId":5150})).unwrap(), "5150");
        assert!(launched_app(&json!({"app_name":"Fake\nAPP=Other"})).is_err());
    }
}

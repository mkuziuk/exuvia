//! Workflow shortcuts share the same adapters as the individual commands.
//! A successful driver action never supplies the product verdict.

mod artifact;
mod checkpoint;
mod macos;
mod posix;

pub use artifact::check_start_artifact;
pub use checkpoint::{checkpoint_name, observe, pull_png};
pub use posix::LinuxPackage;

use crate::{
    Error, InstallReceipt, Outcome, Platform, Result, Run, StagedArtifact, Status, atomic_write,
    check_interrupted, lifecycle, linux, now, safe_relative, transport, windows,
};
use serde::{
    Deserialize,
    de::{DeserializeOwned, IgnoredAny},
};
use serde_json::Value;
use std::fs::File;
use std::io::{self, Write};
use std::path::{Path, PathBuf};

pub fn install(run: &Run, artifact: StagedArtifact, app: &str) -> Result<InstallReceipt> {
    run.check_guest()?;
    match run.platform {
        Platform::Windows => windows::install(run, artifact, app),
        Platform::Macos | Platform::Linux => posix::install(run, artifact, app),
    }
}

pub fn start(run: &Run, artifact: &Path, app_name: &str) -> Result<()> {
    run.identity(false)?;
    let artifact = StagedArtifact::new(run, artifact)?;
    check_start_artifact(run, &artifact.payload, app_name)?;
    check_interrupted()?;
    lifecycle::up(run, lifecycle::Startup::Application)?;

    // A normal installer/driver failure leaves the guest available for
    // inspection. A signal ends this controller's work, so tear down the
    // acquired guest even when a subprocess returned its own error first.
    let launch = install_and_launch(run, artifact, app_name);
    let mut failure = match check_interrupted() {
        Err(interrupted) => interrupted,
        Ok(()) => match confirm_start(run, &launch?) {
            Ok(()) => return Ok(()),
            Err(error) => error,
        },
    };
    let _ = run.edit(|s| s.blocked_reason = Some("Application setup was interrupted.".into()));
    let _ = run.event(
        "Start interrupted",
        "The controller could not finish application setup.",
        Outcome::Blocked,
    );
    if let Err(cleanup) = lifecycle::down(run, false) {
        failure.message = format!("{failure}. Cleanup failed: {cleanup}");
    }
    Err(failure)
}

fn confirm_start(run: &Run, app: &str) -> Result<()> {
    writeln!(io::stdout(), "APP={app}")?;
    check_interrupted()?;
    run.edit(|s| s.app_start_completed_at = Some(now()))?;
    check_interrupted()
}

fn install_and_launch(run: &Run, artifact: StagedArtifact, app_name: &str) -> Result<String> {
    if run.platform == Platform::Macos {
        macos::setup(run, macos::Stage::Desktop)?;
    }

    check_interrupted()?;
    let installed = install(run, artifact, app_name);
    check_interrupted()?;
    let token = installed
        .map_err(|error| Error::blocked(format!("installation failed: {error}")))?
        .token;

    // A renewal triggered by the first capture can arrive during installation.
    if run.platform == Platform::Macos && macos::can_renew(run)? {
        macos::setup(run, macos::Stage::Prelaunch)?;
    }
    let path = evidence(run, "launch.json")?;
    let args = ["app", "launch", &token, "--wait-until-ready", "--json"];
    let app = send_ui(run, 60, &args, Some(&path))
        .map_err(|error| Error::blocked(format!("Launch failed. {error}. See {}", path.display())))?
        .launched_app
        .ok_or_else(|| Error::blocked("launch did not identify one app"))?;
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

pub fn ui(run: &Run, timeout: u64, args: &[&str]) -> Result<Vec<u8>> {
    let see = args.starts_with(&["see"]);
    let mut response = send_ui(run, timeout, args, None).map_err(|mut error| {
        // A caller can redirect stdout to an evidence file even when SSH
        // fails after returning a complete, successful-looking JSON reply.
        if see && !error.stdout.is_empty() && args.contains(&"--json") {
            error.stdout = checkpoint::rejected(&error.stdout).to_string().into_bytes();
        }
        error
    })?;
    if !see {
        return Ok(response.bytes);
    }
    let mut reply = match response
        .document
        .take()
        .map_or_else(|| crate::json::parse_ui(&response.bytes), Ok)
    {
        Ok(reply) => reply,
        // Plain driver output cannot authorize a secure field.
        Err(_) if run.platform != Platform::Windows => return Ok(response.bytes),
        Err(error) => return Err(error.into()),
    };
    if run.platform == Platform::Windows {
        let data = &reply["data"];
        let app = data["app"]
            .as_str()
            .ok_or_else(|| Error::blocked("missing Windows app"))?;
        windows::confirm_observation(run, app, &data["windows"])?;
    }
    if let Some((bytes, digest)) = checkpoint::prepare_form(&mut reply)? {
        run.edit(|s| s.secure_snapshot_sha256 = Some(digest))?;
        response.bytes = bytes;
    }
    Ok(response.bytes)
}

struct UiOutput {
    bytes: Vec<u8>,
    document: Option<Value>,
    launched_app: Option<String>,
}

fn send_ui(run: &Run, timeout: u64, args: &[&str], save: Option<&Path>) -> Result<UiOutput> {
    check_interrupted()?;
    if args.is_empty() || !(1..=999).contains(&timeout) {
        return Err(Error::usage(
            "expected a UI command and a timeout of 1–999 seconds",
        ));
    }
    let state = run.state()?;
    if state.status != Status::Running {
        return Err(Error::blocked("ui requires a running guest"));
    }
    let launch = match args {
        ["app", "launch", token, ..] if !token.trim().is_empty() => Some(*token),
        ["app", "launch", ..] => {
            return Err(Error::usage("app launch requires an application token"));
        }
        _ => None,
    };
    if launch.is_some() && state.install_pending.is_some() {
        return Err(Error::blocked(
            "the last guest installation was never confirmed",
        ));
    }
    let saved = save.map(reserve_ui).transpose()?;
    // Even a plain Peekaboo launch can change the active application.
    // Only a structured reply can establish a fresh launch receipt.
    let confirm_launch =
        launch.filter(|_| run.platform != Platform::Macos || args.contains(&"--json"));
    if launch.is_some() && run.platform != Platform::Windows {
        run.edit(|state| run.retire_launch(state, true))?;
    }
    let response = match run.platform {
        Platform::Macos => macos::ui(run, timeout, args).map(|bytes| (bytes, None)),
        Platform::Linux => linux_ui(run, timeout, args).map(|bytes| (bytes, None)),
        Platform::Windows => windows::ui(run, timeout, args),
    };
    if let Some(mut file) = saved {
        file.write_all(match &response {
            Ok((bytes, _)) => bytes,
            Err(error) => &error.stdout,
        })?;
    }
    check_interrupted()?;
    let response = response.and_then(|(bytes, document)| {
        let launched_app = if let Some(token) = confirm_launch {
            let app = match launch_identity(&bytes) {
                Ok(app) => app,
                Err(error) => return Err(error.with_stdout(bytes)),
            };
            // Publish the identity and timestamp together after saving the reply.
            check_interrupted()?;
            run.edit(|s| {
                s.app_launched = true;
                s.app_launched_at = Some(now());
                s.launched_app = Some(app.clone());
                s.launch_token = Some(Some(token.to_owned()));
            })?;
            Some(app)
        } else {
            None
        };
        Ok(UiOutput {
            bytes,
            document,
            launched_app,
        })
    });
    if response.is_err() {
        // Diagnostics are best effort. Preserve the driver's status and stdout.
        let _ = failed_ui(run, launch.is_some());
    }
    response
}

pub(crate) fn launch_identity(bytes: &[u8]) -> Result<String> {
    let reply = crate::json::parse_ui(bytes)?;
    if reply["success"] != true {
        return Err(Error::blocked("guest failed to confirm launch"));
    }
    let data = &reply["data"];
    match first([&data["app_name"], &data["app"]]) {
        Value::String(name) if !name.trim().is_empty() && !name.chars().any(char::is_control) => {
            Ok(name.clone())
        }
        Value::Null if data["processId"].as_u64().is_some_and(|id| id > 0) => {
            Ok(data["processId"].to_string())
        }
        _ => Err(Error::blocked("launch did not identify one app")),
    }
}

fn linux_ui(run: &Run, timeout: u64, args: &[&str]) -> Result<Vec<u8>> {
    let mut prefix = linux::desktop_env(run)?;
    prefix.push(format!("MACLAB_RUN_ID={}", run.id));
    prefix.push(linux::ui_path());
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
    let state = run.state()?;
    if !launch && !state.app_launched {
        return Ok(());
    }
    if state.secret_bearing()? {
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
            index = state
                .ui_failure_evidence_count
                .checked_add(1)
                .ok_or_else(|| Error::blocked("invalid evidence count"))?;
            state.ui_failure_evidence_count = index;
            Ok(())
        })?;
        let budget = run.config.ui_timeout()?.min(run.config.ssh_timeout()?);
        transport::with_timeout(std::time::Duration::from_secs(budget), || {
            linux::blocked_evidence(run, index)
        })?;
    }
    Ok(())
}

fn evidence(run: &Run, file: &str) -> Result<PathBuf> {
    safe_relative(run.results()?, &format!("evidence/{file}"))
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
fn reserve_ui(path: &Path) -> Result<File> {
    File::create_new(path)
        .map_err(|e| Error::blocked(format!("could not reserve {}: {e}", path.display())))
}

fn saved_ui<T: DeserializeOwned>(
    run: &Run,
    name: &str,
    timeout: u64,
    args: &[&str],
) -> Result<Reply<T>> {
    check_interrupted()?;
    let path = evidence(run, &format!("{name}.json"))?;
    let result = send_ui(run, timeout, args, Some(&path));
    let bytes = match &result {
        Ok(output) => &output.bytes,
        Err(error) => &error.stdout,
    };
    check_interrupted()?;
    let mut reply: Reply<T> = crate::json::parse_ui(bytes)
        .and_then(serde_json::from_value)
        .map_err(|_| {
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
    use serde_json::json;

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
    fn a_successful_launch_requires_a_name_or_positive_process_id() {
        for (data, expected) in [
            (json!({"app":"Linux Demo"}), "Linux Demo"),
            (json!({"app_name":"Mac Demo"}), "Mac Demo"),
            (json!({"processId":5150}), "5150"),
        ] {
            let reply = json!({"success":true,"data":data}).to_string();
            assert_eq!(launch_identity(reply.as_bytes()).unwrap(), expected);
        }
        for input in [
            r#"{"success":false,"data":{"app":"Demo"}}"#,
            r#"{"success":true,"data":{}}"#,
            r#"{"success":true,"data":{"app":123}}"#,
            r#"{"success":true,"data":{"processId":0}}"#,
            r#"{"success":true,"data":{"processId":"not a pid"}}"#,
            r#"{"success":true,"data":{"app_name":"Fake\nAPP=Other"}}"#,
            r#"{"success":true,"data":{"app":"One","app":"Two"}}"#,
        ] {
            assert!(launch_identity(input.as_bytes()).is_err());
        }
    }
}

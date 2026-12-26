//! Workflow shortcuts share the same adapters as the individual commands.
//! A successful driver action never supplies the product verdict.

mod artifact;
mod checkpoint;
mod macos;
mod posix;
mod staging;

pub use artifact::Format;
pub use checkpoint::{checkpoint_name, observe, pull_png};
pub use staging::{InstallerReply, StagedArtifact};

use crate::{
    Error, Outcome, Platform, Result, Run, Status, atomic_write, check_interrupted, lifecycle,
    linux, safe_relative, state::RunState, transport, windows,
};
use serde_json::Value;
use std::io::{self, Write};
use std::path::{Path, PathBuf};

pub fn install(run: &Run, state: &RunState, path: &Path, app_name: &str) -> Result<String> {
    Ok(StagedArtifact::new(run, state, path, app_name)?
        .install(run)?
        .output)
}

pub fn start(run: &Run, state: &RunState, artifact: &Path, app_name: &str) -> Result<()> {
    run.check_startup(state)?;
    let artifact = StagedArtifact::new(run, state, artifact, app_name)?;
    check_interrupted()?;
    lifecycle::up(run, &run.state()?, lifecycle::Startup::Application)?;

    // A normal installer/driver failure leaves the guest available for
    // inspection. A signal ends this controller's work, so tear down the
    // acquired guest even when a subprocess returned its own error first.
    let launch = install_and_launch(run, artifact);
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
    run.modify(|s| s.confirm_app_start(app))?;
    check_interrupted()
}

fn install_and_launch(run: &Run, artifact: StagedArtifact) -> Result<String> {
    check_interrupted()?;
    let installed = artifact.install(run);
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
    let app = send_ui(run, 60, &args, Some("launch.json"))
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

pub(crate) fn valid_identity(value: &str) -> bool {
    !value.trim().is_empty() && !value.chars().any(char::is_control)
}

pub(crate) fn installed_field<'a>(output: &'a str, prefix: &str) -> Result<&'a str> {
    let mut tokens = output.lines().filter_map(|line| line.strip_prefix(prefix));
    match (tokens.next(), tokens.next()) {
        (Some(token), None) if valid_identity(token) => Ok(token),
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
    if see {
        response.commit_observation(run)?;
    }
    Ok(response.bytes)
}

/// Driver output remains provisional until the caller has saved and checked
/// any required evidence. Never publish a target separately from its receipt.
#[derive(Default)]
pub(crate) struct UiOutput {
    bytes: Vec<u8>,
    document: Option<Value>,
    target: Option<(windows::Window, String)>,
    digest: Option<String>,
    launched_app: Option<String>,
}

impl UiOutput {
    pub(crate) fn raw(bytes: Vec<u8>) -> Self {
        Self {
            bytes,
            ..Self::default()
        }
    }

    pub(crate) fn windows(reply: Value, target: Option<(windows::Window, String)>) -> Result<Self> {
        if !crate::json::fits_ui(&reply) {
            return Err(Error::blocked(
                "Windows UI response exceeds the nesting limit",
            ));
        }
        Ok(Self {
            document: Some(reply),
            target,
            ..Self::default()
        })
    }

    // Keep POSIX stdout intact unless it needs a fresh secure-field stamp.
    // Windows already supplies a tree, so encode it once, after stamping.
    fn prepare(mut self, see: bool) -> Result<Self> {
        if see && self.document.is_none() {
            self.document = crate::json::parse_ui(&self.bytes).ok();
        }
        if let Some(reply) = &mut self.document {
            let secure = see && checkpoint::stamp_form(reply);
            if secure || self.bytes.is_empty() {
                self.bytes = serde_json::to_vec(reply)?;
                self.digest = secure.then(|| crate::sha256(&self.bytes));
                self.bytes.push(b'\n');
            }
        }
        Ok(self)
    }

    fn launch_identity(&mut self) -> Result<String> {
        let reply = match self.document.take() {
            Some(tree) => tree,
            None => crate::json::parse_ui(&self.bytes)?,
        };
        if reply["success"] != true {
            return Err(Error::blocked("guest failed to confirm launch"));
        }
        let data = &reply["data"];
        match first([&data["app_name"], &data["app"]]) {
            Value::String(name) if valid_identity(name) => Ok(name.clone()),
            Value::Null if data["processId"].as_u64().is_some_and(|id| id > 0) => {
                Ok(data["processId"].to_string())
            }
            _ => Err(Error::blocked("launch did not identify one app")),
        }
    }

    fn record_target(&mut self, state: &mut crate::state::RunState) {
        if let Some((window, app)) = self.target.take() {
            window.record(state, Some(app));
        }
    }

    fn commit_observation(&mut self, run: &Run) -> Result<()> {
        if self.target.is_none() && self.digest.is_none() {
            return Ok(());
        }
        run.edit(|s| {
            self.record_target(s);
            if let Some(digest) = self.digest.take() {
                s.secure_snapshot_sha256 = Some(digest);
            }
        })
    }
}

fn ui_bytes(response: &Result<UiOutput>) -> &[u8] {
    match response {
        Ok(reply) => &reply.bytes,
        Err(error) => &error.stdout,
    }
}

// Reserve before dispatch. The writer holds both inodes across the guest
// call and can publish exactly one reply, including a failed command's stdout.
fn reserve_ui<'a>(run: &'a Run, name: &'a str) -> Result<impl FnOnce(&[u8]) -> Result<()> + 'a> {
    let directory = crate::evidence::Directory::pin(run, "evidence")?;
    let mut file = directory.reserve(name)?;
    Ok(move |bytes: &[u8]| {
        directory.verify(name, &file)?;
        file.write_all(bytes)?;
        directory.verify(name, &file)
    })
}

fn send_ui(run: &Run, timeout: u64, args: &[&str], save: Option<&str>) -> Result<UiOutput> {
    check_interrupted()?;
    if args.is_empty() || !(1..=999).contains(&timeout) {
        return Err(Error::usage(
            "expected a UI command and a timeout of 1–999 seconds",
        ));
    }
    if run.state()?.status() != Status::Running {
        return Err(Error::blocked("ui requires a running guest"));
    }
    let launch = match args {
        ["app", "launch", token, ..] if valid_identity(token) => Some(*token),
        ["app", "launch", ..] => {
            return Err(Error::usage("app launch requires an application token"));
        }
        _ => None,
    };
    // Even a plain Peekaboo launch can change the active application.
    // Only a structured reply can establish a fresh launch receipt.
    let confirm_launch =
        launch.filter(|_| run.platform != Platform::Macos || args.contains(&"--json"));
    let save = save.map(|name| reserve_ui(run, name)).transpose()?;
    if let Some(token) = launch
        && run.platform != Platform::Windows
    {
        run.modify(|state| state.begin_launch(token))?;
    }
    let response = match run.platform {
        Platform::Macos => macos::ui(run, timeout, args).map(UiOutput::raw),
        Platform::Linux => linux_ui(run, timeout, args).map(UiOutput::raw),
        Platform::Windows => windows::ui(run, timeout, args),
    }
    .and_then(|output| output.prepare(args[0] == "see"));
    if let Some(write) = save {
        write(ui_bytes(&response))?;
    }
    check_interrupted()?;
    let response = response.and_then(|mut response| {
        if let Some(token) = confirm_launch {
            let app = match response.launch_identity() {
                Ok(app) => app,
                Err(error) => return Err(error.with_stdout(response.bytes)),
            };
            // Publish the identity and timestamp together after saving the reply.
            check_interrupted()?;
            run.modify(|s| {
                s.confirm_launch(token, &app)?;
                response.record_target(s);
                Ok(())
            })?;
            response.launched_app = Some(app);
        }
        Ok(response)
    });
    if response.is_err() {
        // Diagnostics are best effort. Preserve the driver's status and stdout.
        let _ = failed_ui(run, launch.is_some());
    }
    response
}

fn linux_ui(run: &Run, timeout: u64, args: &[&str]) -> Result<Vec<u8>> {
    let mut prefix = linux::desktop_env(run)?;
    prefix.push(format!("EXUVIA_RUN_ID={}", run.id));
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
    if !launch && state.launch().is_none() {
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
        let index = run.modify(|state| {
            let index = state
                .ui_failure_evidence_count
                .checked_add(1)
                .ok_or_else(|| Error::blocked("invalid evidence count"))?;
            state.ui_failure_evidence_count = index;
            Ok(index)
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
            assert_eq!(
                UiOutput::raw(reply.into_bytes()).launch_identity().unwrap(),
                expected
            );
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
            assert!(
                UiOutput::raw(input.as_bytes().to_vec())
                    .launch_identity()
                    .is_err()
            );
        }
    }
}

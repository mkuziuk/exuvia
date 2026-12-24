//! Shared Tart lifecycle for macOS and the two Ubuntu profiles.
//! The caller owns the persistent platform lock and startup rollback.

mod doctor;
mod install;
mod linux;

pub use doctor::{doctor, template};
pub use install::{LinuxPackage, install};
pub use linux::{blocked_evidence, linux_env, linux_readiness, linux_ui};

use std::collections::HashSet;
use std::io::Write;
use std::net::IpAddr;
use std::path::Path;
use std::process::{Command, Output, Stdio};
use std::thread;
use std::time::{Duration, Instant};

use serde::Deserialize;
use serde_json::{Value, json};

use crate::{
    Error, Outcome, Platform, Result, Run, atomic_write, check_interrupted, diagnostic_log,
    safe_relative, transport,
};

#[derive(Debug, Eq, PartialEq)]
enum Power {
    Absent,
    Stopped,
    Running,
}

fn inventory_entry(bytes: &[u8], name: &str) -> Result<Power> {
    #[derive(Deserialize)]
    #[serde(rename_all = "PascalCase")]
    struct Vm {
        name: String,
        running: bool,
    }

    let rows: Vec<Vm> =
        serde_json::from_slice(bytes).map_err(|_| Error::blocked("invalid Tart inventory"))?;
    let mut names = HashSet::new();
    let mut power = Power::Absent;
    for row in &rows {
        if row.name.is_empty() || !names.insert(&row.name) {
            return Err(Error::blocked("ambiguous Tart inventory"));
        }
        if row.name == name {
            power = if row.running {
                Power::Running
            } else {
                Power::Stopped
            };
        }
    }
    Ok(power)
}

fn inventory(cfg: &crate::Config, binary: &Path, name: &str) -> Result<Power> {
    let output = transport::vm_probe(
        cfg,
        Command::new(binary).args(["list", "--source", "local", "--format", "json"]),
    )?;
    if !output.status.success() {
        return Err(Error::blocked("Tart inventory could not be read"));
    }
    inventory_entry(&output.stdout, name)
}

pub fn absent(run: &Run) -> Result<bool> {
    let id = run.identity(true)?;
    Ok(inventory(&run.config, &doctor::binary(&run.config)?, &id.vm)? == Power::Absent)
}

fn logged(run: &Run, command: &mut Command, path: &Path) -> Option<i32> {
    let stream = || diagnostic_log(path).map_or_else(Stdio::null, Stdio::from);
    command
        .stdin(run.mutation_stdin().ok()?)
        .stdout(stream())
        .stderr(stream())
        .status()
        .ok()?
        .code()
}

fn domain_label(label: &str) -> String {
    let uid = rustix::process::getuid().as_raw();
    format!("gui/{uid}/{label}")
}

pub fn up(run: &Run, startup: crate::lifecycle::Startup) -> Result<()> {
    let cfg = &run.config;
    let binary = doctor::binary(cfg)?;
    let (source, _) = template(run.platform, run.linux_x64)?;
    let id = run.identity(false)?;
    if inventory(cfg, &binary, &id.vm)? != Power::Absent {
        return Err(Error::blocked(format!(
            "Tart destination VM {} already exists",
            id.vm
        )));
    }
    let clone_log = run.results()?.join("tart.clone.log");
    let stdout = safe_relative(run.results()?, "tart.stdout.log")?;
    let stderr = safe_relative(run.results()?, "tart.stderr.log")?;
    if stdout.try_exists()? || stderr.try_exists()? {
        return Err(Error::blocked("Tart launch log destination already exists"));
    }

    // A concurrent external clone can still win after the inventory check.
    // Never delete a destination on the strength of a failed clone command.
    run.begin_with(startup, json!({"tart_clone_confirmed":false}))?;
    if logged(
        run,
        Command::new(&binary).args(["clone", source, &id.vm]),
        &clone_log,
    ) != Some(0)
    {
        return Err(Error::blocked(format!("Tart could not clone {source}")));
    }
    run.update(json!({"tart_clone_confirmed":true}))?;
    run.results()?;
    check_interrupted()?;
    if logged(
        run,
        Command::new(&binary).args(["set", &id.vm, "--random-mac"]),
        &clone_log,
    ) != Some(0)
    {
        return Err(Error::blocked("failed to randomize VM MAC address"));
    }

    check_interrupted()?;
    run.results()?;
    let mut submit = Command::new(&cfg.launchctl);
    submit
        .args(["submit", "-l", &id.label, "-o"])
        .arg(&stdout)
        .arg("-e")
        .arg(&stderr)
        .arg("--")
        .arg(&binary)
        .args(["run", "--no-graphics", "--no-audio", "--no-clipboard"]);
    if run.linux_x64 {
        submit.arg("--rosetta=maclab-rosetta");
    }
    if logged(run, submit.arg(&id.vm), &clone_log) != Some(0) {
        return Err(Error::blocked("launchctl could not start Tart"));
    }
    run.results()?;
    let _ = logged(
        run,
        Command::new(&cfg.launchctl).args(["disable", &domain_label(&id.label)]),
        &clone_log,
    );

    let vm_timeout = cfg.vm_timeout()?;
    let no_address = || {
        Error::blocked(format!(
            "VM did not receive an IP within {} seconds",
            vm_timeout
        ))
    };
    let address = transport::exchange(
        Command::new(&binary).args(["ip", &id.vm, "--wait", &vm_timeout.to_string()]),
        None,
        Some(Duration::from_secs(vm_timeout)),
    )
    .map_err(|e| if e.code == 124 { no_address() } else { e })?;
    run.results()?;
    if let Some(mut log) = diagnostic_log(&stderr) {
        let _ = log.write_all(&address.stderr);
    }
    let ip = String::from_utf8_lossy(&address.stdout);
    let ip = ip.trim();
    if !address.status.success() || ip.parse::<IpAddr>().is_err() {
        return Err(no_address());
    }
    run.update(json!({"ip":ip}))?;
    transport::wait(run)?;
    match run.platform {
        Platform::Macos => macos_ready(run),
        Platform::Linux => {
            let version = linux_readiness(run)?;
            run.ready(
                json!({"architecture":"aarch64","guest_session":"x11","guest_version":version}),
            )?;
            run.event(
                "Ubuntu VM ready",
                "The fresh Linux clone passed SSH, GDM, local X11, D-Bus, AT-SPI, capture, and input checks.",
                Outcome::Pass,
            )
        }
        Platform::Windows => Err(Error::blocked("invalid Tart platform")),
    }
}

fn clone_confirmed(record: &Value) -> bool {
    // Neither an observed absence nor an uncertain delete permits a
    // subsequent cleanup to claim a VM that reused the same name.
    if record
        .get("tart_delete_pending")
        .is_some_and(|v| v != false)
    {
        return false;
    }
    if let Some(confirmed) = record.get("tart_clone_confirmed") {
        return confirmed == true;
    }
    // Shell rollback could leave "cleanup_failed" and an owner even when
    // clone lost a race to somebody else's VM.
    if record["blocked_reason"]
        .as_str()
        .is_some_and(|reason| reason.starts_with("Tart could not clone "))
    {
        return false;
    }
    crate::run::legacy_clone_confirmation(record)
}

pub fn down(run: &Run, keep: bool) -> Result<()> {
    let id = run.identity(true)?;
    let binary = doctor::binary(&run.config)?;
    let initial = inventory(&run.config, &binary, &id.vm)?;
    if !clone_confirmed(&run.state()?) {
        if initial == Power::Absent && !keep {
            return Ok(());
        }
        return Err(Error::blocked("Tart clone ownership could not be proved"));
    }
    let log_file = run.recovery_dir().join("cleanup.log");
    let launchctl = &run.config.launchctl;
    if initial == Power::Absent {
        run.update(json!({"tart_delete_pending":true}))?;
    } else {
        let _ = logged(
            run,
            Command::new(launchctl).args(["disable", &domain_label(&id.label)]),
            &log_file,
        );
        let grace = if keep { "30" } else { "5" };
        let _ = logged(
            run,
            Command::new(&binary).args(["stop", &id.vm, "--timeout", grace]),
            &log_file,
        );
    }
    let _ = logged(
        run,
        Command::new(launchctl).args(["remove", &id.label]),
        &log_file,
    );

    // Requery after launchctl removal. Neither a successful stop nor silence
    // from a failed inventory proves that a guest is safe to remove.
    match inventory(&run.config, &binary, &id.vm)? {
        Power::Running => return Err(Error::blocked("Tart VM is still running after stop")),
        Power::Absent => {
            if initial != Power::Absent {
                run.update(json!({"tart_delete_pending":true}))?;
            }
            if keep {
                return Err(Error::blocked("retained Tart VM is missing"));
            }
            return Ok(());
        }
        Power::Stopped if initial == Power::Absent => {
            return Err(Error::blocked("Tart destination appeared during teardown"));
        }
        Power::Stopped if keep => return Ok(()),
        Power::Stopped => (),
    }
    crate::lock::require_owner(run)?;
    if run.identity(true)? != id || !clone_confirmed(&run.state()?) {
        return Err(Error::blocked("Tart ownership changed during teardown"));
    }
    run.update(json!({"tart_delete_pending":true}))?;
    let delete_code = logged(
        run,
        Command::new(&binary).args(["delete", &id.vm]),
        &log_file,
    );
    let after = inventory(&run.config, &binary, &id.vm)?;
    if after != Power::Absent {
        // Only a normal rejection followed by stopped inventory permits
        // retry. A missing exit status or a shell's signal/exec failure
        // cannot tell us whether this name was already freed and reused.
        if matches!(delete_code, Some(1..=125)) && after == Power::Stopped {
            run.update(json!({"tart_delete_pending":false}))?;
        }
        return Err(Error::blocked("Tart VM still exists after deletion"));
    }
    Ok(())
}

// All SSH calls in a readiness gate share one deadline, including retries.
struct Deadline(Instant);

impl Deadline {
    fn new(seconds: u64) -> Self {
        Self(Instant::now() + Duration::from_secs(seconds))
    }

    fn remaining(&self) -> Duration {
        self.0.saturating_duration_since(Instant::now())
    }

    fn output(&self, run: &Run, argv: &[&str]) -> Result<Output> {
        transport::output_until(run, argv, Some(self.0), None)
    }

    fn probe(&self, run: &Run, argv: &[&str]) -> Result<(i32, String)> {
        let output = self.output(run, argv)?;
        let text = String::from_utf8_lossy(&output.stdout)
            .trim_end_matches(['\n', '\r'])
            .to_owned();
        Ok((output.status.code().unwrap_or(1), text))
    }
}

fn poll(seconds: u64, mut attempt: impl FnMut(&Deadline) -> Result<bool>) -> Result<bool> {
    let deadline = Deadline::new(seconds);
    while !deadline.remaining().is_zero() {
        match attempt(&deadline) {
            Ok(true) => return Ok(true),
            Ok(false) => (),
            // A timed-out SSH request has no fresh observation. Preserve
            // the previous answer for the corresponding blocked evidence.
            Err(error) if error.code == 124 => break,
            Err(error) => return Err(error),
        }
        // Leave room for another probe after a slow autologin.
        let left = deadline.remaining();
        let pause = if left > Duration::from_secs(2) { 2 } else { 1 };
        thread::sleep(left.min(Duration::from_secs(pause)));
    }
    check_interrupted()?;
    Ok(false)
}

fn macos_ready(run: &Run) -> Result<()> {
    let cfg = &run.config;
    let bridge_timeout = cfg.bridge_timeout()?;
    let socket = format!("PEEKABOO_BRIDGE_SOCKET={}", cfg.bridge);
    for (gate, reason) in [
        ("bridge", "Peekaboo did not select the app-owned Bridge"),
        ("permissions", "Peekaboo permissions were not all available"),
    ] {
        if !poll(bridge_timeout, |deadline| {
            let (code, response) = deadline.probe(
                run,
                &[
                    "/usr/bin/env",
                    &socket,
                    &cfg.peekaboo,
                    gate,
                    "status",
                    "--json",
                ],
            )?;
            let path = run.results()?.join(format!("peekaboo-{gate}-ready.json"));
            atomic_write(&path, response.as_bytes())?;
            let Ok(proof) = serde_json::from_str::<Value>(&response) else {
                return Ok(false);
            };
            let data = &proof["data"];
            Ok(code == 0
                && proof["success"] == true
                && if gate == "bridge" {
                    data["selected"]["source"] == "remote"
                        && data["selected"]["handshake"]["hostKind"] == "gui"
                } else {
                    data["permissions"].as_array().is_some_and(|permissions| {
                        permissions.len() >= 3 && permissions.iter().all(|p| p["isGranted"] == true)
                    })
                })
        })? {
            return Err(Error::blocked(format!(
                "{reason} within {} seconds",
                bridge_timeout
            )));
        }
    }

    let output = Deadline::new(bridge_timeout).output(
        run,
        &["/bin/sh", "-c", "/usr/bin/uname -m && /usr/bin/sw_vers"],
    )?;
    atomic_write(
        &run.results()?.join("guest-sw-vers.stderr.log"),
        &output.stderr,
    )?;
    let raw = String::from_utf8_lossy(&output.stdout);
    let (architecture, details) = raw.split_once('\n').unwrap_or_default();
    atomic_write(
        &run.results()?.join("guest-sw-vers.txt"),
        details.as_bytes(),
    )?;
    if !output.status.success() || architecture != "arm64" {
        return Err(Error::blocked(
            "macOS guest did not report the expected ARM64 architecture",
        ));
    }
    let version = details
        .lines()
        .find_map(|line| line.strip_prefix("ProductVersion:"))
        .map(str::trim)
        .unwrap_or("unknown");
    run.ready(json!({"guest_version":version,"architecture":architecture}))?;
    run.event(
        "Tahoe VM ready",
        "The fresh clone booted and passed SSH, Peekaboo Bridge, and permission checks.",
        Outcome::Pass,
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn linked_diagnostics_cannot_redirect_cleanup_output() {
        use std::{fs, os::unix::fs::symlink};

        let temp = tempfile::tempdir().unwrap();
        let outside = temp.path().join("outside");
        let cleanup = temp.path().join("cleanup.log");
        fs::write(&outside, "unchanged").unwrap();
        symlink(&outside, &cleanup).unwrap();
        assert!(diagnostic_log(&cleanup).is_none());
        fs::remove_file(&cleanup).unwrap();
        fs::hard_link(&outside, &cleanup).unwrap();
        assert!(diagnostic_log(&cleanup).is_none());
        assert_eq!(fs::read_to_string(outside).unwrap(), "unchanged");
    }

    #[test]
    fn historical_cleanup_needs_positive_post_clone_evidence() {
        let at = "2026-01-01T00:00:00Z";
        let mut state = json!({"identity_schema":2,"status":"cleanup_failed","started_at":at});
        assert!(!clone_confirmed(&state));
        for invalid in [Value::Null, json!(true), json!("invalid"), json!(1)] {
            state["vm_start_at"] = invalid;
            assert!(!clone_confirmed(&state));
        }
        state["vm_start_at"] = json!(at);
        assert!(clone_confirmed(&state));
        state["blocked_reason"] = json!("Tart could not clone a-template");
        assert!(!clone_confirmed(&state));
        assert!(clone_confirmed(&json!({"status":"running","ready_at":at})));
    }

    #[test]
    fn modern_start_timestamp_cannot_replace_clone_confirmation() {
        let at = "2026-01-01T00:00:00Z";
        let mut state = json!({"start_requested_at":at,"vm_start_at":at,"ready_at":at});
        assert!(!clone_confirmed(&state));
        for invalid in [Value::Null, json!(false), json!("true"), json!(1)] {
            state["tart_clone_confirmed"] = invalid;
            assert!(!clone_confirmed(&state));
        }
        state["tart_clone_confirmed"] = json!(true);
        assert!(clone_confirmed(&state));
    }

    #[test]
    fn only_a_well_formed_unique_inventory_can_prove_vm_state() {
        let list = br#"[{"Name":"other","Running":false},{"Name":"owned","Running":true}]"#;
        assert_eq!(inventory_entry(list, "owned").unwrap(), Power::Running);
        assert_eq!(inventory_entry(list, "other").unwrap(), Power::Stopped);
        assert_eq!(inventory_entry(list, "own").unwrap(), Power::Absent);
        for malformed in [
            "",
            "{}",
            "[] []",
            r#"[{"Name":"","Running":false}]"#,
            r#"[{"Name":"owned"}]"#,
            r#"[{"Name":"owned","Running":"false"}]"#,
            r#"[{"Name":"other","Running":false},{"Name":"other","Running":false}]"#,
            r#"[{"Name":"owned","Running":true},{"Name":"owned","Running":false}]"#,
        ] {
            assert!(inventory_entry(malformed.as_bytes(), "owned").is_err());
        }
    }
}

//! Shared Tart lifecycle for macOS and the two Ubuntu profiles.
//! The caller owns the persistent platform lock and startup rollback.

mod doctor;

pub use doctor::{doctor, template};

use crate::lifecycle::{Deadline, poll};
use std::collections::HashMap;
use std::io::Write;
use std::net::IpAddr;
use std::path::Path;
use std::process::{Command, Stdio};
use std::time::Duration;

use serde::Deserialize;
#[cfg(test)]
use serde_json::{Value, json};

use crate::{
    Error, Identity, Platform, Result, Run, atomic_write, check_interrupted, diagnostic_log,
    lifecycle::{self, Guest, Startup},
    safe_relative,
    state::RunState,
    transport,
};

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
enum Power {
    Absent,
    Stopped,
    Running,
}

struct Inventory(HashMap<String, Power>);

impl Inventory {
    fn parse(bytes: &[u8]) -> Result<Self> {
        #[derive(Deserialize)]
        #[serde(rename_all = "PascalCase")]
        struct Vm {
            name: String,
            running: bool,
        }

        let rows: Vec<Vm> = crate::json::objects(&crate::json::parse(bytes)?)
            .ok_or_else(|| Error::blocked("invalid Tart inventory"))?;
        let mut vms = HashMap::with_capacity(rows.len());
        for row in rows {
            let power = if row.running {
                Power::Running
            } else {
                Power::Stopped
            };
            if row.name.is_empty() || vms.insert(row.name, power).is_some() {
                return Err(Error::blocked("ambiguous Tart inventory"));
            }
        }
        Ok(Self(vms))
    }

    fn power(&self, name: &str) -> Power {
        self.0.get(name).copied().unwrap_or(Power::Absent)
    }
}

fn inventory(cfg: &crate::Config, binary: &Path) -> Result<Inventory> {
    let output = transport::vm_probe(
        cfg,
        Command::new(binary).args(["list", "--source", "local", "--format", "json"]),
    )?;
    if !output.status.success() {
        return Err(Error::blocked("Tart inventory could not be read"));
    }
    Inventory::parse(&output.stdout)
}

pub fn absent(run: &Run, id: &Identity) -> Result<bool> {
    Ok(inventory(&run.config, &doctor::binary(&run.config)?)?.power(&id.vm) == Power::Absent)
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

pub fn up(run: &Run, startup: Startup, id: &Identity) -> Result<()> {
    let cfg = &run.config;
    let (binary, _) = doctor::host(cfg, run.platform)?;
    // Both names must come from the same complete, fresh list under the
    // platform lock. Never reuse this observation after attempting a clone.
    let template = doctor::verified_template(cfg, run.platform, run.linux_x64, Some(run), &binary)?;
    let source = template.name;
    if template.inventory.power(&id.vm) != Power::Absent {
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
    run.begin_with(startup, |s| s.tart_clone_confirmed = Some(false))?;
    if logged(
        run,
        Command::new(&binary).args(["clone", source, &id.vm]),
        &clone_log,
    ) != Some(0)
    {
        return Err(Error::blocked(format!("Tart could not clone {source}")));
    }
    run.edit(|s| s.tart_clone_confirmed = Some(true))?;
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
    if !address.status.success() {
        return Err(no_address());
    }
    let ip = String::from_utf8_lossy(&address.stdout)
        .trim()
        .parse::<IpAddr>()
        .map_err(|_| no_address())?;
    lifecycle::verify_guest(run, ip, || match run.platform {
        Platform::Macos => macos_ready(
            run,
            template
                .peekaboo
                .ok_or_else(|| Error::blocked("missing verified Peekaboo version"))?,
        ),
        Platform::Linux => crate::linux::readiness(run),
        Platform::Windows => Err(Error::blocked("invalid Tart platform")),
    })
}

fn clone_confirmed(record: &RunState) -> bool {
    // Neither an observed absence nor an uncertain delete permits a
    // subsequent cleanup to claim a VM that reused the same name.
    if record.tart_delete_pending == Some(true) {
        return false;
    }
    if let Some(confirmed) = record.tart_clone_confirmed {
        return confirmed;
    }
    // Shell rollback could leave "cleanup_failed" and an owner even when
    // clone lost a race to somebody else's VM.
    if record
        .blocked_reason
        .as_deref()
        .is_some_and(|reason| reason.starts_with("Tart could not clone "))
    {
        return false;
    }
    crate::run::legacy_clone_confirmation(record)
}

pub fn down(run: &Run, keep: bool, id: &Identity) -> Result<()> {
    let binary = doctor::binary(&run.config)?;
    let initial = inventory(&run.config, &binary)?.power(&id.vm);
    if !clone_confirmed(&run.state()?) {
        if initial == Power::Absent && !keep {
            return Ok(());
        }
        return Err(Error::blocked("Tart clone ownership could not be proved"));
    }
    let log_file = run.recovery_dir().join("cleanup.log");
    let launchctl = &run.config.launchctl;
    if initial == Power::Absent {
        run.edit(|s| s.tart_delete_pending = Some(true))?;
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
    match inventory(&run.config, &binary)?.power(&id.vm) {
        Power::Running => return Err(Error::blocked("Tart VM is still running after stop")),
        Power::Absent => {
            if initial != Power::Absent {
                run.edit(|s| s.tart_delete_pending = Some(true))?;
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
    if run.cleanup_identity()? != *id || !clone_confirmed(&run.state()?) {
        return Err(Error::blocked("Tart ownership changed during teardown"));
    }
    run.edit(|s| s.tart_delete_pending = Some(true))?;
    let delete_code = logged(
        run,
        Command::new(&binary).args(["delete", &id.vm]),
        &log_file,
    );
    let after = inventory(&run.config, &binary)?.power(&id.vm);
    if after != Power::Absent {
        // Only a normal rejection followed by stopped inventory permits
        // retry. A missing exit status or a shell's signal/exec failure
        // cannot tell us whether this name was already freed and reused.
        if matches!(delete_code, Some(1..=125)) && after == Power::Stopped {
            run.edit(|s| s.tart_delete_pending = Some(false))?;
        }
        return Err(Error::blocked("Tart VM still exists after deletion"));
    }
    Ok(())
}

fn macos_ready(run: &Run, peekaboo: String) -> Result<Guest> {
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
            let Ok(proof) = crate::json::parse(response.as_bytes()) else {
                return Ok(false);
            };
            let data = &proof["data"];
            Ok(code == 0
                && proof["success"] == true
                && if gate == "bridge" {
                    data["selected"]["source"] == "remote"
                        && data["selected"]["handshake"]["hostKind"] == "gui"
                        && data["selected"]["handshake"]["build"]
                            .as_str()
                            .and_then(|build| build.split_whitespace().next())
                            == Some(peekaboo.as_str())
                } else {
                    data["permissions"].as_array().is_some_and(|permissions| {
                        permissions.iter().all(|p| p["isGranted"] == true)
                            && crate::pins::PEEKABOO_PERMISSIONS.split('|').all(|name| {
                                permissions.iter().filter(|p| p["name"] == name).count() == 1
                            })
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
    Ok(Guest {
        architecture: architecture.into(),
        guest_version: version.into(),
        guest_session: None,
        ui_driver_version: Some(peekaboo),
        fusion: None,
    })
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
        let mut state = RunState::for_test();
        state.recovery_only = true;
        state.status = crate::Status::CleanupFailed;
        assert!(!clone_confirmed(&state));
        for invalid in [Value::Null, json!(true), json!("invalid"), json!(1)] {
            let mut raw = json!(&state);
            raw["vm_start_at"] = invalid;
            assert!(!serde_json::from_value::<RunState>(raw).is_ok_and(|s| clone_confirmed(&s)));
        }
        state.vm_start_at = Some(at.into());
        assert!(clone_confirmed(&state));
        state.blocked_reason = Some("Tart could not clone a-template".into());
        assert!(!clone_confirmed(&state));
        state.blocked_reason = None;
        state.vm_start_at = None;
        state.ready_at = Some(at.into());
        assert!(clone_confirmed(&state));
    }

    #[test]
    fn modern_start_timestamp_cannot_replace_clone_confirmation() {
        let at = "2026-01-01T00:00:00Z";
        let mut state = RunState::for_test();
        state.vm_start_at = Some(at.into());
        state.ready_at = Some(at.into());
        assert!(!clone_confirmed(&state));
        state.start_requested_at = Some(at.into());
        assert!(!clone_confirmed(&state));
        for invalid in [Value::Null, json!(false), json!("true"), json!(1)] {
            let mut raw = json!(&state);
            raw["tart_clone_confirmed"] = invalid;
            assert!(!serde_json::from_value::<RunState>(raw).is_ok_and(|s| clone_confirmed(&s)));
        }
        state.tart_clone_confirmed = Some(true);
        assert!(clone_confirmed(&state));
    }

    #[test]
    fn only_a_well_formed_unique_inventory_can_prove_vm_state() {
        let list = br#"[{"Name":"other","Running":false},{"Name":"owned","Running":true}]"#;
        let listed = Inventory::parse(list).unwrap();
        assert_eq!(listed.power("owned"), Power::Running);
        assert_eq!(listed.power("other"), Power::Stopped);
        assert_eq!(listed.power("own"), Power::Absent);
        for malformed in [
            "",
            "{}",
            "[] []",
            r#"[["owned",false]]"#,
            r#"[{"Name":"owned","Running":true,"Running":false}]"#,
            r#"[{"Name":"","Running":false}]"#,
            r#"[{"Name":"owned"}]"#,
            r#"[{"Name":"owned","Running":"false"}]"#,
            r#"[{"Name":"other","Running":false},{"Name":"other","Running":false}]"#,
            r#"[{"Name":"owned","Running":true},{"Name":"owned","Running":false}]"#,
        ] {
            assert!(Inventory::parse(malformed.as_bytes()).is_err());
        }
    }
}

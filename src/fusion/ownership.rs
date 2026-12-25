//! A Fusion destination belongs to one run. Disk identity, process state,
//! vmcli power state and Fusion's list prove different facts during recovery.
use super::{Fusion, append_log};
use crate::{
    Backend, Error, Platform, Result, Run, Status, checked_path,
    run::{checked_identity, directory_id, legacy_clone_confirmation},
    safe_relative,
    state::RunState,
    transport,
};
#[cfg(test)]
use serde_json::json;
use std::{
    fs::{self, DirBuilder, File, OpenOptions},
    os::unix::fs::{DirBuilderExt, OpenOptionsExt},
    path::{Path, PathBuf},
    process::Command,
    thread,
    time::{Duration, Instant},
};

fn open_directory(dir: &Path) -> Result<File> {
    Ok(OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_DIRECTORY | libc::O_NOFOLLOW)
        .open(dir)?)
}

/// Check the literal names and paths in the same record. Legacy names are
/// accepted for cleanup only. Never canonicalize a supplied clone path.
pub fn recorded_vmx(run: &Run, cleanup: bool) -> Result<PathBuf> {
    checked_vmx(run, &run.state()?, cleanup)
}

pub fn checked_vmx(run: &Run, state: &RunState, cleanup: bool) -> Result<PathBuf> {
    run.config.validate_state_root()?;
    let invalid = || {
        Error::blocked(format!(
            "Windows run {} does not record its exact owned VMX identity",
            run.id
        ))
    };
    if run.platform != Platform::Windows || run.backend != Backend::Fusion || run.host != "local" {
        return Err(invalid());
    }
    let vm = checked_identity(state, run.platform, &run.id, cleanup)?.vm;
    let dir = safe_relative(&run.config.state, &format!("vms/windows/{}", run.id))?;
    let vmx = safe_relative(&dir, &format!("{vm}.vmx"))?;
    if state.vm_dir.as_deref() != Some(checked_path(&dir)?)
        || state.vmx_path.as_deref() != Some(checked_path(&vmx)?)
    {
        return Err(invalid());
    }
    if dir.try_exists()? {
        let metadata = dir.symlink_metadata()?;
        let matches = match state.fusion_directory.as_ref() {
            Some(id) => *id == directory_id(&metadata),
            // Older controllers did not persist device/inode pairs. A new
            // controller has to record one when it leaves preflight.
            None => {
                state.status == Status::Created
                    || (state.recovery_only && state.start_requested_at.is_none())
            }
        };
        if !metadata.is_dir()
            || !matches
            || state
                .fusion_delete_directory
                .as_ref()
                .is_some_and(|id| *id != directory_id(&metadata))
        {
            return Err(Error::blocked(
                "cannot verify the recorded Windows clone directory",
            ));
        }
    }
    Ok(vmx)
}

fn clone_confirmed(state: &RunState) -> bool {
    // A successful mkdir proves only that we reserved a directory. A failed
    // clone can leave a VMX created by somebody else inside it. The shell
    // wrote its VM start timestamp only after confirming the clone.
    if matches!(
        state.blocked_reason.as_deref(),
        Some(
            "Fusion could not create the authorized full Windows clone"
                | "Fusion clone did not produce the recorded run-owned VMX"
        )
    ) {
        return false;
    }
    if let Some(kind) = state.clone_type.as_deref() {
        return kind == "full";
    }
    state.fusion_directory.is_none() && legacy_clone_confirmation(state)
}

/// Exclusive mkdir wins the destination before any transition that could
/// trigger automatic rollback. Keep the directory open until startup ends.
pub(super) fn reserve(run: &Run, vmx: &Path, startup: crate::lifecycle::Startup) -> Result<File> {
    let dir = vmx
        .parent()
        .ok_or_else(|| Error::blocked("missing clone directory"))?;
    let parent = dir
        .parent()
        .ok_or_else(|| Error::blocked("missing Windows VM root"))?;
    DirBuilder::new()
        .recursive(true)
        .mode(0o700)
        .create(parent)?;
    let state = run.state()?;
    let recorded = checked_vmx(run, &state, false)?;
    if recorded != vmx || state.clone_type.is_some() || state.fusion_directory.is_some() {
        return Err(Error::blocked(
            "Windows destination changed or already records a clone",
        ));
    }
    DirBuilder::new().mode(0o700).create(dir).map_err(|e| {
        Error::blocked(format!(
            "could not reserve the exact Windows clone destination: {e}"
        ))
    })?;
    let handle = open_directory(dir)?;
    let id = directory_id(&handle.metadata()?);
    if let Err(error) = run.begin_with(startup, |s| s.fusion_directory = Some(id.clone())) {
        // No clone command was issued. Remove only our empty reservation.
        if dir
            .symlink_metadata()
            .is_ok_and(|m| m.is_dir() && directory_id(&m) == id)
        {
            let _ = fs::remove_dir(dir);
        }
        return Err(error);
    }
    Ok(handle)
}

#[derive(Debug, PartialEq, Eq)]
enum Power {
    On,
    Off,
}

fn power_state(data: &[u8]) -> Result<Power> {
    let invalid = || Error::blocked("Fusion did not report one exact VM power state");
    let text = std::str::from_utf8(data).map_err(|_| invalid())?;
    let mut states = text.lines().filter(|line| line.contains("PowerState:"));
    match (states.next(), states.next()) {
        (Some("PowerState: on"), None) => Ok(Power::On),
        (Some("PowerState: off"), None) => Ok(Power::Off),
        _ => Err(invalid()),
    }
}

/// Use the same deadline and strict parser for the template builder and
/// the final power checks immediately before TERM and KILL.
pub(super) fn query_power(cfg: &crate::Config, vmx: &Path) -> Result<&'static str> {
    let bytes = Fusion::new(cfg)?.cli(vmx, &["Power", "query"], None)?;
    Ok(match power_state(&bytes)? {
        Power::On => "on",
        Power::Off => "off",
    })
}

fn inventory_absent(data: &[u8], vmx: &Path) -> Result<bool> {
    let invalid = || Error::blocked("invalid Fusion running-VM inventory");
    let mut lines = std::str::from_utf8(data).map_err(|_| invalid())?.lines();
    let count = lines
        .next()
        .and_then(|header| header.strip_prefix("Total running VMs: "))
        .and_then(|n| n.parse::<usize>().ok())
        .ok_or_else(invalid)?;
    let mut seen = 0;
    for line in lines {
        if line == checked_path(vmx)? {
            return Ok(false);
        }
        if !line.starts_with('/') || !line.ends_with(".vmx") || line.contains('\0') {
            return Err(invalid());
        }
        seen += 1;
    }
    if seen != count {
        return Err(invalid());
    }
    Ok(true)
}

impl Fusion<'_> {
    fn power(&self, vmx: &Path, log: &Path) -> Result<Power> {
        power_state(&self.cli(vmx, &["Power", "query"], Some(log))?)
    }

    fn stop(&self, run: &Run, vmx: &Path, log: &Path) -> Result<()> {
        let limit = Duration::from_secs(run.config.vm_timeout().unwrap_or(30).min(30));
        if run.state()?.ip.is_some_and(|ip| !ip.is_empty()) && self.has_process(vmx)? {
            let _ = transport::output(
                run,
                &[
                    "powershell.exe",
                    "-NoLogo",
                    "-NoProfile",
                    "-NonInteractive",
                    "-Command",
                    "Stop-Computer -Force",
                ],
                Some(30),
            );
            let started = Instant::now();
            while started.elapsed() < limit && self.has_process(vmx)? {
                thread::sleep(Duration::from_secs(1));
            }
        }
        if self.power(vmx, log)? == Power::On {
            let soft = self.cli(
                vmx,
                &["Power", "Stop", "--opType", "requireSoft"],
                Some(log),
            );
            let started = Instant::now();
            while self.power(vmx, log)? == Power::On {
                if soft.is_err() || started.elapsed() >= limit {
                    self.cli(vmx, &["Power", "Stop", "--opType", "hard"], Some(log))?;
                    if self.power(vmx, log)? != Power::Off {
                        return Err(Error::blocked(
                            "Fusion failed to stop the recorded Windows VM",
                        ));
                    }
                    break;
                }
                thread::sleep(Duration::from_secs(1));
            }
        }
        if self.has_process(vmx)? {
            // The shared routine rechecks PowerState before bounded TERM/KILL.
            self.shared(&["clear", checked_path(vmx)?, &limit.as_secs().to_string()])?;
        }
        Ok(())
    }

    fn not_running(&self, run: &Run, vmx: &Path) -> Result<bool> {
        self.require_service()?;
        if self.has_process(vmx)? {
            return Ok(false);
        }
        let output = transport::vm_probe(
            self.config,
            Command::new(&self.vmrun).args(["-T", "fusion", "list"]),
        )?;
        append_log(&run.recovery_dir().join("cleanup.log"), &output.stderr);
        if !output.status.success() {
            return Err(Error::blocked(
                "could not query the Fusion running-VM inventory",
            ));
        }
        self.require_service()?;
        Ok(inventory_absent(&output.stdout, vmx)? && recorded_vmx(run, true)? == vmx)
    }

    fn prove_absent(&self, run: &Run, vmx: &Path) -> Result<bool> {
        Ok(self.not_running(run, vmx)? && disk_absent(vmx)?)
    }
}

fn disk_absent(vmx: &Path) -> Result<bool> {
    let dir = vmx
        .parent()
        .ok_or_else(|| Error::blocked("missing clone directory"))?;
    Ok(!dir.try_exists()? && !vmx.try_exists()?)
}

pub fn absent(run: &Run) -> Result<bool> {
    let vmx = recorded_vmx(run, true)?;
    if !disk_absent(&vmx)? {
        return Ok(false);
    }
    Fusion::new(&run.config)?.prove_absent(run, &vmx)
}

pub fn down(run: &Run, keep: bool) -> Result<()> {
    let vmx = recorded_vmx(run, true)?;
    let dir = vmx
        .parent()
        .ok_or_else(|| Error::blocked("missing clone directory"))?;
    let fusion = Fusion::new(&run.config)?.for_run(run);
    fusion.require_service()?;
    let log = run.recovery_dir().join("cleanup.log");
    if vmx.try_exists()? {
        // Hold the original directory open throughout shutdown, including
        // for legacy records that did not persist its device/inode pair.
        let directory = open_directory(dir)?;
        let original = directory_id(&directory.metadata()?);
        let verify = || -> Result<()> {
            let state = run.state()?;
            let recorded = checked_vmx(run, &state, true)?;
            if !clone_confirmed(&state) {
                return Err(Error::blocked(
                    "the full Windows clone was never confirmed. Refusing to alter the VMX or its directory",
                ));
            }
            if recorded != vmx
                || directory_id(&dir.symlink_metadata()?) != original
                || !vmx.symlink_metadata()?.is_file()
            {
                return Err(Error::blocked(
                    "cannot verify the Windows clone during shutdown",
                ));
            }
            Ok(())
        };
        verify()?;
        fusion.stop(run, &vmx, &log)?;
        verify()?;
        if !keep {
            fusion.close_console(&vmx);
        }
        // Repeat the proofs after the optional console operation. No decision
        // to delete is based on the exit status of a stop request.
        if fusion.power(&vmx, &log)? != Power::Off || fusion.has_process(&vmx)? {
            return Err(Error::blocked(
                "could not verify the exact Windows VM stopped",
            ));
        }
        fusion.require_service()?;
        verify()?;
        if keep {
            return Ok(());
        }
        crate::lock::require_owner(run)?;
        // Recursive deletion can remove the VMX before the last disk file.
        // Only this exact directory has passed the power and process proofs.
        run.edit(|s| s.fusion_delete_directory = Some(original.clone()))?;
        verify()?;
        fs::remove_dir_all(dir)?;
    } else if keep {
        return Err(Error::blocked("cannot retain a missing Windows clone"));
    } else if dir.try_exists()? {
        let directory = open_directory(dir)?;
        let original = directory_id(&directory.metadata()?);
        let state = run.state()?;
        let recorded = checked_vmx(run, &state, true)?;
        let resuming =
            clone_confirmed(&state) && state.fusion_delete_directory.as_ref() == Some(&original);
        // Without proof of an interrupted deletion, only a fresh, empty
        // reservation that never acquired a VMX can be removed.
        let unused = state.fusion_directory.as_ref() == Some(&original)
            && state.clone_type.is_none()
            && fs::read_dir(dir)?.next().is_none();
        if recorded != vmx
            || !(resuming || unused)
            || (resuming && !fusion.not_running(run, &vmx)?)
            || fusion.has_process(&vmx)?
            || recorded_vmx(run, true)? != vmx
            || vmx.try_exists()?
            || directory_id(&dir.symlink_metadata()?) != original
        {
            return Err(Error::blocked(
                "cannot prove ownership of the partial Windows clone",
            ));
        }
        crate::lock::require_owner(run)?;
        if resuming {
            fs::remove_dir_all(dir)?;
        } else {
            fs::remove_dir(dir)?;
        }
    }
    if !fusion.prove_absent(run, &vmx)? {
        return Err(Error::blocked(
            "the exact Windows VMX is still present or running",
        ));
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_reserved_directory_is_not_clone_confirmation() {
        let at = "2026-01-01T00:00:00Z";
        let mut old = RunState::for_test();
        old.recovery_only = true;
        assert!(!clone_confirmed(&old));
        old.vm_start_at = Some(at.into());
        assert!(clone_confirmed(&old));
        old.vm_start_at = None;
        old.ready_at = Some(at.into());
        assert!(clone_confirmed(&old));
        old.fusion_directory = Some(crate::state::DirectoryId {
            dev: "1".into(),
            ino: "2".into(),
        });
        let mut current = RunState::for_test();
        current.vm_start_at = Some(at.into());
        assert!(!clone_confirmed(&current));
        current.start_requested_at = Some(at.into());
        for mut state in [old, current] {
            assert!(!clone_confirmed(&state));
            for kind in [json!(null), json!(false), json!("linked"), json!("FULL")] {
                let mut raw = json!(&state);
                raw["clone_type"] = kind;
                assert!(
                    !serde_json::from_value::<RunState>(raw).is_ok_and(|s| clone_confirmed(&s))
                );
            }
            state.clone_type = Some("full".into());
            assert!(clone_confirmed(&state));
        }
    }

    #[test]
    fn ambiguous_power_is_never_off() {
        assert_eq!(
            power_state(b"VM status\nPowerState: off\n").unwrap(),
            Power::Off
        );
        for data in [
            "",
            "PowerState: off \n",
            "PowerState: off\nPowerState: off",
            "PowerState: off\nPowerState: suspended",
            "PowerState: off\nPowerState: on",
        ] {
            assert!(power_state(data.as_bytes()).is_err());
        }
    }

    #[test]
    fn require_complete_inventory_without_recorded_vmx() {
        let vmx = Path::new("/path with spaces/guest.vmx");
        let absent = |s: &str| inventory_absent(s.as_bytes(), vmx);
        assert!(absent("Total running VMs: 0\n").unwrap());
        assert!(absent("Total running VMs: 1\n/other/guest.vmx\n").unwrap());
        assert!(!absent("Total running VMs: 1\n/path with spaces/guest.vmx\n").unwrap());
        for data in [
            "",
            "Total running VMs: 1",
            "Total running VMs: 0\n/other/guest.vmx",
            "Total running VMs: 1\nunknown",
        ] {
            assert!(absent(data).is_err());
        }
    }
}

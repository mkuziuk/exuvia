//! A Fusion destination belongs to one run. Disk identity, process state,
//! vmcli power state and Fusion's list prove different facts during recovery.
use super::{Fusion, append_log};
use crate::{
    Backend, Error, Platform, Result, Run, checked_path, run::checked_identity, safe_relative,
    transport,
};
use serde_json::{Value, json};
use std::{
    fs::{self, DirBuilder, File, Metadata, OpenOptions},
    os::unix::fs::{DirBuilderExt, MetadataExt, OpenOptionsExt},
    path::{Path, PathBuf},
    process::Command,
    thread,
    time::{Duration, Instant},
};

fn directory_id(metadata: &Metadata) -> Value {
    // Strings preserve the IDs even when an older jq controller updates state.
    json!({"dev": metadata.dev().to_string(), "ino": metadata.ino().to_string()})
}

fn open_directory(dir: &Path) -> Result<File> {
    Ok(OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_DIRECTORY | libc::O_NOFOLLOW)
        .open(dir)?)
}

/// Check the literal names and paths in the same record. Legacy names are
/// accepted for cleanup only. Never canonicalize a supplied clone path.
pub fn recorded_vmx(run: &Run, cleanup: bool) -> Result<PathBuf> {
    run.config.validate_state_root()?;
    let state = run.state()?;
    let invalid = || {
        Error::blocked(format!(
            "Windows run {} does not record its exact owned VMX identity",
            run.id
        ))
    };
    if run.platform != Platform::Windows || run.backend != Backend::Fusion || run.host != "local" {
        return Err(invalid());
    }
    let vm = checked_identity(&state, run.platform, &run.id, cleanup)?.vm;
    let dir = safe_relative(&run.config.state, &format!("vms/windows/{}", run.id))?;
    let vmx = safe_relative(&dir, &format!("{vm}.vmx"))?;
    if state["vm_dir"] != checked_path(&dir)? || state["vmx_path"] != checked_path(&vmx)? {
        return Err(invalid());
    }
    if dir.try_exists()? {
        let metadata = dir.symlink_metadata()?;
        let matches = match state.get("fusion_directory") {
            Some(id) => *id == directory_id(&metadata),
            // Older controllers did not persist device/inode pairs. A new
            // controller has to record one when it leaves preflight.
            None => state["status"] == "created" || state.get("start_requested_at").is_none(),
        };
        if !metadata.is_dir() || !matches {
            return Err(Error::blocked(
                "cannot verify the recorded Windows clone directory",
            ));
        }
    }
    Ok(vmx)
}

/// Exclusive mkdir wins the destination before any transition that could
/// trigger automatic rollback. Keep the directory open until startup ends.
pub(super) fn reserve(run: &Run, vmx: &Path) -> Result<File> {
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
    if recorded_vmx(run, false)? != vmx {
        return Err(Error::blocked(
            "Windows destination changed during reservation",
        ));
    }
    DirBuilder::new().mode(0o700).create(dir).map_err(|e| {
        Error::blocked(format!(
            "could not reserve the exact Windows clone destination: {e}"
        ))
    })?;
    let handle = open_directory(dir)?;
    let id = directory_id(&handle.metadata()?);
    if let Err(error) = run.begin_with(json!({"fusion_directory": &id})) {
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
    fn has_process(&self, vmx: &Path) -> Result<bool> {
        Ok(!self.shared(&["pids", checked_path(vmx)?])?.is_empty())
    }

    fn power(&self, vmx: &Path, log: &Path) -> Result<Power> {
        power_state(&self.cli(vmx, &["Power", "query"], Some(log))?)
    }

    fn stop(&self, run: &Run, vmx: &Path, log: &Path) -> Result<()> {
        let limit = Duration::from_secs(run.config.vm_timeout().unwrap_or(30).min(30));
        if run.state()?["ip"].as_str().is_some_and(|ip| !ip.is_empty()) && self.has_process(vmx)? {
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

    fn prove_absent(&self, run: &Run, vmx: &Path) -> Result<bool> {
        self.require_service()?;
        if self.has_process(vmx)? {
            return Ok(false);
        }
        let output = Command::new(&self.vmrun)
            .args(["-T", "fusion", "list"])
            .output()?;
        append_log(&run.result.join("cleanup.log"), &output.stderr);
        if !output.status.success() {
            return Err(Error::blocked(
                "could not query the Fusion running-VM inventory",
            ));
        }
        self.require_service()?;
        Ok(inventory_absent(&output.stdout, vmx)?
            && recorded_vmx(run, true)? == vmx
            && disk_absent(vmx)?)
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
    let fusion = Fusion::new(&run.config)?;
    fusion.require_service()?;
    let log = run.result.join("cleanup.log");
    if vmx.try_exists()? {
        // Hold the original directory open throughout shutdown, including
        // for legacy records that did not persist its device/inode pair.
        let directory = open_directory(dir)?;
        let original = directory_id(&directory.metadata()?);
        let verify = || -> Result<()> {
            if recorded_vmx(run, true)? != vmx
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
            let _ = fusion.shared(&["close", checked_path(&vmx)?]);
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
        fs::remove_dir_all(dir)?;
    } else if keep {
        return Err(Error::blocked("cannot retain a missing Windows clone"));
    } else if dir.try_exists()? {
        // A failed clone may never have produced a VMX. Only a fresh,
        // recorded, still empty reservation can be removed in this case.
        let state = run.state()?;
        if state.get("fusion_directory").is_none()
            || state.get("clone_type").is_some()
            || fusion.has_process(&vmx)?
            || recorded_vmx(run, true)? != vmx
        {
            return Err(Error::blocked(
                "cannot prove ownership of the partial Windows clone",
            ));
        }
        crate::lock::require_owner(run)?;
        fs::remove_dir(dir)?;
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

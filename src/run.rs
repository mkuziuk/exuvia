//! A command locks one run, not the entire harness. A state update replaces
//! the complete typed record, including fields owned by the adapters.
use std::{
    fs::{self, File, OpenOptions},
    os::unix::fs::{MetadataExt, OpenOptionsExt},
    path::{Path, PathBuf},
    sync::Mutex,
};

use crate::state::{Access, DirectoryId};

use crate::{
    Backend, Config, Error, Identity, Outcome, Platform, Result, Status, identity, now, pins,
    read_json, safe_name, safe_relative, state::RunState, timeline, write_json,
};

pub(crate) fn directory_id(metadata: &fs::Metadata) -> DirectoryId {
    DirectoryId {
        dev: metadata.dev().to_string(),
        ino: metadata.ino().to_string(),
    }
}

/// Shell controllers recorded a start time only *after* a successful clone.
/// A preflight lock or a failed rollback alone grants no deletion authority.
pub(crate) fn legacy_clone_confirmation(record: &RunState) -> bool {
    record.recovery_only
        && record.start_requested_at.is_none()
        && record
            .vm_start_at
            .as_ref()
            .or(record.ready_at.as_ref())
            .is_some_and(|at| chrono::DateTime::parse_from_rfc3339(at).is_ok())
}

#[derive(Debug)]
pub struct Run {
    pub id: String,
    pub config: Config,
    pub file: PathBuf,
    result: PathBuf,
    pub platform: Platform,
    pub backend: Backend,
    pub host: String,
    pub linux_x64: bool,
    recovery_only: bool,
    access: Access,
    result_identity: Option<(File, DirectoryId)>,
    directory: File,
    writer: Mutex<()>,
}

impl Run {
    pub fn path(cfg: &Config, id: &str) -> Result<PathBuf> {
        if !safe_name(id, 128) {
            return Err(Error::usage(
                "invalid run ID (expected 1–128 safe characters, starting with a letter or digit)",
            ));
        }
        let path = safe_relative(&cfg.state, &format!("runs/{id}/state.json"))?;
        if !path.is_file() {
            return Err(Error::blocked(format!("no Exuvia run record for {id}")));
        }
        Ok(path)
    }

    pub fn open(cfg: &Config, id: &str) -> Result<(Self, RunState)> {
        let (run, state) = Self::claim(cfg, id, Access::Normal)?;
        if !run.has_results() {
            return Err(Error::blocked(
                "recorded result directory is unavailable or unsafe",
            ));
        }
        Ok((run, state))
    }

    pub fn operational(cfg: &Config, id: &str) -> Result<(Self, RunState)> {
        let (run, state) = Self::open(cfg, id)?;
        run.check_operational(&state)?;
        Ok((run, state))
    }

    pub fn guest(cfg: &Config, id: &str) -> Result<(Self, RunState)> {
        let (run, state) = Self::open(cfg, id)?;
        run.check_guest(&state)?;
        Ok((run, state))
    }

    pub fn check_guest(&self, state: &RunState) -> Result<()> {
        self.check_operational(state)?;
        if state.status != Status::Running {
            return Err(Error::blocked("this command requires a running guest"));
        }
        if state.unconfirmed_credential() {
            return Err(Error::blocked(
                "credential operation did not complete. Use cleanup to delete this guest",
            ));
        }
        crate::lock::require_owner(self)
    }

    fn check_operational(&self, state: &RunState) -> Result<()> {
        if self.backend == Backend::Fusion {
            crate::fusion::checked_vmx(self, state, false)?;
        } else {
            checked_identity(state, self.platform, &self.id, false)?;
        }
        Ok(())
    }

    /// Retention requires a complete modern record. Explicit deletion may
    /// migrate old records and recover even if the evidence directory is gone.
    pub fn for_cleanup(cfg: &Config, id: &str, keep: bool) -> Result<Self> {
        let access = if keep {
            Access::Normal
        } else {
            Access::Cleanup
        };
        Self::claim(cfg, id, access).map(|(run, _)| run)
    }

    pub fn for_secret(cfg: &Config, id: &str, clearing: bool) -> Result<Self> {
        let access = if clearing {
            Access::Guarded
        } else {
            Access::Normal
        };
        let (run, state) = Self::claim(cfg, id, access)?;
        run.check_guest(&state)?;
        run.require_complete(clearing)?;
        Ok(run)
    }

    pub fn for_finish(cfg: &Config, id: &str) -> Result<(Self, Status)> {
        let (run, state) = Self::claim(cfg, id, Access::Guarded)?;
        run.require_complete(false)?;
        Ok((run, state.status))
    }

    /// Keep ownership locked if damaged evidence prevents a requested field
    /// clear or finish. Never attempt another guest operation in that case.
    fn require_complete(&self, clearing: bool) -> Result<()> {
        if self.access != Access::OwnershipOnly {
            return Ok(());
        }
        let _ = self.edit(|s| {
            s.extra.remove("outcome");
            s.outcome = Some(Outcome::Blocked);
            if clearing {
                s.fail_credential("The recorded secure field could not be verified");
            }
        });
        crate::lifecycle::down(self, false)?;
        Err(Error::blocked(
            "invalid recorded run state. Guest deleted without a report",
        ))
    }

    /// Return the snapshot that established this claim. Use it for initial
    /// checks only. Mutations and I/O must revalidate the state at point of use.
    fn claim(cfg: &Config, id: &str, access: Access) -> Result<(Self, RunState)> {
        let file = Self::path(cfg, id)?;
        // Lock the stable directory inode, never state.json which changes
        // inode on each commit. Only local VM mutations share this lock.
        let directory = OpenOptions::new()
            .read(true)
            .custom_flags(libc::O_DIRECTORY | libc::O_NOFOLLOW)
            .open(file.parent().unwrap())?;
        directory
            .try_lock()
            .map_err(|e| Error::blocked(format!("cannot claim run {id} for this command: {e}")))?;
        let mut raw = Self::read_locked(cfg, id, &directory)?;
        let migrating = access == Access::Cleanup && RunState::migrate(&mut raw, id)?;
        let (record, access) = RunState::decode(raw, id, access)?;
        let target = record.target()?;
        let linux_x64 = record.linux_x64.unwrap_or_default();
        let result = &record.result_dir;
        if target.backend == Backend::Fusion {
            cfg.validate_state_root()?;
        }
        // Keep the original directory open so its inode cannot be recycled
        // while a slow hypervisor command or transfer is running.
        let result_identity = OpenOptions::new()
            .read(true)
            .custom_flags(libc::O_DIRECTORY | libc::O_NOFOLLOW)
            .open(result)
            .ok()
            .filter(|_| {
                result
                    .canonicalize()
                    .is_ok_and(|p| p.as_os_str() == result.as_os_str())
            })
            .and_then(|dir| dir.metadata().ok().map(|m| (dir, directory_id(&m))))
            .filter(|(_, stamp)| record.result_directory.as_ref() == Some(stamp));
        if migrating {
            write_json(&file, &record)?;
        }
        let run = Self {
            id: id.into(),
            file,
            config: cfg.clone(),
            directory,
            result: record.result_dir.clone(),
            recovery_only: record.recovery_only,
            access,
            result_identity,
            platform: target.platform,
            backend: target.backend,
            host: target.host,
            linux_x64,
            writer: Mutex::new(()),
        };
        Ok((run, record))
    }

    pub fn has_results(&self) -> bool {
        self.result_identity.as_ref().is_some_and(|(_, id)| {
            self.result
                .symlink_metadata()
                .is_ok_and(|m| m.is_dir() && *id == directory_id(&m))
        })
    }

    /// Recheck the directory at the point of use, including after child
    /// processes return. A replaced path conveys no authority to write.
    pub fn results(&self) -> Result<&Path> {
        self.has_results()
            .then_some(self.result.as_path())
            .ok_or_else(|| Error::blocked("original evidence directory is unavailable"))
    }

    pub fn results_fd(&self) -> Result<&File> {
        self.results()?;
        Ok(&self.result_identity.as_ref().unwrap().0)
    }

    pub fn recovery_dir(&self) -> &Path {
        self.results()
            .unwrap_or_else(|_| self.file.parent().unwrap())
    }

    /// Noninteractive hypervisor tools never read stdin. Give them a duplicate
    /// of the locked descriptor there so that, even if this controller is killed,
    /// another command cannot certify absence while the child is still cloning.
    pub fn mutation_stdin(&self) -> Result<std::process::Stdio> {
        Ok(self.directory.try_clone()?.into())
    }

    fn validate(&self, record: &RunState) -> Result<()> {
        let target = record.target()?;
        if target.platform != self.platform
            || target.backend != self.backend
            || target.host != self.host
            || record.linux_x64.unwrap_or_default() != self.linux_x64
            || record.result_dir != self.result
            || record.recovery_only != self.recovery_only
        {
            return Err(Error::blocked(
                "recorded execution mode changed during command",
            ));
        }
        Ok(())
    }

    fn read_locked(cfg: &Config, id: &str, directory: &File) -> Result<serde_json::Value> {
        let file = Self::path(cfg, id)?;
        let current = fs::symlink_metadata(file.parent().unwrap())?;
        let reserved = directory.metadata()?;
        if (current.dev(), current.ino()) != (reserved.dev(), reserved.ino()) {
            return Err(Error::blocked("run directory changed during command"));
        }
        read_json(&file)
    }

    pub fn state(&self) -> Result<RunState> {
        let raw = Self::read_locked(&self.config, &self.id, &self.directory)?;
        let (record, _) = RunState::decode(raw, &self.id, self.access)?;
        self.validate(&record)?;
        Ok(record)
    }

    pub fn modify(&self, edit: impl FnOnce(&mut RunState) -> Result<()>) -> Result<()> {
        let _guard = self
            .writer
            .lock()
            .map_err(|_| Error::blocked("run state writer failed"))?;
        let mut record = self.state()?;
        edit(&mut record)?;
        self.validate(&record)?;
        write_json(&self.file, &record)
    }

    pub fn edit(&self, edit: impl FnOnce(&mut RunState)) -> Result<()> {
        self.modify(|s| {
            edit(s);
            Ok(())
        })
    }

    /// Retire the verified window and capture before invoking an installer or
    /// launcher. Null requires a new receipt, absence permits install-only use.
    pub fn retire_launch(&self, state: &mut RunState, launching: bool) {
        if launching || state.app_launched {
            state.launch_token = Some(None);
        }
        state.app_launched = false;
        state.app_launched_at = None;
        state.launched_app = None;
        state.secure_snapshot_sha256 = None;
        if self.platform == Platform::Windows {
            state.windows_hwnd = Some(None);
            state.windows_window_title = Some(None);
            state.windows_app = Some(None);
        }
    }

    pub fn secret_bearing(&self) -> Result<bool> {
        self.state()?.secret_bearing()
    }

    pub fn requires_transfer_proof(&self) -> bool {
        self.platform == Platform::Windows || self.backend == Backend::Kvm || self.linux_x64
    }

    pub fn startup_identity(&self, record: &RunState) -> Result<Identity> {
        if record.status != Status::Created {
            return Err(Error::blocked(format!(
                "run {} is not in created status",
                self.id
            )));
        }
        checked_identity(record, self.platform, &self.id, false)
    }

    pub fn cleanup_identity(&self) -> Result<Identity> {
        let record = self.state()?;
        let identity = checked_identity(&record, self.platform, &self.id, true)?;
        if self.backend == Backend::Tart && record.identity_schema != Some(2) {
            self.check_legacy_collision(&identity)?;
        }
        Ok(identity)
    }

    // Old Mac IDs linux-X and linux.X collide with the VM name and
    // launch label, respectively, of Linux run X. Check both namespaces
    // even if the competing run has lost its reservation.
    fn check_legacy_collision(&self, identity: &Identity) -> Result<()> {
        let check = |platform, id: &str| -> Result<()> {
            if id == self.id || !safe_name(id, 128) {
                return Ok(());
            }
            let path = safe_relative(&self.config.state, &format!("runs/{id}/state.json"))?;
            let owned = crate::lock::reserved(&self.config, platform, id)?;
            let conflict = if path.try_exists()? {
                let other = read_json(&path)?;
                (other["vm_name"] == identity.vm || other["launch_label"] == identity.label)
                    && (owned || other["status"] != "deleted")
            } else {
                owned
            };
            if conflict {
                return Err(Error::blocked(
                    "another historical run may own this Tart VM or launch label",
                ));
            }
            Ok(())
        };
        if let Some(id) = identity.vm.strip_prefix("maclab-linux-") {
            check(Platform::Linux, id)?;
        }
        if let Some(id) = identity.label.strip_prefix("com.maclab.vm.linux.") {
            check(Platform::Linux, id)?;
        }
        if let Some(id) = identity.vm.strip_prefix("maclab-") {
            check(Platform::Macos, id)?;
        }
        if let Some(label) = identity.label.strip_prefix("com.maclab.vm.") {
            check(Platform::Macos, label)?;
            // Before the platform field, a Mac label lost underscores.
            // Filter by name before opening any candidate record.
            if label.contains('-') {
                for entry in fs::read_dir(self.config.state.join("runs"))? {
                    if let Some(id) = entry?.file_name().to_str()
                        && id.contains('_')
                        && id.replace('_', "-") == label
                    {
                        check(Platform::Macos, id)?;
                    }
                }
            }
        }
        Ok(())
    }

    pub fn begin_with(
        &self,
        startup: crate::lifecycle::Startup,
        reserve: impl FnOnce(&mut RunState),
    ) -> Result<()> {
        crate::check_interrupted()?;
        crate::lock::require_owner(self)?;
        self.modify(|state| {
            self.startup_identity(state)?;
            state.status = Status::Starting;
            state.vm_start_at = Some(now());
            if matches!(startup, crate::lifecycle::Startup::Application) {
                state.app_start_requested_at.clone_from(&state.vm_start_at);
            }
            reserve(state);
            Ok(())
        })
    }

    pub fn ready(&self, guest: crate::lifecycle::Guest) -> Result<()> {
        crate::check_interrupted()?;
        self.results()?;
        self.modify(|state| {
            if state.status != Status::Starting {
                return Err(Error::blocked("cannot mark a guest ready before startup"));
            }
            if guest.architecture != state.checked_target()?.architecture {
                return Err(Error::blocked(
                    "guest architecture differs from its recorded target",
                ));
            }
            state.status = Status::Running;
            state.ready_at = Some(now());
            state.architecture = Some(guest.architecture);
            state.guest_version = Some(guest.guest_version);
            state.guest_session = guest.guest_session.map(String::from);
            state.ui_driver_version = guest.ui_driver_version;
            if let Some(details) = guest.fusion {
                state.guest_build = Some(details.guest_build);
                state.guest_update_level = Some(details.guest_update_level);
                state.guest_tools_version = Some(details.guest_tools_version);
            }
            Ok(())
        })
    }

    pub fn event(&self, title: &str, description: &str, outcome: Outcome) -> Result<()> {
        let dir = if crate::signals::cleaning() {
            self.recovery_dir()
        } else {
            self.results()?
        };
        timeline::add(&self.id, dir, title, description, outcome, "", "")
    }
}

fn protected_template(name: &str) -> bool {
    [
        pins::TEMPLATE_NAME,
        pins::TEMPLATE_STAGING_NAME,
        pins::LINUX_TEMPLATE_NAME,
        pins::LINUX_TEMPLATE_STAGING_NAME,
        pins::LINUX_X64_TEMPLATE_NAME,
        pins::LINUX_X64_TEMPLATE_STAGING_NAME,
    ]
    .iter()
    .any(|pin| {
        name.strip_prefix(pin).is_some_and(|s| {
            s.is_empty() || s.starts_with("-backup-") || s.starts_with("-interrupted-")
        })
    })
}

pub(crate) fn checked_identity(
    record: &RunState,
    platform: Platform,
    id: &str,
    cleanup: bool,
) -> Result<Identity> {
    let invalid = || Error::blocked(format!("invalid recorded {platform} identity for {id}"));
    let expected = if record.identity_schema == Some(2) {
        identity(platform, id)
    } else {
        if !cleanup
            || record
                .identity_schema
                .is_some_and(|schema| platform == Platform::Windows || schema > 1)
        {
            return Err(invalid());
        }
        match platform {
            Platform::Macos => {
                let vm = format!("maclab-{id}");
                if protected_template(&vm) {
                    return Err(Error::blocked(
                        "refusing to clean up a pinned Tart template",
                    ));
                }
                // Only records from before the platform field used a lossy label.
                let label = if record.platform.is_none() {
                    id.replace('_', "-")
                } else {
                    id.to_owned()
                };
                Identity {
                    vm,
                    label: format!("com.maclab.vm.{label}"),
                }
            }
            Platform::Linux => Identity {
                vm: format!("maclab-linux-{id}"),
                label: format!("com.maclab.vm.linux.{id}"),
            },
            Platform::Windows => Identity {
                vm: format!("maclab-windows-{id}"),
                label: String::new(),
            },
        }
    };
    if record.vm_name != expected.vm
        || record
            .launch_label
            .as_deref()
            .map_or(platform != Platform::Windows, |label| {
                label != expected.label
            })
    {
        return Err(invalid());
    }
    Ok(expected)
}

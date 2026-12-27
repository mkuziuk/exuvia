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
    Backend, Config, Error, Identity, Outcome, Platform, Result, Status, identity, now, read_json,
    safe_name, safe_relative, state::RunState, timeline, write_json,
};

pub(crate) fn directory_id(metadata: &fs::Metadata) -> DirectoryId {
    DirectoryId {
        dev: metadata.dev().to_string(),
        ino: metadata.ino().to_string(),
    }
}

impl RunState {
    /// Also used by the read-only executor verifier, which must never claim
    /// the run or talk to the hypervisor to inspect a completed test.
    pub(crate) fn original_results(&self) -> Option<(File, DirectoryId)> {
        let path = &self.result_dir;
        let dir = OpenOptions::new()
            .read(true)
            .custom_flags(libc::O_DIRECTORY | libc::O_NOFOLLOW)
            .open(path)
            .ok()?;
        let stamp = directory_id(&dir.metadata().ok()?);
        (self.result_directory.as_ref() == Some(&stamp)
            && path.canonicalize().ok()?.as_os_str() == path.as_os_str())
        .then_some((dir, stamp))
    }

    pub(crate) fn check_identity(&self, id: &str, expected: &Identity) -> Result<()> {
        if self.run_id != id || self.vm_name != expected.vm || self.launch_label != expected.label {
            return Err(Error::blocked(format!(
                "invalid recorded {} identity for {id}",
                self.platform
            )));
        }
        Ok(())
    }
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
    pub identity: Identity,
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
        if state.status() != Status::Running {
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
            crate::fusion::checked_vmx(self, state)?;
        }
        Ok(())
    }

    /// Retention requires a complete record. Deletion can still recover
    /// a proved clone when its evidence directory is gone.
    pub fn for_cleanup(cfg: &Config, id: &str, keep: bool) -> Result<Self> {
        let access = if keep {
            Access::Normal
        } else {
            Access::Cleanup
        };
        Self::claim(cfg, id, access).map(|(run, _)| run)
    }

    pub fn for_secret(cfg: &Config, id: &str, clearing: bool) -> Result<(Self, RunState)> {
        let access = if clearing {
            Access::Guarded
        } else {
            Access::Normal
        };
        let (run, state) = Self::claim(cfg, id, access)?;
        // A lost readiness receipt retires the endpoint immediately. The
        // owned guest still needs deletion when its field cannot be cleared.
        if run.access == Access::OwnershipOnly {
            crate::lock::require_owner(&run)?;
            run.require_complete(clearing)?;
        }
        run.check_guest(&state)?;
        Ok((run, state))
    }

    pub fn for_finish(cfg: &Config, id: &str) -> Result<(Self, Status)> {
        let (run, state) = Self::claim(cfg, id, Access::Guarded)?;
        run.require_complete(false)?;
        Ok((run, state.status()))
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
        let raw = Self::read_locked(cfg, id, &directory)?;
        let (record, access) = RunState::decode(raw, id, access)?;
        let target = record.target()?;

        if target.backend == Backend::Fusion {
            cfg.validate_state_root()?;
        }
        // Keep the original directory open so its inode cannot be recycled
        // while a slow hypervisor command or transfer is running.
        let result_identity = record.original_results();
        let run = Self {
            id: id.into(),
            file,
            config: cfg.clone(),
            directory,
            result: record.result_dir.clone(),
            identity: identity(target.platform, id),
            access,
            result_identity,
            platform: target.platform,
            backend: target.backend,
            host: target.host,
            linux_x64: record.linux_x64 == Some(true),
            writer: Mutex::new(()),
        };
        run.validate(&record)?;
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
        if record.platform != self.platform
            || record.hypervisor != self.backend
            || record.execution_host != self.host
            || record.linux_x64 != (self.platform == Platform::Linux).then_some(self.linux_x64)
            || record.result_dir != self.result
        {
            return Err(Error::blocked(
                "recorded execution mode changed during command",
            ));
        }
        record.check_identity(&self.id, &self.identity)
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

    pub fn modify<T>(&self, edit: impl FnOnce(&mut RunState) -> Result<T>) -> Result<T> {
        let _guard = self
            .writer
            .lock()
            .map_err(|_| Error::blocked("run state writer failed"))?;
        let mut record = self.state()?;
        let value = edit(&mut record)?;
        self.validate(&record)?;
        write_json(&self.file, &record)?;
        Ok(value)
    }

    pub fn edit(&self, edit: impl FnOnce(&mut RunState)) -> Result<()> {
        self.modify(|s| {
            edit(s);
            Ok(())
        })
    }

    pub fn secret_bearing(&self) -> Result<bool> {
        self.state()?.secret_bearing()
    }

    /// Only local connections can overlap. KVM renews a shared worker lease.
    pub fn independent<A, B: Send>(
        &self,
        first: impl FnOnce() -> Result<A>,
        second: impl FnOnce() -> Result<B> + Send,
    ) -> Result<(A, B)> {
        if self.backend == Backend::Kvm {
            return Ok((first()?, second()?));
        }
        let (a, b) = crate::parallel(first, second)?;
        Ok((a?, b?))
    }

    pub fn check_startup(&self, record: &RunState) -> Result<()> {
        if record.status() != Status::Created {
            return Err(Error::blocked(format!(
                "run {} is not in created status",
                self.id
            )));
        }
        self.validate(record)
    }

    pub fn begin_with(
        &self,
        startup: crate::lifecycle::Startup,
        reserve: impl FnOnce(&mut RunState),
    ) -> Result<()> {
        crate::check_interrupted()?;
        crate::lock::require_owner(self)?;
        self.modify(|state| {
            self.check_startup(state)?;
            let at = now();
            state.begin(at.clone())?;
            if matches!(startup, crate::lifecycle::Startup::Application) {
                state.request_app_start(at)?;
            }
            reserve(state);
            Ok(())
        })
    }

    pub fn ready(&self, guest: crate::lifecycle::Guest) -> Result<()> {
        crate::check_interrupted()?;
        self.results()?;
        self.modify(|state| state.ready(guest))
    }

    pub fn event(&self, title: &str, description: &str, outcome: Outcome) -> Result<()> {
        let dir = if crate::signals::cleaning() {
            self.recovery_dir()
        } else {
            self.results()?
        };
        timeline::add(
            &self.id,
            dir,
            title,
            description,
            outcome,
            Default::default(),
        )
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::pins;

    #[test]
    fn claims_and_subsequent_reads_reject_identity_drift() {
        let root = tempfile::tempdir().unwrap();
        let path = root.path().canonicalize().unwrap();
        let cfg = Config::load(path.clone(), path.clone()).unwrap();
        let dir = path.join("runs/fixture");
        fs::create_dir_all(&dir).unwrap();
        let file = dir.join("state.json");
        let mut state = RunState::for_test();
        state.result_dir = path.join("results/fixture");
        write_json(&file, &state).unwrap();
        let run = Run::for_cleanup(&cfg, "fixture", false).unwrap();
        assert!(run.state().is_ok());
        assert!(run.edit(|s| s.launch_label.clear()).is_err());
        for name in [
            pins::TEMPLATE_NAME,
            pins::TEMPLATE_STAGING_NAME,
            pins::LINUX_TEMPLATE_NAME,
            pins::LINUX_TEMPLATE_STAGING_NAME,
            pins::LINUX_X64_TEMPLATE_NAME,
            pins::LINUX_X64_TEMPLATE_STAGING_NAME,
            "exuvia-run-linux-fixture",
            "exuvia-run-macos-other",
        ] {
            state.vm_name = name.into();
            write_json(&file, &state).unwrap();
            assert!(run.state().is_err(), "{name}");
        }
        drop(run);
        state.vm_name = "exuvia-run-macos-fixture".into();
        state.launch_label = "com.exuvia.run.macos.other".into();
        write_json(&file, &state).unwrap();
        let before = fs::read(&file).unwrap();
        assert!(Run::for_cleanup(&cfg, "fixture", false).is_err());
        assert_eq!(fs::read(&file).unwrap(), before);
    }
}

//! A command locks one run, not the entire harness. A state update replaces
//! one complete JSON object, preserving adapter-owned and older fields.
use std::{
    fs::{self, File, OpenOptions},
    os::unix::fs::{MetadataExt, OpenOptionsExt},
    path::{Path, PathBuf},
    sync::Mutex,
};

use serde::Deserialize;
use serde_json::{Value, json};

use crate::{
    Backend, Config, Error, Identity, Outcome, Platform, Result, Status, Target, checked_path,
    identity, now, pins, read_json, safe_name, safe_relative, timeline, write_json,
};

pub(crate) fn directory_id(metadata: &fs::Metadata) -> Value {
    // Keep inode numbers exact even when a shell release updates the record.
    json!({"dev": metadata.dev().to_string(), "ino": metadata.ino().to_string()})
}

/// Shell controllers recorded a start time only *after* a successful clone.
/// A preflight lock or a failed rollback alone grants no deletion authority.
pub(crate) fn legacy_clone_confirmation(record: &Value) -> bool {
    record.get("start_requested_at").is_none()
        && record
            .get("vm_start_at")
            .or_else(|| record.get("ready_at"))
            .and_then(Value::as_str)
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
    result_identity: Option<(File, Value)>,
    directory: File,
    writer: Mutex<()>,
}

// Missing fields have legacy defaults. Explicit null, false or a string in
// place of a boolean must never select a different adapter.
fn present<'de, T: Deserialize<'de>, D: serde::Deserializer<'de>>(
    d: D,
) -> std::result::Result<Option<T>, D::Error> {
    T::deserialize(d).map(Some)
}

#[derive(Deserialize)]
struct Header {
    #[serde(default, deserialize_with = "present")]
    run_id: Option<String>,
    #[serde(default, deserialize_with = "present")]
    platform: Option<Platform>,
    #[serde(default, deserialize_with = "present")]
    hypervisor: Option<Backend>,
    #[serde(default, deserialize_with = "present")]
    execution_host: Option<String>,
    #[serde(default)]
    linux_x64: bool,
    result_dir: PathBuf,
}

impl Header {
    fn parse(record: &Value, id: &str) -> Result<(Target, bool, PathBuf)> {
        if !record.is_object() {
            return Err(Error::blocked("expected a JSON object for run state"));
        }
        let header = Self::deserialize(record)
            .map_err(|_| Error::blocked("invalid recorded execution mode"))?;
        if header.run_id.as_deref().is_some_and(|stored| stored != id)
            || (record["identity_schema"] == 2 && header.run_id.is_none())
        {
            return Err(Error::blocked(
                "recorded run ID does not match the requested ID",
            ));
        }
        let platform = header.platform.unwrap_or(Platform::Macos);
        let target = Target::validated(
            platform,
            header
                .hypervisor
                .unwrap_or_else(|| platform.local_backend()),
            header.execution_host.unwrap_or_else(|| "local".to_owned()),
        )?;
        target.check_translation(header.linux_x64)?;
        let result = header.result_dir;
        if !result.is_absolute()
            || result.parent().is_none()
            || (record["identity_schema"] == 2
                && result.file_name().and_then(|s| s.to_str()) != Some(id))
        {
            return Err(Error::blocked("invalid recorded result directory"));
        }
        checked_path(&result)?;
        Ok((target, header.linux_x64, result))
    }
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

    pub fn open(cfg: &Config, id: &str) -> Result<Self> {
        let run = Self::recover(cfg, id)?;
        if !run.has_results() {
            return Err(Error::blocked(
                "recorded result directory is unavailable or unsafe",
            ));
        }
        Ok(run)
    }

    pub fn operational(cfg: &Config, id: &str) -> Result<Self> {
        let run = Self::open(cfg, id)?;
        run.check_operational()?;
        Ok(run)
    }

    pub fn guest(cfg: &Config, id: &str) -> Result<Self> {
        let run = Self::open(cfg, id)?;
        run.check_guest()?;
        Ok(run)
    }

    pub fn check_guest(&self) -> Result<()> {
        let state = self.check_operational()?;
        if state["status"] != Status::Running.as_str() {
            return Err(Error::blocked("this command requires a running guest"));
        }
        if unconfirmed_credential(&state) {
            return Err(Error::blocked(
                "credential operation did not complete. Use cleanup to delete this guest",
            ));
        }
        crate::lock::require_owner(self)
    }

    fn check_operational(&self) -> Result<Value> {
        let state = self.state()?;
        checked_identity(&state, self.platform, &self.id, false)?;
        if self.backend == Backend::Fusion {
            crate::fusion::recorded_vmx(self, false)?;
        }
        Ok(state)
    }

    /// Cleanup still has to work after evidence has gone missing. Keep its
    /// local log and adapter proofs in the locked state directory in that
    /// case. Never follow a replacement result symlink or recreate evidence.
    pub fn recover(cfg: &Config, id: &str) -> Result<Self> {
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
        let record = read_json(&file)?;
        let (target, linux_x64, result) = Header::parse(&record, id)?;
        if target.backend == Backend::Fusion {
            cfg.validate_state_root()?;
        }
        // Keep the original directory open so its inode cannot be recycled
        // while a slow hypervisor command or transfer is running.
        let result_identity = OpenOptions::new()
            .read(true)
            .custom_flags(libc::O_DIRECTORY | libc::O_NOFOLLOW)
            .open(&result)
            .ok()
            .filter(|_| {
                result
                    .canonicalize()
                    .is_ok_and(|p| p.as_os_str() == result.as_os_str())
            })
            .and_then(|dir| dir.metadata().ok().map(|m| (dir, directory_id(&m))))
            .filter(|(_, id)| {
                record
                    .get("result_directory")
                    .is_none_or(|saved| id == saved)
            });
        Ok(Self {
            id: id.into(),
            file,
            config: cfg.clone(),
            directory,
            result,
            result_identity,
            platform: target.platform,
            backend: target.backend,
            host: target.host,
            linux_x64,
            writer: Mutex::new(()),
        })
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

    fn validate(&self, record: &Value) -> Result<()> {
        let (target, linux_x64, result) = Header::parse(record, &self.id)?;
        if target.platform != self.platform
            || target.backend != self.backend
            || target.host != self.host
            || linux_x64 != self.linux_x64
            || result != self.result
        {
            return Err(Error::blocked(
                "recorded execution mode changed during command",
            ));
        }
        Ok(())
    }

    pub fn state(&self) -> Result<Value> {
        let file = Self::path(&self.config, &self.id)?;
        let current = fs::symlink_metadata(file.parent().unwrap())?;
        let reserved = self.directory.metadata()?;
        if (current.dev(), current.ino()) != (reserved.dev(), reserved.ino()) {
            return Err(Error::blocked("run directory changed during command"));
        }
        let record = read_json(&file)?;
        self.validate(&record)?;
        Ok(record)
    }

    pub fn modify(&self, edit: impl FnOnce(&mut Value) -> Result<()>) -> Result<()> {
        let _guard = self
            .writer
            .lock()
            .map_err(|_| Error::blocked("run state writer failed"))?;
        let mut record = self.state()?;
        // A shell-created record has no identity yet. Null records that the
        // first update found no usable evidence. A later directory with the
        // same name must not become eligible for a passing report.
        if record.get("result_directory").is_none() {
            record["result_directory"] = self
                .result_identity
                .as_ref()
                .map_or(Value::Null, |(_, id)| id.clone());
        }
        edit(&mut record)?;
        self.validate(&record)?;
        write_json(&self.file, &record)
    }

    pub fn update(&self, patch: Value) -> Result<()> {
        let Value::Object(fields) = patch else {
            return Err(Error::failed("state update must be a JSON object"));
        };
        self.modify(|state| {
            state
                .as_object_mut()
                .ok_or_else(|| Error::blocked("invalid run state"))?
                .extend(fields);
            Ok(())
        })
    }

    /// Once the guest can start another process or replace an application,
    /// earlier launch evidence no longer describes the active build. Missing
    /// means an install-only workflow. Null requires a new launch receipt.
    pub fn retire_launch(&self, state: &mut Value, launching: bool) -> Result<()> {
        let record = state
            .as_object_mut()
            .ok_or_else(|| Error::blocked("invalid run state"))?;
        if launching || record.get("app_launched") == Some(&Value::Bool(true)) {
            record.insert("launch_token".into(), Value::Null);
        }
        for key in [
            "app_launched",
            "app_launched_at",
            "launched_app",
            "secure_snapshot_sha256",
        ] {
            record.remove(key);
        }
        if self.platform == Platform::Windows {
            // An unscoped window list may initialize a fresh session. It
            // must never rebind a retired window after install or relaunch.
            for key in ["windows_hwnd", "windows_window_title", "windows_app"] {
                record.insert(key.into(), Value::Null);
            }
        }
        Ok(())
    }

    pub fn target(&self) -> Result<Target> {
        let target = Target::validated(self.platform, self.backend, self.host.clone())?;
        let state = self.state()?;
        if (state["identity_schema"] == 2 || state.get("expected_architecture").is_some())
            && state["expected_architecture"] != target.architecture
        {
            return Err(Error::blocked("unexpected recorded guest architecture"));
        }
        Ok(target)
    }

    pub fn status(&self) -> Result<Status> {
        let state = self.state()?;
        if state.get("status").is_none() && state["identity_schema"] != 2 {
            // Pre-schema records have only the cleanup path.
            return Ok(Status::Blocked);
        }
        Status::deserialize(&state["status"])
            .map_err(|_| Error::blocked("invalid recorded run status"))
    }

    pub fn secret_bearing(&self) -> Result<bool> {
        secret_bearing(&self.state()?)
    }

    pub fn identity(&self, cleanup: bool) -> Result<Identity> {
        let record = self.state()?;
        if !cleanup && record["status"] != "created" {
            return Err(Error::blocked(format!(
                "run {} is not in created status",
                self.id
            )));
        }
        let identity = checked_identity(&record, self.platform, &self.id, cleanup)?;
        if self.backend == Backend::Tart && record["identity_schema"] != 2 {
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

    pub fn begin_with(&self, startup: crate::lifecycle::Startup, mut extra: Value) -> Result<()> {
        crate::check_interrupted()?;
        crate::lock::require_owner(self)?;
        self.identity(false)?;
        extra["status"] = json!(Status::Starting);
        extra["vm_start_at"] = json!(now());
        // A refused start leaves no setup obligation. Once startup begins,
        // even a crash before installation must block an application pass.
        if matches!(startup, crate::lifecycle::Startup::Application) {
            extra["app_start_requested_at"] = extra["vm_start_at"].clone();
        }
        self.update(extra)
    }

    pub fn ready(&self, mut extra: Value) -> Result<()> {
        crate::check_interrupted()?;
        if self.status()? != Status::Starting || !extra.is_object() {
            return Err(Error::blocked("cannot mark a guest ready before startup"));
        }
        self.results()?;
        extra["status"] = json!(Status::Running);
        extra["ready_at"] = json!(now());
        self.update(extra)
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

pub fn unconfirmed_credential(state: &Value) -> bool {
    state.get("secret_failure").is_some()
        || state.get("secret_cleanup").is_some_and(|v| v != "safe")
}

/// Shell runs recorded aliases but no field identities. Initializing a new
/// empty list would lose earlier entries. Video omission alone precedes the
/// first lookup and can legitimately leave the run marked sensitive.
pub fn untracked_credential(state: &Value) -> bool {
    state["secret_bearing"] == true
        && state.get("secret_pending_fields").is_none()
        && !(state["video"]["status"] == "omitted"
            && state["secret_uses"].as_array().is_some_and(Vec::is_empty))
}

/// Missing fields on a pre-credentials record are safe. Contradictions must
/// never re-enable diagnostics after a controller has recorded credential use.
pub fn secret_bearing(state: &Value) -> Result<bool> {
    let invalid = || Error::blocked("invalid recorded credential policy");
    let flag = match state.get("secret_bearing") {
        Some(Value::Bool(b)) => *b,
        None => false,
        _ => return Err(invalid()),
    };
    let history = match state.get("secret_uses") {
        Some(Value::Array(uses)) => !uses.is_empty(),
        None => false,
        _ => return Err(invalid()),
    };
    let pending = match state.get("secret_pending_fields") {
        None => false,
        Some(Value::Array(fields))
            if fields
                .iter()
                .all(|field| field.as_str().is_some_and(crate::lowercase_sha256)) =>
        {
            !fields.is_empty()
        }
        _ => return Err(invalid()),
    };
    if (!flag && (history || pending || state["video"]["status"] == "omitted"))
        || (pending && state["secret_cleanup"] == "safe")
    {
        return Err(invalid());
    }
    Ok(flag)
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
    record: &Value,
    platform: Platform,
    id: &str,
    cleanup: bool,
) -> Result<Identity> {
    let invalid = || Error::blocked(format!("invalid recorded {platform} identity for {id}"));
    let expected = if record["identity_schema"] == 2 {
        identity(platform, id)
    } else {
        if !cleanup
            || record
                .get("identity_schema")
                .is_some_and(|schema| platform == Platform::Windows || (schema != 0 && schema != 1))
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
                let label = if record.get("platform").is_none() {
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
    if record["vm_name"] != expected.vm
        || (record["launch_label"] != expected.label
            && !(platform == Platform::Windows && record.get("launch_label").is_none()))
    {
        return Err(invalid());
    }
    Ok(expected)
}

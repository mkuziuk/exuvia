//! A command locks one run, not the entire harness. A state update replaces
//! one complete JSON object, preserving adapter-owned and older fields.
use std::{
    fs::{self, File, OpenOptions},
    os::unix::fs::{MetadataExt, OpenOptionsExt},
    path::PathBuf,
    sync::Mutex,
};

use serde::Deserialize;
use serde_json::{Value, json};

use crate::{
    Backend, Config, Error, Identity, Outcome, Platform, Result, Status, Target, checked_path,
    identity, now, pins, read_json, safe_name, safe_relative, timeline, write_json,
};

#[derive(Debug)]
pub struct Run {
    pub id: String,
    pub config: Config,
    pub file: PathBuf,
    pub result: PathBuf,
    pub platform: Platform,
    pub backend: Backend,
    pub host: String,
    pub linux_x64: bool,
    unavailable_result: Option<PathBuf>,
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
        self.check_access(&state)
    }

    /// Old records can lack a reservation. Every new controller startup
    /// persists its intent before claiming the slot and must still own it.
    pub fn check_access(&self, state: &Value) -> Result<()> {
        if !crate::lock::owns(self)? && state.get("start_requested_at").is_some() {
            return Err(Error::blocked("run lost its platform reservation"));
        }
        Ok(())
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
        // inode on each commit. Child commands don't inherit this descriptor.
        let directory = OpenOptions::new()
            .read(true)
            .custom_flags(libc::O_DIRECTORY | libc::O_NOFOLLOW)
            .open(file.parent().unwrap())?;
        directory
            .try_lock()
            .map_err(|e| Error::blocked(format!("cannot claim run {id} for this command: {e}")))?;
        let (target, linux_x64, mut result) = Header::parse(&read_json(&file)?, id)?;
        if target.backend == Backend::Fusion {
            cfg.validate_state_root()?;
        }
        let unavailable_result = if result.is_dir()
            && result
                .canonicalize()
                .is_ok_and(|canonical| canonical.as_os_str() == result.as_os_str())
        {
            None
        } else {
            Some(std::mem::replace(
                &mut result,
                file.parent().unwrap().to_owned(),
            ))
        };
        Ok(Self {
            id: id.into(),
            file,
            config: cfg.clone(),
            directory,
            result,
            unavailable_result,
            platform: target.platform,
            backend: target.backend,
            host: target.host,
            linux_x64,
            writer: Mutex::new(()),
        })
    }

    pub fn has_results(&self) -> bool {
        self.unavailable_result.is_none()
    }

    fn validate(&self, record: &Value) -> Result<()> {
        let (target, linux_x64, result) = Header::parse(record, &self.id)?;
        if target.platform != self.platform
            || target.backend != self.backend
            || target.host != self.host
            || linux_x64 != self.linux_x64
            || &result != self.unavailable_result.as_ref().unwrap_or(&self.result)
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
        checked_identity(&record, self.platform, &self.id, cleanup)
    }

    pub fn begin(&self) -> Result<()> {
        self.begin_with(json!({}))
    }

    pub fn begin_with(&self, mut extra: Value) -> Result<()> {
        crate::check_interrupted()?;
        crate::lock::require_owner(self)?;
        self.identity(false)?;
        extra["status"] = json!(Status::Starting);
        extra["vm_start_at"] = json!(now());
        self.update(extra)
    }

    pub fn ready(&self, mut extra: Value) -> Result<()> {
        crate::check_interrupted()?;
        if self.status()? != Status::Starting || !extra.is_object() {
            return Err(Error::blocked("cannot mark a guest ready before startup"));
        }
        extra["status"] = json!(Status::Running);
        extra["ready_at"] = json!(now());
        self.update(extra)
    }

    pub fn event(&self, title: &str, description: &str, outcome: Outcome) -> Result<()> {
        timeline::add(&self.id, &self.result, title, description, outcome, "", "")
    }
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
    if !flag && (history || state["video"]["status"] == "omitted") {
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

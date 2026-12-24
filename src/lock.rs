//! Persistent platform reservations are also understood by the shell template
//! builders. Publish the entire directory (including its owner) in one move.
//! A process dying halfway through setup cannot leave an ownerless live lock.
use std::{fs, io, path::Path};

use rustix::fs::{CWD, RenameFlags, renameat_with};

use crate::{Config, Error, Platform, Result, Run, safe_relative};

fn owner(path: &Path) -> Result<Option<String>> {
    match path.symlink_metadata() {
        Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(None),
        Ok(m) if m.is_file() => {
            let text = fs::read_to_string(path)?;
            let id = text.trim_end_matches('\n');
            if id.is_empty() || id.contains(['\n', '\r']) {
                return Err(Error::blocked("invalid VM lock owner"));
            }
            Ok(Some(id.into()))
        }
        _ => Err(Error::blocked("cannot verify VM lock owner")),
    }
}

fn slot(cfg: &Config, platform: Platform) -> Result<std::path::PathBuf> {
    safe_relative(&cfg.state, &format!("active/{platform}"))
}

fn current(cfg: &Config, platform: Platform) -> Result<Option<String>> {
    let dir = slot(cfg, platform)?;
    if !dir.try_exists()? {
        return Ok(None);
    }
    Ok(Some(
        owner(&dir.join("owner"))?.unwrap_or_else(|| "owner unknown".into()),
    ))
}

fn legacy(cfg: &Config, platform: Platform) -> Result<Option<String>> {
    if platform != Platform::Macos {
        return Ok(None);
    }
    owner(&safe_relative(&cfg.state, "active/owner")?)
}

pub fn busy(cfg: &Config, platform: Platform) -> Result<Option<String>> {
    match legacy(cfg, platform)? {
        Some(id) => Ok(Some(format!("legacy owner {id}"))),
        None => current(cfg, platform),
    }
}

pub fn acquire(run: &Run) -> Result<()> {
    let platform = run.platform;
    let slot = slot(&run.config, platform)?;
    let parent = slot.parent().unwrap();
    fs::create_dir_all(parent)?;
    if let Some(owner) = busy(&run.config, platform)? {
        return Err(Error::blocked(format!(
            "{owner} already owns the {platform} VM lock"
        )));
    }
    let stage = tempfile::Builder::new()
        .prefix(".claim-")
        .tempdir_in(parent)?;
    fs::write(stage.path().join("owner"), format!("run:{}\n", run.id))?;
    renameat_with(CWD, stage.path(), CWD, &slot, RenameFlags::NOREPLACE)
        .map_err(|e| Error::blocked(format!("could not acquire the {platform} VM lock: {e}")))?;
    let _ = stage.keep();
    Ok(())
}

pub fn owns(run: &Run) -> Result<bool> {
    let legacy = legacy(&run.config, run.platform)?;
    let current = current(&run.config, run.platform)?;
    if legacy.as_ref().is_some_and(|id| id != &run.id)
        || current
            .as_ref()
            .is_some_and(|id| id != &run.id && id != &format!("run:{}", run.id))
    {
        return Err(Error::blocked(format!(
            "another owner holds the {} VM lock",
            run.platform
        )));
    }
    Ok(current.is_some() || legacy.is_some())
}

/// A report for a deleted guest can coexist with a later run on this
/// platform. Only an outstanding claim for this ID needs reconciliation.
pub fn reserved(cfg: &Config, platform: Platform, id: &str) -> Result<bool> {
    let active = current(cfg, platform)?;
    if active.as_deref() == Some("owner unknown") {
        return Err(Error::blocked("cannot verify VM lock owner"));
    }
    Ok(active.is_some_and(|o| o == id || o == format!("run:{id}"))
        || legacy(cfg, platform)?.as_deref() == Some(id))
}

pub fn require_owner(run: &Run) -> Result<()> {
    // Historical untyped owners authorize cleanup only.
    let owned = if crate::signals::cleaning() {
        owns(run)?
    } else {
        legacy(&run.config, run.platform)?.is_none()
            && current(&run.config, run.platform)? == Some(format!("run:{}", run.id))
    };
    if !owned {
        return Err(Error::blocked("run no longer owns its platform lock"));
    }
    Ok(())
}

pub fn release(run: &Run) -> Result<()> {
    if !owns(run)? {
        return Ok(());
    }
    let slot = slot(&run.config, run.platform)?;
    let parent = slot.parent().unwrap();
    if slot.try_exists()? {
        for entry in fs::read_dir(&slot)? {
            if entry?.file_name() != "owner" {
                return Err(Error::blocked("unexpected file in VM lock directory"));
            }
        }
        // Detach only this platform's directory. Never remove the parent:
        // other guests and the legacy macOS reservation can coexist there.
        let retired = tempfile::Builder::new()
            .prefix(".release-")
            .tempdir_in(parent)?;
        fs::rename(&slot, retired.path().join("lock"))?;
    }
    if run.platform == Platform::Macos
        && legacy(&run.config, run.platform)?.as_deref() == Some(&run.id)
    {
        fs::remove_file(parent.join("owner"))?;
    }
    Ok(())
}

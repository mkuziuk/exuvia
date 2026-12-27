//! Persistent platform reservations are also understood by the shell template
//! builders. Publish the entire directory (including its owner) in one move.
//! A process dying halfway through setup cannot leave an ownerless live lock.
use std::{fs, path::Path};

use rustix::fs::{CWD, RenameFlags, renameat_with};

use crate::{Error, Platform, Result, Run, safe_name, safe_relative};

fn slot(state: &Path, platform: Platform) -> Result<std::path::PathBuf> {
    safe_relative(state, &format!("active/{platform}"))
}

fn valid_owner(owner: &str, platform: Platform) -> bool {
    match owner.split_once(':') {
        Some(("run", id)) => safe_name(id, 128),
        Some(("template", name)) => name == platform.as_str(),
        _ => false,
    }
}

pub fn busy(state: &Path, platform: Platform) -> Result<Option<String>> {
    // An unscoped reservation is an obstruction, never an ownership token.
    if platform == Platform::Macos && safe_relative(state, "active/owner")?.try_exists()? {
        return Err(Error::blocked("cannot verify unscoped macOS reservation"));
    }
    let dir = slot(state, platform)?;
    if !dir.try_exists()? {
        return Ok(None);
    }
    let file = safe_relative(&dir, "owner")?;
    if !file.is_file() {
        return Err(Error::blocked("cannot verify VM lock owner"));
    }
    let text = fs::read_to_string(file).map_err(|_| Error::blocked("cannot read VM lock owner"))?;
    let owner = text.strip_suffix('\n').unwrap_or(&text);
    if !valid_owner(owner, platform) {
        return Err(Error::blocked("invalid VM lock owner"));
    }
    Ok(Some(owner.into()))
}

pub fn acquire(run: &Run) -> Result<()> {
    let platform = run.platform;
    let slot = slot(&run.config.state, platform)?;
    let parent = slot.parent().unwrap();
    fs::create_dir_all(parent)?;
    if let Some(owner) = busy(&run.config.state, platform)? {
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
    match busy(&run.config.state, run.platform)? {
        None => Ok(false),
        Some(owner) if owner.strip_prefix("run:") == Some(run.id.as_str()) => Ok(true),
        Some(owner) => Err(Error::blocked(format!(
            "{owner} already owns the {} VM lock",
            run.platform
        ))),
    }
}

/// A report for a deleted guest can coexist with a later run on this
/// platform. Only an outstanding claim for this ID needs reconciliation.
pub fn reserved(state: &Path, platform: Platform, id: &str) -> Result<bool> {
    Ok(busy(state, platform)?.is_some_and(|owner| owner.strip_prefix("run:") == Some(id)))
}

pub fn require_owner(run: &Run) -> Result<()> {
    if !owns(run)? {
        return Err(Error::blocked("run no longer owns its platform lock"));
    }
    Ok(())
}

pub fn release(run: &Run) -> Result<()> {
    if !owns(run)? {
        return Ok(());
    }
    let slot = slot(&run.config.state, run.platform)?;
    let parent = slot.parent().unwrap();
    for entry in fs::read_dir(&slot)? {
        if entry?.file_name() != "owner" {
            return Err(Error::blocked("unexpected file in VM lock directory"));
        }
    }
    // Detach only this platform's directory. Other guests share the parent.
    let retired = tempfile::Builder::new()
        .prefix(".release-")
        .tempdir_in(parent)?;
    fs::rename(&slot, retired.path().join("lock"))?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_a_typed_owner_can_reserve_its_platform() {
        assert!(valid_owner("run:demo_123.test", Platform::Macos));
        assert!(valid_owner("template:linux", Platform::Linux));
        for owner in [
            "",
            "demo",
            "run:",
            "run:../demo",
            "run:demo\n",
            "run:template:linux",
            "template:macos",
            "template:linux:extra",
            "guest:demo",
        ] {
            assert!(!valid_owner(owner, Platform::Linux), "{owner:?}");
        }
    }
}

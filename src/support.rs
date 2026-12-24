use std::{
    env,
    fs::{self, File, OpenOptions},
    io::{self, Write},
    os::unix::fs::{MetadataExt, OpenOptionsExt, PermissionsExt},
    path::{Component, Path, PathBuf},
};

use chrono::{SecondsFormat, Utc};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use tempfile::NamedTempFile;

use crate::{Error, Result, Run};

pub fn now() -> String {
    Utc::now().to_rfc3339_opts(SecondsFormat::Secs, true)
}

pub fn epoch() -> u64 {
    Utc::now().timestamp() as u64
}

pub fn sha256(bytes: &[u8]) -> String {
    format!("{:x}", Sha256::digest(bytes))
}

pub fn sha256_hex(text: &str) -> bool {
    text.len() == 64 && text.bytes().all(|c| c.is_ascii_hexdigit())
}

pub fn lowercase_sha256(text: &str) -> bool {
    sha256_hex(text) && !text.bytes().any(|c| c.is_ascii_uppercase())
}

pub fn sha256_file(path: &Path) -> Result<String> {
    let mut digest = Sha256::new();
    io::copy(&mut File::open(path)?, &mut digest)?;
    Ok(format!("{:x}", digest.finalize()))
}

pub fn verify_transfer(run: &Run, expected: &str, actual: &str, remote_path: &str) -> Result<()> {
    if actual != expected || !sha256_hex(expected) {
        return Err(Error::blocked(
            "artifact guest SHA-256 differs from the Mac source",
        ));
    }
    write_json(
        &run.result.join("install/transfer-proof.json"),
        &json!({
            "verified": "guest-sha256-readback", "sha256": actual, "guest_path": remote_path,
        }),
    )?;
    run.update(json!({"artifact_transferred_sha256": actual}))
}

/// An optional log must never prevent teardown or append to a linked file,
/// device or pipe in a result directory.
pub fn diagnostic_log(path: &Path) -> Option<File> {
    OpenOptions::new()
        .create(true)
        .append(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .mode(0o600)
        .open(path)
        .ok()
        .filter(|f| f.metadata().is_ok_and(|m| m.is_file() && m.nlink() == 1))
}

pub fn command_path(name: &str) -> Result<PathBuf> {
    let mut paths = env::split_paths(&env::var_os("PATH").unwrap_or_default())
        .map(|dir| dir.join(name))
        .collect::<Vec<_>>();
    if name.contains('/') {
        paths = vec![name.into()];
    }
    paths
        .into_iter()
        .find(|path| {
            path.metadata()
                .is_ok_and(|m| m.is_file() && m.permissions().mode() & 0o111 != 0)
        })
        .ok_or_else(|| Error::blocked(format!("required command is missing: {name}")))
}

pub fn need_command(name: &str) -> Result<()> {
    command_path(name).map(drop)
}

pub fn safe_name(value: &str, max: usize) -> bool {
    value.len() <= max
        && value
            .as_bytes()
            .first()
            .is_some_and(u8::is_ascii_alphanumeric)
        && value
            .bytes()
            .all(|c| c.is_ascii_alphanumeric() || b"._-".contains(&c))
}

pub fn checked_path(path: &Path) -> Result<&str> {
    path.to_str()
        .filter(|s| !s.contains(['\n', '\r', '\0']))
        .ok_or_else(|| Error::blocked("expected a single-line UTF-8 path"))
}

/// Require every existing component to be real, including broken symlinks
/// which would otherwise look like an available destination.
pub fn safe_relative(root: &Path, relative: &str) -> Result<PathBuf> {
    let mut dest = root.to_path_buf();
    if relative.is_empty() || relative.contains(['\0', '\n', '\r']) {
        return Err(Error::usage("expected a nonempty relative path"));
    }
    for component in Path::new(relative).components() {
        // Existing shell timelines can prefix their evidence with "./".
        if component == Component::CurDir {
            continue;
        }
        let Component::Normal(name) = component else {
            return Err(Error::usage("path must stay inside the run directory"));
        };
        dest.push(name);
        match dest.symlink_metadata() {
            Ok(m) if m.is_symlink() => {
                return Err(Error::blocked(format!("symlink in {}", dest.display())));
            }
            Err(e) if e.kind() != io::ErrorKind::NotFound => return Err(e.into()),
            _ => {}
        }
    }
    if dest == root {
        return Err(Error::usage(
            "expected a file or directory inside the run directory",
        ));
    }
    Ok(dest)
}

pub fn atomic_file<T>(path: &Path, write: impl FnOnce(&mut File) -> Result<T>) -> Result<T> {
    let parent = path
        .parent()
        .ok_or_else(|| Error::blocked("missing file parent"))?;
    if path.is_symlink() {
        return Err(Error::blocked(format!(
            "refusing to replace symlink: {}",
            path.display()
        )));
    }
    let mut temp = NamedTempFile::new_in(parent)?;
    let result = write(temp.as_file_mut())?;
    temp.as_file_mut().flush()?;
    temp.persist(path).map_err(|e| e.error)?;
    Ok(result)
}

pub fn atomic_write(path: &Path, bytes: &[u8]) -> Result<()> {
    atomic_file(path, |file| Ok(file.write_all(bytes)?))
}

pub fn write_json(path: &Path, data: &Value) -> Result<()> {
    let mut bytes = serde_json::to_vec_pretty(data)?;
    bytes.push(b'\n');
    atomic_write(path, &bytes)
}

pub fn read_json(path: &Path) -> Result<Value> {
    let bytes = fs::read(path)
        .map_err(|e| Error::blocked(format!("cannot read {}: {e}", path.display())))?;
    Ok(crate::json::parse(&bytes)?)
}

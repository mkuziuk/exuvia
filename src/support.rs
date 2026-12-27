use std::{
    env,
    fs::{self, File, OpenOptions},
    io::{self, Read, Write},
    os::unix::fs::{MetadataExt, OpenOptionsExt, PermissionsExt},
    path::{Component, Path, PathBuf},
};

use chrono::{DateTime, FixedOffset, SecondsFormat, SubsecRound, Utc};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use sha2::{Digest, Sha256};
use tempfile::NamedTempFile;

use crate::{Error, Result};

/// Join both operations before the caller handles either outcome. Some
/// startup probes can be retried only after the other gate succeeds.
pub fn parallel<A, B: Send>(
    first: impl FnOnce() -> A,
    second: impl FnOnce() -> B + Send,
) -> Result<(A, B)> {
    std::thread::scope(|scope| {
        let job = std::thread::Builder::new().spawn_scoped(scope, second)?;
        let a = first();
        let b = job.join().map_err(|_| Error::blocked("worker failed"))?;
        Ok((a, b))
    })
}

/// Keep the original receipt spelling for round trips and exact attempt
/// matching. Reports can compare instants without parsing the same text again.
#[derive(Clone, Debug, Eq, PartialEq, Serialize)]
#[serde(transparent)]
pub struct Timestamp {
    text: Box<str>,
    #[serde(skip)]
    instant: DateTime<FixedOffset>,
}

impl<'de> Deserialize<'de> for Timestamp {
    fn deserialize<D: serde::Deserializer<'de>>(d: D) -> std::result::Result<Self, D::Error> {
        let text = Box::<str>::deserialize(d)?;
        let instant = DateTime::parse_from_rfc3339(&text).map_err(serde::de::Error::custom)?;
        Ok(Self { text, instant })
    }
}

impl Timestamp {
    pub fn as_str(&self) -> &str {
        &self.text
    }

    pub fn seconds_since(&self, start: &Self) -> Option<i64> {
        (self.instant >= start.instant).then(|| (self.instant - start.instant).num_seconds())
    }
}

pub fn now() -> Timestamp {
    let instant = Utc::now().fixed_offset().trunc_subsecs(0);
    Timestamp {
        text: instant.to_rfc3339_opts(SecondsFormat::Secs, true).into(),
        instant,
    }
}

pub fn epoch() -> u64 {
    Utc::now().timestamp() as u64
}

fn digest_hex(bytes: &[u8]) -> String {
    use std::fmt::Write;
    let mut value = String::with_capacity(64);
    for byte in bytes {
        write!(value, "{byte:02x}").expect("writing to a String is infallible");
    }
    value
}

pub fn sha256(bytes: &[u8]) -> String {
    digest_hex(&Sha256::digest(bytes))
}

pub fn sha256_hex(text: &str) -> bool {
    text.len() == 64 && text.bytes().all(|c| c.is_ascii_hexdigit())
}

pub fn lowercase_sha256(text: &str) -> bool {
    sha256_hex(text) && !text.bytes().any(|c| c.is_ascii_uppercase())
}

pub fn sha256_file(path: &Path) -> Result<String> {
    sha256_reader(File::open(path)?)
}

/// Read from the same descriptor that established the file's type and size.
pub fn sha256_reader(mut file: File) -> Result<String> {
    let mut digest = Sha256::new();
    let mut buffer = vec![0u8; 128 * 1024];
    loop {
        match file.read(&mut buffer) {
            Ok(0) => break,
            Ok(n) => digest.update(&buffer[..n]),
            Err(error) if error.kind() == io::ErrorKind::Interrupted => continue,
            Err(error) => return Err(error.into()),
        }
    }
    Ok(digest_hex(&digest.finalize()))
}

/// A symlink, pipe or device cannot stand in for local evidence or a receipt.
pub fn regular_file(path: &Path) -> Result<File> {
    let file = OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(path)?;
    if !file.metadata()?.is_file() {
        return Err(Error::blocked("expected a regular file"));
    }
    Ok(file)
}

pub fn append_log(path: &Path, bytes: &[u8]) {
    if let Some(mut file) = diagnostic_log(path) {
        let _ = file.write_all(bytes);
    }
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
        // A leading "./" still names a path inside the run directory.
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

pub fn write_json(path: &Path, data: &impl serde::Serialize) -> Result<()> {
    let mut bytes = serde_json::to_vec_pretty(data)?;
    bytes.push(b'\n');
    atomic_write(path, &bytes)
}

pub fn read_json(path: &Path) -> Result<Value> {
    let bytes = fs::read(path)
        .map_err(|e| Error::blocked(format!("cannot read {}: {e}", path.display())))?;
    Ok(crate::json::parse(&bytes)?)
}

#[test]
fn both_checksum_paths_match_the_million_a_test_vector() -> Result<()> {
    let source = vec![b'a'; 1_000_000];
    let expected = "cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0";
    let mut file = NamedTempFile::new()?;
    file.write_all(&source)?;
    assert_eq!(sha256(&source), expected);
    assert_eq!(sha256_file(file.path())?, expected);
    Ok(())
}

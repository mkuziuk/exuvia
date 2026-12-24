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

/// A staging attempt must never replace a previous installation's provenance.
/// Keep its digest and any guest readback private until the installer has
/// succeeded and the adapter has validated its launch token.
pub struct StagedArtifact {
    pub source: PathBuf,
    pub payload: PathBuf,
    _staging: tempfile::TempDir,
    started_at: String,
    digest: String,
    guest_path: Option<String>,
}

impl StagedArtifact {
    pub fn new(run: &Run, source: &Path) -> Result<Self> {
        // A disconnected SSH client cannot cancel an installer that is
        // already running in the guest. Do not even replace its input file.
        if run
            .state()?
            .get("install_pending")
            .is_some_and(|attempt| attempt["installer_exited"] != true)
        {
            return Err(Error::blocked(
                "an earlier installer may still be running. Clean up and use a fresh guest",
            ));
        }
        let started_at = now();
        if !source.try_exists()? {
            return Err(Error::usage(format!(
                "artifact does not exist: {}",
                source.display()
            )));
        }
        let kind = source.symlink_metadata()?.file_type();
        let bundle = run.platform == crate::Platform::Macos
            && kind.is_dir()
            && source.extension().is_some_and(|s| s == "app");
        if !bundle && !kind.is_file() {
            return Err(Error::blocked(
                "expected a regular, non-symlink artifact or macOS app bundle",
            ));
        }
        let source = source.canonicalize()?;
        checked_path(&source)?;
        let staging = tempfile::Builder::new()
            .prefix("exuvia-artifact-")
            .tempdir()?;
        // Never reopen the build output after validation. A rebuild may
        // replace it while the VM is booting or SSH is preparing a transfer.
        let payload = if bundle {
            let zip = staging.path().join("artifact.zip");
            let result = crate::transport::exchange(
                std::process::Command::new("/usr/bin/ditto")
                    .args(["-c", "-k", "--sequesterRsrc", "--keepParent"])
                    .arg(&source)
                    .arg(&zip),
                None,
                None,
            )?;
            if !result.status.success() {
                return Err(Error::blocked("failed to package app bundle for transfer"));
            }
            zip
        } else {
            let copy = staging.path().join(source.file_name().unwrap());
            fs::copy(&source, &copy)?;
            copy
        };
        Ok(Self {
            source,
            started_at,
            digest: sha256_file(&payload)?,
            payload,
            _staging: staging,
            guest_path: None,
        })
    }

    pub fn verify(&mut self, actual: &str, remote: &str) -> Result<()> {
        if actual != self.digest {
            return Err(Error::blocked(
                "artifact guest SHA-256 differs from the Mac source",
            ));
        }
        self.guest_path = Some(remote.to_owned());
        Ok(())
    }

    /// Once the installer can change the guest, a lost SSH reply cannot
    /// prove the previously launched build is still installed. Keep its
    /// checksum as history, but retire its launch and window before sending.
    pub fn invoke(&self, run: &Run, args: &[&str]) -> Result<std::process::Output> {
        run.modify(|state| {
            let record = state
                .as_object_mut()
                .ok_or_else(|| Error::blocked("invalid run state"))?;
            record.insert(
                "install_pending".into(),
                json!({"started_at":self.started_at}),
            );
            // A missing token is compatible with a manual install-only run.
            // A null token means an earlier launch now needs to be repeated.
            if record.get("app_launched") == Some(&Value::Bool(true)) {
                record.insert("launch_token".into(), Value::Null);
            }
            for key in [
                "app_launched",
                "app_launched_at",
                "launched_app",
                "windows_hwnd",
                "windows_window_title",
                "windows_app",
            ] {
                record.remove(key);
            }
            Ok(())
        })?;
        let output = crate::transport::output(run, args, None)?;
        // Once the remote command has returned, an invalid receipt still
        // prevents a pass but a verified reinstall is safe. OpenSSH reserves
        // exit 255 for transport failures, including a lost reply.
        if matches!(output.status.code(), Some(0..=254)) {
            run.update(json!({"install_pending": {
                "started_at":self.started_at, "installer_exited":true
            }}))?;
        }
        Ok(output)
    }

    pub fn publish(self, run: &Run, mut metadata: Value) -> Result<()> {
        let artifact = checked_path(&self.source)?;
        metadata["artifact"] = json!(artifact);
        let source = if artifact.ends_with(".app") {
            "artifact.zip"
        } else {
            artifact
        };
        if self.guest_path.is_none() && (run.backend == crate::Backend::Kvm || run.linux_x64) {
            return Err(Error::blocked("missing artifact guest SHA-256 readback"));
        }
        // Prepare the checksum before replacing the proof. A failed write of
        // either evidence file leaves the previous checksum in place.
        let checksum = safe_relative(run.results()?, "install/artifact.sha256")?;
        if checksum.try_exists()? && !checksum.is_file() {
            return Err(Error::blocked("expected a regular artifact checksum file"));
        }
        atomic_file(&checksum, |file| {
            writeln!(file, "{}  {source}", self.digest)?;
            if let Some(remote) = self.guest_path {
                write_json(
                    &safe_relative(run.results()?, "install/transfer-proof.json")?,
                    &json!({
                        "verified": "guest-sha256-readback", "sha256": self.digest, "guest_path": remote,
                    }),
                )?;
                metadata["artifact_transferred_sha256"] = json!(self.digest);
            }
            Ok(())
        })?;
        // The atomic state replacement is authoritative for reports.
        metadata["artifact_sha256"] = self.digest.into();
        metadata["install_start_at"] = self.started_at.into();
        run.modify(|state| {
            let record = state
                .as_object_mut()
                .ok_or_else(|| Error::blocked("invalid run state"))?;
            record.remove("install_pending");
            let Value::Object(fields) = metadata else {
                return Err(Error::blocked("invalid installation metadata"));
            };
            record.extend(fields);
            Ok(())
        })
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

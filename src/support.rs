use std::{
    env,
    fs::{self, File, OpenOptions},
    io::{self, Read, Write},
    os::unix::fs::{MetadataExt, OpenOptionsExt, PermissionsExt},
    path::{Component, Path, PathBuf},
};

use chrono::{SecondsFormat, Utc};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use tempfile::NamedTempFile;

use crate::{Error, Result, Run, Status, workflow::Format};

pub fn now() -> String {
    Utc::now().to_rfc3339_opts(SecondsFormat::Secs, true)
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
    let mut digest = Sha256::new();
    let mut file = File::open(path)?;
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

// The archive makes one trip to a local Tart guest. Fast deflate avoids
// spending seconds recompressing a large bundle before the guest can boot.
fn package_app(source: &Path, zip: &Path) -> Result<()> {
    let output = crate::transport::exchange(
        std::process::Command::new("/usr/bin/ditto")
            .args(["-c", "-k", "--sequesterRsrc", "--keepParent"])
            .args(["--zlibCompressionLevel", "1"])
            .arg(source)
            .arg(zip),
        None,
        None,
    )?;
    if !output.status.success() {
        return Err(Error::blocked("failed to package app bundle for transfer"));
    }
    Ok(())
}

/// A staging attempt must never replace a previous installation's provenance.
/// Keep its digest and any guest readback private until the installer has
/// succeeded and the adapter has validated its launch token.
pub struct StagedArtifact {
    pub source: PathBuf,
    pub payload: PathBuf,
    pub format: Format,
    pub before_boot: bool,
    pub app_name: String,
    host_architecture: Option<String>,
    _staging: tempfile::TempDir,
    started_at: String,
    digest: String,
    guest_path: Option<String>,
}

/// Only an adapter that has verified the guest reply can identify the
/// launch token. Keep the command's display output separate from it.
pub struct InstallReceipt {
    pub token: String,
    pub output: String,
    pub architecture: String,
    pub artifact_type: Option<String>,
    pub x64_emulated: Option<bool>,
}

impl StagedArtifact {
    pub fn new(run: &Run, source: &Path, app_name: &str) -> Result<Self> {
        // A disconnected SSH client cannot cancel an installer that is
        // already running in the guest. Do not even replace its input file.
        let state = run.state()?;
        if state
            .install_pending
            .is_some_and(|attempt| !attempt.installer_exited)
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
        let format = Format::from_path(run.platform, source)?;
        let bundle = format == Format::Bundle;
        if (bundle && !kind.is_dir()) || (!bundle && !kind.is_file()) {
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
        let payload = staging
            .path()
            .canonicalize()?
            .join(format!("artifact.{}", format.extension()));
        if bundle {
            package_app(&source, &payload)?;
        } else {
            fs::copy(&source, &payload)?;
        }
        let before_boot = state.status == Status::Created;
        if before_boot || run.linux_x64 {
            run.state()?.checked_target()?;
        }
        let host_architecture = format.inspect(run, &payload, app_name, before_boot)?;
        Ok(Self {
            source,
            format,
            before_boot,
            host_architecture,
            app_name: app_name.to_owned(),
            started_at,
            digest: sha256_file(&payload)?,
            payload,
            _staging: staging,
            guest_path: None,
        })
    }

    pub fn digest(&self) -> &str {
        &self.digest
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
    pub fn invoke(
        &self,
        run: &Run,
        install: impl FnOnce() -> Result<std::process::Output>,
    ) -> Result<std::process::Output> {
        run.edit(|state| {
            run.retire_launch(state, false);
            state.install_pending = Some(crate::state::PendingInstall {
                started_at: self.started_at.clone(),
                installer_exited: false,
            });
        })?;
        let output = install()?;
        // Once the remote command has returned, an invalid receipt still
        // prevents a pass but a verified reinstall is safe. OpenSSH reserves
        // exit 255 for transport failures, including a lost reply.
        if matches!(output.status.code(), Some(0..=254)) {
            run.modify(|state| {
                let pending = state
                    .install_pending
                    .as_mut()
                    .filter(|attempt| attempt.started_at == self.started_at)
                    .ok_or_else(|| Error::blocked("guest installation changed during execution"))?;
                pending.installer_exited = true;
                Ok(())
            })?;
        }
        Ok(output)
    }

    pub fn publish(self, run: &Run, receipt: InstallReceipt) -> Result<InstallReceipt> {
        if self
            .host_architecture
            .as_deref()
            .is_some_and(|arch| !self.format.agrees(arch, &receipt.architecture))
        {
            return Err(Error::blocked(
                "guest architecture differs from the staged artifact",
            ));
        }
        let artifact = checked_path(&self.source)?;
        let source = if self.format == Format::Bundle {
            "artifact.zip"
        } else {
            artifact
        };
        if self.guest_path.is_none() && run.requires_transfer_proof() {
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
            if let Some(remote) = &self.guest_path {
                write_json(
                    &safe_relative(run.results()?, "install/transfer-proof.json")?,
                    &json!({
                        "verified": "guest-sha256-readback", "sha256": self.digest, "guest_path": remote,
                    }),
                )?;
            }
            Ok(())
        })?;
        // The atomic state replacement is authoritative for reports.
        run.edit(|state| {
            state.install_pending = None;
            state.install_start_at = Some(self.started_at);
            state.installed_at = Some(now());
            state.installed_app = Some(receipt.token.clone());
            state.artifact = Some(artifact.to_owned());
            state.artifact_transferred_sha256 = self.guest_path.map(|_| self.digest.clone());
            state.artifact_sha256 = Some(self.digest);
            state.artifact_architecture = Some(receipt.architecture.clone());
            state.artifact_type = receipt.artifact_type.clone();
            state.x64_emulated_smoke = receipt.x64_emulated;
        })?;
        run.event(
            "Artifact installed",
            "Transferred and installed the supplied application artifact in the guest.",
            crate::Outcome::Pass,
        )?;
        Ok(receipt)
    }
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

#[cfg(all(test, target_os = "macos"))]
#[test]
fn packaging_preserves_the_original_app_contents_and_layout() -> Result<()> {
    let dir = tempfile::tempdir()?;
    let bundle = "Sample App.app/Contents/MacOS";
    let source = dir.path().join(bundle);
    fs::create_dir_all(&source)?;
    let binary = source.join("Sample");
    fs::write(&binary, b"before\0")?;
    fs::set_permissions(&binary, fs::Permissions::from_mode(0o755))?;
    std::os::unix::fs::symlink("Sample", source.join("Current"))?;

    let zip = dir.path().join("artifact.zip");
    package_app(&dir.path().join("Sample App.app"), &zip)?;
    fs::write(&binary, b"replaced during boot")?;
    let unpack = dir.path().join("unpacked");
    let status = std::process::Command::new("/usr/bin/ditto")
        .args(["-x", "-k"])
        .arg(&zip)
        .arg(&unpack)
        .status()?;
    assert!(status.success());
    let restored = unpack.join(bundle);
    assert_eq!(
        fs::read_link(restored.join("Current"))?,
        Path::new("Sample")
    );
    let file = restored.join("Sample");
    assert_eq!(fs::read(&file)?, b"before\0");
    assert_eq!(file.metadata()?.mode() & 0o777, 0o755);
    Ok(())
}

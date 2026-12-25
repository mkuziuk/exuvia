//! Stage one immutable input. The adapters validate the guest-specific reply,
//! and this module commits the same installation evidence on every platform.
use super::{Format, posix};
use crate::state::{PendingInstall, RunState};
use crate::{
    Error, Platform, Result, Run, Status, atomic_file, atomic_write, checked_path, now,
    safe_relative, sha256_file, windows, write_json,
};
use serde_json::json;
use std::{
    fs,
    io::Write,
    path::{Path, PathBuf},
};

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

// A disconnected SSH client cannot cancel a guest installer. Check the
// claimed state before staging and the current state after external work.
fn check_install(state: &RunState, before_boot: bool) -> Result<()> {
    if state
        .install_pending
        .as_ref()
        .is_some_and(|attempt| !attempt.installer_exited)
    {
        return Err(Error::blocked(
            "an earlier installer may still be running. Clean up and use a fresh guest",
        ));
    }
    if before_boot || state.linux_x64 == Some(true) {
        state.checked_target()?;
    }
    Ok(())
}

impl StagedArtifact {
    pub(super) fn new(run: &Run, state: &RunState, source: &Path, app_name: &str) -> Result<Self> {
        let before_boot = state.status == Status::Created;
        check_install(state, before_boot)?;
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

    fn pending<'a>(&self, state: &'a mut RunState, exited: bool) -> Result<&'a mut PendingInstall> {
        state
            .install_pending
            .as_mut()
            .filter(|attempt| {
                attempt.started_at == self.started_at && attempt.installer_exited == exited
            })
            .ok_or_else(|| Error::blocked("guest installation changed during execution"))
    }

    /// Once the installer can change the guest, a lost SSH reply cannot
    /// prove the previously launched build is still installed. Keep its
    /// checksum as history, but retire its launch and window before sending.
    pub fn invoke(
        &self,
        run: &Run,
        install: impl FnOnce() -> Result<std::process::Output>,
    ) -> Result<String> {
        run.modify(|state| {
            run.check_guest(state)?;
            check_install(state, self.before_boot)?;
            run.retire_launch(state, false);
            state.install_pending = Some(PendingInstall {
                started_at: self.started_at.clone(),
                installer_exited: false,
            });
            Ok(())
        })?;
        let output = install()?;
        // Once the remote command has returned, an invalid receipt still
        // prevents a pass but a verified reinstall is safe. OpenSSH reserves
        // exit 255 for transport failures, including a lost reply.
        if matches!(output.status.code(), Some(0..=254)) {
            run.modify(|state| {
                self.pending(state, false)?.installer_exited = true;
                Ok(())
            })?;
        }
        // Only stdout can supply tokens. Keep both streams in the transcript.
        let path = safe_relative(run.results()?, "install/install.txt")?;
        let mut bytes = output.stdout;
        let end = bytes.len();
        bytes.extend(output.stderr);
        atomic_write(&path, &bytes)?;
        if !output.status.success() {
            if run.platform == Platform::Windows {
                return Err(Error::new(
                    output.status.code().unwrap_or(2),
                    format!("Windows installer failed, see {}", path.display()),
                ));
            }
            return Err(Error::new(
                output.status.code().unwrap_or(1),
                format!("guest installer failed; see {}", path.display()),
            )
            .with_stdout(bytes));
        }
        bytes.truncate(end);
        String::from_utf8(bytes).map_err(|_| Error::blocked("installer returned invalid UTF-8"))
    }

    pub(super) fn install(mut self, run: &Run) -> Result<InstallReceipt> {
        let state = run.state()?;
        run.check_guest(&state)?;
        check_install(&state, self.before_boot)?;
        let receipt = match self.format {
            Format::Msi | Format::Exe => windows::install(run, &mut self),
            Format::Bundle | Format::Zip | Format::Dmg => posix::macos(run, &self),
            Format::Deb | Format::AppImage => posix::linux(run, &mut self),
        }?;
        if self
            .host_architecture
            .as_deref()
            .is_some_and(|arch| !self.format.agrees(arch, &receipt.architecture))
        {
            return Err(Error::blocked(
                "guest architecture differs from the staged artifact",
            ));
        }
        if self.guest_path.is_none() && run.requires_transfer_proof() {
            return Err(Error::blocked("missing artifact guest SHA-256 readback"));
        }
        // The atomic state replacement is authoritative for reports.
        run.modify(|state| {
            self.pending(state, true)?;
            let artifact = checked_path(&self.source)?;
            self.save_checksum(run, artifact)?;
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
            Ok(())
        })?;
        run.event(
            "Artifact installed",
            "Transferred and installed the supplied application artifact in the guest.",
            crate::Outcome::Pass,
        )?;
        Ok(receipt)
    }

    fn save_checksum(&self, run: &Run, artifact: &str) -> Result<()> {
        let source = if self.format == Format::Bundle {
            "artifact.zip"
        } else {
            artifact
        };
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
        })
    }
}

#[cfg(all(test, target_os = "macos"))]
#[test]
fn packaging_preserves_the_original_app_contents_and_layout() -> Result<()> {
    use std::os::unix::fs::{MetadataExt, PermissionsExt};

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

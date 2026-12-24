//! Host staging and evidence. Installation itself belongs to the guest helpers.

use std::{path::Path, process::Command};

use serde_json::json;

use crate::{
    Backend, Error, Outcome, Platform, Result, Run, atomic_write, checked_path, env_or, now,
    safe_name, safe_relative, sha256_file, transport, verify_transfer, workflow,
};

const STAGING: &str = "/tmp/maclab-artifacts";

pub fn install(run: &Run, artifact: &Path, app_name: &str) -> Result<String> {
    let (output, architecture) = match run.platform {
        Platform::Macos => macos(run, artifact, app_name)?,
        Platform::Linux => linux(run, artifact, app_name)?,
        Platform::Windows => return Err(Error::blocked("unsupported installer target")),
    };
    let mut metadata = json!({
        "artifact": checked_path(artifact)?,
        "artifact_architecture": architecture,
        "installed_at": now(),
    });
    if run.linux_x64 {
        metadata["x64_emulated_smoke"] = true.into();
    }
    run.update(metadata)?;
    run.event(
        "Artifact installed",
        "Transferred and installed the supplied application artifact in the guest.",
        Outcome::Pass,
    )?;
    Ok(output)
}

fn stage(run: &Run, artifact: &Path, remote: &str) -> Result<()> {
    let checksum = safe_relative(&run.result, "install/artifact.sha256")?;
    run.update(json!({"install_start_at":now()}))?;
    let hash = sha256_file(artifact)?;
    atomic_write(
        &checksum,
        format!("{hash}  {}\n", checked_path(artifact)?).as_bytes(),
    )?;
    transport::remote(run, &["/bin/mkdir", "-p", STAGING])
        .map_err(|_| Error::blocked("could not prepare the artifact staging directory"))?;
    transport::push(run, artifact, remote)?;
    if run.linux_x64 || run.backend == Backend::Kvm {
        let readback = transport::remote(run, &["/usr/bin/sha256sum", remote])
            .map_err(|_| Error::blocked("cannot verify artifact on guest"))?;
        let actual = readback
            .split_ascii_whitespace()
            .next()
            .filter(|_| !readback.contains(['\n', '\r']))
            .ok_or_else(|| Error::blocked("expected one artifact checksum from the guest"))?;
        verify_transfer(run, &hash, actual, remote)?;
    }
    Ok(())
}

fn execute(run: &Run, args: &[&str]) -> Result<String> {
    let log_file = safe_relative(&run.result, "install/install.txt")?;
    let output = transport::output(run, args, None)?;
    // Diagnostics are evidence, never a source of installation tokens.
    let mut log = output.stdout;
    let end = log.len();
    log.extend(output.stderr);
    atomic_write(&log_file, &log)?;
    if !output.status.success() {
        return Err(Error::new(
            output.status.code().unwrap_or(1),
            format!("guest installer failed; see {}", log_file.display()),
        )
        .with_stdout(log));
    }
    log.truncate(end);
    String::from_utf8(log).map_err(|_| Error::blocked("installer returned invalid UTF-8"))
}

fn macos(run: &Run, artifact: &Path, app_name: &str) -> Result<(String, String)> {
    // Keep host filenames out of remote SCP and installer paths.
    const ZIP: &str = "/tmp/maclab-artifacts/artifact.zip";
    const DMG: &str = "/tmp/maclab-artifacts/artifact.dmg";
    let extension = artifact.extension().unwrap_or_default();
    let (remote, guest_name) = if extension == "app" && artifact.is_dir() {
        let bundle = artifact
            .file_stem()
            .and_then(|s| s.to_str())
            .ok_or_else(|| Error::blocked("invalid macOS artifact filename"))?;
        let temp = tempfile::Builder::new().prefix("maclab-app.").tempdir()?;
        let packaged = temp.path().join("artifact.zip");
        let result = transport::exchange(
            Command::new("/usr/bin/ditto")
                .args(["-c", "-k", "--sequesterRsrc", "--keepParent"])
                .arg(artifact)
                .arg(&packaged),
            None,
            None,
        )?;
        if !result.status.success() {
            return Err(Error::blocked("failed to package app bundle for transfer"));
        }
        stage(run, &packaged, ZIP)?;
        (
            ZIP,
            if app_name.is_empty() {
                bundle
            } else {
                app_name
            },
        )
    } else {
        let remote = match extension.to_ascii_lowercase().to_str() {
            Some("zip") if artifact.is_file() => ZIP,
            Some("dmg") if artifact.is_file() => DMG,
            _ => {
                return Err(Error::blocked(
                    "expected a macOS application bundle, ZIP or DMG",
                ));
            }
        };
        stage(run, artifact, remote)?;
        (remote, app_name)
    };

    let helper = "/tmp/maclab-install-artifact.zsh";
    transport::push(
        run,
        &run.config.home.join("libexec/install-artifact.zsh"),
        helper,
    )?;
    let output = execute(run, &["/bin/zsh", helper, remote, guest_name])?;
    let token = workflow::installed_field(&output, "INSTALLED_APP=")?;
    if !token
        .strip_prefix("/Applications/")
        .and_then(|s| s.strip_suffix(".app"))
        .is_some_and(|s| !s.is_empty() && !s.contains('/'))
    {
        return Err(Error::blocked(
            "macOS installer did not identify one installed application",
        ));
    }
    let architecture = mach_architecture(&output);
    Ok((output, architecture.into()))
}

fn mach_architecture(output: &str) -> &'static str {
    let mut arm = false;
    let mut x64 = false;
    for (_, detail) in output
        .lines()
        .filter_map(|line| line.split_once(": Mach-O "))
    {
        arm |= detail.contains("arm64");
        x64 |= detail.contains("x86_64");
    }
    match (arm, x64) {
        (true, true) => "universal",
        (true, false) => "arm64",
        (false, true) => "x86_64",
        _ => "",
    }
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum LinuxPackage {
    Deb,
    AppImage,
}

impl LinuxPackage {
    pub fn from_path(artifact: &Path) -> Result<Self> {
        let extension = artifact
            .extension()
            .unwrap_or_default()
            .to_ascii_lowercase();
        match extension.to_str() {
            Some("deb") => Ok(Self::Deb),
            Some("appimage") => Ok(Self::AppImage),
            _ => Err(Error::blocked("unsupported Linux artifact type")),
        }
    }

    pub fn accepts(self, backend: Backend, translated: bool, architecture: &str) -> bool {
        matches!(
            (backend, translated, self, architecture),
            (Backend::Tart, true, Self::Deb, "amd64")
                | (Backend::Tart, true, Self::AppImage, "x86_64")
                | (Backend::Tart, false, Self::Deb, "arm64" | "all")
                | (Backend::Tart, false, Self::AppImage, "arm64" | "aarch64")
                | (Backend::Kvm, false, Self::Deb, "amd64" | "all")
                | (Backend::Kvm, false, Self::AppImage, "amd64" | "x86_64")
        )
    }

    fn accepts_token(self, token: &str) -> bool {
        match self {
            Self::Deb => token.strip_prefix("desktop:").is_some_and(|id| {
                !id.is_empty()
                    && !id.starts_with('.')
                    && id == id.trim()
                    && !id.contains(['/', '\\'])
            }),
            Self::AppImage => token
                .strip_prefix("exec:/opt/maclab/apps/")
                .and_then(|name| name.strip_suffix(".AppImage"))
                .is_some_and(|stem| safe_name(stem, 128)),
        }
    }
}

fn linux(run: &Run, artifact: &Path, app_name: &str) -> Result<(String, String)> {
    if !artifact.symlink_metadata()?.is_file() {
        return Err(Error::blocked(
            "Linux artifacts must be regular non-symlink files",
        ));
    }
    let package = LinuxPackage::from_path(artifact)?;
    let remote = match package {
        LinuxPackage::Deb => "/tmp/maclab-artifacts/artifact.deb",
        LinuxPackage::AppImage => "/tmp/maclab-artifacts/artifact.AppImage",
    };
    let installer = env_or(
        "MACLAB_LINUX_INSTALLER",
        "/usr/local/libexec/maclab/install-artifact.sh",
    );
    let mut args = vec![installer.as_str(), remote, app_name];
    if run.linux_x64 {
        workflow::check_start_artifact(run, artifact, app_name)?;
        args.push("--linux-x64");
    }

    stage(run, artifact, remote)?;
    let output = execute(run, &args)?;
    if !package.accepts_token(workflow::installed_field(&output, "INSTALLED_APP=")?) {
        return Err(Error::blocked(
            "Linux installer did not return a deterministic launch token",
        ));
    }
    let architecture = workflow::installed_field(&output, "ARCHITECTURE=")?.to_owned();
    if !package.accepts(run.backend, run.linux_x64, &architecture) {
        return Err(Error::blocked(
            "Linux installer returned an incompatible artifact architecture",
        ));
    }
    Ok((output, architecture))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn linux_package_selection_uses_the_final_extension() {
        use LinuxPackage::{AppImage, Deb};
        for (path, expected) in [
            ("A.DEB", Deb),
            ("B.AppImage", AppImage),
            ("c.appimage", AppImage),
        ] {
            assert_eq!(LinuxPackage::from_path(Path::new(path)).unwrap(), expected);
        }
        assert!(LinuxPackage::from_path(Path::new("other.deb.zip")).is_err());
    }

    #[test]
    fn translation_cannot_be_confused_with_native_guest_architectures() {
        use LinuxPackage::{AppImage, Deb};
        assert!(Deb.accepts(Backend::Tart, false, "all"));
        assert!(!Deb.accepts(Backend::Tart, true, "all"));
        assert!(Deb.accepts(Backend::Tart, true, "amd64"));
        assert!(!Deb.accepts(Backend::Kvm, true, "amd64"));
        assert!(!AppImage.accepts(Backend::Tart, false, "x86_64"));
        assert!(!AppImage.accepts(Backend::Tart, true, "amd64"));
        assert!(AppImage.accepts(Backend::Tart, true, "x86_64"));
        assert!(AppImage.accepts(Backend::Kvm, false, "amd64"));
    }

    #[test]
    fn linux_tokens_are_bound_to_the_installer_contract() {
        use LinuxPackage::{AppImage, Deb};
        assert!(Deb.accepts_token("desktop:Stock Tracker"));
        assert!(!Deb.accepts_token("desktop:../outside"));
        assert!(AppImage.accepts_token("exec:/opt/maclab/apps/App.AppImage"));
        assert!(!AppImage.accepts_token("exec:/opt/maclab/apps/../Other.AppImage"));
        assert!(!AppImage.accepts_token("desktop:fixture"));
    }

    #[test]
    fn only_mach_o_inspection_contributes_to_the_architecture() {
        let text = "BUNDLE_ID=com.x86_64.fake\n/bin/app: Mach-O 64-bit executable arm64";
        assert_eq!(mach_architecture(text), "arm64");
        assert_eq!(
            mach_architecture(&format!("{text}\n/bin/app: Mach-O x86_64")),
            "universal"
        );
    }
}

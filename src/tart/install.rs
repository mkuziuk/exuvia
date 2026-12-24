//! Host staging and evidence. Installation itself belongs to the guest helpers.

use std::path::Path;

use serde_json::json;

use crate::{
    Backend, Error, Outcome, Platform, Result, Run, StagedArtifact, atomic_write, env_or, now,
    safe_name, safe_relative, transport, workflow,
};

const STAGING: &str = "/tmp/maclab-artifacts";

pub fn install(run: &Run, artifact: StagedArtifact, app_name: &str) -> Result<String> {
    match run.platform {
        Platform::Macos => macos(run, artifact, app_name),
        Platform::Linux => linux(run, artifact, app_name),
        Platform::Windows => Err(Error::blocked("unsupported installer target")),
    }
}

fn record_install(
    run: &Run,
    staged: StagedArtifact,
    token: &str,
    architecture: &str,
) -> Result<()> {
    let mut metadata = json!({
        "artifact_architecture": architecture,
        "installed_app": token,
        "installed_at": now(),
    });
    if run.linux_x64 {
        metadata["x64_emulated_smoke"] = true.into();
    }
    staged.publish(run, metadata)?;
    run.event(
        "Artifact installed",
        "Transferred and installed the supplied application artifact in the guest.",
        Outcome::Pass,
    )
}

fn stage(run: &Run, staged: &mut StagedArtifact, remote: &str) -> Result<()> {
    transport::remote(run, &["/bin/mkdir", "-p", STAGING])
        .map_err(|_| Error::blocked("could not prepare the artifact staging directory"))?;
    transport::push(run, &staged.payload, remote)?;
    if run.linux_x64 || run.backend == Backend::Kvm {
        let readback = transport::remote(run, &["/usr/bin/sha256sum", remote])
            .map_err(|_| Error::blocked("cannot verify artifact on guest"))?;
        let actual = readback
            .split_ascii_whitespace()
            .next()
            .filter(|_| !readback.contains(['\n', '\r']))
            .ok_or_else(|| Error::blocked("expected one artifact checksum from the guest"))?;
        staged.verify(actual, remote)?;
    }
    Ok(())
}

fn execute(run: &Run, staged: &StagedArtifact, args: &[&str]) -> Result<String> {
    let output = staged.invoke(run, args)?;
    let log_file = safe_relative(run.results()?, "install/install.txt")?;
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

fn macos(run: &Run, mut staged: StagedArtifact, app_name: &str) -> Result<String> {
    let remote = match staged
        .payload
        .extension()
        .unwrap_or_default()
        .to_ascii_lowercase()
        .to_str()
    {
        Some("zip") => "/tmp/maclab-artifacts/artifact.zip",
        Some("dmg") => "/tmp/maclab-artifacts/artifact.dmg",
        _ => {
            return Err(Error::blocked(
                "expected a macOS application bundle, ZIP or DMG",
            ));
        }
    };
    stage(run, &mut staged, remote)?;
    let guest_name = if app_name.is_empty() && staged.source.extension().is_some_and(|s| s == "app")
    {
        staged
            .source
            .file_stem()
            .and_then(|s| s.to_str())
            .ok_or_else(|| Error::blocked("invalid macOS artifact filename"))?
    } else {
        app_name
    };
    let helper = "/tmp/maclab-install-artifact.zsh";
    transport::push(
        run,
        &run.config.home.join("libexec/install-artifact.zsh"),
        helper,
    )?;
    let output = execute(run, &staged, &["/bin/zsh", helper, remote, guest_name])?;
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
    record_install(run, staged, token, mach_architecture(&output))?;
    Ok(output)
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

fn linux(run: &Run, mut staged: StagedArtifact, app_name: &str) -> Result<String> {
    let package = LinuxPackage::from_path(&staged.payload)?;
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
        workflow::check_start_artifact(run, &staged.payload, app_name)?;
        args.push("--linux-x64");
    }

    stage(run, &mut staged, remote)?;
    let output = execute(run, &staged, &args)?;
    let token = workflow::installed_field(&output, "INSTALLED_APP=")?;
    if !package.accepts_token(token) {
        return Err(Error::blocked(
            "Linux installer did not return a deterministic launch token",
        ));
    }
    let architecture = workflow::installed_field(&output, "ARCHITECTURE=")?;
    if !package.accepts(run.backend, run.linux_x64, architecture) {
        return Err(Error::blocked(
            "Linux installer returned an incompatible artifact architecture",
        ));
    }
    record_install(run, staged, token, architecture)?;
    Ok(output)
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

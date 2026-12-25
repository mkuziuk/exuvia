//! Host staging and evidence. Installation itself belongs to the guest helpers.

use super::Format;

use crate::{
    Backend, Error, InstallReceipt, Result, Run, StagedArtifact, atomic_write, env_or, safe_name,
    safe_relative, transport, workflow,
};

const STAGING: &str = "/tmp/maclab-artifacts";

fn destination(run: &Run, staged: &StagedArtifact) -> Result<(String, String)> {
    // An earlier SCP may outlive the controller. Never let it write to
    // the file another attempt is about to verify or install. Keep the
    // basename stable because the AppImage installer derives its token from it.
    let directory = format!("{STAGING}/{}", uuid::Uuid::new_v4().simple());
    let remote = format!("{directory}/artifact.{}", staged.format.extension());
    transport::remote(run, &["/bin/mkdir", "-p", &directory])
        .map_err(|_| Error::blocked("could not prepare the artifact staging directory"))?;
    Ok((directory, remote))
}

fn execute(run: &Run, staged: &StagedArtifact, args: &[&str]) -> Result<String> {
    let output = staged.invoke(run, || transport::output(run, args, None))?;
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

pub(super) fn macos(run: &Run, staged: StagedArtifact) -> Result<InstallReceipt> {
    let (directory, remote) = destination(run, &staged)?;
    let app_name = staged.app_name.as_str();
    let guest_name = if app_name.is_empty() && staged.format == Format::Bundle {
        staged
            .source
            .file_stem()
            .and_then(|s| s.to_str())
            .ok_or_else(|| Error::blocked("invalid macOS artifact filename"))?
    } else {
        app_name
    };
    let installer = run.config.home.join("libexec/install-artifact.zsh");
    transport::push_files(run, &[staged.payload.clone(), installer], &directory)?;
    let helper = format!("{directory}/install-artifact.zsh");
    let output = execute(run, &staged, &["/bin/zsh", &helper, &remote, guest_name])?;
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
    staged.publish(
        run,
        InstallReceipt {
            token: token.to_owned(),
            architecture: mach_architecture(&output).to_owned(),
            artifact_type: None,
            x64_emulated: None,
            output,
        },
    )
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

impl Format {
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
            _ => false,
        }
    }
}

pub(super) fn linux(run: &Run, mut staged: StagedArtifact) -> Result<InstallReceipt> {
    let installer = env_or(
        "MACLAB_LINUX_INSTALLER",
        "/usr/local/libexec/maclab/install-artifact.sh",
    );
    let (_, remote) = destination(run, &staged)?;
    transport::push(run, &staged.payload, &remote)?;
    if run.linux_x64 || run.backend == Backend::Kvm {
        let readback = transport::remote(run, &["/usr/bin/sha256sum", &remote])
            .map_err(|_| Error::blocked("cannot verify artifact on guest"))?;
        let actual = readback
            .split_ascii_whitespace()
            .next()
            .filter(|_| !readback.contains(['\n', '\r']))
            .ok_or_else(|| Error::blocked("expected one artifact checksum from the guest"))?;
        staged.verify(actual, &remote)?;
    }
    let mut args = vec![installer.as_str(), &remote, &staged.app_name];
    if run.linux_x64 {
        args.push("--linux-x64");
    }

    let output = execute(run, &staged, &args)?;
    let token = workflow::installed_field(&output, "INSTALLED_APP=")?;
    if !staged.format.accepts_token(token) {
        return Err(Error::blocked(
            "Linux installer did not return a deterministic launch token",
        ));
    }
    let architecture = workflow::installed_field(&output, "ARCHITECTURE=")?;
    if !staged
        .format
        .accepts_linux(run.backend, run.linux_x64, architecture)
    {
        return Err(Error::blocked(
            "Linux installer returned an incompatible artifact architecture",
        ));
    }
    staged.publish(
        run,
        InstallReceipt {
            token: token.to_owned(),
            architecture: architecture.to_owned(),
            artifact_type: None,
            x64_emulated: run.linux_x64.then_some(true),
            output,
        },
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::Platform;
    use std::path::Path;

    #[test]
    fn linux_package_selection_uses_the_final_extension() {
        use Format::{AppImage, Deb};
        for (path, expected) in [
            ("A.DEB", Deb),
            ("B.AppImage", AppImage),
            ("c.appimage", AppImage),
        ] {
            assert_eq!(
                Format::from_path(Platform::Linux, Path::new(path)).unwrap(),
                expected
            );
        }
        assert!(Format::from_path(Platform::Linux, Path::new("other.deb.zip")).is_err());
    }

    #[test]
    fn translation_cannot_be_confused_with_native_guest_architectures() {
        use Format::{AppImage, Deb};
        assert!(Deb.accepts_linux(Backend::Tart, false, "all"));
        assert!(!Deb.accepts_linux(Backend::Tart, true, "all"));
        assert!(Deb.accepts_linux(Backend::Tart, true, "amd64"));
        assert!(!Deb.accepts_linux(Backend::Kvm, true, "amd64"));
        assert!(!AppImage.accepts_linux(Backend::Tart, false, "x86_64"));
        assert!(!AppImage.accepts_linux(Backend::Tart, true, "amd64"));
        assert!(AppImage.accepts_linux(Backend::Tart, true, "x86_64"));
        assert!(AppImage.accepts_linux(Backend::Kvm, false, "amd64"));
    }

    #[test]
    fn linux_tokens_are_bound_to_the_installer_contract() {
        use Format::{AppImage, Deb};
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

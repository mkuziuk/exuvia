use super::{GUEST_ROOT, INSTALLER, absolute_path, helper, helpers::powershell};
use crate::{
    Backend, Error, Outcome, Result, Run, atomic_write, checked_path, now, safe_name,
    safe_relative, sha256_file, transport, verify_transfer, workflow::installed_field,
};
use serde_json::json;
use std::path::Path;

const PREPARE: &str = r#"
    [void](New-Item -ItemType Directory -Path $args[0] -Force -ErrorAction Stop)
    if (-not (Test-Path -LiteralPath $args[0] -PathType Container)) { exit 1 }
"#;
const HASH: &str = "(Get-FileHash -LiteralPath $args[0] -Algorithm SHA256 -ErrorAction Stop).Hash";

struct Installed<'a> {
    path: &'a str,
    kind: &'a str,
    arch: &'a str,
}

fn parse_install<'a>(output: &'a str, extension: &str) -> Result<Installed<'a>> {
    let path = installed_field(output, "INSTALLED_APP=")?;
    let kind = installed_field(output, "ARTIFACT_TYPE=")?;
    let arch = installed_field(output, "ARTIFACT_ARCHITECTURE=")?;
    if !matches!((extension, kind), ("exe", "portable-exe") | ("msi", "msi"))
        || !matches!(arch, "arm64" | "x64")
        || !path.to_ascii_lowercase().ends_with(".exe")
        || !absolute_path(path)
    {
        return Err(Error::blocked(
            "Windows installer did not return one deterministic executable and architecture",
        ));
    }
    Ok(Installed { path, kind, arch })
}

/// Shared by the pre-boot check for start and the standalone install command.
pub fn artifact_type(artifact: &Path, app_name: &str) -> Result<&'static str> {
    let extension = artifact
        .extension()
        .and_then(|s| s.to_str())
        .unwrap_or_default()
        .to_ascii_lowercase();
    match extension.as_str() {
        "exe" if safe_name(app_name, 64) => Ok("exe"),
        "exe" => Err(Error::blocked(
            "portable Windows EXE requires an explicit safe --app-name",
        )),
        "msi" if app_name.is_empty() || safe_name(app_name, 64) => Ok("msi"),
        "msi" => Err(Error::blocked("unsafe Windows --app-name")),
        _ => Err(Error::blocked("unsupported Windows artifact type")),
    }
}

pub fn install(run: &Run, artifact: &Path, app_name: &str) -> Result<String> {
    let extension = artifact_type(artifact, app_name)?;
    let sensitive = run.secret_bearing()?;
    let installer = helper(run, INSTALLER)?;
    let root = format!(r"{GUEST_ROOT}\runs\{}", run.id);
    let staging = format!(r"{root}\staging");
    let remote = format!(r"{staging}\artifact.{extension}");
    run.update(json!({"install_start_at":now()}))?;
    let digest = sha256_file(artifact)?;
    atomic_write(
        &safe_relative(&run.result, "install/artifact.sha256")?,
        format!("{digest}  {}\n", checked_path(artifact)?).as_bytes(),
    )?;
    powershell(run, PREPARE, &[&staging])
        .map_err(|_| Error::blocked("could not prepare Windows artifact staging"))?;
    transport::push(run, artifact, &remote)
        .map_err(|_| Error::blocked("could not transfer Windows artifact"))?;
    if run.backend == Backend::Kvm {
        let actual = powershell(run, HASH, &[&remote])
            .map_err(|_| Error::blocked("could not read back the Windows artifact SHA-256"))?;
        verify_transfer(run, &digest, &actual.trim().to_ascii_lowercase(), &remote)?;
    }

    let mut args = vec![
        "powershell.exe",
        "-NoLogo",
        "-NoProfile",
        "-NonInteractive",
        "-ExecutionPolicy",
        "Bypass",
        "-File",
        &installer,
        "-RunId",
        &run.id,
        "-Artifact",
        &remote,
    ];
    if !app_name.is_empty() {
        args.extend(["-AppName", app_name]);
    }
    let output = transport::output(run, &args, None);

    // Keep the run-scoped MSI log even when resolution or the installer
    // fails. Credentials disable this evidence, including on later installs.
    if extension == "msi" && !sensitive {
        let _ = transport::pull(
            run,
            &format!(r"{root}\install\msiexec.log"),
            &run.result.join("install/msiexec.log"),
        );
    }
    let output = output?;
    let transcript = safe_relative(&run.result, "install/install.txt")?;
    atomic_write(
        &transcript,
        &[output.stdout.as_slice(), output.stderr.as_slice()].concat(),
    )?;
    if !output.status.success() {
        return Err(Error::new(
            output.status.code().unwrap_or(2),
            format!("Windows installer failed, see {}", transcript.display()),
        ));
    }
    let text = std::str::from_utf8(&output.stdout)
        .map_err(|_| Error::blocked("Windows installer output was not UTF-8"))?;
    let Installed { path, kind, arch } = parse_install(text, extension)?;
    if run.backend == Backend::Kvm && arch != "x64" {
        return Err(Error::blocked(
            "Windows KVM guest requires an x64 executable",
        ));
    }
    let emulated = arch == "x64" && run.backend == Backend::Fusion;
    run.update(json!({
        "artifact":artifact, "installed_app":path, "artifact_type":kind, "artifact_architecture":arch,
        "x64_emulated_smoke":emulated, "installed_at":now(),
    }))?;
    run.event("Artifact installed",
        "Installed the supplied Windows artifact with a deterministic launch path and validated ARM64/x64 architecture.",
        Outcome::Pass)?;
    Ok(format!(
        "INSTALLED_APP={path}\nARTIFACT_TYPE={kind}\nARTIFACT_ARCHITECTURE={arch}\nX64_EMULATED_SMOKE={emulated}\n"
    ))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn installer_tokens_must_describe_the_supplied_format_and_one_executable() {
        let path = r"C:\Program Files (Arm)\Demo.exe";
        let output =
            format!("INSTALLED_APP={path}\r\nARTIFACT_TYPE=msi\r\nARTIFACT_ARCHITECTURE=x64\r\n");
        assert_eq!(parse_install(&output, "msi").unwrap().path, path);
        assert!(parse_install(&output, "exe").is_err());
        for invalid in [
            output.replace("x64", "x86"),
            output.replace(path, "Demo.exe"),
            output.replace(path, r"C:\Temp\..\Demo.exe"),
            output.replace(path, r"C:\Temp\file:Demo.exe"),
            output.replace(path, r"C:\Temp\Demo.cmd"),
            format!("{output}ARTIFACT_ARCHITECTURE=arm64\r\n"),
        ] {
            assert!(parse_install(&invalid, "msi").is_err());
        }
    }
}

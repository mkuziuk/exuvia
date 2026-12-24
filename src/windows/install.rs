use super::{GUEST_ROOT, INSTALLER, absolute_path, helper, helpers::powershell};
use crate::{
    Backend, Error, Outcome, Result, Run, atomic_write, checked_path, now, safe_name,
    safe_relative, sha256_file, transport, verify_transfer, workflow::installed_field,
};
use serde_json::json;
use std::fs::File;
use std::io::{Read, Seek, SeekFrom};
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

fn check_pe(mut file: impl Read + Seek, x64_only: bool) -> Result<&'static str> {
    let mut dos = [0; 64];
    file.read_exact(&mut dos)
        .map_err(|_| Error::blocked("incomplete portable EXE header"))?;
    let offset = u32::from_le_bytes(dos[60..].try_into().unwrap());
    if &dos[..2] != b"MZ" || offset < 64 {
        return Err(Error::blocked("invalid portable EXE header"));
    }
    file.seek(SeekFrom::Start(offset.into()))?;
    // Signature, COFF header and the PE32+ optional-header magic.
    let mut pe = [0; 26];
    file.read_exact(&mut pe)
        .map_err(|_| Error::blocked("incomplete PE header"))?;
    let machine = u16::from_le_bytes([pe[4], pe[5]]);
    let characteristics = u16::from_le_bytes([pe[22], pe[23]]);
    // A renamed DLL can also be PE32+ for the right CPU. Require the COFF
    // executable-image bit and reject the DLL bit.
    const EXECUTABLE: u16 = 0x0002;
    const DLL: u16 = 0x2000;
    if &pe[..4] != b"PE\0\0"
        || characteristics & (EXECUTABLE | DLL) != EXECUTABLE
        || pe[24..] != [0x0b, 0x02]
        || !(machine == 0x8664 || (machine == 0xaa64 && !x64_only))
    {
        return Err(Error::blocked(
            "expected a compatible portable ARM64 or x64 PE",
        ));
    }
    Ok(if machine == 0x8664 { "x64" } else { "arm64" })
}

pub enum Artifact {
    Msi,
    Portable(&'static str),
}

/// Shared by the pre-boot check for start and the standalone install command.
pub fn check_artifact(artifact: &Path, app_name: &str, backend: Backend) -> Result<Artifact> {
    let extension = artifact
        .extension()
        .and_then(|s| s.to_str())
        .unwrap_or_default()
        .to_ascii_lowercase();
    match extension.as_str() {
        "exe" if safe_name(app_name, 64) => {
            check_pe(File::open(artifact)?, backend == Backend::Kvm).map(Artifact::Portable)
        }
        "exe" => Err(Error::blocked(
            "portable Windows EXE requires an explicit safe --app-name",
        )),
        "msi" if app_name.is_empty() || safe_name(app_name, 64) => Ok(Artifact::Msi),
        "msi" => Err(Error::blocked("unsafe Windows --app-name")),
        _ => Err(Error::blocked("unsupported Windows artifact type")),
    }
}

pub fn install(run: &Run, artifact: &Path, app_name: &str) -> Result<String> {
    let package = check_artifact(artifact, app_name, run.backend)?;
    let extension = match package {
        Artifact::Msi => "msi",
        Artifact::Portable(_) => "exe",
    };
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
    if matches!(package, Artifact::Portable(machine) if machine != arch) {
        return Err(Error::blocked(
            "guest EXE architecture differs from the host PE header",
        ));
    }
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
    use std::io::Cursor;

    #[test]
    fn portable_exe_checks_the_machine_and_optional_header() {
        let mut exe = [0; 90];
        exe[..2].copy_from_slice(b"MZ");
        exe[60] = 64;
        exe[64..70].copy_from_slice(b"PE\0\0\x64\xaa");
        exe[86] = 2;
        exe[88..].copy_from_slice(&[0x0b, 0x02]);
        check_pe(Cursor::new(exe), false).unwrap();
        assert!(check_pe(Cursor::new(exe), true).is_err());
        exe[69] = 0x86;
        check_pe(Cursor::new(exe), true).unwrap();
        exe[87] = 0x20;
        assert!(check_pe(Cursor::new(exe), false).is_err());
        exe[87] = 0;
        exe[89] = 1;
        assert!(check_pe(Cursor::new(exe), false).is_err());
    }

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

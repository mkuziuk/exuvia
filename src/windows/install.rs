use super::{GUEST_ROOT, INSTALLER, absolute_path, helper, helpers::powershell};
use crate::{
    Backend, Error, InstallReceipt, Result, Run, StagedArtifact, atomic_write, safe_name,
    safe_relative, transport, workflow::installed_field,
};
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
    emulated: bool,
}

/// Installation and subsequent reports require the same package and CPU.
pub fn emulation(backend: Backend, extension: &str, kind: &str, arch: &str) -> Option<bool> {
    if !matches!((extension, kind), ("exe", "portable-exe") | ("msi", "msi")) {
        return None;
    }
    match (backend, arch) {
        (Backend::Fusion, "x64") => Some(true),
        (Backend::Fusion, "arm64") | (Backend::Kvm, "x64") => Some(false),
        _ => None,
    }
}

fn parse_install<'a>(output: &'a str, extension: &str, backend: Backend) -> Result<Installed<'a>> {
    let path = installed_field(output, "INSTALLED_APP=")?;
    let kind = installed_field(output, "ARTIFACT_TYPE=")?;
    let arch = installed_field(output, "ARTIFACT_ARCHITECTURE=")?;
    let emulated = emulation(backend, extension, kind, arch).ok_or_else(|| {
        Error::blocked("Windows installer returned an incompatible package or architecture")
    })?;
    if !path.to_ascii_lowercase().ends_with(".exe") || !absolute_path(path) {
        return Err(Error::blocked(
            "Windows installer did not return one deterministic executable and architecture",
        ));
    }
    Ok(Installed {
        path,
        kind,
        arch,
        emulated,
    })
}

/// Check the image structure without loading executable code or reading a
/// potentially large overlay. Offsets and sizes on disk are at most 32 bits.
/// Widen before arithmetic so an invalid section cannot wrap into the file.
fn check_pe(mut file: impl Read + Seek, x64_only: bool) -> Result<&'static str> {
    fn word(bytes: &[u8], at: usize) -> u16 {
        u16::from_le_bytes([bytes[at], bytes[at + 1]])
    }
    fn dword(bytes: &[u8], at: usize) -> u64 {
        u32::from_le_bytes([bytes[at], bytes[at + 1], bytes[at + 2], bytes[at + 3]]).into()
    }
    let invalid =
        || Error::blocked("expected a complete, compatible ARM64 or x64 PE32+ application");
    let length = file.seek(SeekFrom::End(0))?;
    file.rewind()?;
    let mut dos = [0; 64];
    file.read_exact(&mut dos).map_err(|_| invalid())?;
    let offset = dword(&dos, 60);
    if &dos[..2] != b"MZ" || offset < 64 || offset + 24 > length {
        return Err(invalid());
    }

    // The PE signature is followed by the COFF header. Executable DLLs
    // also set IMAGE_FILE_EXECUTABLE_IMAGE, so check both flags.
    file.seek(SeekFrom::Start(offset))?;
    let mut pe = [0; 24];
    file.read_exact(&mut pe)?;
    let architecture = match word(&pe, 4) {
        0x8664 => "x64",
        0xaa64 if !x64_only => "arm64",
        _ => return Err(invalid()),
    };
    let sections = word(&pe, 6);
    let optional_size = u64::from(word(&pe, 20));
    const EXECUTABLE: u16 = 0x0002;
    const MACHINE_32BIT: u16 = 0x0100;
    const DLL: u16 = 0x2000;
    if &pe[..4] != b"PE\0\0"
        || word(&pe, 22) & (EXECUTABLE | MACHINE_32BIT | DLL) != EXECUTABLE
        || !(1..=96).contains(&sections)
        || optional_size < 112
    {
        return Err(invalid());
    }

    // PE32+ has a 112-byte fixed optional header, followed by a variable
    // number of 8-byte data directories. The COFF declaration locates the
    // section table, even when the optional header has additional padding.
    let table = offset + 24 + optional_size;
    let mut optional = [0; 112];
    file.read_exact(&mut optional).map_err(|_| invalid())?;
    let entry = dword(&optional, 16);
    let section_alignment = dword(&optional, 32);
    let file_alignment = dword(&optional, 36);
    let image_size = dword(&optional, 56);
    let header_size = dword(&optional, 60);
    if word(&optional, 0) != 0x20b
        || !matches!(word(&optional, 68), 2 | 3) // Windows GUI or console
        || 112 + dword(&optional, 108) * 8 > optional_size
        || table + u64::from(sections) * 40 > header_size
        || header_size > length
        || !file_alignment.is_power_of_two()
        || !section_alignment.is_power_of_two()
        || !(512..=65_536).contains(&file_alignment)
        || section_alignment < file_alignment
        || (section_alignment < 4096 && section_alignment != file_alignment)
        || !header_size.is_multiple_of(file_alignment)
        || !image_size.is_multiple_of(section_alignment)
    {
        return Err(invalid());
    }

    file.seek(SeekFrom::Start(table))?;
    let mut entry_backed = false;
    for _ in 0..sections {
        let mut section = [0; 40];
        file.read_exact(&mut section)?;
        let virtual_size = dword(&section, 8);
        let address = dword(&section, 12);
        let raw_size = dword(&section, 16);
        let raw_start = dword(&section, 20);
        if address < header_size
            || !address.is_multiple_of(section_alignment)
            || address + virtual_size.max(raw_size) > image_size
        {
            return Err(invalid());
        }
        // Uninitialized data may be zero-filled with no bytes in the file.
        if raw_size == 0 {
            continue;
        }
        if raw_start < header_size
            || raw_start + raw_size > length
            || !raw_start.is_multiple_of(file_alignment)
            || !raw_size.is_multiple_of(file_alignment)
        {
            return Err(invalid());
        }
        const MEM_EXECUTE: u64 = 0x2000_0000;
        entry_backed |= dword(&section, 36) & MEM_EXECUTE != 0
            && (address..address + raw_size.min(virtual_size)).contains(&entry);
    }
    entry_backed.then_some(architecture).ok_or_else(invalid)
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

pub fn install(run: &Run, mut staged: StagedArtifact, app_name: &str) -> Result<InstallReceipt> {
    let package = check_artifact(&staged.payload, app_name, run.backend)?;
    let extension = match package {
        Artifact::Msi => "msi",
        Artifact::Portable(_) => "exe",
    };
    let sensitive = run.secret_bearing()?;
    let installer = helper(run, INSTALLER)?;
    let root = format!(r"{GUEST_ROOT}\runs\{}", run.id);
    // A disconnected upload must never overwrite a later attempt.
    let staging = format!(r"{root}\staging\{}", uuid::Uuid::new_v4().simple());
    let remote = format!(r"{staging}\artifact.{extension}");
    powershell(run, PREPARE, &[&staging])
        .map_err(|_| Error::blocked("could not prepare Windows artifact staging"))?;
    transport::push(run, &staged.payload, &remote)
        .map_err(|_| Error::blocked("could not transfer Windows artifact"))?;
    if run.backend == Backend::Kvm {
        let actual = powershell(run, HASH, &[&remote])
            .map_err(|_| Error::blocked("could not read back the Windows artifact SHA-256"))?;
        staged.verify(&actual.trim().to_ascii_lowercase(), &remote)?;
    }

    let mut args = vec![&installer, "-RunId", &run.id, "-Artifact", &remote];
    if !app_name.is_empty() {
        args.extend(["-AppName", app_name]);
    }
    let timeout = run.config.ssh_timeout()?;
    let output = staged.invoke(run, || transport::windows_helper(run, &args, timeout, None));

    // Keep the run-scoped MSI log even when resolution or the installer
    // fails. Credentials disable this evidence, including on later installs.
    if extension == "msi" && !sensitive {
        let _ = crate::collect::msi_log(run, &format!(r"{root}\install\msiexec.log"));
    }
    let output = output?;
    let transcript = safe_relative(run.results()?, "install/install.txt")?;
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
    let Installed {
        path,
        kind,
        arch,
        emulated,
    } = parse_install(text, extension, run.backend)?;
    if let Artifact::Portable(machine) = package {
        if machine != arch {
            return Err(Error::blocked(
                "guest EXE architecture differs from the host PE header",
            ));
        }
        // The helper strips one optional .exe suffix, then appends .exe
        // under this run's apps directory. No other path can be its output.
        let name = if app_name.to_ascii_lowercase().ends_with(".exe") {
            &app_name[..app_name.len() - 4]
        } else {
            app_name
        };
        if !path.eq_ignore_ascii_case(&format!(r"{root}\apps\{name}.exe")) {
            return Err(Error::blocked(
                "unexpected portable Windows application path",
            ));
        }
    }
    staged.publish(run, InstallReceipt {
        token: path.to_owned(),
        architecture: arch.to_owned(),
        artifact_type: Some(kind.to_owned()),
        x64_emulated: Some(emulated),
        output: format!(
            "INSTALLED_APP={path}\nARTIFACT_TYPE={kind}\nARTIFACT_ARCHITECTURE={arch}\nX64_EMULATED_SMOKE={emulated}\n"
        ),
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Cursor;

    // DOS, one COFF section, PE32+ optional header, one section header
    // and a 512-byte zero-filled section. No executable payload is needed.
    fn example_pe() -> [u8; 1024] {
        let mut exe = [0; 1024];
        exe[..2].copy_from_slice(b"MZ");
        exe[60] = 64;
        exe[64..70].copy_from_slice(b"PE\0\0\x64\xaa");
        exe[70] = 1;
        exe[84] = 240;
        exe[86] = 0x22;
        exe[88..90].copy_from_slice(&0x20bu16.to_le_bytes());
        let optional = 88;
        let section = optional + 240;
        exe[section..section + 5].copy_from_slice(b".text");
        for (at, field) in [
            (optional + 4, 512u32),
            (optional + 16, 4096),
            (optional + 20, 4096),
            (optional + 24, 0x400000),
            (optional + 32, 4096),
            (optional + 36, 512),
            (optional + 40, 6),
            (optional + 48, 6),
            (optional + 56, 8192),
            (optional + 60, 512),
            (optional + 68, 2),
            (optional + 72, 1 << 20),
            (optional + 80, 4096),
            (optional + 88, 1 << 20),
            (optional + 96, 4096),
            (optional + 108, 16),
            (section + 8, 256),
            (section + 12, 4096),
            (section + 16, 512),
            (section + 20, 512),
            (section + 36, 0x60000020),
        ] {
            exe[at..at + 4].copy_from_slice(&field.to_le_bytes());
        }
        exe
    }

    #[test]
    fn portable_exe_requires_a_compatible_application_image() {
        let mut exe = example_pe();
        assert_eq!(check_pe(Cursor::new(exe), false).unwrap(), "arm64");
        assert!(check_pe(Cursor::new(exe), true).is_err());
        exe[69] = 0x86;
        assert_eq!(check_pe(Cursor::new(exe), true).unwrap(), "x64");
        for (at, value) in [
            (69, 0x01), // unsupported machine
            (70, 0),
            (70, 97), // invalid section count
            (84, 0),
            (84, 111),        // missing or short optional header
            (86, 0),          // not executable
            (87, 0x01),       // 32-bit machine flag contradicts PE32+
            (87, 0x20),       // DLL
            (89, 1),          // PE32
            (88 + 68, 1),     // native subsystem
            (88 + 108, 17),   // directory table exceeds optional header
            (328 + 39, 0x40), // entry point section is not executable
        ] {
            let mut bad = exe;
            bad[at] = value;
            assert!(check_pe(Cursor::new(bad), false).is_err(), "offset {at}");
        }
    }

    #[test]
    fn portable_exe_bounds_cover_the_section_table_and_file_backed_entry_point() {
        let exe = example_pe();
        for end in [0, 64, 90, 328, 367, 512, 1023] {
            assert!(
                check_pe(Cursor::new(&exe[..end]), false).is_err(),
                "length {end}"
            );
        }
        for (at, field) in [
            (60, u32::MAX),  // DOS offset cannot wrap
            (88 + 16, 4500), // entry point in padding
            (88 + 32, 0),
            (88 + 32, 2048), // sub-page section alignment differs from file
            (88 + 36, 0),
            (88 + 36, 1),            // invalid alignments
            (88 + 56, 4096),         // image shorter than mapped section
            (88 + 60, 256),          // headers end before the section table
            (328 + 12, 0xffff_f000), // virtual address outside image
            (328 + 16, 0),
            (328 + 16, 1024), // no file bytes or truncated section
            (328 + 20, 0),
            (328 + 20, 0xffff_fe00), // raw data outside file
        ] {
            let mut bad = exe;
            bad[at..at + 4].copy_from_slice(&field.to_le_bytes());
            assert!(check_pe(Cursor::new(bad), false).is_err(), "offset {at}");
        }
    }

    #[test]
    fn portable_exe_checks_sections_after_the_entry_point_but_allows_zero_fill() {
        let mut exe = example_pe();
        exe[70] = 2;
        exe[88 + 56..88 + 60].copy_from_slice(&12_288u32.to_le_bytes());
        let second = 328 + 40;
        exe[second..second + 4].copy_from_slice(b".bss");
        exe[second + 8..second + 12].copy_from_slice(&256u32.to_le_bytes());
        exe[second + 12..second + 16].copy_from_slice(&8192u32.to_le_bytes());
        exe[second + 36..second + 40].copy_from_slice(&0xc0000080u32.to_le_bytes());
        assert_eq!(check_pe(Cursor::new(exe), false).unwrap(), "arm64");
        exe[second + 16..second + 20].copy_from_slice(&512u32.to_le_bytes());
        exe[second + 20..second + 24].copy_from_slice(&1024u32.to_le_bytes());
        assert!(check_pe(Cursor::new(exe), false).is_err());
    }

    #[test]
    fn installer_tokens_must_describe_the_supplied_format_and_one_executable() {
        let path = r"C:\Program Files (Arm)\Demo.exe";
        let output =
            format!("INSTALLED_APP={path}\r\nARTIFACT_TYPE=msi\r\nARTIFACT_ARCHITECTURE=x64\r\n");
        assert_eq!(
            parse_install(&output, "msi", Backend::Fusion).unwrap().path,
            path
        );
        assert!(parse_install(&output, "exe", Backend::Fusion).is_err());
        for invalid in [
            output.replace("x64", "x86"),
            output.replace(path, "Demo.exe"),
            output.replace(path, r"C:\Temp\..\Demo.exe"),
            output.replace(path, r"C:\Temp\file:Demo.exe"),
            output.replace(path, r"C:\Temp\Demo.cmd"),
            format!("{output}ARTIFACT_ARCHITECTURE=arm64\r\n"),
        ] {
            assert!(parse_install(&invalid, "msi", Backend::Fusion).is_err());
        }
    }
}

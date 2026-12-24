//! Reject an incompatible application before acquiring a VM. The guest
//! installer still validates the transferred package before running it.

use crate::{Backend, Error, Platform, Result, Run, tart::LinuxPackage, windows};
use std::fs::File;
use std::io::{Read, Seek, SeekFrom};
use std::path::Path;
use std::process::{Command, Stdio};

pub fn check_start_artifact(run: &Run, artifact: &Path, app_name: &str) -> Result<()> {
    let target = run.target()?;
    let kind = artifact.symlink_metadata()?.file_type();
    match target.platform {
        Platform::Macos => {
            let ext = artifact.extension().unwrap_or_default();
            // The guest picks *.app inside the ZIP. Unlike ordinary files the
            // bundle's name survives staging, including the case of its suffix.
            match ext.to_ascii_lowercase().to_str() {
                Some("app") if kind.is_dir() && ext == "app" => (),
                Some("dmg" | "zip") if kind.is_file() => (),
                _ => return Err(Error::blocked("expected an app bundle, DMG or ZIP")),
            }
        }
        _ if !kind.is_file() => return Err(Error::blocked("expected a regular artifact")),
        Platform::Windows => {
            if windows::artifact_type(artifact, app_name)? == "exe" {
                check_pe(File::open(artifact)?, target.backend == Backend::Kvm)?;
            }
        }
        Platform::Linux => {
            let package = LinuxPackage::from_path(artifact)?;
            let arch = match package {
                LinuxPackage::Deb => deb_architecture(artifact)?,
                LinuxPackage::AppImage => {
                    appimage_architecture(File::open(artifact)?, run.linux_x64)?.into()
                }
            };
            if !package.accepts(target.backend, run.linux_x64, &arch) {
                return Err(Error::blocked("incompatible Linux artifact architecture"));
            }
        }
    }
    Ok(())
}

// bsdtar understands both the outer Debian archive and the compressed
// control archive. Stream between them without extracting paths to the host.
fn deb_architecture(path: &Path) -> Result<String> {
    let mut outer = Command::new("/usr/bin/tar")
        .arg("-xOf")
        .arg(path.canonicalize()?)
        .arg("control.tar*")
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()?;
    let inner = Command::new("/usr/bin/tar")
        .args(["-xOf", "-", "control"])
        .stdin(outer.stdout.take().expect("piped tar stdout"))
        .output();
    let outer_status = outer.wait()?;
    let inner = inner?;
    if !outer_status.success() || !inner.status.success() {
        return Err(Error::blocked("unreadable DEB control data"));
    }
    let control = String::from_utf8_lossy(&inner.stdout);
    let mut values = control
        .lines()
        .filter_map(|line| line.strip_prefix("Architecture:"));
    match (values.next().map(str::trim), values.next()) {
        (Some(arch), None) if !arch.is_empty() => Ok(arch.to_owned()),
        _ => Err(Error::blocked("expected one DEB architecture")),
    }
}

fn appimage_architecture(mut file: impl Read, translated: bool) -> Result<&'static str> {
    let mut header = [0; 64];
    file.read_exact(&mut header)
        .map_err(|_| Error::blocked("incomplete AppImage ELF header"))?;
    // ELF64, little endian, current version. e_machine is EM_X86_64 or EM_AARCH64.
    if &header[..7] != b"\x7fELF\x02\x01\x01" {
        return Err(Error::blocked("expected a 64-bit little-endian ELF"));
    }
    if translated && !matches!(&header[8..11], b"AI\x01" | b"AI\x02") {
        return Err(Error::blocked("invalid x64 AppImage signature"));
    }
    match u16::from_le_bytes([header[18], header[19]]) {
        62 => Ok("x86_64"),
        183 => Ok("aarch64"),
        _ => Err(Error::blocked("unrecognized AppImage architecture")),
    }
}

fn check_pe(mut file: impl Read + Seek, x64_only: bool) -> Result<()> {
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
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Cursor;

    #[test]
    fn appimage_architecture_and_signature_are_checked_independently() {
        let mut header = [0; 64];
        header[..7].copy_from_slice(b"\x7fELF\x02\x01\x01");
        header[18] = 62;
        assert!(appimage_architecture(&header[..], true).is_err());
        header[8..11].copy_from_slice(b"AI\x02");
        assert_eq!(appimage_architecture(&header[..], true).unwrap(), "x86_64");
        header[18] = 183;
        assert_eq!(
            appimage_architecture(&header[..], false).unwrap(),
            "aarch64"
        );
        header[18] = 3;
        assert!(appimage_architecture(&header[..], false).is_err());
        header[18] = 62;
        header[4] = 1;
        assert!(appimage_architecture(&header[..], true).is_err());
    }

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
}

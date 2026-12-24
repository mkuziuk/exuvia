//! Reject an incompatible application before acquiring a VM. The guest
//! installer still validates the transferred package before running it.

use crate::{Error, Platform, Result, Run, tart::LinuxPackage, windows};
use std::fs::File;
use std::io::Read;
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
            windows::check_artifact(artifact, app_name, target.backend)?;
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

#[cfg(test)]
mod tests {
    use super::*;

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
}

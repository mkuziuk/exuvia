//! Identify the private copy once. A report checks the receipt using the same
//! package rules without opening a possibly rebuilt application.

use crate::{Backend, Error, Platform, Result, Run, windows};
use std::fs::File;
use std::io::Read;
use std::path::Path;
use std::process::{Command, Stdio};

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Format {
    Bundle,
    Zip,
    Dmg,
    Deb,
    AppImage,
    Msi,
    Exe,
}

impl Format {
    pub fn from_path(platform: Platform, source: &Path) -> Result<Self> {
        let extension = source.extension().unwrap_or_default();
        match (platform, extension.to_ascii_lowercase().to_str()) {
            (Platform::Macos, Some("app")) if extension == "app" => Ok(Self::Bundle),
            (Platform::Macos, Some("zip")) => Ok(Self::Zip),
            (Platform::Macos, Some("dmg")) => Ok(Self::Dmg),
            (Platform::Linux, Some("deb")) => Ok(Self::Deb),
            (Platform::Linux, Some("appimage")) => Ok(Self::AppImage),
            (Platform::Windows, Some("msi")) => Ok(Self::Msi),
            (Platform::Windows, Some("exe")) => Ok(Self::Exe),
            _ => Err(Error::blocked(format!(
                "unsupported {platform} artifact type"
            ))),
        }
    }

    pub fn extension(self) -> &'static str {
        match self {
            Self::Bundle | Self::Zip => "zip",
            Self::Dmg => "dmg",
            Self::Deb => "deb",
            Self::AppImage => "AppImage",
            Self::Msi => "msi",
            Self::Exe => "exe",
        }
    }

    pub fn inspect(
        self,
        run: &Run,
        payload: &Path,
        app: &str,
        before_boot: bool,
    ) -> Result<Option<String>> {
        if !payload.symlink_metadata()?.is_file() {
            return Err(Error::blocked("expected a regular staged artifact"));
        }
        // Native standalone Linux installs rely on the guest package tools.
        // Combined starts and translated installs reject unsupported CPUs early.
        match self {
            Self::Deb | Self::AppImage if before_boot || run.linux_x64 => {
                let arch = if self == Self::Deb {
                    deb_architecture(payload)?
                } else {
                    appimage_architecture(File::open(payload)?, run.linux_x64)?.into()
                };
                if !self.accepts_linux(run.backend, run.linux_x64, &arch) {
                    return Err(Error::blocked("incompatible Linux artifact architecture"));
                }
                Ok(Some(arch))
            }
            Self::Exe | Self::Msi => windows::inspect(self, payload, app, run.backend),
            _ => Ok(None),
        }
    }

    pub fn agrees(self, host: &str, guest: &str) -> bool {
        host == guest
            || (self == Self::AppImage
                && matches!((host, guest), ("aarch64", "arm64") | ("x86_64", "amd64")))
    }

    pub fn accepts_linux(self, backend: Backend, translated: bool, architecture: &str) -> bool {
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
    fn only_equivalent_elf_machine_names_may_differ() {
        assert!(Format::AppImage.agrees("aarch64", "arm64"));
        assert!(Format::AppImage.agrees("x86_64", "amd64"));
        assert!(!Format::AppImage.agrees("aarch64", "amd64"));
        assert!(!Format::Deb.agrees("all", "arm64"));
        assert!(!Format::Exe.agrees("arm64", "x64"));
    }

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

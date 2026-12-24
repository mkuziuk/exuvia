//! Check the Fusion executable and the VM's untruncated command separately.
//! Never log the host's process table.

use super::Fusion;
use crate::{Error, Result, checked_path, env_or, transport};
use std::os::unix::ffi::OsStrExt;
use std::path::Path;
use std::process::Command;
use std::time::Duration;

pub(super) const DEFAULT_APP: &str = "/Applications/VMware Fusion.app";

fn listing(column: &str) -> Result<Vec<u8>> {
    let output = Command::new("/bin/ps")
        .args(["-axww", "-o", column])
        .output()?;
    if !output.status.success() {
        return Err(Error::blocked("cannot query the Fusion process inventory"));
    }
    Ok(output.stdout)
}

fn service_running(listing: &[u8]) -> bool {
    listing.split(|b| *b == b'\n').any(|line| {
        line.starts_with(b"/") && line.ends_with(b"/VMware Fusion.app/Contents/MacOS/VMware Fusion")
    })
}

// ps uses spaces both between arguments and inside paths. Only a complete
// executable prefix and the exact final VMX path are acceptable. Other
// processes on the host may have non-UTF-8 command lines.
pub(super) fn vmx_pids(listing: &[u8], app: &Path, vmx: &Path) -> Result<Vec<u32>> {
    let invalid = || Error::blocked("incomplete Fusion process inventory");
    let rows = listing.strip_suffix(b"\n").ok_or_else(invalid)?;
    let executables = [app, Path::new(DEFAULT_APP)].map(|p| p.join("Contents/Library/vmware-vmx"));
    let suffix = format!(" {}", checked_path(vmx)?);
    let mut pids = Vec::new();
    for line in rows.split(|b| *b == b'\n') {
        let mut fields = line.trim_ascii_start().splitn(2, u8::is_ascii_whitespace);
        let pid = fields.next().unwrap();
        let command = fields.next().ok_or_else(invalid)?.trim_ascii_start();
        if !pid.iter().all(u8::is_ascii_digit) || command.is_empty() {
            return Err(invalid());
        }
        let Some(prefix) = command.strip_suffix(suffix.as_bytes()) else {
            continue;
        };
        if executables.iter().any(|exe| {
            prefix
                .strip_prefix(exe.as_os_str().as_bytes())
                .is_some_and(|args| args.is_empty() || args.starts_with(b" "))
        }) {
            let pid = std::str::from_utf8(pid)
                .ok()
                .and_then(|s| s.parse().ok())
                .filter(|&n| n > 0)
                .ok_or_else(invalid)?;
            pids.push(pid);
        }
    }
    Ok(pids)
}

impl Fusion<'_> {
    // When the service is closed, both Fusion tools can claim a live VM is off.
    pub(super) fn require_service(&self) -> Result<()> {
        if !self.external && !service_running(&listing("comm=")?) {
            return Err(Error::blocked(
                "the VMware Fusion application must be running",
            ));
        }
        Ok(())
    }

    pub(super) fn has_process(&self, vmx: &Path) -> Result<bool> {
        Ok(!vmx_pids(&listing("pid=,command=")?, &self.app, vmx)?.is_empty())
    }

    // The guest is already off. A permission prompt or a stuck UI must
    // never delay cleanup indefinitely or close another VM's console.
    pub(super) fn close_console(&self, vmx: &Path) {
        let _ = transport::exchange(
            Command::new(env_or("MACLAB_OSASCRIPT_BIN", "/usr/bin/osascript"))
                .args(["-l", "JavaScript"])
                .arg(self.config.home.join("libexec/close-fusion-window.js"))
                .arg(vmx),
            None,
            Some(Duration::from_secs(3)),
        );
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn use_executable_paths_for_the_service() {
        let exe = "/Volumes/VMs/VMware Fusion.app/Contents/MacOS/VMware Fusion";
        assert!(service_running(format!("/bin/other\n{exe}\n").as_bytes()));
        assert!(!service_running(format!("{exe} helper\n").as_bytes()));
    }

    #[test]
    fn vmx_requires_a_complete_listing_and_exact_matches() {
        let app = Path::new("/Volumes/External SSD/VMware Fusion.app");
        let vmx = Path::new("/path with spaces/guest.vmx");
        let exe = app.join("Contents/Library/vmware-vmx");
        let cmd = format!("{} -s option {}", exe.display(), vmx.display());
        let rows = format!(" 1 /bin/sh -c {cmd}\n 2 {cmd}.other\n 3 {cmd}\n");
        assert_eq!(vmx_pids(rows.as_bytes(), app, vmx).unwrap(), [3]);
        for invalid in [
            "",
            "\n",
            "malformed\n",
            "PID CMD\n",
            " 12   \n",
            rows.trim_end(),
            &format!(" 0 {cmd}\n"),
        ] {
            assert!(vmx_pids(invalid.as_bytes(), app, vmx).is_err());
        }
    }
}

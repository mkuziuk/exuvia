//! Check the Fusion executable and the VM's untruncated command separately.
//! Never log the host's process table.

use super::Fusion;
use crate::{Error, Result, checked_path, env_or, transport};
use std::io::Write;
use std::os::unix::ffi::OsStrExt;
use std::path::Path;
use std::process::{Command, Output};
use std::time::Duration;

pub(super) const DEFAULT_APP: &str = "/Applications/VMware Fusion.app";
const VMX_EXECUTABLE: &str = "Contents/Library/vmware-vmx";
const PS_LOCALE: &str = "en_US.UTF-8";

fn ps(column: &str, selection: &[&str]) -> Result<Vec<u8>> {
    let output = Command::new("/bin/ps")
        // Darwin ps escapes even printable UTF-8 bytes under the C locale.
        .env("LC_ALL", PS_LOCALE)
        .args(selection)
        .args(["-ww", "-o", column])
        .output()?;
    if !output.status.success() || !output.stderr.is_empty() || !output.stdout.ends_with(b"\n") {
        return Err(Error::blocked("cannot query the Fusion process inventory"));
    }
    Ok(output.stdout)
}

// Darwin's -a includes ancestors and -f searches the full argv, including
// aliases. Use fixed fragments only. Require launchd as a positive control
// so that an empty or failed query cannot prove a VM absent.
fn candidates(fragment: &str) -> std::io::Result<Output> {
    Command::new("/usr/bin/pgrep")
        .args(["-af", "-d", ",", &format!("^/sbin/launchd|{fragment}")])
        .env("LC_ALL", "C")
        .output()
}

fn candidate_pids(output: &Output) -> Option<&str> {
    if !output.status.success() || !output.stderr.is_empty() {
        return None;
    }
    let pids = std::str::from_utf8(&output.stdout)
        .ok()?
        .strip_suffix('\n')?;
    let valid = pids.split(',').all(|pid| {
        pid.bytes().all(|b| b.is_ascii_digit()) && pid.parse::<u32>().is_ok_and(|n| n > 0)
    });
    (valid && pids.split(',').any(|pid| pid == "1")).then_some(pids)
}

// Keep ps authoritative for both executable and argument formatting. If a
// process disappeared between the two queries, take a fresh full inventory.
fn listing(column: &str, fragment: &str) -> Result<Vec<u8>> {
    if cfg!(target_os = "macos")
        && let Ok(output) = candidates(fragment)
        && let Some(pids) = candidate_pids(&output)
        && let Ok(rows) = ps(column, &["-p", pids])
        && rows.iter().filter(|&&b| b == b'\n').count() == pids.split(',').count()
    {
        return Ok(rows);
    }
    ps(column, &["-ax"])
}

fn service_running(listing: &[u8]) -> bool {
    listing.split(|b| *b == b'\n').any(|line| {
        line.starts_with(b"/") && line.ends_with(b"/VMware Fusion.app/Contents/MacOS/VMware Fusion")
    })
}

// ps renders control characters as printable escapes. Such a path could
// otherwise make a running guest look absent even with an unlimited width.
pub(super) fn check_paths(app: &Path, vmx: &Path) -> Result<()> {
    let app = checked_path(app)?;
    let vmx = checked_path(vmx)?;
    let invalid = || Error::blocked("cannot verify exact Fusion paths in the process inventory");
    if app.chars().chain(vmx.chars()).any(char::is_control) {
        return Err(invalid());
    }
    if cfg!(target_os = "macos") && !(app.is_ascii() && vmx.is_ascii()) {
        // Darwin can also escape invisible Unicode format characters. Have
        // ps render both paths on its own PID, using only a literal argument.
        let marker = format!("/bin/ps {app} {vmx} ");
        let probe = Command::new("/bin/zsh")
            .env("LC_ALL", PS_LOCALE)
            .args([
                "-fc",
                r#"exec -a "$1" /bin/ps -p $$ -ww -o command="#,
                "ps",
                &marker,
            ])
            .output()?;
        if !probe.status.success()
            || !probe.stderr.is_empty()
            || !probe.stdout.starts_with(marker.as_bytes())
        {
            return Err(invalid());
        }
    }
    Ok(())
}

// ps uses spaces both between arguments and inside paths. Only a complete
// executable prefix and the exact final VMX path are acceptable. Other
// processes on the host may have non-UTF-8 command lines.
pub(super) fn vmx_pids(listing: &[u8], app: &Path, vmx: &Path) -> Result<Vec<u32>> {
    check_paths(app, vmx)?;
    let invalid = || Error::blocked("incomplete Fusion process inventory");
    let rows = listing.strip_suffix(b"\n").ok_or_else(invalid)?;
    let executables = [app, Path::new(DEFAULT_APP)].map(|p| p.join(VMX_EXECUTABLE));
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
        if !self.external && !service_running(&listing("comm=", "/Contents/MacOS/VMware Fusion")?) {
            return Err(Error::blocked(
                "the VMware Fusion application must be running",
            ));
        }
        Ok(())
    }

    pub(super) fn has_process(&self, vmx: &Path) -> Result<bool> {
        Ok(!vmx_pids(&listing("pid=,command=", VMX_EXECUTABLE)?, &self.app, vmx)?.is_empty())
    }

    // The guest is already off. A permission prompt or a stuck UI must
    // never delay cleanup indefinitely or close another VM's console.
    pub(super) fn close_console(&self, vmx: &Path, log: &Path) {
        let result = transport::exchange(
            Command::new(env_or("EXUVIA_OSASCRIPT_BIN", "/usr/bin/osascript"))
                .args(["-l", "JavaScript"])
                .arg(self.config.home.join("libexec/close-fusion-window.js"))
                .arg(vmx),
            None,
            Some(Duration::from_secs(3)),
        );
        match result {
            Ok(output) if output.status.success() => crate::append_log(log, &output.stdout),
            _ => {
                crate::append_log(log, b"Fusion console closure unverified\n");
                let _ = writeln!(
                    std::io::stderr(),
                    "Warning: could not verify the Fusion console closed. Continuing VM cleanup."
                );
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::process::ExitStatusExt;

    #[test]
    fn incomplete_candidate_queries_require_a_full_inventory() {
        let mut output = Output {
            status: std::process::ExitStatus::from_raw(0),
            stdout: b"1,23\n".to_vec(),
            stderr: vec![],
        };
        assert_eq!(candidate_pids(&output), Some("1,23"));
        for invalid in [
            "", "\n", "23\n", "1,23", "1,0\n", "1,+2\n", "1,\n", "1,2\n3\n",
        ] {
            output.stdout = invalid.as_bytes().to_vec();
            assert_eq!(candidate_pids(&output), None);
        }
        output.stdout = b"1\n".to_vec();
        output.stderr = b"warning".to_vec();
        assert_eq!(candidate_pids(&output), None);
        output.stderr.clear();
        output.status = std::process::ExitStatus::from_raw(1 << 8);
        assert_eq!(candidate_pids(&output), None);
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn candidate_search_includes_renamed_apps_and_untruncated_argv() {
        use std::{os::unix::process::CommandExt, process::Stdio};

        let app = Path::new("/Volumes/External SSD/Renamed [試].app");
        let vmx = Path::new("/path with spaces/гость (+).vmx");
        let mut child = Command::new("/bin/sh")
            .env_clear()
            .arg0(app.join(VMX_EXECUTABLE))
            .args(["-c", "read -r line", "test"])
            .arg("x".repeat(120_000))
            .arg(vmx)
            .stdin(Stdio::piped())
            .spawn()
            .unwrap();
        let pid = child.id();
        let query = candidates(VMX_EXECUTABLE);
        let rows = listing("pid=,command=", VMX_EXECUTABLE);
        child.wait().unwrap(); // closes stdin, letting the shell exit
        let output = query.unwrap();
        assert!(
            candidate_pids(&output)
                .unwrap()
                .split(',')
                .any(|p| p == pid.to_string())
        );
        assert!(vmx_pids(&rows.unwrap(), app, vmx).unwrap().contains(&pid));
    }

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
        let escaped = Path::new("/path\twith tab/guest.vmx");
        assert!(vmx_pids(rows.as_bytes(), app, escaped).is_err());
        assert!(vmx_pids(rows.as_bytes(), escaped, vmx).is_err());
        #[cfg(target_os = "macos")]
        assert!(check_paths(app, Path::new("/path\u{200d}/guest.vmx")).is_err());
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

//! One validated transport for guest commands, file transfers and recording.
//! Recheck the connection and (for KVM) the worker lease before each use.
mod process;
pub(crate) use process::{exchange, foreground, read_stdout, status, vm_probe, with_timeout};

use crate::{
    Backend, Error, Platform, Result, Run, atomic_write, check_interrupted, checked_path,
    evidence::{Directory, descend},
    kvm,
    run::checked_identity,
    safe_name, safe_relative, signals, windows,
};
use crate::{Status, state::RunState};
use base64::{Engine, engine::general_purpose::STANDARD};
use std::fs;
use std::net::IpAddr;
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};
use std::process::{Command, Output, Stdio};
use std::time::{Duration, Instant};

pub fn user<'a>(run: &'a Run, state: &'a RunState) -> Result<&'a str> {
    let user = state.ssh_user.as_deref().unwrap_or(&run.config.ssh_user);
    if !safe_name(user, 64) {
        return Err(Error::blocked("unsafe SSH user in run state"));
    }
    Ok(user)
}

// OpenSSH parses -o arguments as config lines, even when passed in one argv
// slot. Keep spaces inside the filename and prevent token expansion.
fn known_hosts_option(path: &str) -> Result<String> {
    if path.is_empty() || path.contains(['\n', '\r', '\0']) || path.contains("${") {
        return Err(Error::blocked("unsafe SSH known_hosts path"));
    }
    let path = path.replace('%', "%%");
    if path.contains([' ', '\t', '\\', '\'', '"', '#']) {
        let quoted = path.replace('\\', "\\\\").replace('"', "\\\"");
        Ok(format!("UserKnownHostsFile=\"{quoted}\""))
    } else {
        Ok(format!("UserKnownHostsFile={path}"))
    }
}

fn known_hosts(run: &Run, state: &RunState) -> Result<String> {
    let Some(path) = state.known_hosts.as_deref() else {
        return Err(Error::blocked("missing SSH known_hosts in run state"));
    };
    let expected = run.results()?.join("known_hosts");
    let meta = fs::symlink_metadata(&expected)?;
    if path != checked_path(&expected)?
        || !meta.is_file()
        || meta.nlink() != 1
        || meta.mode() & 0o077 != 0
    {
        return Err(Error::blocked("invalid run-owned known_hosts file"));
    }
    known_hosts_option(path)
}

struct Connection {
    options: Vec<String>,
    destination: String,
    windows_shell: Option<String>,
}

impl Connection {
    fn load(run: &Run, deadline: Option<Instant>) -> Result<Self> {
        check_interrupted()?;
        if deadline.is_some_and(|end| end <= Instant::now()) {
            return Err(Error::new(124, "guest command timed out"));
        }
        let state = run.state()?;
        checked_identity(&state, run.platform, &run.id, signals::cleaning())?;
        // A persisted address alone never authorizes guest access, even
        // for older records or during a shutdown request.
        crate::lock::require_owner(run)?;
        if state.recovery_only
            || (!signals::cleaning() && !matches!(state.status, Status::Starting | Status::Running))
        {
            return Err(Error::blocked("the recorded guest is no longer active"));
        }
        // If -i names a missing file, OpenSSH can fall back to default keys.
        if !run.config.ssh_key.is_file() {
            return Err(Error::blocked("dedicated guest SSH key is missing"));
        }
        let user = user(run, &state)?;
        let ip = state
            .ip
            .as_deref()
            .filter(|s| s.parse::<IpAddr>().is_ok())
            .ok_or_else(|| Error::blocked("invalid guest address"))?;
        let windows_shell = if run.platform == Platform::Windows {
            let shell = match state.remote_shell.as_deref() {
                None => "powershell.exe",
                Some(s @ ("powershell.exe" | "pwsh.exe")) => s,
                _ => return Err(Error::blocked("unsafe Windows remote shell in run state")),
            };
            Some(shell.to_owned())
        } else {
            if state.remote_shell.as_deref().is_some_and(|s| s != "posix") {
                return Err(Error::blocked("unsafe remote shell in run state"));
            }
            None
        };
        // Bypass the host's own SSH aliases, multiplexed sockets and proxy
        // settings for this disposable address. The runner alias is separate.
        let mut options = vec![
            "-F".into(),
            "/dev/null".into(),
            "-i".into(),
            checked_path(&std::path::absolute(&run.config.ssh_key)?)?.to_owned(),
        ];
        for option in [
            "IdentitiesOnly=yes",
            "IdentityAgent=none",
            "PreferredAuthentications=publickey",
            "BatchMode=yes",
            "ConnectTimeout=8",
            "ServerAliveInterval=15",
            "ServerAliveCountMax=2",
            "StrictHostKeyChecking=accept-new",
            "GlobalKnownHostsFile=/dev/null",
        ] {
            options.push("-o".into());
            options.push(option.into());
        }
        options.extend(["-o".into(), known_hosts(run, &state)?]);
        if run.backend == Backend::Kvm {
            options.extend(["-o".into(), kvm::proxy(run, &state, ip, deadline)?]);
        }
        Ok(Self {
            options,
            destination: format!("{user}@{ip}"),
            windows_shell,
        })
    }

    fn ssh(&self, run: &Run) -> Command {
        let mut ssh = Command::new(&run.config.ssh_bin);
        ssh.args(&self.options)
            .arg(&self.destination)
            .stdin(Stdio::null());
        ssh
    }
}

pub fn video_args(run: &Run) -> Result<Vec<String>> {
    let guest = Connection::load(run, None)?;
    let mut args = vec![run.config.ssh_bin.clone(), "-T".to_owned()];
    args.extend(guest.options);
    args.push(guest.destination);
    Ok(args)
}

// SSH joins command argv into a single string for the guest login shell.
// Keep simple arguments readable in traces and quote every other word.
fn posix(args: &[&str]) -> String {
    let mut command = String::new();
    for &arg in args {
        // zsh expands a leading =program to its absolute path. At command
        // position, a name=value pair would instead assign a shell variable.
        if !arg.is_empty()
            && !arg.starts_with('=')
            && !(command.is_empty() && arg.contains('='))
            && arg
                .bytes()
                .all(|c| c.is_ascii_alphanumeric() || b"_@%+=:,./-".contains(&c))
        {
            command.push_str(arg);
        } else {
            command.push('\'');
            command.push_str(&arg.replace('\'', r"'\''"));
            command.push('\'');
        }
        command.push(' ');
    }
    command
}

// Windows OpenSSH invokes a shell too. Only base64 crosses the outer shell.
// guest_command rejects NUL, so one UTF-8 payload preserves every argument
// boundary, including consecutive and trailing empty strings.
fn powershell(args: &[&str], invocation: &str) -> String {
    let mut script = String::from(
        r#"$utf8 = [Text.UTF8Encoding]::new($false)
[Console]::OutputEncoding = $OutputEncoding = $utf8
$exe,[string[]]$rest = $utf8.GetString([Convert]::FromBase64String('"#,
    );
    STANDARD.encode_string(args.join("\0"), &mut script);
    script.push_str(
        r#"')).Split([char]0)
if ($null -eq $rest) { $rest = @() }
$global:LASTEXITCODE = 0
"#,
    );
    script.push_str(invocation);
    script.push_str(
        r#"
$ok = $?; $code = $LASTEXITCODE
if (-not $ok -and $code -eq 0) { exit 1 }
exit $code"#,
    );
    let bytes: Vec<u8> = script.encode_utf16().flat_map(u16::to_le_bytes).collect();
    STANDARD.encode(bytes)
}

/// Trusted controller scripts use the existing interpreter. Append any
/// variable arguments separately so they remain data in the encoded request.
pub(crate) fn windows_script(source: &str) -> [&str; 6] {
    [
        "powershell.exe",
        "-NoLogo",
        "-NoProfile",
        "-NonInteractive",
        "-Command",
        source,
    ]
}

const COMMAND: &str = r#"if ($exe -in 'powershell.exe','pwsh.exe' -and ($rest -eq '-Command').Count -eq 1) {
    $i = 0
    while ($rest[$i] -ne '-Command') {
        if ($rest[$i] -notin '-NoLogo','-NoProfile','-NonInteractive') { exit 64 }
        $i++
    }
    $i++
    if ($i -ge $rest.Count) { exit 64 }
    $source,[string[]]$scriptArgs = $rest[$i..($rest.Count - 1)]
    if ($null -eq $scriptArgs) { $scriptArgs = @() }
    & ([ScriptBlock]::Create($source)) @scriptArgs
} else { & $exe @rest }"#;

// Only the two verified helpers use this path. Resolve named parameters as
// data in the existing interpreter, without another powershell.exe process
// or a second trip through Windows command-line quoting.
const HELPER: &str = r#"$ErrorActionPreference = 'Stop'
$named = @{}
for ($i = 0; $i -lt $rest.Count; $i += 2) {
    $named.Add($rest[$i].Substring(1), $rest[$i+1])
}
& $exe @named"#;

pub(crate) fn windows_helper(
    run: &Run,
    args: &[&str],
    seconds: u64,
    input: Option<&[u8]>,
) -> Result<Output> {
    if run.platform != Platform::Windows
        || !(1..=999).contains(&seconds)
        || args.len() < 3
        || args.len().is_multiple_of(2)
        || args.iter().any(|arg| arg.contains('\0'))
        || args[1..]
            .chunks_exact(2)
            .any(|p| !p[0].starts_with('-') || p[0].len() < 2)
    {
        return Err(Error::blocked("invalid Windows helper command"));
    }
    let deadline = Instant::now() + Duration::from_secs(seconds);
    let mut ssh = Connection::load(run, Some(deadline))?.ssh(run);
    ssh.args([
        "powershell.exe",
        "-NoLogo",
        "-NoProfile",
        "-NonInteractive",
        "-ExecutionPolicy",
        "Bypass",
        "-EncodedCommand",
    ])
    .arg(powershell(args, HELPER));
    exchange(
        &mut ssh,
        input,
        Some(deadline.saturating_duration_since(Instant::now())),
    )
}

pub fn command(run: &Run, args: &[&str]) -> Result<Command> {
    guest_command(run, args, None)
}

fn guest_command(run: &Run, args: &[&str], deadline: Option<Instant>) -> Result<Command> {
    if args.is_empty() || args[0].is_empty() || args.iter().any(|arg| arg.contains('\0')) {
        return Err(Error::usage("expected a valid guest command"));
    }
    let guest = Connection::load(run, deadline)?;
    let mut ssh = guest.ssh(run);
    match guest.windows_shell {
        Some(shell) => ssh
            .arg(shell)
            .args([
                "-NoLogo",
                "-NoProfile",
                "-NonInteractive",
                "-EncodedCommand",
            ])
            .arg(powershell(args, COMMAND)),
        None => ssh.arg(posix(args)),
    };
    Ok(ssh)
}

pub fn output(run: &Run, args: &[&str], timeout: Option<u64>) -> Result<Output> {
    if timeout.is_some_and(|s| !(1..=999).contains(&s)) {
        return Err(Error::usage("invalid guest command timeout"));
    }
    let seconds = match timeout {
        Some(seconds) => seconds,
        None => run.config.ssh_timeout()?,
    };
    let deadline = Instant::now() + Duration::from_secs(seconds);
    output_until(run, args, deadline)
}

// A lease refresh and the guest request consume one wall-clock allowance.
pub(crate) fn output_until(run: &Run, args: &[&str], deadline: Instant) -> Result<Output> {
    let mut ssh = guest_command(run, args, Some(deadline))?;
    exchange(
        &mut ssh,
        None,
        Some(deadline.saturating_duration_since(Instant::now())),
    )
}

pub fn remote(run: &Run, args: &[&str]) -> Result<String> {
    let result = output(run, args, None)?;
    if !result.status.success() {
        return Err(
            Error::new(result.status.code().unwrap_or(1), "guest command failed")
                .with_stdout(result.stdout),
        );
    }
    let text = String::from_utf8(result.stdout)
        .map_err(|_| Error::blocked("invalid guest command output"))?;
    Ok(text.trim_end_matches(['\r', '\n']).to_owned())
}

pub fn wait(run: &Run) -> Result<()> {
    let timeout = run.config.ssh_timeout()?;
    let mut deadline = crate::lifecycle::Deadline::new(timeout);
    while deadline.next_attempt()? {
        let guest = Connection::load(run, Some(deadline.end))?;
        let probe = if guest.windows_shell.is_some() {
            "cmd.exe /d /c exit 0"
        } else {
            "/usr/bin/true"
        };
        let mut ssh = guest.ssh(run);
        ssh.arg(probe);
        let attempt = exchange(&mut ssh, None, Some(deadline.remaining()));
        let diagnostic = run.results()?.join("ssh-last-error.txt");
        let result = match attempt {
            Err(error) if error.code == 124 => {
                if !diagnostic.try_exists()? {
                    atomic_write(&diagnostic, b"SSH connection attempt timed out\n")?;
                }
                break;
            }
            other => other?,
        };
        atomic_write(&diagnostic, &result.stderr)?;
        if result.status.success() {
            return Ok(());
        }
    }
    Err(Error::blocked(format!(
        "OpenSSH did not become ready within {timeout} seconds (see ssh-last-error.txt)"
    )))
}

enum Transfer<'a> {
    Push(&'a [PathBuf]),
    Pull(&'a Path),
    StagedFile(&'a Path),
}

fn transfer(run: &Run, remote: &str, files: Transfer<'_>) -> Result<()> {
    let remote = match run.platform {
        Platform::Windows => windows::scp_path(remote)?,
        _ if remote.is_empty() || remote.contains(['\r', '\n', '\0']) => {
            return Err(Error::usage("invalid guest path"));
        }
        _ => remote.to_owned(),
    };
    let deadline = Instant::now() + Duration::from_secs(run.config.ssh_timeout()?);
    let guest = Connection::load(run, Some(deadline))?;
    let mut scp = Command::new(std::path::absolute(crate::command_path(
        &run.config.scp_bin,
    )?)?);
    scp.args(&guest.options);
    if matches!(files, Transfer::Pull(_))
        || matches!(files, Transfer::Push([local]) if local.is_dir())
    {
        scp.arg("-r");
    }
    let destination = if guest.destination.contains(':') {
        guest.destination.replace('@', "@[") + "]"
    } else {
        guest.destination
    };
    let target = format!("{destination}:{remote}");
    scp.arg("--");
    match files {
        Transfer::Push(sources) => scp.args(sources).arg(target),
        // Resolve the directory before the child starts receiving data.
        // Renaming it or replacing its public name during the transfer
        // cannot redirect writes through the old absolute path.
        Transfer::Pull(local) | Transfer::StagedFile(local) => scp
            .current_dir(local.parent().unwrap())
            .arg(target)
            .arg(Path::new(".").join(local.file_name().unwrap())),
    };
    let remaining = deadline.saturating_duration_since(Instant::now());
    let output = exchange(&mut scp, None, Some(remaining))?;
    if !output.status.success() {
        return Err(Error::blocked("guest file transfer failed"));
    }
    Ok(())
}

pub fn push(run: &Run, local: &Path, remote: &str) -> Result<()> {
    let local = local
        .canonicalize()
        .map_err(|_| Error::usage("local path does not exist"))?;
    transfer(run, remote, Transfer::Push(&[local]))
}

// Multi-source scp preserves the basenames in an existing remote directory.
// Reject symlinks and never enable recursive copy for these files.
pub(crate) fn push_files(run: &Run, files: &[PathBuf], directory: &str) -> Result<()> {
    if files.len() < 2 {
        return Err(Error::usage("expected multiple files to upload"));
    }
    for path in files {
        if !path.is_file() || path.canonicalize()?.as_os_str() != path.as_os_str() {
            return Err(Error::blocked(
                "expected a regular, non-symlink upload source",
            ));
        }
    }
    transfer(run, directory, Transfer::Push(files))
}

fn file_id(meta: &fs::Metadata) -> (u64, u64) {
    (meta.dev(), meta.ino())
}

// Use one observation for the trust-file guard, type and inode. A second
// lookup could describe a different entry than the one we authorized.
fn pull_destination(run: &Run, relative: &Path) -> Result<(PathBuf, Option<fs::Metadata>)> {
    let path = safe_relative(run.results()?, checked_path(relative)?)?;
    let meta = match path.symlink_metadata() {
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok((path, None)),
        result => result?,
    };
    if meta.is_file() && meta.nlink() == 1 {
        // On case-insensitive volumes even a different name may be the trust file.
        let trust = run.results()?.join("known_hosts").symlink_metadata()?;
        if file_id(&meta) == file_id(&trust) {
            return Err(Error::blocked("cannot replace the run's SSH trust file"));
        }
    } else if !meta.is_dir() {
        return Err(Error::blocked("unsafe guest transfer destination"));
    }
    Ok((path, Some(meta)))
}

// Checkpoints and diagnostic archives already own private staging files.
pub fn pull(run: &Run, remote: &str, destination: &Path) -> Result<()> {
    let relative = destination
        .strip_prefix(run.results()?)
        .map_err(|_| Error::usage("result destination must stay inside the run directory"))?;
    let (destination, meta) = pull_destination(run, relative)?;
    if !meta.is_some_and(|m| m.is_file()) {
        return Err(Error::blocked("expected a staging file for guest evidence"));
    }
    transfer(run, remote, Transfer::StagedFile(&destination))
}

// Keep each previous file in the staging tree until the complete merge
// succeeds. Swapping it back restores the original inode, mode and contents.
struct Incoming {
    relative: PathBuf,
    previous: Option<(u64, u64)>,
    incoming: (u64, u64),
}

impl Incoming {
    fn publish(&self, stage: &Directory<'_>, parent: &Path, undo: bool) -> Result<()> {
        use rustix::fs::{AtFlags, RenameFlags, renameat_with, statat};
        let run = stage.run;
        stage.path()?;
        let destination = parent.join(&self.relative);
        pull_destination(run, &destination)?;
        let staged = descend(&stage.fd, self.relative.parent().unwrap(), false)?;
        let public = descend(run.results_fd()?, destination.parent().unwrap(), false)?;
        let (source, target) = if undo {
            (public, staged)
        } else {
            (staged, public)
        };
        let name = self.relative.file_name().unwrap();
        let identity = |dir: &fs::File| -> Result<_> {
            match statat(dir, name, AtFlags::SYMLINK_NOFOLLOW) {
                Ok(m) => Ok(Some((m.st_dev as u64, m.st_ino))),
                Err(rustix::io::Errno::NOENT) => Ok(None),
                Err(error) => Err(std::io::Error::from(error).into()),
            }
        };
        if identity(&source)? != Some(self.incoming) || identity(&target)? != self.previous {
            return Err(Error::blocked("guest transfer destination changed"));
        }
        let flags = if self.previous.is_some() {
            RenameFlags::EXCHANGE
        } else {
            RenameFlags::NOREPLACE
        };
        renameat_with(source, name, target, name, flags).map_err(std::io::Error::from)?;
        Ok(())
    }
}

/// SCP chooses the leaf name for a directory pull. Validate the entire
/// received tree before touching any existing evidence. Move new subtrees
/// as units and merge only directories already present on both sides.
pub fn pull_evidence(run: &Run, remote: &str, relative: &str) -> Result<PathBuf> {
    let relative = Path::new(relative);
    let (destination, existing) = pull_destination(run, relative)?;
    let original = existing.as_ref().map(file_id);
    // Even when the requested leaf is new, do not adopt a replacement
    // evidence directory while waiting for SCP. The run pins its own root.
    let root = run.results()?;
    let mut ancestor = destination.parent().unwrap();
    while ancestor != root && !ancestor.try_exists()? {
        ancestor = ancestor.parent().unwrap();
    }
    let anchor = (ancestor != root)
        .then(|| Directory::pin(run, checked_path(ancestor.strip_prefix(root).unwrap())?))
        .transpose()?;
    // A staged entry and its final destination have the same path below
    // their respective roots. Track it once, including for rollback.
    let parent = relative.parent().unwrap();
    let leaf = Path::new(destination.file_name().unwrap());
    let stage = Directory::temporary(run, "pull")?;
    let source = stage.path()?.join(leaf);
    if existing.is_some_and(|m| m.is_dir()) {
        fs::create_dir(&source)?;
    }
    transfer(run, remote, Transfer::Pull(&source))?;
    stage.path()?;
    if let Some(dir) = &anchor {
        dir.path()?;
    }

    let mut changes = Vec::new();
    let mut pending = vec![(leaf.to_owned(), false)];
    while let Some((path, covered)) = pending.pop() {
        check_interrupted()?;
        let from = stage.path()?.join(&path);
        let (_, existing) = pull_destination(run, &parent.join(&path))?;
        let previous = existing.as_ref().map(file_id);
        if path == leaf && previous != original {
            return Err(Error::blocked("guest transfer destination changed"));
        }
        let meta = from.symlink_metadata()?;
        if existing.is_some_and(|m| m.is_dir() != meta.is_dir()) {
            return Err(Error::blocked("guest transfer file type conflict"));
        }
        if meta.is_dir() {
            for entry in fs::read_dir(&from)? {
                pending.push((path.join(entry?.file_name()), covered || previous.is_none()));
            }
        } else if !meta.is_file() || meta.nlink() != 1 {
            return Err(Error::blocked("unexpected file type in guest transfer"));
        }
        if !covered && (!meta.is_dir() || previous.is_none()) {
            changes.push(Incoming {
                relative: path,
                previous,
                incoming: file_id(&meta),
            });
        }
    }

    // Keep publication and rollback order independent of the filesystem's
    // directory iteration order.
    changes.sort_unstable_by(|a, b| a.relative.cmp(&b.relative));
    descend(run.results_fd()?, parent, true)?;
    for (i, change) in changes.iter().enumerate() {
        if let Err(error) = check_interrupted().and_then(|_| change.publish(&stage, parent, false))
        {
            let mut restored = true;
            for prior in changes[..i].iter().rev() {
                restored &= prior.publish(&stage, parent, true).is_ok();
            }
            if !restored {
                return Err(Error::blocked(format!(
                    "evidence changed during rollback. Preserved previous files in {}",
                    stage.keep().display()
                )));
            }
            return Err(error);
        }
    }
    Ok(destination)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn guest_word_boundaries_survive_posix_shells() {
        let words = [
            "plain",
            "space space",
            "O'Keefe",
            "`hostname`",
            "$(true)",
            "a\tb\nc",
            "snow 雪",
            "#",
            "",
            "a\\",
            "&&;",
            "$0",
            "*",
            "--",
            "=true",
        ];
        let command = format!(r#"printf '%s\000' {}"#, posix(&words));
        let run = |shell: &str, flags: &str| {
            let result = Command::new(shell)
                .args([flags, &command])
                .output()
                .unwrap();
            assert!(result.status.success());
            assert_eq!(result.stdout, format!("{}\0", words.join("\0")).as_bytes());
        };
        run("/bin/sh", "-c");
        #[cfg(target_os = "macos")]
        run("/bin/zsh", "-fc");
        assert_eq!(posix(&["NAME=value"]), "'NAME=value' ");
    }

    #[test]
    fn powershell_packs_literal_arguments_in_one_payload() {
        let words = [
            r"C:\Program Files\Test.exe",
            "",
            "",
            "'@;$_(東)",
            "some\r\ntext\n",
            "🧪",
            "",
        ];
        let bytes = STANDARD.decode(powershell(&words, COMMAND)).unwrap();
        let utf16: Vec<u16> = bytes
            .chunks_exact(2)
            .map(|p| u16::from_le_bytes([p[0], p[1]]))
            .collect();
        let script = String::from_utf16(&utf16).unwrap();
        let payload = script
            .split_once("[Convert]::FromBase64String('")
            .unwrap()
            .1
            .split_once("')).Split([char]0)")
            .unwrap()
            .0;
        let decoded = String::from_utf8(STANDARD.decode(payload).unwrap()).unwrap();
        assert_eq!(decoded.split('\0').collect::<Vec<_>>(), words);
        assert!(!script.contains(words[3]));
    }

    #[test]
    fn known_hosts_is_one_literal_option() {
        assert_eq!(
            known_hosts_option("/test/a b/%h").unwrap(),
            "UserKnownHostsFile=\"/test/a b/%%h\""
        );
        for name in ["", "/tmp/bad\nline", "/tmp/truncated\0here", "/tmp/${HOME}"] {
            assert!(known_hosts_option(name).is_err());
        }
    }
}

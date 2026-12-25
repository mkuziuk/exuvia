//! Git is queried locally only. The raw remote URL can contain credentials and
//! must never leave the scope calculation or be used as evidence or a pathname.

use std::fs::File;
use std::io::{BufRead, BufReader, Seek, Write};
use std::path::Path;
use std::process::{Command, Output, Stdio};

use crate::{Error, Result, checked_path, sha256};

fn git(repo: &Path, args: &[&str]) -> Command {
    let mut cmd = Command::new("git");
    cmd.arg("-C")
        .arg(repo)
        .args(args)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .env("GIT_OPTIONAL_LOCKS", "0");
    cmd
}

fn git_line(out: Output) -> Result<String> {
    if !out.status.success() {
        return Ok(String::new());
    }
    let text = std::str::from_utf8(&out.stdout)
        .map_err(|_| Error::blocked("repository identity is not UTF-8"))?
        .trim_end_matches('\n');
    if text.contains(['\n', '\r', '\0']) {
        return Err(Error::blocked("ambiguous repository identity"));
    }
    Ok(text.to_owned())
}

fn origin(repo: &Path) -> Command {
    let mut command = git(repo, &["remote", "get-url", "origin"]);
    command.stderr(Stdio::null());
    command
}

// Keep the original Keychain normalization, including custom schemes, ports
// and URL suffixes. Changing this identity would silently change the service.
fn keychain_identity(mut url: &str) -> String {
    if let Some((scheme, rest)) = url.split_once("://")
        && scheme.starts_with(|c: char| c.is_ascii_alphabetic())
        && scheme
            .bytes()
            .all(|c| c.is_ascii_alphanumeric() || b"+.-".contains(&c))
    {
        url = rest;
    }
    if let Some((user, rest)) = url.split_once('@')
        && !user.is_empty()
        && !user.contains('/')
    {
        url = rest;
    }
    let mut identity = match url.split_once(':') {
        Some((host, rest)) if !host.is_empty() && !host.contains('/') => format!("{host}/{rest}"),
        _ => url.to_owned(),
    };
    for suffix in [".git/", ".git"] {
        if identity.ends_with(suffix) {
            identity.truncate(identity.len() - suffix.len());
            break;
        }
    }
    identity.truncate(identity.trim_end_matches('/').len());
    identity
}

fn scope(repo: &Path, url: &str, common: Option<String>) -> Result<String> {
    let identity = if url.is_empty() {
        // Linked worktrees share the original checkout's Keychain service.
        let common = match common {
            Some(dir) => dir,
            None => {
                let query = ["rev-parse", "--path-format=absolute", "--git-common-dir"];
                git_line(git(repo, &query).output()?)?
            }
        };
        checked_path(&repo.join(common).canonicalize()?)?.to_owned()
    } else {
        keychain_identity(url)
    };
    Ok(sha256(identity.as_bytes())[..24].to_owned())
}

pub fn secret_scope(repo: &Path) -> Result<String> {
    scope(repo, &git_line(origin(repo).output()?)?, None)
}

// Only the full object ID belongs in git-head.txt. The abbreviated ID is
// a path component, and the common directory is private identity data.
fn revision(head: &mut Vec<u8>, success: bool) -> Result<(String, Option<String>)> {
    let invalid = || Error::blocked("invalid Git revision");
    if !success {
        // Keep unborn-branch diagnostics. A partial reply containing the
        // absolute common directory must never reach git-head.txt.
        if head.contains(&b'/') {
            return Err(invalid());
        }
        return Ok(("no-git".to_owned(), None));
    }
    let text = std::str::from_utf8(head).map_err(|_| invalid())?;
    let (full, rest) = text.split_once('\n').ok_or_else(invalid)?;
    let (dir, short) = rest.split_once('\n').ok_or_else(invalid)?;
    let short = short.strip_suffix('\n').unwrap_or(short);
    if !matches!(full.len(), 40 | 64)
        || !full.bytes().all(|b| b.is_ascii_hexdigit())
        || short.len() < 12
        || !full.starts_with(short)
        || !Path::new(dir).is_absolute()
        || dir.contains(['\r', '\0'])
    {
        return Err(invalid());
    }
    let parsed = (short.to_owned(), Some(dir.to_owned()));
    head.truncate(full.len() + 1);
    Ok(parsed)
}

fn slug_byte(c: u8) -> bool {
    c.is_ascii_alphanumeric() || b"._-".contains(&c)
}

// Only publish a recognizable scheme, host and repository path. In particular,
// a local path, remote helper, or unrecognized transport is not a public URL.
pub fn report_origin(url: &str) -> String {
    let url = url.split(['?', '#']).next().unwrap_or_default();
    if url.chars().any(|c| c.is_whitespace() || c.is_control()) {
        return String::new();
    }
    let (scheme, address, path) = if let Some((scheme, rest)) = url.split_once("://") {
        if !matches!(scheme, "http" | "https" | "git" | "ssh") {
            return String::new();
        }
        let Some((authority, path)) = rest.split_once('/') else {
            return String::new();
        };
        let host = authority.rsplit('@').next().unwrap_or_default();
        (scheme, host, path)
    } else if let Some((authority, path)) = url.split_once(':') {
        let host = match authority.split_once('@') {
            Some((user, host)) if !user.is_empty() && !user.contains('/') => host,
            _ => authority,
        };
        ("ssh", host, path)
    } else {
        return String::new();
    };
    let host = match address.split_once(':') {
        Some((host, port)) if !port.is_empty() && port.bytes().all(|c| c.is_ascii_digit()) => host,
        _ => address,
    };
    if host.is_empty()
        || !host.bytes().all(slug_byte)
        || path.is_empty()
        || !path.bytes().all(|c| slug_byte(c) || b"~+/".contains(&c))
    {
        return String::new();
    }
    format!("{scheme}://{address}/{path}")
}

fn slug(repo: &Path, public_origin: &str) -> Result<String> {
    let digest = &sha256(checked_path(repo)?.as_bytes())[..8];
    let slug = if let Some((_, path)) = public_origin
        .split_once("://")
        .and_then(|(_, rest)| rest.split_once('/'))
    {
        let mut slug = String::new();
        let mut separator = false;
        for c in path.strip_suffix(".git").unwrap_or(path).bytes() {
            if slug_byte(c) {
                slug.push(c as char);
                separator = false;
            } else if !separator {
                slug.push('-');
                separator = true;
            }
        }
        slug
    } else {
        let name = repo.file_name().and_then(|s| s.to_str()).unwrap_or("repo");
        format!("{name}-{digest}")
    };
    if matches!(slug.as_str(), "" | "." | "..") || slug.len() > 255 || !slug.bytes().all(slug_byte)
    {
        return Ok(format!("repo-{digest}"));
    }
    Ok(slug)
}

pub(super) struct Snapshot {
    pub slug: String,
    pub origin: String,
    pub scope: String,
    pub revision: String,
    pub dirty: bool,
    head: Vec<u8>,
    status: File,
    diff: File,
}

impl Snapshot {
    pub fn capture(repo: &Path) -> Result<Self> {
        // Independent, local reads. Stream large outputs to private files and
        // reap every child before propagating any launch or read error.
        let mut status = tempfile::tempfile()?;
        let mut diff = tempfile::tempfile()?;
        let mut changes = git(repo, &["status", "--porcelain=v1", "--branch"]);
        changes.stdout(status.try_clone()?);
        let mut stat = git(repo, &["diff", "--stat", "--no-ext-diff", "--no-textconv"]);
        stat.stderr(diff.try_clone()?).stdout(diff.try_clone()?);
        // Keep the original HEAD arguments first for unborn branches. Git
        // emits the abbreviated ID last, after the common directory.
        let revision_query = git(
            repo,
            &[
                "rev-parse",
                "HEAD",
                "--short=12",
                "HEAD",
                "--path-format=absolute",
                "--git-common-dir",
            ],
        );
        let [remote, head, changes, stat] = [origin(repo), revision_query, changes, stat]
            .map(|mut command| command.spawn())
            .map(|child| child?.wait_with_output());
        let raw = git_line(remote?)?;
        let head_output = head?;
        let snapshot = changes?;
        stat?;
        diff.rewind()?;

        let mut head = head_output.stdout;
        let (mut revision, common) = revision(&mut head, head_output.status.success())?;
        head.extend(head_output.stderr);
        let scope = scope(repo, &raw, common)?;
        let origin = report_origin(&raw);
        let slug = slug(repo, &origin)?;

        // Warnings belong in the evidence but must not count as edits.
        let end = status.stream_position()?;
        status.write_all(&snapshot.stderr)?;
        status.rewind()?;
        let branch_length = BufReader::new(&status).skip_until(b'\n')? as u64;
        let dirty = snapshot.status.success() && branch_length < end;
        status.rewind()?;
        if dirty {
            revision.push_str("-dirty");
        }
        Ok(Self {
            slug,
            origin,
            scope,
            revision,
            dirty,
            head,
            status,
            diff,
        })
    }

    pub fn save(self, result: &Path) -> Result<()> {
        for (name, mut source) in [
            ("git-status.txt", self.status),
            ("git-diff-stat.txt", self.diff),
        ] {
            std::io::copy(&mut source, &mut File::create_new(result.join(name))?)?;
        }
        File::create_new(result.join("git-head.txt"))?.write_all(&self.head)?;
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn revision_separates_scope_and_path_from_head_evidence() {
        for n in [40, 64] {
            let full = "a".repeat(n);
            let short = &full[..13];
            let mut output = format!("{full}\n/tmp/checkout name/.git\n{short}\n").into_bytes();
            assert_eq!(
                revision(&mut output, true).unwrap(),
                (short.into(), Some("/tmp/checkout name/.git".into()))
            );
            assert_eq!(output, format!("{full}\n").as_bytes());
            for other in ["relative", "/tmp/bad\nline", "/tmp/bad\r"] {
                let mut bad = format!("{full}\n{other}\n{short}\n").into_bytes();
                assert!(revision(&mut bad, true).is_err());
            }
            for other in ["../bad", "aaaaaaaaaaa", "bbbbbbbbbbbb"] {
                let mut bad = format!("{full}\n/tmp/.git\n{other}\n").into_bytes();
                assert!(revision(&mut bad, true).is_err());
            }
        }
        let mut unborn = b"HEAD\n--short=12\n".to_vec();
        assert_eq!(
            revision(&mut unborn, false).unwrap(),
            ("no-git".into(), None)
        );
        assert_eq!(unborn, b"HEAD\n--short=12\n");
        let mut interrupted = b"abc\n/tmp/private/.git\n".to_vec();
        assert!(revision(&mut interrupted, false).is_err());
    }

    #[test]
    fn public_origins_omit_authentication_and_local_paths() {
        for (raw, expected) in [
            (
                "https://user:hide@host/team/app.git?token=hide#hide",
                "https://host/team/app.git",
            ),
            ("git@host:team/app.git", "ssh://host/team/app.git"),
            (
                "ssh://user@host:2022/team/app.git#hide",
                "ssh://host:2022/team/app.git",
            ),
            ("file:///tmp/private", ""),
            ("rsync://host/private", ""),
            ("/tmp/private", ""),
            ("ext::do not publish", ""),
            ("git://host:bad/team", ""),
            ("https://host/user@other/path", ""),
            ("https://bad user@host/team", ""),
        ] {
            assert_eq!(report_origin(raw), expected);
        }
    }

    #[test]
    fn keychain_identity_is_separate_from_report_redaction() {
        for url in [
            "git@host:team/app.git",
            "https://u:pw@host/team/app.git/",
            "ssh://git@host/team/app",
        ] {
            assert_eq!(keychain_identity(url), "host/team/app");
        }
        assert_eq!(
            keychain_identity("ssh://u@host:2222/app.git"),
            "host/2222/app"
        );
        assert_eq!(
            keychain_identity("https://host/app.git?v=1"),
            "host/app.git?v=1"
        );
    }

    #[test]
    fn slugs_cannot_escape_the_result_directory() {
        let repo = Path::new("/test/unsafe name");
        for raw in ["", "git://host/.", "git://host/..", "git://host/.git"] {
            assert!(slug(repo, raw).unwrap().starts_with("repo-"));
        }
        assert_eq!(slug(repo, "ssh://host/team//app.git").unwrap(), "team-app");
    }
}

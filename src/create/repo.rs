//! Git is queried locally only. The raw remote URL can contain credentials and
//! must never leave the scope calculation or be used as evidence or a pathname.

use std::fs::File;
use std::io::{BufRead, BufReader, Seek, Write};
use std::path::Path;
use std::process::{Command, Stdio};

use crate::{Error, Result, checked_path, sha256};

fn git(repo: &Path, args: &[&str]) -> Command {
    let mut cmd = Command::new("git");
    cmd.arg("-C")
        .arg(repo)
        .args(args)
        .stdin(Stdio::null())
        .env("GIT_OPTIONAL_LOCKS", "0");
    cmd
}

fn git_line(repo: &Path, args: &[&str]) -> Result<String> {
    let out = git(repo, args).stderr(Stdio::null()).output()?;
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

fn origin(repo: &Path) -> Result<String> {
    git_line(repo, &["remote", "get-url", "origin"])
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

fn scope(repo: &Path, url: &str) -> Result<String> {
    let identity = if url.is_empty() {
        // Linked worktrees share the original checkout's Keychain service.
        let common = git_line(
            repo,
            &["rev-parse", "--path-format=absolute", "--git-common-dir"],
        )?;
        checked_path(&repo.join(common).canonicalize()?)?.to_owned()
    } else {
        keychain_identity(url)
    };
    Ok(sha256(identity.as_bytes())[..24].to_owned())
}

pub fn secret_scope(repo: &Path) -> Result<String> {
    scope(repo, &origin(repo)?)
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
}

impl Snapshot {
    pub fn capture(repo: &Path) -> Result<Self> {
        let raw = origin(repo)?;
        let scope = scope(repo, &raw)?;
        let origin = report_origin(&raw);
        let slug = slug(repo, &origin)?;
        // Request both forms at once. Only a genuine object ID can contribute
        // a result path component, even if Git emits a diagnostic on stdout.
        let head_output = git(repo, &["rev-parse", "HEAD", "--short=12", "HEAD"]).output()?;
        let mut head = head_output.stdout;
        let mut revision = if head_output.status.success() {
            let text = std::str::from_utf8(&head).unwrap_or_default();
            let Some((full, short)) = text.trim_end().split_once('\n') else {
                return Err(Error::blocked("invalid Git revision"));
            };
            if !matches!(full.len(), 40 | 64)
                || !full.bytes().all(|b| b.is_ascii_hexdigit())
                || short.len() < 12
                || !full.starts_with(short)
            {
                return Err(Error::blocked("invalid Git revision"));
            }
            let revision = short.to_owned();
            head.truncate(full.len() + 1);
            revision
        } else {
            "no-git".to_owned()
        };
        head.extend(head_output.stderr);

        // A single status snapshot supplies both evidence and the dirty bit.
        // Stream large working trees to disk. Warnings must not count as edits.
        let mut status = tempfile::tempfile()?;
        let snapshot = git(repo, &["status", "--porcelain=v1", "--branch"])
            .stdout(status.try_clone()?)
            .output()?;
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
        })
    }

    pub fn save(mut self, repo: &Path, result: &Path) -> Result<()> {
        std::io::copy(
            &mut self.status,
            &mut File::create_new(result.join("git-status.txt"))?,
        )?;
        File::create_new(result.join("git-head.txt"))?.write_all(&self.head)?;
        let stat = File::create_new(result.join("git-diff-stat.txt"))?;
        git(repo, &["diff", "--stat", "--no-ext-diff", "--no-textconv"])
            .stderr(stat.try_clone()?)
            .stdout(stat)
            .status()?;
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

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

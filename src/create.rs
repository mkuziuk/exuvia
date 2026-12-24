//! Reserve both destinations exclusively. The state record is the commit point.
//! Until it appears, no other command can start a guest for this ID.

mod repo;

use std::fs::{self, DirBuilder, File, OpenOptions};
use std::io::{self, ErrorKind, Write};
use std::os::unix::fs::{DirBuilderExt, MetadataExt, OpenOptionsExt, PermissionsExt};
use std::path::{Path, PathBuf};

use rustix::fs::{CWD, RenameFlags, renameat_with};
use serde_json::{Value, json};
use tempfile::NamedTempFile;
use uuid::Uuid;

use crate::{
    Backend, Config, Error, NewRun, Outcome, Platform, Result, Status, Target, check_interrupted,
    checked_path, fusion, identity, now, pins, safe_relative, tart, timeline,
};
pub use repo::{report_origin, secret_scope};

enum Destination {
    State,
    Results,
}

struct Reservation {
    path: PathBuf,
    directory: File,
    destination: Destination,
    committed: bool,
}

impl Reservation {
    fn reserve(parent: &Path, id: &str, destination: Destination) -> Result<Self> {
        let path = parent.join(id);
        // Hold the original directory open *before* claiming the public name.
        // A later replacement at that name never inherits rollback authority.
        let stage = tempfile::Builder::new()
            .prefix(".reserve-")
            .permissions(fs::Permissions::from_mode(0o700))
            .tempdir_in(parent)?;
        let directory = OpenOptions::new()
            .read(true)
            .custom_flags(libc::O_DIRECTORY | libc::O_NOFOLLOW)
            .open(stage.path())?;
        renameat_with(CWD, stage.path(), CWD, &path, RenameFlags::NOREPLACE).map_err(
            |e| match (e, &destination) {
                (rustix::io::Errno::EXIST, Destination::State) => {
                    Error::usage(format!("run already exists: {id}"))
                }
                (rustix::io::Errno::EXIST, Destination::Results) => {
                    Error::usage(format!("result directory already exists for run {id}"))
                }
                _ => Error::failed(format!("could not reserve {}: {e}", path.display())),
            },
        )?;
        let _ = stage.keep();
        Ok(Self {
            path,
            directory,
            destination,
            committed: false,
        })
    }

    fn verify(&self) -> Result<()> {
        let saved = self.directory.metadata()?;
        let current = self.path.symlink_metadata()?;
        if current.is_dir() && current.dev() == saved.dev() && current.ino() == saved.ino() {
            Ok(())
        } else {
            Err(Error::blocked(format!(
                "reservation changed: {}",
                self.path.display()
            )))
        }
    }
}

impl Drop for Reservation {
    fn drop(&mut self) {
        if self.committed || self.verify().is_err() {
            return;
        }
        let cleanup = match self.destination {
            // Until commit there should be no state. Leave foreign data alone
            // even if it appeared inside our reservation while Git was running.
            Destination::State if self.path.join("state.json").symlink_metadata().is_ok() => return,
            Destination::State => fs::remove_dir(&self.path),
            Destination::Results => fs::remove_dir_all(&self.path),
        };
        if let Err(e) = cleanup {
            let _ = writeln!(
                io::stderr(),
                "could not roll back {}: {e}",
                self.path.display()
            );
        }
    }
}

fn result_parent(root: &Path, slug: &str, revision: &str) -> Result<PathBuf> {
    let mut parent = root.to_path_buf();
    for component in [slug, revision] {
        parent = safe_relative(&parent, component).map_err(|e| Error::usage(e.message))?;
        if let Err(e) = DirBuilder::new().mode(0o700).create(&parent)
            && (e.kind() != ErrorKind::AlreadyExists || !parent.symlink_metadata()?.is_dir())
        {
            return Err(Error::failed(format!(
                "could not create {}: {e}",
                parent.display()
            )));
        }
    }
    Ok(parent)
}

fn initial_record(
    cfg: &Config,
    target: &Target,
    options: &NewRun,
    repo: &repo::Snapshot,
    result: &Path,
) -> Result<Value> {
    let platform = target.platform;
    let id = &options.id;
    let guest = identity(platform, id);
    let (shell, driver) = match platform {
        Platform::Macos => ("posix", "peekaboo"),
        Platform::Linux => ("posix", "maclab-linux-ui"),
        Platform::Windows => ("powershell.exe", "winapp"),
    };
    let mut record = json!({
        "run_id": id, "identity_schema": 2, "status": Status::Created,
        "repo": checked_path(&options.repo)?, "repo_slug": repo.slug,
        "origin": repo.origin, "revision": repo.revision, "dirty": repo.dirty,
        "result_dir": checked_path(result)?, "started_at": now(),
        "platform": platform, "hypervisor": target.backend, "execution_host": target.host,
        "expected_architecture": target.architecture, "runner_lease_seconds": options.lease_seconds,
        "known_hosts": result.join("known_hosts"), "ssh_user": cfg.ssh_user,
        "ssh_authentication": "public-key-only", "remote_shell": shell, "ui_driver": driver,
        "vm_name": guest.vm, "launch_label": guest.label,
        "secret_scope": repo.scope, "secret_bearing": false, "secret_uses": [],
    });
    if platform == Platform::Linux {
        record["linux_x64"] = json!(options.linux_x64);
    }
    if options.record_video {
        record["video"] = json!({"status":"requested"});
    }
    match target.backend {
        Backend::Tart => {
            let (name, manifest) = tart::template(platform, options.linux_x64)?;
            record["template_name"] = json!(name);
            record["template_manifest"] = json!(cfg.state.join(manifest));
        }
        Backend::Fusion => {
            let dir = cfg.state.join("vms/windows").join(id);
            record["vm_dir"] = json!(dir);
            record["vmx_path"] = json!(dir.join(format!("{}.vmx", guest.vm)));
            record["template_name"] = json!(pins::WINDOWS_TEMPLATE_NAME);
            record["template_manifest"] = json!(cfg.state.join("template-manifest-windows.json"));
            record["template_vmx"] = json!(fusion::template_vmx(cfg)?);
            record["fusion_snapshot"] = json!(fusion::snapshot_name()?);
        }
        Backend::Kvm => {
            let name = format!("{platform}-x64-v1");
            record["runner_protocol"] = json!(1);
            record["runner_owner"] = json!(Uuid::new_v4().to_string());
            record["template_name"] = json!(name);
            record["template_manifest"] =
                json!(format!("/var/lib/maclab/templates/{name}/manifest.json"));
            record["vm_dir"] = json!(format!("/var/lib/maclab/vms/{id}"));
        }
    }
    Ok(record)
}

pub fn new_run(cfg: &Config, target: Target, options: NewRun) -> Result<()> {
    let id = &options.id;
    let mut run = Reservation::reserve(&cfg.state.join("runs"), id, Destination::State)?;
    let repo = repo::Snapshot::capture(&options.repo)?;
    run.verify()?;
    let parent = result_parent(&cfg.results, &repo.slug, &repo.revision)?;
    let mut result = Reservation::reserve(&parent, id, Destination::Results)?;
    let record = initial_record(cfg, &target, &options, &repo, &result.path)?;
    for child in ["evidence", "install", "logs"] {
        DirBuilder::new()
            .mode(0o700)
            .create(result.path.join(child))?;
    }
    OpenOptions::new()
        .create_new(true)
        .write(true)
        .mode(0o600)
        .open(result.path.join("known_hosts"))?;
    timeline::add(
        id,
        &result.path,
        "Run created",
        "Created an isolated functional test run and captured the repository state.",
        Outcome::Pass,
        "",
        "",
    )?;
    repo.save(&options.repo, &result.path)?;

    run.verify()?;
    result.verify()?;
    let mut pending = NamedTempFile::new_in(&run.path)?;
    let mut bytes = serde_json::to_vec_pretty(&record)?;
    bytes.push(b'\n');
    pending.write_all(&bytes)?;
    check_interrupted()?;
    pending
        .persist_noclobber(run.path.join("state.json"))
        .map_err(|e| Error::blocked(format!("could not publish run {id}: {}", e.error)))?;
    run.committed = true;
    result.committed = true;
    writeln!(
        io::stdout(),
        "RUN_ID={id}\nRESULT_DIR={}",
        result.path.display()
    )?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::symlink;

    #[test]
    fn shared_result_parents_cannot_redirect_a_new_run() {
        let root = tempfile::tempdir().unwrap();
        let outside = tempfile::tempdir().unwrap();
        let slug = root.path().join("slug");
        symlink(outside.path(), &slug).unwrap();
        assert_eq!(
            result_parent(root.path(), "slug", "rev").unwrap_err().code,
            64
        );
        assert!(!outside.path().join("rev").exists());
        fs::remove_file(&slug).unwrap();
        fs::create_dir(&slug).unwrap();
        symlink(outside.path(), slug.join("rev")).unwrap();
        assert_eq!(
            result_parent(root.path(), "slug", "rev").unwrap_err().code,
            64
        );
    }

    #[test]
    fn rollback_leaves_replaced_destinations_alone() {
        let root = tempfile::tempdir().unwrap();
        for link in [false, true] {
            let id = format!("owned-{link}");
            let owned = Reservation::reserve(root.path(), &id, Destination::Results).unwrap();
            let path = root.path().join(&id);
            let moved = root.path().join(format!("moved-{link}"));
            fs::rename(&path, &moved).unwrap();
            if link {
                symlink(&moved, &path).unwrap();
            } else {
                fs::create_dir(&path).unwrap();
            }
            fs::write(path.join("sentinel"), "keep").unwrap();
            assert!(owned.verify().is_err());
            drop(owned);
            assert_eq!(fs::read(path.join("sentinel")).unwrap(), b"keep");
            let Err(conflict) = Reservation::reserve(root.path(), &id, Destination::Results) else {
                panic!("reused an existing result path");
            };
            assert_eq!(conflict.code, 64);
        }
    }

    #[test]
    fn rollback_never_removes_an_unexpected_state_record() {
        let root = tempfile::tempdir().unwrap();
        let run = Reservation::reserve(root.path(), "id", Destination::State).unwrap();
        let record = run.path.join("state.json");
        fs::write(&record, "foreign state").unwrap();
        drop(run);
        assert_eq!(fs::read(record).unwrap(), b"foreign state");
    }
}

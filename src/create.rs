//! Reserve both destinations exclusively. The state record is the commit point.
//! Until it appears, no other command can start a guest for this ID.

mod repo;

use std::ffi::OsString;
use std::fs::{self, DirBuilder, File, OpenOptions};
use std::io::{self, ErrorKind, Write};
use std::os::unix::fs::{DirBuilderExt, MetadataExt, OpenOptionsExt, PermissionsExt};
use std::path::{Path, PathBuf};

use rustix::fs::{CWD, RenameFlags, renameat_with};
use tempfile::NamedTempFile;
use uuid::Uuid;

use crate::{
    Backend, Config, Error, NewRun, Outcome, Platform, Result, Status, Target, check_interrupted,
    checked_path, fusion, identity, now, pins, safe_relative,
    state::{self, RunState},
    tart, timeline,
};
pub use repo::{report_origin, secret_scope};

enum Destination {
    State,
    Results,
}

struct Reservation {
    path: PathBuf,
    directory: File,
    contents: Vec<(OsString, File)>,
    committed: bool,
}

impl Reservation {
    fn reserve(
        parent: &Path,
        id: &str,
        destination: Destination,
        prepare: impl FnOnce(&Path) -> Result<()>,
    ) -> Result<Self> {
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
        // Build all evidence under a private sibling. Never expose a partially
        // populated result or write through a name another creator has won.
        prepare(stage.path())?;
        check_interrupted()?;
        let mut contents = Vec::new();
        for entry in fs::read_dir(stage.path())? {
            let entry = entry?;
            let file = OpenOptions::new()
                .read(true)
                .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
                .open(entry.path())?;
            contents.push((entry.file_name(), file));
        }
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
            contents,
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
        // A failed state commit can race another writer adding files to
        // the published result. Remove only entries we actually staged.
        for (name, handle) in &self.contents {
            let path = self.path.join(name);
            let (Ok(saved), Ok(current)) = (handle.metadata(), path.symlink_metadata()) else {
                continue;
            };
            if (saved.dev(), saved.ino()) != (current.dev(), current.ino()) {
                continue;
            }
            if saved.is_dir() {
                let _ = fs::remove_dir(path); // only if still empty
            } else {
                let _ = fs::remove_file(path);
            }
        }
        if let Err(e) = fs::remove_dir(&self.path)
            && e.kind() != ErrorKind::DirectoryNotEmpty
        {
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
) -> Result<RunState> {
    let platform = target.platform;
    let id = &options.id;
    let guest = identity(platform, id);
    let (shell, driver) = match platform {
        Platform::Macos => ("posix", "peekaboo"),
        Platform::Linux => ("posix", "maclab-linux-ui"),
        Platform::Windows => ("powershell.exe", "winapp"),
    };
    let (name, manifest) = match target.backend {
        Backend::Tart => {
            let (name, file) = tart::template(platform, options.linux_x64)?;
            (name.to_owned(), cfg.state.join(file))
        }
        Backend::Fusion => (
            pins::WINDOWS_TEMPLATE_NAME.to_owned(),
            cfg.state.join("template-manifest-windows.json"),
        ),
        Backend::Kvm => {
            let name = format!("{platform}-x64-v1");
            let path = PathBuf::from("/var/lib/maclab/templates")
                .join(&name)
                .join("manifest.json");
            (name, path)
        }
    };
    let mut record = RunState {
        state_schema: state::SCHEMA,
        identity_schema: Some(2),
        run_id: id.clone(),
        status: Status::Created,
        result_dir: result.to_owned(),
        started_at: Some(now()),
        platform: Some(platform),
        hypervisor: Some(target.backend),
        execution_host: Some(target.host.clone()),
        expected_architecture: Some(target.architecture.clone()),
        linux_x64: (platform == Platform::Linux).then_some(options.linux_x64),
        known_hosts: Some(checked_path(&result.join("known_hosts"))?.to_owned()),
        ssh_user: Some(cfg.ssh_user.clone()),
        remote_shell: Some(shell.into()),
        vm_name: guest.vm,
        launch_label: Some(guest.label),
        template_name: Some(name),
        template_manifest: Some(checked_path(&manifest)?.to_owned()),
        video: options
            .record_video
            .then_some(crate::video::Video::Requested {}),
        repo: Some(checked_path(&options.repo)?.into()),
        repo_slug: Some(repo.slug.clone()),
        origin: Some(repo.origin.clone()),
        revision: Some(repo.revision.clone()),
        dirty: Some(repo.dirty),
        runner_lease_seconds: Some(options.lease_seconds),
        ssh_authentication: Some("public-key-only".into()),
        ui_driver: Some(driver.into()),
        secret_scope: Some(repo.scope.clone()),
        secret_bearing: Some(false),
        secret_uses: Some(Vec::new()),
        ..RunState::default()
    };
    match target.backend {
        Backend::Tart => {}
        Backend::Fusion => {
            let dir = cfg.state.join("vms/windows").join(id);
            let vmx = dir.join(format!("{}.vmx", record.vm_name));
            record.vm_dir = Some(checked_path(&dir)?.into());
            record.vmx_path = Some(checked_path(&vmx)?.into());
            record.template_vmx = Some(checked_path(&fusion::template_vmx(cfg)?)?.into());
            record.fusion_snapshot = Some(fusion::snapshot_name()?);
        }
        Backend::Kvm => {
            record.runner_protocol = Some(crate::kvm::PROTOCOL);
            record.runner_owner = Some(Uuid::new_v4().to_string());
            record.vm_dir = Some(format!("/var/lib/maclab/vms/{id}"));
        }
    }
    Ok(record)
}

pub fn new_run(cfg: &Config, target: Target, options: NewRun) -> Result<()> {
    let id = &options.id;
    let mut run =
        Reservation::reserve(&cfg.state.join("runs"), id, Destination::State, |_| Ok(()))?;
    let repo = repo::Snapshot::capture(&options.repo)?;
    run.verify()?;
    let parent = result_parent(&cfg.results, &repo.slug, &repo.revision)?;
    let mut record = initial_record(cfg, &target, &options, &repo, &parent.join(id))?;
    let mut result = Reservation::reserve(&parent, id, Destination::Results, |stage| {
        for child in ["evidence", "install", "logs"] {
            DirBuilder::new().mode(0o700).create(stage.join(child))?;
        }
        OpenOptions::new()
            .create_new(true)
            .write(true)
            .mode(0o600)
            .open(stage.join("known_hosts"))?;
        timeline::add(
            id,
            stage,
            "Run created",
            "Created an isolated functional test run and captured the repository state.",
            Outcome::Pass,
            "",
            "",
        )?;
        repo.save(stage)
    })?;

    run.verify()?;
    result.verify()?;
    record.result_directory = Some(crate::run::directory_id(&result.directory.metadata()?));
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
            let owned =
                Reservation::reserve(root.path(), &id, Destination::Results, |_| Ok(())).unwrap();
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
            let Err(conflict) =
                Reservation::reserve(root.path(), &id, Destination::Results, |_| Ok(()))
            else {
                panic!("reused an existing result path");
            };
            assert_eq!(conflict.code, 64);
        }
    }

    #[test]
    fn published_rollback_removes_only_the_files_it_staged() {
        let root = tempfile::tempdir().unwrap();
        let result = Reservation::reserve(root.path(), "id", Destination::Results, |stage| {
            fs::create_dir(stage.join("logs"))?;
            fs::write(stage.join("ours"), "ours")?;
            fs::write(stage.join("replaced"), "ours")?;
            Ok(())
        })
        .unwrap();
        let path = result.path.clone();
        fs::remove_file(path.join("replaced")).unwrap();
        fs::write(path.join("replaced"), "new").unwrap();
        fs::write(path.join("logs/foreign"), "keep").unwrap();
        drop(result);
        assert!(!path.join("ours").exists());
        assert_eq!(fs::read(path.join("replaced")).unwrap(), b"new");
        assert_eq!(fs::read(path.join("logs/foreign")).unwrap(), b"keep");
    }

    #[test]
    fn rollback_never_removes_an_unexpected_state_record() {
        let root = tempfile::tempdir().unwrap();
        let run = Reservation::reserve(root.path(), "id", Destination::State, |_| Ok(())).unwrap();
        let record = run.path.join("state.json");
        fs::write(&record, "foreign state").unwrap();
        drop(run);
        assert_eq!(fs::read(record).unwrap(), b"foreign state");
    }
}

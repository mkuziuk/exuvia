//! Publish controller-owned files through the directories verified before SSH.
use crate::{Error, Result, Run, check_interrupted, checked_path, safe_relative};
use rustix::fs::{
    AtFlags, Dir, FileType, Mode, OFlags, RenameFlags, Stat, mkdirat, openat, renameat,
    renameat_with, statat, unlinkat,
};
use std::ffi::OsStr;
use std::fs::File;
use std::io;
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::MetadataExt;
use std::path::{Component, Path, PathBuf};

/// Open each component relative to its verified parent. O_NOFOLLOW only
/// protects the last component given to openat.
fn descend(root: &File, path: &Path, create: bool) -> io::Result<File> {
    let mut dir = root.try_clone()?;
    for component in path.components() {
        let name = match component {
            Component::Normal(name) => name,
            Component::CurDir => continue,
            _ => return Err(io::Error::other("expected a relative evidence directory")),
        };
        if create
            && let Err(error) = mkdirat(&dir, name, Mode::RWXU)
            && error != rustix::io::Errno::EXIST
        {
            return Err(error.into());
        }
        dir = File::from(openat(&dir, name, directory_flags(), Mode::empty())?);
    }
    Ok(dir)
}

fn directory_flags() -> OFlags {
    OFlags::RDONLY | OFlags::DIRECTORY | OFlags::NOFOLLOW | OFlags::CLOEXEC
}

fn entry<'a>(root: &File, relative: &'a str) -> io::Result<(File, &'a OsStr)> {
    let path = Path::new(relative);
    let Some((parent, name)) = path.parent().zip(path.file_name()) else {
        return Err(io::Error::other("expected an evidence filename"));
    };
    Ok((descend(root, parent, false)?, name))
}

/// Inspect a published file under a pinned result directory. Refuse aliases
/// and special files, including a FIFO that could stall a status request.
pub(crate) fn published(root: &File, relative: &str) -> io::Result<File> {
    let (parent, name) = entry(root, relative)?;
    let file = File::from(openat(
        &parent,
        name,
        OFlags::RDONLY | OFlags::NOFOLLOW | OFlags::NONBLOCK | OFlags::CLOEXEC,
        Mode::empty(),
    )?);
    let meta = file.metadata()?;
    if !meta.is_file() || meta.nlink() != 1 {
        return Err(io::Error::other(
            "expected a singly linked regular evidence file",
        ));
    }
    Ok(file)
}

/// Require a real parent directory. Even a dangling link prevents proof of absence.
pub(crate) fn absent(root: &File, relative: &str) -> bool {
    entry(root, relative).is_ok_and(|(parent, name)| {
        matches!(
            statat(&parent, name, AtFlags::SYMLINK_NOFOLLOW),
            Err(rustix::io::Errno::NOENT)
        )
    })
}

/// Keep the actual directory open across SSH. A pathname check alone
/// cannot bind the eventual rename to the directory that we checked.
pub(crate) struct Directory<'a> {
    pub(crate) run: &'a Run,
    name: String,
    fd: File,
    temporary: bool,
}

impl<'a> Directory<'a> {
    pub fn open(run: &'a Run, name: &str) -> Result<Self> {
        Self::from_path(run, name, true)
    }

    pub fn pin(run: &'a Run, name: &str) -> Result<Self> {
        Self::from_path(run, name, false)
    }

    fn from_path(run: &'a Run, name: &str, create: bool) -> Result<Self> {
        safe_relative(run.results()?, name)?;
        let fd = descend(run.results_fd()?, Path::new(name), create)?;
        Ok(Self {
            run,
            name: name.to_owned(),
            fd,
            temporary: false,
        })
    }

    pub fn temporary(run: &'a Run, prefix: &str) -> Result<Self> {
        let name = format!(".{prefix}-{}", uuid::Uuid::new_v4().simple());
        mkdirat(run.results_fd()?, &name, Mode::RWXU).map_err(io::Error::from)?;
        let mut dir = Self::pin(run, &name)?;
        dir.temporary = true;
        Ok(dir)
    }

    pub fn path(&self) -> Result<PathBuf> {
        let path = safe_relative(self.run.results()?, &self.name)?;
        let current = path.symlink_metadata()?;
        let original = self.fd.metadata()?;
        if (current.dev(), current.ino()) != (original.dev(), original.ino()) {
            return Err(Error::blocked("evidence directory was replaced"));
        }
        Ok(path)
    }

    pub fn reserve(&self, name: &str) -> Result<File> {
        self.path()?;
        if name.contains('/') {
            return Err(Error::blocked("expected one evidence filename"));
        }
        openat(
            &self.fd,
            name,
            OFlags::CREATE | OFlags::EXCL | OFlags::RDWR | OFlags::CLOEXEC,
            Mode::RUSR | Mode::WUSR,
        )
        .map(File::from)
        .map_err(|e| Error::blocked(format!("could not reserve {name}: {e}")))
    }

    pub fn temporary_file(&self, suffix: &str) -> Result<StagedFile<'_>> {
        let name = format!(".tmp-{}{suffix}", uuid::Uuid::new_v4().simple());
        Ok(StagedFile {
            directory: self,
            file: self.reserve(&name)?,
            name,
        })
    }

    pub fn verify(&self, name: &str, file: &File) -> Result<()> {
        let source = safe_relative(&self.path()?, name)?.symlink_metadata()?;
        let original = file.metadata()?;
        if !source.is_file()
            || source.nlink() != 1
            || (source.dev(), source.ino()) != (original.dev(), original.ino())
        {
            return Err(Error::blocked("evidence file was replaced"));
        }
        Ok(())
    }

    pub fn replace(&self, temp: StagedFile<'_>, name: &str) -> Result<()> {
        self.publish(temp, name, false)
    }

    pub fn publish_new(&self, temp: StagedFile<'_>, name: &str) -> Result<()> {
        self.publish(temp, name, true)
    }

    fn publish(&self, temp: StagedFile<'_>, name: &str, exclusive: bool) -> Result<()> {
        check_interrupted()?;
        let dest = safe_relative(&self.path()?, name)?;
        let stage = temp.directory;
        temp.verify()?;
        let to = dest.file_name().unwrap();
        if exclusive {
            renameat_with(&stage.fd, &temp.name, &self.fd, to, RenameFlags::NOREPLACE)
        } else {
            renameat(&stage.fd, &temp.name, &self.fd, to)
        }
        .map_err(io::Error::from)?;
        self.verify(name, &temp.file)
    }
}

/// A pathname-based tempfile destructor could delete a replacement after
/// the directory or the pending file moved during a transfer.
pub(crate) struct StagedFile<'a> {
    directory: &'a Directory<'a>,
    name: String,
    pub file: File,
}

impl StagedFile<'_> {
    pub fn verify(&self) -> Result<()> {
        self.directory.verify(&self.name, &self.file)
    }

    pub fn path(&self) -> Result<PathBuf> {
        Ok(self.directory.path()?.join(&self.name))
    }
}

impl Drop for StagedFile<'_> {
    fn drop(&mut self) {
        if self.verify().is_ok() {
            let _ = unlinkat(&self.directory.fd, &self.name, AtFlags::empty());
        }
    }
}

/// Receive one new file or directory. Stage missing parents as part of the
/// same tree so even an interrupted recursive copy publishes nothing partial.
pub(crate) fn receive(
    run: &Run,
    relative: &str,
    transfer: impl FnOnce(&Path) -> Result<()>,
) -> Result<PathBuf> {
    let root = run.results()?;
    let destination = safe_relative(root, relative)?;
    if destination.try_exists()? {
        return Err(Error::blocked(
            "evidence already exists; choose a fresh destination",
        ));
    }

    // Pin the nearest existing parent before SCP. The run pins its own root.
    let requested_parent = destination.parent().unwrap();
    let mut parent = requested_parent;
    while parent != root && !parent.try_exists()? {
        parent = parent.parent().unwrap();
    }
    let anchor = (parent != root)
        .then(|| Directory::pin(run, checked_path(parent.strip_prefix(root).unwrap())?))
        .transpose()?;
    let stage = Directory::temporary(run, "pull")?;
    let leaf = destination.file_name().unwrap();
    transfer(&stage.path()?.join(leaf))?;
    stage.path()?;
    let original = validate_entry(&stage.fd, leaf)?;
    run.check_guest(&run.state()?)?;
    stage.path()?;
    let current = statat(&stage.fd, leaf, AtFlags::SYMLINK_NOFOLLOW).map_err(io::Error::from)?;
    if (original.st_dev, original.st_ino) != (current.st_dev, current.st_ino) {
        return Err(Error::blocked("guest transfer was replaced"));
    }

    // Only the validated payload can enter the new branch. Build missing
    // parents privately, outside the transfer's working directory.
    let (source, name) = if parent == requested_parent {
        (stage, leaf)
    } else {
        let branch = destination.strip_prefix(parent).unwrap();
        let wrapper = Directory::temporary(run, "pull")?;
        let dir = descend(&wrapper.fd, branch.parent().unwrap(), true)?;
        renameat_with(&stage.fd, leaf, dir, leaf, RenameFlags::NOREPLACE)
            .map_err(io::Error::from)?;
        (wrapper, branch.iter().next().unwrap())
    };
    let target = if let Some(dir) = anchor.as_ref() {
        dir.path()?;
        &dir.fd
    } else {
        run.results_fd()?
    };
    source.path()?;
    check_interrupted()?;
    // A concurrent claim wins, even when it is an empty directory.
    renameat_with(&source.fd, name, target, name, RenameFlags::NOREPLACE)
        .map_err(io::Error::from)?;
    Ok(destination)
}

/// Only directories and singly linked regular files may enter a result.
fn validate_entry(parent: &File, name: &OsStr) -> Result<Stat> {
    check_interrupted()?;
    let meta = statat(parent, name, AtFlags::SYMLINK_NOFOLLOW).map_err(io::Error::from)?;
    match FileType::from_raw_mode(meta.st_mode) {
        FileType::RegularFile if meta.st_nlink == 1 => {}
        FileType::Directory => {
            let dir = File::from(
                openat(parent, name, directory_flags(), Mode::empty()).map_err(io::Error::from)?,
            );
            for entry in Dir::read_from(&dir).map_err(io::Error::from)? {
                let entry = entry.map_err(io::Error::from)?;
                let leaf = OsStr::from_bytes(entry.file_name().to_bytes());
                if leaf == "." || leaf == ".." {
                    continue;
                }
                checked_path(Path::new(leaf))?;
                validate_entry(&dir, leaf)?;
            }
        }
        _ => return Err(Error::blocked("unexpected file type in guest transfer")),
    }
    Ok(meta)
}

fn empty_private_directory(dir: &File) -> io::Result<()> {
    for entry in Dir::read_from(dir)? {
        let entry = entry?;
        let name = entry.file_name();
        if matches!(name.to_bytes(), b"." | b"..") {
            continue;
        }
        if entry.file_type() == FileType::Directory {
            let child = File::from(openat(dir, name, directory_flags(), Mode::empty())?);
            empty_private_directory(&child)?;
            unlinkat(dir, name, AtFlags::REMOVEDIR)?;
        } else {
            unlinkat(dir, name, AtFlags::empty())?;
        }
    }
    Ok(())
}

impl Drop for Directory<'_> {
    fn drop(&mut self) {
        if self.temporary
            && self.path().is_ok()
            && empty_private_directory(&self.fd).is_ok()
            && self.path().is_ok()
            && let Ok(root) = self.run.results_fd()
        {
            let _ = unlinkat(root, &self.name, AtFlags::REMOVEDIR);
        }
    }
}

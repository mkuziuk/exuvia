//! Publish controller-owned files through the directories verified before SSH.
use crate::{Error, Result, Run, check_interrupted, safe_relative};
use std::fs::{self, File};
use std::io;
use std::os::unix::fs::{MetadataExt, OpenOptionsExt};
use std::path::PathBuf;
use tempfile::NamedTempFile;

/// Keep the actual directory open across SSH. A pathname check alone
/// cannot bind the eventual rename to the directory that we checked.
pub(crate) struct Directory<'a> {
    pub(crate) run: &'a Run,
    name: String,
    fd: File,
}

impl<'a> Directory<'a> {
    pub fn open(run: &'a Run, name: &str) -> Result<Self> {
        fs::create_dir_all(safe_relative(run.results()?, name)?)?;
        Self::pin(run, name)
    }

    pub fn pin(run: &'a Run, name: &str) -> Result<Self> {
        let path = safe_relative(run.results()?, name)?;
        let fd = File::options()
            .read(true)
            .custom_flags(libc::O_DIRECTORY | libc::O_NOFOLLOW)
            .open(path)?;
        Ok(Self {
            run,
            name: name.to_owned(),
            fd,
        })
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
        use rustix::fs::{Mode, OFlags, openat};
        self.path()?;
        if name.contains('/') {
            return Err(Error::blocked("expected one evidence filename"));
        }
        openat(
            &self.fd,
            name,
            OFlags::CREATE | OFlags::EXCL | OFlags::WRONLY | OFlags::CLOEXEC,
            Mode::RUSR | Mode::WUSR,
        )
        .map(File::from)
        .map_err(|e| Error::blocked(format!("could not reserve {name}: {e}")))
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

    pub fn replace(&self, stage: &Self, temp: NamedTempFile, name: &str) -> Result<()> {
        self.publish(stage, temp, name, false)
    }

    pub fn publish_new(&self, stage: &Self, temp: NamedTempFile, name: &str) -> Result<()> {
        self.publish(stage, temp, name, true)
    }

    fn publish(
        &self,
        stage: &Self,
        mut temp: NamedTempFile,
        name: &str,
        exclusive: bool,
    ) -> Result<()> {
        check_interrupted()?;
        if temp.path().parent() != Some(stage.path()?.as_path()) {
            return Err(Error::blocked("unexpected staging directory"));
        }
        let dest = safe_relative(&self.path()?, name)?;
        let from = temp
            .path()
            .file_name()
            .and_then(|s| s.to_str())
            .ok_or_else(|| Error::blocked("invalid evidence filename"))?;
        stage.verify(from, temp.as_file())?;
        let to = dest.file_name().unwrap();
        if exclusive {
            rustix::fs::renameat_with(
                &stage.fd,
                from,
                &self.fd,
                to,
                rustix::fs::RenameFlags::NOREPLACE,
            )
        } else {
            rustix::fs::renameat(&stage.fd, from, &self.fd, to)
        }
        .map_err(io::Error::from)?;
        temp.disable_cleanup(true);
        self.path()?;
        Ok(())
    }
}

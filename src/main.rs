mod cli;
mod collect;
mod config;
mod create;
mod error;
mod fusion;
mod json;
mod kvm;
mod lifecycle;
mod lock;
mod model;
mod report;
mod run;
mod secret;
mod signals;
mod support;
mod tart;
mod template;
mod timeline;
mod transport;
mod video;
mod windows;
mod workflow;

pub mod pins {
    include!(concat!(env!("OUT_DIR"), "/pins.rs"));
}

use cli::NewRun;
use config::{Config, env_or};
use error::{Error, Result};
use model::{Backend, Identity, Outcome, Platform, Status, Target, identity};
use run::Run;
use signals::check_interrupted;
use support::*;

use std::{
    io::{self, Write},
    path::Path,
    process::ExitCode,
};

fn install(run: &Run, artifact: &Path, app: &str) -> Result<String> {
    if run.status()? != Status::Running {
        return Err(Error::blocked("install requires a running guest"));
    }
    if run.platform != Platform::Macos && (artifact.is_symlink() || !artifact.is_file()) {
        return Err(Error::blocked("expected a regular, non-symlink artifact"));
    }
    let path = artifact
        .canonicalize()
        .map_err(|_| Error::usage("artifact does not exist"))?;
    checked_path(&path)?;
    match run.platform {
        Platform::Windows => windows::install(run, &path, app),
        Platform::Macos | Platform::Linux => tart::install(run, &path, app),
    }
}

fn main() -> ExitCode {
    rustix::process::umask(rustix::fs::Mode::from_raw_mode(0o077));
    match cli::run() {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) => {
            if !e.stdout.is_empty() {
                let _ = io::stdout().write_all(&e.stdout);
            }
            if !e.message.is_empty() {
                let prefix = if e.code == 2 && !e.message.starts_with("BLOCKED:") {
                    "BLOCKED: "
                } else {
                    ""
                };
                let _ = writeln!(io::stderr(), "{prefix}{e}");
            }
            ExitCode::from(u8::try_from(e.code).unwrap_or(1))
        }
    }
}

mod cli;
mod collect;
mod config;
mod create;
mod error;
mod evidence;
mod fusion;
mod json;
mod kvm;
mod lifecycle;
mod linux;
mod lock;
mod model;
mod report;
mod run;
mod secret;
mod signals;
mod state;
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
use workflow::install;

use std::{
    io::{self, Write},
    process::ExitCode,
};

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

use serde_json::json;
use std::io::{self, Write};

use crate::{
    Backend, Config, Error, Outcome, Result, Run, Status, Target, atomic_write, check_interrupted,
    fusion, kvm, lock, now, signals, tart, video,
};

pub fn doctor(
    cfg: &Config,
    target: &Target,
    x64: bool,
    run: Option<&Run>,
    host_only: bool,
) -> Result<String> {
    target.check_translation(x64)?;
    match target.backend {
        Backend::Tart => tart::doctor(cfg, target.platform, x64, host_only, run),
        Backend::Fusion => fusion::doctor(cfg, host_only),
        Backend::Kvm => kvm::doctor(cfg, target.platform, &target.host, run, host_only),
    }
}

#[derive(Clone, Copy)]
pub enum Startup {
    Guest,
    Application,
}

pub fn up(run: &Run, startup: Startup) -> Result<()> {
    let identity = run.identity(false)?;
    let target = run.target()?;
    let state = run.state()?;
    let record = state.get("video").is_some();
    if record {
        if run.backend == Backend::Kvm
            || state["video"]["status"] != "requested"
            || run.secret_bearing()?
        {
            return Err(Error::blocked("invalid guest recording request"));
        }
        video::preflight(&run.config)?;
    }

    // Never overwrite evidence from an interrupted start. The marker lets
    // cleanup release this controller's preflight lock after a collision.
    if lock::owns(run)? {
        return Err(Error::blocked(
            "this run still holds its platform lock. Use cleanup first",
        ));
    }
    run.update(json!({"start_requested_at": now()}))?;
    lock::acquire(run)?;
    let start = || -> Result<()> {
        check_interrupted()?;
        // Fusion needs the snapshot UID from its preflight for the clone.
        // Its adapter performs both steps under this same reservation.
        match run.backend {
            Backend::Fusion => fusion::up(run, startup)?,
            backend => {
                doctor(&run.config, &target, run.linux_x64, Some(run), false)?;
                if backend == Backend::Tart {
                    tart::up(run, startup)?;
                } else {
                    kvm::up(run, startup)?;
                }
            }
        }
        check_interrupted()?;
        if record {
            video::start(run)?;
        }
        check_interrupted()?;
        let state = run.state()?;
        let ip = state["ip"]
            .as_str()
            .ok_or_else(|| Error::blocked("guest address is missing"))?;
        writeln!(
            io::stdout(),
            "RUN_ID={}\nVM_NAME={}\nIP={ip}\nRESULT_DIR={}",
            run.id,
            identity.vm,
            run.results()?.display()
        )?;
        Ok(())
    };
    if let Err(failure) = start() {
        if run.status()? == Status::Created {
            lock::release(run)?;
        } else {
            // Optional diagnostics must never prevent an attempted teardown.
            let reason = &failure.message;
            let _ = atomic_write(
                &run.recovery_dir().join("blocked.txt"),
                format!("{reason}\n").as_bytes(),
            );
            let _ = run.update(json!({"status":Status::Blocked, "blocked_reason":reason}));
            let _ = run.event("VM startup blocked", reason, Outcome::Blocked);
            if let Err(cleanup) = down(run, false) {
                return Err(Error::blocked(format!(
                    "{reason}. Cleanup failed: {cleanup}"
                )));
            }
        }
        check_interrupted()?;
        return Err(Error::blocked(failure.message));
    }
    Ok(())
}

pub fn down(run: &Run, keep: bool) -> Result<()> {
    signals::cleanup(|| teardown(run, keep))
}

fn teardown(run: &Run, keep: bool) -> Result<()> {
    let state = run.state()?;
    if keep
        && (crate::run::unconfirmed_credential(&state)
            || crate::run::untracked_credential(&state)
            || (crate::run::secret_bearing(&state)? && state["secret_cleanup"] != "safe"))
    {
        return Err(Error::blocked(
            "cannot retain a VM with unverified credential cleanup. Retry cleanup without --keep-on-failure",
        ));
    }
    let owned = lock::owns(run)?;
    let status = run.status()?;
    // The shell acquired its lock before checking the destination and
    // wrote "starting" only after a successful clone. A lock with "created"
    // is therefore ambiguous. Only check for absence, never stop or delete.
    let preflight = status == Status::Created;
    if preflight || status == Status::Deleted {
        // A refused start and an already deleted guest convey no authority to
        // remove an existing destination, even when it has the expected name.
        run.identity(true)?;
        let absent = match run.backend {
            Backend::Tart => tart::absent(run)?,
            Backend::Fusion => fusion::absent(run)?,
            Backend::Kvm => {
                // A worker is authoritative for its records and owner tokens.
                if preflight {
                    if owned {
                        lock::release(run)?;
                    }
                    return Err(Error::blocked("no remote guest was acquired"));
                }
                kvm::down(run, false)?;
                true
            }
        };
        if !absent || keep {
            if owned && preflight && state.get("start_requested_at").is_some() {
                lock::release(run)?;
            }
            return Err(Error::blocked(
                "this run does not own the recorded destination",
            ));
        }
        if status == Status::Deleted {
            if owned {
                lock::release(run)?;
            }
            return Ok(());
        }
    } else {
        if !owned {
            lock::acquire(run)?;
        }
        // A crash after stopping the recorder or deleting a guest must
        // never leave its old SSH endpoint available for new commands.
        run.update(json!({"status":Status::Stopping}))?;
        if let Err(e) = video::shutdown(run, &state) {
            let _ = writeln!(io::stderr(), "BLOCKED: {e}. Continuing VM cleanup.");
        }
        if let Err(e) = stop_guest(run, keep) {
            run.update(json!({"status": Status::CleanupFailed, "finished_at": now()}))?;
            let _ = run.event(
                "VM cleanup blocked",
                "The harness could not safely clean up its recorded disposable VM.",
                Outcome::Blocked,
            );
            return Err(Error::blocked(format!(
                "failed to clean up the recorded {} VM: {e}",
                run.platform
            )));
        }
    }
    let (status, title, description, outcome) = if preflight {
        (
            Status::Deleted,
            "No guest present",
            "Startup never completed. The recorded destination is absent.",
            Outcome::Skipped,
        )
    } else if keep {
        (
            Status::Kept,
            "VM retained",
            "The disposable VM was stopped and retained because keep-on-failure was explicitly requested.",
            Outcome::Skipped,
        )
    } else {
        (
            Status::Deleted,
            "VM deleted",
            "The disposable VM was stopped and deleted.",
            Outcome::Pass,
        )
    };
    run.update(json!({"status":status, "finished_at":now()}))?;
    if !preflight || owned {
        lock::release(run)?;
    }
    run.event(title, description, outcome)
}

fn stop_guest(run: &Run, keep: bool) -> Result<()> {
    lock::require_owner(run)?;
    run.identity(true)?;
    match run.backend {
        Backend::Tart => tart::down(run, keep),
        Backend::Fusion => fusion::down(run, keep),
        Backend::Kvm => kvm::down(run, keep),
    }
}

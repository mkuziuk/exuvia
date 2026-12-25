use std::{
    io::{self, Write},
    net::IpAddr,
    process::Output,
    thread,
    time::{Duration, Instant},
};

use crate::{
    Backend, Config, Error, Outcome, Platform, Result, Run, Status, Target, atomic_write,
    check_interrupted, epoch, fusion, kvm, lock, now, signals, state::RunState, tart, transport,
    video,
};

/// Readiness checks often miss a service by a fraction of a second. Probe
/// immediately, then back off under one deadline shared by every attempt.
pub(crate) struct Deadline {
    pub end: Instant,
    pause: Duration,
}

impl Deadline {
    pub fn new(seconds: u64) -> Self {
        Self {
            end: Instant::now() + Duration::from_secs(seconds),
            pause: Duration::ZERO,
        }
    }

    pub fn remaining(&self) -> Duration {
        self.end.saturating_duration_since(Instant::now())
    }

    pub fn next_attempt(&mut self) -> Result<bool> {
        check_interrupted()?;
        if !self.pause.is_zero() {
            let left = self.remaining();
            thread::sleep(left.min(self.pause));
            check_interrupted()?;
        }
        self.pause = (self.pause * 2).clamp(Duration::from_millis(250), Duration::from_secs(1));
        Ok(!self.remaining().is_zero())
    }
    pub fn output(&self, run: &Run, argv: &[&str]) -> Result<Output> {
        transport::output_until(run, argv, self.end)
    }

    pub fn probe(&self, run: &Run, argv: &[&str]) -> Result<(i32, String)> {
        let output = self.output(run, argv)?;
        let text = String::from_utf8_lossy(&output.stdout)
            .trim_end_matches(['\n', '\r'])
            .to_owned();
        Ok((output.status.code().unwrap_or(1), text))
    }
}

pub fn poll(seconds: u64, mut attempt: impl FnMut(&Deadline) -> Result<bool>) -> Result<bool> {
    let mut deadline = Deadline::new(seconds);
    while deadline.next_attempt()? {
        match attempt(&deadline) {
            Ok(true) => return Ok(true),
            Ok(false) => (),
            // A timed-out SSH request has no fresh observation. Preserve
            // the previous answer for the corresponding blocked evidence.
            Err(error) if error.code == 124 => break,
            Err(error) => return Err(error),
        }
    }
    check_interrupted()?;
    Ok(false)
}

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
        Backend::Kvm => {
            kvm::preflight(cfg, target.platform, &target.host, run, host_only)?;
            Ok(format!(
                "PASS: {} x64 prerequisites on {}",
                target.platform, target.host
            ))
        }
    }
}

#[derive(Clone, Copy)]
pub enum Startup {
    Guest,
    Application,
}

/// Observations from a successful platform probe, committed together with
/// the transition to running. The expected architecture alone is no proof.
#[derive(Debug, serde::Serialize, serde::Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Guest {
    #[serde(deserialize_with = "crate::state::timestamp")]
    pub ready_at: String,
    pub architecture: String,
    pub guest_version: String,
    #[serde(
        default,
        deserialize_with = "crate::state::present",
        skip_serializing_if = "Option::is_none"
    )]
    pub guest_session: Option<String>,
    #[serde(
        default,
        deserialize_with = "crate::state::present",
        skip_serializing_if = "Option::is_none"
    )]
    pub ui_driver_version: Option<String>,
    #[serde(
        default,
        deserialize_with = "crate::state::present",
        skip_serializing_if = "Option::is_none"
    )]
    pub fusion: Option<fusion::GuestDetails>,
}

#[cfg(test)]
impl Guest {
    pub fn for_test() -> Self {
        Self {
            ready_at: now(),
            architecture: "arm64".into(),
            guest_version: "test".into(),
            guest_session: None,
            ui_driver_version: None,
            fusion: None,
        }
    }
}

/// Keep the adapter's reservation alive through the SSH and desktop gates.
/// A KVM connection must see the address and lease from the same observation.
pub fn verify_guest(
    run: &Run,
    ip: IpAddr,
    verify: impl FnOnce(Output) -> Result<Guest>,
) -> Result<()> {
    run.edit(|state| {
        state.ip = Some(ip);
        if run.backend == Backend::Kvm {
            state.runner_lease_at = Some(epoch());
        }
    })?;
    let probe = transport::wait(run)?;
    check_interrupted()?;
    let guest = verify(probe)?;
    lock::require_owner(run)?;
    run.ready(guest)?;
    let (title, description) = match (run.backend, run.platform) {
        (Backend::Kvm, _) => (
            "Remote x64 VM ready",
            "The fresh KVM guest passed key-only SSH, desktop, accessibility, screenshot, and input checks.",
        ),
        (_, Platform::Macos) => (
            "Tahoe VM ready",
            "The fresh clone booted and passed SSH, Peekaboo Bridge, and permission checks.",
        ),
        (_, Platform::Linux) => (
            "Ubuntu VM ready",
            "The fresh Linux clone passed SSH, GDM, local X11, D-Bus, AT-SPI, capture, and input checks.",
        ),
        (_, Platform::Windows) => (
            "Windows VM ready",
            "The fresh Fusion clone passed key-only OpenSSH, ARM64, VMware Tools, and active-console InteractiveToken bridge gates.",
        ),
    };
    run.event(title, description, Outcome::Pass)
}

pub fn up(run: &Run, state: &RunState, startup: Startup) -> Result<()> {
    run.check_startup(state)?;
    let target = state.checked_target()?;
    if let Some(video) = &state.video {
        if run.backend == Backend::Kvm
            || !matches!(video, video::Video::Requested {})
            || state.secret_bearing()?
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
    run.edit(|state| state.start_requested_at = Some(now()))?;
    lock::acquire(run)?;
    let start = || -> Result<()> {
        check_interrupted()?;
        // Each adapter verifies its template under the same reservation it
        // uses for the clone. No adapter publishes a running guest itself.
        let launch = match target.backend {
            Backend::Tart => tart::up,
            Backend::Fusion => fusion::up,
            Backend::Kvm => kvm::up,
        };
        launch(run, startup)?;
        check_interrupted()?;
        if state.video.is_some() {
            video::start(run)?;
        }
        check_interrupted()?;
        let ip = run
            .state()?
            .ip
            .ok_or_else(|| Error::blocked("guest address is missing"))?;
        writeln!(
            io::stdout(),
            "RUN_ID={}\nVM_NAME={}\nIP={ip}\nRESULT_DIR={}",
            run.id,
            run.identity.vm,
            run.results()?.display()
        )?;
        Ok(())
    };
    if let Err(failure) = start() {
        if run.state()?.status() == Status::Created {
            lock::release(run)?;
        } else {
            // Optional diagnostics must never prevent an attempted teardown.
            let reason = &failure.message;
            let _ = atomic_write(
                &run.recovery_dir().join("blocked.txt"),
                format!("{reason}\n").as_bytes(),
            );
            let _ = run.modify(|state| state.block_start(reason.clone()));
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
        && (state.unconfirmed_credential()
            || (state.secret_bearing()? && !state.secret_cleanup_safe()))
    {
        return Err(Error::blocked(
            "cannot retain a VM with unverified credential cleanup. Retry cleanup without --keep-on-failure",
        ));
    }
    let owned = lock::owns(run)?;
    if matches!(state.status(), Status::Created | Status::Deleted) {
        return confirm_absence(run, &state, owned, keep);
    }
    if !owned {
        lock::acquire(run)?;
    }

    // Retire the SSH endpoint before shutting down the recorder or guest.
    run.modify(RunState::stop)?;
    if let Err(e) = video::shutdown(run, &state) {
        let _ = writeln!(io::stderr(), "BLOCKED: {e}. Continuing VM cleanup.");
    }
    if let Err(e) = stop_guest(run, keep) {
        finish(run, Status::CleanupFailed)?;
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
    finish(run, if keep { Status::Kept } else { Status::Deleted })?;
    lock::release(run)?;
    if keep {
        run.event(
            "VM retained",
            "The disposable VM was stopped and retained because keep-on-failure was explicitly requested.",
            Outcome::Skipped,
        )
    } else {
        run.event(
            "VM deleted",
            "The disposable VM was stopped and deleted.",
            Outcome::Pass,
        )
    }
}

fn finish(run: &Run, status: Status) -> Result<()> {
    run.modify(|state| state.finish(status))
}

/// A refused start or an already deleted guest conveys no authority to
/// remove a matching destination, even when its old lock still exists.
fn confirm_absence(run: &Run, state: &RunState, owned: bool, keep: bool) -> Result<()> {
    let preflight = state.status() == Status::Created;
    let absent = match run.backend {
        Backend::Tart => tart::absent(run)?,
        Backend::Fusion => fusion::absent(run)?,
        Backend::Kvm if preflight => {
            if owned {
                lock::release(run)?;
            }
            return Err(Error::blocked("no remote guest was acquired"));
        }
        // Only the worker can confirm deletion for an existing owner token.
        Backend::Kvm => {
            kvm::down(run, false)?;
            true
        }
    };
    if !absent || keep {
        if owned && preflight && state.start_requested_at.is_some() {
            lock::release(run)?;
        }
        return Err(Error::blocked(
            "this run does not own the recorded destination",
        ));
    }
    if preflight {
        finish(run, Status::Deleted)?;
    }
    if owned {
        lock::release(run)?;
    }
    if preflight {
        run.event(
            "No guest present",
            "Startup never completed. The recorded destination is absent.",
            Outcome::Skipped,
        )?;
    }
    Ok(())
}

fn stop_guest(run: &Run, keep: bool) -> Result<()> {
    lock::require_owner(run)?;
    match run.backend {
        Backend::Tart => tart::down(run, keep),
        Backend::Fusion => fusion::down(run, keep),
        Backend::Kvm => kvm::down(run, keep),
    }
}

//! Drain SSH pipes concurrently: a child can fill either output pipe before
//! it reads stdin. Keep the whole process group cancellable until EOF.
use crate::{Error, Result, check_interrupted};
use rustix::process::{Pid, Signal, kill_process_group};
use std::cell::Cell;
use std::io::{IsTerminal, Read, Write};
use std::os::unix::process::CommandExt;
use std::process::{Child, ChildStdout, Command, ExitStatus, Output, Stdio};
use std::sync::mpsc::{self, Receiver, RecvTimeoutError};
use std::thread;
use std::time::{Duration, Instant};

thread_local! {
    static DEADLINE: Cell<Option<Instant>> = const { Cell::new(None) };
}

/// Bound a sequence of synchronous transfers, including any nested lease
/// refreshes. Each invocation gets only the time left in the original budget.
pub(crate) fn with_timeout<T>(limit: Duration, action: impl FnOnce() -> Result<T>) -> Result<T> {
    struct Restore(Option<Instant>);
    impl Drop for Restore {
        fn drop(&mut self) {
            DEADLINE.set(self.0);
        }
    }
    let previous = DEADLINE.get();
    let _restore = Restore(previous);
    let end = Instant::now() + limit;
    DEADLINE.set(Some(previous.map_or(end, |old| old.min(end))));
    action()
}

enum Mode<'a> {
    Foreground,
    Redirected(Option<&'a [u8]>),
}

/// An unresponsive inventory cannot prove that a guest is absent. Only
/// bound read-only queries here. Clone and power mutations inherit the run
/// lock and must retain it even if the controller is interrupted.
pub(crate) fn vm_probe(cfg: &crate::Config, command: &mut Command) -> Result<Output> {
    let limit = Duration::from_secs(cfg.vm_timeout().unwrap_or(30));
    exchange(command, None, Some(limit)).map_err(|error| {
        if error.code == 124 {
            Error::blocked("hypervisor query timed out")
        } else {
            error
        }
    })
}

pub(crate) fn exchange(
    command: &mut Command,
    input: Option<&[u8]>,
    timeout: Option<Duration>,
) -> Result<Output> {
    command.stdout(Stdio::piped()).stderr(Stdio::piped());
    let mut stdout = Vec::new();
    let (status, stderr) = execute(command, Mode::Redirected(input), timeout, |mut out| {
        out.read_to_end(&mut stdout)?;
        Ok(())
    })?;
    Ok(Output {
        status,
        stdout,
        stderr,
    })
}

// Diagnostics go to private files and secure field output goes to /dev/null.
// The caller sets both destinations before starting the process.
pub(crate) fn status(
    command: &mut Command,
    input: Option<&[u8]>,
    timeout: Duration,
) -> Result<ExitStatus> {
    execute(command, Mode::Redirected(input), Some(timeout), |_| Ok(())).map(|(status, _)| status)
}

pub(crate) fn foreground(command: &mut Command) -> Result<ExitStatus> {
    execute(command, Mode::Foreground, None, |_| Ok(())).map(|(status, _)| status)
}

// Keychain output needs a bounded reader that owns the only credential buffer.
pub(crate) fn read_stdout<T: Send>(
    command: &mut Command,
    read: impl FnOnce(ChildStdout) -> Result<T> + Send,
) -> Result<(ExitStatus, T)> {
    let mut value = None;
    command.stdout(Stdio::piped());
    let (status, _) = execute(command, Mode::Redirected(None), None, |out| {
        value = Some(read(out)?);
        Ok(())
    })?;
    Ok((status, value.expect("piped stdout was read")))
}

fn execute(
    command: &mut Command,
    mode: Mode<'_>,
    timeout: Option<Duration>,
    read: impl FnOnce(ChildStdout) -> Result<()> + Send,
) -> Result<(ExitStatus, Vec<u8>)> {
    check_interrupted()?;
    let timeout = match DEADLINE.get() {
        Some(end) => {
            let remaining = end.saturating_duration_since(Instant::now());
            Some(timeout.map_or(remaining, |t| t.min(remaining)))
        }
        None => timeout,
    };
    if timeout == Some(Duration::ZERO) {
        return Err(Error::new(124, "guest command timed out"));
    }
    // Interactive SSH must remain in the terminal's foreground group to
    // read stdin. With pipes we can own the group, including any proxy.
    let (stdin, owns_group, input) = match mode {
        Mode::Foreground => (Stdio::inherit(), !std::io::stdin().is_terminal(), None),
        Mode::Redirected(None) => (Stdio::null(), true, None),
        Mode::Redirected(Some(bytes)) => (Stdio::piped(), true, Some(bytes)),
    };
    command.stdin(stdin);
    if owns_group {
        command.process_group(0);
    }
    let start = Instant::now();
    let mut stderr = Vec::new();
    let status = thread::scope(|scope| {
        // This guard drops before joining the threads, including when a
        // thread could not be created and the child is waiting on a pipe.
        let mut guard = ChildGuard {
            child: command.spawn()?,
            owns_group,
            reaped: false,
        };
        let (done, completion) = mpsc::channel();
        let mut pending = 0;
        if let Some(out) = guard.child.stdout.take() {
            let tx = done.clone();
            thread::Builder::new().spawn_scoped(scope, move || {
                let _ = tx.send(read(out));
            })?;
            pending += 1;
        }
        if let Some(mut err) = guard.child.stderr.take() {
            let buffer = &mut stderr;
            let tx = done.clone();
            thread::Builder::new().spawn_scoped(scope, move || {
                let _ = tx.send(err.read_to_end(buffer).map(drop).map_err(Error::from));
            })?;
            pending += 1;
        }
        if let Some(bytes) = input {
            let mut pipe = guard.child.stdin.take().expect("piped stdin");
            let tx = done.clone();
            thread::Builder::new().spawn_scoped(scope, move || {
                let _ = tx.send(pipe.write_all(bytes).map_err(Error::from));
            })?;
            pending += 1;
        }
        drop(done);
        guard.wait(&completion, pending, start, timeout)
    })?;
    Ok((status, stderr))
}

struct ChildGuard {
    child: Child,
    owns_group: bool,
    reaped: bool,
}

impl Drop for ChildGuard {
    fn drop(&mut self) {
        if !self.reaped {
            if self.owns_group {
                // process_group(0) made this child the leader. Terminate proxy
                // processes too, while the unreaped PID still belongs to us.
                let _ = kill_process_group(Pid::from_child(&self.child), Signal::KILL);
            } else {
                let _ = self.child.kill();
            }
            let _ = self.child.wait();
        }
    }
}

impl ChildGuard {
    fn wait(
        &mut self,
        completion: &Receiver<Result<()>>,
        mut pending: usize,
        start: Instant,
        timeout: Option<Duration>,
    ) -> Result<ExitStatus> {
        let mut poll = Duration::from_millis(1);
        loop {
            check_interrupted()?;
            let mut pause = Duration::from_millis(100);
            if let Some(limit) = timeout {
                pause = pause.min(limit.saturating_sub(start.elapsed()));
                if pause.is_zero() {
                    return Err(Error::new(124, "guest command timed out"));
                }
            }
            // Keep the leader unreaped until all pipes have closed. A shell
            // can exit while its child still has one of the writers open.
            if pending > 0 {
                match completion.recv_timeout(pause) {
                    Ok(result) => {
                        result?;
                        pending -= 1;
                    }
                    Err(RecvTimeoutError::Disconnected) => {
                        return Err(Error::blocked("child stream closed unexpectedly"));
                    }
                    Err(RecvTimeoutError::Timeout) => (),
                }
            } else {
                match self.child.try_wait() {
                    Ok(Some(status)) => {
                        self.reaped = true;
                        return Ok(status);
                    }
                    Err(e) => {
                        self.reaped = e.raw_os_error() == Some(libc::ECHILD);
                        return Err(e.into());
                    }
                    Ok(None) => {
                        thread::sleep(pause.min(poll));
                        poll = (poll * 2).min(Duration::from_millis(16));
                    }
                }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn nested_timeouts_can_only_shorten_the_budget_and_restore_it_on_error() {
        let result = with_timeout(Duration::ZERO, || {
            let outer = DEADLINE.get();
            let nested = with_timeout(Duration::from_secs(30), || {
                assert_eq!(DEADLINE.get(), outer);
                exchange(&mut Command::new("/usr/bin/true"), None, None)
            });
            assert_eq!(DEADLINE.get(), outer);
            nested
        });
        assert_eq!(result.unwrap_err().code, 124);
        assert_eq!(DEADLINE.get(), None);
    }

    #[test]
    fn large_streams_and_input_are_drained_independently() {
        let input = vec![b'x'; 65_536];
        let output = exchange(
            Command::new("/bin/sh").args([
                "-c",
                "dd if=/dev/zero bs=65536 count=2 >&2 2>/dev/null; cat; exit 17",
            ]),
            Some(&input),
            Some(Duration::from_secs(5)),
        )
        .unwrap();
        assert_eq!(output.stdout, input);
        assert_eq!(output.stderr.len(), 131_072);
        assert_eq!(output.status.code(), Some(17));
    }

    #[test]
    fn timeout_also_covers_writers_left_by_an_exited_child() {
        let start = Instant::now();
        let err = exchange(
            Command::new("/bin/sh").args(["-c", "sleep 15 & exit 0"]),
            None,
            Some(Duration::from_millis(100)),
        )
        .unwrap_err();
        assert_eq!(err.code, 124);
        assert!(start.elapsed() < Duration::from_secs(5));
    }

    #[test]
    fn an_expired_deadline_does_not_launch_a_command() {
        let err = exchange(
            &mut Command::new("/no-such-exuvia-command"),
            None,
            Some(Duration::ZERO),
        )
        .unwrap_err();
        assert_eq!(err.code, 124);
    }

    #[test]
    fn rejecting_a_stream_stops_the_process_group() {
        let start = Instant::now();
        let err = read_stdout(
            Command::new("/bin/sh").args(["-c", "printf x; sleep 15"]),
            |mut out| {
                let mut first = [0];
                out.read_exact(&mut first)?;
                Err::<(), _>(Error::blocked("rejected value"))
            },
        )
        .unwrap_err();
        assert_eq!(err.message, "rejected value");
        assert!(start.elapsed() < Duration::from_secs(5));
    }

    #[test]
    fn bounded_and_file_readers_keep_the_real_exit_status() {
        let (code, first) = read_stdout(
            Command::new("/bin/sh").args(["-c", "printf x; exit 23"]),
            |mut out| {
                let mut bytes = [0];
                out.read_exact(&mut bytes)?;
                Ok(bytes)
            },
        )
        .unwrap();
        assert_eq!(first, *b"x");
        assert_eq!(code.code(), Some(23));
        assert_eq!(
            status(
                Command::new("/bin/sh").args(["-c", "read line && exit 42"]),
                Some(b"fixture\n"),
                Duration::from_secs(5)
            )
            .unwrap()
            .code(),
            Some(42)
        );
    }
}

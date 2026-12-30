//! Drain SSH pipes concurrently: a child can fill either output pipe before
//! it reads stdin. Keep the whole process group cancellable until EOF.
use crate::{Error, Result, check_interrupted};
use rustix::event::{PollFd, PollFlags, Timespec, poll};
use rustix::fs::{OFlags, fcntl_getfl, fcntl_setfl};
use rustix::process::{Pid, Signal, WaitId, WaitIdOptions, kill_process_group, waitid};
use std::cell::Cell;
use std::io::{self, IsTerminal, Read, Write};
use std::os::fd::AsFd;
use std::os::unix::process::CommandExt;
use std::process::{Child, Command, ExitStatus, Output, Stdio};
use std::sync::atomic::{AtomicBool, Ordering};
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

pub(crate) fn remaining_timeout() -> Option<Duration> {
    DEADLINE
        .get()
        .map(|end| end.saturating_duration_since(Instant::now()))
}

enum Completion {
    Stream(Result<()>),
    Exit(io::Result<()>),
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
    let (status, stderr) = execute(command, Mode::Redirected(input), timeout, |out| {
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
    read: impl FnOnce(&mut dyn Read) -> Result<T> + Send,
) -> Result<(ExitStatus, T)> {
    let mut value = None;
    command.stdout(Stdio::piped());
    let (status, _) = execute(command, Mode::Redirected(None), None, |out| {
        value = Some(read(out)?);
        Ok(())
    })?;
    Ok((status, value.expect("piped stdout was read")))
}

// A detached descendant may keep any of the three pipes open after the
// process group dies. Stop each pump independently of the remote end.
struct Pipe<'a, T> {
    inner: T,
    cancelled: &'a AtomicBool,
}

impl<'a, T: AsFd> Pipe<'a, T> {
    fn new(inner: T, cancelled: &'a AtomicBool) -> io::Result<Self> {
        fcntl_setfl(&inner, fcntl_getfl(&inner)? | OFlags::NONBLOCK)?;
        Ok(Self { inner, cancelled })
    }

    fn transfer(
        &mut self,
        events: PollFlags,
        mut operation: impl FnMut(&mut T) -> io::Result<usize>,
    ) -> io::Result<usize> {
        let pause = Timespec {
            tv_sec: 0,
            tv_nsec: 50_000_000,
        };
        while !self.cancelled.load(Ordering::Relaxed) {
            match operation(&mut self.inner) {
                Err(e) if e.kind() == io::ErrorKind::WouldBlock => {
                    let mut fds = [PollFd::new(&self.inner, events)];
                    match poll(&mut fds, Some(&pause)) {
                        Ok(_) | Err(rustix::io::Errno::INTR) => (),
                        Err(error) => return Err(error.into()),
                    }
                }
                other => return other,
            }
        }
        Err(io::Error::other("child stream cancelled"))
    }
}

impl<T: AsFd + Read> Read for Pipe<'_, T> {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        self.transfer(PollFlags::IN, |pipe| pipe.read(buf))
    }
}

impl<T: AsFd + Write> Write for Pipe<'_, T> {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        self.transfer(PollFlags::OUT, |pipe| pipe.write(buf))
    }
    fn flush(&mut self) -> io::Result<()> {
        self.inner.flush()
    }
}

fn execute(
    command: &mut Command,
    mode: Mode<'_>,
    timeout: Option<Duration>,
    read: impl FnOnce(&mut dyn Read) -> Result<()> + Send,
) -> Result<(ExitStatus, Vec<u8>)> {
    check_interrupted()?;
    let timeout = match remaining_timeout() {
        Some(remaining) => Some(timeout.map_or(remaining, |t| t.min(remaining))),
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
    let cancelled = AtomicBool::new(false);
    let status = thread::scope(|scope| {
        // This guard drops before joining the threads, including when a
        // thread could not be created and the child is waiting on a pipe.
        let mut guard = ChildGuard {
            child: command.spawn()?,
            observer: None,
            owns_group,
            reaped: false,
            cancelled: &cancelled,
        };
        let (done, completion) = mpsc::channel();
        let mut pending = 1; // One exit notification plus each independent stream.
        if let Some(out) = guard.child.stdout.take() {
            let mut out = Pipe::new(out, &cancelled)?;
            let tx = done.clone();
            thread::Builder::new().spawn_scoped(scope, move || {
                let _ = tx.send(Completion::Stream(read(&mut out)));
            })?;
            pending += 1;
        }

        if let Some(bytes) = input {
            let mut pipe = Pipe::new(guard.child.stdin.take().expect("piped stdin"), &cancelled)?;
            let tx = done.clone();
            thread::Builder::new().spawn_scoped(scope, move || {
                let _ = tx.send(Completion::Stream(
                    pipe.write_all(bytes).map_err(Error::from),
                ));
            })?;
            pending += 1;
        }
        // The stderr pump can wait for exit once it reaches EOF. File-backed
        // commands also need an immediate wakeup when their child exits.
        let err = guard
            .child
            .stderr
            .take()
            .map(|fd| Pipe::new(fd, &cancelled))
            .transpose()?;
        let buffer = &mut stderr;
        let pid = Pid::from_child(&guard.child);
        guard.observer = Some(thread::Builder::new().spawn_scoped(scope, move || {
            let result = observe_exit(pid, err, buffer);
            let _ = done.send(Completion::Exit(result));
        })?);
        guard.wait(&completion, pending, start, timeout)
    })?;
    Ok((status, stderr))
}

// Observe exit without reaping: an exited leader can have a live descendant
// holding one of our pipes. The group must remain ours until the last EOF.
fn observe_exit(pid: Pid, stderr: Option<impl Read>, buffer: &mut Vec<u8>) -> io::Result<()> {
    if let Some(mut stream) = stderr {
        stream.read_to_end(buffer)?;
    }
    let options = WaitIdOptions::EXITED | WaitIdOptions::NOWAIT;
    rustix::io::retry_on_intr(|| waitid(WaitId::Pid(pid), options))?
        .map(drop)
        .ok_or_else(|| io::Error::other("missing child exit status"))
}

struct ChildGuard<'a> {
    observer: Option<thread::ScopedJoinHandle<'a, ()>>,
    child: Child,
    owns_group: bool,
    reaped: bool,
    cancelled: &'a AtomicBool,
}

impl Drop for ChildGuard<'_> {
    fn drop(&mut self) {
        self.cancelled.store(true, Ordering::Relaxed);
        if !self.reaped {
            if self.owns_group {
                // process_group(0) made this child the leader. Terminate proxy
                // processes too, while the unreaped PID still belongs to us.
                let _ = kill_process_group(Pid::from_child(&self.child), Signal::KILL);
            }
            // A proxy can move itself out of its original group. Always
            // terminate the leader before joining its blocking exit observer.
            let _ = self.child.kill();
            // No observer may be waiting on this PID once it can be reused.
            if let Some(worker) = self.observer.take() {
                let _ = worker.join();
            }
            let _ = self.child.wait();
        }
    }
}

impl ChildGuard<'_> {
    fn wait(
        &mut self,
        completion: &Receiver<Completion>,
        mut pending: usize,
        start: Instant,
        timeout: Option<Duration>,
    ) -> Result<ExitStatus> {
        loop {
            check_interrupted()?;
            let mut pause = Duration::from_millis(100);
            if let Some(limit) = timeout {
                pause = pause.min(limit.saturating_sub(start.elapsed()));
                if pause.is_zero() {
                    return Err(Error::new(124, "guest command timed out"));
                }
            }
            if pending == 0 {
                break;
            }
            match completion.recv_timeout(pause) {
                Ok(Completion::Stream(result)) => result?,
                Ok(Completion::Exit(Ok(()))) => (),
                Ok(Completion::Exit(Err(e))) => {
                    self.reaped = e.raw_os_error() == Some(libc::ECHILD);
                    return Err(e.into());
                }
                Err(RecvTimeoutError::Disconnected) => {
                    return Err(Error::blocked("child stream closed unexpectedly"));
                }
                Err(RecvTimeoutError::Timeout) => continue,
            }
            pending -= 1;
        }
        let status = self.child.wait();
        self.reaped = status.is_ok()
            || status
                .as_ref()
                .is_err_and(|e| e.raw_os_error() == Some(libc::ECHILD));
        Ok(status?)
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
    fn observing_an_exit_preserves_ownership_until_the_final_wait() {
        let mut child = Command::new("/usr/bin/true").spawn().unwrap();
        let pid = Pid::from_child(&child);
        observe_exit(pid, None::<io::Empty>, &mut Vec::new()).unwrap();
        assert!(child.wait().unwrap().success());
    }

    #[test]
    fn a_detached_descendant_cannot_hold_any_pipe_past_the_deadline() {
        let dir = tempfile::tempdir().unwrap();
        let ready = dir.path().join("detached");
        // The helper inherits both output streams and a large, unread stdin.
        // Leave the process group, then hold all three until the test ends.
        let helper = r#"
import os, sys, time
if os.fork() == 0:
    os.setsid()
    open(sys.argv[1], 'w').close()
    for _ in range(500):
        if not os.path.exists(sys.argv[1]):
            break
        time.sleep(0.01)
"#;
        let start = Instant::now();
        let error = exchange(
            Command::new("python3").args(["-c", helper]).arg(&ready),
            Some(&vec![0; 1_048_576]),
            Some(Duration::from_secs(1)),
        )
        .unwrap_err();
        assert!(ready.is_file());
        assert_eq!(error.code, 124);
        assert!(start.elapsed() < Duration::from_secs(3));
    }

    #[test]
    fn closing_both_output_pipes_does_not_hide_the_termination_signal() {
        use std::os::unix::process::ExitStatusExt;
        let output = exchange(
            Command::new("/bin/sh").args(["-c", "exec 1>&- 2>&-; kill -KILL $$"]),
            None,
            Some(Duration::from_secs(5)),
        )
        .unwrap();
        assert_eq!(output.status.signal(), Some(libc::SIGKILL));
    }

    #[test]
    fn a_wait_without_pipes_cancels_the_leader_even_if_it_changes_groups() {
        let dir = tempfile::tempdir().unwrap();
        let marker = dir.path().join("moved");
        let helper = r#"
import os, sys, time
os.setpgid(0, os.getpgid(os.getppid()))
open(sys.argv[1], 'w').close()
time.sleep(10)
"#;
        let start = Instant::now();
        let error = status(
            Command::new("python3")
                .args(["-IS", "-c", helper])
                .arg(&marker),
            None,
            Duration::from_secs(1),
        )
        .unwrap_err();
        assert!(marker.is_file());
        assert_eq!(error.code, 124);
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
            |out| {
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
            |out| {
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

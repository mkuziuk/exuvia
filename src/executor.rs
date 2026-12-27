//! One launch owns one private output directory and one Codex process. Status
//! inspects local records only. Neither path claims the executor's guest.
mod launch;
mod status;
mod verify;

use std::{
    env,
    fs::{self, File},
    io::{self, Read, Write},
    os::unix::process::{CommandExt, ExitStatusExt},
    path::{Path, PathBuf},
    process::{self, Command},
};

use crate::{
    Error, Platform, Result, Timestamp, json, now, regular_file, safe_name, sha256, write_json,
};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

#[derive(clap::Args)]
pub struct Options {
    #[command(subcommand)]
    action: Action,
}

#[derive(clap::Subcommand)]
enum Action {
    /// Run one trusted desktop test with Codex
    Launch(Box<launch::Options>),
    /// Read local progress and the verified verdict
    Status(status::Options),
    #[command(name = "__worker", hide = true)]
    Worker,
}

#[derive(Serialize, Deserialize)]
struct Launch {
    created_at: Timestamp,
    repo: PathBuf,
    platform: Platform,
    mode: String,
    run_id: String,
    linux_x64: bool,
    record_video: bool,
    state_dir: PathBuf,
    protocol: PathBuf,
    artifact: PathBuf,
    harness: PathBuf,
    model: String,
    reasoning: String,
    argv: Vec<String>,
    output_dir: PathBuf,
}

#[derive(Serialize)]
struct Plan {
    #[serde(flatten)]
    launch: Launch,
    prompt: String,
    generated_protocol: Option<String>,
}

fn expand_user(path: &Path) -> PathBuf {
    if let Ok(rest) = path.strip_prefix("~")
        && let Some(home) = env::home_dir()
    {
        return home.join(rest);
    }
    path.to_owned()
}

// Hash precisely the bytes parsed. Duplicate fields anywhere in a receipt
// make it impossible to tell which version the executor actually verified.
fn read_record(path: &Path) -> Result<(Value, String)> {
    let mut bytes = vec![];
    regular_file(path)?.read_to_end(&mut bytes)?;
    let value = json::parse(&bytes)?;
    if !value.is_object() {
        return Err(Error::blocked("expected a JSON record"));
    }
    Ok((value, sha256(&bytes)))
}

fn read_launch(directory: &Path) -> Result<Launch> {
    let (data, _) = read_record(&directory.join("launch.json"))?;
    let request: Launch = serde_json::from_value(data)?;
    if !safe_name(&request.run_id, 128)
        || !request.state_dir.is_absolute()
        || !request.output_dir.is_absolute()
        || request.output_dir.canonicalize()? != directory
        || !request.repo.is_absolute()
        || !request.artifact.is_absolute()
        || request.linux_x64 && request.platform != Platform::Linux
    {
        return Err(Error::blocked("invalid executor launch record"));
    }
    Ok(request)
}

// Neither the detached worker nor Codex should inherit a caller's extra
// pipes, lock files or sockets. Mark them before creating child stdio so
// no descriptor handling is needed between fork and exec.
fn isolate_descriptors() -> io::Result<()> {
    for entry in fs::read_dir("/dev/fd")? {
        let name = entry?.file_name();
        let Some(fd @ 3..) = name.to_str().and_then(|s| s.parse::<i32>().ok()) else {
            continue;
        };
        // SAFETY: F_SETFD takes an integer flag, never a pointer. No file
        // is closed or borrowed, and the launcher is single-threaded here.
        if unsafe { libc::fcntl(fd, libc::F_SETFD, libc::FD_CLOEXEC) } == -1 {
            return Err(io::Error::last_os_error());
        }
    }
    Ok(())
}

impl Options {
    pub fn execute(self) -> Result<()> {
        match self.action {
            Action::Launch(options) => {
                let plan = options.plan().map_err(|e| Error::blocked(e.message))?;
                if options.dry_run {
                    writeln!(io::stdout(), "{}", serde_json::to_string_pretty(&plan)?)?;
                    return Ok(());
                }
                plan.start(options.foreground)
            }
            Action::Status(options) => options.execute(),
            Action::Worker => {
                // Only the launcher's private pipe supplies the command. Never
                // execute an argv recovered from an old output directory.
                let launch: Launch = serde_json::from_reader(io::stdin().lock())?;
                launch.worker()
            }
        }
    }
}

impl Plan {
    fn start(self, foreground: bool) -> Result<()> {
        isolate_descriptors()?;
        let launch = self.launch;
        let dir = &launch.output_dir;
        // The controller sets umask 077 before parsing arguments. Claim the
        // final path exclusively, including when another launch raced preview.
        fs::create_dir_all(
            dir.parent()
                .ok_or_else(|| Error::blocked("invalid output path"))?,
        )?;
        fs::create_dir(dir)?;
        if let Some(text) = self.generated_protocol {
            File::create_new(&launch.protocol)?.write_all(text.as_bytes())?;
        }
        write_json(&dir.join("launch.json"), &launch)?;
        File::create_new(dir.join("prompt.txt"))?.write_all(self.prompt.as_bytes())?;
        let mut info = json!({
            "output_dir": dir, "model": launch.model, "reasoning": launch.reasoning,
        });
        if foreground {
            writeln!(io::stdout(), "{info}")?;
            io::stdout().flush()?;
            return launch.worker();
        }

        let log = File::create_new(dir.join("launcher.log"))?;
        let (input, writer) = io::pipe()?;
        let mut worker = Command::new(env::current_exe()?);
        worker
            .args(["executor", "__worker"])
            .stdin(input)
            .stdout(log.try_clone()?)
            .stderr(log);
        // The caller can tear down its process group as soon as launch exits.
        // Detach before spawn returns, without waiting for the worker to start.
        // SAFETY: setsid is async-signal-safe and the error conversion uses
        // only the raw OS error number. No allocation or locks after fork.
        unsafe {
            worker.pre_exec(|| {
                rustix::process::setsid()?;
                Ok(())
            });
        }
        let mut child = worker.spawn()?;
        let pid = child.id();
        let launcher = json!({"worker_pid": pid, "started_at": now()});
        // Publish the worker identity before allowing it to start Codex.
        let send = write_json(&dir.join("launcher.json"), &launcher)
            .and_then(|_| Ok(serde_json::to_writer(writer, &launch)?));
        if let Err(e) = send {
            let _ = child.wait();
            return Err(e);
        }
        info["worker_pid"] = json!(pid);
        writeln!(io::stdout(), "{info}")?;
        Ok(())
    }
}

impl Launch {
    fn worker(&self) -> Result<()> {
        let path = self.output_dir.join("process.json");
        let mut record = json!({"started_at": now(), "worker_pid": process::id()});
        write_json(&path, &record)?;
        let mut result = self.run_codex(&path, &mut record);
        if let Err(error) = &mut result {
            record["exit_code"] = json!(error.code);
            // Preserve subprocess's negative signal in the receipt and
            // the original launcher's eight-bit exit status for the shell.
            error.code = error.code.rem_euclid(256);
            if !error.message.is_empty() {
                record["error"] = json!(error.message);
            }
        }
        record["finished_at"] = json!(now());
        write_json(&path, &record)?;
        result
    }

    fn run_codex(&self, path: &Path, record: &mut Value) -> Result<()> {
        let dir = &self.output_dir;
        let (program, args) = self
            .argv
            .split_first()
            .ok_or_else(|| Error::blocked("missing Codex command"))?;
        let mut codex = Command::new(program)
            .args(args)
            .current_dir(&self.repo)
            .env("EXUVIA_HOME", &self.harness)
            .env("EXUVIA_STATE_DIR", &self.state_dir)
            .stdin(regular_file(&dir.join("prompt.txt"))?)
            .stdout(File::create_new(dir.join("codex.jsonl"))?)
            .stderr(File::create_new(dir.join("codex.err"))?)
            .spawn()?;
        record["codex_pid"] = json!(codex.id());
        let published = write_json(path, record);
        // Even a failed progress write must not abandon the running executor.
        let exit = codex.wait()?;
        published?;
        if !exit.success() {
            return Err(Error::new(
                exit.code().unwrap_or_else(|| -exit.signal().unwrap_or(1)),
                "",
            ));
        }
        let (data, digest) = read_record(&dir.join("result.json"))?;
        let verdict = verify::verdict(self, &data, verify::Mode::Completion)?;
        record["exit_code"] = json!(0);
        record["verdict"] = json!(verdict);
        record["result_sha256"] = json!(digest);
        Ok(())
    }
}

//! Public command surface. No run-scoped operation accepts a platform override.
use std::{
    io::{self, Write},
    os::unix::process::ExitStatusExt,
    path::{Path, PathBuf},
};

use chrono::Utc;
use clap::{Args, CommandFactory, Parser, Subcommand};
use uuid::Uuid;

use crate::{
    Backend, Config, Error, Outcome, Platform, Result, Run, Status, check_interrupted, collect,
    config, create, executor, lifecycle, lock, read_json, report, safe_name, secret, signals,
    template, timeline, transport, workflow,
};

#[derive(Parser)]
#[command(
    name = "exuvia",
    about = "Exuvia — disposable desktops for GUI testing",
    version
)]
struct Cli {
    #[command(subcommand)]
    command: Option<Command>,
}

#[derive(Subcommand)]
enum Command {
    /// Launch a Codex test or inspect its local progress and verified result
    Executor(Box<executor::Options>),
    /// Print the configured state directory without starting a guest
    StateDir,
    /// Check host tools and template readiness
    Doctor {
        #[arg(long)]
        host_only: bool,
        #[arg(long, conflicts_with_all = ["run_id", "linux_x64"])]
        all: bool,
        #[arg(long, conflicts_with = "linux_x64")]
        run_id: Option<String>,
        #[arg(long)]
        linux_x64: bool,
    },
    /// Reserve an isolated run and pin its execution target
    NewRun {
        #[arg(long, default_value = "macos")]
        platform: Platform,
        #[command(flatten)]
        options: NewRun,
    },
    /// Boot a clone, install a trusted artifact and launch the app
    Start(Artifact),
    /// Capture the guest desktop, target window and its accessibility tree
    Observe {
        #[arg(long)]
        run_id: String,
        #[arg(long)]
        name: String,
        #[arg(long, default_value = "", allow_hyphen_values = true)]
        app: String,
        #[arg(long, default_value = "", allow_hyphen_values = true)]
        window_title: String,
        #[arg(long, default_value = "")]
        window_id: String,
    },
    /// Collect diagnostics, prove cleanup and write the report
    Finish {
        #[command(flatten)]
        report: Report,
        #[command(flatten)]
        logs: Logs,
    },
    /// Inspect the last complete run state
    Status(RunArg),
    /// Boot and verify a fresh clone
    Up(RunArg),
    /// Run a guest command, preserving its exit code
    Exec {
        #[arg(long)]
        run_id: String,
        #[arg(last = true, required = true, num_args = 1..)]
        command: Vec<String>,
    },
    /// Send an action to the recorded guest's UI driver
    Ui {
        #[arg(long)]
        run_id: String,
        #[arg(long, value_parser = clap::value_parser!(u64).range(1..=999))]
        timeout: Option<u64>,
        #[arg(last = true, required = true, num_args = 1..)]
        command: Vec<String>,
    },
    /// Transfer a local file or directory to the guest
    Push {
        #[arg(long)]
        run_id: String,
        local: PathBuf,
        remote: String,
    },
    /// Fetch evidence to a new file or directory under this run’s results
    Pull {
        #[arg(long)]
        run_id: String,
        remote: String,
        result_relative: String,
    },
    /// Install a trusted application artifact
    Install(Artifact),
    /// Use a repository-scoped Keychain alias
    #[command(subcommand)]
    Secret(Secret),
    /// Collect diagnostics with credential-sensitive omissions
    Collect {
        #[arg(long)]
        run_id: String,
        #[command(flatten)]
        logs: Logs,
    },
    /// Record an inspected checkpoint or action
    #[command(subcommand)]
    Timeline(Timeline),
    /// Stop the recorded guest and verify deletion
    Down {
        #[arg(long)]
        run_id: String,
        #[arg(long)]
        keep_on_failure: bool,
    },
    /// Render evidence and record the verdict
    Report(Report),
    /// Recover an interrupted run through its recorded adapter
    Cleanup(RunArg),
    /// Prepare or verify a guest template
    Template(template::Options),
    // The Windows template builder consumes the same proofs as live runs.
    #[command(name = "__fusion", hide = true, subcommand)]
    FusionProbe(crate::fusion::Probe),
}

#[derive(Args)]
#[group(skip)]
pub struct NewRun {
    #[arg(long = "run-id", default_value = "")]
    pub id: String,
    #[arg(long, default_value = ".")]
    pub repo: PathBuf,
    /// Run amd64 DEBs or x86_64 AppImages with Rosetta on local Ubuntu ARM64
    #[arg(long)]
    pub linux_x64: bool,
    /// Record a silent guest display MP4. Credential entry discards it
    #[arg(long)]
    pub record_video: bool,
    #[arg(long, default_value_t = 900, value_parser = clap::value_parser!(u64).range(60..=3600))]
    pub lease_seconds: u64,
}

#[derive(Args)]
struct RunArg {
    #[arg(long)]
    run_id: String,
}

#[derive(Args)]
struct Artifact {
    #[arg(long)]
    run_id: String,
    #[arg(long)]
    artifact: PathBuf,
    #[arg(long, default_value = "", allow_hyphen_values = true)]
    app_name: String,
}

#[derive(Args)]
struct Logs {
    #[arg(long, default_value = "", allow_hyphen_values = true)]
    app: String,
    #[arg(long, default_value = "")]
    bundle_id: String,
}

#[derive(Args)]
struct Report {
    #[arg(long)]
    run_id: String,
    #[arg(long)]
    status: Outcome,
    #[arg(long, allow_hyphen_values = true, value_parser = clap::builder::NonEmptyStringValueParser::new())]
    summary: String,
    #[arg(long)]
    request_file: Option<PathBuf>,
    #[arg(long)]
    details_file: Option<PathBuf>,
}

#[derive(Subcommand)]
enum Timeline {
    Add {
        #[arg(long)]
        run_id: String,
        #[arg(long, allow_hyphen_values = true)]
        title: String,
        #[arg(long, allow_hyphen_values = true)]
        description: String,
        #[arg(long)]
        status: Outcome,
        /// Embed an observed desktop and link its exact window and accessibility tree
        #[arg(long, conflicts_with_all = ["screenshot", "accessibility"])]
        name: Option<String>,
        /// Embed a manually supplied guest screenshot as-is
        #[arg(long, default_value = "")]
        screenshot: String,
        #[arg(long, default_value = "")]
        accessibility: String,
    },
}

#[derive(Subcommand)]
enum Secret {
    Set(Alias),
    Check(Alias),
    Type {
        #[arg(long)]
        name: String,
        #[command(flatten)]
        field: Field,
    },
    Clear(Field),
}

#[derive(Args)]
struct Alias {
    #[arg(long, default_value = ".")]
    repo: PathBuf,
    #[arg(long)]
    name: String,
}

#[derive(Args)]
struct Field {
    #[arg(long)]
    run_id: String,
    #[arg(long)]
    app: String,
    #[arg(long)]
    snapshot: String,
    #[arg(long)]
    element_id: String,
}

fn repo_path(path: &Path) -> Result<PathBuf> {
    if !path.is_dir() {
        return Err(Error::usage(format!(
            "repository path does not exist: {}",
            path.display()
        )));
    }
    Ok(path.canonicalize()?)
}

impl Secret {
    fn execute(self, cfg: &Config) -> Result<()> {
        let (field, name) = match self {
            Self::Set(alias) => {
                secret::set(cfg, &repo_path(&alias.repo)?, &alias.name)?;
                writeln!(io::stdout(), "PRESENT")?;
                return Ok(());
            }
            Self::Check(alias) => {
                secret::check(cfg, &repo_path(&alias.repo)?, &alias.name).map_err(|e| {
                    if e.code == 2 {
                        e.with_stdout(b"BLOCKED\n".to_vec())
                    } else {
                        e
                    }
                })?;
                writeln!(io::stdout(), "PRESENT")?;
                return Ok(());
            }
            Self::Type { name, field } => (field, Some(name)),
            Self::Clear(field) => (field, None),
        };
        // A missing snapshot, even a missing result directory, must enter
        // the safety handler if the caller is trying to clear a field.
        let (run, state) = Run::for_secret(cfg, &field.run_id, name.is_none())?;
        secret::action(
            &run,
            &state,
            &field.app,
            &field.snapshot,
            &field.element_id,
            name.as_deref(),
        )
    }
}

impl Report {
    fn write(&self, run: &Run, state: &crate::state::RunState) -> Result<()> {
        report::report(
            run,
            state,
            self.status,
            &self.summary,
            self.request_file.as_deref(),
            self.details_file.as_deref(),
        )
    }

    fn finish(mut self, cfg: &Config, logs: Logs) -> Result<()> {
        let (run, stage) = Run::for_finish(cfg, &self.run_id)?;
        let mut problems = Vec::new();
        if !run.has_results() {
            problems.push("The evidence directory is unavailable or unsafe.");
        }
        if stage == Status::Running {
            if let Err(e) = collect::collect(&run, &logs.app, &logs.bundle_id) {
                let _ = writeln!(io::stderr(), "BLOCKED: {e}");
                problems.push("Collection failed.");
            } else if let Ok(result) = run.results() {
                // A disconnected console must not skip teardown.
                let _ = writeln!(io::stdout(), "{}", result.display());
            }
        }
        // Validate optional report paths only after teardown, even if a
        // collection command failed, timed out or was interrupted.
        match stage {
            Status::Created if !lock::owns(&run).unwrap_or(false) => {
                problems.push("Startup never acquired a guest. No VM was removed.")
            }
            Status::Deleted
                if matches!(lock::reserved(&cfg.state, run.platform, &run.id), Ok(false)) => {}
            _ => match lifecycle::down(&run, false) {
                Err(e) => {
                    let _ = writeln!(io::stderr(), "BLOCKED: {e}");
                    problems.push("Cleanup could not be proved.");
                }
                Ok(()) => {
                    let _ = writeln!(io::stdout(), "CLEANUP=deleted");
                }
            },
        }
        if check_interrupted().is_err() {
            problems.push("Finish was interrupted.");
        }
        if !problems.is_empty() {
            self.status = Outcome::Blocked;
            self.summary = format!("{} {}", problems.join(" "), self.summary);
        }
        if run.has_results() {
            self.write(&run, &run.state()?)?;
        } else {
            run.edit(|s| s.outcome = Some(Outcome::Blocked))?;
        }
        check_interrupted()?;
        if problems.is_empty() {
            Ok(())
        } else {
            Err(Error::blocked(problems.join(" ")))
        }
    }
}

fn down(cfg: &Config, id: &str, keep: bool) -> Result<()> {
    let run = Run::for_cleanup(cfg, id, keep)?;
    lifecycle::down(&run, keep)?;
    let status = if keep { "kept" } else { "deleted" };
    Ok(writeln!(io::stdout(), "CLEANUP={status}")?)
}

fn new_run(mut cfg: Config, platform: Platform, mut options: NewRun) -> Result<()> {
    if options.linux_x64 && platform != Platform::Linux {
        return Err(Error::usage("--linux-x64 requires --platform linux"));
    }
    let target = cfg.target(platform)?;
    target.check_translation(options.linux_x64)?;
    if options.record_video && target.backend == Backend::Kvm {
        return Err(Error::blocked(
            "--record-video requires a local execution target",
        ));
    }
    if target.backend == Backend::Fusion {
        cfg.validate_state_root()?;
    }
    options.repo = repo_path(&options.repo)?;
    if options.id.is_empty() {
        options.id = format!(
            "{}-{}",
            Utc::now().format("%Y%m%dT%H%M%SZ"),
            Uuid::new_v4().simple()
        );
    }
    if !safe_name(&options.id, 128) {
        return Err(Error::usage(
            "invalid run ID (expected 1–128 safe characters, starting with a letter or digit)",
        ));
    }
    if !safe_name(&cfg.ssh_user, 64) {
        return Err(Error::blocked("unsafe SSH user"));
    }
    cfg.prepare()?;
    create::new_run(&cfg, target, options)
}

fn doctor(
    cfg: &Config,
    id: Option<&str>,
    all: bool,
    linux_x64: bool,
    host_only: bool,
) -> Result<()> {
    if let Some(id) = id {
        let (run, state) = Run::operational(cfg, id)?;
        let target = state.checked_target()?;
        let message = lifecycle::doctor(cfg, &target, run.linux_x64, Some(&run), host_only)?;
        writeln!(io::stdout(), "{message}")?;
        return Ok(());
    }
    let platforms = if all {
        &[Platform::Macos, Platform::Linux, Platform::Windows][..]
    } else if linux_x64 {
        &[Platform::Linux]
    } else {
        &[Platform::Macos]
    };
    let mut failed = false;
    for &platform in platforms {
        if all {
            writeln!(io::stdout(), "[{platform}]")?;
            if let Some(owner) = lock::busy(&cfg.state, platform)? {
                writeln!(io::stdout(), "BUSY: {owner}")?;
            }
        }
        match cfg
            .target(platform)
            .and_then(|t| lifecycle::doctor(cfg, &t, linux_x64, None, host_only))
        {
            Ok(message) => writeln!(io::stdout(), "{message}")?,
            Err(e) if all => {
                let _ = writeln!(io::stderr(), "BLOCKED: {e}");
                failed = true;
            }
            Err(e) => return Err(e),
        }
    }
    if failed {
        return Err(Error::blocked(
            "one or more targets failed readiness checks",
        ));
    }
    Ok(())
}

pub fn run() -> Result<()> {
    let args = match Cli::try_parse() {
        Ok(args) => args,
        Err(e) if !e.use_stderr() => {
            e.print()?;
            return Ok(());
        }
        Err(_) if std::env::args_os().nth(1).is_some_and(|s| s == "secret") => {
            return Err(Error::usage(
                "invalid secret options. See exuvia secret --help",
            ));
        }
        Err(e) if std::env::args_os().nth(1).is_some_and(|s| s == "executor") => {
            return Err(Error::new(2, e.to_string().trim_end()));
        }
        Err(e) => return Err(Error::usage(e.to_string().trim_end())),
    };
    let Some(command) = args.command else {
        Cli::command().print_help()?;
        return Ok(());
    };
    // Executor status and detached workers use the saved launch paths. They
    // do not need today's configuration, VM access or controller signal hooks.
    if let Command::Executor(options) = command {
        return options.execute();
    }
    let home = config::checkout()?;
    if matches!(
        command,
        Command::NewRun { .. }
            | Command::Start(_)
            | Command::Up(_)
            | Command::Doctor { .. }
            | Command::Template(_)
    ) {
        config::check_pins(&home)?;
    }
    if let Command::FusionProbe(probe) = command {
        return probe.execute(&home);
    }
    let state = config::state_dir(&home)?;
    if matches!(command, Command::StateDir) {
        writeln!(io::stdout(), "{}", state.display())?;
        return Ok(());
    }
    let cfg = Config::load(home, state)?;
    if !matches!(command, Command::Template(_)) {
        signals::install()?;
    }
    command.execute(cfg)?;
    check_interrupted()
}

impl Command {
    fn execute(self, cfg: Config) -> Result<()> {
        let guest = |id: &str| Run::guest(&cfg, id).map(|(run, _)| run);
        match self {
            Self::StateDir | Self::FusionProbe(_) | Self::Executor(_) => unreachable!(),
            Self::NewRun { platform, options } => new_run(cfg, platform, options)?,
            Self::Doctor {
                host_only,
                all,
                run_id,
                linux_x64,
            } => doctor(&cfg, run_id.as_deref(), all, linux_x64, host_only)?,
            Self::Template(options) => template::execute(&cfg, options)?,
            Self::Status(arg) => {
                let file = Run::path(&cfg, &arg.run_id)?;
                writeln!(
                    io::stdout(),
                    "{}",
                    serde_json::to_string_pretty(&read_json(&file)?)?
                )?;
            }
            Self::Up(arg) => {
                let (run, state) = Run::operational(&cfg, &arg.run_id)?;
                lifecycle::up(&run, &state, lifecycle::Startup::Guest)?;
            }
            Self::Start(arg) => {
                let (run, state) = Run::operational(&cfg, &arg.run_id)?;
                workflow::start(&run, &state, &arg.artifact, &arg.app_name)?;
            }
            Self::Install(arg) => {
                let (run, state) = Run::guest(&cfg, &arg.run_id)?;
                let output = workflow::install(&run, &state, &arg.artifact, &arg.app_name)?;
                io::stdout().write_all(output.as_bytes())?;
            }
            Self::Exec { run_id, command } => {
                let run = guest(&run_id)?;
                let words: Vec<_> = command.iter().map(String::as_str).collect();
                let status = transport::foreground(&mut transport::command(&run, &words)?)?;
                if !status.success() {
                    return Err(Error::new(
                        status
                            .code()
                            .unwrap_or_else(|| 128 + status.signal().unwrap_or(1)),
                        "",
                    ));
                }
            }
            Self::Ui {
                run_id,
                timeout,
                command,
            } => {
                let words: Vec<_> = command.iter().map(String::as_str).collect();
                let timeout = match timeout {
                    Some(value) => value,
                    None => cfg.ui_timeout()?,
                };
                let output = workflow::ui(&guest(&run_id)?, timeout, &words)?;
                io::stdout().write_all(&output)?;
            }
            Self::Observe {
                run_id,
                name,
                app,
                window_title,
                window_id,
            } => {
                let (run, state) = Run::guest(&cfg, &run_id)?;
                let summary =
                    workflow::observe(&run, &state, &name, &app, &window_title, &window_id)?;
                writeln!(io::stdout(), "{summary}")?;
            }
            Self::Push {
                run_id,
                local,
                remote,
            } => transport::push(&guest(&run_id)?, &local, &remote)?,
            Self::Pull {
                run_id,
                remote,
                result_relative,
            } => {
                let run = guest(&run_id)?;
                let dest = transport::pull_evidence(&run, &remote, &result_relative)?;
                writeln!(io::stdout(), "{}", dest.display())?;
            }
            Self::Secret(action) => action.execute(&cfg)?,
            Self::Collect { run_id, logs } => {
                let run = guest(&run_id)?;
                collect::collect(&run, &logs.app, &logs.bundle_id)?;
                writeln!(io::stdout(), "{}", run.results()?.display())?;
            }
            Self::Timeline(Timeline::Add {
                run_id,
                title,
                description,
                status,
                name,
                screenshot,
                accessibility,
            }) => {
                let (run, state) = Run::open(&cfg, &run_id)?;
                let evidence = match name {
                    Some(name) => timeline::Evidence::checkpoint(&run, &state, &name)?,
                    None => timeline::Evidence {
                        screenshot,
                        accessibility,
                        ..Default::default()
                    },
                };
                timeline::add(
                    &run.id,
                    run.results()?,
                    &title,
                    &description,
                    status,
                    evidence,
                )?;
                writeln!(io::stdout(), "{}/timeline.md", run.results()?.display())?;
            }
            Self::Report(report) => {
                let (run, state) = Run::open(&cfg, &report.run_id)
                    .map_err(|e| Error::failed(format!("failed to prepare report: {e}")))?;
                report.write(&run, &state)?;
            }
            Self::Finish { report, logs } => report.finish(&cfg, logs)?,
            Self::Down {
                run_id,
                keep_on_failure,
            } => down(&cfg, &run_id, keep_on_failure)?,
            Self::Cleanup(arg) => down(&cfg, &arg.run_id, false)?,
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn cli_is_consistent() {
        Cli::command().debug_assert();
    }
}

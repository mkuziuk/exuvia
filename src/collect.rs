//! Independent, read-only diagnostics can overlap locally. Every remote
//! operation may renew a shared KVM lease, so those reads stay serial.
use crate::{
    Backend, Error, Outcome, Platform, Result, Run, check_interrupted, evidence::Directory, linux,
    now, safe_relative, transport, windows,
};
use std::fs::{self, File};
use std::io::{self, Write};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::thread;
use std::time::Duration;

/// The same policy runs before credential delivery and on later collection.
/// Never follow a guest-provided link when removing previous diagnostics.
pub fn purge(run: &Run) -> Result<()> {
    let files: &[&str] = match run.platform {
        Platform::Macos => &[
            "logs/app-unified.log",
            "logs/recent-crashes.txt",
            "logs/processes.txt",
        ],
        Platform::Linux => &[
            "logs/processes.txt",
            "logs/system-journal.txt",
            "logs/user-journal.txt",
            "logs/coredumps.txt",
            "logs/xsession-errors.txt",
            "logs/app-unit.log",
        ],
        Platform::Windows => &[
            "logs/windows-application-events.json",
            "logs/windows-error-reporting.json",
            "logs/windows-application-events.stderr.log",
            "logs/windows-error-reporting.stderr.log",
            "logs/app-events.json",
            "logs/process-command-lines.json",
            "install/msiexec.log",
        ],
    };
    for file in files {
        if let Err(e) = fs::remove_file(safe_relative(run.results()?, file)?)
            && e.kind() != io::ErrorKind::NotFound
        {
            return Err(e.into());
        }
    }
    let crashes = safe_relative(run.results()?, "crashes")?;
    if crashes.try_exists()? {
        fs::remove_dir_all(crashes)?;
    }
    Ok(())
}

impl Directory<'_> {
    fn pull(&self, stage: &Self, remote: &str, name: &str, required: bool) -> Result<()> {
        let pending = stage.temporary_file("")?;
        transport::pull(self.run, remote, &pending.path()?)?;
        if required && pending.file.metadata()?.len() == 0 {
            return Err(Error::blocked(
                "guest diagnostic archive was not transferred",
            ));
        }
        self.replace(pending, name)
    }
}

pub fn msi_log(run: &Run, remote: &str) -> Result<()> {
    // A hard kill can leave a partial installer log. Purge removes this
    // staging tree as well as the published log before credential lookup.
    Directory::open(run, "install")?.pull(
        &Directory::open(run, "crashes")?,
        remote,
        "msiexec.log",
        false,
    )
}

pub fn collect(run: &Run, app: &str, bundle_id: &str) -> Result<()> {
    // Invalidate prior success before even preparing the destination. A
    // later report must see a failed retry or an interrupted collection.
    run.edit(|s| {
        s.collect_start_at = Some(now());
        s.collected_at = None;
    })?;
    check_interrupted()?;
    let state = run.state()?;
    run.check_guest(&state)?;
    let sensitive = state.secret_bearing()?;
    if sensitive {
        purge(run)?;
    }
    let diagnostics = Diagnostics {
        run,
        logs: Directory::open(run, "logs")?,
        crashes: (!sensitive)
            .then(|| Directory::open(run, "crashes"))
            .transpose()?,
        sensitive,
        parallel: matches!(state.hypervisor, Some(Backend::Tart | Backend::Fusion))
            && state.execution_host.as_deref() == Some("local"),
    };
    let description = match run.platform {
        Platform::Macos => diagnostics.macos(app, bundle_id, transport::user(run, &state)?)?,
        Platform::Linux => {
            let since = state
                .started_at
                .as_deref()
                .ok_or_else(|| Error::blocked("missing run start time"))?;
            diagnostics.linux(since)?
        }
        Platform::Windows => diagnostics.windows()?,
    };
    check_interrupted()?;
    diagnostics.logs.path()?;
    if let Some(dir) = &diagnostics.crashes {
        dir.path()?;
    }
    let title = if sensitive {
        "Safe diagnostics collected"
    } else {
        "Diagnostics collected"
    };
    run.event(title, description, Outcome::Pass)?;
    run.edit(|s| s.collected_at = Some(now()))
}

struct Diagnostics<'a> {
    run: &'a Run,
    logs: Directory<'a>,
    crashes: Option<Directory<'a>>,
    sensitive: bool,
    parallel: bool,
}

type Task<'a> = &'a (dyn Fn() -> Result<()> + Sync);

impl Diagnostics<'_> {
    fn timeout(&self) -> Result<Duration> {
        Ok(Duration::from_secs(self.run.config.ssh_timeout()?))
    }

    // Absence of optional data is a normal guest-side result. An SSH
    // failure, a killed process, or a timeout leaves collection incomplete.
    fn optional(&self, args: &[&str]) -> Result<Option<String>> {
        let output =
            transport::with_timeout(self.timeout()?, || transport::output(self.run, args, None))?;
        match output.status.code() {
            None | Some(255) => Err(Error::blocked("lost SSH during diagnostic collection")),
            Some(0) => Ok(Some(String::from_utf8_lossy(&output.stdout).into_owned())),
            _ => Ok(None),
        }
    }

    fn write<T>(&self, name: &str, write: impl FnOnce(&mut File) -> Result<T>) -> Result<T> {
        // SIGKILL skips tempfile cleanup. Keep pre-credential streams inside
        // the disposable crash directory so purge removes unfinished probes.
        let stage = self.crashes.as_ref().unwrap_or(&self.logs);
        let mut file = stage.temporary_file("")?;
        let result = write(&mut file.file)?;
        self.logs.replace(file, name)?;
        Ok(result)
    }

    fn omitted(&self, message: &str) -> Result<()> {
        self.write("sensitive-evidence-skipped.txt", |out| {
            Ok(out.write_all(message.as_bytes())?)
        })
    }

    fn probe(&self, name: &str, args: &[&str]) -> Result<()> {
        check_interrupted()?;
        let mut command = transport::command(self.run, args)?;
        let timeout = self.timeout()?;
        let status = self.write(name, |out| {
            command.stdout(out.try_clone()?);
            let mut capture =
                |err: &mut File| transport::status(command.stderr(err.try_clone()?), None, timeout);
            if let Some(stem) = name.strip_suffix(".json") {
                self.write(&format!("{stem}.stderr.log"), capture)
            } else {
                capture(out)
            }
        })?;
        check_interrupted()?;
        // Keep a failed probe's diagnostic output, but a lost SSH connection
        // or a killed client cannot attest to anything inside the guest.
        if matches!(status.code(), None | Some(255)) {
            return Err(Error::blocked(format!(
                "SSH failed while collecting {name}"
            )));
        }
        Ok(())
    }

    // Keep dependent reads together, e.g. listing and selecting a session.
    // Exclude sensitive data before any probe is handed to a worker.
    fn gather(&self, always: &[Task<'_>], without_credentials: &[Task<'_>]) -> Result<()> {
        let extra = if self.sensitive {
            &[][..]
        } else {
            without_credentials
        };
        let tasks = [always, extra].concat();
        if !self.parallel {
            return tasks.into_iter().try_for_each(|task| task());
        }
        // As each connection finishes, pick up the next independent task.
        // Stop dispatch on error and drain every child before teardown.
        let next = AtomicUsize::new(0);
        let worker = || {
            while let Some(task) = tasks.get(next.fetch_add(1, Ordering::Relaxed)) {
                if let Err(error) = check_interrupted().and_then(|_| task()) {
                    next.store(tasks.len(), Ordering::Relaxed);
                    return Err(error);
                }
            }
            Ok(())
        };
        thread::scope(|scope| {
            let mut jobs = Vec::new();
            for _ in 0..tasks.len().min(5) {
                jobs.push(thread::Builder::new().spawn_scoped(scope, worker)?);
            }
            for job in jobs {
                job.join()
                    .map_err(|_| Error::blocked("diagnostic worker failed"))??;
            }
            Ok(())
        })
    }

    fn processes(&self, program: &str) -> Result<()> {
        // Command lines can transiently contain input tool arguments.
        let args: &[&str] = if self.sensitive {
            &[program, "-axo", "user,pid,ppid,stat,comm"]
        } else {
            &[program, "auxww"]
        };
        self.probe("processes.txt", args)
    }

    fn macos_bridge(&self) -> Result<()> {
        // Never race two requests to the same GUI bridge.
        let cfg = &self.run.config;
        let socket = format!("PEEKABOO_BRIDGE_SOCKET={}", cfg.bridge);
        let command = |name, args: &[&str]| {
            let prefix: &[&str] = &["/usr/bin/env", &socket, &cfg.peekaboo];
            self.probe(name, &[prefix, args].concat())
        };
        command("peekaboo-bridge.json", &["bridge", "status", "--json"])?;
        command(
            "peekaboo-permissions.json",
            &["permissions", "status", "--all-sources", "--json"],
        )
    }

    fn macos_log(&self, app: &str, bundle_id: &str) -> Result<()> {
        let predicate = if !app.is_empty() {
            format!("process == {}", serde_json::to_string(app)?)
        } else if !bundle_id.is_empty() {
            format!("subsystem BEGINSWITH {}", serde_json::to_string(bundle_id)?)
        } else {
            return Ok(());
        };
        self.probe(
            "app-unified.log",
            &[
                "/usr/bin/log",
                "show",
                "--last",
                "20m",
                "--style",
                "compact",
                "--predicate",
                &predicate,
            ],
        )
    }

    fn macos(&self, app: &str, bundle_id: &str, user: &str) -> Result<&'static str> {
        let reports = format!("/Users/{user}/Library/Logs/DiagnosticReports");
        let ports = ["/usr/sbin/lsof", "-nP", "-iTCP", "-sTCP:LISTEN"];
        let recent = [
            "/usr/bin/find",
            &reports,
            "-type",
            "f",
            "-mmin",
            "-30",
            "-maxdepth",
            "1",
            "-print",
        ];
        self.gather(
            &[
                &|| self.probe("sw-vers.txt", &["/usr/bin/sw_vers"]),
                &|| self.processes("/bin/ps"),
                &|| self.probe("listening-ports.txt", &ports),
                &|| self.macos_bridge(),
            ],
            &[
                &|| self.probe("recent-crashes.txt", &recent),
                // This query may include application log messages.
                &|| self.macos_log(app, bundle_id),
            ],
        )?;
        if self.sensitive {
            self.omitted("Application unified logs and diagnostic-report archives were omitted because this run entered a Keychain credential.\n")?;
            return Ok(
                "Collected lifecycle, process, network, guest-version, Bridge, and permission evidence; application logs and crash archives were omitted.",
            );
        }
        let archive = "/tmp/maclab-diagnostic-reports.tar.gz";
        if self
            .optional(&["/usr/bin/tar", "-czf", archive, "-C", &reports, "."])?
            .is_none()
        {
            return Ok(
                "Collected guest version, process, network, permission and log evidence. The guest had no diagnostic archive available.",
            );
        }
        let crashes = self
            .crashes
            .as_ref()
            .ok_or_else(|| Error::blocked("missing crash directory"))?;
        crashes.pull(crashes, archive, "diagnostic-reports.tar.gz", true)?;
        Ok("Collected guest version, process, network, permission, log, and crash evidence.")
    }

    fn linux_session(&self) -> Result<()> {
        let login = "/usr/bin/loginctl";
        if let Some(sessions) =
            self.optional(&[login, "list-sessions", "--no-legend", "--no-pager"])?
        {
            let mut candidates = sessions.lines().filter_map(|line| {
                let mut fields = line.split_whitespace();
                let id = fields.next()?;
                (fields.nth(1)? == "admin" && fields.next()? == "seat0").then_some(id)
            });
            if let Some(session) = candidates.next()
                && candidates.next().is_none()
                && crate::safe_name(session, 64)
            {
                self.probe(
                    "login-session.txt",
                    &[login, "show-session", session, "--all"],
                )?;
            }
        }
        Ok(())
    }

    fn linux_health(&self) -> Result<()> {
        let mut env = transport::with_timeout(self.timeout()?, || linux::desktop_env(self.run))?;
        env.extend([linux::ui_path(), "health".into(), "--json".into()]);
        self.probe(
            "linux-ui-health.json",
            &env.iter().map(String::as_str).collect::<Vec<_>>(),
        )
    }

    fn linux_errors(&self) -> Result<()> {
        let errors = "/home/admin/.xsession-errors";
        if self.optional(&["/usr/bin/test", "-f", errors])?.is_some() {
            self.probe("xsession-errors.txt", &["/usr/bin/cat", errors])?;
        }
        Ok(())
    }

    fn linux(&self, since: &str) -> Result<&'static str> {
        let unit = format!("maclab-app-{}", self.run.id);
        let journal = "/usr/bin/journalctl";
        let recent = |name, args: &[&str]| {
            self.probe(name, &[args, &["--since", since, "--no-pager"]].concat())
        };
        let architecture = ["/usr/bin/dpkg", "--print-architecture"];
        self.gather(
            &[
                &|| self.probe("os-release.txt", &["/usr/bin/cat", "/etc/os-release"]),
                &|| self.probe("uname.txt", &["/usr/bin/uname", "-a"]),
                &|| self.probe("dpkg-architecture.txt", &architecture),
                &|| self.processes("/usr/bin/ps"),
                &|| self.probe("listening-ports.txt", &["/usr/bin/ss", "-lntp"]),
                &|| self.linux_session(),
            ],
            &[
                // Health takes a desktop screenshot, even without a path.
                &|| self.linux_health(),
                &|| self.linux_errors(),
                &|| recent("system-journal.txt", &[journal]),
                &|| recent("user-journal.txt", &[journal, "--user"]),
                &|| recent("coredumps.txt", &["/usr/bin/coredumpctl", "list"]),
                &|| recent("app-unit.log", &[journal, "--user-unit", &unit]),
            ],
        )?;
        let install = safe_relative(self.run.results()?, "install/install.txt")?;
        if install.is_file() {
            self.write("installed-package.txt", |out| {
                io::copy(&mut File::open(install)?, out)?;
                Ok(())
            })?;
        }
        if self.sensitive {
            self.omitted("System and user journals, coredump listings and payloads, .xsession-errors, and application-unit logs were omitted because this run entered a Keychain credential.\n")?;
            return Ok(
                "Collected Linux process, network, version and session evidence. Omitted desktop capture, sensitive logs and cores.",
            );
        }

        Ok(
            "Collected Linux version, process, network, session, journal, UI health, and coredump evidence.",
        )
    }

    fn windows_health(&self) -> Result<()> {
        let health = transport::with_timeout(self.timeout()?, || windows::health(self.run, 15))?;
        self.write("interactive-bridge.json", |out| {
            serde_json::to_writer_pretty(&mut *out, &health)?;
            Ok(writeln!(out)?)
        })
    }

    fn windows(&self) -> Result<&'static str> {
        let powershell = |source| {
            [
                "powershell.exe",
                "-NoLogo",
                "-NoProfile",
                "-NonInteractive",
                "-Command",
                source,
            ]
        };
        let version = powershell(concat!(
            "Get-CimInstance Win32_OperatingSystem|",
            "Select-Object Caption,Version,BuildNumber,LastBootUpTime|ConvertTo-Json -Compress"
        ));
        let processes = powershell(
            "ConvertTo-Json -InputObject @(Get-Process | Select-Object Name,Id,SessionId,Path) -Compress",
        );
        let ports = [r"C:\Windows\System32\netstat.exe", "-ano"];
        let events = powershell(concat!(
            "ConvertTo-Json -InputObject @(Get-WinEvent -FilterHashtable ",
            r#"@{LogName="Application";StartTime=(Get-Date).AddHours(-1)} -MaxEvents 500 | "#,
            "Select-Object TimeCreated,Id,LevelDisplayName,ProviderName,Message) -Compress -Depth 3"
        ));
        let errors = powershell(concat!(
            r#"ConvertTo-Json -InputObject @(Get-ChildItem "$env:ProgramData\Microsoft\Windows\WER" "#,
            "-File -Recurse -ErrorAction SilentlyContinue | ",
            "Select-Object FullName,Length,LastWriteTime) -Compress"
        ));
        self.gather(
            &[
                &|| self.probe("windows-version.json", &version),
                &|| self.probe("processes.json", &processes),
                &|| self.probe("listening-ports.txt", &ports),
                &|| self.windows_health(),
            ],
            &[
                &|| self.probe("windows-application-events.json", &events),
                &|| self.probe("windows-error-reporting.json", &errors),
            ],
        )?;
        if self.sensitive {
            self.omitted("Windows event logs, WER/crash artifacts, application logs, process command lines, and the verbose Windows Installer log were omitted because this run entered a Keychain credential.\n")?;
            return Ok(
                "Collected Windows version, process, network, and bridge health evidence; event logs, WER, crashes, application logs, and the verbose installer log were omitted.",
            );
        }
        Ok(
            "Collected Windows version, process, network, bridge health, Application event, and WER metadata evidence.",
        )
    }
}

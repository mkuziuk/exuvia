//! Independent, read-only diagnostics can overlap locally. Every remote
//! operation may renew a shared KVM lease, so those reads stay serial.
use crate::{
    Backend, Error, Outcome, Platform, Result, Run, check_interrupted, now, safe_relative, tart,
    transport, windows,
};
use serde_json::json;
use std::fs::{self, File};
use std::io::{self, Write};
use std::os::unix::fs::{MetadataExt, OpenOptionsExt};
use std::path::PathBuf;
use std::thread;
use std::time::Duration;
use tempfile::NamedTempFile;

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

/// Keep the actual directory open across SSH. A pathname check alone
/// cannot bind the eventual rename to the directory that we checked.
struct Directory<'a> {
    run: &'a Run,
    name: &'static str,
    fd: File,
}

impl<'a> Directory<'a> {
    fn open(run: &'a Run, name: &'static str) -> Result<Self> {
        let path = safe_relative(run.results()?, name)?;
        fs::create_dir_all(&path)?;
        let fd = File::options()
            .read(true)
            .custom_flags(libc::O_DIRECTORY | libc::O_NOFOLLOW)
            .open(path)?;
        Ok(Self { run, name, fd })
    }

    fn path(&self) -> Result<PathBuf> {
        let path = safe_relative(self.run.results()?, self.name)?;
        let current = path.symlink_metadata()?;
        let original = self.fd.metadata()?;
        if (current.dev(), current.ino()) != (original.dev(), original.ino()) {
            return Err(Error::blocked("diagnostic directory was replaced"));
        }
        Ok(path)
    }

    fn publish(&self, stage: &Self, mut temp: NamedTempFile, name: &str) -> Result<()> {
        check_interrupted()?;
        stage.path()?;
        let dest = safe_relative(&self.path()?, name)?;
        let source = temp.path().symlink_metadata()?;
        let original = temp.as_file().metadata()?;
        if !source.is_file()
            || source.nlink() != 1
            || (source.dev(), source.ino()) != (original.dev(), original.ino())
        {
            return Err(Error::blocked("diagnostic staging file was replaced"));
        }
        rustix::fs::renameat(
            &stage.fd,
            temp.path().file_name().unwrap(),
            &self.fd,
            dest.file_name().unwrap(),
        )
        .map_err(io::Error::from)?;
        temp.disable_cleanup(true);
        self.path()?;
        Ok(())
    }

    fn pull(&self, stage: &Self, remote: &str, name: &str, required: bool) -> Result<()> {
        let pending = NamedTempFile::new_in(stage.path()?)?;
        transport::pull(self.run, remote, pending.path())?;
        if required && pending.as_file().metadata()?.len() == 0 {
            return Err(Error::blocked(
                "guest diagnostic archive was not transferred",
            ));
        }
        self.publish(stage, pending, name)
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
    run.update(json!({"collect_start_at":now(), "collected_at":null}))?;
    check_interrupted()?;
    run.check_guest()?;
    let state = run.state()?;
    let sensitive = crate::run::secret_bearing(&state)?;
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
        parallel: matches!(run.backend, Backend::Tart | Backend::Fusion)
            && state.get("hypervisor").is_some(),
    };
    let description = match run.platform {
        Platform::Macos => diagnostics.macos(app, bundle_id, transport::user(run, &state)?)?,
        Platform::Linux => {
            let since = state["started_at"]
                .as_str()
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
    run.update(json!({"collected_at":now()}))
}

struct Diagnostics<'a> {
    run: &'a Run,
    logs: Directory<'a>,
    crashes: Option<Directory<'a>>,
    sensitive: bool,
    parallel: bool,
}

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
        let mut file = NamedTempFile::new_in(stage.path()?)?;
        let result = write(file.as_file_mut())?;
        self.logs.publish(stage, file, name)?;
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

    fn group(&self, probes: &[(&str, &[&str])]) -> Result<()> {
        if !self.parallel {
            return probes
                .iter()
                .try_for_each(|(name, args)| self.probe(name, args));
        }
        // A scope drains every in-flight child, even if opening a later file
        // fails or a signal interrupts the group. Finish can then tear down.
        thread::scope(|scope| {
            let mut jobs = Vec::with_capacity(probes.len());
            for &(name, args) in probes {
                jobs.push(
                    thread::Builder::new().spawn_scoped(scope, move || self.probe(name, args))?,
                );
            }
            for job in jobs {
                job.join()
                    .map_err(|_| Error::blocked("diagnostic worker failed"))??;
            }
            Ok(())
        })
    }

    fn processes<'a>(&self, program: &'a str) -> Vec<&'a str> {
        // Command lines can transiently contain input tool arguments.
        if self.sensitive {
            vec![program, "-axo", "user,pid,ppid,stat,comm"]
        } else {
            vec![program, "auxww"]
        }
    }

    fn macos(&self, app: &str, bundle_id: &str, user: &str) -> Result<&'static str> {
        let run = self.run;
        let cfg = &run.config;
        self.group(&[
            ("sw-vers.txt", &["/usr/bin/sw_vers"]),
            ("processes.txt", &self.processes("/bin/ps")),
            (
                "listening-ports.txt",
                &["/usr/sbin/lsof", "-nP", "-iTCP", "-sTCP:LISTEN"],
            ),
        ])?;
        // Never race two requests to the same GUI bridge.
        let socket = format!("PEEKABOO_BRIDGE_SOCKET={}", cfg.bridge);
        self.probe(
            "peekaboo-bridge.json",
            &[
                "/usr/bin/env",
                &socket,
                &cfg.peekaboo,
                "bridge",
                "status",
                "--json",
            ],
        )?;
        self.probe(
            "peekaboo-permissions.json",
            &[
                "/usr/bin/env",
                &socket,
                &cfg.peekaboo,
                "permissions",
                "status",
                "--all-sources",
                "--json",
            ],
        )?;
        if self.sensitive {
            self.omitted("Application unified logs and diagnostic-report archives were omitted because this run entered a Keychain credential.\n")?;
            return Ok(
                "Collected lifecycle, process, network, guest-version, Bridge, and permission evidence; application logs and crash archives were omitted.",
            );
        }

        let reports = format!("/Users/{user}/Library/Logs/DiagnosticReports");
        self.probe(
            "recent-crashes.txt",
            &[
                "/usr/bin/find",
                &reports,
                "-type",
                "f",
                "-mmin",
                "-30",
                "-maxdepth",
                "1",
                "-print",
            ],
        )?;
        if !app.is_empty() || !bundle_id.is_empty() {
            let predicate = if !app.is_empty() {
                format!("process == {}", serde_json::to_string(app)?)
            } else {
                format!("subsystem BEGINSWITH {}", serde_json::to_string(bundle_id)?)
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
            )?;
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

    fn linux(&self, since: &str) -> Result<&'static str> {
        let run = self.run;
        self.group(&[
            ("os-release.txt", &["/usr/bin/cat", "/etc/os-release"]),
            ("uname.txt", &["/usr/bin/uname", "-a"]),
            (
                "dpkg-architecture.txt",
                &["/usr/bin/dpkg", "--print-architecture"],
            ),
            ("processes.txt", &self.processes("/usr/bin/ps")),
            ("listening-ports.txt", &["/usr/bin/ss", "-lntp"]),
        ])?;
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
        // Linux health takes a desktop screenshot, even without a path.
        if !self.sensitive {
            let mut env = transport::with_timeout(self.timeout()?, || tart::linux_env(run))?;
            env.extend([tart::linux_ui(), "health".into(), "--json".into()]);
            self.probe(
                "linux-ui-health.json",
                &env.iter().map(String::as_str).collect::<Vec<_>>(),
            )?;
        }
        let install = safe_relative(run.results()?, "install/install.txt")?;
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

        let errors = "/home/admin/.xsession-errors";
        if self.optional(&["/usr/bin/test", "-f", errors])?.is_some() {
            self.probe("xsession-errors.txt", &["/usr/bin/cat", errors])?;
        }
        let unit = format!("maclab-app-{}", run.id);
        let journal = "/usr/bin/journalctl";
        self.group(&[
            (
                "system-journal.txt",
                &[journal, "--since", since, "--no-pager"],
            ),
            (
                "user-journal.txt",
                &[journal, "--user", "--since", since, "--no-pager"],
            ),
            (
                "coredumps.txt",
                &[
                    "/usr/bin/coredumpctl",
                    "list",
                    "--since",
                    since,
                    "--no-pager",
                ],
            ),
            (
                "app-unit.log",
                &[
                    journal,
                    "--user-unit",
                    &unit,
                    "--since",
                    since,
                    "--no-pager",
                ],
            ),
        ])?;
        Ok(
            "Collected Linux version, process, network, session, journal, UI health, and coredump evidence.",
        )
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
        self.group(&[
            ("windows-version.json", &version),
            ("processes.json", &processes),
            (
                "listening-ports.txt",
                &[r"C:\Windows\System32\netstat.exe", "-ano"],
            ),
        ])?;
        let health = transport::with_timeout(self.timeout()?, || windows::health(self.run, 15))?;
        self.write("interactive-bridge.json", |out| {
            serde_json::to_writer_pretty(&mut *out, &health)?;
            Ok(writeln!(out)?)
        })?;
        if self.sensitive {
            self.omitted("Windows event logs, WER/crash artifacts, application logs, process command lines, and the verbose Windows Installer log were omitted because this run entered a Keychain credential.\n")?;
            return Ok(
                "Collected Windows version, process, network, and bridge health evidence; event logs, WER, crashes, application logs, and the verbose installer log were omitted.",
            );
        }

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
        self.group(&[
            ("windows-application-events.json", &events),
            ("windows-error-reporting.json", &errors),
        ])?;
        Ok(
            "Collected Windows version, process, network, bridge health, Application event, and WER metadata evidence.",
        )
    }
}

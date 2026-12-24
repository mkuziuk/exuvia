//! Local Windows lifecycle. Fusion owns power and snapshot operations. Guest
//! communication always uses the same key-only transport as the UI adapter.
mod ownership;
mod probe;
mod process;
mod readiness;
mod template;

pub use ownership::{absent, down, recorded_vmx};
pub use probe::Probe;
pub use readiness::readiness;
pub use template::{snapshot_name, template_vmx};

use crate::{
    Config, Error, Outcome, Result, Run, check_interrupted, checked_path, command_path, env_or,
    epoch, need_command, pins, transport, windows,
};
use serde_json::json;
use std::{
    io::Write,
    net::Ipv4Addr,
    path::{Path, PathBuf},
    process::Command,
    thread,
    time::{Duration, Instant},
};

struct Fusion<'a> {
    config: &'a Config,
    run: Option<&'a Run>,
    app: PathBuf,
    vmcli: PathBuf,
    vmrun: PathBuf,
    external: bool,
}

impl<'a> Fusion<'a> {
    fn new(cfg: &'a Config) -> Result<Self> {
        cfg.validate_state_root()?;
        let vmcli = env_or("MACLAB_VMCLI_BIN", "");
        let vmrun = env_or("MACLAB_VMRUN_BIN", "");
        // Never mix an externally supplied adapter with the real service.
        if vmcli.is_empty() != vmrun.is_empty() {
            return Err(Error::blocked(
                "set both MACLAB_VMCLI_BIN and MACLAB_VMRUN_BIN or neither",
            ));
        }
        let app = env_or("MACLAB_FUSION_APP", process::DEFAULT_APP);
        let binary = |name: &str, override_path: &str| -> Result<PathBuf> {
            if !override_path.is_empty() {
                return command_path(override_path);
            }
            let bundled = format!("{app}/Contents/Library/{name}");
            command_path(&bundled).or_else(|_| command_path(name))
        };
        let cli = binary("vmcli", &vmcli)?;
        let inventory = binary("vmrun", &vmrun)?;
        let external = !vmcli.is_empty()
            && !cli
                .canonicalize()?
                .ends_with("VMware Fusion.app/Contents/Library/vmcli")
            && !inventory
                .canonicalize()?
                .ends_with("VMware Fusion.app/Contents/Library/vmrun");
        Ok(Self {
            config: cfg,
            run: None,
            app: std::fs::canonicalize(&app).unwrap_or(std::path::absolute(&app)?),
            vmcli: cli,
            vmrun: inventory,
            external,
        })
    }

    fn for_run(mut self, run: &'a Run) -> Self {
        self.run = Some(run);
        self
    }

    /// The template builder shares the host's service and process checks.
    /// Both the script and the list of operations are fixed.
    fn shared(&self, args: &[&str]) -> Result<()> {
        const PROBES: &str = r#"
typeset -gr MACLAB_HOME=$1
shift
source "$MACLAB_HOME/config/pins.zsh"
source "$MACLAB_HOME/libexec/windows-fusion.zsh"
case "$1" in
  capabilities) windows_fusion_capabilities ;;
  clear) windows_fusion_clear_stopped_process "$2" "$3" ;;
  *) exit 64 ;;
esac"#;
        let mut command = Command::new("/bin/zsh");
        command
            .args(["-efu", "-o", "pipefail", "-c", PROBES, "fusion"])
            .arg(&self.config.home)
            .args(args)
            .env("MACLAB_VMCLI_BIN", &self.vmcli)
            .env("MACLAB_VMRUN_BIN", &self.vmrun);
        let output = if args[0] == "capabilities" {
            transport::vm_probe(self.config, &mut command)?
        } else {
            // The helper may still signal the stopped VM's process if the
            // controller exits. Its read-only power probes have their own
            // deadlines and do not need to inherit this reservation.
            if let Some(run) = self.run {
                command.stdin(run.mutation_stdin()?);
            }
            command.output()?
        };
        if !output.status.success() {
            let message = String::from_utf8_lossy(&output.stderr);
            return Err(Error::blocked(if message.trim().is_empty() {
                format!("Fusion {} check failed", args[0])
            } else {
                message.trim().to_owned()
            }));
        }
        Ok(())
    }

    fn cli(&self, vmx: &Path, args: &[&str], log: Option<&Path>) -> Result<Vec<u8>> {
        self.require_service()?;
        let mut command = Command::new(&self.vmcli);
        command.arg(vmx).args(args);
        let output =
            if args.get(1) == Some(&"query") || args.starts_with(&["MKS", "captureScreenshot"]) {
                transport::vm_probe(self.config, &mut command)?
            } else {
                if let Some(run) = self.run {
                    command.stdin(run.mutation_stdin()?);
                }
                command.output()?
            };
        if let Some(log) = log {
            append_log(log, &output.stdout);
            if !output.stderr.is_empty() {
                append_log(log, &output.stderr);
            }
        }
        if !output.status.success() {
            return Err(Error::blocked(format!(
                "Fusion {} {} failed",
                args[0], args[1]
            )));
        }
        Ok(output.stdout)
    }

    fn address(&self, vmx: &Path, template: &Path, started: u64, budget: u64) -> Result<Ipv4Addr> {
        let start = Instant::now();
        let limit = Duration::from_secs(budget);
        loop {
            check_interrupted()?;
            if let Ok(ip) = probe::address(vmx, template, started) {
                return Ok(ip);
            }
            if start.elapsed() >= limit {
                return Err(Error::blocked(
                    "Windows guest did not receive an IP address",
                ));
            }
            thread::sleep(
                limit
                    .saturating_sub(start.elapsed())
                    .min(Duration::from_secs(1)),
            );
        }
    }
}

fn append_log(path: &Path, bytes: &[u8]) {
    if let Some(mut file) = crate::diagnostic_log(path) {
        let _ = file.write_all(bytes);
    }
}

fn host(cfg: &Config) -> Result<Fusion<'_>> {
    if !cfg!(all(target_os = "macos", target_arch = "aarch64")) {
        return Err(Error::blocked(
            "Windows Exuvia requires Apple Silicon macOS",
        ));
    }
    let fusion = Fusion::new(cfg)?;
    for program in [&cfg.ssh_bin[..], &cfg.scp_bin] {
        need_command(program)?;
    }
    cfg.require_keys()?;
    if !fusion.external {
        fusion.require_service()?;
        fusion.shared(&["capabilities"])?;
    }
    Ok(fusion)
}

pub fn doctor(cfg: &Config, host_only: bool) -> Result<String> {
    let vmx = (!host_only).then(|| template_vmx(cfg)).transpose()?;
    let fusion = host(cfg)?;
    let mut output = format!(
        "PASS: Windows host prerequisites\nHYPERVISOR=VMware Fusion\nWINAPP_VERSION={}",
        pins::WINAPP_VERSION
    );
    if let Some(vmx) = vmx {
        let template = template::verify(cfg, &fusion, vmx, snapshot_name()?)?;
        output.push_str(&format!("\nTEMPLATE_VMX={}", template.vmx.display()));
    }
    Ok(output)
}

/// Check the exact snapshot and template under the Windows lock. Once
/// reserve() succeeds, every failure uses the common rollback path.
pub fn up(run: &Run, startup: crate::lifecycle::Startup) -> Result<()> {
    let cfg = &run.config;
    let identity = run.identity(false)?;
    let vmx = recorded_vmx(run, false)?;
    let source = template_vmx(cfg)?;
    let snapshot = snapshot_name()?;
    let state = run.state()?;
    if state["template_vmx"] != checked_path(&source)? || state["fusion_snapshot"] != snapshot {
        return Err(Error::blocked(
            "recorded Windows template VMX or snapshot drifted from the pinned configuration",
        ));
    }
    let fusion = host(cfg)?.for_run(run);
    let template = template::verify(cfg, &fusion, source, snapshot)?;
    check_interrupted()?;
    let _reservation = ownership::reserve(run, &vmx, startup)?;
    fusion
        .cli(
            &template.vmx,
            &[
                "Snapshot",
                "Clone",
                &template.uid,
                checked_path(&vmx)?,
                &identity.vm,
            ],
            Some(&run.results()?.join("fusion.clone.log")),
        )
        .map_err(|_| Error::blocked("Fusion could not create the authorized full Windows clone"))?;
    if recorded_vmx(run, false)? != vmx || !vmx.is_file() {
        return Err(Error::blocked(
            "Fusion clone did not produce the recorded run-owned VMX",
        ));
    }
    run.update(json!({"clone_type":"full"}))?;
    check_interrupted()?;
    let started = epoch();
    // --soft registers the guest with Fusion's power and inventory service.
    fusion
        .cli(
            &vmx,
            &["Power", "Start", "--soft"],
            Some(&run.results()?.join("fusion.start.log")),
        )
        .map_err(|_| Error::blocked("Fusion could not start the Windows clone"))?;
    let ip = fusion.address(&vmx, &template.vmx, started, cfg.vm_timeout()?)?;
    run.update(json!({"ip":ip}))?;
    transport::wait(run)
        .map_err(|_| Error::blocked("key-only Windows OpenSSH did not become ready"))?;
    check_interrupted()?;
    windows::ship_helpers(run).map_err(|_| Error::blocked("the current Windows run-time guest helpers could not be shipped to the clone and proven"))?;
    readiness::wait_for_console(run, &fusion, &vmx)?;
    let guest = readiness::system(run)?;
    readiness(run).map_err(|_| {
        Error::blocked("per-clone WinApp inspect, real input, and nonblank screenshot proof failed")
    })?;
    fusion.require_service()?;
    run.ready(guest)?;
    run.event("Windows VM ready", "The fresh Fusion clone passed key-only OpenSSH, ARM64, VMware Tools, and active-console InteractiveToken bridge gates.", Outcome::Pass)
}

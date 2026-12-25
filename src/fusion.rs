//! Local Windows lifecycle. Fusion owns power and snapshot operations. Guest
//! communication always uses the same key-only transport as the UI adapter.
mod ownership;
mod probe;
mod process;
mod readiness;
mod template;

pub use ownership::{absent, checked_vmx, down, recorded_vmx};
pub use probe::Probe;
pub use template::{snapshot_name, template_vmx};

use crate::{
    Config, Error, Result, Run, append_log, check_interrupted, checked_path, command_path, env_or,
    epoch,
    lifecycle::{self, Startup},
    need_command, pins, transport, windows,
};
use std::{
    net::Ipv4Addr,
    path::{Path, PathBuf},
    process::{Command, Output},
};

#[derive(Debug, serde::Serialize, serde::Deserialize)]
#[serde(deny_unknown_fields)]
pub struct GuestDetails {
    pub guest_build: String,
    pub guest_update_level: String,
    pub guest_tools_version: String,
}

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
        let vmcli = env_or("EXUVIA_VMCLI_BIN", "");
        let vmrun = env_or("EXUVIA_VMRUN_BIN", "");
        // Never mix an externally supplied adapter with the real service.
        if vmcli.is_empty() != vmrun.is_empty() {
            return Err(Error::blocked(
                "set both EXUVIA_VMCLI_BIN and EXUVIA_VMRUN_BIN or neither",
            ));
        }
        let app = env_or("EXUVIA_FUSION_APP", process::DEFAULT_APP);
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

    /// Mutating commands can outlive the controller. Give them the run
    /// reservation, while read-only probes use a bounded timeout.
    fn execute(&self, mut command: Command, probe: bool) -> Result<Output> {
        if probe {
            return transport::vm_probe(self.config, &mut command);
        }
        if let Some(run) = self.run {
            command.stdin(run.mutation_stdin()?);
        }
        Ok(command.output()?)
    }

    /// The template builder shares the host's service and process checks.
    /// Both the script and the list of operations are fixed.
    fn shared(&self, args: &[&str]) -> Result<()> {
        const PROBES: &str = r#"
typeset -gr EXUVIA_HOME=$1
shift
source "$EXUVIA_HOME/config/pins.zsh"
source "$EXUVIA_HOME/libexec/windows-fusion.zsh"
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
            .env("EXUVIA_VMCLI_BIN", &self.vmcli)
            .env("EXUVIA_VMRUN_BIN", &self.vmrun);
        let output = self.execute(command, args[0] == "capabilities")?;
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
        let probe =
            args.get(1) == Some(&"query") || args.starts_with(&["MKS", "captureScreenshot"]);
        let output = self.execute(command, probe)?;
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
        let mut deadline = lifecycle::Deadline::new(budget);
        while deadline.next_attempt()? {
            if let Ok(ip) = probe::address(vmx, template, started) {
                return Ok(ip);
            }
        }
        Err(Error::blocked(
            "Windows guest did not receive an IP address",
        ))
    }
}

fn host(cfg: &Config) -> Result<Fusion<'_>> {
    if !cfg.supports_local_host(crate::Backend::Fusion) {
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
pub fn up(run: &Run, startup: Startup) -> Result<()> {
    let cfg = &run.config;
    let vmx = recorded_vmx(run)?;
    let source = template_vmx(cfg)?;
    let snapshot = snapshot_name()?;
    let state = run.state()?;
    if state.template_vmx.as_deref() != Some(checked_path(&source)?)
        || state.fusion_snapshot.as_deref() != Some(snapshot.as_str())
    {
        return Err(Error::blocked(
            "recorded Windows template VMX or snapshot drifted from the pinned configuration",
        ));
    }
    let fusion = host(cfg)?.for_run(run);
    process::check_paths(&fusion.app, &vmx)?;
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
                &run.identity.vm,
            ],
            Some(&run.results()?.join("fusion.clone.log")),
        )
        .map_err(|_| Error::blocked("Fusion could not create the authorized full Windows clone"))?;
    if recorded_vmx(run)? != vmx || !vmx.is_file() {
        return Err(Error::blocked(
            "Fusion clone did not produce the recorded run-owned VMX",
        ));
    }
    run.edit(|s| s.clone_type = Some("full".into()))?;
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
    lifecycle::verify_guest(run, ip.into(), |_| {
        // The system inventory uses only built-in OS tools. It can run while
        // the helpers are shipped. Join both gates before any UI input.
        let guest = std::thread::scope(|scope| {
            let system =
                std::thread::Builder::new().spawn_scoped(scope, || readiness::system(run))?;
            let console =
                windows::prepare_console(run, Some(&|| readiness::diagnostics(run, &fusion, &vmx)));
            let guest = system
                .join()
                .map_err(|_| Error::blocked("Windows system probe failed"))?;
            console?;
            // sshd can answer while VMware Tools and the display are still
            // starting. Repeat a failed inventory once on the ready desktop.
            guest.or_else(|_| readiness::system(run))
        })?;
        windows::readiness(run).map_err(|_| {
            Error::blocked(
                "per-clone WinApp inspect, real input, and nonblank screenshot proof failed",
            )
        })?;
        fusion.require_service()?;
        Ok(guest)
    })
}

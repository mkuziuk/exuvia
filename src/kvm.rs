//! Protocol 1 client. The worker owns the shared slot, domain, lease and
//! expiry cleanup. Only the worker may decide whether those assets are gone.
use crate::{
    Backend, Config, Error, Platform, Result, Run, Status, env_or, epoch,
    lifecycle::{self, Guest, Startup},
    linux, safe_name, sha256,
    state::RunState,
    transport, windows, write_json,
};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::fs;
use std::io::{self, Write};
use std::net::{IpAddr, Ipv4Addr};
use std::process::Command;
use std::time::{Duration, Instant};
use uuid::Uuid;

pub(crate) const PROTOCOL: u8 = 1;

// The runner defines exactly which deployable files constitute its payload.
// Existing leases and cleanup do not depend on the current checkout hash.
fn fingerprint(cfg: &Config) -> Result<String> {
    let mut python = Command::new("python3");
    python
        .arg("-B")
        .arg(cfg.home.join("libexec/runner/kvm.py"))
        .arg("--fingerprint");
    let output = transport::exchange(&mut python, None, None)?;
    let hash = String::from_utf8_lossy(&output.stdout);
    if !output.status.success() || !crate::lowercase_sha256(hash.trim_end()) {
        return Err(Error::blocked("could not fingerprint the runner payload"));
    }
    Ok(hash.trim_end().to_owned())
}

fn public_key(cfg: &Config) -> Result<String> {
    let key = fs::read_to_string(cfg.ssh_public_key())
        .map_err(|_| Error::blocked("dedicated guest public key is missing"))?;
    let key = key.trim_end_matches('\n');
    if key.is_empty() || key.contains(['\n', '\r', '\0']) {
        return Err(Error::blocked("invalid dedicated guest public key"));
    }
    Ok(key.to_owned())
}

fn host_valid(host: &str) -> bool {
    host != "local" && safe_name(host, 128)
}

#[derive(Deserialize)]
struct Response {
    protocol: u8,
    success: bool,
    result: Option<Value>,
    error: Option<String>,
}

fn call(host: &str, mut request: Value, timeout: Option<Duration>) -> Result<Value> {
    if !host_valid(host) {
        return Err(Error::blocked("invalid remote runner host"));
    }
    request["protocol"] = json!(PROTOCOL);
    let mut frame = serde_json::to_vec(&request)?;
    frame.push(b'\n');
    if frame.len() > 65_536 {
        return Err(Error::blocked("runner request exceeds protocol size limit"));
    }
    let mut ssh = Command::new(env_or("EXUVIA_RUNNER_SSH_BIN", "/usr/bin/ssh"));
    ssh.args([
        "-T",
        "-o",
        "BatchMode=yes",
        "-o",
        "ConnectTimeout=10",
        "-o",
        "ServerAliveInterval=15",
        "-o",
        "ServerAliveCountMax=3",
        host,
        "exec .local/share/exuvia/bin/exuvia-runner",
    ]);
    let output = transport::exchange(&mut ssh, Some(&frame), timeout).map_err(|error| {
        if error.code == 124 {
            Error::blocked(format!("runner {host} timed out"))
        } else {
            error
        }
    })?;
    // The nested owner and cleanup proof must be unambiguous too.
    let reply: Response = crate::json::parse_object(&output.stdout)
        .ok_or_else(|| Error::blocked(format!("invalid response from runner {host}")))?;
    if !output.status.success() || reply.protocol != PROTOCOL || !reply.success {
        let detail: String = reply
            .error
            .as_deref()
            .unwrap_or("protocol or transport error")
            .chars()
            .filter(|c| !c.is_control())
            .take(300)
            .collect();
        return Err(Error::blocked(format!("runner {host} failed: {detail}")));
    }
    reply
        .result
        .filter(Value::is_object)
        .ok_or_else(|| Error::blocked(format!("missing result from runner {host}")))
}

#[derive(Serialize)]
#[serde(tag = "action", rename_all = "lowercase")]
enum Action<'a> {
    State,
    Up {
        payload_sha256: String,
        template_sha256: &'a str,
        lease_seconds: u64,
    },
    Down {
        keep: bool,
    },
}

struct WorkerRun<'a> {
    run: &'a Run,
    owner: &'a str,
}

impl<'a> WorkerRun<'a> {
    fn new(run: &'a Run, state: &'a RunState) -> Result<Self> {
        if run.backend != Backend::Kvm
            || run.platform == Platform::Macos
            || !host_valid(&run.host)
            || state.run_id != run.id
            || state.runner_protocol != Some(PROTOCOL)
        {
            return Err(Error::blocked("invalid recorded runner target"));
        }
        let owner = state
            .runner_owner
            .as_deref()
            .filter(|s| Uuid::parse_str(s).is_ok_and(|id| id.to_string() == *s))
            .ok_or_else(|| Error::blocked("invalid recorded runner owner"))?;
        Ok(Self { run, owner })
    }

    fn call(&self, action: Action<'_>, timeout: Option<Duration>) -> Result<Value> {
        let mut request = serde_json::to_value(action)?;
        request["run_id"] = json!(self.run.id);
        request["owner"] = json!(self.owner);
        request["platform"] = json!(self.run.platform);
        // Even cleanup, where ordinary interruption is suppressed, must
        // eventually release the controller lock if the worker goes silent.
        let budget = match timeout {
            Some(remaining) => remaining,
            None => Duration::from_secs(self.run.config.vm_timeout()?),
        };
        let result = call(&self.run.host, request, Some(budget))?;
        if result["run_id"] != self.run.id
            || result["owner"] != self.owner
            || result["platform"] != self.run.platform.as_str()
        {
            return Err(Error::blocked("runner response ownership mismatch"));
        }
        Ok(result)
    }

    fn live_state(&self, remaining: Duration) -> Result<Value> {
        let response = self.call(Action::State, Some(remaining))?;
        if !matches!(response["status"].as_str(), Some("starting" | "running")) {
            return Err(Error::blocked("remote guest lease is not active"));
        }
        Ok(response)
    }
}

// The tunnel checks the live lease, exact MAC and owner again when opening
// every guest connection. The explicit renewal also checks for address drift.
pub fn proxy(run: &Run, state: &RunState, ip: IpAddr, deadline: Option<Instant>) -> Result<String> {
    let worker = WorkerRun::new(run, state)?;
    if !matches!(state.status(), Status::Starting | Status::Running) {
        return Err(Error::blocked("no active remote guest"));
    }
    let last = state.runner_lease_at.unwrap_or_default();
    let now = epoch();
    if now < last || now - last >= 60 {
        let budget = Duration::from_secs(run.config.vm_timeout()?);
        let remaining = deadline.map_or(budget, |end| {
            end.saturating_duration_since(Instant::now()).min(budget)
        });
        let response = worker.live_state(remaining)?;
        if response["ip"] != ip.to_string() {
            return Err(Error::blocked("remote guest IP changed"));
        }
        run.modify(|current| {
            if WorkerRun::new(run, current)?.owner != worker.owner
                || current.ip != Some(ip)
                || current.status() != state.status()
            {
                return Err(Error::blocked(
                    "recorded guest changed during lease renewal",
                ));
            }
            current.runner_lease_at = Some(now);
            Ok(())
        })?;
    }
    // All dynamic tokens are validated identifiers, including the canonical
    // UUID. Only the tunnel receives them. A proxy failure has no local retry.
    Ok(format!(
        "ProxyCommand=/usr/bin/ssh -T -o BatchMode=yes {} .local/share/exuvia/bin/exuvia-tunnel {} {} %h",
        run.host, run.id, worker.owner
    ))
}

/// Return the exact payload digest accepted by the worker. A subsequent
/// clone request has to match this preflight even across a redeploy.
pub fn preflight(
    cfg: &Config,
    platform: Platform,
    host: &str,
    run: Option<&Run>,
    host_only: bool,
) -> Result<String> {
    if let Some(run) = run {
        if run.platform != platform || run.host != host {
            return Err(Error::blocked(
                "requested runner differs from the recorded target",
            ));
        }
        WorkerRun::new(run, &run.state()?)?;
    }
    if !cfg.ssh_key.is_file() {
        return Err(Error::blocked("dedicated guest SSH key is missing"));
    }
    let key = public_key(cfg)?;
    let payload = fingerprint(cfg)?;
    let mut request = json!({"action":"doctor","payload_sha256":payload});
    if !host_only {
        request["platform"] = json!(platform);
    }
    let response = call(host, request, Some(Duration::from_secs(cfg.vm_timeout()?)))?;
    if response["architecture"] != "x86_64" || response["hypervisor"] != "kvm" {
        return Err(Error::blocked("runner platform proof is invalid"));
    }
    if !host_only {
        let manifest = &response["manifest"];
        if manifest["platform"] != platform.as_str()
            || manifest["architecture"] != "x86_64"
            || manifest["verified"] != true
        {
            return Err(Error::blocked("runner template proof is invalid"));
        }
        if manifest["controller_public_key_sha256"] != sha256(key.as_bytes()) {
            return Err(Error::blocked(
                "template does not authorize this controller guest key",
            ));
        }
        let hash = response["template_sha256"]
            .as_str()
            .filter(|s| crate::lowercase_sha256(s))
            .ok_or_else(|| Error::blocked("invalid runner template hash"))?;
        if let Some(run) = run {
            write_json(&run.results()?.join("runner-doctor.json"), &response)?;
            run.edit(|s| s.runner_template_sha256 = Some(hash.into()))?;
        }
    }
    Ok(payload)
}

pub fn template(
    cfg: &Config,
    platform: Platform,
    host: &str,
    action: &str,
    replace: bool,
) -> Result<()> {
    if !matches!(action, "prepare" | "verify") || platform == Platform::Macos {
        return Err(Error::usage("invalid KVM template operation"));
    }
    let result = call(
        host,
        json!({
            "action":format!("template-{action}"), "platform":platform,
            "payload_sha256":fingerprint(cfg)?, "public_key":public_key(cfg)?, "replace":replace,
        }),
        None,
    )?;
    writeln!(io::stdout(), "{result}")?;
    Ok(())
}

fn lease_address(ip: &Value) -> Option<Ipv4Addr> {
    let address = ip.as_str()?.parse::<Ipv4Addr>().ok()?;
    matches!(address.octets(), [192, 168, 153, 2..=254]).then_some(address)
}

fn guest_address(worker: &WorkerRun<'_>) -> Result<Ipv4Addr> {
    let mut deadline = lifecycle::Deadline::new(worker.run.config.vm_timeout()?);
    while deadline.next_attempt()? {
        let state = worker.live_state(deadline.remaining())?;
        if let Some(ip) = lease_address(&state["ip"]) {
            return Ok(ip);
        }
    }
    Err(Error::blocked(
        "no unique live DHCP lease for the recorded guest",
    ))
}

pub fn up(run: &Run, startup: Startup) -> Result<()> {
    let payload_sha256 = preflight(&run.config, run.platform, &run.host, Some(run), false)?;
    let state = run.state()?;
    let worker = WorkerRun::new(run, &state)?;
    let template_sha256 = state
        .runner_template_sha256
        .as_deref()
        .filter(|s| crate::lowercase_sha256(s))
        .ok_or_else(|| Error::blocked("missing verified runner template hash"))?;
    let lease_seconds = state.context()?.runner_lease_seconds;
    if !(60..=3600).contains(&lease_seconds) {
        return Err(Error::blocked("invalid runner lease duration"));
    }
    run.begin_with(startup, |_| {})?;
    let created = worker.call(
        Action::Up {
            payload_sha256,
            template_sha256,
            lease_seconds,
        },
        None,
    )?;
    write_json(&run.results()?.join("runner-created.json"), &created)?;
    if created["status"] != "starting"
        || created["vm_name"] != run.identity.vm
        || created["template_sha256"] != template_sha256
    {
        return Err(Error::blocked(
            "the runner did not confirm the requested clone",
        ));
    }
    let ip = guest_address(&worker)?;
    lifecycle::verify_guest(run, ip.into(), |probe| match run.platform {
        Platform::Linux => linux::readiness(run, &probe.stdout),
        Platform::Windows => windows_ready(run),
        Platform::Macos => Err(Error::blocked("unsupported KVM platform")),
    })
}

fn windows_ready(run: &Run) -> Result<Guest> {
    // Check the machine and evaluation in one leased request before shipping
    // any helpers. Persist the original license fields, never a product key.
    const INVENTORY: &str = r#"
$ErrorActionPreference = 'Stop'
$items = @(Get-CimInstance SoftwareLicensingProduct | Where-Object {
  $_.ApplicationID -eq "55c92734-d682-4d71-983e-d6ec3f16059f" -and
  -not $_.LicenseIsAddon -and -not [string]::IsNullOrWhiteSpace($_.PartialProductKey)
})
if ($items.Count -ne 1) { throw "Ambiguous Windows license" }
[ordered]@{
  architecture=$env:PROCESSOR_ARCHITECTURE
  caption=(Get-CimInstance Win32_OperatingSystem -Property Caption).Caption
  license=$items[0] | Select-Object LicenseStatus,GracePeriodRemaining,EvaluationEndDate
} | ConvertTo-Json -Compress -Depth 3"#;
    #[derive(Deserialize)]
    struct Inventory {
        architecture: String,
        caption: String,
        license: Value,
    }
    let raw = transport::remote(run, &transport::windows_script(INVENTORY))?;
    let system: Inventory = crate::json::parse_object(raw)
        .ok_or_else(|| Error::blocked("invalid Windows guest inventory"))?;
    if system.architecture != "AMD64" {
        return Err(Error::blocked("Windows guest architecture is not AMD64"));
    }
    if system.caption.trim().is_empty() || !system.license.is_object() {
        return Err(Error::blocked("incomplete Windows guest inventory"));
    }
    let license = system.license;
    write_json(&run.results()?.join("windows-license.json"), &license)?;
    let active = match license["LicenseStatus"].as_u64() {
        Some(1) => true,
        Some(2 | 3 | 6) => license["GracePeriodRemaining"]
            .as_u64()
            .is_some_and(|minutes| minutes > 0),
        _ => false,
    };
    if !active {
        return Err(Error::blocked(
            "Windows evaluation is not activated or has expired",
        ));
    }
    windows::prepare_console(run, None)?;
    windows::readiness(run)?;
    Ok(Guest {
        ready_at: crate::now(),
        architecture: "x86_64".into(),
        guest_version: system.caption,
        guest_session: Some("interactive-console".into()),
        ui_driver_version: Some(crate::pins::WINAPP_VERSION.into()),
        fusion: None,
    })
}

fn cleanup_proven(result: &Value, keep: bool) -> bool {
    if keep {
        return result["status"] == "kept";
    }
    let proof = &result["cleanup_proof"];
    // A disconnected SSH client cannot withdraw a start request already
    // in flight. Its cancellation and durable fence are one receipt.
    let cancellation = (proof.get("never_created"), proof.get("start_fenced"));
    result["status"] == "deleted"
        && matches!(
            cancellation,
            (None, None) | (Some(Value::Bool(true)), Some(Value::Bool(true)))
        )
        && ["domain_absent", "qemu_absent", "disk_absent"]
            .iter()
            .all(|k| proof[k] == true)
}

pub fn down(run: &Run, keep: bool) -> Result<()> {
    let state = run.state()?;
    let response = WorkerRun::new(run, &state)?.call(Action::Down { keep }, None)?;
    write_json(&run.recovery_dir().join("runner-cleanup.json"), &response)?;
    if !cleanup_proven(&response, keep) {
        return Err(Error::blocked("remote runner did not prove cleanup"));
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn leases_select_only_worker_guest_addresses() {
        for last in 0..=255 {
            let ip = json!(format!("192.168.153.{last}"));
            assert_eq!(lease_address(&ip).is_some(), (2..=254).contains(&last));
        }
        for invalid in ["192.168.154.8", "192.168.153.999", "guest", "127.0.0.1"] {
            assert_eq!(lease_address(&json!(invalid)), None);
        }
    }

    #[test]
    fn only_a_complete_deletion_proof_or_requested_retention_is_successful() {
        let proof = json!({"status":"deleted","cleanup_proof":{
            "domain_absent":true, "disk_absent":true, "qemu_absent":true
        }});
        assert!(cleanup_proven(&proof, false));
        assert!(!cleanup_proven(&proof, true));
        for key in [
            "domain_absent",
            "disk_absent",
            "qemu_absent",
            "never_created",
        ] {
            for invalid in [Value::Null, json!(false), json!("true"), json!(1)] {
                let mut corrupted = proof.clone();
                corrupted["cleanup_proof"][key] = invalid;
                assert!(!cleanup_proven(&corrupted, false));
            }
        }
        let mut cancelled = proof.clone();
        cancelled["cleanup_proof"]["never_created"] = json!(true);
        assert!(!cleanup_proven(&cancelled, false));
        for invalid in [Value::Null, json!(false), json!("true"), json!(1)] {
            cancelled["cleanup_proof"]["start_fenced"] = invalid;
            assert!(!cleanup_proven(&cancelled, false));
        }
        cancelled["cleanup_proof"]["start_fenced"] = json!(true);
        assert!(cleanup_proven(&cancelled, false));
        cancelled["cleanup_proof"]
            .as_object_mut()
            .unwrap()
            .remove("never_created");
        assert!(!cleanup_proven(&cancelled, false));
        let kept = json!({"status":"kept"});
        assert!(cleanup_proven(&kept, true));
        assert!(!cleanup_proven(&kept, false));
    }

    #[test]
    fn remote_hosts_have_a_single_safe_token() {
        assert!(host_valid("runner-2.invalid"));
        for bad in [
            "local", "", "a%b", "-x", "a;echo", "a b", "a\tb", "a\nb", "a$HOME",
        ] {
            assert!(!host_valid(bad));
        }
    }
}

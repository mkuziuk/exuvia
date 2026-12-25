//! Local Tart prerequisites. A run selects its template from the persisted
//! profile. The target map is never consulted while operating on a run.

use std::{
    path::{Path, PathBuf},
    process::Command,
    thread,
    time::Duration,
};

use serde_json::Value;

use super::{Inventory, Power, inventory};
use crate::{
    Config, Error, Platform, Result, Run, checked_path, command_path, env_or, need_command, pins,
    read_json, transport,
};

pub fn template(platform: Platform, linux_x64: bool) -> Result<(&'static str, &'static str)> {
    match (platform, linux_x64) {
        (Platform::Macos, false) => Ok((pins::TEMPLATE_NAME, "template-manifest.json")),
        (Platform::Linux, false) => Ok((pins::LINUX_TEMPLATE_NAME, "template-manifest-linux.json")),
        (Platform::Linux, true) => Ok((
            pins::LINUX_X64_TEMPLATE_NAME,
            "template-manifest-linux-x64.json",
        )),
        _ => Err(Error::blocked("invalid local Tart profile")),
    }
}

pub(super) fn binary(cfg: &Config) -> Result<PathBuf> {
    // launchctl needs an absolute path even when the caller uses PATH.
    let requested = env_or("MACLAB_TART_BIN", "");
    if !requested.is_empty() {
        return Ok(std::path::absolute(command_path(&requested)?)?);
    }
    let bundled = cfg.home.join(format!(
        ".tools/tart-{}/tart.app/Contents/MacOS/tart",
        pins::TART_VERSION
    ));
    if bundled.is_file() {
        return command_path(checked_path(&bundled)?);
    }
    let path = command_path("tart")
        .map_err(|_| Error::blocked("Tart is not installed; run bin/bootstrap-host"))?;
    Ok(std::path::absolute(path)?)
}

fn version(text: &str) -> Option<[u32; 3]> {
    let (core, _) = text.split_once('-').unwrap_or((text, ""));
    let mut parts = [0; 3];
    for (index, part) in core.split('.').enumerate() {
        *parts.get_mut(index)? = part.parse().ok()?;
    }
    Some(parts)
}

fn verified(manifest: &Value, platform: Platform, x64: bool, name: &str) -> bool {
    if manifest["template"] != name || manifest["tart_version"] != pins::TART_VERSION {
        return false;
    }
    match platform {
        Platform::Macos => {
            let pair = (
                manifest["source"].as_str(),
                manifest["peekaboo_version"].as_str(),
            );
            manifest["vision_proof"] == "passed"
                && manifest["peekaboo_team_id"] == pins::PEEKABOO_TEAM_ID
                && matches!(
                    pair,
                    (Some(pins::TAHOE_SOURCE), Some(pins::PEEKABOO_VERSION))
                        | (
                            Some(pins::PREVIOUS_TAHOE_SOURCE),
                            Some(pins::PREVIOUS_PEEKABOO_VERSION)
                        )
                )
        }
        Platform::Linux => {
            manifest["source"] == pins::UBUNTU_SOURCE
                && manifest["architecture"] == "aarch64"
                && manifest["display"] == pins::LINUX_DISPLAY
                && manifest["session_type"] == "x11"
                && manifest["ui_proof"] == "passed"
                && if x64 {
                    manifest["translation"] == "rosetta"
                        && manifest["x64_proof"] == "passed"
                        && manifest["fixture_sha256"]
                            .as_str()
                            .is_some_and(crate::lowercase_sha256)
                } else {
                    manifest["translation"].is_null()
                }
        }
        Platform::Windows => false,
    }
}

pub(super) fn host(cfg: &Config, platform: Platform) -> Result<(PathBuf, String)> {
    if !cfg.supports_local_host(crate::Backend::Tart) {
        return Err(Error::blocked("Exuvia requires Apple Silicon macOS"));
    }
    for command in [&cfg.ssh_bin, &cfg.scp_bin, &cfg.security, &cfg.launchctl] {
        need_command(command)?;
    }
    if platform == Platform::Linux
        && !pins::UBUNTU_SOURCE
            .strip_prefix("ghcr.io/")
            .and_then(|image| image.split_once("@sha256:"))
            .is_some_and(|(image, digest)| !image.is_empty() && crate::lowercase_sha256(digest))
    {
        return Err(Error::blocked(
            "MACLAB_UBUNTU_SOURCE must be an immutable OCI digest",
        ));
    }
    let codex = command_path("codex")?;
    let (codex, tart) = thread::scope(|scope| -> Result<_> {
        let tart_version = thread::Builder::new().spawn_scoped(scope, || -> Result<_> {
            let path = binary(cfg)?;
            let output = transport::vm_probe(cfg, Command::new(&path).arg("--version"))?;
            Ok((path, output))
        })?;
        let limit = Duration::from_secs(cfg.vm_timeout().unwrap_or(30));
        let codex = transport::exchange(Command::new(codex).arg("--version"), None, Some(limit));
        let tart = tart_version
            .join()
            .map_err(|_| Error::blocked("Tart version probe failed"))?;
        match codex {
            Err(error) if error.code == 124 => Err(Error::blocked("Codex version probe timed out")),
            _ => Ok((codex?, tart)),
        }
    })?;
    let text = String::from_utf8_lossy(&codex.stdout);
    let found = text.split_whitespace().next_back().unwrap_or_default();
    if !codex.status.success()
        || !version(found)
            .zip(version(pins::MIN_CODEX_VERSION))
            .is_some_and(|(actual, minimum)| actual >= minimum)
    {
        return Err(Error::blocked(format!(
            "Codex {} or newer is required",
            pins::MIN_CODEX_VERSION
        )));
    }
    let (tart, output) = tart?;
    let reported = String::from_utf8_lossy(&output.stdout);
    if !output.status.success() || reported.trim() != pins::TART_VERSION {
        return Err(Error::blocked(format!(
            "Tart {} is pinned; found {}",
            pins::TART_VERSION,
            reported.trim()
        )));
    }
    cfg.require_keys()?;
    if platform == Platform::Macos && !cfg.home.join("skills/exuvia/SKILL.md").is_file() {
        return Err(Error::blocked("checkout is missing skills/exuvia/SKILL.md"));
    }
    Ok((tart, found.to_owned()))
}

pub(super) struct VerifiedTemplate {
    pub name: &'static str,
    pub inventory: Inventory,
    pub peekaboo: Option<String>,
}

pub(super) fn verified_template(
    cfg: &Config,
    platform: Platform,
    linux_x64: bool,
    run: Option<&Run>,
    tart: &Path,
) -> Result<VerifiedTemplate> {
    let (name, filename) = template(platform, linux_x64)?;
    let path = cfg.state.join(filename);
    if let Some(run) = run {
        let state = run.state()?;
        if state.template_name.as_deref() != Some(name)
            || state.template_manifest.as_deref() != Some(checked_path(&path)?)
        {
            return Err(Error::blocked(
                "recorded Tart template does not match the run mode",
            ));
        }
    }
    // Take the inventory last, but keep the missing-template diagnosis when
    // a new installation has neither a VM nor its verification manifest.
    let manifest = (path.is_file() && !path.is_symlink()).then(|| read_json(&path));
    let listed = inventory(cfg, tart)?;
    if listed.power(name) == Power::Absent {
        return Err(Error::blocked(format!(
            "template {name} is missing; see docs/template-setup.md"
        )));
    }
    let manifest = manifest
        .transpose()?
        .filter(|m| verified(m, platform, linux_x64, name))
        .ok_or_else(|| Error::blocked("Tart template verification manifest is stale or invalid"))?;
    Ok(VerifiedTemplate {
        name,
        inventory: listed,
        peekaboo: manifest["peekaboo_version"].as_str().map(String::from),
    })
}

pub fn doctor(
    cfg: &Config,
    platform: Platform,
    linux_x64: bool,
    host_only: bool,
    run: Option<&Run>,
) -> Result<String> {
    template(platform, linux_x64)?;
    let (tart, found) = host(cfg, platform)?;
    let kind = if platform == Platform::Linux {
        "Linux "
    } else {
        ""
    };
    let mut report = format!(
        "PASS: {kind}host prerequisites\nCODEX_VERSION={found}\nTART_VERSION={}",
        pins::TART_VERSION
    );
    if !host_only {
        let template = verified_template(cfg, platform, linux_x64, run, &tart)?;
        report.push_str(&format!("\nTEMPLATE={}", template.name));
    }
    Ok(report)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn codex_version_is_dotted_numeric() {
        assert!(version("1.0") > version("0.145.0"));
        assert_eq!(version("0.145.0-beta.3"), version("0.145.0"));
        for malformed in ["no", "0.", "x.0.0", "999.0.0.0"] {
            assert_eq!(version(malformed), None);
        }
    }

    #[test]
    fn macos_requires_one_complete_verified_image_and_driver_pair() {
        let name = pins::TEMPLATE_NAME;
        let mut manifest = json!({
            "template":name, "source":pins::TAHOE_SOURCE, "tart_version":pins::TART_VERSION,
            "peekaboo_version":pins::PEEKABOO_VERSION, "peekaboo_team_id":pins::PEEKABOO_TEAM_ID,
            "vision_proof":"passed"
        });
        assert!(verified(&manifest, Platform::Macos, false, name));
        manifest["source"] = json!(pins::PREVIOUS_TAHOE_SOURCE);
        assert!(!verified(&manifest, Platform::Macos, false, name));
        manifest["peekaboo_version"] = json!(pins::PREVIOUS_PEEKABOO_VERSION);
        assert!(verified(&manifest, Platform::Macos, false, name));
        manifest["peekaboo_team_id"] = json!("another-signer");
        assert!(!verified(&manifest, Platform::Macos, false, name));
    }

    #[test]
    fn linux_translation_requires_the_proved_profile() {
        let name = pins::LINUX_X64_TEMPLATE_NAME;
        let mut manifest = json!({
            "template": name, "source": pins::UBUNTU_SOURCE, "tart_version": pins::TART_VERSION,
            "architecture":"aarch64", "session_type":"x11", "display":pins::LINUX_DISPLAY,
            "ui_proof":"passed", "translation":"rosetta", "x64_proof":"passed", "fixture_sha256":"a".repeat(64)
        });
        assert!(verified(&manifest, Platform::Linux, true, name));
        assert!(!verified(&manifest, Platform::Linux, false, name));
        manifest["fixture_sha256"] = json!("x".repeat(64));
        assert!(!verified(&manifest, Platform::Linux, true, name));
        manifest["translation"] = Value::Null;
        assert!(!verified(&manifest, Platform::Linux, true, name));
    }
}

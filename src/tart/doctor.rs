//! Local Tart prerequisites. A run selects its template from the persisted
//! profile. The target map is never consulted while operating on a run.

use std::{path::PathBuf, process::Command};

use serde_json::Value;

use super::{Power, inventory};
use crate::{
    Config, Error, Platform, Result, Run, checked_path, command_path, env_or, need_command, pins,
    read_json,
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
            manifest["peekaboo_version"] == pins::PEEKABOO_VERSION
                && manifest["vision_proof"] == "passed"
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

pub fn doctor(
    cfg: &Config,
    platform: Platform,
    linux_x64: bool,
    host_only: bool,
    run: Option<&Run>,
) -> Result<String> {
    let (name, filename) = template(platform, linux_x64)?;
    if !cfg!(all(target_os = "macos", target_arch = "aarch64")) {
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
    let codex = Command::new(command_path("codex")?)
        .arg("--version")
        .output()?;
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
    let tart = binary(cfg)?;
    let output = crate::transport::vm_probe(cfg, Command::new(&tart).arg("--version"))?;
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
        let path = cfg.state.join(filename);
        if let Some(run) = run {
            let state = run.state()?;
            if state["template_name"] != name || state["template_manifest"] != checked_path(&path)?
            {
                return Err(Error::blocked(
                    "recorded Tart template does not match the run mode",
                ));
            }
        }
        if inventory(cfg, &tart, name)? == Power::Absent {
            return Err(Error::blocked(format!(
                "template {name} is missing; see docs/template-setup.md"
            )));
        }
        if !path.is_file()
            || path.is_symlink()
            || !verified(&read_json(&path)?, platform, linux_x64, name)
        {
            return Err(Error::blocked(
                "Tart template verification manifest is stale or invalid",
            ));
        }
        report.push_str(&format!("\nTEMPLATE={name}"));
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

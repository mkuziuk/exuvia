//! Render from a single snapshot. Only a proved deletion can be reported as a
//! pass. Rerenders repeat the video proof, even for an earlier passing verdict.

use std::{
    collections::BTreeSet,
    fs,
    io::{self, Write},
    path::Path,
};

use chrono::DateTime;
use serde_json::{Value, json};

use crate::{
    Backend, Error, Outcome, Platform, Result, Run, Status, atomic_write, create, lock, now,
    run::secret_bearing, safe_name, safe_relative, sha256_hex, timeline, video,
};

fn field(name: &str, value: &str) -> String {
    // Metadata can contain backticks or newlines. Keep it inside one code span.
    let text = value.replace(['\n', '\r'], " ");
    if !text.contains('`') {
        return format!("- {name}: `{text}`");
    }
    let longest = text.split(|c| c != '`').map(str::len).max().unwrap_or(0);
    let fence = "`".repeat(longest + 1);
    format!("- {name}: {fence} {text} {fence}")
}

fn value(data: &Value, fallback: &str) -> String {
    match data {
        Value::String(s) if !s.is_empty() => s.clone(),
        Value::Bool(_) | Value::Number(_) => data.to_string(),
        _ => fallback.to_owned(),
    }
}

fn coverage(run: &Run, lines: &mut Vec<String>) {
    if run.backend == Backend::Kvm {
        lines.push("- Fidelity: native x64 CPU/OS in a disposable KVM guest; graphics and hardware behavior remain VM-specific".into());
        if run.platform == Platform::Linux {
            lines.push("- Display protocol: X11; Wayland is not covered".into());
        }
    } else if run.platform == Platform::Linux {
        if run.linux_x64 {
            lines.push(
                "- Fidelity: x64 application smoke check using Rosetta on Ubuntu ARM64".into(),
            );
            lines.push(
                "- Coverage excludes native x64 kernel, driver and performance behavior.".into(),
            );
        } else {
            lines.push(
                "- Fidelity: arm64 smoke gate only; this is not native x64 release coverage".into(),
            );
        }
        lines.push(
            "- Display protocol: forced X11; Ubuntu's default Wayland path is not covered".into(),
        );
    } else if run.platform == Platform::Windows {
        lines.push("- Fidelity: Windows 11 ARM smoke gate only".into());
        lines.push("- x64 emulation limitations: does not cover native x64 drivers, shell extensions, native libraries, GPU behavior, or performance".into());
    }
    if run.platform == Platform::Windows {
        lines.push(
            "- Windows UI checks require an unlocked console and use the WinApp public preview."
                .into(),
        );
    }
}

fn metadata(run: &Run, s: &Value, checksum: &str) -> Vec<String> {
    let fields = |spec: &[(&str, &str, &str)], lines: &mut Vec<String>| {
        for &(name, key, fallback) in spec {
            let text = value(&s[key], fallback);
            if !text.is_empty() {
                lines.push(field(name, &text));
            }
        }
    };
    let mut lines = vec![
        field("Run ID", &run.id),
        field("Platform", run.platform.as_str()),
        field("Hypervisor", run.backend.as_str()),
        field("Execution host", &run.host),
    ];
    let shell = if run.platform == Platform::Windows {
        "powershell.exe"
    } else {
        "posix"
    };
    fields(
        &[
            ("Template", "template_name", "unknown"),
            ("Template manifest", "template_manifest", "not recorded"),
            ("Template VMX", "template_vmx", ""),
            ("VM", "vm_name", "not recorded"),
            ("SSH user", "ssh_user", run.config.ssh_user.as_str()),
            (
                "SSH authentication",
                "ssh_authentication",
                "public-key-only",
            ),
            ("Remote shell", "remote_shell", shell),
            ("UI driver", "ui_driver", "not recorded"),
            ("Guest version", "guest_version", "not recorded"),
            ("Architecture", "architecture", "not recorded"),
            ("Guest build", "guest_build", ""),
            ("Guest update level", "guest_update_level", ""),
            ("Guest tools", "guest_tools_version", ""),
            ("UI driver version", "ui_driver_version", ""),
            ("Fusion VMX", "vmx_path", ""),
            ("Fusion snapshot", "fusion_snapshot", ""),
        ],
        &mut lines,
    );
    coverage(run, &mut lines);
    let origin = create::report_origin(s["origin"].as_str().unwrap_or_default());
    lines.push(field("Repository", &value(&s["repo"], "unknown")));
    lines.push(field(
        "Origin",
        if origin.is_empty() { "none" } else { &origin },
    ));
    lines.push(format!(
        "{} (dirty: {})",
        field("Revision", &value(&s["revision"], "unknown")),
        s["dirty"]
            .as_bool()
            .map_or_else(|| "unknown".into(), |d| d.to_string())
    ));
    fields(
        &[
            ("Artifact", "artifact", "not installed"),
            ("Artifact architecture", "artifact_architecture", ""),
            ("x64-emulated smoke", "x64_emulated_smoke", ""),
            ("Cleanup", "status", "unknown"),
        ],
        &mut lines,
    );
    let secret = secret_bearing(s).ok();
    lines.push(field(
        "Secret-bearing",
        match secret {
            Some(true) => "true",
            Some(false) => "false",
            None => "unknown",
        },
    ));
    if secret == Some(true) {
        let aliases: BTreeSet<_> = s["secret_uses"]
            .as_array()
            .into_iter()
            .flatten()
            .filter_map(|event| event["alias"].as_str())
            .filter(|alias| safe_name(alias, 64))
            .collect();
        let aliases = aliases.into_iter().collect::<Vec<_>>().join(", ");
        let names = if aliases.is_empty() { "none" } else { &aliases };
        lines.push(field("Keychain aliases", names) + " (values omitted)");
        lines.push(match run.platform {
            Platform::Linux => "- Sensitive evidence: application journals, coredumps, session errors, and application unit logs omitted",
            Platform::Windows => "- Sensitive evidence: Windows Event Logs, Windows Error Reporting (WER), PowerShell logs, and application logs omitted",
            Platform::Macos => "- Sensitive evidence: application unified logs and diagnostic-report archives omitted",
        }.into());
    }
    if !checksum.is_empty() {
        lines.push(field("Artifact checksum", checksum));
    }
    lines
}

fn timings(s: &Value) -> Vec<String> {
    let started = s["started_at"].as_str().unwrap_or_default();
    let start = DateTime::parse_from_rfc3339(started).ok();
    let started = start.map_or("unknown", |_| started);
    let mut lines = vec![format!("- Artifact-ready/run-created: {started}")];
    for (name, key, suffix) in [
        ("VM ready", "ready_at", ""),
        ("Artifact installed", "installed_at", " cumulative"),
        ("App launched", "app_launched_at", " cumulative"),
        ("Evidence collected", "collected_at", " cumulative"),
        ("Cleanup finished", "finished_at", " total"),
    ] {
        let Some(at) = s[key].as_str().filter(|t| !t.is_empty()) else {
            continue;
        };
        let duration = start
            .zip(DateTime::parse_from_rfc3339(at).ok())
            .filter(|(from, to)| to >= from)
            .map(|(from, to)| (to - from).num_seconds());
        let Some(seconds) = duration else {
            lines.push(format!("- {name}: unavailable"));
            continue;
        };
        lines.push(format!("- {name}: {at} ({seconds}s{suffix})"));
        if key == "finished_at" {
            lines.push(
                if seconds > 720 {
                    "- Timing: exceeded the 12-minute functional baseline"
                } else {
                    "- Harness acceptance: within 12-minute functional baseline"
                }
                .into(),
            );
        }
    }
    lines
}

fn recording(s: &Value, valid: bool) -> Option<String> {
    let video = s.get("video")?;
    Some(
        match (valid, video["status"].as_str(), secret_bearing(s).ok()) {
            (true, Some("saved"), Some(false)) => format!(
                "- [Guest recording](evidence/recording.mp4) (silent H.264, {}s, {} bytes)",
                video["duration_seconds"], video["bytes"]
            ),
            (true, Some("omitted"), Some(true)) => {
                "- Guest recording discarded before credential entry.".into()
            }
            _ => "- Guest recording unavailable or unverified.".into(),
        },
    )
}

fn pass_blocker(s: &Value, video_valid: bool) -> Option<&'static str> {
    if s["status"] != Status::Deleted.as_str() {
        return Some("VM deletion has not been proved.");
    }
    let timestamp = |key: &str| {
        s[key]
            .as_str()
            .is_some_and(|at| DateTime::parse_from_rfc3339(at).is_ok())
    };
    if !timestamp("ready_at") {
        return Some("Guest readiness was never confirmed.");
    }
    if s.get("install_pending").is_some() {
        return Some("The last guest installation was never confirmed.");
    }
    let start =
        s.get("app_start_requested_at").is_some() || s.get("app_start_completed_at").is_some();
    if s.get("launch_token") == Some(&Value::Null) {
        return Some("Application setup did not complete.");
    }
    if start || (s.get("launch_token").is_some() && s.get("installed_app").is_some()) {
        let token = |key: &str| s[key].as_str().is_some_and(|v| !v.trim().is_empty());
        if (start && (!timestamp("app_start_requested_at") || !timestamp("app_start_completed_at")))
            || s["app_launched"] != true
            || !timestamp("app_launched_at")
            || !token("installed_app")
            || !token("launched_app")
            || s.get("launch_token")
                .is_some_and(|value| value != &s["installed_app"])
        {
            return Some("Application setup did not complete.");
        }
    }
    if s.get("blocked_reason").is_some() {
        return Some("Startup was blocked.");
    }
    if secret_bearing(s).is_err() || crate::run::unconfirmed_credential(s) {
        return Some("Credential safety could not be proved.");
    }
    if s.get("collect_start_at").is_some() && !timestamp("collected_at") {
        return Some("Diagnostic collection did not complete.");
    }
    if !video_valid {
        return Some("Requested guest video is missing or invalid.");
    }
    None
}

fn artifact_checksum(s: &Value, result: &Path) -> Result<String> {
    let Some(artifact) = s["artifact"].as_str() else {
        return Ok(String::new());
    };
    if let Some(checksum) = s.get("artifact_sha256") {
        return checksum
            .as_str()
            .filter(|v| sha256_hex(v))
            .map(str::to_owned)
            .ok_or_else(|| Error::blocked("invalid installed artifact checksum"));
    }
    // Older releases stored only the most recent staging attempt. A failed
    // reinstall must never attach that checksum to an earlier application.
    let file = safe_relative(result, "install/artifact.sha256")?;
    if file.is_file() {
        let line = fs::read_to_string(file)?;
        if let Some((digest, path)) = line.trim_end_matches('\n').split_once("  ")
            && sha256_hex(digest)
            && path == artifact
        {
            return Ok(digest.into());
        }
    }
    Ok(String::new())
}

pub fn report(
    run: &Run,
    mut outcome: Outcome,
    summary: &str,
    request: Option<&Path>,
    details: Option<&Path>,
) -> Result<()> {
    if !run.has_results() {
        return Err(Error::blocked("original evidence directory is unavailable"));
    }
    for (label, file) in [("request", request), ("details", details)] {
        if let Some(path) = file
            && !path.is_file()
        {
            return Err(Error::usage(format!(
                "{label} file does not exist: {}",
                path.display()
            )));
        }
    }
    let s = run.state()?;
    let video_valid = if s.get("video").is_some() {
        video::check(run)
    } else {
        video::check_absent(run).is_ok()
    };
    let blocked = pass_blocker(&s, video_valid)
        .or_else(|| {
            (!matches!(
                lock::reserved(&run.config, run.platform, &run.id),
                Ok(false)
            ))
            .then_some("The platform reservation has not been released.")
        })
        .filter(|_| matches!(outcome, Outcome::Pass | Outcome::PassWithRetry));
    let summary = if let Some(reason) = blocked {
        outcome = Outcome::Blocked;
        format!("{reason} {summary}")
    } else {
        summary.to_owned()
    };
    let checksum = artifact_checksum(&s, run.results()?)?;
    let mut sections = vec![
        format!("# Exuvia report: {outcome}"),
        summary,
        "## Run".into(),
        metadata(run, &s, &checksum).join("\n"),
        "## Timings".into(),
        timings(&s).join("\n"),
    ];
    sections.push(match details {
        Some(path) => format!(
            "## Test details\n\n{}\n## Evidence",
            fs::read_to_string(path)?
        ),
        None => "## Evidence".into(),
    });
    timeline::render(&run.id, run.results()?)?;
    let saved = safe_relative(run.results()?, "executed-request.md")?;
    if let Some(path) = request
        && path.canonicalize()? != saved
    {
        atomic_write(&saved, &fs::read(path)?)?;
    }
    let mut links = vec!["- [Action timeline](timeline.md)".into()];
    links.extend(recording(&s, video_valid));
    if saved.is_file() {
        links.push("- [Executed request](executed-request.md)".into());
    }
    sections.push(links.join("\n"));
    sections.push("See `evidence/`, `install/`, `logs/`, and the platform readiness JSON files beside this report.\n".into());

    let output = run.results()?.join("report.md");
    atomic_write(&output, sections.join("\n\n").as_bytes())?;
    run.update(json!({"outcome": outcome, "reported_at": now()}))?;
    writeln!(io::stdout(), "{}", output.display())?;
    if let Some(reason) = blocked {
        return Err(Error::blocked(reason));
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_a_proved_safe_run_can_pass() {
        let mut s = json!({"status":"deleted","ready_at":"2025-01-01T00:00:00Z"});
        assert_eq!(pass_blocker(&s, true), None);
        assert!(pass_blocker(&s, false).is_some());
        for state in ["created", "running", "kept", "cleanup_failed"] {
            s["status"] = json!(state);
            assert!(pass_blocker(&s, true).is_some());
        }
        for invalid in [
            json!({"ready_at":null}),
            json!({"ready_at":"invalid"}),
            json!({"blocked_reason":"startup failed"}),
            json!({"install_pending":"2025-01-01T00:00:00Z"}),
            json!({"app_start_requested_at":"2025-01-01T00:00:00Z"}),
            json!({"app_start_completed_at":"2025-01-01T00:00:00Z"}),
            json!({"secret_pending_fields":["bad"]}),
            json!({"collect_start_at":"2025-01-01T00:00:00Z","collected_at":null}),
            json!({"secret_bearing":"false"}),
            json!({"secret_bearing":true, "secret_cleanup":"unsafe"}),
            json!({"secret_bearing":false, "secret_uses":[{"alias":"test"}]}),
            json!({"video":{"status":"omitted"}}),
            json!({"secret_uses":false}),
        ] {
            let mut run = json!({"status":"deleted","ready_at":"2025-01-01T00:00:00Z"});
            run.as_object_mut()
                .unwrap()
                .extend(invalid.as_object().unwrap().clone());
            assert!(pass_blocker(&run, true).is_some());
        }
    }

    #[test]
    fn checksum_belongs_to_the_installed_artifact() {
        let root = tempfile::tempdir().unwrap();
        let dir = root.path().join("install");
        fs::create_dir(&dir).unwrap();
        let old = "a".repeat(64);
        let new = "b".repeat(64);
        fs::write(
            dir.join("artifact.sha256"),
            format!("{new}  /tmp/B two.zip\n"),
        )
        .unwrap();
        let checksum = |state: Value| artifact_checksum(&state, root.path()).unwrap();
        assert_eq!(
            checksum(json!({"artifact":"/tmp/A.zip","artifact_sha256":old})),
            old
        );
        assert_eq!(checksum(json!({"artifact":"/tmp/A.zip"})), "");
        assert_eq!(checksum(json!({"artifact":"/tmp/B two.zip"})), new);
        assert_eq!(checksum(json!({})), "");
    }

    #[test]
    fn invalid_or_reversed_timestamps_cannot_prove_the_timing_baseline() {
        for end in ["invalid", "2024-01-01T00:00:00Z"] {
            let s = json!({"started_at":"2025-01-01T00:00:00Z", "finished_at":end});
            assert!(!timings(&s).join("\n").contains("within"));
        }
    }

    #[test]
    fn baseline_includes_exactly_twelve_minutes_across_midnight() {
        let mut s =
            json!({"started_at":"2024-12-31T23:59:59Z", "finished_at":"2025-01-01T00:11:59Z"});
        let exact = timings(&s).join("\n");
        assert!(exact.contains("720s total") && exact.contains("within"));
        s["finished_at"] = json!("2025-01-01T00:12:00Z");
        assert!(timings(&s).join("\n").contains("exceeded"));
    }
}

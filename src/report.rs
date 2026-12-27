//! Render from a single snapshot. Only a proved deletion can be reported as a
//! pass. Rerenders repeat the video proof, even for an earlier passing verdict.

use std::{
    collections::BTreeSet,
    fs,
    io::{self, Write},
    path::Path,
};

use crate::Timestamp;

use crate::{
    Backend, Error, Outcome, Platform, Result, Run, Status, atomic_write, create, lock, now,
    safe_name, safe_relative, state::RunState, timeline, video,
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

fn metadata(run: &Run, s: &RunState, secret: Option<bool>) -> Result<Vec<String>> {
    let context = s.context()?;
    let mut lines = vec![
        field("Run ID", &run.id),
        field("Platform", run.platform.as_str()),
        field("Hypervisor", run.backend.as_str()),
        field("Execution host", &run.host),
        field("Template", &context.template_name),
        field("Template manifest", &context.template_manifest),
        field("VM", &s.vm_name),
        field("SSH user", &context.ssh_user),
        field("SSH authentication", &context.ssh_authentication),
        field("Remote shell", context.remote_shell.as_str()),
        field("UI driver", &context.ui_driver),
    ];
    let guest = s.guest();
    let fusion = guest.and_then(|g| g.fusion.as_ref());
    lines.push(field(
        "Guest version",
        guest.map_or("not recorded", |g| &g.guest_version),
    ));
    lines.push(field(
        "Architecture",
        guest.map_or("not recorded", |g| &g.architecture),
    ));
    for (name, observed) in [
        ("Guest build", fusion.map(|g| g.guest_build.as_str())),
        (
            "Guest update level",
            fusion.map(|g| g.guest_update_level.as_str()),
        ),
        (
            "Guest tools",
            fusion.map(|g| g.guest_tools_version.as_str()),
        ),
        (
            "UI driver version",
            guest.and_then(|g| g.ui_driver_version.as_deref()),
        ),
        ("Template VMX", s.template_vmx.as_deref()),
        ("Fusion VMX", s.vmx_path.as_deref()),
        ("Fusion snapshot", s.fusion_snapshot.as_deref()),
    ] {
        if let Some(value) = observed.filter(|v| !v.is_empty()) {
            lines.push(field(name, value));
        }
    }
    coverage(run, &mut lines);
    let origin = create::report_origin(&context.origin);
    lines.push(field("Repository", &context.repo));
    lines.push(field(
        "Origin",
        if origin.is_empty() { "none" } else { &origin },
    ));
    lines.push(format!(
        "{} (dirty: {})",
        field("Revision", &context.revision),
        context.dirty
    ));
    if let Some(receipt) = s.installation() {
        lines.push(field("Artifact", &receipt.artifact));
        lines.push(field("Artifact architecture", &receipt.architecture));
        if let Some(emulated) = receipt.x64_emulated {
            lines.push(field("x64-emulated smoke", &emulated.to_string()));
        }
        lines.push(field(
            "Artifact checksum",
            receipt
                .checksum(s.requires_transfer_proof())
                .unwrap_or("unverified"),
        ));
    } else {
        lines.push(field("Artifact", "not installed"));
    }
    lines.push(field("Cleanup", s.status().as_str()));
    lines.push(field(
        "Secret-bearing",
        match secret {
            Some(true) => "true",
            Some(false) => "false",
            None => "unknown",
        },
    ));
    if secret == Some(true) {
        let aliases: BTreeSet<_> = s
            .credential_aliases()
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
    Ok(lines)
}

fn timings(s: &RunState) -> Vec<String> {
    let start = s.context().ok().map(|ctx| &ctx.started_at);
    let started = start.map_or("unknown", Timestamp::as_str);
    let mut lines = vec![format!("- Artifact-ready/run-created: {started}")];
    let mut add = |name: &str, time: Option<&Timestamp>, suffix: &str| {
        let time = time?;
        let elapsed = start.and_then(|start| time.seconds_since(start));
        let at = time.as_str();
        lines.push(match elapsed {
            Some(seconds) => format!("- {name}: {at} ({seconds}s{suffix})"),
            None => format!("- {name}: unavailable"),
        });
        elapsed
    };
    add("VM ready", s.ready_at(), "");
    add(
        "Artifact installed",
        s.installation().map(|r| &r.installed_at),
        " cumulative",
    );
    add(
        "App launched",
        s.launch().map(|r| &r.launched_at),
        " cumulative",
    );
    add("Evidence collected", s.collected_at.as_ref(), " cumulative");
    if let Some(seconds) = add("Cleanup finished", s.finished_at(), " total") {
        lines.push(
            if seconds > 720 {
                "- Timing: exceeded the 12-minute functional baseline"
            } else {
                "- Harness acceptance: within 12-minute functional baseline"
            }
            .into(),
        );
    }
    lines
}

fn recording(s: &RunState, valid: bool, secret: Option<bool>) -> Option<String> {
    let video = s.video.as_ref()?;
    Some(match (valid, video, secret) {
        (
            true,
            video::Video::Saved {
                duration_seconds,
                bytes,
                ..
            },
            Some(false),
        ) => format!(
            "- [Guest recording]({}) (silent H.264, {duration_seconds}s, {bytes} bytes)",
            video::RECORDING
        ),
        (true, video::Video::Omitted {}, Some(true)) => {
            "- Guest recording discarded before credential entry.".into()
        }
        _ => "- Guest recording unavailable or unverified.".into(),
    })
}

fn pass_blocker(s: &RunState, video_valid: bool, secret: Option<bool>) -> Option<&'static str> {
    if s.status() != Status::Deleted {
        return Some("VM deletion has not been proved.");
    }
    let Some(guest) = s.guest() else {
        return Some("Guest readiness was never confirmed.");
    };
    if guest.guest_version.trim().is_empty() {
        return Some("Guest version was never confirmed.");
    }
    let Ok(target) = s.checked_target() else {
        return Some("The recorded execution target is invalid.");
    };
    if guest.architecture != target.architecture {
        return Some("Guest architecture does not match the recorded target.");
    }
    if let Some(reason) = s.application_blocker(&target) {
        return Some(reason);
    }
    if s.blocked_reason.is_some() {
        return Some("The controller recorded a blocked operation.");
    }
    if secret.is_none() || s.unconfirmed_credential() {
        return Some("Credential safety could not be proved.");
    }
    if s.collect_start_at.is_some() && s.collected_at.is_none() {
        return Some("Diagnostic collection did not complete.");
    }
    if !video_valid {
        return Some("Requested guest video is missing or invalid.");
    }
    None
}

pub(crate) struct Verification {
    pub blocker: Option<&'static str>,
    video_valid: bool,
    secret: Option<bool>,
}

/// One policy for publishing a report and accepting that report as executor
/// evidence. Consult the recorded state root, never the current target config.
pub(crate) fn verify(s: &RunState, state_dir: &Path, results: &fs::File) -> Verification {
    let secret = s.secret_bearing().ok();
    let video_valid = video::valid(s, results);
    let blocker = pass_blocker(s, video_valid, secret).or_else(|| {
        (!matches!(lock::reserved(state_dir, s.platform, &s.run_id), Ok(false)))
            .then_some("The platform reservation has not been released.")
    });
    Verification {
        blocker,
        video_valid,
        secret,
    }
}

pub fn report(
    run: &Run,
    s: &RunState,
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
    timeline::render(&run.id, run.results()?)?;
    let Verification {
        blocker,
        video_valid,
        secret,
    } = verify(s, &run.config.state, run.results_fd()?);
    let blocked = blocker.filter(|_| outcome.is_pass());
    let summary = if let Some(reason) = blocked {
        outcome = Outcome::Blocked;
        format!("{reason} {summary}")
    } else {
        summary.to_owned()
    };
    let mut sections = vec![
        format!("# Exuvia report: {outcome}"),
        summary,
        "## Run".into(),
        metadata(run, s, secret)?.join("\n"),
        "## Timings".into(),
        timings(s).join("\n"),
    ];
    sections.push(match details {
        Some(path) => format!(
            "## Test details\n\n{}\n## Evidence",
            fs::read_to_string(path)?
        ),
        None => "## Evidence".into(),
    });
    let saved = safe_relative(run.results()?, "executed-request.md")?;
    if let Some(path) = request
        && path.canonicalize()? != saved
    {
        atomic_write(&saved, &fs::read(path)?)?;
    }
    let mut links = vec!["- [Action timeline](timeline.md)".into()];
    links.extend(recording(s, video_valid, secret));
    if saved.is_file() {
        links.push("- [Executed request](executed-request.md)".into());
    }
    sections.push(links.join("\n"));
    sections.push("See `evidence/`, `install/`, `logs/`, and the platform readiness JSON files beside this report.\n".into());

    let output = run.results()?.join("report.md");
    atomic_write(&output, sections.join("\n\n").as_bytes())?;
    run.edit(|s| {
        s.outcome = Some(outcome);
        s.reported_at = Some(now());
    })?;
    writeln!(io::stdout(), "{}", output.display())?;
    if let Some(reason) = blocked {
        return Err(Error::blocked(reason));
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    const AT: &str = "2025-01-01T00:00:00Z";

    fn ready() -> RunState {
        let mut state = RunState::for_test();
        state.begin(now()).unwrap();
        state.ready(crate::lifecycle::Guest::for_test()).unwrap();
        state
    }

    fn deleted() -> RunState {
        let mut state = ready();
        state.stop().unwrap();
        state.finish(Status::Deleted).unwrap();
        state
    }

    fn can_pass(s: &RunState) -> bool {
        pass_blocker(s, true, s.secret_bearing().ok()).is_none()
    }

    #[test]
    fn only_a_proved_safe_run_can_pass() {
        let mut running = ready();
        assert!(!can_pass(&running));
        running.stop().unwrap();
        assert!(!can_pass(&running));
        running.finish(Status::Kept).unwrap();
        assert!(!can_pass(&running));
        running.stop().unwrap();
        running.finish(Status::CleanupFailed).unwrap();
        assert!(!can_pass(&running));
        running.stop().unwrap();
        running.finish(Status::Deleted).unwrap();
        assert!(can_pass(&running));
        assert!(pass_blocker(&running, false, Some(false)).is_some());
        let mut never_booted = RunState::for_test();
        never_booted.finish(Status::Deleted).unwrap();
        assert!(!can_pass(&never_booted));

        for invalid in [
            json!({"blocked_reason":"startup failed"}),
            json!({"application":{"status":"preparing","requested_at":AT}}),
            json!({"credentials":{"status":"pending","uses":[]}}),
            json!({"credentials":{"status":"unsafe","reason":"unverified", "uses":[]}}),
            json!({"credentials":{"status":"unused","uses":[]}}),
            json!({"collect_start_at":AT,"collected_at":null}),
            json!({"video":{"status":"omitted"}}),
            json!({"expected_architecture":"x86_64"}),
        ] {
            let mut record = json!(deleted());
            record
                .as_object_mut()
                .unwrap()
                .extend(invalid.as_object().unwrap().clone());
            assert!(
                !RunState::decode(record, "fixture", crate::state::Access::Normal)
                    .is_ok_and(|(s, _)| can_pass(&s)),
                "{invalid}"
            );
        }
    }

    #[test]
    fn observed_architecture_must_agree_with_the_target() {
        let mut record = json!(deleted());
        record["session"]["guest"]["architecture"] = json!("x86_64");
        let s: RunState = serde_json::from_value(record).unwrap();
        assert!(!can_pass(&s));
    }

    #[test]
    fn invalid_or_reversed_timestamps_cannot_prove_the_timing_baseline() {
        let mut record = json!(deleted());
        record["started_at"] = json!(AT);
        record["session"]["finished_at"] = json!("invalid");
        assert!(serde_json::from_value::<RunState>(record.clone()).is_err());
        record["session"]["finished_at"] = json!("2024-01-01T00:00:00Z");
        let s: RunState = serde_json::from_value(record).unwrap();
        assert!(!timings(&s).join("\n").contains("within"));
    }

    #[test]
    fn baseline_includes_exactly_twelve_minutes_across_midnight() {
        let mut record = json!(deleted());
        record["started_at"] = json!("2024-12-31T23:59:59Z");
        record["session"]["finished_at"] = json!("2025-01-01T00:11:59Z");
        let exact = timings(&serde_json::from_value(record.clone()).unwrap()).join("\n");
        assert!(exact.contains("720s total") && exact.contains("within"));
        record["session"]["finished_at"] = json!("2025-01-01T00:12:00Z");
        assert!(
            timings(&serde_json::from_value(record).unwrap())
                .join("\n")
                .contains("exceeded")
        );
    }
}

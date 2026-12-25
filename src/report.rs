//! Render from a single snapshot. Only a proved deletion can be reported as a
//! pass. Rerenders repeat the video proof, even for an earlier passing verdict.

use std::{
    collections::BTreeSet,
    fs,
    io::{self, Write},
    path::Path,
};

use chrono::DateTime;

use crate::{
    Backend, Error, Outcome, Platform, Result, Run, Status, atomic_write, create, lock, now,
    safe_name, safe_relative, sha256_hex, state::RunState, timeline, video,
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

fn text<'a>(field: &'a Option<String>, fallback: &'a str) -> &'a str {
    field
        .as_deref()
        .filter(|s| !s.is_empty())
        .unwrap_or(fallback)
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

fn metadata(run: &Run, s: &RunState, checksum: Option<&str>, secret: Option<bool>) -> Vec<String> {
    let shell = if run.platform == Platform::Windows {
        "powershell.exe"
    } else {
        "posix"
    };
    let mut lines = vec![
        field("Run ID", &run.id),
        field("Platform", run.platform.as_str()),
        field("Hypervisor", run.backend.as_str()),
        field("Execution host", &run.host),
        field("Template", s.template_name.as_deref().unwrap_or("unknown")),
        field(
            "Template manifest",
            s.template_manifest.as_deref().unwrap_or("not recorded"),
        ),
        field("VM", &s.vm_name),
        field(
            "SSH user",
            s.ssh_user.as_deref().unwrap_or(&run.config.ssh_user),
        ),
        field(
            "SSH authentication",
            text(&s.ssh_authentication, "public-key-only"),
        ),
        field("Remote shell", s.remote_shell.as_deref().unwrap_or(shell)),
    ];
    for (name, observed, fallback) in [
        ("UI driver", &s.ui_driver, "not recorded"),
        ("Guest version", &s.guest_version, "not recorded"),
        ("Architecture", &s.architecture, "not recorded"),
        ("Guest build", &s.guest_build, ""),
        ("Guest update level", &s.guest_update_level, ""),
        ("Guest tools", &s.guest_tools_version, ""),
        ("UI driver version", &s.ui_driver_version, ""),
        ("Template VMX", &s.template_vmx, ""),
        ("Fusion VMX", &s.vmx_path, ""),
        ("Fusion snapshot", &s.fusion_snapshot, ""),
    ] {
        let text = text(observed, fallback);
        if !text.is_empty() {
            lines.push(field(name, text));
        }
    }
    coverage(run, &mut lines);
    let origin = create::report_origin(s.origin.as_deref().unwrap_or_default());
    lines.push(field("Repository", text(&s.repo, "unknown")));
    lines.push(field(
        "Origin",
        if origin.is_empty() { "none" } else { &origin },
    ));
    lines.push(format!(
        "{} (dirty: {})",
        field("Revision", text(&s.revision, "unknown")),
        s.dirty.map_or_else(|| "unknown".into(), |d| d.to_string())
    ));
    lines.push(field(
        "Artifact",
        s.artifact.as_deref().unwrap_or("not installed"),
    ));
    if let Some(arch) = &s.artifact_architecture {
        lines.push(field("Artifact architecture", arch));
    }
    if let Some(emulated) = s.x64_emulated_smoke {
        lines.push(field("x64-emulated smoke", &emulated.to_string()));
    }
    lines.push(field("Cleanup", s.status.as_str()));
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
            .secret_uses
            .iter()
            .flatten()
            .map(|event| event.alias.as_str())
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
    if s.artifact.is_some() {
        lines.push(field("Artifact checksum", checksum.unwrap_or("unverified")));
    }
    lines
}

fn timings(s: &RunState) -> Vec<String> {
    let started = s.started_at.as_deref().unwrap_or_default();
    let start = DateTime::parse_from_rfc3339(started).ok();
    let started = start.map_or("unknown", |_| started);
    let mut lines = vec![format!("- Artifact-ready/run-created: {started}")];
    let mut add = |name: &str, time: &Option<String>, suffix: &str| {
        let at = time.as_deref().filter(|t| !t.is_empty())?;
        let elapsed = start
            .zip(DateTime::parse_from_rfc3339(at).ok())
            .filter(|(from, to)| to >= from)
            .map(|(from, to)| (to - from).num_seconds());
        lines.push(match elapsed {
            Some(seconds) => format!("- {name}: {at} ({seconds}s{suffix})"),
            None => format!("- {name}: unavailable"),
        });
        elapsed
    };
    add("VM ready", &s.ready_at, "");
    add("Artifact installed", &s.installed_at, " cumulative");
    add("App launched", &s.app_launched_at, " cumulative");
    add("Evidence collected", &s.collected_at, " cumulative");
    if let Some(seconds) = add("Cleanup finished", &s.finished_at, " total") {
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
            "- [Guest recording](evidence/recording.mp4) (silent H.264, {duration_seconds}s, {bytes} bytes)"
        ),
        (true, video::Video::Omitted {}, Some(true)) => {
            "- Guest recording discarded before credential entry.".into()
        }
        _ => "- Guest recording unavailable or unverified.".into(),
    })
}

// Only the atomic installation receipt can associate a digest with this
// build. Staging files and transcripts may come from a later failed attempt.
fn artifact_checksum(s: &RunState, require_readback: bool) -> Option<&str> {
    let digest = s.artifact_sha256.as_deref().filter(|d| sha256_hex(d))?;
    match s.artifact_transferred_sha256.as_deref() {
        None if require_readback => None,
        Some(guest) if guest != digest => None,
        _ => Some(digest),
    }
}

fn timestamp(at: &Option<String>) -> bool {
    at.as_deref()
        .is_some_and(|t| DateTime::parse_from_rfc3339(t).is_ok())
}

fn launch_confirmed(s: &RunState) -> bool {
    let start = s.app_start_requested_at.is_some() || s.app_start_completed_at.is_some();
    if start
        && (!timestamp(&s.app_start_requested_at)
            || !timestamp(&s.app_start_completed_at)
            || s.installed_app.is_none())
    {
        return false;
    }
    match &s.launch_token {
        None => {
            !start && !s.app_launched && s.app_launched_at.is_none() && s.launched_app.is_none()
        }
        Some(None) => false, // Retired before installation or launch.
        Some(Some(token)) => {
            !token.trim().is_empty()
                && s.installed_app.as_ref().is_none_or(|app| app == token)
                && s.app_launched
                && timestamp(&s.app_launched_at)
                && s.launched_app
                    .as_ref()
                    .is_some_and(|app| !app.trim().is_empty())
        }
    }
}

fn artifact_matches(s: &RunState, target: &crate::Target) -> bool {
    let (Some(file), Some(arch)) = (&s.artifact, s.artifact_architecture.as_deref()) else {
        return false;
    };
    let path = Path::new(file);
    match target.platform {
        Platform::Macos => {
            // Script-based apps need not contain a Mach-O executable.
            matches!(arch, "" | "arm64" | "x86_64" | "universal")
                && s.artifact_type.is_none()
                && s.x64_emulated_smoke.is_none()
        }
        Platform::Linux => {
            let translated = s.linux_x64.unwrap_or_default();
            s.artifact_type.is_none()
                && s.x64_emulated_smoke == translated.then_some(true)
                && crate::workflow::LinuxPackage::from_path(path)
                    .is_ok_and(|package| package.accepts(target.backend, translated, arch))
        }
        Platform::Windows => {
            let extension = path.extension().unwrap_or_default().to_ascii_lowercase();
            let kind = s.artifact_type.as_deref().unwrap_or_default();
            crate::windows::emulation(
                target.backend,
                extension.to_str().unwrap_or_default(),
                kind,
                arch,
            )
            .is_some_and(|emulated| s.x64_emulated_smoke == Some(emulated))
        }
    }
}

fn pass_blocker(
    s: &RunState,
    video_valid: bool,
    checksum: Option<&str>,
    secret: Option<bool>,
) -> Option<&'static str> {
    if s.status != Status::Deleted {
        return Some("VM deletion has not been proved.");
    }
    if !timestamp(&s.ready_at) {
        return Some("Guest readiness was never confirmed.");
    }
    let Ok(target) = s.target() else {
        return Some("The recorded execution target is invalid.");
    };
    if s.expected_architecture.as_ref() != Some(&target.architecture)
        || s.architecture != s.expected_architecture
    {
        return Some("Guest architecture does not match the recorded target.");
    }
    if s.install_pending.is_some() {
        return Some("The last guest installation was never confirmed.");
    }
    if s.artifact.is_some()
        || s.installed_app.is_some()
        || s.install_start_at.is_some()
        || s.installed_at.is_some()
        || s.artifact_sha256.is_some()
        || s.artifact_transferred_sha256.is_some()
        || s.artifact_architecture.is_some()
        || s.artifact_type.is_some()
        || s.x64_emulated_smoke.is_some()
    {
        if checksum.is_none() {
            return Some("The installed artifact checksum could not be verified.");
        }
        if !timestamp(&s.install_start_at)
            || !timestamp(&s.installed_at)
            || s.artifact.as_ref().is_none_or(|p| p.trim().is_empty())
            || s.installed_app.as_ref().is_none_or(|v| v.trim().is_empty())
        {
            return Some("The last guest installation was never confirmed.");
        }
        if !artifact_matches(s, &target) {
            return Some("Artifact architecture or emulation could not be verified.");
        }
    }
    if !launch_confirmed(s) {
        return Some("Application setup did not complete.");
    }
    if s.blocked_reason.is_some() {
        return Some("Startup was blocked.");
    }
    if secret.is_none() || s.unconfirmed_credential() || s.untracked_credential() {
        return Some("Credential safety could not be proved.");
    }
    if s.collect_start_at.is_some() && !timestamp(&s.collected_at) {
        return Some("Diagnostic collection did not complete.");
    }
    if !video_valid {
        return Some("Requested guest video is missing or invalid.");
    }
    None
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
    if s.recovery_only {
        return Err(Error::blocked("recovery-only runs cannot publish reports"));
    }
    let video_valid = if s.video.is_some() {
        video::check(run)
    } else {
        video::check_absent(run).is_ok()
    };
    timeline::render(&run.id, run.results()?)?;
    let checksum = artifact_checksum(&s, run.backend == Backend::Kvm || run.linux_x64);
    let secret = s.secret_bearing().ok();
    let blocked = pass_blocker(&s, video_valid, checksum, secret)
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
    let mut sections = vec![
        format!("# Exuvia report: {outcome}"),
        summary,
        "## Run".into(),
        metadata(run, &s, checksum, secret).join("\n"),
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
    let saved = safe_relative(run.results()?, "executed-request.md")?;
    if let Some(path) = request
        && path.canonicalize()? != saved
    {
        atomic_write(&saved, &fs::read(path)?)?;
    }
    let mut links = vec!["- [Action timeline](timeline.md)".into()];
    links.extend(recording(&s, video_valid, secret));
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
        let mut s = RunState::for_test();
        s.status = Status::Deleted;
        s.ready_at = Some(AT.into());
        s.expected_architecture = Some("arm64".into());
        s.architecture = s.expected_architecture.clone();
        s
    }

    fn installed() -> RunState {
        let mut s = ready();
        s.platform = Some(Platform::Linux);
        s.expected_architecture = Some("aarch64".into());
        s.architecture = s.expected_architecture.clone();
        s.artifact_architecture = Some("all".into());
        s.artifact = Some("/tmp/build.deb".into());
        s.installed_app = Some("desktop:fixture".into());
        s.install_start_at = Some(AT.into());
        s.installed_at = Some(AT.into());
        s.artifact_sha256 = Some("a".repeat(64));
        s
    }

    fn can_pass(s: &RunState) -> bool {
        pass_blocker(
            s,
            true,
            artifact_checksum(s, false),
            s.secret_bearing().ok(),
        )
        .is_none()
    }

    #[test]
    fn only_a_proved_safe_run_can_pass() {
        let mut s = ready();
        assert!(can_pass(&s));
        assert!(pass_blocker(&s, false, None, Some(false)).is_some());
        for status in [
            Status::Created,
            Status::Running,
            Status::Kept,
            Status::CleanupFailed,
        ] {
            s.status = status;
            assert!(!can_pass(&s));
        }
        for invalid in [
            json!({"ready_at":null}),
            json!({"ready_at":"invalid"}),
            json!({"blocked_reason":"startup failed"}),
            json!({"install_pending":{"started_at":AT}}),
            json!({"install_pending":"invalid"}),
            json!({"app_start_requested_at":AT}),
            json!({"app_start_completed_at":AT}),
            json!({"secret_pending_fields":["bad"]}),
            json!({"collect_start_at":AT,"collected_at":null}),
            json!({"secret_bearing":"false"}),
            json!({"secret_bearing":true, "secret_cleanup":"unsafe"}),
            json!({"secret_bearing":true, "secret_cleanup":"safe", "secret_uses":[{"alias":"test","used_at":AT}]}),
            json!({"secret_bearing":false, "secret_uses":[{"alias":"test","used_at":AT}]}),
            json!({"video":{"status":"omitted"}}),
            json!({"secret_uses":false}),
        ] {
            let mut record = serde_json::to_value(ready()).unwrap();
            record
                .as_object_mut()
                .unwrap()
                .extend(invalid.as_object().unwrap().clone());
            assert!(
                !serde_json::from_value::<RunState>(record).is_ok_and(|s| can_pass(&s)),
                "{invalid}"
            );
        }
    }

    #[test]
    fn observed_architecture_and_translation_must_agree_with_the_target() {
        let mut s = installed();
        s.architecture = None;
        assert!(!can_pass(&s));
        s.architecture = Some("x86_64".into());
        assert!(!can_pass(&s));
        s.architecture = s.expected_architecture.clone();
        s.linux_x64 = Some(true);
        assert!(!can_pass(&s));
        s.artifact_architecture = Some("amd64".into());
        assert!(!can_pass(&s));
        s.x64_emulated_smoke = Some(true);
        assert!(can_pass(&s));
        s.artifact_architecture = None;
        assert!(!can_pass(&s));
        s.artifact_architecture = Some("all".into());
        assert!(!can_pass(&s));
    }

    #[test]
    fn windows_emulation_depends_on_guest_and_installer() {
        let mut s = installed();
        s.platform = Some(Platform::Windows);
        s.expected_architecture = Some("arm64".into());
        s.architecture = s.expected_architecture.clone();
        s.artifact = Some("/tmp/fixture.MSI".into());
        s.artifact_type = Some("msi".into());
        s.artifact_architecture = Some("x64".into());
        assert!(!can_pass(&s));
        s.x64_emulated_smoke = Some(true);
        assert!(can_pass(&s));
        s.artifact_type = Some("portable-exe".into());
        assert!(!can_pass(&s));
        s.artifact_type = Some("msi".into());
        s.hypervisor = Some(Backend::Kvm);
        s.execution_host = Some("worker".into());
        s.expected_architecture = Some("x86_64".into());
        s.architecture = s.expected_architecture.clone();
        assert!(!can_pass(&s));
        s.x64_emulated_smoke = Some(false);
        assert!(can_pass(&s));
        s.artifact_architecture = Some("arm64".into());
        assert!(!can_pass(&s));
    }

    #[test]
    fn an_install_only_run_is_valid_until_a_launch_is_attempted() {
        let mut s = installed();
        assert!(can_pass(&s));
        s.launch_token = Some(None);
        assert!(!can_pass(&s)); // Lost the SSH reply.
        s.launch_token = Some(s.installed_app.clone());
        assert!(!can_pass(&s)); // No driver confirmation.
        s.app_launched = true;
        s.app_launched_at = Some(AT.into());
        s.launched_app = Some("Fixture".into());
        assert!(can_pass(&s));
        s.launch_token = None;
        assert!(!can_pass(&s)); // An old launch event is not a receipt.
        s.launch_token = Some(Some("desktop:other".into()));
        assert!(!can_pass(&s));
    }

    #[test]
    fn combined_start_needs_activation_and_the_current_installation_token() {
        let mut s = installed();
        s.app_start_requested_at = Some(AT.into());
        assert!(!can_pass(&s));
        s.launch_token = Some(s.installed_app.clone());
        s.app_launched = true;
        s.app_launched_at = Some(AT.into());
        s.launched_app = Some("Fixture".into());
        assert!(!can_pass(&s)); // Activation failed after a successful launch.
        s.app_start_completed_at = Some(AT.into());
        assert!(can_pass(&s));
        s.launch_token = None;
        assert!(!can_pass(&s));
        s.launch_token = Some(Some("desktop:prior".into()));
        assert!(!can_pass(&s));
    }

    #[test]
    fn a_staging_path_cannot_supply_a_missing_installation_receipt() {
        let mut s = installed();
        s.artifact_sha256 = None;
        for path in [
            "/build/Test App.app",
            "/tmp/maclab-app.G8x0nQ/Test App.zip",
            "/tmp/build.deb",
        ] {
            s.artifact = Some(path.into());
            assert!(!can_pass(&s));
        }
        s.artifact_sha256 = Some("bad".into());
        assert!(!can_pass(&s));
    }

    #[test]
    fn a_rebuild_at_the_same_path_needs_a_matching_guest_readback() {
        let mut s = installed();
        assert!(pass_blocker(&s, true, artifact_checksum(&s, true), Some(false)).is_some());
        s.artifact_transferred_sha256 = s.artifact_sha256.clone();
        assert!(pass_blocker(&s, true, artifact_checksum(&s, true), Some(false)).is_none());
        s.artifact_sha256 = Some("b".repeat(64));
        assert!(artifact_checksum(&s, true).is_none());
        assert!(!can_pass(&s));
        s.artifact_transferred_sha256 = s.artifact_sha256.clone();
        assert!(can_pass(&s));
    }

    #[test]
    fn invalid_or_reversed_timestamps_cannot_prove_the_timing_baseline() {
        let mut s = ready();
        s.started_at = Some(AT.into());
        for end in ["invalid", "2024-01-01T00:00:00Z"] {
            s.finished_at = Some(end.into());
            assert!(!timings(&s).join("\n").contains("within"));
        }
    }

    #[test]
    fn baseline_includes_exactly_twelve_minutes_across_midnight() {
        let mut s = ready();
        s.started_at = Some("2024-12-31T23:59:59Z".into());
        s.finished_at = Some("2025-01-01T00:11:59Z".into());
        let exact = timings(&s).join("\n");
        assert!(exact.contains("720s total") && exact.contains("within"));
        s.finished_at = Some("2025-01-01T00:12:00Z".into());
        assert!(timings(&s).join("\n").contains("exceeded"));
    }
}

//! Bind a Codex pass to the launched artifact and to the controller's original
//! report. Reading a result must neither lock a run nor regenerate evidence.
use super::{Launch, read_record};
use crate::{
    Backend, Error, Outcome, Platform, Result, checked_path, config, evidence, identity,
    regular_file, report,
    run::directory_id,
    safe_relative, sha256_reader,
    state::{Access, RunState},
};
use serde::Deserialize;
use serde_json::Value;

pub(super) enum Mode {
    Completion,
    // Reuse the exact snapshot displayed to the caller, even during a rerender.
    Status(Result<Value>),
}

pub(super) fn read_state(launch: &Launch) -> Result<Value> {
    let path = safe_relative(
        &launch.state_dir,
        &format!("runs/{}/state.json", launch.run_id),
    )?;
    read_record(&path).map(|(record, _)| record)
}

pub(super) fn verdict(launch: &Launch, result: &Value, mode: Mode) -> Result<Outcome> {
    let outcome = Outcome::deserialize(&result["status"])
        .map_err(|_| Error::blocked("Codex returned no recognized test verdict"))?;
    // A block before run creation is still a valid executor response.
    if !outcome.is_pass() {
        return Ok(outcome);
    }
    if result["run_id"] != launch.run_id || result["platform"] != launch.platform.as_str() {
        return Err(Error::blocked("passing result does not match the launch"));
    }
    let (raw, check_input) = match mode {
        Mode::Completion => (read_state(launch)?, true),
        Mode::Status(record) => (record?, false),
    };
    let (state, _) = RunState::decode(raw, &launch.run_id, Access::Normal)?;
    if state.hypervisor == Backend::Fusion {
        config::validate_fusion_state_root(&launch.state_dir)?;
    }
    state.check_identity(&launch.run_id, &identity(launch.platform, &launch.run_id))?;
    if state.platform != launch.platform
        || state.context()?.repo != checked_path(&launch.repo)?
        || state.linux_x64 != (launch.platform == Platform::Linux).then_some(launch.linux_x64)
        || state.video.is_some() != launch.record_video
        || state.reported_at.is_none()
        || state.outcome != Some(outcome)
    {
        return Err(Error::blocked(
            "run record does not match the launch and verdict",
        ));
    }
    let (root, stamp) = state
        .original_results()
        .ok_or_else(|| Error::blocked("original evidence directory is unavailable"))?;
    if let Some(reason) = report::verify(&state, &launch.state_dir, &root).blocker {
        return Err(Error::blocked(reason));
    }

    // A standalone report can cover a built-in app. This executor always
    // promises to test the supplied artifact, so a receipt is mandatory.
    let installed = state
        .installation()
        .filter(|i| Some(i.artifact.as_str()) == launch.artifact.to_str())
        .ok_or_else(|| Error::blocked("missing installation receipt for the supplied artifact"))?;
    let readback = state.requires_transfer_proof();
    // Older native results can omit the artifact section. Whenever it is
    // present, the claims must agree with the controller on every platform.
    if readback || result.get("artifact").is_some() {
        let artifact = &result["artifact"];
        if artifact["architecture"] != installed.architecture {
            return Err(Error::blocked(
                "reported architecture differs from the installed artifact",
            ));
        }
        // The shared pass rules already checked the guest readback. Only
        // completion needs the source file, which may be rebuilt afterwards.
        if artifact["sha256"] != installed.sha256
            || (readback
                && check_input
                && sha256_reader(regular_file(&launch.artifact)?)? != installed.sha256)
        {
            return Err(Error::blocked(
                "artifact checksum differs from the installation receipt",
            ));
        }
    }

    for (name, field) in [
        ("report.md", "report_path"),
        ("timeline.md", "timeline_path"),
    ] {
        if result[field] != checked_path(&state.result_dir.join(name))?
            || !evidence::published(&root, name)
                .is_ok_and(|f| f.metadata().is_ok_and(|m| m.len() > 0))
        {
            return Err(Error::blocked(format!(
                "missing or inconsistent {name} for this run"
            )));
        }
    }
    if directory_id(&state.result_dir.symlink_metadata()?) != stamp {
        return Err(Error::blocked("the original result directory was replaced"));
    }
    Ok(outcome)
}

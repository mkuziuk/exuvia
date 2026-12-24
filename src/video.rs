//! The media worker owns the guest stream and the capture lifetime lock.
//! Only the controller can publish its result or authorize credential entry.
use crate::{
    Backend, Config, Error, Platform, Result, Run, env_or, fusion, need_command, safe_relative,
    transport, windows,
};
use serde_json::{Value, json};
use std::process::Command;

pub fn preflight(cfg: &Config) -> Result<()> {
    need_command("python3")?;
    if !cfg.home.join("libexec/video.py").is_file() {
        return Err(Error::blocked("guest video worker is missing"));
    }
    need_command(&env_or("MACLAB_FFPROBE_BIN", "ffprobe"))?;
    let encoder = env_or("MACLAB_FFMPEG_BIN", "ffmpeg");
    need_command(&encoder)?;
    let output = Command::new(encoder)
        .args(["-hide_banner", "-encoders"])
        .output()?;
    if !output.status.success() || !String::from_utf8_lossy(&output.stdout).contains(" libx264 ") {
        return Err(Error::blocked(
            "video recording requires ffmpeg with libx264",
        ));
    }
    Ok(())
}

fn worker(run: &Run, action: &str, args: &[String]) -> Result<Value> {
    // The worker touches these two control files even on interrupted retries.
    for marker in [".video/stop", ".video/discard"] {
        safe_relative(run.results()?, marker)?;
    }
    // The worker has a 42-second shutdown budget. Also bound the control
    // process so a stalled probe cannot prevent VM teardown.
    let output = transport::exchange(
        Command::new("python3")
            .arg(run.config.home.join("libexec/video.py"))
            .arg(action)
            .arg(&run.file)
            .args(args),
        None,
        Some(std::time::Duration::from_secs(60)),
    )?;
    if !output.status.success() {
        return Err(Error::blocked("could not verify guest recording"));
    }
    Ok(crate::json::parse(&output.stdout)?)
}

pub fn start(run: &Run) -> Result<()> {
    let state = run.state()?;
    if state["video"] != json!({"status": "requested"})
        || state["secret_bearing"] != false
        || state["status"] != "running"
        || run.host != "local"
    {
        return Err(Error::blocked(
            "guest recording is not permitted for this run",
        ));
    }
    let mut args = transport::video_args(run)?;
    match (run.platform, run.backend) {
        (Platform::Linux, Backend::Tart) => {}
        (Platform::Macos, Backend::Tart) => {
            args.extend([run.config.peekaboo.clone(), run.config.bridge.clone()]);
        }
        (Platform::Windows, Backend::Fusion) => {
            fusion::recorded_vmx(run, false)?;
            let bridge = windows::helper(run, "bridge-client.ps1")?;
            // This is a binary stream. Only the exact, verified, run-scoped
            // bridge can own it, with no intermediate PowerShell wrapper.
            if bridge
                != format!(
                    r"C:\ProgramData\maclab\runs\{}\helpers\bridge-client.ps1",
                    run.id
                )
            {
                return Err(Error::blocked("unverified Windows video helper"));
            }
            args.push(format!(
                "powershell.exe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File {bridge} -Command maclab-video"
            ));
        }
        _ => {
            return Err(Error::blocked(
                "guest video requires a local execution target",
            ));
        }
    }
    let metadata = worker(run, "start", &args)?;
    if metadata["status"] != "recording" {
        return Err(Error::blocked("guest recorder did not acknowledge startup"));
    }
    run.update(json!({"video": metadata}))
}

fn verified(metadata: &Value, omitted: bool) -> bool {
    if omitted {
        return metadata == &json!({"status": "omitted"});
    }
    metadata["status"] == "saved"
        && metadata["path"] == "evidence/recording.mp4"
        && metadata["duration_seconds"]
            .as_f64()
            .is_some_and(|s| s > 0.0)
        && ["bytes", "width", "height", "frames"]
            .iter()
            .all(|&key| metadata[key].as_u64().is_some_and(|n| n > 0))
        && metadata["sha256"].as_str().is_some_and(crate::sha256_hex)
}

/// A lost or malformed record can hide a live stream. Preserve the failure
/// and use the worker's lifetime lock to stop it without publishing a movie.
pub fn shutdown(run: &Run, state: &Value) -> Result<()> {
    if !run.has_results() {
        if state.get("video").is_some() {
            run.update(json!({"video": {"status": "failed"}}))?;
        }
        return Ok(());
    }
    if state.get("video").is_none() && check_absent(run).is_ok() {
        return Ok(());
    }
    match state["video"]["status"].as_str() {
        Some("requested" | "recording" | "saved" | "omitted" | "failed") => stop(run, false),
        _ => {
            run.update(json!({"video": {"status": "failed"}}))?;
            let _ = worker(run, "discard", &[]);
            Err(Error::blocked(
                "guest recording metadata is missing or invalid",
            ))
        }
    }
}

fn stop(run: &Run, discard: bool) -> Result<()> {
    let action = if discard { "discard" } else { "stop" };
    let metadata = worker(run, action, &[]);
    let omitted = discard || run.secret_bearing()?;
    match metadata {
        Ok(meta) if verified(&meta, omitted) => {
            // Omission and the sensitive-evidence policy take effect together,
            // before a caller is allowed to query the Keychain.
            if omitted {
                run.update(json!({"video": meta, "secret_bearing": true}))
            } else {
                run.update(json!({"video": meta}))
            }
        }
        _ => {
            run.update(json!({"video": {"status": "failed"}}))?;
            Err(Error::blocked("could not verify guest recording shutdown"))
        }
    }
}

pub fn before_credential(run: &Run) -> Result<()> {
    if run.state()?.get("video").is_some() {
        stop(run, true)?;
        // Verify the persisted omission and absence of files before allowing
        // a lookup. This also covers a second credential on the same form.
        if !check(run) {
            return Err(Error::blocked("guest video removal could not be proved"));
        }
    } else {
        check_absent(run)?;
    }
    Ok(())
}

pub fn check_absent(run: &Run) -> Result<()> {
    for path in [".video", "evidence/recording.mp4"] {
        if safe_relative(run.results()?, path)?.try_exists()? {
            return Err(Error::blocked("unexpected recording data in this run"));
        }
    }
    Ok(())
}

pub fn check(run: &Run) -> bool {
    // The worker rechecks the digest on every report, including rerenders.
    worker(run, "check", &[]).is_ok_and(|meta| {
        run.secret_bearing()
            .is_ok_and(|secret| verified(&meta, secret))
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_a_complete_recording_or_explicit_omission_can_pass() {
        let saved = json!({
            "status": "saved", "path": "evidence/recording.mp4", "bytes": 20,
            "duration_seconds": 0.125, "width": 10, "height": 10,
            "frames": 1, "sha256": "a".repeat(64)
        });
        assert!(verified(&saved, false));
        assert!(!verified(&saved, true));
        for key in [
            "path",
            "bytes",
            "duration_seconds",
            "width",
            "height",
            "frames",
            "sha256",
        ] {
            let mut damaged = saved.clone();
            damaged[key] = json!(0);
            assert!(!verified(&damaged, false), "{key}");
        }
        let omitted = json!({"status": "omitted"});
        assert!(verified(&omitted, true));
        assert!(!verified(&omitted, false));
        assert!(!verified(&json!({"status":"omitted","path":"stale"}), true));
    }
}

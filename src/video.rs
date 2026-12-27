//! The media worker owns the guest stream and the capture lifetime lock.
//! Only the controller can publish its result or authorize credential entry.
use crate::{
    Backend, Config, Error, Platform, Result, Run, Status, env_or, evidence, fusion, need_command,
    safe_relative, sha256_reader, state::RunState, transport,
};
use serde::{Deserialize, Serialize};
use std::fs::File;
use std::num::NonZeroU64;
use std::process::Command;

pub const RECORDING: &str = "evidence/recording.mp4";

#[derive(Debug, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub struct Console {
    id: String,
    pid: u32,
}

impl Console {
    // Apply the same proof at both boundaries, before persisting a worker
    // response and before using a console from a run record.
    fn recorded<'de, D: serde::Deserializer<'de>>(
        d: D,
    ) -> std::result::Result<Option<Self>, D::Error> {
        let value = serde_json::Value::deserialize(d)?;
        let session = crate::json::object::<Self>(&value).filter(|c| {
            c.id.len() == 32
                && c.id
                    .bytes()
                    .all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase())
                && (1..=i32::MAX as u32).contains(&c.pid)
        });
        session
            .map(Some)
            .ok_or_else(|| serde::de::Error::custom("invalid recording console"))
    }

    pub fn args(&self) -> (&str, String) {
        (&self.id, self.pid.to_string())
    }
}

#[derive(Debug, Deserialize, Serialize)]
#[serde(tag = "status", rename_all = "lowercase", deny_unknown_fields)]
pub enum Video {
    Requested {},
    Recording {
        #[serde(
            default,
            deserialize_with = "Console::recorded",
            skip_serializing_if = "Option::is_none"
        )]
        console: Option<Console>,
    },
    Saved {
        path: String,
        bytes: NonZeroU64,
        sha256: String,
        frames: NonZeroU64,
        duration_seconds: f64,
        width: NonZeroU64,
        height: NonZeroU64,
    },
    Omitted {},
    Failed {},
}

impl Video {
    fn verified(&self, omitted: bool) -> bool {
        match self {
            Self::Omitted {} => omitted,
            Self::Saved {
                path,
                sha256,
                duration_seconds,
                ..
            } => {
                !omitted
                    && path == RECORDING
                    && *duration_seconds > 0.0
                    && crate::sha256_hex(sha256)
            }
            _ => false,
        }
    }
}

pub fn preflight(cfg: &Config) -> Result<()> {
    need_command("python3")?;
    if !cfg.home.join("libexec/video.py").is_file() {
        return Err(Error::blocked("guest video worker is missing"));
    }
    need_command(&env_or("EXUVIA_FFPROBE_BIN", "ffprobe"))?;
    let encoder = env_or("EXUVIA_FFMPEG_BIN", "ffmpeg");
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

fn check_control_files(root: &std::path::Path) -> Result<()> {
    // The worker touches these two control files even on interrupted retries.
    for marker in [".video/stop", ".video/discard"] {
        safe_relative(root, marker)?;
    }
    Ok(())
}

fn worker(run: &Run, action: &str, args: &[String]) -> Result<Video> {
    check_control_files(run.results()?)?;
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
    Ok(serde_json::from_value(crate::json::parse(&output.stdout)?)?)
}

pub fn start(run: &Run) -> Result<()> {
    let state = run.state()?;
    if !matches!(state.video, Some(Video::Requested {}))
        || !state.confirmed_nonsecret()
        || state.status() != Status::Running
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
            fusion::recorded_vmx(run)?;
            let bridge = state.windows_helper("bridge-client.ps1")?;
            args.push(format!(
                "powershell.exe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File {bridge} -Command exuvia-video"
            ));
        }
        _ => {
            return Err(Error::blocked(
                "guest video requires a local execution target",
            ));
        }
    }
    let metadata = worker(run, "start", &args)?;
    if !matches!(&metadata, Video::Recording { console } if console.is_some() == (run.platform == Platform::Windows))
    {
        return Err(Error::blocked("guest recorder did not acknowledge startup"));
    }
    run.edit(|s| s.video = Some(metadata))
}

fn mark_failed(state: &mut RunState) {
    state.extra.remove("video");
    state.video = Some(Video::Failed {});
}

/// A lost or malformed record can hide a live stream. Preserve the failure
/// and use the worker's lifetime lock to stop it without publishing a movie.
pub fn shutdown(run: &Run, state: &RunState) -> Result<()> {
    let damaged = state.extra.contains_key("video");
    if !run.has_results() {
        if damaged || state.video.is_some() {
            run.edit(mark_failed)?;
        }
        return Ok(());
    }
    if state.video.is_some() {
        return stop(run, false);
    }
    if !damaged && check_absent(run).is_ok() {
        return Ok(());
    }
    run.edit(mark_failed)?;
    let _ = worker(run, "discard", &[]);
    Err(Error::blocked(
        "guest recording metadata is missing or invalid",
    ))
}

fn stop(run: &Run, discard: bool) -> Result<()> {
    let action = if discard { "discard" } else { "stop" };
    let metadata = worker(run, action, &[]);
    let omitted = discard || run.secret_bearing()?;
    match metadata {
        Ok(meta) if meta.verified(omitted) => {
            // Omission and the sensitive-evidence policy take effect together,
            // before a caller is allowed to query the Keychain.
            if omitted {
                run.edit(RunState::omit_video)
            } else {
                run.edit(|s| s.video = Some(meta))
            }
        }
        _ => {
            run.edit(mark_failed)?;
            Err(Error::blocked("could not verify guest recording shutdown"))
        }
    }
}

pub fn before_credential(run: &Run) -> Result<()> {
    if run.state()?.video.is_some() {
        stop(run, true)?;
        // Verify the persisted omission and absence of files before allowing
        // a lookup. This also covers a second credential on the same form.
        let state = run.state()?;
        if !matches!(state.video, Some(Video::Omitted {})) || !valid(&state, run.results_fd()?) {
            return Err(Error::blocked("guest video removal could not be proved"));
        }
    } else {
        check_absent(run)?;
    }
    Ok(())
}

pub fn check_absent(run: &Run) -> Result<()> {
    if !no_recording(run.results_fd()?) {
        return Err(Error::blocked("unexpected recording data in this run"));
    }
    Ok(())
}

fn no_recording(root: &File) -> bool {
    evidence::absent(root, ".video")
        && (evidence::absent(root, "evidence") || evidence::absent(root, RECORDING))
}

/// Reports and executor status inspect the saved receipt locally. Only the
/// worker starts or stops capture. No path is taken from the receipt.
pub fn valid(state: &RunState, root: &File) -> bool {
    let Some(video) = &state.video else {
        return no_recording(root);
    };
    if check_control_files(&state.result_dir).is_err()
        || !state
            .secret_bearing()
            .is_ok_and(|secret| video.verified(secret))
    {
        return false;
    }
    match video {
        Video::Saved { bytes, sha256, .. } => {
            // Same ceiling as the encoding worker (2 GiB).
            bytes.get() <= 2 * 1024 * 1024 * 1024
                && evidence::published(root, RECORDING).is_ok_and(|movie| {
                    movie.metadata().is_ok_and(|m| m.len() == bytes.get())
                        && sha256_reader(movie).is_ok_and(|actual| actual == *sha256)
                })
        }
        Video::Omitted {} => {
            evidence::absent(root, RECORDING)
                && [".video/stopped", ".video/discard"]
                    .iter()
                    .all(|path| evidence::published(root, path).is_ok())
                && [
                    ".video/partial.mp4",
                    ".video/frame.png",
                    ".video/complete",
                    ".video/failure.json",
                ]
                .iter()
                .all(|path| evidence::absent(root, path))
        }
        _ => false,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::{Value, json};

    fn verified(value: &Value, omitted: bool) -> bool {
        Video::deserialize(value).is_ok_and(|r| r.verified(omitted))
    }

    #[test]
    fn a_recording_console_is_a_named_process_receipt() {
        let id = "0123456789abcdef0123456789abcdef";
        for invalid in [
            json!([id, 4242]),
            json!({"id":id,"pid":0}),
            json!({"id":id,"pid":1.25}),
            json!({"id":id,"pid":u32::MAX}),
            json!({"id":"bad","pid":42}),
            json!({"id":id.to_uppercase(),"pid":42}),
        ] {
            let receipt = json!({"status":"recording","console":invalid});
            assert!(Video::deserialize(&receipt).is_err(), "{invalid}");
        }
    }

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

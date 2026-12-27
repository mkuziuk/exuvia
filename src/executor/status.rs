//! A read-only view of the executor. A completed process can have an
//! application failure, and a passing result still needs current evidence.
use std::{
    io::{self, Read, Seek, SeekFrom, Write},
    path::{Path, PathBuf},
    time::{Duration, Instant},
};

use rustix::process::{Pid, test_kill_process};
use serde::Deserialize;
use serde_json::{Value, json};

use super::{Launch, expand_user, read_launch, read_record, regular_file, verify};
use crate::{Error, Platform, Result, Timestamp, video::RECORDING};

#[derive(clap::Args)]
#[group(skip)]
pub(super) struct Options {
    /// Directory printed by executor launch
    output_dir: PathBuf,
    /// Show 0 to 10 recent messages and errors from the final 4 MiB of the log
    #[arg(long, default_value_t = 3, value_parser = clap::value_parser!(u8).range(0..=10))]
    events: u8,
    /// Wait up to 60 seconds for completion
    #[arg(long, default_value_t = 0, value_parser = clap::value_parser!(u64).range(0..=60))]
    wait_seconds: u64,
}

fn optional_record(path: &Path) -> Result<Value> {
    match path.symlink_metadata() {
        Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(json!({})),
        _ => read_record(path).map(|(record, _)| record),
    }
}

fn phase(process: &Value, launcher: &Value) -> &'static str {
    if let Some(finished) = process.get("finished_at") {
        if Timestamp::deserialize(finished).is_err() {
            return "unknown";
        }
        return match process["exit_code"].as_i64() {
            Some(0) => "completed",
            _ => "executor_failed",
        };
    }
    let Some(pid) = process
        .get("worker_pid")
        .or_else(|| launcher.get("worker_pid"))
    else {
        return "starting";
    };
    // Never pass zero, a process group, or a truncated PID to kill(2).
    let Some(pid) = pid
        .as_u64()
        .and_then(|n| i32::try_from(n).ok())
        .and_then(Pid::from_raw)
    else {
        return "unknown";
    };
    match test_kill_process(pid) {
        Ok(()) => "running",
        Err(rustix::io::Errno::SRCH) => "interrupted",
        Err(_) => "unknown",
    }
}

fn wait(directory: &Path, seconds: u64) -> Result<(Value, &'static str)> {
    let deadline = Instant::now() + Duration::from_secs(seconds);
    let path = directory.join("process.json");
    loop {
        let process = optional_record(&path)?;
        let launcher = if process.get("worker_pid").is_none() {
            optional_record(&directory.join("launcher.json"))?
        } else {
            Value::Null
        };
        let state = phase(&process, &launcher);
        if state == "interrupted" {
            // The final atomic write can race the PID probe.
            let latest = optional_record(&path)?;
            let state = phase(&latest, &launcher);
            return Ok((latest, state));
        }
        let left = deadline.saturating_duration_since(Instant::now());
        if left.is_zero() || !matches!(state, "starting" | "running") {
            return Ok((process, state));
        }
        std::thread::sleep(left.min(Duration::from_secs(1)));
    }
}

// The executor can still be writing its first run record. Project only
// public milestones and never consult a superseded installation.previous.
fn progress(record: &Value, record_video: bool) -> Value {
    let session = &record["session"];
    let guest = &session["guest"];
    let app = &record["application"];
    let installed = &app["installation"];
    let mut run = json!({});
    for (name, value) in [
        ("status", &record["status"]),
        ("result_dir", &record["result_dir"]),
        ("execution_host", &record["execution_host"]),
        ("hypervisor", &record["hypervisor"]),
        ("outcome", &record["outcome"]),
        ("collected_at", &record["collected_at"]),
        ("architecture", &guest["architecture"]),
        ("ready_at", &guest["ready_at"]),
        ("artifact_architecture", &installed["architecture"]),
        ("installed_at", &installed["installed_at"]),
        ("app_launched_at", &app["launch"]["launched_at"]),
        ("finished_at", &session["finished_at"]),
    ] {
        if value.is_string() {
            run[name] = value.clone();
        }
    }
    if let Some(mode) = record["linux_x64"].as_bool() {
        run["linux_x64"] = mode.into();
    }
    if let Some(emulated) = installed["x64_emulated"].as_bool() {
        run["x64_emulated_smoke"] = emulated.into();
    }
    let video = &record["video"];
    if record_video
        && let Some(status @ ("requested" | "recording" | "saved" | "omitted" | "failed")) =
            video["status"].as_str()
    {
        run["video"] = json!({"status": status});
        if status == "saved"
            && record["credentials"] == json!({"status":"unused"})
            && video["path"] == RECORDING
            && video["bytes"].as_u64().is_some_and(|n| n > 0)
        {
            run["video"]["path"] = video["path"].clone();
            run["video"]["bytes"] = video["bytes"].clone();
        }
    }
    run
}

fn verified_result(
    directory: &Path,
    launch: &Launch,
    process: &Value,
    record: Result<Value>,
) -> Result<Value> {
    let (result, digest) = read_record(&directory.join("result.json"))?;
    if result["status"] != process["verdict"] || process["result_sha256"] != digest {
        return Err(Error::blocked("Result changed after verification"));
    }
    verify::verdict(launch, &result, verify::Mode::Status(record))?;
    let mut public = json!({});
    for key in [
        "status",
        "summary",
        "run_id",
        "report_path",
        "timeline_path",
    ] {
        public[key] = json!(result[key].as_str());
    }
    Ok(public)
}

fn message(text: &Value) -> Option<&str> {
    const LIMIT: usize = 1600;
    let text = text.as_str()?;
    let start = text
        .char_indices()
        .rev()
        .nth(LIMIT - 1)
        .map_or(0, |(i, _)| i);
    Some(&text[start..])
}

fn event(line: &[u8]) -> Option<Value> {
    // A partial last line is normal while the executor is running.
    let event = crate::json::parse(line).ok()?;
    let item = &event["item"];
    if item["type"] == "agent_message" {
        return Some(json!(message(&item["text"])?));
    }
    match event["type"].as_str()? {
        "error" => Some(json!({"type":"error","message":message(&event["message"])})),
        "turn.failed" => Some(
            json!({"type":"turn.failed","error":{"message":message(&event["error"]["message"])}}),
        ),
        _ => None,
    }
}

fn recent(path: &Path, count: usize) -> Result<Value> {
    // A long run can include large command outputs. Read a bounded tail
    // once, and skip the first fragment if the window splits an event.
    const WINDOW: u64 = 4 * 1024 * 1024;
    let mut file = regular_file(path)?;
    let start = file.metadata()?.len().saturating_sub(WINDOW + 1);
    file.seek(SeekFrom::Start(start))?;
    let mut bytes = Vec::new();
    file.take(WINDOW + 1).read_to_end(&mut bytes)?;
    let mut lines = bytes.split(|&b| b == b'\n');
    if start > 0 {
        lines.next();
    }
    let mut events: Vec<_> = lines.rev().filter_map(event).take(count).collect();
    events.reverse();
    Ok(Value::Array(events))
}

impl Options {
    pub(super) fn execute(self) -> Result<()> {
        let directory = expand_user(&self.output_dir).canonicalize()?;
        let launch = read_launch(&directory)?;
        let (mut process, state) = wait(&directory, self.wait_seconds)?;
        process
            .as_object_mut()
            .ok_or_else(|| Error::blocked("Invalid executor process record"))?
            .retain(|key, value| match key.as_str() {
                "started_at" | "finished_at" | "error" | "verdict" | "result_sha256" => {
                    value.is_string()
                }
                "worker_pid" | "codex_pid" | "exit_code" => value.is_i64(),
                _ => false,
            });
        let mut output = json!({
            "output_dir": launch.output_dir, "platform": launch.platform,
            "model": launch.model, "reasoning": launch.reasoning,
            "run_id": launch.run_id, "mode": launch.mode,
            "state": state, "process": process,
        });
        if launch.platform == Platform::Linux {
            output["linux_x64"] = launch.linux_x64.into();
        }
        if launch.record_video {
            output["record_video"] = true.into();
        }
        let record = verify::read_state(&launch);
        if let Ok(raw) = &record {
            output["run"] = progress(raw, launch.record_video);
        }
        if state == "completed" {
            match verified_result(&directory, &launch, &process, record) {
                Ok(result) => output["result"] = result,
                Err(error) => output["result_error"] = error.to_string().into(),
            }
        }
        let log = directory.join("codex.jsonl");
        if self.events > 0
            && !matches!(log.symlink_metadata(), Err(e) if e.kind() == io::ErrorKind::NotFound)
        {
            output["recent"] = recent(&log, usize::from(self.events))?;
        }
        writeln!(io::stdout(), "{}", serde_json::to_string_pretty(&output)?)?;
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_a_positive_pid_can_indicate_a_live_worker() {
        let empty = json!({});
        let launcher = json!({"worker_pid": std::process::id()});
        assert_eq!(phase(&empty, &empty), "starting");
        assert_eq!(phase(&empty, &launcher), "running");
        for invalid in [json!(-1), json!(0), json!(1u64 << 32), json!("1")] {
            assert_eq!(phase(&json!({"worker_pid": invalid}), &launcher), "unknown");
        }
        let mut process = json!({"finished_at":"2026-01-02T03:04:05Z","exit_code":0});
        assert_eq!(phase(&process, &launcher), "completed");
        process["exit_code"] = json!(false);
        assert_eq!(phase(&process, &launcher), "executor_failed");
    }

    #[test]
    fn recent_events_ignore_partial_lines_and_bound_text_on_character_boundaries() -> Result<()> {
        let mut log = tempfile::NamedTempFile::new()?;
        log.as_file_mut().set_len(5 * 1024 * 1024)?;
        log.seek(SeekFrom::End(0))?;
        writeln!(log, "\n{}", json!({"type":"error","message":"older"}))?;
        let text = "🦋".repeat(1600);
        writeln!(
            log,
            "{}",
            json!({"item":{"type":"agent_message","text":format!("older{text}")}})
        )?;
        writeln!(
            log,
            "{}",
            json!({"type":"turn.failed","error":{"message":"stopped","private":true}})
        )?;
        write!(log, "{{\"item\":")?;
        assert_eq!(
            recent(log.path(), 2)?,
            json!([text, {"type":"turn.failed","error":{"message":"stopped"}}])
        );
        Ok(())
    }
}

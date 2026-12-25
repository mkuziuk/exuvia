//! The append-only JSON lines are authoritative. Markdown is a rebuildable
//! view. Mutating commands hold the run lock while updating both files.

use std::{fs, io::ErrorKind, path::Path};

use chrono::DateTime;
use serde::{Deserialize, Serialize};

use crate::{Error, Outcome, Result, Run, atomic_write, now, safe_relative, workflow};

#[derive(Serialize, Deserialize)]
struct Entry {
    sequence: usize,
    timestamp: String,
    title: String,
    description: String,
    status: Outcome,
    #[serde(flatten)]
    evidence: Evidence,
}

#[derive(Default, Serialize, Deserialize)]
pub struct Evidence {
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub screenshot: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub window_screenshot: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub accessibility: String,
}

impl Evidence {
    pub fn checkpoint(run: &Run, name: &str) -> Result<Self> {
        workflow::checkpoint_name(name)?;
        let accessibility = format!("evidence/{name}.json");
        let path = safe_relative(run.results()?, &accessibility)?;
        if !path.is_file() {
            return Err(Error::usage("missing observation receipt"));
        }
        let accepted = fs::read(path)
            .ok()
            .and_then(|b| crate::json::parse_ui(&b).ok())
            .is_some_and(|doc| doc["success"] == true && doc.get("checkpoint_rejected").is_none());
        if !accepted {
            return Err(Error::usage("expected a successful observation"));
        }
        // After credential use, the controller retains only the requested
        // window. Never substitute it for the missing desktop in the timeline.
        let screenshot = if run.secret_bearing()? {
            String::new()
        } else {
            format!("evidence/{name}.desktop.png")
        };
        Ok(Self {
            screenshot,
            window_screenshot: format!("evidence/{name}.png"),
            accessibility,
        })
    }
}

fn validate_text(label: &str, value: &str, limit: usize) -> Result<()> {
    if value.is_empty() || value.contains(['\n', '\r']) || value.chars().count() > limit {
        return Err(Error::usage(format!(
            "timeline {label} must be a single line of 1–{limit} characters"
        )));
    }
    Ok(())
}

fn validate_evidence(result: &Path, relative: &str, required: bool) -> Result<()> {
    if relative.is_empty() {
        return Ok(());
    }
    if !relative
        .bytes()
        .all(|c| c.is_ascii_alphanumeric() || b"._/-".contains(&c))
    {
        return Err(Error::usage(
            "timeline evidence requires a safe relative path",
        ));
    }
    let file = safe_relative(result, relative).map_err(|e| Error::usage(e.message))?;
    if required && !file.is_file() {
        return Err(Error::usage(format!(
            "timeline evidence does not exist: {relative}"
        )));
    }
    Ok(())
}

impl Entry {
    fn validate(&self, result: &Path, require_evidence: bool) -> Result<()> {
        validate_text("title", &self.title, 120)?;
        validate_text("description", &self.description, 280)?;
        validate_evidence(result, &self.evidence.screenshot, require_evidence)?;
        validate_evidence(result, &self.evidence.window_screenshot, require_evidence)?;
        validate_evidence(result, &self.evidence.accessibility, require_evidence)
    }
}

fn escape(text: &str) -> String {
    let mut escaped = String::new();
    for c in text.chars() {
        if "\\`*_[]<>#".contains(c) {
            escaped.push('\\');
        }
        escaped.push(c);
    }
    escaped
}

fn markdown(id: &str, entries: &[Entry]) -> String {
    let mut lines = vec![
        "# Test action timeline".into(),
        format!("Chronological actions and visual checkpoints for run `{id}`."),
    ];
    if entries.is_empty() {
        lines.push("No actions were recorded.".into());
    }
    for entry in entries {
        let title = escape(&entry.title);
        lines.push(format!("## {}. {title}", entry.sequence));
        lines.push(format!("**{} · {}**", entry.timestamp, entry.status));
        lines.push(escape(&entry.description));
        let evidence = &entry.evidence;
        if !evidence.screenshot.is_empty() {
            lines.push(format!("![{title}](./{})", evidence.screenshot));
        }
        let mut links = Vec::new();
        if !evidence.window_screenshot.is_empty() {
            links.push(format!("[App window](./{})", evidence.window_screenshot));
        }
        if !evidence.accessibility.is_empty() {
            links.push(format!(
                "[Accessibility snapshot](./{})",
                evidence.accessibility
            ));
        }
        if !links.is_empty() {
            lines.push(links.join(" · "));
        }
    }
    lines.join("\n\n") + "\n"
}

fn refresh(id: &str, result: &Path, next: Option<Entry>) -> Result<()> {
    let ledger = safe_relative(result, "timeline.jsonl")?;
    let output = safe_relative(result, "timeline.md")?;
    for path in [&ledger, &output] {
        if path.try_exists()? && !path.is_file() {
            return Err(Error::failed("expected regular timeline files"));
        }
    }
    let mut log = match fs::read_to_string(&ledger) {
        Ok(log) => log,
        Err(e) if e.kind() == ErrorKind::NotFound => String::new(),
        Err(e) => return Err(e.into()),
    };
    let mut entries = Vec::new();
    for line in log.lines().filter(|s| !s.trim().is_empty()) {
        let entry: Entry = crate::json::parse_object(line)
            .ok_or_else(|| Error::failed("failed to read the action timeline"))?;
        // Historical files can have been removed. Their links still have to
        // be safe to embed, and untrusted text cannot inject Markdown.
        if entry.sequence != entries.len() + 1
            || DateTime::parse_from_rfc3339(&entry.timestamp).is_err()
            || entry.validate(result, false).is_err()
        {
            return Err(Error::failed("invalid action timeline entry"));
        }
        entries.push(entry);
    }
    if let Some(mut entry) = next {
        entry.validate(result, true)?;
        entry.sequence = entries.len() + 1;
        if !log.is_empty() && !log.ends_with('\n') {
            log.push('\n');
        }
        log.push_str(&serde_json::to_string(&entry)?);
        log.push('\n');
        // Replace the log atomically so an interruption cannot tear a line.
        // Preserve the original bytes, including any extension fields.
        atomic_write(&ledger, log.as_bytes())?;
        entries.push(entry);
    } else if !ledger.exists() {
        atomic_write(&ledger, b"")?;
    }
    atomic_write(&output, markdown(id, &entries).as_bytes())
}

pub fn render(id: &str, result: &Path) -> Result<()> {
    refresh(id, result, None)
}

pub fn add(
    id: &str,
    result: &Path,
    title: &str,
    description: &str,
    outcome: Outcome,
    evidence: Evidence,
) -> Result<()> {
    refresh(
        id,
        result,
        Some(Entry {
            sequence: 0,
            timestamp: now(),
            title: title.into(),
            description: description.into(),
            status: outcome,
            evidence,
        }),
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::symlink;

    #[test]
    fn rejects_bad_text_or_evidence_before_changing_history() {
        let dir = tempfile::tempdir().unwrap();
        let result = dir.path();
        let append = |title: &str, path: &str| {
            add(
                "test",
                result,
                title,
                "Details",
                Outcome::Pass,
                Evidence {
                    screenshot: path.into(),
                    ..Evidence::default()
                },
            )
        };
        append(&"雪".repeat(120), "").unwrap();
        let log = result.join("timeline.jsonl");
        let before = fs::read(&log).unwrap();
        symlink(&log, result.join("link")).unwrap();
        for (title, path) in [
            ("", ""),
            ("\r", ""),
            ("x\ny", ""),
            ("OK", "../outside"),
            ("OK", "link"),
            ("OK", "no-file"),
            ("OK", "a).png"),
        ] {
            assert_eq!(append(title, path).unwrap_err().code, 64);
        }
        assert_eq!(append(&"雪".repeat(121), "").unwrap_err().code, 64);
        assert_eq!(fs::read(log).unwrap(), before);
    }

    #[test]
    fn a_bad_ledger_never_replaces_the_last_complete_view() {
        let dir = tempfile::tempdir().unwrap();
        let result = dir.path();
        let append = || {
            add(
                "test",
                result,
                "Test",
                "Details",
                Outcome::Fail,
                Evidence::default(),
            )
        };
        append().unwrap();
        let view = result.join("timeline.md");
        let before = fs::read(&view).unwrap();
        let log = result.join("timeline.jsonl");
        let original: serde_json::Value = serde_json::from_slice(&fs::read(&log).unwrap()).unwrap();
        for (field, invalid) in [
            ("sequence", 0.into()),
            ("screenshot", "../outside".into()),
            ("window_screenshot", "../outside".into()),
            ("accessibility", "dump)[link](url".into()),
            ("timestamp", "now\n# title".into()),
            ("title", serde_json::Value::Null),
        ] {
            let mut record = original.clone();
            record[field] = invalid;
            let bytes = serde_json::to_vec(&record).unwrap();
            fs::write(&log, &bytes).unwrap();
            assert!(append().is_err());
            assert_eq!(fs::read(&log).unwrap(), bytes);
            assert_eq!(fs::read(&view).unwrap(), before);
        }
        for invalid in [r#"[1,"2026-01-02T03:04:05Z","Test","Details","FAIL"]"#, "{"] {
            fs::write(&log, invalid).unwrap();
            assert!(render("test", result).is_err());
            assert_eq!(fs::read(&view).unwrap(), before);
        }
    }
}

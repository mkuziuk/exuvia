use super::{Reply, evidence, first, macos, send_ui};
use crate::{
    Error, Platform, Result, Run, Status, check_interrupted, evidence::Directory, safe_name,
    transport,
};
use serde::Deserialize;
use serde_json::{Map, Value, json};
use std::fs::File;
use std::io::{BufReader, Write};
use std::path::{Path, PathBuf};

pub fn checkpoint_name(name: &str) -> Result<()> {
    if !safe_name(name, 64) || name.contains('.') {
        return Err(Error::usage(
            "checkpoint name must be 1–64 letters, digits, _ or -, starting with a letter or digit",
        ));
    }
    Ok(())
}

pub fn observe(run: &Run, name: &str, app: &str, title: &str, window: &str) -> Result<Value> {
    // Reject a reused or unsafe destination before a focus check could
    // trigger a permission renewal or otherwise change the guest desktop.
    let checkpoint = Checkpoint::new(run, name)?;
    let state = run.state()?;
    if state.status != Status::Running {
        return Err(Error::blocked("observe requires a running guest"));
    }
    let app = if app.is_empty() {
        state
            .launched_app
            .as_deref()
            .filter(|s| !s.is_empty())
            .ok_or_else(|| Error::usage("supply --app or use start first"))?
    } else {
        app
    };
    let mac_window;
    let window = if run.platform == Platform::Macos {
        mac_window = macos::prepare_target(run, app, title, window, "observe")?.to_string();
        &mac_window
    } else {
        window
    };

    let mut args = vec!["--app", app];
    if !title.is_empty() {
        args.extend(["--window-title", title]);
    }
    if !window.is_empty() {
        args.extend(["--window-id", window]);
    }
    let data = checkpoint.capture_checked(&args, |data| {
        let reported = match run.platform {
            Platform::Macos => data.application_name.as_deref(),
            Platform::Linux | Platform::Windows => data.app.as_deref(),
        };
        if reported != Some(app)
            || (!title.is_empty() && data.window_title.as_deref() != Some(title))
            || (!window.is_empty() && !same_id(data.id(), window))
        {
            return Err(Error::blocked("screenshot target did not match"));
        }
        Ok(())
    })?;
    let mut controls = data.ui_elements.iter().filter_map(control);
    let shown: Vec<_> = controls.by_ref().take(32).collect();
    Ok(json!({
        "app": app, "window_title":data.window_title, "window_id":data.id(),
        "snapshot_id":data.snapshot_id, "screenshot":checkpoint.png,
        "accessibility":checkpoint.png.with_extension("json"), "controls":shown, "remaining":controls.count()
    }))
}

/// Drivers can reuse snapshot IDs or even return identical trees across
/// launches. Give each accepted form a fresh identity and keep only its
/// digest in run state. The caller publishes that digest after verification.
pub(super) fn prepare_form(reply: &mut Value) -> Result<Option<(Vec<u8>, String)>> {
    if reply["success"] != true
        || reply.get("checkpoint_rejected").is_some()
        || !reply["data"]["ui_elements"]
            .as_array()
            .is_some_and(|elements| {
                elements.iter().any(|e| {
                    e["role_description"] == "secure text field" && e["is_actionable"] == true
                })
            })
    {
        return Ok(None);
    }
    reply["exuvia_capture_id"] = json!(uuid::Uuid::new_v4().to_string());
    let mut bytes = serde_json::to_vec(reply)?;
    let digest = crate::sha256(&bytes);
    bytes.push(b'\n');
    Ok(Some((bytes, digest)))
}

pub(super) fn rejected(bytes: &[u8]) -> Value {
    let mut failed = crate::json::parse_ui(bytes)
        .ok()
        .filter(Value::is_object)
        .unwrap_or_else(|| json!({}));
    failed["success"] = json!(false);
    failed["checkpoint_rejected"] = json!(true);
    failed
}

pub(super) fn same_id(value: &Value, id: &str) -> bool {
    value == id || value.as_u64().is_some_and(|n| n.to_string() == id)
}

// Required fields are common to all three drivers. Keep vendor-specific
// target and control data alongside them without imposing a shared shape.
#[derive(Deserialize)]
pub(super) struct Snapshot {
    pub snapshot_id: String,
    pub ui_elements: Vec<Value>,
    pub application_name: Option<String>,
    pub is_dialog: Option<bool>,
    app: Option<String>,
    window_title: Option<String>,
    image_path: Option<String>,
    screenshot_raw: Option<String>,
    #[serde(default)]
    screenshot: Value,
    #[serde(default)]
    window_id: Value,
    #[serde(default)]
    observation: Value,
    #[serde(default)]
    windows: Value,
}

impl Snapshot {
    fn id(&self) -> &Value {
        first([
            &self.window_id,
            &self.observation["target"]["window_id"],
            &self.windows[0]["hwnd"],
        ])
    }

    fn image(&self) -> Option<&str> {
        self.screenshot_raw
            .as_deref()
            .or(self.image_path.as_deref())
            .or_else(|| first([&self.screenshot["filePath"], &self.screenshot["path"]]).as_str())
    }
}

pub(super) struct Checkpoint<'a> {
    run: &'a Run,
    name: &'a str,
    png: PathBuf,
    directory: Directory<'a>,
}

impl<'a> Checkpoint<'a> {
    pub(super) fn new(run: &'a Run, name: &'a str) -> Result<Self> {
        checkpoint_name(name)?;
        let png = evidence(run, &format!("{name}.png"))?;
        if png.try_exists()? || evidence(run, &format!("{name}.json"))?.try_exists()? {
            return Err(Error::blocked(format!("unsafe or used checkpoint: {name}")));
        }
        let directory = Directory::pin(run, "evidence")?;
        Ok(Self {
            run,
            name,
            png,
            directory,
        })
    }

    pub(super) fn capture(&self, target: &[&str]) -> Result<Snapshot> {
        self.capture_checked(target, |_| Ok(()))
    }

    fn capture_checked(
        &self,
        target: &[&str],
        verify: impl FnOnce(&Snapshot) -> Result<()>,
    ) -> Result<Snapshot> {
        let Self {
            run,
            name,
            png,
            directory,
        } = self;
        let receipt = format!("{name}.json");
        let mut file = directory.reserve(&receipt)?;
        let filename = format!("maclab-{}-{name}.png", run.id);
        let remote = match run.platform {
            Platform::Windows => format!(r"C:\Windows\Temp\{filename}"),
            _ => format!("/tmp/{filename}"),
        };
        let mut args = vec!["see"];
        args.extend_from_slice(target);
        args.extend(["--json", "--path", &remote]);
        // The raw driver's success alone must never authorize a credential.
        // Until the target and the downloaded image agree, the reserved
        // file stays empty, including across an interrupted transfer.
        let mut response = send_ui(run, run.config.ui_timeout()?, &args, None);
        let (bytes, cached, failed) = match &mut response {
            Ok(output) => (&output.bytes, output.document.take(), None),
            Err(error) => (&error.stdout, None, Some(&error.message)),
        };
        let result = (|| {
            check_interrupted()?;
            if let Some(message) = failed {
                return Err(Error::blocked(message));
            }
            let mut document = cached.map_or_else(|| crate::json::parse_ui(bytes), Ok)?;
            let form = prepare_form(&mut document)?;
            // The controls are already JSON values. Move a valid array through
            // the typed conversion without rebuilding every nested raw subtree.
            // Leave a malformed field in place so deserialization still rejects it.
            let elements = document
                .get_mut("data")
                .and_then(|data| data.get_mut("ui_elements"))
                .and_then(Value::as_array_mut)
                .map(std::mem::take);
            let mut reply: Reply<Snapshot> = serde_json::from_value(document)?;
            if let (Some(data), Some(elements)) = (&mut reply.data, elements) {
                data.ui_elements = elements;
            }
            let data = reply
                .data
                .filter(|d| {
                    reply.success && !d.snapshot_id.is_empty() && d.image() == Some(&remote)
                })
                .ok_or_else(|| {
                    Error::blocked(format!(
                        "incomplete capture; see {}",
                        png.with_extension("json").display()
                    ))
                })?;
            verify(&data)?;
            directory.verify(&receipt, &file)?;
            let expected = (run.platform == Platform::Windows).then(|| {
                (
                    data.screenshot["width"].as_u64().unwrap_or_default(),
                    data.screenshot["height"].as_u64().unwrap_or_default(),
                )
            });
            receive_png(directory, &remote, png, expected)?;
            Ok((data, form))
        })();
        directory.verify(&receipt, &file)?;
        match result {
            Ok((data, form)) => {
                file.write_all(form.as_ref().map_or(bytes, |(prepared, _)| prepared))?;
                directory.verify(&receipt, &file)?;
                if run.platform == Platform::Windows {
                    let app = data
                        .app
                        .as_deref()
                        .ok_or_else(|| Error::blocked("missing Windows app"))?;
                    crate::windows::confirm_observation(run, app, &data.windows)?;
                }
                if let Some((_, digest)) = form {
                    run.edit(|s| s.secure_snapshot_sha256 = Some(digest))?;
                }
                Ok(data)
            }
            Err(error) => {
                // Retain the observation for diagnosis, explicitly marked as
                // rejected even when the driver reported success.
                serde_json::to_writer(file, &rejected(bytes))?;
                Err(error)
            }
        }
    }
}

// Validate before publishing. A second writer cannot cause this pull to
// overwrite a checkpoint that appeared after the initial existence test.
pub fn pull_png(run: &Run, remote: &str, png: &Path, expected: Option<(u64, u64)>) -> Result<()> {
    receive_png(&Directory::pin(run, "evidence")?, remote, png, expected)
}

fn receive_png(
    directory: &Directory<'_>,
    remote: &str,
    png: &Path,
    expected: Option<(u64, u64)>,
) -> Result<()> {
    check_interrupted()?;
    let run = directory.run;
    directory.path()?;
    let name = png
        .file_name()
        .and_then(|s| s.to_str())
        .ok_or_else(|| Error::blocked("expected a screenshot filename"))?;
    if evidence(run, name)? != png || png.try_exists()? {
        return Err(Error::blocked(format!(
            "unsafe or used screenshot path: {name}"
        )));
    }
    let stage = Directory::temporary(run, "capture")?;
    let staging = stage.temporary_file(".png")?;
    transport::pull(run, remote, &staging.path()?)
        .map_err(|_| Error::blocked(format!("could not pull {name}")))?;
    check_interrupted()?;
    if !valid_png(&staging.file, expected).unwrap_or(false) {
        return Err(Error::blocked(format!("invalid PNG at {}", png.display())));
    }
    directory.publish_new(staging, name)
}

// A well-framed PNG can still contain an undecodable image. Bound both
// compressed input and decoded size and check all rows without storing a
// full framebuffer. Screenshots are single images, never animations.
fn valid_png(
    source: &File,
    expected: Option<(u64, u64)>,
) -> std::result::Result<bool, png::DecodingError> {
    const LIMIT: usize = 128 * 1024 * 1024;
    let metadata = source.metadata()?;
    if !metadata.is_file() || metadata.len() > LIMIT as u64 {
        return Ok(false);
    }
    let file = BufReader::new(source);
    let mut decoder = png::Decoder::new_with_limits(file, png::Limits { bytes: LIMIT });
    decoder.set_ignore_text_chunk(true);
    decoder.set_ignore_iccp_chunk(true);
    let mut image = decoder.read_info()?;
    let info = image.info();
    if info.animation_control.is_some()
        || image.output_buffer_size().is_none_or(|n| n > LIMIT)
        || expected.is_some_and(|size| size != (u64::from(info.width), u64::from(info.height)))
    {
        return Ok(false);
    }
    while image.next_row()?.is_some() {}
    image.finish()?;
    Ok(true)
}

// Guest drivers use different password indicators. Any positive indicator
// wins even when a different driver field supplies the public role.
fn secure(element: &Value) -> bool {
    [element, &element["raw"]].into_iter().any(|e| {
        ["is_password", "isPassword", "is_secure", "isSecure"]
            .iter()
            .any(|&key| !e[key].is_null() && e[key] != false)
            || ["role", "role_description", "subrole", "controlType"]
                .iter()
                .any(|&key| {
                    e[key].as_str().is_some_and(|role| {
                        let role = role.to_ascii_lowercase();
                        role.contains("secure") || role.contains("password")
                    })
                })
    })
}

fn control(element: &Value) -> Option<Value> {
    if element["id"]
        .as_str()
        .is_some_and(|id| id.starts_with("menu"))
    {
        return None;
    }
    let mut fields = Map::new();
    for (field, value) in [
        ("id", &element["id"]),
        (
            "role",
            first([&element["role_description"], &element["role"]]),
        ),
        (
            "selector",
            first([&element["automation_id"], &element["identifier"]]),
        ),
        (
            "label",
            first([&element["label"], &element["name"], &element["title"]]),
        ),
        (
            "value",
            first([&element["value"], &element["raw"]["value"]]),
        ),
    ] {
        if value.is_null() || value == "" || (field == "value" && secure(element)) {
            continue;
        }
        let value = match value {
            Value::String(text) if matches!(field, "label" | "value") => {
                Value::String(text.chars().take(140).collect())
            }
            Value::String(_) | Value::Number(_) | Value::Bool(_) => value.clone(),
            _ => continue,
        };
        fields.insert(field.to_owned(), value);
    }
    fields
        .keys()
        .any(|key| key != "role")
        .then_some(Value::Object(fields))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_safe_checkpoint_names_are_valid() {
        for name in [
            "",
            "-leading",
            "/absolute",
            "a.b",
            "a/../b",
            &"a".repeat(65),
        ] {
            assert_eq!(checkpoint_name(name).unwrap_err().code, 64);
        }
        checkpoint_name(&"a".repeat(64)).unwrap();
        checkpoint_name("a-1_b").unwrap();
    }

    #[test]
    fn summaries_drop_menus_and_trim_unicode_without_splitting_ids() {
        assert!(control(&json!({"id":"menu_main","name":"ignored"})).is_none());
        let long = "雪".repeat(151);
        let result = control(&json!({"id":long,"label":long,"raw":{"value":long}})).unwrap();
        assert_eq!(result["id"], long);
        assert_eq!(result["label"], "雪".repeat(140));
        assert_eq!(result["value"], "雪".repeat(140));
    }
}

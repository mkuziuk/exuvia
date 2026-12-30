mod samples;

use self::samples::{Area, Samples};
use super::{evidence, first, macos, send_ui};
use crate::{
    Error, Platform, Result, Run, check_interrupted,
    evidence::{Directory, StagedFile},
    linux, pins, safe_name,
    state::RunState,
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

pub fn observe(
    run: &Run,
    state: &RunState,
    name: &str,
    app: &str,
    title: &str,
    window: &str,
) -> Result<Value> {
    // Reject a reused or unsafe destination before a focus check could
    // trigger a permission renewal or otherwise change the guest desktop.
    let checkpoint = Checkpoint::new(run, name)?;
    let app = if app.is_empty() {
        state
            .launch()
            .map(|launch| launch.app.as_str())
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
    // Keep targeting and credential receipts tied to the exact window. The
    // wider capture is only for the timeline, before any credential use.
    let desktop = state.confirmed_nonsecret();
    let data = checkpoint.capture_checked(&args, desktop, |data| {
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
    let mut controls = data.ui_elements.iter().filter(|e| has_summary(e));
    let shown: Vec<_> = controls.by_ref().take(32).map(control).collect();
    Ok(json!({
        "app": app, "window_title":data.window_title, "window_id":data.id(),
        "snapshot_id":data.snapshot_id, "screenshot":checkpoint.png,
        "desktop_screenshot":desktop.then(|| checkpoint.png.with_extension("desktop.png")),
        "capture_warnings":data.capture_warnings,
        "accessibility":checkpoint.png.with_extension("json"), "controls":shown, "remaining":controls.count()
    }))
}

/// Drivers can reuse snapshot IDs or even return identical trees across
/// launches. Give each accepted form a fresh identity and keep only its
/// digest in run state. The caller publishes that digest after verification.
pub(super) fn stamp_form(reply: &mut Value) -> bool {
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
        return false;
    }
    reply["exuvia_capture_id"] = json!(uuid::Uuid::new_v4().to_string());
    true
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
    pub(super) window_title: Option<String>,
    image_path: Option<String>,
    screenshot_raw: Option<String>,
    #[serde(default)]
    screenshot: Value,
    #[serde(default)]
    desktop: Value,
    #[serde(default)]
    window_id: Value,
    #[serde(default)]
    observation: Value,
    #[serde(skip)]
    hwnd: Value,
    #[serde(skip)]
    capture_warnings: Vec<&'static str>,
}

impl Snapshot {
    fn from_reply(mut reply: Value) -> Option<Self> {
        if reply["success"] != true {
            return None;
        }
        let data = reply.get_mut("data")?;
        // Move the entire control vector. Deserializing it element by element
        // would rebuild every nested Value from the already verified tree.
        let elements = std::mem::take(data.get_mut("ui_elements")?.as_array_mut()?);
        let mut snapshot: Self = crate::json::object(data)?;
        snapshot.ui_elements = elements;
        snapshot.hwnd = data["windows"][0]["hwnd"].clone();
        Some(snapshot)
    }

    pub(super) fn id(&self) -> &Value {
        first([
            &self.window_id,
            &self.observation["target"]["window_id"],
            &self.hwnd,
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
        if png.try_exists()?
            || evidence(run, &format!("{name}.json"))?.try_exists()?
            || evidence(run, &format!("{name}.desktop.png"))?.try_exists()?
        {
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
        self.capture_checked(target, false, |_| Ok(()))
    }

    fn capture_checked(
        &self,
        target: &[&str],
        desktop: bool,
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
        let temp = if run.platform == Platform::Windows {
            r"C:\Windows\Temp\"
        } else {
            "/tmp/"
        };
        let base = format!("{temp}exuvia-{}-{name}", run.id);
        let remote = format!("{base}.png");
        let mut args = vec!["see"];
        args.extend_from_slice(target);
        args.extend(["--json", "--path", &remote]);
        if desktop && run.platform == Platform::Windows {
            args.push("--desktop");
        }
        // The raw driver's success alone must never authorize a credential.
        // Until the target and the downloaded image agree, the reserved
        // file stays empty, including across an interrupted transfer.
        let mut response = send_ui(run, run.config.ui_timeout()?, &args, None);
        let result = (|| {
            check_interrupted()?;
            let document = response
                .as_mut()
                .map_err(|error| Error::blocked(&error.message))?
                .document
                .take()
                .ok_or_else(|| Error::blocked("expected a structured observation"))?;
            let mut data = Snapshot::from_reply(document)
                .filter(|d| !d.snapshot_id.is_empty() && d.image() == Some(&remote))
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
            // Take both views before the first transfer. A later timeline
            // command must never sample a changed or already deleted guest.
            let stage = Directory::temporary(run, "capture")?;
            let window = || stage_png(&stage, &remote, expected, desktop.then_some(Area::Window));
            let (window, screen) = if desktop {
                let source = format!("{base}.desktop.png");
                let size = capture_desktop(run, &source, &data)?;
                let area = match run.platform {
                    Platform::Macos => Area::desktop(&data.observation["target"]["bounds"]),
                    _ => None,
                };
                let (screen, window) =
                    run.independent(|| stage_png(&stage, &source, size, area), window)?;
                if let Some(samples) = window.samples {
                    data.capture_warnings = samples.warnings(screen.samples.as_ref());
                }
                (window.file, Some(screen.file))
            } else {
                (window()?.file, None)
            };
            directory.verify(&receipt, &file)?;
            // Both transfers can outlive a policy or ownership change.
            // Validate the pair before publishing either view.
            let current = run.state()?;
            run.check_guest(&current)?;
            if let Some(screen) = screen {
                if !current.confirmed_nonsecret() {
                    return Err(Error::blocked("desktop capture is no longer authorized"));
                }
                window.verify()?;
                directory.publish_new(screen, &format!("{name}.desktop.png"))?;
            }
            directory.publish_new(window, &format!("{name}.png"))?;
            Ok(data)
        })();
        directory.verify(&receipt, &file)?;
        match result {
            Ok(data) => {
                let mut output = response?;
                file.write_all(&output.bytes)?;
                directory.verify(&receipt, &file)?;
                output.commit_observation(run)?;
                Ok(data)
            }
            Err(error) => {
                // Retain the observation for diagnosis, explicitly marked as
                // rejected even when the driver reported success.
                serde_json::to_writer(file, &rejected(super::ui_bytes(&response)))?;
                Err(error)
            }
        }
    }
}

fn capture_desktop(run: &Run, remote: &str, data: &Snapshot) -> Result<Option<(u64, u64)>> {
    if run.secret_bearing()? {
        return Err(Error::blocked("desktop capture requires a non-secret run"));
    }
    let display = match run.platform {
        Platform::Macos => return macos::capture_desktop(run, remote),
        Platform::Linux => {
            linux::capture_desktop(run, remote)?;
            pins::LINUX_DISPLAY
        }
        Platform::Windows => {
            // The console helper captured both images in the same task.
            let image = &data.desktop;
            if image["path"] != remote
                || format!("{}x{}", image["width"], image["height"]) != pins::WINDOWS_DISPLAY
            {
                return Err(Error::blocked("inconsistent Windows desktop evidence"));
            }
            pins::WINDOWS_DISPLAY
        }
    };
    let size = display
        .split_once('x')
        .and_then(|(w, h)| Some((w.parse().ok()?, h.parse().ok()?)))
        .ok_or_else(|| Error::blocked("invalid guest display pin"))?;
    Ok(Some(size))
}

// Validate before publishing. A second writer cannot cause this pull to
// overwrite a checkpoint that appeared after the initial existence test.
pub fn pull_png(run: &Run, remote: &str, png: &Path, expected: Option<(u64, u64)>) -> Result<()> {
    let directory = Directory::pin(run, "evidence")?;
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
    directory.publish_new(stage_png(&stage, remote, expected, None)?.file, name)
}

struct StagedPng<'a> {
    file: StagedFile<'a>,
    samples: Option<Samples>,
}

fn stage_png<'a>(
    stage: &'a Directory<'a>,
    remote: &str,
    expected: Option<(u64, u64)>,
    area: Option<Area>,
) -> Result<StagedPng<'a>> {
    check_interrupted()?;
    let staging = stage.temporary_file(".png")?;
    transport::pull(stage.run, remote, &staging.path()?)
        .map_err(|_| Error::blocked(format!("could not pull {remote}")))?;
    check_interrupted()?;
    let samples = validate_png(&staging.file, expected, area)
        .map_err(|_| Error::blocked(format!("invalid PNG at {remote}")))?;
    Ok(StagedPng {
        file: staging,
        samples,
    })
}

// A well-framed PNG can still contain an undecodable image. Bound both
// compressed input and decoded size and check all rows without storing a
// full framebuffer. Screenshots are single images, never animations.
fn validate_png(
    source: &File,
    expected: Option<(u64, u64)>,
    area: Option<Area>,
) -> std::result::Result<Option<Samples>, png::DecodingError> {
    const LIMIT: usize = 128 * 1024 * 1024;
    let metadata = source.metadata()?;
    if !metadata.is_file() || metadata.len() > LIMIT as u64 {
        return Err(png::DecodingError::LimitsExceeded);
    }
    let file = BufReader::new(source);
    let mut decoder = png::Decoder::new_with_limits(file, png::Limits { bytes: LIMIT });
    decoder.set_ignore_text_chunk(true);
    decoder.set_ignore_iccp_chunk(true);
    // ImageMagick can encode a blank window as a one-bit or indexed PNG.
    // Normalize only if both the source and expanded rows fit the original
    // size budget, even in the worst case of four 16-bit channels.
    if area.is_some() {
        let header = decoder.read_header_info()?;
        let bytes_per_pixel = if header.bit_depth == png::BitDepth::Sixteen {
            8
        } else {
            4
        };
        if u64::from(header.width) * u64::from(header.height) <= (LIMIT / bytes_per_pixel) as u64 {
            decoder.set_transformations(png::Transformations::normalize_to_color8());
        }
    }
    let mut image = decoder.read_info()?;
    let info = image.info();
    if info.animation_control.is_some()
        || image.output_buffer_size().is_none_or(|n| n > LIMIT)
        || expected.is_some_and(|size| size != (u64::from(info.width), u64::from(info.height)))
    {
        return Err(std::io::Error::from(std::io::ErrorKind::InvalidData).into());
    }
    let (color, depth) = image.output_color_type();
    let mut samples = area
        .filter(|_| depth == png::BitDepth::Eight && color != png::ColorType::Indexed)
        .and_then(|area| Samples::new(area, info));
    let mut y = 0;
    while let Some(row) = image.next_row()? {
        if let Some(samples) = &mut samples {
            samples.row(y, row.data(), color.samples());
        }
        y += 1;
    }
    image.finish()?;
    Ok(samples)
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

// The CLI displays at most 32 controls. Count the rest by inspecting
// borrowed fields without copying values or allocating another JSON object.
fn has_summary(element: &Value) -> bool {
    !element["id"]
        .as_str()
        .is_some_and(|id| id.starts_with("menu"))
        && summary_fields(element).any(|(name, _)| name != "role")
}

fn summary_fields(element: &Value) -> impl Iterator<Item = (&'static str, &Value)> {
    [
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
    ]
    .into_iter()
    .filter(move |&(field, value)| {
        matches!(value, Value::String(_) | Value::Number(_) | Value::Bool(_))
            && value != ""
            && (field != "value" || !secure(element))
    })
}

fn control(element: &Value) -> Value {
    let mut result = Map::new();
    for (field, value) in summary_fields(element) {
        let value = match value {
            Value::String(text) if matches!(field, "label" | "value") => {
                Value::String(text.chars().take(140).collect())
            }
            _ => value.clone(),
        };
        result.insert(field.to_owned(), value);
    }
    Value::Object(result)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn uniform_frames_are_detected_across_png_formats() {
        use png::{BitDepth, ColorType, Encoder};
        use std::io::Seek;

        for (color, depth, row_size) in [
            (ColorType::Grayscale, BitDepth::One, 8),
            (ColorType::Indexed, BitDepth::One, 8),
            (ColorType::Rgb, BitDepth::Sixteen, 384),
        ] {
            let mut file = tempfile::tempfile().unwrap();
            let mut encoder = Encoder::new(&mut file, 64, 48);
            encoder.set_color(color);
            encoder.set_depth(depth);
            if color == ColorType::Indexed {
                encoder.set_palette(vec![245, 245, 245, 0, 0, 0]);
            }
            let mut writer = encoder.write_header().unwrap();
            writer.write_image_data(&vec![0; row_size * 48]).unwrap();
            writer.finish().unwrap();
            file.rewind().unwrap();
            let samples = validate_png(&file, None, Some(Area::Window)).unwrap();
            assert!(
                samples.is_some_and(|s| !s.warnings(None).is_empty()),
                "{color:?} {depth:?}"
            );
        }
    }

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
    fn snapshot_requires_a_named_response_and_an_array_of_controls() {
        let data = json!({"snapshot_id":"ok","ui_elements":[{"id":"a"}],"windows":[{"hwnd":23}]});
        let reply = |data: Value| json!({"success":true,"data":data});
        let snapshot = Snapshot::from_reply(reply(data.clone())).unwrap();
        assert_eq!(snapshot.id(), 23);
        assert_eq!(snapshot.ui_elements, [json!({"id":"a"})]);
        assert!(Snapshot::from_reply(json!([true, data])).is_none());
        assert!(Snapshot::from_reply(reply(json!({"snapshot_id":"a"}))).is_none());
        for v in [Value::Null, json!("invalid"), json!({})] {
            assert!(
                Snapshot::from_reply(reply(json!({"snapshot_id":"a","ui_elements":v}))).is_none()
            );
        }
    }

    #[test]
    fn summaries_drop_menus_and_trim_unicode_without_splitting_ids() {
        assert!(!has_summary(&json!({"id":"menu_main","name":"ignored"})));
        assert!(!has_summary(&json!({"role":"button","label":{},"id":[]})));
        assert!(!has_summary(
            &json!({"raw":{"value":"hidden", "isPassword":true}})
        ));
        assert!(has_summary(&json!({"value":false})));
        assert!(has_summary(&json!({"id":0})));
        let long = "雪".repeat(151);
        let result = control(&json!({"id":long,"label":long,"raw":{"value":long}}));
        assert_eq!(result["id"], long);
        assert_eq!(result["label"], "雪".repeat(140));
        assert_eq!(result["value"], "雪".repeat(140));
    }
}

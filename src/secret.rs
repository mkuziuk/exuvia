//! Keychain access and field selection. No credential may enter a command
//! argument, environment variable, state file, log, or error message.
use crate::{
    Config, Error, Outcome, Platform, Result, Run, check_interrupted, collect, create, env_or,
    lifecycle, now, safe_name, safe_relative, signals, tart, transport, video, windows,
};
use serde_json::{Value, json};
use std::io::{self, IsTerminal, Read, Write};
use std::path::Path;
use std::process::{Command, Stdio};
use std::time::Duration;
use zeroize::Zeroizing;

const MAX_BYTES: usize = 4096;

fn validate_name(name: &str) -> Result<()> {
    if !safe_name(name, 64) {
        return Err(Error::usage(
            "secret name must match [A-Za-z0-9][A-Za-z0-9._-]{0,63}",
        ));
    }
    Ok(())
}

fn service(scope: &str) -> Result<String> {
    if scope.len() != 24 || !scope.bytes().all(|b| b.is_ascii_hexdigit()) {
        return Err(Error::blocked("invalid repository secret scope"));
    }
    Ok(format!("com.maclab.secret.{scope}"))
}

pub fn set(cfg: &Config, repo: &Path, name: &str) -> Result<()> {
    validate_name(name)?;
    if !io::stdin().is_terminal() {
        return Err(Error::blocked(
            "secret set requires an interactive terminal",
        ));
    }
    let service = service(&create::secret_scope(repo)?)?;
    // The final -w takes no argument. security prompts on the terminal.
    let status = Command::new(&cfg.security)
        .args([
            "add-generic-password",
            "-U",
            "-s",
            &service,
            "-a",
            name,
            "-T",
            "/usr/bin/security",
            "-w",
        ])
        .status()?;
    if !status.success() {
        return Err(Error::blocked("could not save the Keychain item"));
    }
    Ok(())
}

pub fn check(cfg: &Config, repo: &Path, name: &str) -> Result<()> {
    validate_name(name)?;
    lookup(cfg, &service(&create::secret_scope(repo)?)?, name).map(drop)
}

fn lookup_failed() -> Error {
    Error::blocked("Keychain credential is unavailable or invalid")
}

fn read_value(mut source: impl Read) -> Result<Zeroizing<Vec<u8>>> {
    // At most one extra LF from security, then one byte to detect overflow.
    // Allocate once so a growing buffer never leaves extra copies behind.
    let mut bytes = Zeroizing::new(vec![0; MAX_BYTES + 2]);
    let mut used = 0;
    while used < bytes.len() {
        match source.read(&mut bytes[used..]) {
            Ok(0) => break,
            Ok(n) => used += n,
            Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
            Err(_) => return Err(lookup_failed()),
        }
    }
    let value = bytes[..used].strip_suffix(b"\n").unwrap_or(&bytes[..used]);
    if !(1..=MAX_BYTES).contains(&value.len())
        || value.iter().any(|b| matches!(b, b'\r' | b'\n' | 0))
        || std::str::from_utf8(value).is_err()
    {
        return Err(lookup_failed());
    }
    let len = value.len();
    bytes[len] = b'\n';
    bytes.truncate(len + 1);
    Ok(bytes)
}

fn lookup(cfg: &Config, service: &str, name: &str) -> Result<Zeroizing<Vec<u8>>> {
    check_interrupted()?;
    let (status, value) = transport::read_stdout(
        Command::new(&cfg.security)
            .args(["find-generic-password", "-w", "-s", service, "-a", name])
            .stdin(Stdio::null())
            .stderr(Stdio::null()),
        |out| read_value(out),
    )?;
    // Even well-formed bytes from a failed lookup must not reach a guest.
    if !status.success() {
        return Err(lookup_failed());
    }
    check_interrupted()?;
    Ok(value)
}

fn invalid_field() -> Error {
    Error::blocked(
        "selected element is not one actionable secure text field in the supplied snapshot",
    )
}

fn center(origin: &Value, size: &Value) -> Result<i32> {
    let origin = origin.as_f64().ok_or_else(invalid_field)?;
    let size = size
        .as_f64()
        .filter(|n| *n > 0.0)
        .ok_or_else(invalid_field)?;
    // Odd-sized fields have half-pixel centers. Both helpers need whole pixels.
    let coordinate = (origin + size / 2.0).round();
    if !(f64::from(i32::MIN)..=f64::from(i32::MAX)).contains(&coordinate) {
        return Err(invalid_field());
    }
    Ok(coordinate as i32)
}

struct Field<'a> {
    app: &'a str,
    id: &'a str,
    title: &'a str,
    snapshot: &'a str,
    capture: &'a str,
    x: i32,
    y: i32,
    hwnd: Option<String>,
}

impl<'a> Field<'a> {
    fn select(
        platform: Platform,
        state: &Value,
        snapshot: &'a Value,
        app: &'a str,
        id: &'a str,
    ) -> Result<Self> {
        let data = &snapshot["data"];
        let recipient = match platform {
            Platform::Macos => &data["application_name"],
            Platform::Linux | Platform::Windows => &data["app"],
        };
        if recipient != app || (platform == Platform::Windows && state["windows_app"] != app) {
            return Err(invalid_field());
        }
        let snapshot_id = data["snapshot_id"].as_str().ok_or_else(invalid_field)?;
        let title = match data.get("window_title") {
            Some(Value::String(s)) => s.as_str(),
            None | Some(Value::Null) => "",
            _ => return Err(invalid_field()),
        };
        let mut matches = data["ui_elements"]
            .as_array()
            .ok_or_else(invalid_field)?
            .iter()
            .filter(|element| element["id"] == id);
        let element = matches.next().ok_or_else(invalid_field)?;
        if snapshot["success"] != true
            || snapshot.get("checkpoint_rejected").is_some()
            || snapshot_id.is_empty()
            || [title, snapshot_id, id]
                .iter()
                .any(|s| s.contains(['\n', '\r', '\0']))
            || matches.next().is_some()
            || element["is_actionable"] != true
            || element["role_description"] != "secure text field"
        {
            return Err(invalid_field());
        }
        let bounds = &element["bounds"];
        let hwnd = if platform == Platform::Windows {
            let hwnd = windows::hwnd(&state["windows_hwnd"])?;
            let [window] = data["windows"]
                .as_array()
                .ok_or_else(invalid_field)?
                .as_slice()
            else {
                return Err(invalid_field());
            };
            if title.is_empty()
                || state["windows_window_title"] != title
                || window["title"] != title
                || windows::hwnd(&window["hwnd"])? != hwnd
                || windows::hwnd(&element["window_hwnd"])? != hwnd
                || element["automation_id"] != id
                || id.len() > 256
                || !id.starts_with(|c: char| c.is_ascii_alphanumeric())
                || !id
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric() || b"._:-".contains(&b))
            {
                return Err(invalid_field());
            }
            Some(hwnd)
        } else {
            None
        };
        Ok(Self {
            app,
            id,
            title,
            snapshot: snapshot_id,
            capture: snapshot["exuvia_capture_id"]
                .as_str()
                .ok_or_else(invalid_field)?,
            x: center(&bounds["x"], &bounds["width"])?,
            y: center(&bounds["y"], &bounds["height"])?,
            hwnd,
        })
    }

    // Bind clear to the exact nonsecret target verified before entry.
    // Never persist the form, UI labels, coordinates or the entered value.
    fn identity(&self) -> String {
        let target = json!([
            self.capture,
            self.app,
            self.snapshot,
            self.title,
            self.id,
            self.hwnd,
            self.x,
            self.y
        ]);
        crate::sha256(target.to_string().as_bytes())
    }

    fn send(&self, run: &Run, input: Option<&[u8]>) -> Result<()> {
        let limit = Duration::from_secs(run.config.ssh_timeout().unwrap_or(30).min(30));
        transport::with_timeout(limit, || self.deliver(run, input))
    }

    fn deliver(&self, run: &Run, input: Option<&[u8]>) -> Result<()> {
        let action = if input.is_some() { "type" } else { "clear" };
        let cfg = &run.config;
        let mut command = match run.platform {
            Platform::Macos => {
                let helper = "/tmp/maclab-type-secret.zsh";
                transport::push(run, &cfg.home.join("libexec/type-secret.zsh"), helper)?;
                transport::remote(run, &["/bin/chmod", "700", helper])?;
                transport::command(
                    run,
                    &[
                        helper,
                        action,
                        &cfg.peekaboo,
                        &cfg.bridge,
                        self.app,
                        self.snapshot,
                        self.id,
                        self.title,
                        &format!("{},{}", self.x, self.y),
                    ],
                )?
            }
            Platform::Linux => {
                let env = tart::linux_env(run)?;
                let helper = env_or(
                    "MACLAB_LINUX_SECRET_HELPER",
                    "/usr/local/libexec/maclab/type-secret.sh",
                );
                let (x, y) = (self.x.to_string(), self.y.to_string());
                let mut args: Vec<_> = env.iter().map(String::as_str).collect();
                args.extend([
                    helper.as_str(),
                    action,
                    self.app,
                    self.title,
                    self.id,
                    &x,
                    &y,
                ]);
                transport::command(run, &args)?
            }
            Platform::Windows => {
                let action = format!("secret-{action}");
                let hwnd = self.hwnd.as_deref().ok_or_else(invalid_field)?;
                let response = windows::bridge(
                    run,
                    15,
                    &action,
                    &[self.app, self.title, self.id, hwnd],
                    input,
                )?;
                let proof = &response["output"];
                if proof["action"] != action || proof["valueOmitted"] != true {
                    return Err(Error::blocked("unconfirmed Windows secure field operation"));
                }
                return Ok(());
            }
        };
        // These helpers communicate success by exit status alone. Never
        // buffer guest output, even if a failed helper echoes its input.
        command.stdout(Stdio::null()).stderr(Stdio::null());
        if !transport::status(&mut command, input, Duration::from_secs(30))?.success() {
            return Err(Error::blocked("secure field operation failed"));
        }
        Ok(())
    }
}

fn unsafe_credential(run: &Run, reason: &str) -> Result<()> {
    // Disk or timeline errors must never strand a VM containing a value.
    let _ = run.update(json!({"secret_cleanup":"unsafe", "secret_failure":reason}));
    let _ = run.event("Credential safety blocked", reason, Outcome::Blocked);
    lifecycle::down(run, false)?;
    check_interrupted()?;
    Err(Error::blocked(format!(
        "{reason}. The disposable VM was deleted without further capture"
    )))
}

fn clear(run: &Run, target: Option<&Field<'_>>) -> Result<()> {
    // Never propagate SSH stdout or stderr from a secure field operation.
    let attempt = || -> Result<()> {
        let field = target.ok_or_else(invalid_field)?;
        let id = field.identity();
        let state = run.state()?;
        if !crate::run::secret_bearing(&state)?
            || !state["secret_pending_fields"]
                .as_array()
                .is_some_and(|ids| ids.iter().any(|v| v == &id))
        {
            return Err(invalid_field());
        }
        // A killed controller cannot know whether the guest cleared the field.
        run.update(json!({"secret_cleanup":"unconfirmed"}))?;
        field.send(run, None)?;
        run.modify(|s| {
            let fields = s["secret_pending_fields"]
                .as_array_mut()
                .ok_or_else(invalid_field)?;
            fields.retain(|v| v != &id);
            if fields.is_empty() {
                s["secret_field_cleared_at"] = json!(now());
                s["secret_cleanup"] = json!("safe");
            } else {
                s.as_object_mut()
                    .ok_or_else(invalid_field)?
                    .remove("secret_cleanup");
            }
            Ok(())
        })
    };
    if signals::cleanup(attempt).is_err() {
        return unsafe_credential(run, "The verified secure field could not be cleared");
    }
    Ok(())
}

fn read_snapshot(
    run: &Run,
    state: &Value,
    app: &str,
    snapshot: &str,
    element_id: &str,
) -> Result<Value> {
    if !run.has_results() {
        return Err(invalid_field());
    }
    if app.is_empty() || app.contains(['\n', '\r']) || element_id.is_empty() {
        return Err(Error::usage(
            "expected a single-line app and a secure field ID",
        ));
    }
    if !snapshot
        .bytes()
        .all(|b| b.is_ascii_alphanumeric() || b"._/-".contains(&b))
    {
        return Err(Error::usage(
            "secret snapshot must use a safe relative path",
        ));
    }
    let path = safe_relative(run.results()?, snapshot)?;
    if !path.is_file() {
        return Err(Error::usage("secret snapshot does not exist"));
    }
    let bytes = std::fs::read(path).map_err(|_| invalid_field())?;
    if state.get("install_pending").is_some()
        || state.get("launch_token") == Some(&Value::Null)
        || state["secure_snapshot_sha256"] != crate::sha256(bytes.trim_ascii_end())
    {
        return Err(Error::blocked(
            "capture a fresh secure form for the current application",
        ));
    }
    crate::json::parse_ui(&bytes).map_err(|_| invalid_field())
}

pub fn action(
    run: &Run,
    app: &str,
    snapshot: &str,
    element_id: &str,
    name: Option<&str>,
) -> Result<()> {
    let state = run.state()?;
    let snapshot = read_snapshot(run, &state, app, snapshot, element_id);
    let Some(name) = name else {
        // A stale target is just as uncertain as a failed clear request.
        // Never type into a different window in an attempt to recover.
        let target = snapshot
            .as_ref()
            .ok()
            .and_then(|v| Field::select(run.platform, &state, v, app, element_id).ok());
        clear(run, target.as_ref())?;
        run.event(
            "Secure field cleared",
            "Cleared the verified secure field without retrieving a Keychain value.",
            Outcome::Pass,
        )?;
        return Ok(writeln!(io::stdout(), "PASS")?);
    };

    let snapshot = snapshot?;
    let field = Field::select(run.platform, &state, &snapshot, app, element_id)?;
    validate_name(name)?;
    let service = service(state["secret_scope"].as_str().unwrap_or_default())?;
    crate::run::secret_bearing(&state)?; // Fail closed on a malformed omission policy.
    if crate::run::untracked_credential(&state) {
        return Err(Error::blocked(
            "earlier credential fields are unknown. Use cleanup to delete this guest",
        ));
    }
    video::before_credential(run)?;
    collect::purge(run)?;
    let value = lookup(&run.config, &service, name)?;

    // A previous clear cannot attest to a new entry. Persist this marker
    // before starting SSH so a crash permits only teardown, never a pass.
    check_interrupted()?;
    run.modify(|state| {
        state["secret_bearing"] = json!(true);
        state["secret_cleanup"] = json!("unconfirmed");
        if state.get("secret_pending_fields").is_none() {
            state["secret_pending_fields"] = json!([]);
        }
        let fields = state["secret_pending_fields"]
            .as_array_mut()
            .ok_or_else(invalid_field)?;
        let target = json!(field.identity());
        if !fields.contains(&target) {
            fields.push(target);
        }
        if let Some(record) = state.as_object_mut() {
            record.remove("secret_field_cleared_at");
        }
        if state.get("secret_uses").is_none() {
            state["secret_uses"] = json!([]);
        }
        state["secret_uses"]
            .as_array_mut()
            .ok_or_else(|| Error::blocked("invalid credential history"))?
            .push(json!({"alias":name, "used_at":now()}));
        Ok(())
    })?;
    // Discard all guest output, even on failure. If publishing the entry
    // confirmation fails, the caller cannot know it is safe to submit.
    let sent = field.send(run, Some(&value));
    drop(value);
    if sent.is_err() {
        // A remote helper may be completing after SSH has failed locally.
        // No subsequent clear can prove that it ran after that delivery.
        return unsafe_credential(run, "Credential delivery was not confirmed");
    }
    let confirmed = check_interrupted().and_then(|_| {
        run.event(
            "Credential entered",
            "Entered an explicitly authorized Keychain credential into a verified secure field; value omitted.",
            Outcome::Pass,
        )?;
        run.modify(|s| {
            s.as_object_mut().ok_or_else(invalid_field)?.remove("secret_cleanup");
            Ok(())
        })?;
        check_interrupted()?;
        Ok(writeln!(io::stdout(), "PASS")?)
    });
    if confirmed.and_then(|_| check_interrupted()).is_err() {
        clear(run, Some(&field))?;
        let _ = run.event(
            "Credential entry blocked",
            "Credential entry did not complete; the verified secure field was cleared before any further evidence capture.",
            Outcome::Blocked,
        );
        check_interrupted()?;
        return Err(Error::blocked(
            "credential entry failed; the secure field was cleared",
        ));
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn bounded_single_line_utf8_frames() {
        for malformed in [
            b"".as_slice(),
            b"\n",
            b"a\r",
            b"a\n\n",
            b"a\nb",
            b"a\0b",
            &[0xff],
        ] {
            assert!(read_value(malformed).is_err());
        }
        let value = "é".repeat(MAX_BYTES / 2);
        for suffix in ["", "\n"] {
            let output = format!("{value}{suffix}");
            let frame = read_value(output.as_bytes()).unwrap();
            assert_eq!(frame.as_slice(), format!("{value}\n").as_bytes());
        }
        for suffix in ["a", "a\n", "\nmore"] {
            assert!(read_value(format!("{value}{suffix}").as_bytes()).is_err());
        }
    }

    #[test]
    fn windows_field_must_still_belong_to_the_observed_window() {
        let state =
            json!({"windows_app":"App","windows_hwnd":"42", "windows_window_title":"Title"});
        let mut snapshot = json!({"success": true, "exuvia_capture_id":"capture", "data": {
            "app":"App", "snapshot_id":"id", "window_title":"Title", "windows":[{"hwnd":42,"title":"Title"}],
            "ui_elements":[{
                "id":"Login", "automation_id":"Login", "is_actionable":true,
                "role_description":"secure text field", "window_hwnd":42,
                "bounds":{"x":1,"y":1,"width":243,"height":37}
            }]
        }});
        fn valid(state: &Value, snapshot: &Value) -> bool {
            Field::select(Platform::Windows, state, snapshot, "App", "Login").is_ok()
        }
        assert!(valid(&state, &snapshot));
        snapshot["data"]["ui_elements"][0]["window_hwnd"] = json!(43);
        assert!(!valid(&state, &snapshot));
        snapshot["data"]["ui_elements"][0]["window_hwnd"] = json!(42);
        snapshot["data"]["windows"][0]["hwnd"] = json!(43);
        assert!(!valid(&state, &snapshot));
    }
}

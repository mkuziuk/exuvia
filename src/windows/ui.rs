use super::{active_session, bridge, hwnd, normalize, normalize::unwrap_output, scp_path};
use crate::lifecycle::Deadline;
use crate::{Error, Result, Run, safe_relative, state::RunState, workflow::UiOutput};
use serde_json::{Value, json};
use std::fs::OpenOptions;
use std::io::Write;

#[derive(Eq, PartialEq)]
pub(crate) struct Window {
    handle: String,
    title: String,
}

impl Window {
    fn parse(window: &Value) -> Result<Self> {
        let handle = hwnd(&window["hwnd"])?;
        let title = window["title"]
            .as_str()
            .filter(|s| !s.is_empty() && !s.contains('\0'))
            .ok_or_else(|| Error::blocked("expected a titled Windows window"))?;
        Ok(Self {
            handle,
            title: title.into(),
        })
    }

    pub(crate) fn record(self, state: &mut RunState, app: Option<String>) {
        state.windows_hwnd = Some(Some(self.handle));
        state.windows_window_title = Some(Some(self.title));
        if app.is_some() {
            state.windows_app = Some(app);
        }
    }
}

fn one_window(windows: &Value) -> Result<&Value> {
    match windows.as_array().map(Vec::as_slice) {
        Some([one]) => Ok(one),
        _ => Err(Error::blocked("WinApp requires one unambiguous window")),
    }
}

// Keep WinApp's nested replies as strings across PowerShell so deep
// accessibility trees survive both serializers.
pub(super) fn nested(output: &Value, key: &str) -> Result<Value> {
    let raw = output[key]
        .as_str()
        .ok_or_else(|| Error::blocked("missing WinApp output"))?;
    Ok(crate::json::parse_ui(raw.as_bytes())?)
}

// Both readiness and ordinary observations require one inspected window and
// a capture of that same handle. Readiness edits the document between the
// two, so only an ordinary observation can also pin the screenshot title.
pub(super) fn observation(
    output: &Value,
    selected: &Value,
    path: &str,
) -> Result<(Window, Value, Value)> {
    let tree = nested(output, "inspect")?;
    let image = nested(output, "screenshot")?;
    let window = Window::parse(selected)?;
    let node = one_window(&tree["windows"])?;
    if window != Window::parse(node)?
        || hwnd(&image["hwnd"])? != window.handle
        || [node, selected].iter().any(|source| {
            source
                .get("processId")
                .is_some_and(|id| Some(id) != image.get("processId"))
        })
        || image
            .get("filePath")
            .filter(|p| !p.is_null())
            .unwrap_or(&image["path"])
            != path
    {
        return Err(Error::blocked(
            "inconsistent Windows window or screenshot evidence",
        ));
    }
    Ok((window, tree, image))
}

fn see(run: &Run, timeout: u64, args: &[&str]) -> Result<UiOutput> {
    let (mut app, mut title, mut path) = (None, None, None);
    let mut desktop = false;
    let mut options = vec![];
    let mut args = args.iter().copied();
    while let Some(flag) = args.next() {
        let mut value = || {
            args.next()
                .ok_or_else(|| Error::usage(format!("missing value for {flag}")))
        };
        match flag {
            "--app" | "-a" if app.is_none() => app = Some(value()?),
            "--window-title" if title.is_none() => title = Some(value()?),
            "--path" | "--output" if path.is_none() => path = Some(value()?),
            "--desktop" if !desktop => desktop = true,
            "--depth" => options.extend([flag, value()?]),
            "--interactive" | "--hide-disabled" | "--hide-offscreen" => options.push(flag),
            "--json" => (),
            _ => {
                return Err(Error::blocked(format!(
                    "unsupported or repeated Windows see option: {flag}"
                )));
            }
        }
    }
    let app = app.unwrap_or_default();
    let path = path.unwrap_or_default();
    let title = title.unwrap_or_default();
    if app.is_empty() || path.is_empty() {
        return Err(Error::usage("Windows see requires --app and --path"));
    }
    scp_path(path)?;
    let selector = format!("title={title}");
    let mut request = vec![app, &selector, path];
    request.extend(options);
    if desktop {
        if run.secret_bearing()?
            || !path.starts_with(&format!(r"C:\Windows\Temp\exuvia-{}-", run.id))
        {
            return Err(Error::blocked(
                "desktop capture requires a non-secret run checkpoint",
            ));
        }
        request.push("--desktop");
    }
    let response = bridge(run, timeout, "see", &request, None)
        .map_err(|_| Error::blocked("WinApp could not observe one exact visible window"))?;
    let output = &response["output"];
    let invalid = || Error::blocked("inconsistent Windows window or screenshot evidence");
    let (window, mut tree, image) = observation(output, output, path).map_err(|_| invalid())?;
    let pid = image["processId"].as_u64().filter(|n| *n > 0);
    let state = run.state()?;
    // A no-wait launch has no proven window. A name match alone could
    // resolve to the old process when both instances are still running.
    if state.windows_hwnd == Some(None) {
        let launch = state.launch().ok_or_else(invalid)?;
        if pid.map(|n| n.to_string()).as_ref() != Some(&launch.app) {
            return Err(invalid());
        }
    }
    if (!title.is_empty() && title != window.title)
        || (app.bytes().all(|c| c.is_ascii_digit())
            && !pid.is_some_and(|n| app.parse::<u64>() == Ok(n)))
        || image["windowTitle"] != window.title
        || !["width", "height"]
            .iter()
            .all(|&key| image[key].as_u64().is_some_and(|v| v > 0))
    {
        return Err(invalid());
    }
    tree["app"] = json!(app);
    tree["screenshot"] = image;
    if desktop {
        tree["desktop"] = output["desktop"].clone();
    }
    UiOutput::windows(
        normalize(run, "see", tree, true)?,
        Some((window, app.into())),
    )
}

/// This file is also retained after an unsuccessful launch. Select only
/// numeric probe metadata. Titles and accessibility text stay out of it.
fn record_probe(run: &Run, pid: &Value, probe: &Value) -> Result<()> {
    let entry = json!({"process_id":pid,"timeout_seconds":probe["timeout_seconds"],
        "bridge_status":probe["bridge_status"],"window_count":probe["window_count"]});
    if entry
        .as_object()
        .is_some_and(|m| m.values().all(Value::is_number))
    {
        let path = safe_relative(run.results()?, "windows-launch-probes.jsonl")?;
        let mut log = OpenOptions::new().create(true).append(true).open(path)?;
        writeln!(log, "{entry}")?;
    }
    Ok(())
}

fn launch_window(window: &Value, pid: &Value) -> Result<Window> {
    if window["processId"] != *pid {
        return Err(Error::blocked(
            "Windows launch window belonged to a different process",
        ));
    }
    Window::parse(window)
}

// For waits longer than one bridge request, only the read-only PID query may
// repeat. A changed console, ambiguous list or unexpected PID ends the wait.
fn wait_for_window(run: &Run, pid: &Value, session: u64, mut deadline: Deadline) -> Result<Window> {
    let app = pid.to_string();
    while deadline.next_attempt()? {
        let budget = deadline.remaining().as_secs().saturating_sub(5).min(30);
        if budget == 0 {
            break;
        }
        let query = bridge(
            run,
            budget,
            "winapp",
            &["list-windows", "-a", &app, "--json"],
            None,
        );
        let (code, windows) = match query {
            Ok(mut response) => {
                if active_session(&response)? != session {
                    return Err(Error::blocked(
                        "Windows console session changed during launch",
                    ));
                }
                (0, unwrap_output(response["output"].take())?)
            }
            Err(err) if matches!(err.code, 1 | 124 | 255) => (err.code, json!([])),
            Err(err) => return Err(err),
        };
        let count = windows
            .as_array()
            .ok_or_else(|| Error::blocked("invalid WinApp window list"))?
            .len();
        record_probe(
            run,
            pid,
            &json!({"timeout_seconds":budget,"bridge_status":code,"window_count":count}),
        )?;
        if count != 0 {
            return launch_window(one_window(&windows)?, pid);
        }
    }
    Err(Error::blocked(
        "launched Windows application did not expose one exact window",
    ))
}

fn launch(run: &Run, timeout: u64, args: &[&str]) -> Result<UiOutput> {
    let Some((&executable, options)) = args.split_first().filter(|(s, _)| !s.is_empty()) else {
        return Err(Error::usage("Windows app launch requires INSTALLED_APP"));
    };
    if !options
        .iter()
        .all(|&s| matches!(s, "--wait-until-ready" | "--json"))
    {
        return Err(Error::blocked("unsupported Windows app launch option"));
    }
    let wait = options.contains(&"--wait-until-ready");
    let action = if wait && timeout <= 60 {
        "launch"
    } else {
        "exec"
    };
    let deadline = Deadline::new(timeout);
    run.modify(|state| state.begin_launch(executable))?;
    let response = bridge(run, timeout, action, &[executable], None);
    if action == "launch" {
        let failed;
        let reply = match &response {
            Ok(reply) => reply,
            Err(error) => {
                failed = crate::json::parse(&error.stdout).unwrap_or(Value::Null);
                &failed
            }
        };
        let output = &reply["output"];
        if let Some(probes) = output["probes"].as_array() {
            for probe in probes {
                record_probe(run, &output["processId"], probe)?;
            }
        }
    }
    let response =
        response.map_err(|_| Error::blocked("interactive Windows application launch failed"))?;
    let session = active_session(&response)?;
    let output = &response["output"];
    let pid = &output["processId"];
    if output["filePath"] != executable || pid.as_u64().unwrap_or(0) == 0 {
        return Err(Error::blocked("Windows application launch was not proven"));
    }
    let mut data = json!({"processId":pid,"filePath":executable,"hwnd":null,"windowTitle":null});
    let target = if wait {
        let window = if action == "launch" {
            if !output["probes"]
                .as_array()
                .and_then(|list| list.last())
                .is_some_and(|p| p["bridge_status"] == 0 && p["window_count"] == 1)
            {
                return Err(Error::blocked("Windows launch did not prove one window"));
            }
            launch_window(&output["window"], pid)?
        } else {
            wait_for_window(run, pid, session, deadline)?
        };
        data["hwnd"] = json!(window.handle);
        data["windowTitle"] = json!(window.title);
        Some((window, pid.to_string()))
    } else {
        None
    };
    let reply = json!({"success":true,"platform":"windows","command":"launch","data":data,"session":response["session"]});
    UiOutput::windows(reply, target)
}

fn bind_target<'a>(args: &mut Vec<&'a str>, handle: &'a str) -> Result<()> {
    let mut found = false;
    for (index, &arg) in args.iter().enumerate() {
        match arg.split(['=', ':']).next() {
            // A second option separator would turn the appended -w into
            // ordinary positional text for WinApp.
            Some("--" | "-a" | "--app") => {
                return Err(Error::blocked(
                    "Windows UI requires the persisted exact HWND",
                ));
            }
            Some("-w" | "--window") => {
                if found
                    || !matches!(arg, "-w" | "--window")
                    || args.get(index + 1) != Some(&handle)
                {
                    return Err(Error::blocked(
                        "Windows UI target must match the persisted exact HWND once",
                    ));
                }
                found = true;
            }
            _ => (),
        }
    }
    if !found {
        args.extend(["-w", handle]);
    }
    Ok(())
}

fn line(value: &Value) -> Result<Vec<u8>> {
    let mut bytes = serde_json::to_vec(value)?;
    bytes.push(b'\n');
    Ok(bytes)
}

fn winapp(run: &Run, timeout: u64, command: &str, options: &[&str]) -> Result<Value> {
    let mut args = match command {
        "status" | "inspect" | "search" | "get-property" | "get-value" | "get-text"
        | "screenshot" | "invoke" | "click" | "set-value" | "focus" | "scroll"
        | "scroll-into-view" | "wait-for" | "list-windows" | "get-focused" | "send-keys" => {
            vec![command]
        }
        "type" => vec!["send-keys"],
        _ => {
            return Err(Error::blocked(format!(
                "unsupported WinApp UI command: {command}"
            )));
        }
    };
    args.extend_from_slice(options);
    if command == "type" {
        if options.is_empty() {
            return Err(Error::usage("Windows type requires text"));
        }
        args.insert(2, "--verbatim");
    }
    let state = run.state()?;
    let target = state
        .windows_hwnd
        .as_ref()
        .and_then(|h| h.as_deref())
        .map(super::checked_hwnd)
        .transpose()?;
    if !matches!(command, "status" | "list-windows") {
        if let Some(handle) = &target {
            bind_target(&mut args, handle)?;
        } else if state.windows_hwnd.is_some() {
            return Err(Error::blocked(
                "observe the newly launched Windows app before targeting its window",
            ));
        }
    }
    if !args.contains(&"--json") {
        args.push("--json");
    }
    let (mut reply, success) = match bridge(run, timeout, "winapp", &args, None) {
        Ok(reply) => (reply, true),
        Err(error) if !error.stdout.is_empty() => (crate::json::parse_ui(&error.stdout)?, false),
        Err(error) => return Err(Error::blocked(error.message)),
    };
    if !reply.is_object() {
        return Err(Error::blocked("expected a Windows bridge response object"));
    }
    let mut output = reply["output"].take();
    if output.is_null() {
        output = if reply["error"].is_null() {
            json!({})
        } else {
            json!({"error":reply["error"]})
        };
    }
    if !success {
        let response = normalize(run, command, output, false)?;
        return Err(Error::failed("WinApp command failed").with_stdout(line(&response)?));
    }
    let response = normalize(run, command, unwrap_output(output)?, true)?;
    let windows = &response["data"]["windows"];
    if command == "inspect" {
        let selected = Window::parse(one_window(windows)?)?;
        if target.is_some_and(|t| t != selected.handle) {
            return Err(Error::blocked("WinApp inspected the wrong window"));
        }
        run.edit(|s| selected.record(s, None))?;
    } else if command == "list-windows"
        && state.windows_hwnd.is_none()
        && let Ok(one) = one_window(windows)
        && let Ok(window) = Window::parse(one)
    {
        run.edit(|s| window.record(s, None))?;
    }
    Ok(response)
}

pub(crate) fn ui(run: &Run, timeout: u64, args: &[&str]) -> Result<UiOutput> {
    match args {
        ["see", rest @ ..] => see(run, timeout, rest),
        ["app", "launch", rest @ ..] => launch(run, timeout, rest),
        [command, rest @ ..] => line(&winapp(run, timeout, command, rest)?).map(UiOutput::raw),
        [] => Err(Error::usage("Windows UI command is required")),
    }
}

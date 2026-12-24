//! The console can come up after OpenSSH. One interactive task launches
//! the fixed fixture, performs the input proof, and disposes that process.
use super::{Fusion, append_log};
use crate::{
    Error, Result, Run, atomic_write, check_interrupted, checked_path, pins, safe_relative,
    transport, windows, workflow, write_json,
};
use serde::Deserialize;
use serde_json::{Value, json};
use std::{
    path::Path,
    thread,
    time::{Duration, Instant},
};

const CONSOLE: &str = r#"
$ProgressPreference="SilentlyContinue"
$task = Get-ScheduledTask -TaskPath "\Maclab\" -TaskName Interactive
$info = $task | Get-ScheduledTaskInfo
$user = Get-LocalUser -Name admin
$scripts = foreach ($file in @($args[0], "C:\ProgramData\maclab\interactive-runner.ps1")) {
  $tokens = $errors = $null
  [void][System.Management.Automation.Language.Parser]::ParseFile($file, [ref]$tokens, [ref]$errors)
  [ordered]@{ name=[IO.Path]::GetFileName($file); errors=@($errors | ForEach-Object {
    @{ line=$_.Extent.StartLineNumber; id=$_.ErrorId }
  }) }
}
[ordered]@{
  taskState=[string]$task.State; lastTaskResult=$info.LastTaskResult
  explorerSessions=@(Get-Process explorer -ErrorAction SilentlyContinue | ForEach-Object { $_.SessionId })
  logonUI=[bool](Get-Process LogonUI -ErrorAction SilentlyContinue)
  passwordExpired=($null -ne $user.PasswordExpires -and $user.PasswordExpires -le (Get-Date))
  scripts=@($scripts)
} | ConvertTo-Json -Compress -Depth 6"#;

const SYSTEM: &str = r#"
$ProgressPreference = "SilentlyContinue"
$os = Get-CimInstance Win32_OperatingSystem
$cpu = Get-CimInstance Win32_Processor | Select-Object -First 1
$tools = Get-Service VMTools -ErrorAction Stop
$toolsBinary = Get-Item "$env:ProgramFiles\VMware\VMware Tools\vmtoolsd.exe" -ErrorAction SilentlyContinue
$video = Get-CimInstance Win32_VideoController | Where-Object {
  $null -ne $_.CurrentHorizontalResolution -and $null -ne $_.CurrentVerticalResolution
} | Select-Object -First 1
if ((Get-Service sshd).Status -ne "Running" -or $null -eq $video) { exit 21 }
[ordered]@{
  caption=$os.Caption; version=$os.Version; build=$os.BuildNumber; updateLevel=$os.CSDVersion
  architecture=if ($cpu.Architecture -eq 12) { "arm64" } else { "unsupported" }
  toolsStatus=[string]$tools.Status; toolsVersion=[string]$toolsBinary.VersionInfo.FileVersion
  displayWidth=[int]$video.CurrentHorizontalResolution; displayHeight=[int]$video.CurrentVerticalResolution
} | ConvertTo-Json -Compress"#;

fn diagnostics(run: &Run, fusion: &Fusion<'_>, vmx: &Path) -> Result<Value> {
    let log = run.results()?.join("windows-bridge.log");
    let image = safe_relative(run.results()?, "evidence/windows-console.png")?;
    if !image.try_exists()? {
        let _ = transport::with_timeout(Duration::from_secs(15), || {
            fusion.cli(
                vmx,
                &["MKS", "captureScreenshot", checked_path(&image)?],
                Some(&log),
            )
        });
    }
    let client = windows::helper(run, "bridge-client.ps1")?;
    let output = transport::output(
        run,
        &[
            "powershell.exe",
            "-NoLogo",
            "-NoProfile",
            "-NonInteractive",
            "-Command",
            CONSOLE,
            &client,
        ],
        Some(15),
    )?;
    append_log(&log, &output.stderr);
    atomic_write(&run.results()?.join("windows-console.json"), &output.stdout)?;
    Ok(serde_json::from_slice(&output.stdout)?)
}

pub(super) fn wait_for_console(run: &Run, fusion: &Fusion<'_>, vmx: &Path) -> Result<()> {
    let start = Instant::now();
    let budget = Duration::from_secs(run.config.session_timeout()?);
    let mut attempts = 0;
    while start.elapsed() < budget {
        check_interrupted()?;
        let remaining = budget.saturating_sub(start.elapsed());
        let timeout = (remaining.as_secs() + 1).min(15);
        match windows::health(run, timeout) {
            Ok(health) if start.elapsed() < budget => {
                return write_json(&run.results()?.join("windows-bridge-ready.json"), &health);
            }
            Ok(_) => break,
            Err(error) => append_log(
                &run.results()?.join("windows-bridge.log"),
                format!(
                    "InteractiveToken health exit {}: {}\n",
                    error.code, error.message
                )
                .as_bytes(),
            ),
        }
        check_interrupted()?;
        attempts += 1;
        if attempts == 2
            && let Ok(console) = diagnostics(run, fusion, vmx)
            && console["passwordExpired"] == true
            && console["logonUI"] == true
            && console["explorerSessions"] == json!([])
        {
            return Err(Error::blocked(
                "Windows guest admin logon expired before InteractiveToken startup (see windows-console.json)",
            ));
        }
        thread::sleep(
            budget
                .saturating_sub(start.elapsed())
                .min(Duration::from_secs(5)),
        );
    }
    check_interrupted()?;
    let _ = diagnostics(run, fusion, vmx);
    Err(Error::blocked(
        "the InteractiveToken bridge did not match the active admin console session (see windows-console.json and windows-bridge.log)",
    ))
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct System {
    caption: String,
    version: String,
    build: String,
    update_level: Option<String>,
    architecture: String,
    tools_status: String,
    tools_version: Option<String>,
    display_width: u32,
    display_height: u32,
}

pub(super) fn system(run: &Run) -> Result<Value> {
    let invalid = |_| Error::blocked("Windows OS, OpenSSH, or VMware Tools readiness failed");
    let raw = transport::remote(
        run,
        &[
            "powershell.exe",
            "-NoLogo",
            "-NoProfile",
            "-NonInteractive",
            "-Command",
            SYSTEM,
        ],
    )
    .map_err(invalid)?;
    let system: System = serde_json::from_str(&raw)
        .map_err(Error::from)
        .map_err(invalid)?;
    if system.architecture != "arm64"
        || system.tools_status != "Running"
        || format!("{}x{}", system.display_width, system.display_height) != pins::WINDOWS_DISPLAY
    {
        return Err(Error::blocked(
            "Windows ARM64 guest architecture, VMware Tools, or display readiness failed",
        ));
    }
    atomic_write(
        &run.results()?.join("windows-system-ready.json"),
        raw.as_bytes(),
    )?;
    Ok(json!({
        "architecture":system.architecture, "guest_version":format!("{} {}",system.caption,system.version),
        "guest_build":system.build, "guest_update_level":system.update_level.unwrap_or_default(),
        "guest_tools_version":system.tools_version.unwrap_or_default(), "ui_driver_version":pins::WINAPP_VERSION,
        "guest_session":"interactive-console",
    }))
}

struct Proof {
    window: Value,
    capture: Value,
    tree: Value,
    launch: Value,
    width: u64,
    height: u64,
}

impl Proof {
    // WinApp's nested replies travel as strings so PowerShell cannot truncate
    // a deep UIA tree. A window title may change after typing the marker.
    fn parse(output: &Value, marker: &str, image: &str) -> Result<Self> {
        let invalid = || Error::blocked("inconsistent-input-or-capture");
        let nested = |key: &str| -> Result<Value> {
            crate::json::parse_ui(output[key].as_str().ok_or_else(invalid)?.as_bytes())
                .map_err(|_| invalid())
        };
        let launch = &output["launch"];
        let pid = launch["processId"].as_u64().unwrap_or_default();
        if pid == 0 || launch["filePath"] != r"C:\ProgramData\maclab\runs\template\apps\notepad.exe"
        {
            return Err(Error::blocked("launch-process-id"));
        }
        let window = &output["window"];
        let tree = nested("inspect")?;
        let wait = nested("wait")?;
        let capture = nested("screenshot")?;
        let title = window["title"]
            .as_str()
            .filter(|s| !s.trim().is_empty())
            .ok_or_else(invalid)?;
        let hwnd = windows::hwnd(&window["hwnd"]).map_err(|_| invalid())?;
        let [inspected] = tree["windows"].as_array().ok_or_else(invalid)?.as_slice() else {
            return Err(invalid());
        };
        let path = capture
            .get("filePath")
            .filter(|p| !p.is_null())
            .unwrap_or(&capture["path"]);
        if window["processId"] != pid
            || capture["processId"] != pid
            || windows::hwnd(&inspected["hwnd"]).map_err(|_| invalid())? != hwnd
            || windows::hwnd(&capture["hwnd"]).map_err(|_| invalid())? != hwnd
            || inspected["title"] != title
            || path != image
            || wait["found"] != true
            || wait.get("timedOut").is_some_and(|v| v != false)
            || nested("value")?["text"] != marker
        {
            return Err(invalid());
        }
        // WinApp can exclude up to 64 pixels of chrome from either dimension.
        let dimension = |field: &str| -> Result<u64> {
            let outer = window[field].as_u64().ok_or_else(invalid)?;
            capture[field]
                .as_u64()
                .filter(|n| {
                    (1..=16_384).contains(n)
                        && outer.checked_sub(*n).is_some_and(|delta| delta <= 64)
                })
                .ok_or_else(invalid)
        };
        let width = dimension("width")?;
        let height = dimension("height")?;
        Ok(Self {
            window: window.clone(),
            capture,
            tree,
            launch: launch.clone(),
            width,
            height,
        })
    }

    fn verify_pixels(&self, run: &Run, image: &str) -> Result<()> {
        let script = format!(r"C:\ProgramData\maclab\runs\{}\prove-image.ps1", run.id);
        transport::push(
            run,
            &run.config
                .home
                .join("libexec/guest/windows/prove-image.ps1"),
            &script,
        )
        .map_err(|_| Error::blocked("stage-pixel-proof"))?;
        let response = transport::output(
            run,
            &[
                "powershell.exe",
                "-NoLogo",
                "-NoProfile",
                "-NonInteractive",
                "-ExecutionPolicy",
                "Bypass",
                "-File",
                &script,
                "-Path",
                image,
                "-ExpectedWidth",
                &self.width.to_string(),
                "-ExpectedHeight",
                &self.height.to_string(),
            ],
            Some(30),
        )?;
        atomic_write(
            &run.results()?.join("windows-pixel-variance.stderr.log"),
            &response.stderr,
        )?;
        if !response.status.success() {
            return Err(Error::blocked("pixel-variance"));
        }
        let variance: Value = serde_json::from_slice(&response.stdout)?;
        if variance["nonblank"] != true
            || variance["sampledColors"].as_u64().unwrap_or(0) <= 1
            || variance["width"] != self.width
            || variance["height"] != self.height
        {
            return Err(Error::blocked("pixel-variance-schema"));
        }
        write_json(
            &run.results()?.join("windows-capture-ready.json"),
            &variance,
        )?;
        let destination = safe_relative(run.results()?, "evidence/windows-readiness.png")?;
        workflow::pull_png(run, image, &destination, Some((self.width, self.height)))
            .map_err(|_| Error::blocked("pull-screenshot"))?;
        if destination.symlink_metadata()?.len() < 1024 {
            return Err(Error::blocked("local-screenshot"));
        }
        Ok(())
    }
}

fn fixture(run: &Run) -> Result<()> {
    let response = windows::bridge(run, 45, "readiness", &[&run.id], None).map_err(|err| {
        let body: Value = serde_json::from_slice(&err.stdout).unwrap_or_default();
        let step = match (
            body["error"]["code"].as_str(),
            body["error"]["message"].as_str(),
        ) {
            (Some("readiness_failed"), Some(step @ ("launch-fixture" | "fixture-window"))) => step,
            _ => "interactive-proof",
        };
        Error::blocked(step)
    })?;
    let image = format!(r"C:\ProgramData\maclab\runs\{}\readiness.png", run.id);
    let marker = format!("maclab windows per-run proof {}", run.id);
    let proof = Proof::parse(&response["output"], &marker, &image)?;
    write_json(
        &run.results()?.join("windows-ui-readiness-list.json"),
        &json!([proof.window]),
    )?;
    write_json(
        &run.results()?.join("windows-ui-readiness-capture.json"),
        &proof.capture,
    )?;
    proof.verify_pixels(run, &image)?;
    // The guest already closed this fixture. Never publish its HWND as a target.
    let mut normalized = windows::normalize(run, "inspect", proof.tree, true)?;
    normalized["command"] = json!("readiness");
    normalized["data"]["screenshot"] = proof.capture;
    normalized["data"]["launch"] = proof.launch;
    normalized["data"]["input_proof"] = json!({
        "click":true,"send_input":true,"unlocked_console":true,
        "marker_observed":true,"nonblank":true,"pixel_variance":true
    });
    write_json(&run.results()?.join("windows-ui-ready.json"), &normalized)
}

/// Also used by the remote Windows guest after its own (non-Fusion) boot.
pub fn readiness(run: &Run) -> Result<()> {
    let log = run.results()?.join("windows-ui-readiness.log");
    atomic_write(&log, b"")?;
    fixture(run)
        .inspect_err(|e| append_log(&log, format!("FAILED_STEP={}\n", e.message).as_bytes()))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn reply() -> Value {
        json!({
            "launch":{"processId":12, "filePath":r"C:\ProgramData\maclab\runs\template\apps\notepad.exe"},
            "window":{"processId":12,"hwnd":"0x2a","title":"Notepad","width":1440,"height":900},
            "inspect":r#"{"windows":[{"hwnd":"0x2a","title":"Notepad"}]}"#,
            "screenshot":r#"{"hwnd":"0x2a","processId":12,"windowTitle":"*Notepad","width":1426,"height":893,"path":"image.png"}"#,
            "value":r#"{"text":"typed"}"#, "wait":r#"{"found":true,"timedOut":false}"#
        })
    }

    #[test]
    fn marker_needs_a_matching_process_window_and_screenshot() {
        let parse = |v| Proof::parse(&v, "typed", "image.png");
        assert!(parse(reply()).is_ok());
        for (field, value) in [
            (
                "inspect",
                r#"{"windows":[{"hwnd":"0x2b","title":"Notepad"}]}"#,
            ),
            ("wait", r#"{"found":true,"timedOut":true}"#),
            ("value", r#"{"text":"old"}"#),
            (
                "screenshot",
                r#"{"hwnd":"0x2a","processId":12,"path":"image.png","width":1,"height":893}"#,
            ),
        ] {
            let mut raw = reply();
            raw[field] = json!(value);
            assert!(parse(raw).is_err(), "{field}");
        }
    }
}

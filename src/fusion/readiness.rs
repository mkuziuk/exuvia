//! Fusion console diagnostics and local VMware Tools, guest OS and display checks.
use super::Fusion;
use crate::{
    Error, Result, Run, append_log, atomic_write, checked_path, pins, safe_relative, transport,
    windows,
};
use serde::Deserialize;
use serde_json::Value;
use std::{path::Path, time::Duration};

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
$ErrorActionPreference = 'Stop'
$os = Get-CimInstance Win32_OperatingSystem -Property Caption,Version,BuildNumber
$cpu = Get-CimInstance Win32_Processor -Property Architecture | Select-Object -First 1
$ubr = Get-ItemPropertyValue -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -Name UBR
$tools = Get-Service VMTools -ErrorAction Stop
$toolsBinary = Get-Item "$env:ProgramFiles\VMware\VMware Tools\vmtoolsd.exe" -ErrorAction SilentlyContinue
$video = Get-CimInstance Win32_VideoController -Property CurrentHorizontalResolution,CurrentVerticalResolution | Where-Object {
  $null -ne $_.CurrentHorizontalResolution -and $null -ne $_.CurrentVerticalResolution
} | Select-Object -First 1
if ((Get-Service sshd).Status -ne "Running" -or $null -eq $video) { exit 21 }
[ordered]@{
  caption=$os.Caption; version=$os.Version; build=$os.BuildNumber; updateLevel=[string]$ubr
  architecture=if ($cpu.Architecture -eq 12) { "arm64" } else { "unsupported" }
  toolsStatus=[string]$tools.Status; toolsVersion=[string]$toolsBinary.VersionInfo.FileVersion
  displayWidth=[int]$video.CurrentHorizontalResolution; displayHeight=[int]$video.CurrentVerticalResolution
} | ConvertTo-Json -Compress"#;

pub(super) fn diagnostics(run: &Run, fusion: &Fusion<'_>, vmx: &Path) -> Result<Value> {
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
    if !output.status.success() {
        return Err(Error::blocked("Windows console diagnostics failed"));
    }
    Ok(crate::json::parse(&output.stdout)?)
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

pub(super) fn system(run: &Run) -> Result<crate::lifecycle::Guest> {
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
    let system: System = crate::json::parse_object(&raw)
        .ok_or_else(|| Error::blocked("invalid Windows system readiness record"))?;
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
    Ok(crate::lifecycle::Guest {
        architecture: system.architecture,
        guest_version: format!("{} {}", system.caption, system.version),
        guest_session: Some("interactive-console"),
        ui_driver_version: Some(pins::WINAPP_VERSION.into()),
        fusion: Some(super::GuestDetails {
            guest_build: system.build,
            guest_update_level: system.update_level.unwrap_or_default(),
            guest_tools_version: system.tools_version.unwrap_or_default(),
        }),
    })
}

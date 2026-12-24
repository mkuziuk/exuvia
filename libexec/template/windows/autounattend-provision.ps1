<#
    Unattended provisioning driver, invoked from autounattend.xml's
    FirstLogonCommands. It exists because provisioning cannot happen in one
    logon: prepare-guest.ps1 requires VMware Tools to already be installed, and
    a fresh Windows 11 ARM guest has no network at all until Tools supplies the
    vmxnet3 driver — there is no in-box driver for it.

    So this runs in two stages across a reboot:

      Stage 1 (first logon)  install VMware Tools silently, arm stage 2 through
                             a scheduled task, restart.
      Stage 2 (next logon)   run prepare-guest.ps1, record a completion marker,
                             shut down so the host can snapshot a clean image.

    The host watches for the guest to power itself off and reads the marker over
    SSH; it never needs the console.

    Stage 2 is armed with a scheduled task rather than HKLM RunOnce. RunOnce
    would run, but under UAC admin-approval mode it runs with the account's
    *filtered* token, and prepare-guest.ps1 opens with
    `#Requires -RunAsAdministrator`. A task registered with RunLevel Highest and
    LogonType Interactive is the combination prepare-guest.ps1 actually needs:
    elevated, running as `admin`, and inside the console session, because it
    writes HKCU theme values and provisions the interactive bridge.

    Neither stage can rely on a drive letter surviving the reboot, so each
    locates the tools volume by a file it must contain, walking drive letters
    with Test-Path rather than calling Get-Volume.

    When either stage fails there is no network yet and therefore no SSH, and
    console input does not reach the guest, so the log is the only way it can
    answer a question. The answer file opens that log in Notepad at every logon
    and provisioning removes the viewer once it succeeds, which makes a console
    screenshot the read channel for a build that failed before it had a network.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string] $ToolsDrive,
    [ValidateSet('1', '2')]
    [string] $Stage = '1'
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$ProgressPreference = 'SilentlyContinue'

# C:\Users\Public, not C:\Windows\Temp. FirstLogonCommands runs with a full
# administrator token, and a file it creates under C:\Windows\Temp inherits an
# ACL granting only SYSTEM and Administrators. The interactive logon that has to
# read it back holds a UAC-filtered token, where Administrators is a deny-only
# SID, so the log was unreadable by the very session meant to display it — the
# only channel available before the guest has a network. Public grants Users
# modify, so both the elevated writer and the filtered reader can use it.
$markerRoot = 'C:\Users\Public'
$statusPath = Join-Path $markerRoot 'maclab-provision-status.json'
$logPath = Join-Path $markerRoot 'maclab-provision.log'
$stage2TaskPath = '\Maclab\'
$stage2TaskName = 'ProvisionStage2'
# Written once, by the failure path only, and never while provisioning is
# running. The console viewer opens this and nothing else: pointing it at a file
# the driver still writes means Notepad holds the handle and the next write
# fails with a sharing violation, which is a failure invented by the diagnostic
# rather than reported by it.
$verdictPath = 'C:\Users\Public\maclab-verdict.txt'

# Pretty-printed rather than compressed: this file is the one the console viewer
# opens, and Notepad on the guest neither wraps nor scrolls, so one long line is
# unreadable while one field per line is not.
function Write-Status {
    param([string] $State, [string] $Detail = '')
    ([ordered] @{
        stage = $Stage
        state = $State
        detail = $Detail
        at = (Get-Date).ToUniversalTime().ToString('o')
    } | ConvertTo-Json) | Set-Content -LiteralPath $statusPath -Encoding utf8
}

# Writes to the output stream, deliberately not to the log file directly.
#
# The caller redirects every stream of this script into the log with `*>>`, which
# holds an exclusive write handle on it for as long as the script runs. Opening
# the same file here — as Add-Content does — collides with that handle, and
# because $ErrorActionPreference is Stop the very first log line then throws into
# the trap, whose own first act is to log again. The script died before emitting
# anything, which from the host looked exactly like it never ran.
#
# One writer, therefore: emit, and let the redirection own the file. That also
# keeps the file a single encoding, so Notepad renders it as text rather than as
# UTF-16 bytes spaced out through an ANSI reader.
function Write-Log {
    param([string] $Message)
    Write-Output ("[{0}] {1}" -f (Get-Date).ToUniversalTime().ToString('o'), $Message)
}

# Finds a drive by a file it must contain, by walking drive letters directly.
#
# Deliberately not Get-Volume. Three optical devices are attached and they
# enumerate in no fixed order, so a fixed or inherited letter is not
# trustworthy — but Get-Volume is a Storage-module cmdlet, and a failure to load
# that module is a terminating error that killed this script before it could log
# a single line. Test-Path needs no module and cannot fail that way.
function Find-DriveContaining {
    param([Parameter(Mandatory = $true)][string] $LeafName)
    foreach ($code in 68..90) {
        $letter = [char] $code
        if (Test-Path -LiteralPath "${letter}:\$LeafName" -PathType Leaf) { return "${letter}:" }
    }
    return $null
}

function Resolve-ToolsDrive {
    $drive = Find-DriveContaining -LeafName 'prepare-guest.ps1'
    if (-not $drive) { throw 'The maclab tools volume was not found on any drive letter.' }
    return $drive
}

# Arms stage 2. Registered before the Tools installer runs, so a restart the
# installer initiates on its own cannot strand the build half provisioned.
# -EncodedCommand sidesteps the quoting minefield of nesting a PowerShell
# command inside a scheduled-task argument string.
function Register-Stage2Task {
    $stage2Script = @'
$ErrorActionPreference = 'Stop'
$drive = $null
foreach ($code in 68..90) {
  $letter = [char] $code
  if (Test-Path -LiteralPath "${letter}:\autounattend-provision.ps1" -PathType Leaf) { $drive = "${letter}:"; break }
}
if (-not $drive) { throw 'The maclab tools volume was not found on any drive letter.' }
& { & "$drive\autounattend-provision.ps1" -ToolsDrive $drive -Stage 2 } *>> C:\Users\Public\maclab-provision-stage2.log
'@
    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($stage2Script))
    $account = "$env:COMPUTERNAME\admin"
    $action = New-ScheduledTaskAction -Execute 'powershell.exe' `
        -Argument "-NoLogo -NoProfile -ExecutionPolicy Bypass -EncodedCommand $encoded"
    $trigger = New-ScheduledTaskTrigger -AtLogOn -User $account
    $principal = New-ScheduledTaskPrincipal -UserId $account -LogonType Interactive -RunLevel Highest
    # No -StartWhenAvailable. With it, registering an AtLogOn task during the
    # session that logon already started counts as a missed start, and the task
    # fires immediately — stage 2 ran alongside stage 1, collided with stage 1's
    # log handle, failed, and unregistered itself, so nothing ran after the
    # reboot and the guest simply sat idle.
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
        -ExecutionTimeLimit ([TimeSpan]::FromHours(2))
    Register-ScheduledTask -TaskPath $stage2TaskPath -TaskName $stage2TaskName -Action $action `
        -Trigger $trigger -Principal $principal -Settings $settings -Force | Out-Null
    Write-Log "stage 2 armed as $stage2TaskPath$stage2TaskName (Interactive, RunLevel Highest)"
}

# Records the verdict where the console viewer can read it, wrapped short.
#
# Best effort by definition: if this fails the build is already lost, and
# throwing here would replace the real error with this one. Short lines because
# this is read by screenshotting Notepad on the guest console, which neither
# wraps nor scrolls — anything past the window edge does not exist.
function Write-Verdict {
    param([string] $Message)
    try {
        $lines = @("stage $Stage FAILED", (Get-Date).ToUniversalTime().ToString('o'), '')
        foreach ($chunk in ($Message -split '(?<=\G.{60})')) {
            if ($chunk) { $lines += $chunk }
        }
        Set-Content -LiteralPath $verdictPath -Value $lines -Encoding utf8
        Start-Process -FilePath 'notepad.exe' -ArgumentList $verdictPath | Out-Null
    } catch { }
}

trap {
    Write-Log "FAILED: $_"
    Write-Log $_.ScriptStackTrace
    Write-Status -State 'failed' -Detail ([string] $_)
    Write-Verdict -Message ([string] $_)
    exit 1
}

if ($Stage -eq '1') {
    Write-Log 'stage 1: installing VMware Tools'
    Write-Status -State 'installing-tools'

    # Finding "a setup.exe" is not enough, and getting this wrong is silent and
    # slow. Three optical devices are attached, and the Windows installation
    # media has a setup.exe at its root too — so a scan that takes the first hit
    # launches Windows Setup, which opens its "Install Windows" GUI and waits
    # forever for a click nobody can send. From the host that is indistinguishable
    # from a slow Tools install: same idle CPU, same running pid, no network.
    # Identify the publisher instead of trusting the filename.
    $toolsSetup = $null
    foreach ($code in 68..90) {
        foreach ($candidate in @('setup.exe', 'setup64.exe')) {
            $path = "$([char] $code):\$candidate"
            if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { continue }
            $company = (Get-Item -LiteralPath $path).VersionInfo.CompanyName
            Write-Log "candidate installer $path published by '$company'"
            # Broadcom as well as VMware: Fusion's bundled ARM64 Tools media is
            # signed by Broadcom Inc. after the acquisition, so matching only
            # "VMware" rejects the very installer being looked for. The candidate
            # publisher is logged either way, because this is exactly the kind of
            # string that changes again without warning.
            if ($company -like '*VMware*' -or $company -like '*Broadcom*') {
                $toolsSetup = $path
                break
            }
        }
        if ($toolsSetup) { break }
    }
    if (-not $toolsSetup) { throw 'No VMware-published installer was found on any attached optical device.' }
    Write-Log "found VMware Tools installer at $toolsSetup"

    # Stage 2 is armed before the installer runs, so a restart at any moment is
    # survivable rather than fatal.
    Register-Stage2Task

    # Run through a .cmd file rather than passing arguments from PowerShell.
    #
    # The InstallShield wrapper needs /v immediately followed by a quoted MSI
    # argument list, and `/v"/qn REBOOT=R"` contains a space. Passed through
    # Start-Process, PowerShell requotes it and the wrapper never sees silent
    # mode — it opened a window and waited forever. Dropping REBOOT=R to avoid
    # the quoting removed the hang but let the MSI restart the machine roughly
    # a minute in, mid-install: the network driver landed, the VMTools service
    # did not, and stage 2 then failed on a Tools install that was never
    # finished. cmd.exe parses this file's line exactly as written, so the
    # arguments arrive intact and the reboot stays suppressed.
    # ADDLOCAL=ALL is load-bearing. The default silent feature set installed the
    # SVGA helper and the vmxnet3 driver — networking demonstrably worked — but
    # registered no VMware Tools service, which prepare-guest.ps1 requires. That
    # is a partial install, not a failed one, and it is invisible from the host
    # because the parts that make the guest reachable are exactly the parts that
    # do land. Asking for every feature removes the guesswork about which subset
    # a silent install chooses.
    $installerScript = Join-Path $env:TEMP 'maclab-install-tools.cmd'
    Set-Content -LiteralPath $installerScript -Encoding ASCII `
        -Value ('"{0}" /S /v"/qn REBOOT=R ADDLOCAL=ALL"' -f $toolsSetup)
    Write-Log "installer command: $(Get-Content -LiteralPath $installerScript -Raw)"
    $toolsTimeoutMinutes = 20
    $process = Start-Process -FilePath $env:ComSpec -ArgumentList '/c', $installerScript -PassThru
    Write-Log "Tools installer started as pid $($process.Id)"
    # Heartbeats rather than one blocking wait. In the log these are the
    # difference between "the installer is working" and "the installer is
    # sitting behind a dialog nobody can see", which otherwise look identical
    # for twenty minutes.
    $elapsedMinutes = 0
    while (-not $process.WaitForExit(60000)) {
        $elapsedMinutes++
        # A silent install that is genuinely working and one that is parked
        # behind a dialog look identical from here: same pid, same idle CPU.
        # Any window title at all is the difference, and msiexec's presence says
        # whether the wrapper ever handed off to the MSI. Ask, rather than infer.
        Write-Log "Tools installer still running after $elapsedMinutes minute(s)"
        # One item per line, and short. The log is read by screenshotting Notepad
        # on the guest console, which does not wrap and cannot be scrolled
        # without input, so anything past the window edge is simply unreadable.
        foreach ($proc in (Get-Process | Where-Object { $_.MainWindowTitle })) {
            Write-Log "  window: $($proc.ProcessName) - $($proc.MainWindowTitle)"
        }
        foreach ($proc in (Get-Process -Name msiexec, setup, setup64 -ErrorAction SilentlyContinue)) {
            Write-Log "  installer proc: $($proc.ProcessName) #$($proc.Id)"
        }
        if ($elapsedMinutes -ge $toolsTimeoutMinutes) {
            try { $process.Kill() } catch { }
            throw "VMware Tools installer did not finish within $toolsTimeoutMinutes minutes; it is most likely waiting on a dialog rather than installing silently."
        }
    }
    if ($process.ExitCode -ne 0 -and $process.ExitCode -ne 3010) {
        throw "VMware Tools installer exited $($process.ExitCode)."
    }
    Write-Log "Tools installer exited $($process.ExitCode)"

    # No service check here. Exit 3010 is ERROR_SUCCESS_REBOOT_REQUIRED — the
    # install succeeded and is finished by the restart below, so the VMware Tools
    # service legitimately does not exist yet. Asserting it at this point failed
    # a Tools install that had in fact worked. Stage 2 makes that check, after
    # the restart, where the service is genuinely expected.
    #
    # Record what reached disk before restarting, so a partial install is
    # attributable to the install rather than to the reboot that follows it.
    # Kept short: this log is read by screenshotting Notepad on the guest
    # console, which neither wraps nor scrolls, so a long path pushes the value
    # off the edge and the line says nothing.
    Write-Log "vmtoolsd: $(Test-Path -LiteralPath "$env:ProgramFiles\VMware\VMware Tools\vmtoolsd.exe")"
    Write-Log "vmtoolsd x86: $(Test-Path -LiteralPath "${env:ProgramFiles(x86)}\VMware\VMware Tools\vmtoolsd.exe")"

    # msiexec can still be committing when the wrapper returns, and a forced
    # restart during that window is a plausible way to end up with drivers
    # installed but services unregistered. Let it settle first.
    Start-Sleep -Seconds 30
    Write-Status -State 'tools-installed-restarting'
    Restart-Computer -Force
    return
}

Write-Log 'stage 2: running guest provisioning'
Write-Status -State 'provisioning'

# Deliberately not unregistered yet. This task triggers at logon and must not
# survive into the image, but unregistering before the Tools check means a run
# that fires too early — before Tools is installed — burns the single attempt
# and leaves nothing armed for the logon that actually follows the reboot. That
# is exactly how the guest ended up idle with provisioning never run. The
# unregister happens once this stage is committed to doing the work.

# prepare-guest.ps1 opens with #Requires -RunAsAdministrator, which fails with a
# message about the requirement rather than about the token. State the actual
# condition here so a failure names its own cause.
$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$elevated = ([Security.Principal.WindowsPrincipal] $identity).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator)
Write-Log "running as $($identity.Name), elevated=$elevated"
if (-not $elevated) {
    throw "Stage 2 is not elevated (running as $($identity.Name)). prepare-guest.ps1 requires a full administrator token."
}

$toolsDrive = Resolve-ToolsDrive
Write-Log "tools volume resolved to $toolsDrive"

# What the image needs from VMware Tools is its drivers — vmxnet3 for the
# network the harness reaches the guest over, and SVGA for the fixed 1440x900
# display — plus a version string, which verify-template.ps1 reads from the
# registry or the binary. It does not need the Tools *service*, and requiring
# one rejected guests whose Tools were installed and working: the ARM64 media
# registers VM3DService but nothing named VMTools. So the gate is Tools being
# present, and the service is recorded rather than demanded.
$toolsBinary = "$env:ProgramFiles\VMware\VMware Tools\vmtoolsd.exe"
$toolsKey = $null
$toolsDeadline = (Get-Date).AddSeconds(180)
while ((Get-Date) -lt $toolsDeadline) {
    $toolsKey = Get-ItemProperty 'HKLM:\SOFTWARE\VMware, Inc.\VMware Tools' -ErrorAction SilentlyContinue
    if ($null -ne $toolsKey -or (Test-Path -LiteralPath $toolsBinary)) { break }
    Start-Sleep -Seconds 10
}
Write-Log "vmtoolsd: $(Test-Path -LiteralPath $toolsBinary)"
Write-Log "tools registry: $($null -ne $toolsKey)"
if ($null -ne $toolsKey) {
    # Through PSObject.Properties, not directly: the key exists without a
    # DisplayVersion value, and under Set-StrictMode reading an absent property
    # is a terminating error. verify-template.ps1 already reads it this way.
    $displayVersion = $toolsKey.PSObject.Properties['DisplayVersion']
    if ($null -ne $displayVersion) { Write-Log "tools version: $($displayVersion.Value)" }
    else { Write-Log 'tools version: (no DisplayVersion value)' }
}
foreach ($service in (Get-Service -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -like 'vm*' -or $_.DisplayName -like '*VMware*' })) {
    Write-Log "svc: $($service.Name) = $($service.Status)"
}
if ($null -eq $toolsKey -and -not (Test-Path -LiteralPath $toolsBinary)) {
    throw 'VMware Tools is not installed after the restart.'
}

# Tools is present, so this run is the real one: retire the trigger now, before
# doing any work. Left armed it would re-enter provisioning on every boot of the
# golden image and of every clone made from it.
if (Get-ScheduledTask -TaskPath $stage2TaskPath -TaskName $stage2TaskName -ErrorAction SilentlyContinue) {
    Unregister-ScheduledTask -TaskPath $stage2TaskPath -TaskName $stage2TaskName -Confirm:$false
    Write-Log 'stage 2 task unregistered'
}

$publicKey = "$toolsDrive\id_ed25519.pub"
if (-not (Test-Path -LiteralPath $publicKey -PathType Leaf)) {
    throw "Dedicated SSH public key is missing from the tools ISO at $publicKey."
}
$winAppArchive = "$toolsDrive\winappcli-arm64.zip"
if (-not (Test-Path -LiteralPath $winAppArchive -PathType Leaf)) {
    throw "Pinned WinApp archive is missing from the tools ISO at $winAppArchive."
}

& "$toolsDrive\prepare-guest.ps1" -PublicKeyPath $publicKey -WinAppArchivePath $winAppArchive *>> $logPath

# Deliberately not $LASTEXITCODE. That variable holds the exit code of the last
# *native* command run anywhere in the session — including every native command
# inside prepare-guest.ps1 — and it is not that script's status at all. The
# script ends with a best-effort VMwareResolutionSet.exe call that is measured to
# exit non-zero on this guest, so reading $LASTEXITCODE declared a provisioning
# run that had just printed its success proof a failure, and the build then sat
# waiting for a shutdown that was never coming.
#
# A .ps1 invoked with & shares this runspace and reports failure by throwing,
# which the trap above already catches. So what is left is not to re-derive
# failure, but to require the positive proof the script prints as its last act.
# Absence of that proof is failure; a stray exit code is not.
$proof = $null
try {
    $logText = Get-Content -LiteralPath $logPath -Raw -ErrorAction Stop
    $proofStart = $logText.LastIndexOf('{')
    if ($proofStart -ge 0) {
        $proof = $logText.Substring($proofStart) | ConvertFrom-Json
    }
} catch { $proof = $null }
$prepareSucceeded = $false
if ($null -ne $proof -and $null -ne $proof.PSObject.Properties['success']) {
    $prepareSucceeded = [bool] $proof.success
}
if (-not $prepareSucceeded) {
    # prepare-guest.ps1 says why it failed on its own streams, and those are
    # redirected into the provisioning log — so an exit code on its own discards
    # the only copy of the reason. At this point the host has no way to read that
    # log back: SSH is not up yet, the account is passwordless so Tools guest
    # operations are refused, and the console keyboard carries text but neither
    # Enter nor chords, so no shell can be driven to display it. A log nothing
    # can read is not a diagnostic. Carry its tail into the verdict, which the
    # console viewer does put on screen.
    #
    # The tail, not the whole log: the verdict is read by screenshotting Notepad,
    # which neither scrolls nor wraps, so anything past roughly twenty wrapped
    # lines is invisible and crowds out the part that matters.
    $tail = ''
    try {
        $reason = @(Get-Content -LiteralPath $logPath -Tail 10 -ErrorAction Stop |
            Where-Object { $_ -match '\S' } |
            ForEach-Object { $_.Trim() })
        if ($reason.Count -gt 0) {
            $tail = ' ' + (($reason -join ' | ') -replace '\s+', ' ')
            if ($tail.Length -gt 900) { $tail = $tail.Substring(0, 900) }
        }
    } catch { }
    throw "prepare-guest.ps1 did not report success.$tail"
}

# prepare-guest.ps1 copies helpers off this ISO, and Copy-Item preserves the
# read-only attribute every ISO9660 file carries. Left set, it blocks the
# harness from replacing a run-time helper later — which is exactly the failure
# that made a helper edit look like a permissions problem.
foreach ($helper in (Get-ChildItem -LiteralPath 'C:\ProgramData\maclab' -Filter '*.ps1' -File -ErrorAction SilentlyContinue)) {
    if ($helper.IsReadOnly) { $helper.IsReadOnly = $false }
}

# The answer file arranges for the provisioning log to open at every logon, so
# that a build which dies before it has a network still has somewhere to say
# why. Provisioning succeeded, so remove it: left in place every clone would
# open Notepad on the console the harness is about to drive.
Remove-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run' `
    -Name 'MaclabProvisionLog' -ErrorAction SilentlyContinue
Write-Log 'removed the logon-time provisioning log viewer'

# Wait for the host to pin the display before powering off.
#
# The pinned mode can only be set from the host, through `vmcli MKS
# SetGuestResolution`, and only once this script has registered and started
# vmtoolsd — so the earliest the host can succeed is a moment ago. Windows
# persists the mode into the snapshot, which is the whole point: every clone
# comes up at 1440x900 without anyone asking again.
#
# So this is a handshake, and it has to be waited on from this side. Powering off
# the instant provisioning finishes means racing the host's next poll: it finds
# the guest already off, the mode was never set, and the build fails at the
# completion gate having done all the work correctly. Poll the same counter
# verify-template.ps1 reads, so "pinned" means here exactly what it means there.
#
# Bounded, and it powers off either way. A guest that refuses to shut down is the
# worst outcome available — it strands the build until its timeout with no
# diagnosis — and the host's completion gate already fails loudly and specifically
# when the mode was never pinned.
$displayDeadline = (Get-Date).AddSeconds(300)
$displayPinned = $false
while ((Get-Date) -lt $displayDeadline) {
    $video = Get-CimInstance Win32_VideoController -ErrorAction SilentlyContinue |
        Where-Object {
            $null -ne $_.CurrentHorizontalResolution -and $null -ne $_.CurrentVerticalResolution
        } | Select-Object -First 1
    if ($null -ne $video -and [int] $video.CurrentHorizontalResolution -eq 1440 -and
        [int] $video.CurrentVerticalResolution -eq 900) {
        $displayPinned = $true
        break
    }
    Start-Sleep -Seconds 5
}
if ($displayPinned) {
    Write-Log 'host pinned the display to 1440x900'
} else {
    Write-Log 'WARNING: the display was never pinned to 1440x900; powering off anyway'
}

Write-Log 'provisioning complete; shutting down for snapshot'
Write-Status -State 'provisioned'
Stop-Computer -Force

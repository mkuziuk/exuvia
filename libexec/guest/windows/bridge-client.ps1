[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [string] $RequestBase64 = '',

    [ValidateSet('health', 'exec', 'launch', 'winapp', 'see', 'readiness', 'secret-type', 'secret-clear', 'exuvia-video', 'exuvia-video-stop')]
    [string] $Command = 'health',
    [string] $VideoId = '',
    [string] $ConsoleId = '',
    [uint32] $ConsolePid = 0,

    [string[]] $Argv = @(),
    [string] $App = '',
    [AllowEmptyString()] [string] $WindowTitle = '',
    [string] $AutomationId = '',
    [string] $WindowHandle = '',
    [string] $PipeName = 'exuvia-interactive-v1',
    [string] $TaskPath = '\Exuvia\',
    [string] $TaskName = 'Interactive',
    [string] $ExpectedUser = 'admin',
    [string] $WinAppPath = 'C:\ProgramData\exuvia\winapp.exe',
    [ValidateRange(1000, 60000)] [int] $TimeoutMs = 15000
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
if ($Command -in @('exuvia-video', 'exuvia-video-stop')) {
    if ($RequestBase64 -ne '' -or $VideoId -cnotmatch '^[a-f0-9]{32}\z') { exit 64 }
    $ProgressPreference = 'SilentlyContinue'
    $eventName = "Global\exuvia-video-$VideoId"
    if ($Command -eq 'exuvia-video-stop') {
        # A separate SSH command can only signal this recording. It cannot
        # create the event, read pixels or acknowledge a stopped capture.
        try {
            $videoSignal = [Threading.EventWaitHandle]::OpenExisting(
                $eventName, [Security.AccessControl.EventWaitHandleRights]::Modify)
            try { if (-not $videoSignal.Set()) { exit 11 } } finally { $videoSignal.Dispose() }
        } catch { exit 11 }
        exit 0
    }
} elseif ($VideoId -ne '') { exit 64 }
$MaximumFrameBytes = 1048576
$MaximumSecretBytes = 4096

Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class ExuviaConsoleSession {
    [DllImport("kernel32.dll")]
    public static extern uint WTSGetActiveConsoleSessionId();
    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern bool GetNamedPipeServerProcessId(Microsoft.Win32.SafeHandles.SafePipeHandle pipe, out uint pid);
    public static System.Threading.EventWaitHandle CreateStopEvent(string name) {
        var acl = new System.Security.AccessControl.EventWaitHandleSecurity();
        acl.SetAccessRuleProtection(true, false);
        acl.AddAccessRule(new System.Security.AccessControl.EventWaitHandleAccessRule(
            System.Security.Principal.WindowsIdentity.GetCurrent().User,
            System.Security.AccessControl.EventWaitHandleRights.FullControl,
            System.Security.AccessControl.AccessControlType.Allow));
        bool created;
        var signal = new System.Threading.EventWaitHandle(false, System.Threading.EventResetMode.ManualReset,
                                                         name, out created, acl);
        if (created) return signal;
        signal.Dispose();
        throw new InvalidOperationException("Video stop event already exists");
    }
}
'@ -ReferencedAssemblies @('System.Core.dll', 'System.dll')

function Write-All([System.IO.Stream] $Stream, [byte[]] $Bytes) {
    $length = [System.BitConverter]::GetBytes([uint32] $Bytes.Length)
    $Stream.Write($length, 0, $length.Length)
    if ($Bytes.Length -gt 0) { $Stream.Write($Bytes, 0, $Bytes.Length) }
    $Stream.Flush()
}

function Read-Exact([System.IO.Stream] $Stream, [int] $Count) {
    $buffer = [byte[]]::new($Count)
    $offset = 0
    while ($offset -lt $Count) {
        $async = $Stream.BeginRead($buffer, $offset, $Count - $offset, $null, $null)
        if (-not $async.AsyncWaitHandle.WaitOne($TimeoutMs)) {
            throw 'interactive bridge response timed out'
        }
        $read = $Stream.EndRead($async)
        if ($read -le 0) { throw 'interactive bridge closed before a complete response' }
        $offset += $read
    }
    # Keep one byte array. A pipeline item per byte also loses empty frames.
    return ,$buffer
}

function Read-Frame([System.IO.Stream] $Stream) {
    $header = Read-Exact $Stream 4
    $length = [System.BitConverter]::ToUInt32($header, 0)
    [Array]::Clear($header, 0, $header.Length)
    if ($length -gt $MaximumFrameBytes) { throw 'interactive bridge response exceeds the size limit' }
    return Read-Exact $Stream ([int] $length)
}

$decodedRequestBytes = $null
if (-not [string]::IsNullOrEmpty($RequestBase64)) {
    try {
        $decodedRequestBytes = [Convert]::FromBase64String($RequestBase64)
        if ($decodedRequestBytes.Length -gt $MaximumFrameBytes) { exit 64 }
        $decodedRequestText = [System.Text.UTF8Encoding]::new($false, $true).GetString($decodedRequestBytes)
        $suppliedRequest = $decodedRequestText | ConvertFrom-Json
        if ([int] $suppliedRequest.version -ne 1) { exit 64 }
        $Command = [string] $suppliedRequest.action
        if ($Command -notin @('health', 'exec', 'launch', 'winapp', 'see', 'readiness', 'secret-type', 'secret-clear')) { exit 64 }
        $Argv = @($suppliedRequest.arguments)
        if (-not [string]::IsNullOrEmpty([string] $suppliedRequest.winappPath)) {
            $WinAppPath = [string] $suppliedRequest.winappPath
        }
        if ($Command -eq 'secret-type' -or $Command -eq 'secret-clear') {
            if ($Argv.Count -ne 4) { exit 64 }
            $App = [string] $Argv[0]
            $WindowTitle = [string] $Argv[1]
            $AutomationId = [string] $Argv[2]
            $WindowHandle = [string] $Argv[3]
            $Argv = @()
        }
    } catch { exit 64 }
    finally {
        if ($null -ne $decodedRequestBytes) { [Array]::Clear($decodedRequestBytes, 0, $decodedRequestBytes.Length) }
    }
}

if ($PipeName -cnotmatch '^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$' -or
    $TaskName -cnotmatch '^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$' -or
    $TaskPath -cnotmatch '^\\(?:[A-Za-z0-9._-]+\\)+$' -or
    [string]::IsNullOrWhiteSpace($ExpectedUser)) {
    exit 64
}
if ($Command -in @('exec', 'launch', 'winapp', 'see', 'readiness') -and $Argv.Count -eq 0) { exit 64 }
if (($Command -eq 'secret-type' -or $Command -eq 'secret-clear') -and
    ([string]::IsNullOrWhiteSpace($App) -or [string]::IsNullOrWhiteSpace($AutomationId) -or
     $WindowHandle -cnotmatch '^(?:0x[0-9A-Fa-f]+|[1-9][0-9]*)$')) { exit 64 }

$sessionId = [ExuviaConsoleSession]::WTSGetActiveConsoleSessionId()
if ($sessionId -eq [uint32]::MaxValue) { exit 10 }
$requestId = [Guid]::NewGuid().ToString('N')
$recordedUi = $ConsoleId -ne '' -or $ConsolePid -ne 0
if ($recordedUi -and ($ConsoleId -cnotmatch '^[a-f0-9]{32}\z' -or $ConsolePid -eq 0 -or
    $Command -notin @('launch', 'winapp', 'see', 'health'))) { exit 64 }
if ($Command -eq 'exuvia-video') { $requestId = $VideoId }
$request = [ordered] @{
    version = 1
    requestId = $requestId
    command = $Command
    timeoutMs = $TimeoutMs
    expectedSessionId = $sessionId
    expectedUser = $ExpectedUser
    argv = @($Argv)
    app = $App
    windowTitle = $WindowTitle
    automationId = $AutomationId
    windowHandle = $WindowHandle
    winappPath = $WinAppPath
}
$requestBytes = [System.Text.UTF8Encoding]::new($false, $true).GetBytes(
    ($request | ConvertTo-Json -Compress -Depth 5))
if ($requestBytes.Length -gt $MaximumFrameBytes) { exit 64 }

$secretBytes = $null
if ($Command -eq 'secret-type') {
    try {
        $strictUtf8 = [System.Text.UTF8Encoding]::new($false, $true)
        [Console]::InputEncoding = $strictUtf8
        $secret = [Console]::In.ReadLine()
        if ($null -eq $secret -or $secret.Length -eq 0 -or $secret.IndexOf("`r") -ge 0) { exit 13 }
        if ($null -ne [Console]::In.ReadLine()) { exit 13 }
        $secretBytes = $strictUtf8.GetBytes($secret)
        $secret = $null
        if ($secretBytes.Length -lt 1 -or $secretBytes.Length -gt $MaximumSecretBytes) { exit 13 }
    } catch { exit 13 }
}

$pipe = $null
$responseBytes = $null
$worker = $null
try {
    if ($recordedUi) {
        # Ask the known capture process for a fresh UI runner. The control
        # pipe carries only a one-byte request, a process ID and an ACK.
        $control = [System.IO.Pipes.NamedPipeClientStream]::new(
            '.', "exuvia-video-$ConsoleId-ui", [System.IO.Pipes.PipeDirection]::InOut,
            [System.IO.Pipes.PipeOptions]::Asynchronous,
            [System.Security.Principal.TokenImpersonationLevel]::Identification)
        try {
            $control.Connect($TimeoutMs)
            [uint32] $server = 0
            if (-not [ExuviaConsoleSession]::GetNamedPipeServerProcessId($control.SafePipeHandle, [ref] $server) -or
                $server -ne $ConsolePid) { exit 11 }
            $control.WriteByte(1)
            $control.Flush()
            $workerPid = [BitConverter]::ToUInt32([byte[]] (Read-Exact $control 4), 0)
            if ($workerPid -eq 0) { exit 11 }
            $control.WriteByte(0)
            $control.Flush()
        } finally { $control.Dispose() }
        $PipeName = "exuvia-video-$ConsoleId-worker"
    } else {
        # Connect locally with the current token. The registered InteractiveToken
        # task ignores duplicate starts, so require READY before using its pipe.
        $scheduler = New-Object -ComObject Schedule.Service
        $null = $scheduler.Connect()
        $folder = $scheduler.GetFolder($TaskPath.TrimEnd('\'))
        $task = $folder.GetTask($TaskName)
        # Run can silently do nothing if demand starts are disabled.
        if ($task.Path -ine "$TaskPath$TaskName" -or [int] $task.State -ne 3 -or
            -not $task.Definition.Settings.AllowDemandStart) { exit 10 }
        $null = $task.Run($null)
    }
    $pipe = [System.IO.Pipes.NamedPipeClientStream]::new(
        '.', $PipeName, [System.IO.Pipes.PipeDirection]::InOut,
        [System.IO.Pipes.PipeOptions]::Asynchronous,
        [System.Security.Principal.TokenImpersonationLevel]::Identification)
    $pipe.Connect($TimeoutMs)
    if ($recordedUi) {
        [uint32] $server = 0
        if (-not [ExuviaConsoleSession]::GetNamedPipeServerProcessId($pipe.SafePipeHandle, [ref] $server) -or
            $server -ne $workerPid) { exit 11 }
        $worker = [Diagnostics.Process]::GetProcessById($workerPid)
        if ($worker.SessionId -ne $sessionId) { exit 11 }
    }
    $pipe.ReadMode = [System.IO.Pipes.PipeTransmissionMode]::Byte
    Write-All $pipe $requestBytes
    if ($Command -eq 'secret-type') { Write-All $pipe $secretBytes }
    $responseBytes = Read-Frame $pipe
    $responseText = [System.Text.UTF8Encoding]::new($false, $true).GetString($responseBytes)
    $response = $responseText | ConvertFrom-Json
} catch {
    exit 10
} finally {
    if ($null -ne $pipe) { $pipe.Dispose() }
    if ($null -ne $requestBytes) { [Array]::Clear($requestBytes, 0, $requestBytes.Length) }
    if ($null -ne $secretBytes) { [Array]::Clear($secretBytes, 0, $secretBytes.Length) }
    if ($null -ne $responseBytes) { [Array]::Clear($responseBytes, 0, $responseBytes.Length) }
}

$taskExitDeadline = [DateTime]::UtcNow.AddMilliseconds($TimeoutMs)
try {
    if ($recordedUi) {
        if ([uint32] $response.session.pid -ne $workerPid -or -not $worker.WaitForExit($TimeoutMs)) { exit 11 }
    } else {
        # Re-read the registration until READY. Only QUEUED and RUNNING
        # can become ready during this wait. Never start the action again.
        while ($true) {
            $state = [int] $folder.GetTask($TaskName).State
            if ([DateTime]::UtcNow -ge $taskExitDeadline) { exit 10 }
            if ($state -eq 3) { break }
            if ($state -notin 2, 4) { exit 10 }
            Start-Sleep -Milliseconds 20
        }
    }
} catch {
    exit 10
} finally {
    if ($null -ne $worker) { $worker.Dispose() }
    $task = $folder = $scheduler = $null
}

$actualUser = [string] $response.session.user
$actualLeaf = ($actualUser -split '\\')[-1]
if ([string] $response.requestId -cne $requestId -or
    [uint32] $response.session.sessionId -ne $sessionId -or
    [uint32] $response.session.activeConsoleSessionId -ne $sessionId -or
    $actualLeaf -ine $ExpectedUser) {
    exit 10
}
if ($Command -eq 'health' -and $null -ne $response.output) {
    $response.output.task = "$TaskPath$TaskName"
}
if ($Command -eq 'exuvia-video') {
    if (-not [bool] $response.success -or [int] $response.output.videoPid -le 0) { exit 10 }
    $video = [System.IO.Pipes.NamedPipeClientStream]::new(
        '.', "exuvia-video-$requestId", [System.IO.Pipes.PipeDirection]::InOut,
        [System.IO.Pipes.PipeOptions]::None,
        [System.Security.Principal.TokenImpersonationLevel]::Identification)
    $stop = $null
    try {
        $video.Connect($TimeoutMs)
        [uint32] $server = 0
        if (-not [ExuviaConsoleSession]::GetNamedPipeServerProcessId($video.SafePipeHandle, [ref] $server) -or
            $server -ne [uint32] $response.output.videoPid) { exit 11 }
        $reader = [System.IO.BinaryReader]::new($video)
        $stdout = [Console]::OpenStandardOutput()
        # No stdin dependency on the long-lived Windows SSH connection.
        $stop = [ExuviaConsoleSession]::CreateStopEvent($eventName)
        $stdout.WriteByte(86)
        $stdout.Write([BitConverter]::GetBytes($server), 0, 4)
        $stdout.Flush()
        $clock = [Diagnostics.Stopwatch]::StartNew()
        while (-not $stop.WaitOne(0)) {
            $next = $clock.ElapsedMilliseconds + 125
            $video.WriteByte(1)
            $video.Flush()
            $length = $reader.ReadUInt32()
            if ($length -le 0 -or $length -gt 4194304) { exit 12 }
            $stdout.WriteByte(70)
            $stdout.Write([BitConverter]::GetBytes([uint32] $length), 0, 4)
            $bytes = $reader.ReadBytes([int] $length)
            if ($bytes.Length -ne $length) { exit 12 }
            for ($offset = 0; $offset -lt $bytes.Length; $offset += 16384) {
                $stdout.Write($bytes, $offset, [Math]::Min(16384, $bytes.Length - $offset))
            }
            $stdout.Flush()
            $delay = $next - $clock.ElapsedMilliseconds
            if ($delay -gt 0) { [void] $stop.WaitOne([int] $delay) }
        }
        # Require the capture process itself to acknowledge the stop.
        $video.WriteByte(0)
        $video.Flush()
        if ($reader.ReadByte() -ne 0) { exit 12 }
        $stdout.WriteByte(0)
        $stdout.Flush()
    } catch { exit 13 }
    finally {
        if ($null -ne $stop) { $stop.Dispose() }
        $video.Dispose()
    }
    exit 0
}
$publicResponse = [ordered] @{
    success = [bool] $response.success
    session = $response.session
    exitCode = [int] $response.exitCode
    output = $response.output
    error = $response.error
}
Write-Output ($publicResponse | ConvertTo-Json -Compress -Depth 8)
if (-not [bool] $response.success) {
    if ($Command -eq 'secret-clear' -or $Command -eq 'secret-type') { exit 12 }
    exit 1
}
exit 0

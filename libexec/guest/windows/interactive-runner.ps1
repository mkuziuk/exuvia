[CmdletBinding()]
param(
    [string] $PipeName = 'exuvia-interactive-v1',
    [string] $ExpectedUser = 'admin',
    [string] $WinAppPath = 'C:\ProgramData\exuvia\winapp.exe',
    [ValidateRange(1000, 60000)] [int] $ConnectTimeoutMs = 15000,
    [string] $VideoPipeName = '',
    [uint32] $VideoSessionId = 0
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$MaximumFrameBytes = 1048576
$MaximumSecretBytes = 4096
$MaximumArgCount = 128
$MaximumArgBytes = 8192

Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Diagnostics;
using System.IO;
using System.IO.Pipes;
using System.Runtime.InteropServices;
using System.Security.AccessControl;
using System.Security.Principal;
using System.Text;
using Microsoft.Win32.SafeHandles;

public static class ExuviaInteractiveNative {
    private const uint PIPE_ACCESS_DUPLEX = 0x00000003;
    private const uint FILE_FLAG_FIRST_PIPE_INSTANCE = 0x00080000;
    private const uint FILE_FLAG_OVERLAPPED = 0x40000000;
    private const uint PIPE_TYPE_BYTE = 0x00000000;
    private const uint PIPE_READMODE_BYTE = 0x00000000;
    private const uint PIPE_WAIT = 0x00000000;
    private const uint PIPE_REJECT_REMOTE_CLIENTS = 0x00000008;

    [StructLayout(LayoutKind.Sequential)]
    private struct SECURITY_ATTRIBUTES {
        public int nLength;
        public IntPtr lpSecurityDescriptor;
        [MarshalAs(UnmanagedType.Bool)] public bool bInheritHandle;
    }

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern SafePipeHandle CreateNamedPipe(
        string name, uint openMode, uint pipeMode, uint maxInstances,
        uint outBufferSize, uint inBufferSize, uint defaultTimeout,
        ref SECURITY_ATTRIBUTES securityAttributes);

    [DllImport("kernel32.dll")]
    public static extern uint WTSGetActiveConsoleSessionId();

    [DllImport("kernel32.dll")]
    private static extern IntPtr GetConsoleWindow();

    [DllImport("user32.dll")]
    private static extern bool ShowWindow(IntPtr window, int command);

    [DllImport("user32.dll")]
    private static extern bool IsWindowVisible(IntPtr window);

    public static bool ClearTaskConsole() {
        IntPtr window = GetConsoleWindow();
        if (window == IntPtr.Zero) return true;
        const int SW_HIDE = 0;
        ShowWindow(window, SW_HIDE);
        return !IsWindowVisible(window);
    }

    [DllImport("user32.dll")]
    public static extern bool SetProcessDPIAware();

    public static NamedPipeServerStream CreateServer(string pipeName, SecurityIdentifier userSid) {
        var security = new PipeSecurity();
        security.SetAccessRuleProtection(true, false);
        security.SetOwner(userSid);
        security.AddAccessRule(new PipeAccessRule(userSid, PipeAccessRights.FullControl, AccessControlType.Allow));
        security.AddAccessRule(new PipeAccessRule(
            new SecurityIdentifier(WellKnownSidType.LocalSystemSid, null),
            PipeAccessRights.FullControl, AccessControlType.Allow));
        byte[] descriptor = security.GetSecurityDescriptorBinaryForm();
        var descriptorHandle = GCHandle.Alloc(descriptor, GCHandleType.Pinned);
        try {
            var attributes = new SECURITY_ATTRIBUTES {
                nLength = Marshal.SizeOf(typeof(SECURITY_ATTRIBUTES)),
                lpSecurityDescriptor = descriptorHandle.AddrOfPinnedObject(),
                bInheritHandle = false
            };
            uint openMode = PIPE_ACCESS_DUPLEX | FILE_FLAG_FIRST_PIPE_INSTANCE | FILE_FLAG_OVERLAPPED;
            uint pipeMode = PIPE_TYPE_BYTE | PIPE_READMODE_BYTE | PIPE_WAIT | PIPE_REJECT_REMOTE_CLIENTS;
            var handle = CreateNamedPipe(@"\\.\pipe\" + pipeName, openMode, pipeMode, 1,
                65536, 65536, 0, ref attributes);
            if (handle == null || handle.IsInvalid) {
                int error = Marshal.GetLastWin32Error();
                if (handle != null) handle.Dispose();
                throw new Win32Exception(error, "Could not create the hardened exuvia named pipe");
            }
            return new NamedPipeServerStream(PipeDirection.InOut, true, false, handle);
        } finally {
            Array.Clear(descriptor, 0, descriptor.Length);
            descriptorHandle.Free();
        }
    }

    private static string Quote(string value) {
        if (value.Length > 0 && value.IndexOfAny(new[] {' ', '\t', '\n', '\v', '"'}) < 0) return value;
        var result = new StringBuilder();
        result.Append('"');
        int slashes = 0;
        foreach (char c in value) {
            if (c == '\\') { slashes++; continue; }
            if (c == '"') {
                result.Append('\\', slashes * 2 + 1).Append('"');
                slashes = 0;
                continue;
            }
            result.Append('\\', slashes).Append(c);
            slashes = 0;
        }
        result.Append('\\', slashes * 2).Append('"');
        return result.ToString();
    }

    private static ProcessStartInfo StartInfo(string[] argv, bool redirect) {
        if (argv == null || argv.Length == 0) throw new ArgumentException("argv is empty");
        var arguments = new string[Math.Max(0, argv.Length - 1)];
        if (arguments.Length > 0) Array.Copy(argv, 1, arguments, 0, arguments.Length);
        var info = new ProcessStartInfo {
            FileName = argv[0],
            Arguments = string.Join(" ", Array.ConvertAll(arguments, Quote)),
            UseShellExecute = false,
            // Only the redirected WinApp CLI runs without a console.
            // A launched test application keeps its normal window behavior.
            CreateNoWindow = redirect,
            RedirectStandardOutput = redirect,
            RedirectStandardError = redirect,
            WorkingDirectory = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile)
        };
        return info;
    }

    public static Process StartProcess(string[] argv) {
        var process = Process.Start(StartInfo(argv, false));
        if (process == null) throw new InvalidOperationException("Process did not start");
        return process;
    }

    // The recorder can only start a fresh copy of the fixed UI helper.
    // No application path, command or arguments come from the control pipe.
    public static Process StartUiWorker(string pipeName, uint session) {
        var info = StartInfo(new[] {
            Path.Combine(Environment.SystemDirectory, @"WindowsPowerShell\v1.0\powershell.exe"),
            "-NoLogo", "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass",
            "-File", @"C:\ProgramData\exuvia\interactive-runner.ps1", "-PipeName", pipeName,
            "-VideoSessionId", session.ToString()
        }, false);
        info.CreateNoWindow = true;
        return Process.Start(info);
    }

    public static int Start(string[] argv) {
        using (var process = StartProcess(argv)) { return process.Id; }
    }

    public static string[] Run(string[] argv, int timeoutMs, int outputLimit, out int exitCode) {
        using (var process = Process.Start(StartInfo(argv, true))) {
            if (process == null) throw new InvalidOperationException("Process did not start");
            var stdoutTask = process.StandardOutput.ReadToEndAsync();
            var stderrTask = process.StandardError.ReadToEndAsync();
            if (!process.WaitForExit(timeoutMs)) {
                try { process.Kill(); } catch { }
                throw new TimeoutException("Interactive command timed out");
            }
            System.Threading.Tasks.Task.WaitAll(new System.Threading.Tasks.Task[] { stdoutTask, stderrTask }, timeoutMs);
            exitCode = process.ExitCode;
            string stdout = stdoutTask.Result;
            string stderr = stderrTask.Result;
            if (Encoding.UTF8.GetByteCount(stdout) > outputLimit || Encoding.UTF8.GetByteCount(stderr) > outputLimit)
                throw new InvalidDataException("Interactive command output exceeded the limit");
            return new[] { stdout, stderr };
        }
    }
}
'@ -ReferencedAssemblies @('System.Core.dll', 'System.dll')

function Read-Exact([System.IO.Stream] $Stream, [int] $Count) {
    $buffer = [byte[]]::new($Count)
    $offset = 0
    while ($offset -lt $Count) {
        $async = $Stream.BeginRead($buffer, $offset, $Count - $offset, $null, $null)
        if (-not $async.AsyncWaitHandle.WaitOne(15000)) { throw 'pipe read timed out' }
        $read = $Stream.EndRead($async)
        if ($read -le 0) { throw 'pipe closed before the request was complete' }
        $offset += $read
    }
    # Return the original buffer so the caller can clear it after decoding.
    return ,$buffer
}

function Read-Frame([System.IO.Stream] $Stream, [int] $Limit) {
    $header = Read-Exact $Stream 4
    $length = [System.BitConverter]::ToUInt32($header, 0)
    [Array]::Clear($header, 0, $header.Length)
    if ($length -gt $Limit) { throw 'pipe frame exceeds the size limit' }
    return Read-Exact $Stream ([int] $length)
}

function Write-Response([System.IO.Stream] $Stream, [System.Collections.IDictionary] $Response) {
    $bytes = [System.Text.UTF8Encoding]::new($false, $true).GetBytes(
        ($Response | ConvertTo-Json -Compress -Depth 6))
    try {
        if ($bytes.Length -gt $MaximumFrameBytes) { throw 'response exceeds the size limit' }
        $header = [System.BitConverter]::GetBytes([uint32] $bytes.Length)
        $Stream.Write($header, 0, $header.Length)
        $Stream.Write($bytes, 0, $bytes.Length)
        $Stream.Flush()
        [Array]::Clear($header, 0, $header.Length)
    } finally {
        [Array]::Clear($bytes, 0, $bytes.Length)
    }
}

function Invoke-ObservationStep([string[]] $Arguments, [DateTime] $Deadline) {
    $remaining = [int] ($Deadline - [DateTime]::UtcNow).TotalMilliseconds
    if ($remaining -le 0) { throw 'WinApp observation timed out' }
    $code = 0
    $captured = [ExuviaInteractiveNative]::Run(
        (@($WinAppPath, 'ui') + $Arguments), $remaining, 524288, [ref] $code)
    if ($code -ne 0 -or [string]::IsNullOrWhiteSpace($captured[0])) { throw 'WinApp observation failed' }
    return $captured[0]
}

function Get-ReadinessVariance(
    [string] $Path,
    [ValidateRange(1, 16384)] [int] $ExpectedWidth,
    [ValidateRange(1, 16384)] [int] $ExpectedHeight
) {
    $item = Get-Item -LiteralPath $Path -Force
    if ($item.PSIsContainer -or
        (($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) -or
        $item.Length -lt 1024) {
        throw 'Screenshot is not a safe nonempty regular file.'
    }

    Add-Type -AssemblyName System.Drawing
    $bitmap = [Drawing.Bitmap]::new($item.FullName)
    try {
        if ($bitmap.Width -ne $ExpectedWidth -or $bitmap.Height -ne $ExpectedHeight) {
            throw 'Screenshot dimensions differ from WinApp capture metadata.'
        }
        $colors = New-Object 'Collections.Generic.HashSet[int]'
        $stepX = [Math]::Max(1, [int]($bitmap.Width / 100))
        $stepY = [Math]::Max(1, [int]($bitmap.Height / 100))
        for ($x = 0; $x -lt $bitmap.Width; $x += $stepX) {
            for ($y = 0; $y -lt $bitmap.Height; $y += $stepY) {
                [void]$colors.Add($bitmap.GetPixel($x, $y).ToArgb())
                if ($colors.Count -gt 1) { break }
            }
            if ($colors.Count -gt 1) { break }
        }
        if ($colors.Count -le 1) { throw 'Screenshot is visually blank.' }
        [ordered]@{
            nonblank = $true
            sampledColors = $colors.Count
            width = $bitmap.Width
            height = $bitmap.Height
        }
    } finally {
        $bitmap.Dispose()
    }
}

function Get-ObservationWindow(
    [string] $App, [string] $WantedTitle, [DateTime] $Deadline,
    [switch] $WaitForWindow, [Collections.ArrayList] $Probes
) {
    do {
        $queryDeadline = $Deadline
        if ($null -ne $Probes) {
            # Bound a cold WinApp query separately from the launch budget.
            $now = [DateTime]::UtcNow
            if ($now -ge $Deadline) { throw 'WinApp launch timed out' }
            if ($queryDeadline -gt $now.AddSeconds(30)) { $queryDeadline = $now.AddSeconds(30) }
            $probe = @{
                timeout_seconds = [Math]::Ceiling(($queryDeadline - $now).TotalSeconds)
                bridge_status = 1; window_count = 0
            }
            [void] $Probes.Add($probe)
        }
        try {
            $listJson = Invoke-ObservationStep @('list-windows', '-a', $App, '--json') $queryDeadline
        } catch {
            # The process may not be visible to WinApp yet. Retry only the
            # read-only launch query, never the launch or a user action.
            if ($null -eq $Probes -or [DateTime]::UtcNow -ge $Deadline) { throw }
            Start-Sleep -Milliseconds 250
            continue
        }
        # Windows PowerShell 5.1 emits a root array as one pipeline item.
        # PowerShell 7 enumerates it, so [] yields no output and [w] yields w.
        $list = $listJson | ConvertFrom-Json
        if ($list -is [array]) {
            $windows = $list
        } elseif ($null -eq $list) {
            if ($listJson -notmatch '^\s*\[\s*\]\s*$') { throw 'invalid WinApp window list' }
            $windows = @()
        } elseif ($list.PSObject.Properties['value'] -and $list.PSObject.Properties['Count']) {
            $windows = @($list.value)
            if (($list.Count -isnot [int] -and $list.Count -isnot [long]) -or $windows.Count -ne $list.Count) {
                throw 'inconsistent WinApp window count'
            }
        } else {
            $windows = @($list)
        }
        if ($null -ne $Probes) {
            $probe.bridge_status = 0
            $probe.window_count = $windows.Count
        }
        # A newly started GUI can be idle before WinApp sees its first window.
        # Wait only for absence. Ambiguous results are never retried or ranked.
        if (-not $WaitForWindow -or $windows.Count -ne 0) { break }
        $remaining = [int] ($Deadline - [DateTime]::UtcNow).TotalMilliseconds
        if ($remaining -le 0) { throw 'WinApp window did not appear before the deadline' }
        Start-Sleep -Milliseconds ([Math]::Min(100, $remaining))
    } while ($true)
    $windows = @($windows | Where-Object { !$WantedTitle -or $_.title -ceq $WantedTitle })
    if ($windows.Count -ne 1) { throw 'expected one exact visible window' }
    $hwnd = [string] $windows[0].hwnd
    if ($hwnd -notmatch '^(0x[0-9A-Fa-f]+|[1-9][0-9]*)$') { throw 'invalid window handle' }
    return $windows[0]
}

function Save-ObservationDesktop([string] $ImagePath) {
    if ($ImagePath -cnotmatch '^C:\\Windows\\Temp\\exuvia-[A-Za-z0-9._-]+\.png\z' -or
        [ExuviaInteractiveNative]::WTSGetActiveConsoleSessionId() -ne $sessionId) {
        throw 'invalid desktop capture target'
    }
    $path = [IO.Path]::ChangeExtension($ImagePath, 'desktop.png')
    $null = [ExuviaInteractiveNative]::SetProcessDPIAware()
    Add-Type -AssemblyName System.Windows.Forms
    Add-Type -AssemblyName System.Drawing
    $bounds = [System.Windows.Forms.SystemInformation]::VirtualScreen
    $bitmap = [System.Drawing.Bitmap]::new($bounds.Width, $bounds.Height)
    $graphics = $file = $null
    try {
        $graphics = [System.Drawing.Graphics]::FromImage($bitmap)
        $graphics.CopyFromScreen($bounds.Left, $bounds.Top, 0, 0, $bitmap.Size)
        $file = [IO.File]::Open($path, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write)
        $bitmap.Save($file, [System.Drawing.Imaging.ImageFormat]::Png)
        return @{ path = $path; width = $bitmap.Width; height = $bitmap.Height }
    } finally {
        if ($null -ne $file) { $file.Dispose() }
        if ($null -ne $graphics) { $graphics.Dispose() }
        $bitmap.Dispose()
    }
}

function Get-ValidatedArgv($Value) {
    $items = @($Value)
    if ($items.Count -lt 1 -or $items.Count -gt $MaximumArgCount) { throw 'invalid argv count' }
    $result = New-Object 'System.Collections.Generic.List[string]'
    $utf8 = [System.Text.UTF8Encoding]::new($false, $true)
    foreach ($item in $items) {
        $text = [string] $item
        if ([string]::IsNullOrEmpty($text) -or $text.IndexOf([char] 0) -ge 0 -or
            $utf8.GetByteCount($text) -gt $MaximumArgBytes) { throw 'invalid argv value' }
        $result.Add($text)
    }
    return [string[]] $result
}

function Resolve-AllowedExecutable([string] $Path) {
    if ([string]::IsNullOrWhiteSpace($Path) -or $Path.IndexOf([char] 0) -ge 0) {
        throw 'executable path is invalid'
    }
    $canonical = [IO.Path]::GetFullPath($Path)
    if ([System.IO.Path]::GetExtension($canonical) -ine '.exe') {
        throw 'interactive exec requires an EXE file'
    }
    $item = Get-Item -LiteralPath $canonical -Force -ErrorAction Stop
    if ($item.PSIsContainer -or
        (($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0)) {
        throw 'interactive executable is not a regular file'
    }

    # This list must stay identical to Get-ProgramFilesRoots in
    # install-artifact.ps1. On ARM64 a redirected host process sees a redirected
    # $env:ProgramFiles, so the installer deliberately resolves through
    # ProgramW6432 and the literal roots as well; an allowlist that omits them
    # would reject the exact executable the installer just resolved and turn a
    # successful install into a blocked launch.
    $programFilesRoots = @(
        $env:ProgramFiles,
        ${env:ProgramFiles(x86)},
        $env:ProgramW6432,
        (Join-Path $env:SystemDrive 'Program Files'),
        (Join-Path $env:SystemDrive 'Program Files (x86)'),
        (Join-Path $env:SystemDrive 'Program Files (Arm)')
    )
    $allowedRoot = $null
    foreach ($candidate in $programFilesRoots) {
        if ([string]::IsNullOrWhiteSpace($candidate)) { continue }
        $root = [System.IO.Path]::GetFullPath($candidate).TrimEnd('\')
        if ($canonical.StartsWith($root + '\', [System.StringComparison]::OrdinalIgnoreCase)) {
            $allowedRoot = $root
            break
        }
    }
    if ($null -eq $allowedRoot) {
        $runsRoot = [System.IO.Path]::GetFullPath((Join-Path $env:ProgramData 'exuvia\runs')).TrimEnd('\')
        $relative = $canonical.Substring([Math]::Min($canonical.Length, $runsRoot.Length)).TrimStart('\')
        $parts = @($relative -split '\\')
        if (-not $canonical.StartsWith($runsRoot + '\', [System.StringComparison]::OrdinalIgnoreCase) -or
            $parts.Count -ne 3 -or $parts[0] -cnotmatch '^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$' -or
            $parts[1] -cne 'apps' -or $parts[2] -cnotmatch '^[A-Za-z0-9][A-Za-z0-9._-]{0,127}\.exe$') {
            throw 'interactive executable is outside an allowed install root'
        }
        $allowedRoot = $runsRoot
    }

    $directory = $item.Directory
    while ($null -ne $directory) {
        if (($directory.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
            throw 'interactive executable has a reparse-point ancestor'
        }
        if ($directory.FullName.TrimEnd('\') -ieq $allowedRoot.TrimEnd('\')) { break }
        $directory = $directory.Parent
    }
    if ($null -eq $directory) { throw 'interactive executable escaped its allowed root' }
    return $canonical
}

function Resolve-SecureValuePattern([string] $App, [string] $WindowTitle, [string] $AutomationId, [string] $WindowHandle) {
    Add-Type -AssemblyName UIAutomationClient
    Add-Type -AssemblyName UIAutomationTypes
    if ([string]::IsNullOrWhiteSpace($AutomationId)) { throw 'an exact AutomationId is required' }
    try {
        $expectedHandle = if ($WindowHandle.StartsWith('0x', [StringComparison]::OrdinalIgnoreCase)) {
            [Convert]::ToInt64($WindowHandle.Substring(2), 16)
        } else { [Convert]::ToInt64($WindowHandle, 10) }
    } catch { throw 'an exact persisted HWND is required' }
    if ($expectedHandle -le 0) { throw 'an exact persisted HWND is required' }
    $root = [System.Windows.Automation.AutomationElement]::RootElement
    $windows = $root.FindAll(
        [System.Windows.Automation.TreeScope]::Children,
        [System.Windows.Automation.Condition]::TrueCondition)
    $windowMatches = @()
    foreach ($window in $windows) {
        if ([int64] $window.Current.NativeWindowHandle -ne $expectedHandle) { continue }
        $appMatches = $false
        $candidateProcessId = $window.Current.ProcessId
        if ($App -match '^[0-9]+$') {
            $appMatches = ($candidateProcessId -eq [int] $App)
        } else {
            try { $appMatches = ([System.Diagnostics.Process]::GetProcessById($candidateProcessId).ProcessName -ieq $App) } catch { }
            if (-not $appMatches) { $appMatches = ($window.Current.Name -ceq $App) }
        }
        if (-not $appMatches) { continue }
        if (-not [string]::IsNullOrEmpty($WindowTitle) -and $window.Current.Name -cne $WindowTitle) { continue }
        $windowMatches += $window
    }
    if ($windowMatches.Count -ne 1) { throw 'expected exactly one exact app/window match' }

    $condition = [System.Windows.Automation.PropertyCondition]::new(
        [System.Windows.Automation.AutomationElement]::AutomationIdProperty, $AutomationId)
    $fields = $windowMatches[0].FindAll([System.Windows.Automation.TreeScope]::Descendants, $condition)
    if ($fields.Count -ne 1) { throw 'expected exactly one element with the exact AutomationId' }
    $field = $fields[0]
    $rect = $field.Current.BoundingRectangle
    if (-not $field.Current.IsPassword -or -not $field.Current.IsEnabled -or $field.Current.IsOffscreen -or
        $rect.IsEmpty -or $rect.Width -le 0 -or $rect.Height -le 0) {
        throw 'target is not a visible, enabled password field with usable bounds'
    }
    $patternObject = $null
    if (-not $field.TryGetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern, [ref] $patternObject)) {
        throw 'password field does not expose ValuePattern'
    }
    $pattern = [System.Windows.Automation.ValuePattern] $patternObject
    if ($pattern.Current.IsReadOnly) { throw 'password field ValuePattern is read-only' }
    return $pattern
}

if ($PipeName -cnotmatch '^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$' -or
    [string]::IsNullOrWhiteSpace($ExpectedUser)) { exit 64 }

$identity = [System.Security.Principal.WindowsIdentity]::GetCurrent()
if ($identity.User -isnot [System.Security.Principal.SecurityIdentifier]) { exit 70 }
$actualUser = $identity.Name
$actualLeaf = ($actualUser -split '\\')[-1]
$sessionId = [System.Diagnostics.Process]::GetCurrentProcess().SessionId
$activeSessionId = [ExuviaInteractiveNative]::WTSGetActiveConsoleSessionId()
if ($actualLeaf -ine $ExpectedUser -or $sessionId -le 0 -or $sessionId -ne $activeSessionId) { exit 70 }

# The verified interactive child captures frames on one private pipe. A
# second first-instance, local SID-restricted pipe accepts a single fixed
# operation: start one console-free UI worker on the same desktop.
if ($VideoPipeName -ne '') {
    if ($VideoPipeName -cnotmatch '^exuvia-video-[a-f0-9]{32}$' -or $VideoSessionId -ne $sessionId) { exit 64 }
    Add-Type -AssemblyName System.Drawing
    $stream = [ExuviaInteractiveNative]::CreateServer($VideoPipeName, $identity.User)
    $bitmap = $graphics = $jpeg = $control = $worker = $null
    try {
        $wait = $stream.BeginWaitForConnection($null, $null)
        if (-not $wait.AsyncWaitHandle.WaitOne($ConnectTimeoutMs)) { exit 71 }
        $stream.EndWaitForConnection($wait)
        $control = [ExuviaInteractiveNative]::CreateServer("$VideoPipeName-ui", $identity.User)
        $pending = $control.BeginWaitForConnection($null, $null)
        # Per-clone readiness has already proved this exact fixed display.
        $bitmap = [System.Drawing.Bitmap]::new(1440, 900)
        $graphics = [System.Drawing.Graphics]::FromImage($bitmap)
        $jpeg = [System.IO.MemoryStream]::new()
        $deadline = [DateTime]::UtcNow.AddHours(2)
        while ([DateTime]::UtcNow -lt $deadline) {
            $op = (Read-Exact $stream 1)[0]
            if ($op -eq 0) {
                if ($null -ne $worker -and -not $worker.HasExited) { exit 74 }
                $control.Dispose()
                $control = $null
                $stream.WriteByte(0)
                $stream.Flush()
                exit 0
            }
            if ($op -ne 1 -or [ExuviaInteractiveNative]::WTSGetActiveConsoleSessionId() -ne $sessionId) { exit 70 }
            if ($pending.IsCompleted) {
                $control.EndWaitForConnection($pending)
                if ((Read-Exact $control 1)[0] -ne 1) { exit 74 }
                if ($null -ne $worker) {
                    if (-not $worker.HasExited) { exit 74 }
                    $worker.Dispose()
                }
                $worker = [ExuviaInteractiveNative]::StartUiWorker("$VideoPipeName-worker", $sessionId)
                $control.Write([BitConverter]::GetBytes([uint32] $worker.Id), 0, 4)
                $control.Flush()
                if ((Read-Exact $control 1)[0] -ne 0) { exit 74 }
                $control.Disconnect()
                $pending = $control.BeginWaitForConnection($null, $null)
            }
            $graphics.CopyFromScreen(0, 0, 0, 0, $bitmap.Size)
            $jpeg.SetLength(0)
            $jpeg.Position = 0
            $bitmap.Save($jpeg, [System.Drawing.Imaging.ImageFormat]::Jpeg)
            if ($jpeg.Length -le 0 -or $jpeg.Length -gt 4194304) { exit 72 }
            $stream.Write([BitConverter]::GetBytes([uint32] $jpeg.Length), 0, 4)
            $stream.Write($jpeg.GetBuffer(), 0, [int] $jpeg.Length)
            $stream.Flush()
        }
        exit 73
    } finally {
        if ($null -ne $worker) { $worker.Dispose() }
        if ($null -ne $control) { $control.Dispose() }
        if ($null -ne $jpeg) { $jpeg.Dispose() }
        if ($null -ne $graphics) { $graphics.Dispose() }
        if ($null -ne $bitmap) { $bitmap.Dispose() }
        $stream.Dispose()
    }
}

$videoWorker = $VideoSessionId -ne 0
if ($videoWorker -and ($sessionId -ne $VideoSessionId -or
    $PipeName -cnotmatch '^exuvia-video-[a-f0-9]{32}-worker\z')) { exit 70 }

# Task Scheduler opens a PowerShell console over the test window. Only
# affect this task's own console. Video workers start without one.
if (-not $videoWorker -and -not [ExuviaInteractiveNative]::ClearTaskConsole()) { exit 70 }

$pipe = $null
$requestBytes = $null
$secretBytes = $null
$requestId = ''
$exitCode = 1
$output = $null
try {
    $pipe = [ExuviaInteractiveNative]::CreateServer($PipeName, $identity.User)
    $waiting = $pipe.BeginWaitForConnection($null, $null)
    if (-not $waiting.AsyncWaitHandle.WaitOne($ConnectTimeoutMs)) { exit 71 }
    $pipe.EndWaitForConnection($waiting)
    $requestBytes = Read-Frame $pipe $MaximumFrameBytes
    $requestText = [System.Text.UTF8Encoding]::new($false, $true).GetString($requestBytes)
    $request = $requestText | ConvertFrom-Json
    $requestId = [string] $request.requestId
    if ([int] $request.version -ne 1 -or $requestId -cnotmatch '^[a-f0-9]{32}$' -or
        [uint32] $request.expectedSessionId -ne $activeSessionId -or
        [string] $request.expectedUser -ine $actualLeaf) { throw 'client console proof did not match runner' }
    $timeoutMs = [Math]::Min(60000, [Math]::Max(1000, [int] $request.timeoutMs))
    $command = [string] $request.command
    if ($videoWorker -and $command -notin @('launch', 'winapp', 'see', 'health')) {
        throw 'command is not a recorded UI action'
    }
    if (-not [string]::IsNullOrEmpty([string] $request.winappPath) -and
        [System.IO.Path]::GetFullPath([string] $request.winappPath) -cne [System.IO.Path]::GetFullPath($WinAppPath)) {
        throw 'request tried to override the pinned WinApp path'
    }
    $output = $null
    $exitCode = 0

    switch ($command) {
        'health' {
            $versionCapture = [ExuviaInteractiveNative]::Run(
                @($WinAppPath, '--version'), 10000, 65536, [ref] $exitCode)
            if ($exitCode -ne 0 -or [string]::IsNullOrWhiteSpace($versionCapture[0])) {
                throw 'pinned WinApp version check failed'
            }
            $output = @{
                task = '\Exuvia\Interactive'; interactive = $true
                pipeName = $PipeName; pipeFirstInstance = $true
                pipeRejectRemoteClients = $true; pipeInstances = 1
                pipeAclSids = @($identity.User.Value, 'S-1-5-18')
                winappVersion = $versionCapture[0].Trim()
            }
        }
        'exuvia-video' {
            if ($PSCommandPath -ine 'C:\ProgramData\exuvia\interactive-runner.ps1') { throw 'unexpected runner path' }
            $videoArguments = @(
                '-NoLogo', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass',
                '-File', $PSCommandPath, '-VideoPipeName', "exuvia-video-$requestId",
                '-VideoSessionId', [string] $sessionId
            )
            $recorder = Start-Process -FilePath "$PSHOME\powershell.exe" -WindowStyle Hidden -ArgumentList $videoArguments -PassThru
            try { $output = @{ videoPid = $recorder.Id } } finally { $recorder.Dispose() }
        }
        'exec' {
            $argv = @(Get-ValidatedArgv $request.argv)
            $argv[0] = Resolve-AllowedExecutable $argv[0]
            $launchedProcessId = [ExuviaInteractiveNative]::Start($argv)
            $output = @{ processId = $launchedProcessId; filePath = $argv[0]; hwnd = $null; windowTitle = $null }
        }
        'launch' {
            # Launch once and wait in the same interactive console. Keep a
            # handle until identification finishes, then leave the app open.
            $argv = @(Get-ValidatedArgv $request.argv)
            if ($argv.Count -ne 1) { throw 'launch requires one installed executable' }
            $argv[0] = Resolve-AllowedExecutable $argv[0]
            $deadline = [DateTime]::UtcNow.AddMilliseconds([Math]::Max(1000, $timeoutMs - 5000))
            $process = [ExuviaInteractiveNative]::StartProcess($argv)
            try {
                $probes = [Collections.ArrayList]::new()
                $output = @{ processId = $process.Id; probes = $probes
                    error = @{ code = 'window_unavailable'; message = 'launch window not confirmed' } }
                $window = Get-ObservationWindow ([string] $process.Id) '' $deadline -WaitForWindow -Probes $probes
                if ($process.HasExited -or $window.processId -ne $process.Id) { throw 'wrong launch process' }
                $output = @{ processId = $process.Id; filePath = $argv[0]; window = $window; probes = $probes }
            } finally {
                $process.Dispose()
            }
        }
        'readiness' {
            # One task for the fixed, non-secret Notepad input proof. Only the
            # exact process started for this check may receive the marker.
            $deadline = [DateTime]::UtcNow.AddMilliseconds($timeoutMs)
            $parts = @(Get-ValidatedArgv $request.argv)
            if ($parts.Count -ne 1 -or $parts[0] -cnotmatch '^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$') {
                throw 'invalid readiness request'
            }
            $marker = 'exuvia windows per-run proof ' + $parts[0]
            $imagePath = 'C:\ProgramData\exuvia\runs\' + $parts[0] + '\readiness.png'
            $output = @{ error = @{ code = 'readiness_failed'; message = 'launch-fixture' } }
            $fixture = Resolve-AllowedExecutable 'C:\ProgramData\exuvia\runs\template\apps\notepad.exe'
            $process = [ExuviaInteractiveNative]::StartProcess(@($fixture))
            try {
                $output.error.message = 'fixture-window'
                $remaining = [int] ($deadline - [DateTime]::UtcNow).TotalMilliseconds
                if ($remaining -le 0 -or -not $process.WaitForInputIdle($remaining)) { throw 'fixture not ready' }
                $window = Get-ObservationWindow 'notepad' '' $deadline -WaitForWindow
                if ($process.HasExited -or $window.processId -ne $process.Id -or
                    [string]::IsNullOrWhiteSpace($window.title)) { throw 'wrong readiness process' }
                $hwnd = [string] $window.hwnd
                $output.error.message = 'interactive-proof'
                $tree = Invoke-ObservationStep @('inspect', '-w', $hwnd, '--interactive', '--json') $deadline
                $inspected = ($tree | ConvertFrom-Json).windows
                if ($process.HasExited -or $inspected.Count -ne 1 -or [string] $inspected[0].hwnd -cne $hwnd -or
                    $inspected[0].title -cne $window.title) { throw 'wrong inspected window' }
                $null = Invoke-ObservationStep @('click', 'Text editor', '-w', $hwnd, '--json') $deadline
                $null = Invoke-ObservationStep @('send-keys', $marker, '--verbatim', '--via', 'send-input', '-w', $hwnd, '--json') $deadline
                $wait = Invoke-ObservationStep @('wait-for', 'Text editor', '-w', $hwnd, '--value', $marker, '--timeout', '5000', '--json') $deadline
                $value = Invoke-ObservationStep @('get-value', 'Text editor', '-w', $hwnd, '--json') $deadline
                $capture = Invoke-ObservationStep @('screenshot', '-w', $hwnd, '--output', $imagePath, '--json') $deadline
                $launch = @{ processId = $process.Id; filePath = $fixture; hwnd = $null; windowTitle = $null }
            } finally {
                # Retain this exact handle so cleanup never targets a reused PID.
                try { if (-not $process.HasExited) { $process.Kill() } }
                finally { $process.Dispose() }
            }
            # Sample only the fixed run-owned image, after releasing the fixture.
            $output.error.message = 'pixel-variance'
            try {
                $shape = $capture | ConvertFrom-Json
                $variance = Get-ReadinessVariance $imagePath $shape.width $shape.height
            } catch {
                $output.error['detail'] = $_.Exception.Message
                throw
            }
            $output = @{
                launch = $launch; window = $window; inspect = $tree; wait = $wait
                value = $value; screenshot = $capture; variance = $variance
            }
        }
        'see' {
            # One task and one console session for the entire observation.
            $deadline = [DateTime]::UtcNow.AddMilliseconds($timeoutMs)
            $parts = @(Get-ValidatedArgv $request.argv)
            if ($parts.Count -lt 3 -or -not $parts[1].StartsWith('title=')) { throw 'invalid observation request' }
            $wantedTitle = $parts[1].Substring(6)
            $imagePath = $parts[2]
            $desktop = $false
            $options = @()
            for ($i = 3; $i -lt $parts.Count; $i++) {
                if ($parts[$i] -eq '--depth') {
                    $i++
                    if ($i -ge $parts.Count -or $parts[$i] -notmatch '^\d+$') { throw 'invalid inspection depth' }
                    $options += @('--depth', $parts[$i])
                } elseif ($parts[$i] -ceq '--desktop' -and -not $desktop) {
                    $desktop = $true
                } elseif ($parts[$i] -in @('--interactive', '--hide-disabled', '--hide-offscreen')) {
                    $options += $parts[$i]
                } else { throw 'unknown inspection option' }
            }
            $window = Get-ObservationWindow $parts[0] $wantedTitle $deadline
            $hwnd = [string] $window.hwnd
            # Preserve the raw tree across both PowerShell serializers. Their
            # depth limits can otherwise turn UIA children into strings.
            $tree = Invoke-ObservationStep (@('inspect', '-w', $hwnd) + $options + @('--json')) $deadline
            $capture = Invoke-ObservationStep @('screenshot', '-w', $hwnd, '--output', $imagePath, '--json') $deadline
            $output = @{ hwnd = $hwnd; title = $window.title; inspect = $tree; screenshot = $capture }
            if ($desktop) { $output.desktop = Save-ObservationDesktop $imagePath }
        }
        'winapp' {
            if (-not (Test-Path -LiteralPath $WinAppPath -PathType Leaf)) { throw 'pinned WinApp executable is unavailable' }
            $uiArgv = @(Get-ValidatedArgv $request.argv)
            $argv = @($WinAppPath, 'ui') + $uiArgv
            $captured = [ExuviaInteractiveNative]::Run($argv, $timeoutMs, 524288, [ref] $exitCode)
            if ([string]::IsNullOrWhiteSpace($captured[0])) { $output = $null }
            else { $output = $captured[0] | ConvertFrom-Json }
            if ($exitCode -ne 0) { throw 'WinApp command failed' }
        }
        'secret-type' {
            $secretBytes = Read-Frame $pipe $MaximumSecretBytes
            if ($secretBytes.Length -lt 1) { throw 'empty secret frame' }
            $strictUtf8 = [System.Text.UTF8Encoding]::new($false, $true)
            $secret = $strictUtf8.GetString($secretBytes)
            if ($secret.IndexOfAny([char[]] "`r`n") -ge 0) { throw 'secret must be one line' }
            $pattern = Resolve-SecureValuePattern ([string] $request.app) `
                ([string] $request.windowTitle) ([string] $request.automationId) ([string] $request.windowHandle)
            $pattern.SetValue($secret)
            $secret = $null
            $output = @{ action = 'secret-type'; valueOmitted = $true }
        }
        'secret-clear' {
            $pattern = Resolve-SecureValuePattern ([string] $request.app) `
                ([string] $request.windowTitle) ([string] $request.automationId) ([string] $request.windowHandle)
            $pattern.SetValue('')
            if (-not [string]::IsNullOrEmpty($pattern.Current.Value)) { throw 'password field could not be proven empty' }
            $output = @{ action = 'secret-clear'; valueOmitted = $true }
        }
        default { throw 'unsupported bridge command' }
    }

    Write-Response $pipe ([ordered] @{
        success = $true; requestId = $requestId
        session = @{
            pid = $PID; sessionId = $sessionId; user = $actualUser
            activeConsoleSessionId = $activeSessionId
        }
        exitCode = $exitCode; output = $output; error = $null
    })
} catch {
    if ($null -ne $pipe -and $pipe.IsConnected) {
        try {
            Write-Response $pipe ([ordered] @{
                success = $false; requestId = $requestId
                session = @{
                    pid = $PID; sessionId = $sessionId; user = $actualUser
                    activeConsoleSessionId = $activeSessionId
                }
                exitCode = $(if ($exitCode -eq 0) { 1 } else { $exitCode }); output = $output
                error = $(if ($null -ne $output -and $null -ne $output.error) {
                    $output.error
                } else {
                    @{ code = 'interactive_command_failed'; message = 'interactive bridge command failed' }
                })
            })
        } catch { }
    }
    exit 1
} finally {
    if ($null -ne $requestBytes) { [Array]::Clear($requestBytes, 0, $requestBytes.Length) }
    if ($null -ne $secretBytes) { [Array]::Clear($secretBytes, 0, $secretBytes.Length) }
    if ($null -ne $pipe) { $pipe.Dispose() }
}
exit 0

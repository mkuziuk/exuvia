$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$exuviaRoot = 'C:\ProgramData\exuvia'
$bridgeClient = Join-Path $exuviaRoot 'bridge-client.ps1'
$winApp = Join-Path $exuviaRoot 'winapp.exe'
$verificationApp = Join-Path $exuviaRoot 'runs\template\apps\notepad.exe'
$screenshot = 'C:\Windows\Temp\exuvia-template-notepad.png'

foreach ($path in @($bridgeClient, $winApp, $verificationApp)) {
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { throw "Required verification file is missing: $path" }
}

function Invoke-Bridge {
    param(
        [Parameter(Mandatory = $true)] [string]$Command,
        [string[]]$Arguments = @()
    )
    $raw = & $bridgeClient -Command $Command -Argv $Arguments -TimeoutMs 60000
    $bridgeSucceeded = $?
    $json = ($raw | Out-String).Trim()
    if (-not $bridgeSucceeded -or [string]::IsNullOrWhiteSpace($json)) { throw 'Interactive bridge invocation failed.' }
    $response = $json | ConvertFrom-Json
    if (-not [bool]$response.success -or [int]$response.exitCode -ne 0) {
        throw 'Interactive bridge operation failed.'
    }
    if ([int]$response.session.sessionId -ne [int]$response.session.activeConsoleSessionId) {
        throw 'Interactive bridge is not running in the active console session.'
    }
    if ([string]$response.session.user -notmatch '(?i)\\admin$') {
        throw 'Interactive bridge is not running as the dedicated admin account.'
    }
    return $response
}

function Get-WinAppOutput {
    param([Parameter(Mandatory = $true)] $Response)

    $output = $Response.output
    if ($null -eq $output) { return $null }
    $valueProperty = $output.PSObject.Properties['value']
    $countProperty = $output.PSObject.Properties['Count']
    if (($null -eq $valueProperty) -xor ($null -eq $countProperty)) {
        throw 'WinApp returned an incomplete value wrapper.'
    }
    if ($null -ne $valueProperty) {
        $values = @($valueProperty.Value)
        if ([int]$countProperty.Value -ne $values.Count) {
            throw 'WinApp returned an inconsistent value wrapper.'
        }
        return $values
    }
    return $output
}

$health = Invoke-Bridge -Command health
if ([string]$health.output.task -ne '\Exuvia\Interactive' -or
    -not [bool]$health.output.interactive -or
    -not [bool]$health.output.pipeFirstInstance -or
    -not [bool]$health.output.pipeRejectRemoteClients -or
    [int]$health.output.pipeInstances -ne 1) {
    throw 'Interactive bridge health proof is incomplete.'
}
$pipeAcl = @($health.output.pipeAclSids)
$adminSid = ([Security.Principal.NTAccount]::new($env:COMPUTERNAME, 'admin')).Translate(
    [Security.Principal.SecurityIdentifier]).Value
if ($pipeAcl.Count -ne 2 -or $pipeAcl -notcontains 'S-1-5-18' -or
    $pipeAcl -notcontains $adminSid -or $pipeAcl -contains 'S-1-5-32-544') {
    throw 'Interactive bridge named-pipe ACL is not restricted to admin and SYSTEM.'
}

$consoleUser = Get-CimInstance Win32_UserAccount -Filter "LocalAccount = TRUE AND Name = 'admin'"
if ($null -eq $consoleUser -or $consoleUser.PasswordExpires -ne $false) {
    throw 'The disposable admin logon would expire in future clones.'
}
$activeSessions = @(& quser.exe 2>$null | Select-Object -Skip 1 | Where-Object { $_ -match '(?i)\sActive\s' })
if ($activeSessions.Count -ne 1 -or $activeSessions[0] -notmatch '(?i)^\s*>?admin\s+') {
    throw 'Exactly one active interactive session for local admin is required.'
}

$launched = Invoke-Bridge -Command exec -Arguments @($verificationApp)
if ([int]$launched.output.processId -le 0) { throw 'Verification Notepad process did not launch.' }
Start-Sleep -Seconds 2

$list = @(Get-WinAppOutput (Invoke-Bridge -Command winapp -Arguments @(
    'list-windows', '-a', 'notepad', '--json')))
if ($list.Count -ne 1) { throw 'Exactly one verification Notepad window is required.' }
$hwnd = [string]$list[0].hwnd
if ($hwnd -cnotmatch '^(?:0x[0-9A-Fa-f]+|[1-9][0-9]*)$') {
    throw 'Verification Notepad returned an unsafe window identity.'
}

$marker = 'exuvia windows vision proof'
$inspect = Invoke-Bridge -Command winapp -Arguments @('inspect', '-w', $hwnd, '--interactive', '--json')
$click = Invoke-Bridge -Command winapp -Arguments @('click', 'Text editor', '-w', $hwnd, '--json')
$typed = Invoke-Bridge -Command winapp -Arguments @(
    'send-keys', $marker, '--verbatim', '--via', 'send-input', '-w', $hwnd, '--json')
$markerWait = Get-WinAppOutput (Invoke-Bridge -Command winapp -Arguments @(
    'wait-for', 'Text editor', '-w', $hwnd, '--value', $marker, '--timeout', '5000', '--json'))
$timedOutProperty = $markerWait.PSObject.Properties['timedOut']
if (-not [bool]$markerWait.found -or
    ($null -ne $timedOutProperty -and [bool]$timedOutProperty.Value)) {
    throw 'WinApp did not observe the injected readiness marker.'
}
$markerValue = Get-WinAppOutput (Invoke-Bridge -Command winapp -Arguments @(
    'get-value', 'Text editor', '-w', $hwnd, '--json'))
if ([string]$markerValue.text -cne $marker) {
    throw 'WinApp readiness marker readback did not match the injected text.'
}
$markerObserved = $true
$capture = Invoke-Bridge -Command winapp -Arguments @(
    'screenshot', '-w', $hwnd, '--output', $screenshot, '--json')

if (-not (Test-Path -LiteralPath $screenshot -PathType Leaf)) { throw 'WinApp did not create the proof screenshot.' }
if ((Get-Item -LiteralPath $screenshot).Length -lt 1024) { throw 'WinApp proof screenshot is unexpectedly small.' }
Add-Type -AssemblyName System.Drawing
$bitmap = [Drawing.Bitmap]::new($screenshot)
try {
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
    if ($colors.Count -le 1) { throw 'WinApp proof screenshot is visually blank.' }
} finally {
    $bitmap.Dispose()
}

$video = Get-CimInstance Win32_VideoController | Where-Object {
    $null -ne $_.CurrentHorizontalResolution -and $null -ne $_.CurrentVerticalResolution
} | Select-Object -First 1
if ($null -eq $video -or [int]$video.CurrentHorizontalResolution -ne 1440 -or
    [int]$video.CurrentVerticalResolution -ne 900) {
    throw 'Active Windows display is not the pinned 1440x900 resolution.'
}

$versionOutput = (& $winApp --version 2>&1 | Out-String).Trim()
if ($LASTEXITCODE -ne 0 -or $versionOutput -notmatch '0\.5\.0') { throw 'WinApp CLI version drifted.' }
$task = Get-ScheduledTask -TaskPath '\Exuvia\' -TaskName 'Interactive'
if ([string]$task.Principal.LogonType -notin @('Interactive', 'InteractiveToken') -or
    [string]$task.Principal.RunLevel -ne 'Highest') {
    throw 'Shared bridge task lost its InteractiveToken/Highest principal.'
}

$windows = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
$toolsVersion = ''
$toolsKey = Get-ItemProperty 'HKLM:\SOFTWARE\VMware, Inc.\VMware Tools' -ErrorAction SilentlyContinue
if ($null -ne $toolsKey) {
    $displayVersionProperty = $toolsKey.PSObject.Properties['DisplayVersion']
    if ($null -ne $displayVersionProperty) { $toolsVersion = [string] $displayVersionProperty.Value }
}
if ([string]::IsNullOrWhiteSpace($toolsVersion)) {
    $toolsBinary = Get-Item "$env:ProgramFiles\VMware\VMware Tools\vmtoolsd.exe" -ErrorAction SilentlyContinue
    if ($null -ne $toolsBinary) { $toolsVersion = [string]$toolsBinary.VersionInfo.FileVersion }
}
if ([string]::IsNullOrWhiteSpace($toolsVersion)) { throw 'VMware Tools version is unavailable.' }

$theme = Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize'
$license = Get-CimInstance SoftwareLicensingProduct | Where-Object {
    $_.ApplicationID -eq '55c92734-d682-4d71-983e-d6ec3f16059f' -and -not [string]::IsNullOrWhiteSpace($_.PartialProductKey)
} | Select-Object -First 1
if ($null -eq $license -or [int]$license.LicenseStatus -eq 0) { throw 'Windows license/evaluation is not currently valid.' }
$sshdConfig = Get-Content -LiteralPath "$env:ProgramData\ssh\sshd_config" -Raw
if ($sshdConfig -notmatch '(?im)^PasswordAuthentication\s+no\s*$') { throw 'Password SSH authentication is not disabled.' }
if ($sshdConfig -notmatch '(?im)^PubkeyAuthentication\s+yes\s*$') { throw 'SSH public-key authentication is not enabled.' }

[ordered]@{
    success = $true
    architecture = $env:PROCESSOR_ARCHITECTURE
    windows = [ordered]@{
        productName = [string]$windows.ProductName
        displayVersion = [string]$windows.DisplayVersion
        currentBuild = [string]$windows.CurrentBuild
        ubr = [int]$windows.UBR
    }
    vmwareToolsVersion = $toolsVersion
    license = [ordered]@{
        status = [int]$license.LicenseStatus
        graceMinutesRemaining = [int64]$license.GracePeriodRemaining
    }
    winappVersion = '0.5.0'
    session = [ordered]@{
        passwordExpires = [bool]$consoleUser.PasswordExpires
        pid = [int]$health.session.pid
        sessionId = [int]$health.session.sessionId
        activeConsoleSessionId = [int]$health.session.activeConsoleSessionId
        user = [string]$health.session.user
        unlocked = $markerObserved
    }
    display = [ordered]@{
        width = [int]$video.CurrentHorizontalResolution
        height = [int]$video.CurrentVerticalResolution
    }
    lightTheme = ([int]$theme.AppsUseLightTheme -eq 1 -and [int]$theme.SystemUsesLightTheme -eq 1)
    bridge = [ordered]@{
        task = '\Exuvia\Interactive'
        logonType = 'InteractiveToken'
        pipe = 'exuvia-interactive-v1'
        localOnly = $true
        oneShot = $true
        pipeFirstInstance = $true
        pipeRejectRemoteClients = $true
        pipeInstances = 1
        pipeAclSids = $pipeAcl
    }
    uiProof = [ordered]@{
        listWindows = $true
        inspect = $true
        click = $true
        sendKeys = $true
        markerObserved = $markerObserved
        screenshot = $screenshot
        nonblank = $true
    }
} | ConvertTo-Json -Compress -Depth 8

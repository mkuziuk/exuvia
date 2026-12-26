[CmdletBinding()]
param(
    [string] $AdminUser = 'admin',
    [string] $ExpectedWinAppVersion = '0.5.0',
    [string] $ExuviaDirectory = 'C:\ProgramData\exuvia',
    [string] $TaskPath = '\Exuvia\',
    [string] $TaskName = 'Interactive'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Exit-Blocked([string] $Message) {
    [Console]::Error.WriteLine("BLOCKED: $Message")
    exit 65
}

if ($AdminUser -cne 'admin') {
    Exit-Blocked 'Windows v1 requires the dedicated local admin account named admin'
}
if ($ExpectedWinAppVersion -cnotmatch '^[0-9]+\.[0-9]+\.[0-9]+(?:[-+][A-Za-z0-9.-]+)?$') {
    Exit-Blocked 'expected WinApp version is invalid'
}
if ($TaskPath -cnotmatch '^\\(?:[A-Za-z0-9._-]+\\)+$' -or
    $TaskName -cnotmatch '^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$') {
    Exit-Blocked 'scheduled task path or name is unsafe'
}

$winAppPath = Join-Path $ExuviaDirectory 'winapp.exe'
$runnerPath = Join-Path $ExuviaDirectory 'interactive-runner.ps1'
$clientPath = Join-Path $ExuviaDirectory 'bridge-client.ps1'
$installerPath = Join-Path $ExuviaDirectory 'install-artifact.ps1'
foreach ($path in @($winAppPath, $runnerPath, $clientPath, $installerPath)) {
    $item = Get-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
    if ($null -eq $item -or $item.PSIsContainer -or
        (($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0)) {
        Exit-Blocked "required template helper is missing or unsafe: $path"
    }
}

try {
    $account = New-Object System.Security.Principal.NTAccount($env:COMPUTERNAME, $AdminUser)
    $adminSid = $account.Translate([System.Security.Principal.SecurityIdentifier])
} catch {
    Exit-Blocked 'dedicated local admin account could not be resolved'
}
$administratorsSid = New-Object System.Security.Principal.SecurityIdentifier('S-1-5-32-544')
try {
    $adminMember = @(Get-LocalGroupMember -SID $administratorsSid | Where-Object {
        $null -ne $_.SID -and $_.SID.Value -eq $adminSid.Value
    })
} catch {
    Exit-Blocked 'local Administrators membership could not be verified'
}
if ($adminMember.Count -ne 1) {
    Exit-Blocked 'dedicated admin account is not a member of the local Administrators group'
}

$versionOutput = @(& $winAppPath --version 2>$null)
if ($LASTEXITCODE -ne 0) { Exit-Blocked 'WinApp version check failed' }
$versionText = ($versionOutput -join "`n").Trim()
if ($versionText -notmatch ('(?m)(?:^|\s)v?' + [regex]::Escape($ExpectedWinAppVersion) + '(?:\s|$)')) {
    Exit-Blocked "WinApp version does not match the pinned $ExpectedWinAppVersion release"
}

$powerShellPath = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
$actionArguments = '-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + $runnerPath + '"'
$action = New-ScheduledTaskAction -Execute $powerShellPath -Argument $actionArguments
$principal = New-ScheduledTaskPrincipal -UserId "$env:COMPUTERNAME\$AdminUser" `
    -LogonType Interactive -RunLevel Highest
$settings = New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew `
    -ExecutionTimeLimit (New-TimeSpan -Minutes 2) -AllowStartIfOnBatteries `
    -DontStopIfGoingOnBatteries
$task = New-ScheduledTask -Action $action -Principal $principal -Settings $settings
Register-ScheduledTask -TaskPath $TaskPath -TaskName $TaskName -InputObject $task -Force | Out-Null

$registered = Get-ScheduledTask -TaskPath $TaskPath -TaskName $TaskName
$registeredLogonType = [string] $registered.Principal.LogonType
if ($registeredLogonType -notin @('Interactive', 'InteractiveToken') -or
    $registered.Principal.RunLevel -ne 'Highest') {
    Exit-Blocked 'interactive scheduled task principal was not registered safely'
}
$registeredAction = @($registered.Actions)
if ($registeredAction.Count -ne 1 -or
    [System.IO.Path]::GetFullPath($registeredAction[0].Execute) -cne [System.IO.Path]::GetFullPath($powerShellPath) -or
    [string] $registeredAction[0].Arguments -cne $actionArguments) {
    Exit-Blocked 'interactive scheduled task action differs from the fixed runner action'
}

Write-Output (([ordered] @{
    success = $true
    task = "$TaskPath$TaskName"
    taskLogonType = $registeredLogonType
    taskRunLevel = [string] $registered.Principal.RunLevel
    user = "$env:COMPUTERNAME\$AdminUser"
    userSid = $adminSid.Value
    winappPath = $winAppPath
    winappVersion = $ExpectedWinAppVersion
    runnerPath = $runnerPath
    actionExecutable = $powerShellPath
    actionArguments = $actionArguments
}) | ConvertTo-Json -Compress)

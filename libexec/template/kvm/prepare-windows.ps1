#Requires -RunAsAdministrator
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$PublicKeyPath,
    [Parameter(Mandatory = $true)]
    [string]$WinAppArchivePath
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$expectedWinAppVersion = '0.5.0'
$expectedWinAppSha256 = '88735ce6c2582ac5fac6200194bf62467fdd72b44b2d230f3a4ed059fa79ee7d'
$exuviaRoot = 'C:\ProgramData\exuvia'
$scriptRoot = Split-Path -Parent $MyInvocation.MyCommand.Path

if ($env:PROCESSOR_ARCHITECTURE -ne 'AMD64') { throw 'Windows x64 is required.' }
if ($env:USERNAME -ine 'admin') { throw 'Provisioning must run as local account admin.' }
$admin = Get-LocalGroupMember -Group 'Administrators' | Where-Object { $_.Name -ieq "$env:COMPUTERNAME\admin" }
if ($null -eq $admin) { throw 'The local admin account is not an administrator.' }
if (-not (Test-Path -LiteralPath $PublicKeyPath -PathType Leaf)) { throw 'Dedicated SSH public key is missing.' }
if (-not (Test-Path -LiteralPath $WinAppArchivePath -PathType Leaf)) { throw 'Pinned WinApp archive is missing.' }
if ((Get-FileHash -LiteralPath $WinAppArchivePath -Algorithm SHA256).Hash.ToLowerInvariant() -ne $expectedWinAppSha256) {
    throw 'Pinned WinApp archive checksum mismatch.'
}

$sshCapability = Get-WindowsCapability -Online | Where-Object Name -Like 'OpenSSH.Server*'
if ($sshCapability.State -ne 'Installed') {
    Add-WindowsCapability -Online -Name 'OpenSSH.Server~~~~0.0.1.0' | Out-Null
}
Set-Service -Name sshd -StartupType Automatic
Start-Service -Name sshd
if (-not (Get-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' -ErrorAction SilentlyContinue)) {
    New-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' -DisplayName 'OpenSSH Server (sshd)' `
        -Enabled True -Direction Inbound -Protocol TCP -Action Allow -LocalPort 22 | Out-Null
}
Set-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' -Enabled True -Profile Any

$authorizedKeys = Join-Path $env:ProgramData 'ssh\administrators_authorized_keys'
$publicKey = (Get-Content -LiteralPath $PublicKeyPath -Raw).Trim()
if ($publicKey -notmatch '^ssh-ed25519 [A-Za-z0-9+/=]+(?: .*)?$') { throw 'Unexpected SSH public-key format.' }
[IO.File]::WriteAllText($authorizedKeys, "$publicKey`r`n", [Text.UTF8Encoding]::new($false))
& icacls.exe $authorizedKeys /inheritance:r /grant '*S-1-5-18:F' /grant '*S-1-5-32-544:F' | Out-Null
if ($LASTEXITCODE -ne 0) { throw 'Failed to restrict administrators_authorized_keys ACL.' }

$sshdConfig = Join-Path $env:ProgramData 'ssh\sshd_config'
$config = @(Get-Content -LiteralPath $sshdConfig | Where-Object {
    $_ -notmatch '^\s*(PasswordAuthentication|PubkeyAuthentication|PermitEmptyPasswords)\s+'
})
$config += 'PubkeyAuthentication yes'
$config += 'PasswordAuthentication no'
$config += 'PermitEmptyPasswords no'
[IO.File]::WriteAllLines($sshdConfig, $config, [Text.UTF8Encoding]::new($false))
New-Item -Path 'HKLM:\SOFTWARE\OpenSSH' -Force | Out-Null
Set-ItemProperty -Path 'HKLM:\SOFTWARE\OpenSSH' -Name DefaultShell -Value `
    "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
Restart-Service -Name sshd

New-Item -ItemType Directory -Path $exuviaRoot -Force | Out-Null
$extractRoot = Join-Path $env:TEMP ("exuvia-winapp-" + [Guid]::NewGuid().ToString('N'))
try {
    Expand-Archive -LiteralPath $WinAppArchivePath -DestinationPath $extractRoot
    $winAppExe = Get-ChildItem -LiteralPath $extractRoot -Filter winapp.exe -File -Recurse | Select-Object -First 1
    if ($null -eq $winAppExe) { throw 'WinApp archive contains no winapp.exe.' }
    Copy-Item -Path (Join-Path $winAppExe.Directory.FullName '*') -Destination $exuviaRoot -Recurse -Force
} finally {
    if (Test-Path -LiteralPath $extractRoot) { Remove-Item -LiteralPath $extractRoot -Recurse -Force }
}

$bundleFiles = @{
    'bridge-client.ps1' = 'bridge-client.ps1'
    'interactive-runner.ps1' = 'interactive-runner.ps1'
    'guest-provision-template.ps1' = 'provision-template.ps1'
    'install-artifact.ps1' = 'install-artifact.ps1'
    'verify-template.ps1' = 'verify-template.ps1'
}
foreach ($entry in $bundleFiles.GetEnumerator()) {
    $source = Join-Path $scriptRoot $entry.Key
    if (-not (Test-Path -LiteralPath $source -PathType Leaf)) { throw "Template bundle is missing $($entry.Key)." }
    Copy-Item -LiteralPath $source -Destination (Join-Path $exuviaRoot $entry.Value) -Force
}

$verificationAppRoot = Join-Path $exuviaRoot 'runs\template\apps'
New-Item -ItemType Directory -Path $verificationAppRoot -Force | Out-Null
Copy-Item -LiteralPath "$env:SystemRoot\System32\notepad.exe" `
    -Destination (Join-Path $verificationAppRoot 'notepad.exe') -Force
$verificationMuiRoot = Join-Path $verificationAppRoot 'en-US'
New-Item -ItemType Directory -Path $verificationMuiRoot -Force | Out-Null
Copy-Item -LiteralPath "$env:SystemRoot\System32\en-US\notepad.exe.mui" `
    -Destination (Join-Path $verificationMuiRoot 'notepad.exe.mui') -Force

$sharedProvisionRaw = & (Join-Path $exuviaRoot 'provision-template.ps1') -AdminUser admin `
    -ExpectedWinAppVersion $expectedWinAppVersion -ExuviaDirectory $exuviaRoot `
    -TaskPath '\Exuvia\' -TaskName 'Interactive'
$sharedProvisionSucceeded = $?
if (-not $sharedProvisionSucceeded) { throw 'Shared Windows guest provisioning failed.' }
$sharedProvision = (($sharedProvisionRaw | Out-String).Trim() | ConvertFrom-Json)
if (-not [bool]$sharedProvision.success -or [string]$sharedProvision.task -ne '\Exuvia\Interactive') {
    throw 'Shared Windows guest provisioning proof is incomplete.'
}

$winlogon = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon'
Set-ItemProperty -Path $winlogon -Name AutoAdminLogon -Value '1'
Set-ItemProperty -Path $winlogon -Name DefaultUserName -Value 'admin'
Set-ItemProperty -Path $winlogon -Name DefaultDomainName -Value $env:COMPUTERNAME
Set-ItemProperty -Path $winlogon -Name DefaultPassword -Value ''

& powercfg.exe /change standby-timeout-ac 0 | Out-Null
& powercfg.exe /change monitor-timeout-ac 0 | Out-Null
& powercfg.exe /hibernate off | Out-Null
New-Item -Path 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\Personalization' -Force | Out-Null
New-ItemProperty -Path 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\Personalization' `
    -Name NoLockScreen -PropertyType DWord -Value 1 -Force | Out-Null
New-Item -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize' -Force | Out-Null
New-ItemProperty -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize' `
    -Name AppsUseLightTheme -PropertyType DWord -Value 1 -Force | Out-Null
New-ItemProperty -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize' `
    -Name SystemUsesLightTheme -PropertyType DWord -Value 1 -Force | Out-Null

[ordered]@{
    success = $true
    schema = 1
    architecture = $env:PROCESSOR_ARCHITECTURE
    account = "$env:COMPUTERNAME\admin"
    winappVersion = $expectedWinAppVersion
    sshKeyOnly = $true
    scheduledTask = '\Exuvia\Interactive'
    scheduledTaskLogonType = 'InteractiveToken'
    namedPipe = 'exuvia-interactive-v1'
    displayRequired = '1440x900'
    next = 'Verify the KVM template before activation.'
} | ConvertTo-Json -Depth 5

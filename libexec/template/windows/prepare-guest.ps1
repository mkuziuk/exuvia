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
$expectedWinAppSha256 = '90234eac6400bfac1895d48ba7d9bad7dd38a942a6070bef1cc8a5dee6f5bb8b'
$exuviaRoot = 'C:\ProgramData\exuvia'
$scriptRoot = Split-Path -Parent $MyInvocation.MyCommand.Path

if ($env:PROCESSOR_ARCHITECTURE -ne 'ARM64') { throw 'Windows ARM64 is required.' }
if ($env:USERNAME -ine 'admin') { throw 'Provisioning must run as local account admin.' }
$admin = Get-LocalGroupMember -Group 'Administrators' | Where-Object { $_.Name -ieq "$env:COMPUTERNAME\admin" }
if ($null -eq $admin) { throw 'The local admin account is not an administrator.' }
# Clones inherit the password age at snapshot creation. Keep unattended logon
# usable when the image is months old. SSH continues to require the host key.
Set-LocalUser -Name 'admin' -PasswordNeverExpires $true -ErrorAction Stop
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
# The ARM64 VMware Tools MSI installs the drivers and files but never registers
# the vmtoolsd service — only VM3DService appears. Without vmtoolsd the Tools
# resolution plugin is not running, and every way of setting the display fails
# silently: the answer file's <Display> element, the VMX svga hints, and the
# host's `vmcli MKS SetGuestResolution`, which reports "Resolution updates are
# not supported by this guest". Registering the service is what makes the pinned
# 1440x900 reachable at all, so it is done here and required, not assumed.
$toolsRoot = Join-Path $env:ProgramFiles 'VMware\VMware Tools'
$vmtoolsd = Join-Path $toolsRoot 'vmtoolsd.exe'
if (-not (Test-Path -LiteralPath $vmtoolsd)) { throw 'VMware Tools is installed without vmtoolsd.exe.' }
& $vmtoolsd -i vmtools | Out-Null
Start-Sleep -Seconds 3
$toolsService = Get-Service -Name VMTools -ErrorAction SilentlyContinue
if ($null -eq $toolsService) { throw 'The VMware Tools service could not be registered.' }
Set-Service -Name VMTools -StartupType Automatic
if ($toolsService.Status -ne 'Running') { Start-Service -Name VMTools }

# With the service running the resolution plugin answers, so the mode can finally
# be set — and Windows persists it, so setting it once here carries through the
# snapshot into every clone. This runs in the console session, which is where the
# plugin lives; the same call over SSH lands in another session and fails.
# Attempted, not required, and deliberately so. Measured on this guest: the mode
# only actually changes when the *host* asks, through `vmcli MKS
# SetGuestResolution`, which drives the same Tools plugin from the other side.
# In-guest VMwareResolutionSet returns non-zero and changes nothing, from an SSH
# session and from a console-session scheduled task alike, even with vmtoolsd
# running. The registry DefaultSettings.* route is overridden by the SVGA driver
# at boot. So the host sets it while the guest is up, and Windows persists the
# mode into the snapshot; this stays as a cheap second chance. Template
# verification checks the live resolution, so nothing here is taken on trust.
$resolutionSet = Join-Path $toolsRoot 'VMwareResolutionSet.exe'
if (Test-Path -LiteralPath $resolutionSet) {
    & $resolutionSet 1440 900 2>&1 | Out-Null
    # This is the last native command the script runs, and it is measured to exit
    # non-zero here. $LASTEXITCODE is session-global and outlives the script, so
    # leaving it set makes a provisioning run that fully succeeded look like a
    # failed one to anything that reads it afterwards. Best effort has to mean
    # best effort, including leaving no misleading trace behind.
    $global:LASTEXITCODE = 0
}

New-Item -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize' -Force | Out-Null
New-ItemProperty -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize' `
    -Name AppsUseLightTheme -PropertyType DWord -Value 1 -Force | Out-Null
New-ItemProperty -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize' `
    -Name SystemUsesLightTheme -PropertyType DWord -Value 1 -Force | Out-Null

# Gated on VMware Tools being installed, not on a service named VMTools. The
# ARM64 media registers VM3DService and installs a working vmxnet3 driver — the
# guest is reachable over the network this provisioning runs on — without ever
# creating a VMTools service. Requiring that name rejected a guest whose Tools
# were demonstrably present. Whatever VMware services do exist are set to start
# automatically; none existing is not an error.
$toolsInstalled = (Test-Path -LiteralPath "$env:ProgramFiles\VMware\VMware Tools\vmtoolsd.exe") -or
    ($null -ne (Get-ItemProperty 'HKLM:\SOFTWARE\VMware, Inc.\VMware Tools' -ErrorAction SilentlyContinue))
if (-not $toolsInstalled) { throw 'VMware Tools must be installed before provisioning.' }
foreach ($service in (Get-Service -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -eq 'VMTools' -or $_.DisplayName -like '*VMware*' })) {
    Set-Service -Name $service.Name -StartupType Automatic -ErrorAction SilentlyContinue
}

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
    next = 'Restart, confirm unlocked autologon at 1440x900, shut down, then create snapshot exuvia-clean-v1.'
} | ConvertTo-Json -Depth 5

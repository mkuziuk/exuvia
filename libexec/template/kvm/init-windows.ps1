# Runs once in the unlocked admin console during unattended installation.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$log = 'C:\Windows\Temp\maclab-provision.log'
Start-Transcript -Path $log -Force
try {
    $bundle = $PSScriptRoot
    & "$bundle\prepare-guest.ps1" -PublicKeyPath "$bundle\controller.pub" -WinAppArchivePath "$bundle\winappcli-x64.zip"
    if (-not $?) { throw 'Windows provisioning failed.' }
    $runnerKey = (Get-Content -LiteralPath "$bundle\runner.pub" -Raw).Trim()
    if ($runnerKey -notmatch '^ssh-ed25519 [A-Za-z0-9+/=]+(?: .*)?$') { throw 'Invalid runner public key.' }
    Add-Content -LiteralPath "$env:ProgramData\ssh\administrators_authorized_keys" -Value $runnerKey -Encoding ascii
    # The template must have no disk-encryption dependency on the template TPM.
    $bitlockerKey = 'HKLM:\SYSTEM\CurrentControlSet\Control\BitLocker'
    if (-not (Test-Path -LiteralPath $bitlockerKey)) {
        New-Item -Path $bitlockerKey | Out-Null
    }
    New-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\BitLocker' -Name PreventDeviceEncryption -Value 1 -PropertyType DWord -Force | Out-Null
    $volume = Get-BitLockerVolume -MountPoint C:
    if ($volume.VolumeStatus -ne 'FullyDecrypted') {
        Disable-BitLocker -MountPoint C: | Out-Null
        $deadline = (Get-Date).AddMinutes(20)
        do {
            Start-Sleep -Seconds 5
            $volume = Get-BitLockerVolume -MountPoint C:
        } while ($volume.VolumeStatus -ne 'FullyDecrypted' -and (Get-Date) -lt $deadline)
        if ($volume.VolumeStatus -ne 'FullyDecrypted') { throw 'Template volume is still encrypted.' }
    }
    Add-Type @'
using System;
using System.Runtime.InteropServices;
public static class MaclabDisplay {
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] static extern bool EnumDisplaySettings(string name, int mode, IntPtr devmode);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] static extern int ChangeDisplaySettings(IntPtr devmode, int flags);
  public static void Set() {
    IntPtr p=Marshal.AllocHGlobal(220);
    try {
      for(int i=0;i<220;i++) Marshal.WriteByte(p,i,0);
      Marshal.WriteInt16(p,68,220);
      if(!EnumDisplaySettings(null,-1,p)) throw new Exception("Cannot query display mode");
      Marshal.WriteInt32(p,72,Marshal.ReadInt32(p,72)|0x180000);
      Marshal.WriteInt32(p,172,1440); Marshal.WriteInt32(p,176,900);
      if(ChangeDisplaySettings(p,1)!=0) throw new Exception("1440x900 display mode is unavailable");
    } finally { Marshal.FreeHGlobal(p); }
  }
}
'@
    [MaclabDisplay]::Set()
    foreach ($file in (Get-ChildItem C:\ProgramData\maclab -Filter '*.ps1')) { $file.IsReadOnly = $false }
    # Microsoft's evaluation media needs ordinary online activation after install.
    # Never install a product key or extend/rearm the evaluation period.
    $licenses = @(Get-CimInstance SoftwareLicensingProduct -Filter "ApplicationID='55c92734-d682-4d71-983e-d6ec3f16059f' AND LicenseIsAddon=FALSE" |
        Where-Object { $_.PartialProductKey })
    if ($licenses.Count -ne 1) { throw 'Expected exactly one Windows evaluation license.' }
    $license = $licenses[0]
    if ($license.LicenseStatus -ne 1) {
        Invoke-CimMethod -InputObject $license -MethodName Activate | Out-Null
        $license = Get-CimInstance SoftwareLicensingProduct -Filter "ID='$($license.ID)'"
    }
    if ($license.LicenseStatus -ne 1 -or $license.GracePeriodRemaining -le 0) {
        throw 'Windows evaluation activation did not establish a valid evaluation period.'
    }
    [IO.File]::WriteAllText('C:\ProgramData\maclab\provisioned.json', '{"success":true,"architecture":"x86_64","encrypted":false}')
    Stop-Transcript
} catch {
    $failure = $_ | Out-String
    Stop-Transcript
    $failure | Add-Content -LiteralPath $log
    exit 2
}

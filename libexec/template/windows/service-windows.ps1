# Runs locally in the elevated stage-2 task. Windows Update Agent handles
# applicability, download integrity and package signatures, including the
# prerequisites for cumulative updates. Each reboot resumes from a fresh scan.
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string] $Checkpoint,
    [Parameter(Mandatory = $true)][string] $BuildId,
    [Parameter(Mandatory = $true)][version] $IsoBuild
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$versionKey = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
$state = Get-Content -LiteralPath $Checkpoint -Raw | ConvertFrom-Json
if ($state.build_id -cne $BuildId) { throw 'Windows servicing checkpoint belongs to a different build.' }

function Save-Checkpoint {
    $state | ConvertTo-Json | Set-Content -LiteralPath "$Checkpoint.partial" -Encoding utf8
    Move-Item -LiteralPath "$Checkpoint.partial" -Destination $Checkpoint -Force
}

function Request-Restart {
    if ($state.restarts -ge 6) { throw 'Windows Update exceeded six restarts.' }
    $state.restarts++
    Save-Checkpoint
    Write-Status -State 'update-restarting' -Detail "Restart $($state.restarts)"
    return @{ rebootRequired = $true }
}

function Assert-UpdateResult {
    param($Result, $Updates, [string] $Action)
    # orcSucceededWithErrors (3) is not a successful servicing pass.
    for ($i = 0; $i -lt $Updates.Count; $i++) {
        $item = $Result.GetUpdateResult($i)
        if ($item.ResultCode -ne 2) {
            throw "$Action failed for $($Updates.Item($i).Title) (HRESULT $($item.HResult))."
        }
    }
    if ($Result.ResultCode -ne 2) { throw "$Action failed (HRESULT $($Result.HResult))." }
}

$failures = 0
while ($state.scans -lt 16) {
    $state.scans++
    Save-Checkpoint
    $windows = Get-ItemProperty $versionKey
    if ($windows.CurrentBuild -ne [string] $IsoBuild.Major -or $windows.EditionID -cne $state.edition) {
        throw 'Windows Update changed the pinned release or edition.'
    }
    try {
        Write-Status -State 'update-scanning' -Detail "Scan $($state.scans)"
        $session = New-Object -ComObject Microsoft.Update.Session
        $installer = $session.CreateUpdateInstaller()
        if ($installer.RebootRequiredBeforeInstallation -or
            (New-Object -ComObject Microsoft.Update.SystemInfo).RebootRequired) {
            return Request-Restart
        }
        $searcher = $session.CreateUpdateSearcher()
        $searcher.ServerSelection = 2 # ssWindowsUpdate
        $searcher.Online = $true
        $scan = $searcher.Search("Type='Software' and IsInstalled=0 and IsHidden=0 and IsAssigned=1 and BrowseOnly=0")
        if ($scan.ResultCode -ne 2 -or $scan.Warnings.Count -ne 0) {
            throw "Windows Update scan was incomplete (result $($scan.ResultCode))."
        }
        if ($scan.Updates.Count -eq 0) {
            if ((New-Object -ComObject Microsoft.Update.SystemInfo).RebootRequired -or
                $installer.RebootRequiredBeforeInstallation) {
                return Request-Restart
            }
            if ([int] $windows.UBR -le $IsoBuild.Minor) {
                throw 'No cumulative Windows update beyond the installation media was proven.'
            }
            return [ordered] @{
                source = 'Windows Update'
                edition = $state.edition
                currentBuild = [string] $windows.CurrentBuild
                ubr = [int] $windows.UBR
                installed = $state.installed
                restarts = $state.restarts
                scans = $state.scans
                pending = $scan.Updates.Count
                rebootRequired = $false
                checkedAt = [DateTime]::UtcNow.ToString('o')
            }
        }
        $batch = New-Object -ComObject Microsoft.Update.UpdateColl
        for ($i = 0; $i -lt $scan.Updates.Count; $i++) {
            $update = $scan.Updates.Item($i)
            # An OS feature upgrade is not an LTSC quality update, even if a
            # service accidentally lists it as assigned software.
            if ($update.Categories | Where-Object CategoryID -eq '3689bdc8-b205-4af4-8d4a-a63924c5e9d5') {
                throw [InvalidOperationException]::new('Windows Update offered an unexpected OS upgrade.')
            }
            if (-not $update.EulaAccepted -or $update.InstallationBehavior.CanRequestUserInput) {
                throw [InvalidOperationException]::new("Windows Update needs approval for $($update.Title).")
            }
            # iiRequiresExclusiveHandling must run alone.
            $exclusive = $update.InstallationBehavior.Impact -eq 2
            if ($exclusive -and $batch.Count -gt 0) { break }
            [void] $batch.Add($update)
            if ($exclusive) { break }
        }
        Write-Status -State 'update-downloading' -Detail "$($batch.Count) update(s)"
        $downloader = $session.CreateUpdateDownloader()
        $downloader.Updates = $batch
        Assert-UpdateResult $downloader.Download() $batch 'Download'
        for ($i = 0; $i -lt $batch.Count; $i++) {
            if (-not $batch.Item($i).IsDownloaded) { throw 'Windows Update download was incomplete.' }
        }
        Write-Status -State 'update-installing' -Detail "$($batch.Count) update(s)"
        $installer.Updates = $batch
        $installer.AllowSourcePrompts = $false
        $installer.ForceQuiet = $true
        $result = $installer.Install()
        Assert-UpdateResult $result $batch 'Installation'
        $state.installed += $batch.Count
        $failures = 0
        if ($result.RebootRequired) { return Request-Restart }
    } catch [InvalidOperationException] {
        throw
    } catch {
        # A fresh scan reflects partially installed batches and changed offers.
        # Never replay an old installer or turn a network error into "no updates".
        if (++$failures -ge 4) { throw }
        Write-Status -State 'update-retrying' -Detail ([string] $_)
        Start-Sleep -Seconds (30 * $failures)
    }
}
throw 'Windows Update did not converge after 16 scans.'

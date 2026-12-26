[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [string] $RunId = '',

    [Parameter(Position = 1)]
    [string] $Artifact = '',

    [Parameter(Position = 2)]
    [string] $AppName = '',

    [string] $ExpectedSha256 = '',

    # Only spent on the failure path, where the fast Program Files scan already
    # found nothing. Bounded so a blocked install still cannot hang a run.
    [ValidateRange(5, 300)]
    [int] $DiskSearchSeconds = 60
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Exit-Usage {
    [Console]::Error.WriteLine('usage: install-artifact.ps1 -RunId ID -Artifact PATH -ExpectedSha256 HASH [-AppName SAFE_EXE_NAME]')
    exit 64
}

function Exit-Blocked([string] $Message) {
    [Console]::Error.WriteLine("BLOCKED: $Message")
    exit 65
}

function Get-PeArchitecture([string] $Path) {
    $stream = $null
    $reader = $null
    try {
        $stream = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open,
            [System.IO.FileAccess]::Read, [System.IO.FileShare]::Read)
        $reader = [System.IO.BinaryReader]::new($stream)
        if ($stream.Length -lt 64 -or $reader.ReadUInt16() -ne 0x5a4d) {
            Exit-Blocked 'portable EXE does not have a valid DOS header'
        }

        $stream.Position = 0x3c
        $peOffset = $reader.ReadInt32()
        if ($peOffset -lt 0 -or ([int64] $peOffset + 6) -gt $stream.Length) {
            Exit-Blocked 'portable EXE has an invalid PE header offset'
        }

        $stream.Position = $peOffset
        if ($reader.ReadUInt32() -ne 0x00004550) {
            Exit-Blocked 'portable EXE does not have a valid PE signature'
        }

        switch ($reader.ReadUInt16()) {
            0xaa64 { return 'arm64' }
            0x8664 { return 'x64' }
            default { Exit-Blocked 'portable EXE must be ARM64 or x64' }
        }
    }
    catch [System.UnauthorizedAccessException] {
        Exit-Blocked 'portable EXE could not be read'
    }
    catch [System.IO.IOException] {
        Exit-Blocked 'portable EXE could not be read'
    }
    finally {
        if ($null -ne $reader) { $reader.Dispose() }
        elseif ($null -ne $stream) { $stream.Dispose() }
    }
}

function Get-MsiMetadata([string] $Path) {
    $installer = $null
    $database = $null
    $summary = $null
    $propertyView = $null
    $propertyRecord = $null
    $fileView = $null
    $fileRecord = $null
    try {
        $installer = New-Object -ComObject WindowsInstaller.Installer
        $database = $installer.GetType().InvokeMember(
            'OpenDatabase', 'InvokeMethod', $null, $installer, @($Path, 0))
        $summary = $database.GetType().InvokeMember(
            'SummaryInformation', 'GetProperty', $null, $database, @(0))
        $template = [string] $summary.GetType().InvokeMember(
            'Property', 'GetProperty', $null, $summary, @(7))
        $platform = ($template -split ';', 2)[0]
        $architecture = switch -Regex ($platform) {
            '^(?i:Arm64)$' { 'arm64' }
            '^(?i:x64)$' { 'x64' }
            default { Exit-Blocked "MSI package must target ARM64 or x64 (found '$platform')" }
        }

        $properties = @{}
        $propertyView = $database.GetType().InvokeMember(
            'OpenView', 'InvokeMethod', $null, $database,
            @('SELECT `Property`, `Value` FROM `Property`'))
        [void] $propertyView.GetType().InvokeMember(
            'Execute', 'InvokeMethod', $null, $propertyView, $null)
        while ($null -ne ($propertyRecord = $propertyView.GetType().InvokeMember(
            'Fetch', 'InvokeMethod', $null, $propertyView, $null))) {
            $propertyName = [string] $propertyRecord.GetType().InvokeMember(
                'StringData', 'GetProperty', $null, $propertyRecord, @(1))
            $propertyValue = [string] $propertyRecord.GetType().InvokeMember(
                'StringData', 'GetProperty', $null, $propertyRecord, @(2))
            $properties[$propertyName] = $propertyValue
            [void] [System.Runtime.InteropServices.Marshal]::FinalReleaseComObject($propertyRecord)
            $propertyRecord = $null
        }

        $executableNames = @()
        $fileView = $database.GetType().InvokeMember(
            'OpenView', 'InvokeMethod', $null, $database, @('SELECT `FileName` FROM `File`'))
        [void] $fileView.GetType().InvokeMember(
            'Execute', 'InvokeMethod', $null, $fileView, $null)
        while ($null -ne ($fileRecord = $fileView.GetType().InvokeMember(
            'Fetch', 'InvokeMethod', $null, $fileView, $null))) {
            $fileName = [string] $fileRecord.GetType().InvokeMember(
                'StringData', 'GetProperty', $null, $fileRecord, @(1))
            $longName = ($fileName -split '\|')[-1]
            if ($longName.EndsWith('.exe', [System.StringComparison]::OrdinalIgnoreCase)) {
                $executableNames += [System.IO.Path]::GetFileName($longName)
            }
            [void] [System.Runtime.InteropServices.Marshal]::FinalReleaseComObject($fileRecord)
            $fileRecord = $null
        }
        $productCode = [string] $properties['ProductCode']
        $productName = [string] $properties['ProductName']
        if ([string]::IsNullOrWhiteSpace($productCode) -or [string]::IsNullOrWhiteSpace($productName)) {
            Exit-Blocked 'MSI package has no ProductCode or ProductName'
        }
        return [pscustomobject] @{
            Architecture = $architecture
            ProductCode = $productCode
            ProductName = $productName
            ExecutableNames = @($executableNames | Sort-Object -Unique)
        }
    }
    catch {
        Exit-Blocked 'artifact is not a readable Windows Installer package'
    }
    finally {
        foreach ($value in @(
            $propertyRecord, $fileRecord, $propertyView, $fileView,
            $summary, $database, $installer
        )) {
            if ($null -ne $value -and [System.Runtime.InteropServices.Marshal]::IsComObject($value)) {
                [void] [System.Runtime.InteropServices.Marshal]::FinalReleaseComObject($value)
            }
        }
    }
}

function Get-ProgramFilesRoots {
    # ProgramW6432 and the literal paths matter on ARM64: a redirected (32-bit or
    # emulated) host process has $env:ProgramFiles pointing at the 32-bit directory,
    # so searching only the environment's own roots can miss a package that installed
    # into the native "C:\Program Files" entirely.
    return @(
        $env:ProgramFiles,
        ${env:ProgramFiles(x86)},
        $env:ProgramW6432,
        (Join-Path $env:SystemDrive 'Program Files'),
        (Join-Path $env:SystemDrive 'Program Files (x86)'),
        (Join-Path $env:SystemDrive 'Program Files (Arm)')
    ) |
        Where-Object { -not [string]::IsNullOrWhiteSpace($_) -and (Test-Path -LiteralPath $_ -PathType Container) } |
        ForEach-Object { (Get-Item -LiteralPath $_).FullName } |
        Select-Object -Unique
}

function Find-ExecutablePaths([string[]] $Roots, [string[]] $ExecutableNames) {
    $matches = @()
    foreach ($root in $Roots) {
        foreach ($executableName in $ExecutableNames) {
            $matches += @(
                Get-ChildItem -LiteralPath $root -Filter $executableName -File -Recurse -ErrorAction SilentlyContinue
            )
        }
    }
    return @($matches | ForEach-Object { $_.FullName } | Sort-Object -Unique)
}

function Get-MsiInstallRoots([pscustomobject] $Metadata) {
    $locations = @()
    $installer = $null
    try {
        $installer = New-Object -ComObject WindowsInstaller.Installer
        $location = [string] $installer.GetType().InvokeMember(
            'ProductInfo', 'GetProperty', $null, $installer,
            @($Metadata.ProductCode, 'InstallLocation'))
        if (-not [string]::IsNullOrWhiteSpace($location)) {
            $locations += $location
        }
    } catch {
        # Some valid packages do not publish InstallLocation through Windows
        # Installer. Their uninstall registration is checked below.
    } finally {
        if ($null -ne $installer -and [System.Runtime.InteropServices.Marshal]::IsComObject($installer)) {
            [void] [System.Runtime.InteropServices.Marshal]::FinalReleaseComObject($installer)
        }
    }

    $uninstallRoots = @(
        'Registry::HKEY_LOCAL_MACHINE\Software\Microsoft\Windows\CurrentVersion\Uninstall',
        'Registry::HKEY_LOCAL_MACHINE\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall',
        'Registry::HKEY_CURRENT_USER\Software\Microsoft\Windows\CurrentVersion\Uninstall'
    )
    foreach ($uninstallRoot in $uninstallRoots) {
        foreach ($entry in @(Get-ChildItem -LiteralPath $uninstallRoot -ErrorAction SilentlyContinue)) {
            $properties = Get-ItemProperty -LiteralPath $entry.PSPath -ErrorAction SilentlyContinue
            if ($null -eq $properties) { continue }
            $displayNameProperty = $properties.PSObject.Properties['DisplayName']
            $installLocationProperty = $properties.PSObject.Properties['InstallLocation']
            if (
                $entry.PSChildName -ieq $Metadata.ProductCode -or
                ($null -ne $displayNameProperty -and
                    [string] $displayNameProperty.Value -ieq $Metadata.ProductName)
            ) {
                if ($null -ne $installLocationProperty) {
                    $locations += [string] $installLocationProperty.Value
                }
            }
        }
    }

    $normalized = @()
    foreach ($location in $locations) {
        if ([string]::IsNullOrWhiteSpace($location)) { continue }
        $expanded = [Environment]::ExpandEnvironmentVariables($location.Trim().Trim('"'))
        if (Test-Path -LiteralPath $expanded -PathType Container) {
            $normalized += (Get-Item -LiteralPath $expanded).FullName
        }
    }
    return @($normalized | Sort-Object -Unique)
}

function Format-DiagnosticValue([string] $Value) {
    if ([string]::IsNullOrWhiteSpace($Value)) { return '<empty>' }
    return $Value.Trim()
}

function Format-RegistryProperty($Properties, [string] $Name) {
    if ($null -eq $Properties) { return '<unset>' }
    $property = $Properties.PSObject.Properties[$Name]
    if ($null -eq $property) { return '<unset>' }
    return (Format-DiagnosticValue ([string] $property.Value))
}

function Get-MsiProductProperties([string] $ProductCode) {
    $names = @('InstallLocation', 'InstallSource', 'VersionString', 'AssignmentType')
    $values = [ordered] @{}
    foreach ($name in $names) { $values[$name] = '' }
    $installer = $null
    try {
        $installer = New-Object -ComObject WindowsInstaller.Installer
        foreach ($name in $names) {
            try {
                $values[$name] = [string] $installer.GetType().InvokeMember(
                    'ProductInfo', 'GetProperty', $null, $installer, @($ProductCode, $name))
            } catch {
                $values[$name] = ''
            }
        }
    } catch {
        # An unregistered product code leaves every property unreadable. The
        # uninstall-registry scan below reports its own findings regardless.
    } finally {
        if ($null -ne $installer -and [System.Runtime.InteropServices.Marshal]::IsComObject($installer)) {
            [void] [System.Runtime.InteropServices.Marshal]::FinalReleaseComObject($installer)
        }
    }
    return $values
}

function Get-MsiRegistrationReport([pscustomobject] $Metadata) {
    # "installer locations: <none>" cannot distinguish a product that never
    # registered from one that registered without publishing InstallLocation,
    # and it hides whether the transaction landed per-machine or per-user. Both
    # facts change what the next investigation step is, so report them raw.
    $facts = @()

    $product = Get-MsiProductProperties $Metadata.ProductCode
    $versionString = [string] $product['VersionString']
    if ([string]::IsNullOrWhiteSpace($versionString)) {
        $facts += 'Windows Installer: product code is not registered'
    } else {
        $assignment = switch ([string] $product['AssignmentType']) {
            '0' { 'per-user' }
            '1' { 'per-machine' }
            default { 'unknown scope' }
        }
        $facts += (
            'Windows Installer: registered ' + $assignment +
            ', DisplayVersion=' + (Format-DiagnosticValue $versionString) +
            ', InstallLocation=' + (Format-DiagnosticValue ([string] $product['InstallLocation'])) +
            ', InstallSource=' + (Format-DiagnosticValue ([string] $product['InstallSource']))
        )
    }

    $scopes = @(
        @{ Hive = 'HKLM'; Scope = 'per-machine'
           Root = 'Registry::HKEY_LOCAL_MACHINE\Software\Microsoft\Windows\CurrentVersion\Uninstall' },
        @{ Hive = 'HKLM\WOW6432Node'; Scope = 'per-machine 32-bit view'
           Root = 'Registry::HKEY_LOCAL_MACHINE\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall' },
        @{ Hive = 'HKCU'; Scope = 'per-user'
           Root = 'Registry::HKEY_CURRENT_USER\Software\Microsoft\Windows\CurrentVersion\Uninstall' }
    )
    $entries = @()
    foreach ($registryScope in $scopes) {
        $entryPath = [string] $registryScope.Root + '\' + $Metadata.ProductCode
        $properties = Get-ItemProperty -LiteralPath $entryPath -ErrorAction SilentlyContinue
        if ($null -eq $properties) { continue }
        $entries += (
            [string] $registryScope.Hive + ' [' + [string] $registryScope.Scope + ']' +
            ' DisplayVersion=' + (Format-RegistryProperty $properties 'DisplayVersion') +
            ' InstallLocation=' + (Format-RegistryProperty $properties 'InstallLocation') +
            ' InstallSource=' + (Format-RegistryProperty $properties 'InstallSource')
        )
    }
    if ($entries.Count -gt 0) {
        $facts += ('uninstall entry: ' + ($entries -join ' | '))
    } else {
        $facts += 'uninstall entry: none under the product code in HKLM, HKLM\WOW6432Node, or HKCU'
    }

    return ($facts -join '; ')
}

function Test-ReparsePointPath([string] $Path) {
    try {
        return ((([System.IO.File]::GetAttributes($Path)) -band
            [System.IO.FileAttributes]::ReparsePoint) -ne 0)
    } catch {
        # An unreadable directory is skipped rather than descended into.
        return $true
    }
}

function Find-ExecutablesOutsideRoots(
    [string[]] $ExecutableNames,
    [string[]] $SearchedRoots,
    [int] $BudgetSeconds
) {
    # The Program Files scan above answers "did it install where packages
    # normally install". This answers the different question the blocked run
    # could not: are the declared executables anywhere on the system volume at
    # all, or did their components genuinely never get written?
    $names = New-Object 'System.Collections.Generic.HashSet[string]' (
        [System.StringComparer]::OrdinalIgnoreCase)
    foreach ($name in $ExecutableNames) {
        if (-not [string]::IsNullOrWhiteSpace($name)) { [void] $names.Add($name) }
    }

    $excluded = New-Object 'System.Collections.Generic.List[string]'
    foreach ($root in $SearchedRoots) {
        if ([string]::IsNullOrWhiteSpace($root)) { continue }
        $normalizedRoot = ([System.IO.Path]::GetFullPath($root)).TrimEnd('\')
        # A malformed package can publish a bare drive root as its install
        # location; excluding that would silently skip the whole volume and
        # report a confident "genuinely absent" that was never searched.
        if ($normalizedRoot.Length -le 2) { continue }
        $excluded.Add($normalizedRoot)
    }
    # Subtrees that cannot hold a freshly installed application payload but do
    # hold hundreds of thousands of files. Skipping them keeps the budget from
    # being spent before the walk reaches any plausible install directory.
    foreach ($noise in @(
        'Windows\WinSxS', 'Windows\servicing', 'Windows\assembly',
        'Windows\SoftwareDistribution', 'Windows\Installer',
        '$Recycle.Bin', 'System Volume Information'
    )) {
        $excluded.Add((Join-Path $env:SystemDrive $noise).TrimEnd('\'))
    }

    $found = New-Object 'System.Collections.Generic.List[string]'
    $pending = New-Object 'System.Collections.Generic.Stack[string]'
    $pending.Push("$env:SystemDrive\")
    $stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
    $directories = 0
    $complete = $true

    while ($pending.Count -gt 0) {
        if ($stopwatch.Elapsed.TotalSeconds -ge $BudgetSeconds) {
            $complete = $false
            break
        }
        $directory = $pending.Pop()
        $directories++
        try {
            foreach ($file in [System.IO.Directory]::EnumerateFiles($directory)) {
                if ($names.Contains([System.IO.Path]::GetFileName($file))) { $found.Add($file) }
            }
        } catch {
            # An unreadable directory contributes nothing and is not fatal.
        }
        $children = @()
        try {
            $children = @([System.IO.Directory]::EnumerateDirectories($directory))
        } catch {
            $children = @()
        }
        foreach ($child in $children) {
            $normalized = $child.TrimEnd('\')
            $skip = $false
            foreach ($root in $excluded) {
                if ($normalized -ieq $root -or $normalized.StartsWith(
                    $root + '\', [System.StringComparison]::OrdinalIgnoreCase)) {
                    $skip = $true
                    break
                }
            }
            if ($skip) { continue }
            # A junction pointing back above itself would make this walk
            # unbounded in directory count regardless of the time budget.
            if (Test-ReparsePointPath $child) { continue }
            $pending.Push($child)
        }
    }

    return [pscustomobject] @{
        Paths = @($found | Sort-Object -Unique)
        Directories = $directories
        Seconds = [int] [Math]::Round($stopwatch.Elapsed.TotalSeconds)
        Complete = $complete
    }
}

function Resolve-MsiExecutable(
    [pscustomobject] $Metadata,
    [string] $RequestedAppName,
    [string] $InstallLogPath,
    [int] $DiskSearchBudgetSeconds
) {
    $installRoots = @(Get-MsiInstallRoots $Metadata)
    # A package can omit InstallLocation, so the Program Files roots stay as the
    # fallback search space, using filenames declared by the MSI rather than
    # requiring the caller to guess one from ProductName.
    $programFilesRoots = @(Get-ProgramFilesRoots)
    $installerNames = @($Metadata.ExecutableNames | Sort-Object -Unique)

    $requestedName = ''
    if (-not [string]::IsNullOrWhiteSpace($RequestedAppName)) {
        $requestedName = $RequestedAppName + '.exe'
    }

    # An MSI that declares more than one executable cannot be resolved from the
    # package alone: every declared name matches, so "exactly one candidate"
    # fails on a completely correct install. Merging --app-name into the
    # declared set did not help, because the requested name is normally one of
    # them. Treat an explicit --app-name as what it is, the caller naming the
    # exact executable to launch, and only fall back to the declared set when
    # the named one is genuinely not installed.
    $nameSets = @()
    if ($requestedName -ne '') { $nameSets += , @($requestedName) }
    if ($installerNames.Count -gt 0) { $nameSets += , @($installerNames) }

    $located = @()
    foreach ($names in $nameSets) {
        if ($installRoots.Count -gt 0) {
            $fromInstallRoots = @(Find-ExecutablePaths $installRoots $names)
            if ($fromInstallRoots.Count -eq 1) {
                return [System.IO.Path]::GetFullPath($fromInstallRoots[0])
            }
            $located = @($located + $fromInstallRoots | Sort-Object -Unique)
        }
        $fromProgramFiles = @(Find-ExecutablePaths $programFilesRoots $names)
        if ($fromProgramFiles.Count -eq 1) {
            return [System.IO.Path]::GetFullPath($fromProgramFiles[0])
        }
        $located = @($located + $fromProgramFiles | Sort-Object -Unique)
    }
    $preferredNames = @($installerNames + $requestedName |
        Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Sort-Object -Unique)

    # If the installer supplied one exact product root containing one executable,
    # accept it even when a malformed File table did not expose the long filename.
    $rootExecutables = @()
    if ($installRoots.Count -gt 0) {
        $rootExecutables = @(
            Find-ExecutablePaths $installRoots @('*.exe')
        )
        if ($rootExecutables.Count -eq 1) {
            return [System.IO.Path]::GetFullPath($rootExecutables[0])
        }
    }

    $rootsText = if ($installRoots.Count -gt 0) { $installRoots -join '; ' } else { '<none>' }
    $namesText = if ($installerNames.Count -gt 0) { $installerNames -join '; ' } else { '<none>' }
    $requestedText = if ($requestedName -ne '') { $requestedName } else { '<none>' }
    $candidates = @($located + $rootExecutables | Sort-Object -Unique)
    $candidateText = if ($candidates.Count -gt 0) { $candidates -join '; ' } else { '<none>' }
    $registrationText = Get-MsiRegistrationReport $Metadata

    $searchText = 'not run'
    if ($candidates.Count -eq 0 -and $preferredNames.Count -gt 0) {
        $search = Find-ExecutablesOutsideRoots $preferredNames `
            @($installRoots + $programFilesRoots) $DiskSearchBudgetSeconds
        if ($search.Paths.Count -gt 0) {
            $searchText = 'found outside the searched roots: ' + ($search.Paths -join '; ')
        } else {
            $bound = if ($search.Complete) { 'volume exhausted' } else { "stopped at the ${DiskSearchBudgetSeconds}s bound" }
            $searchText = (
                'no match under ' + $env:SystemDrive + ' after ' + $search.Directories +
                ' directories in ' + $search.Seconds + 's (' + $bound + ')'
            )
        }
    }

    $logText = if ([string]::IsNullOrWhiteSpace($InstallLogPath)) { '<none>' } else { $InstallLogPath }
    Exit-Blocked (
        "MSI '$($Metadata.ProductName)' ($($Metadata.ProductCode)) did not resolve to one installed executable; " +
        "installer locations: $rootsText; MSI executable names: $namesText; " +
        "requested app name: $requestedText; candidates: $candidateText; " +
        "$registrationText; disk search: $searchText; verbose installer log: $logText"
    )
}

function New-MsiInstallLogPath([string] $Id) {
    $directory = Join-Path $env:ProgramData "exuvia\runs\$Id\install"
    [void] (New-Item -ItemType Directory -Path $directory -Force)
    return [System.IO.Path]::GetFullPath((Join-Path $directory 'msiexec.log'))
}

if ([string]::IsNullOrWhiteSpace($RunId) -or [string]::IsNullOrWhiteSpace($Artifact) -or
    $null -eq $AppName) {
    Exit-Usage
}
if ($ExpectedSha256 -cnotmatch '\A[0-9a-f]{64}\z') {
    Exit-Usage
}
if ($RunId -cnotmatch '^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$') {
    Exit-Blocked 'run ID is unsafe'
}

if (-not [string]::IsNullOrWhiteSpace($AppName) -and
    $AppName.EndsWith('.exe', [System.StringComparison]::OrdinalIgnoreCase)) {
    $AppName = $AppName.Substring(0, $AppName.Length - 4)
}
if (-not [string]::IsNullOrWhiteSpace($AppName) -and
    $AppName -cnotmatch '^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$') {
    Exit-Blocked 'app name must be a safe executable basename'
}

try {
    $artifactItem = Get-Item -LiteralPath $Artifact -Force
} catch {
    Exit-Blocked 'artifact is not a readable regular file'
}
if ($artifactItem.PSIsContainer -or (($artifactItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0)) {
    Exit-Blocked 'artifact must be a regular non-reparse-point file'
}
$artifactPath = $artifactItem.FullName
$staging = Join-Path $env:ProgramData "exuvia\runs\$RunId\staging"
if (-not $artifactPath.StartsWith($staging + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)) {
    Exit-Blocked 'artifact is outside its run staging directory'
}
for ($p = $artifactItem.Directory; $null -ne $p; $p = $p.Parent) {
    if ($p.Attributes -band [IO.FileAttributes]::ReparsePoint) {
        Exit-Blocked 'artifact staging directory contains a reparse point'
    }
}
# Check the transferred bytes before inspecting the payload or invoking MSI.
$actualSha256 = (Get-FileHash -LiteralPath $artifactPath -Algorithm SHA256).Hash.ToLowerInvariant()
if ($actualSha256 -cne $ExpectedSha256) {
    [Console]::Error.WriteLine('BLOCKED: artifact guest SHA-256 differs from the Mac source')
    exit 2
}
$extension = [System.IO.Path]::GetExtension($artifactPath).ToLowerInvariant()
$installedPath = ''
$architecture = ''
$artifactType = ''

switch ($extension) {
    '.exe' {
        if ([string]::IsNullOrWhiteSpace($AppName)) {
            Exit-Blocked 'portable EXE requires an explicit safe app name'
        }
        $architecture = Get-PeArchitecture $artifactPath
        if ($env:PROCESSOR_ARCHITECTURE -eq 'AMD64' -and $architecture -ne 'x64') {
            Exit-Blocked 'ARM64 artifacts cannot run in the native x64 guest'
        }
        $appsDirectory = Join-Path $env:ProgramData "exuvia\runs\$RunId\apps"
        [void] (New-Item -ItemType Directory -Path $appsDirectory -Force)
        $installedPath = Join-Path $appsDirectory ($AppName + '.exe')
        Copy-Item -LiteralPath $artifactPath -Destination $installedPath -Force
        $installedPath = [System.IO.Path]::GetFullPath($installedPath)
        $artifactType = 'portable-exe'
    }
    '.msi' {
        $metadata = Get-MsiMetadata $artifactPath
        $architecture = $metadata.Architecture
        if ($env:PROCESSOR_ARCHITECTURE -eq 'AMD64' -and $architecture -ne 'x64') {
            Exit-Blocked 'ARM64 artifacts cannot run in the native x64 guest'
        }
        # docs/runner.md fixes the install switches at /i /qn /norestart. /l*v is
        # a documented amendment to that fixed contract rather than an inferred
        # switch: it changes no install behaviour, and it is the only datum that
        # states which components Windows Installer skipped and why.
        $installLog = New-MsiInstallLogPath $RunId
        [Console]::Out.WriteLine("MSI_LOG=$installLog")
        # msiexec.exe is a GUI-subsystem binary, so PowerShell's call operator does
        # not block on it: it returns the moment the launcher hands off to the
        # msiserver service. That left $LASTEXITCODE unset -- reading back a zero
        # primed on the preceding line, so the status check passed vacuously -- and
        # sent the resolver below to probe a machine whose install was still in
        # flight. A small payload wins that race and a large one loses it, which is
        # why a correct package could report status 0 while Program Files, the
        # product registration and the uninstall entry all appeared to be missing.
        # Start-Process -Wait is the explicit wait; -PassThru carries the real code.
        $installerProcess = Start-Process -FilePath "$env:SystemRoot\System32\msiexec.exe" `
            -ArgumentList @(
                '/i', ('"' + $artifactPath + '"'),
                '/qn', '/norestart',
                '/l*v', ('"' + $installLog + '"')
            ) -Wait -PassThru
        $installerExitCode = $installerProcess.ExitCode
        if ($installerExitCode -notin @(0, 3010)) {
            Exit-Blocked ("Windows Installer exited with status $installerExitCode; " +
                "verbose installer log: $installLog")
        }
        $installedPath = Resolve-MsiExecutable $metadata $AppName $installLog $DiskSearchSeconds
        $artifactType = 'msi'
    }
    '.msix' { Exit-Blocked 'MSIX artifacts are not supported' }
    '.appx' { Exit-Blocked 'AppX artifacts are not supported' }
    '.zip' { Exit-Blocked 'ZIP artifacts have no deterministic Windows installation contract' }
    default { Exit-Blocked "unsupported Windows artifact type: $extension" }
}

if ($installedPath.IndexOfAny([char[]] "`r`n") -ge 0) {
    Exit-Blocked 'installed executable path contains unsafe control characters'
}

[Console]::Out.WriteLine("ARTIFACT_SHA256=$actualSha256")
[Console]::Out.WriteLine("INSTALLED_APP=$installedPath")
[Console]::Out.WriteLine("ARTIFACT_TYPE=$artifactType")
[Console]::Out.WriteLine("ARTIFACT_ARCHITECTURE=$architecture")
[Console]::Out.WriteLine('X64_EMULATED_SMOKE=' + $(if ($architecture -eq 'x64' -and $env:PROCESSOR_ARCHITECTURE -eq 'ARM64') { 'true' } else { 'false' }))

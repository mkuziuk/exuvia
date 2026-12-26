[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [ValidateNotNullOrEmpty()]
    [string] $OutputDirectory
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$PinnedSdk = '8.0.419'
$FixtureDirectory = Join-Path $PSScriptRoot 'fixtures/windows'
$Project = Join-Path $FixtureDirectory 'ExuviaFixture.csproj'

function Exit-Blocked([string] $Message) {
    [Console]::Error.WriteLine("BLOCKED: $Message")
    exit 2
}

function Assert-Arm64Pe([string] $Path) {
    $stream = $null
    $reader = $null
    try {
        $stream = [System.IO.File]::Open(
            $Path,
            [System.IO.FileMode]::Open,
            [System.IO.FileAccess]::Read,
            [System.IO.FileShare]::Read
        )
        $reader = [System.IO.BinaryReader]::new($stream)
        if ($stream.Length -lt 64 -or $reader.ReadUInt16() -ne 0x5a4d) {
            Exit-Blocked 'published fixture does not have a valid DOS header'
        }

        $stream.Position = 0x3c
        $peOffset = $reader.ReadInt32()
        if ($peOffset -lt 0 -or ([int64] $peOffset + 6) -gt $stream.Length) {
            Exit-Blocked 'published fixture has an invalid PE header offset'
        }

        $stream.Position = $peOffset
        if ($reader.ReadUInt32() -ne 0x00004550) {
            Exit-Blocked 'published fixture does not have a valid PE signature'
        }
        if ($reader.ReadUInt16() -ne 0xaa64) {
            Exit-Blocked 'published fixture is not an ARM64 PE executable'
        }
    }
    catch [System.IO.IOException] {
        Exit-Blocked 'published fixture could not be read for PE validation'
    }
    finally {
        if ($null -ne $reader) {
            $reader.Dispose()
        }
        elseif ($null -ne $stream) {
            $stream.Dispose()
        }
    }
}

if (-not (Test-Path -LiteralPath $Project -PathType Leaf)) {
    Exit-Blocked "fixture source is incomplete: missing $Project"
}

$dotnetCommand = Get-Command dotnet -CommandType Application -ErrorAction SilentlyContinue |
    Select-Object -First 1
if ($null -eq $dotnetCommand) {
    Exit-Blocked "the pinned .NET SDK $PinnedSdk is unavailable (dotnet was not found)"
}
$dotnet = $dotnetCommand.Source

$sdkInventory = @(& $dotnet --list-sdks 2>$null)
if ($LASTEXITCODE -ne 0) {
    Exit-Blocked 'dotnet could not enumerate installed SDKs'
}
$pinnedSdkPattern = '^' + [regex]::Escape($PinnedSdk) + ' \['
if (-not ($sdkInventory | Where-Object { $_ -match $pinnedSdkPattern })) {
    Exit-Blocked "the exact pinned .NET SDK $PinnedSdk is not installed"
}

try {
    $outputPath = [System.IO.Path]::GetFullPath($OutputDirectory)
    [void] (New-Item -ItemType Directory -Path $outputPath -Force)
}
catch {
    Exit-Blocked 'the requested output directory could not be created'
}

$temporaryRoot = Join-Path ([System.IO.Path]::GetTempPath()) (
    'exuvia-windows-fixture-' + [Guid]::NewGuid().ToString('N')
)
$publishDirectory = Join-Path $temporaryRoot 'publish'

try {
    [void] (New-Item -ItemType Directory -Path $publishDirectory)
    Push-Location $FixtureDirectory
    try {
        & $dotnet publish $Project `
            --configuration Release `
            --runtime win-arm64 `
            --self-contained true `
            --output $publishDirectory `
            --nologo `
            --verbosity minimal `
            "-p:BaseIntermediateOutputPath=$temporaryRoot/obj/" `
            "-p:BaseOutputPath=$temporaryRoot/bin/" `
            -p:ContinuousIntegrationBuild=true `
            -p:Deterministic=true
        if ($LASTEXITCODE -ne 0) {
            Exit-Blocked 'the pinned SDK could not restore or publish the ARM64 fixture'
        }
    }
    finally {
        Pop-Location
    }

    $publishedFiles = @(Get-ChildItem -LiteralPath $publishDirectory -File)
    $publishedExe = Join-Path $publishDirectory 'ExuviaFixture.exe'
    if ($publishedFiles.Count -ne 1 -or
        -not (Test-Path -LiteralPath $publishedExe -PathType Leaf)) {
        Exit-Blocked 'publish did not produce exactly one portable ExuviaFixture.exe artifact'
    }

    Assert-Arm64Pe $publishedExe
    $artifact = Join-Path $outputPath 'ExuviaFixture.exe'
    Copy-Item -LiteralPath $publishedExe -Destination $artifact -Force
    Assert-Arm64Pe $artifact

    $hash = (Get-FileHash -LiteralPath $artifact -Algorithm SHA256).Hash.ToLowerInvariant()
    [Console]::Out.WriteLine("ARTIFACT=$artifact")
    [Console]::Out.WriteLine('ARCHITECTURE=arm64')
    [Console]::Out.WriteLine("SHA256=$hash")
    [Console]::Out.WriteLine('MSI=SKIPPED: no deterministic MSI toolchain is pinned for this fixture')
}
catch {
    if ($_.Exception.Message.StartsWith('BLOCKED:', [StringComparison]::Ordinal)) {
        throw
    }
    Exit-Blocked "fixture build failed: $($_.Exception.Message)"
}
finally {
    if (Test-Path -LiteralPath $temporaryRoot -PathType Container) {
        Remove-Item -LiteralPath $temporaryRoot -Recurse -Force
    }
}

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)] [string] $Path,
    [Parameter(Mandatory = $true)] [ValidateRange(1, 16384)] [int] $ExpectedWidth,
    [Parameter(Mandatory = $true)] [ValidateRange(1, 16384)] [int] $ExpectedHeight
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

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
    } | ConvertTo-Json -Compress
} finally {
    $bitmap.Dispose()
}

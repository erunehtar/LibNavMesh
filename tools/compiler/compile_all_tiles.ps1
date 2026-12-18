# Compile every map of one exported build and make data/tiles.xml load that build.
param(
    [Parameter(Mandatory = $true)]
    [string] $Product,
    [Parameter(Mandatory = $true)]
    [string] $Version,
    [string] $DataRoot
)

$ErrorActionPreference = 'Stop'
$ExportRoot = Join-Path $PSScriptRoot '..\..\export'
if (-not $DataRoot) {
    $DataRoot = Join-Path $PSScriptRoot '..\..\data'
}
. (Join-Path $PSScriptRoot 'map_ids.ps1')
$build = Join-Path $PSScriptRoot 'build'
$compiler = Join-Path $build 'Release\navmesh_compile.exe'
$lua = Join-Path $PSScriptRoot '..\lua51\bin\lua51.exe'
$steepExceptionsTool = Join-Path $PSScriptRoot 'steep_exceptions.lua'

function Write-Manifest([string] $Path, [string] $Element, [string[]] $Entries) {
    $lines = @('<Ui xmlns="http://www.blizzard.com/wow/ui/">')
    foreach ($entry in $Entries) {
        $escaped = [System.Security.SecurityElement]::Escape($entry)
        $lines += "`t<$Element file=`"$escaped`" />"
    }
    $lines += '</Ui>'
    [System.IO.Directory]::CreateDirectory((Split-Path -Parent $Path)) | Out-Null
    [System.IO.File]::WriteAllText($Path, ($lines -join "`n") + "`n", [System.Text.UTF8Encoding]::new($false))
}

if (-not (Test-Path -LiteralPath $ExportRoot -PathType Container)) {
    throw "Export directory does not exist: $ExportRoot"
}

# Match the folder names exactly, so the generated paths and source metadata keep the export's spelling.
$builds = @(
    foreach ($productFolder in Get-ChildItem -LiteralPath $ExportRoot -Directory | Sort-Object Name) {
        foreach ($versionFolder in Get-ChildItem -LiteralPath $productFolder.FullName -Directory | Sort-Object Name) {
            [PSCustomObject]@{ Product = $productFolder.Name; Version = $versionFolder.Name; Path = $versionFolder.FullName }
        }
    }
)
$selected = $builds | Where-Object { $_.Product -ceq $Product -and $_.Version -ceq $Version }
if (-not $selected) {
    $available = ($builds | ForEach-Object { "$($_.Product) $($_.Version)" }) -join ', '
    throw "No export found for product '$Product' and version '$Version'. Available: $available."
}

$mapsPath = Join-Path $selected.Path 'maps'
if (-not (Test-Path -LiteralPath $mapsPath -PathType Container)) {
    throw "Export has no maps directory: $mapsPath"
}
$maps = @(
    foreach ($map in Get-ChildItem -LiteralPath $mapsPath -Directory | Sort-Object Name) {
        $tiles = @(Get-ChildItem -LiteralPath $map.FullName -File -Filter 'adt_*.obj' | Sort-Object Name)
        if ($tiles.Count -gt 0) {
            [PSCustomObject]@{
                Product = $Product
                Version = $Version
                Map = $map.Name
                MapID = Get-MapID $map.Name
                Tiles = $tiles
            }
        }
    }
)
if ($maps.Count -eq 0) {
    throw "No terrain tiles found under $mapsPath."
}

# A build tree configured from another source folder, such as the compiler's former location, cannot be reused.
$cache = Join-Path $build 'CMakeCache.txt'
if (Test-Path $cache) {
    $cachedSource = (Select-String -Path $cache -Pattern '^CMAKE_HOME_DIRECTORY:INTERNAL=(.*)$').Matches | Select-Object -First 1
    if ($cachedSource -and [System.IO.Path]::GetFullPath($cachedSource.Groups[1].Value) -ne [System.IO.Path]::GetFullPath($PSScriptRoot)) {
        Remove-Item -Recurse -Force $build
    }
}
& cmake -S $PSScriptRoot -B $build -G 'Visual Studio 17 2022' -A x64
if ($LASTEXITCODE -ne 0) {
    throw "CMake configuration failed with exit code $LASTEXITCODE."
}
& cmake --build $build --config Release
if ($LASTEXITCODE -ne 0) {
    throw "Compiler build failed with exit code $LASTEXITCODE."
}

# Run the compiler on one map. The output is streamed so progress shows while it runs; Output lines name the generated scripts,
# which are returned for the manifest.
function Invoke-MapCompiler($Map, [string[]] $Arguments) {
    $scripts = [System.Collections.Generic.List[string]]::new()
    $ErrorActionPreference = 'Continue'
    & $compiler @Arguments --map-id $Map.MapID --source-product $Map.Product --source-build $Map.Version 2>&1 | ForEach-Object {
        $text = [string] $_
        if ($text -match '^Output: (.+)$') {
            $scripts.Add([System.IO.Path]::GetFileName($Matches[1]))
        }
        elseif ($text -match '^Skipping empty terrain tile: (.+)$') {
            Write-Warning "Skipping empty terrain tile: $($Matches[1])"
        }
        else {
            Write-Host "  $text"
        }
    }
    $exitCode = $LASTEXITCODE
    $ErrorActionPreference = 'Stop'
    if ($exitCode -ne 0) {
        throw "Failed to compile $($Map.Map) (exit $exitCode); see the compiler output above."
    }
    return , $scripts
}

$stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
$manifests = @()
$total = 0
$empty = 0
foreach ($map in $maps) {
    $mapFolder = Join-Path (Join-Path $map.Product $map.Version) $map.Map
    $mapPath = Join-Path $DataRoot $mapFolder
    $stagingPath = Join-Path (Join-Path $build 'staging') $mapFolder
    [System.IO.Directory]::CreateDirectory($mapPath) | Out-Null
    if (Test-Path -LiteralPath $stagingPath) {
        Remove-Item -LiteralPath $stagingPath -Recurse -Force
    }
    [System.IO.Directory]::CreateDirectory($stagingPath) | Out-Null

    # The tiles are compiled without the cluster graph first. They show where the steep rule and route assembly disagree on
    # steep triangles, and the graph is then built with those exceptions (see docs/navmesh-compiler.md).
    Write-Host "Compiling $($map.Product) $($map.Version) $($map.Map): $($map.Tiles.Count) tiles"
    $scripts = Invoke-MapCompiler $map @('--map-input', (Split-Path -Parent $map.Tiles[0].FullName), '--map-output', $stagingPath)
    Write-Manifest (Join-Path $stagingPath 'tiles.xml') 'Script' $scripts
    $exceptions = Join-Path $build "steep_exceptions_$($map.Product)_$($map.Version)_$($map.Map).txt"
    Write-Host "Finding steep exceptions of $($map.Map)"
    & $lua $steepExceptionsTool $stagingPath $map.MapID $exceptions | ForEach-Object { Write-Host "  $_" }
    if ($LASTEXITCODE -ne 0) {
        throw "Failed to find the steep exceptions of $($map.Map) (exit $LASTEXITCODE)."
    }
    Write-Host "Building the cluster graph of $($map.Map)"
    $scripts = Invoke-MapCompiler $map @('--graph-input', $stagingPath, '--map-output', $mapPath, '--steep-exceptions', $exceptions)
    $empty += $map.Tiles.Count - $scripts.Count
    $total += $scripts.Count
    $manifests += [PSCustomObject]@{
        Path = Join-Path $mapPath 'tiles.xml'
        Entries = @($scripts)
        Map = $map.Map
    }
}

foreach ($manifest in $manifests) {
    Write-Manifest $manifest.Path 'Script' $manifest.Entries
}
$versionPath = Join-Path (Join-Path $DataRoot $Product) $Version
Write-Manifest (Join-Path $versionPath 'tiles.xml') 'Include' @($manifests | ForEach-Object { "$($_.Map)\tiles.xml" })
Write-Manifest (Join-Path $DataRoot 'tiles.xml') 'Include' @("$Product\$Version\tiles.xml")
Write-Host "Compiled $total tiles; skipped $empty empty tiles, in $($stopwatch.Elapsed.ToString('m\:ss')). Loading $Product $Version."

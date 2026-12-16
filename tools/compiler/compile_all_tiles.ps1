param(
    [Parameter(Mandatory = $true)]
    [string] $ActiveProduct,
    [Parameter(Mandatory = $true)]
    [string] $ActiveVersion,
    [string] $ExportRoot,
    [string] $DataRoot
)

$ErrorActionPreference = 'Stop'
if (-not $ExportRoot) {
    $ExportRoot = Join-Path $PSScriptRoot '..\..\export'
}
if (-not $DataRoot) {
    $DataRoot = Join-Path $PSScriptRoot '..\..\data'
}
$mapIDs = @{
    azeroth = 0
    kalimdor = 1
}
$build = Join-Path $PSScriptRoot 'build'
$compiler = Join-Path $build 'Release\navmesh_compile.exe'
$lua = Join-Path $PSScriptRoot '..\lua51\bin\lua51.exe'
$steepExceptionsTool = Join-Path $PSScriptRoot 'steep_exceptions.lua'
$swimDepth = '1.52' # Yards of water at which a player starts to swim; see docs/player-movement.md#swimming.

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

$maps = @(
    foreach ($product in Get-ChildItem -LiteralPath $ExportRoot -Directory | Sort-Object Name) {
        foreach ($version in Get-ChildItem -LiteralPath $product.FullName -Directory | Sort-Object Name) {
            $mapsPath = Join-Path $version.FullName 'maps'
            if (Test-Path -LiteralPath $mapsPath -PathType Container) {
                foreach ($map in Get-ChildItem -LiteralPath $mapsPath -Directory | Sort-Object Name) {
                    $tiles = @(Get-ChildItem -LiteralPath $map.FullName -File -Filter 'adt_*.obj' | Sort-Object Name)
                    if ($tiles.Count -gt 0) {
                        # Blizzard names a few maps (azeroth, kalimdor); every other folder is named by its numeric map ID.
                        if ($mapIDs.ContainsKey($map.Name)) {
                            $mapID = $mapIDs[$map.Name]
                        }
                        elseif ($map.Name -match '^\d+$') {
                            $mapID = [int] $map.Name
                        }
                        else {
                            throw "Unknown map '$($map.Name)'; name its folder by numeric map ID or add it to `$mapIDs in tools\compiler\compile_all_tiles.ps1."
                        }
                        [PSCustomObject]@{
                            Product = $product.Name
                            Version = $version.Name
                            Map = $map.Name
                            MapID = $mapID
                            Tiles = $tiles
                        }
                    }
                }
            }
        }
    }
)

if ($maps.Count -eq 0) {
    throw "No terrain tiles found under $ExportRoot."
}
if (-not @($maps | Where-Object { $_.Product -ceq $ActiveProduct -and $_.Version -ceq $ActiveVersion }).Count) {
    throw "No exported tiles found for active product '$ActiveProduct' and version '$ActiveVersion'."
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

# Compile one map in one run, so the cluster graph can follow portals across tile seams. The output is streamed so progress
# shows while it runs; Output lines name the generated scripts, which are returned for the manifest.
function Invoke-MapCompile($Map, [string] $MapPath, [string[]] $Extra) {
    $scripts = [System.Collections.Generic.List[string]]::new()
    $ErrorActionPreference = 'Continue'
    & $compiler --map-input (Split-Path -Parent $Map.Tiles[0].FullName) --map-output $MapPath --map-id $Map.MapID `
        --source-product $Map.Product --source-build $Map.Version --obstacle-rule surfaces --swim-depth $swimDepth @Extra 2>&1 | ForEach-Object {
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

$manifests = @()
$total = 0
$empty = 0
foreach ($map in $maps) {
    $mapPath = Join-Path (Join-Path (Join-Path $DataRoot $map.Product) $map.Version) $map.Map
    [System.IO.Directory]::CreateDirectory($mapPath) | Out-Null
    # Two passes: the first compile's data shows where the steep rule and route assembly disagree on steep triangles, and
    # the second compile stores those exceptions and builds the cluster graph with them (see docs/navmesh-compiler.md).
    Write-Host "Compiling $($map.Product) $($map.Version) $($map.Map): $($map.Tiles.Count) tiles, first pass"
    $scripts = Invoke-MapCompile $map $mapPath @()
    Write-Manifest (Join-Path $mapPath 'tiles.xml') 'Script' $scripts
    $exceptions = Join-Path $build "steep_exceptions_$($map.Product)_$($map.Version)_$($map.Map).txt"
    Write-Host "Finding steep exceptions of $($map.Map)"
    & $lua $steepExceptionsTool $mapPath $map.MapID $exceptions
    if ($LASTEXITCODE -ne 0) {
        throw "Failed to find the steep exceptions of $($map.Map) (exit $LASTEXITCODE)."
    }
    Write-Host "Compiling $($map.Product) $($map.Version) $($map.Map): second pass"
    $scripts = Invoke-MapCompile $map $mapPath @('--steep-exceptions', $exceptions)
    $empty += $map.Tiles.Count - $scripts.Count
    $total += $scripts.Count
    $manifests += [PSCustomObject]@{
        Path = Join-Path $mapPath 'tiles.xml'
        Entries = @($scripts)
        Product = $map.Product
        Version = $map.Version
        Map = $map.Map
    }
}

foreach ($manifest in $manifests) {
    Write-Manifest $manifest.Path 'Script' $manifest.Entries
}
foreach ($group in $manifests | Group-Object Product, Version) {
    $first = $group.Group[0]
    $versionPath = Join-Path (Join-Path $DataRoot $first.Product) $first.Version
    $entries = @($group.Group | ForEach-Object { "$($_.Map)\tiles.xml" })
    Write-Manifest (Join-Path $versionPath 'tiles.xml') 'Include' $entries
}
Write-Manifest (Join-Path $DataRoot 'tiles.xml') 'Include' @("$ActiveProduct\$ActiveVersion\tiles.xml")
Write-Host "Compiled $total tiles; skipped $empty empty tiles. Loading $ActiveProduct $ActiveVersion."

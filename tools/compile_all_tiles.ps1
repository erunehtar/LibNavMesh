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
    $ExportRoot = Join-Path $PSScriptRoot '..\export'
}
if (-not $DataRoot) {
    $DataRoot = Join-Path $PSScriptRoot '..\data'
}
$mapIDs = @{
    azeroth = 0
    kalimdor = 1
}
$build = Join-Path $env:LOCALAPPDATA 'LibNavMeshCompilerBuild'
$compiler = Join-Path $build 'Release\navmesh_compile.exe'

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

function Test-EmptyGeometry([string] $Path) {
    $reader = [System.IO.StreamReader]::new($Path)
    try {
        while (($line = $reader.ReadLine()) -ne $null) {
            if ($line -match '^\s*[vf](\s|$)') {
                return $false
            }
        }
        return $true
    }
    finally {
        $reader.Dispose()
    }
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
                            throw "Unknown map '$($map.Name)'; name its folder by numeric map ID or add it to `$mapIDs in tools\compile_all_tiles.ps1."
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

& cmake -S (Join-Path $PSScriptRoot '.') -B $build -G 'Visual Studio 17 2022' -A x64
if ($LASTEXITCODE -ne 0) {
    throw "CMake configuration failed with exit code $LASTEXITCODE."
}
& cmake --build $build --config Release
if ($LASTEXITCODE -ne 0) {
    throw "Compiler build failed with exit code $LASTEXITCODE."
}

$manifests = @()
$total = 0
$empty = 0
foreach ($map in $maps) {
    $mapPath = Join-Path (Join-Path (Join-Path $DataRoot $map.Product) $map.Version) $map.Map
    [System.IO.Directory]::CreateDirectory($mapPath) | Out-Null
    $scripts = @()
    Write-Host "Compiling $($map.Product) $($map.Version) $($map.Map): $($map.Tiles.Count) tiles"
    foreach ($tile in $map.Tiles) {
        $outputName = ($tile.BaseName -replace '^adt_', 'tile_') + '.lua'
        $output = Join-Path $mapPath $outputName
        $temporary = $output + '.tmp'
        try {
            $ErrorActionPreference = 'Continue'
            $result = @(& $compiler --input $tile.FullName --output $temporary --map-id $map.MapID `
                --source-product $map.Product --source-build $map.Version 2>&1)
            $exitCode = $LASTEXITCODE
            $ErrorActionPreference = 'Stop'
            if ($exitCode -ne 0) {
                if (($result -join "`n") -match 'input OBJ contains no vertices or no triangle faces' -and (Test-EmptyGeometry $tile.FullName)) {
                    Write-Warning "Skipping empty terrain tile: $($tile.FullName)"
                    $empty++
                    continue
                }
                throw "Failed to compile $($tile.FullName) (exit $exitCode):`n$($result -join "`n")"
            }
            Move-Item -LiteralPath $temporary -Destination $output -Force
            $scripts += [System.IO.Path]::GetFileName($output)
            $total++
        }
        finally {
            $ErrorActionPreference = 'Stop'
            if (Test-Path -LiteralPath $temporary) {
                Remove-Item -LiteralPath $temporary -Force
            }
        }
    }
    $manifests += [PSCustomObject]@{
        Path = Join-Path $mapPath 'tiles.xml'
        Entries = $scripts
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

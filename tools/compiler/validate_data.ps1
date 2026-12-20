# Check every map of one compiled build: the test suites once, then per map the tile validation and a sweep of random
# queries. A failed check does not stop the others; the exit code is 1 if any failed.
param(
    [Parameter(Mandatory = $true)]
    [string] $Product,
    [Parameter(Mandatory = $true)]
    [string] $Version,
    [string] $DataRoot
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false # A failed check must not stop the script.
$sweepQueries = 2000
$sweepSeed = 11
$sweepRadius = 600 # Yards.
$repository = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..'))
$lua = Join-Path $repository 'tools\lua51\bin\lua51.exe'
$testSuites = Join-Path $repository 'tests\run.lua'
$validateMap = Join-Path $repository 'tests\validate_map.lua'
$sweep = Join-Path $repository 'tools\benchmarks\sweep.lua'
. (Join-Path $PSScriptRoot 'map_ids.ps1')

if (-not $DataRoot) {
    $DataRoot = Join-Path $repository 'data'
}
if (-not (Test-Path -LiteralPath $DataRoot -PathType Container)) {
    throw "Data directory does not exist: $DataRoot"
}
$DataRoot = (Resolve-Path -LiteralPath $DataRoot).ProviderPath

# Build the Lua 5.1 interpreter, or bring it up to date.
$luaSource = Join-Path $repository 'tools\lua51'
$luaBuild = Join-Path $luaSource 'build'
& cmake -S $luaSource -B $luaBuild
if ($LASTEXITCODE -ne 0) {
    throw "Lua 5.1 CMake configuration failed with exit code $LASTEXITCODE."
}
& cmake --build $luaBuild --config Release
if ($LASTEXITCODE -ne 0) {
    throw "Lua 5.1 build failed with exit code $LASTEXITCODE."
}
if (-not (Test-Path -LiteralPath $lua -PathType Leaf)) {
    throw "Lua 5.1 build did not produce $lua."
}

$builds = @(
    foreach ($productFolder in Get-ChildItem -LiteralPath $DataRoot -Directory | Sort-Object Name) {
        foreach ($versionFolder in Get-ChildItem -LiteralPath $productFolder.FullName -Directory | Sort-Object Name) {
            [PSCustomObject]@{ Product = $productFolder.Name; Version = $versionFolder.Name; Path = $versionFolder.FullName }
        }
    }
)
$selected = $builds | Where-Object { $_.Product -ceq $Product -and $_.Version -ceq $Version }
if (-not $selected) {
    $available = ($builds | ForEach-Object { "$($_.Product) $($_.Version)" }) -join ', '
    throw "No compiled data found for product '$Product' and version '$Version'. Available: $available."
}

$maps = @(Get-ChildItem -LiteralPath $selected.Path -Directory | Sort-Object Name)
if ($maps.Count -eq 0) {
    throw "No maps found under $($selected.Path)."
}

# Run one Lua check, showing its output, and return its result.
function Invoke-Check([string] $Map, [string] $Check, [string[]] $Arguments) {
    Write-Host "${Map}: $Check"
    $stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
    & $lua @Arguments | ForEach-Object { Write-Host "  $_" }
    $passed = $LASTEXITCODE -eq 0
    return [PSCustomObject]@{
        Map = $Map
        Check = $Check
        Result = $passed ? 'pass' : 'FAIL'
        Milliseconds = $stopwatch.ElapsedMilliseconds
    }
}

$results = @(
    Invoke-Check '(all)' 'Test suites' @($testSuites)
    foreach ($map in $maps) {
        $name = [System.IO.Path]::GetRelativePath($DataRoot, $map.FullName)
        Invoke-Check $name 'Tiles' @($validateMap, $map.FullName)
        try {
            $mapID = Get-MapID $map.Name
        }
        catch {
            Write-Host "${name}: $_"
            [PSCustomObject]@{ Map = $name; Check = 'Sweep'; Result = 'FAIL'; Milliseconds = 0 }
            continue
        }
        Invoke-Check $name 'Sweep' @($sweep, $map.FullName, $mapID, $sweepQueries, $sweepSeed, $sweepRadius)
    }
)

$results | Format-Table Map, Check, Result, @{ Label = 'Time (ms)'; Expression = { $_.Milliseconds.ToString('N0') }; Align = 'Right' } -AutoSize | Out-Host
$failed = @($results | Where-Object Result -ne 'pass').Count
if ($failed -gt 0) {
    Write-Host "$failed of $($results.Count) checks failed."
    exit 1
}
Write-Host "All $($results.Count) checks passed."
exit 0

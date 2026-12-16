# Map IDs of export and data map folders. Dot-source this file to use it.

# Blizzard names a few maps (azeroth, kalimdor); every other folder is named by its numeric map ID.
$mapIDs = @{
    azeroth = 0
    kalimdor = 1
}

function Get-MapID([string] $Name) {
    if ($mapIDs.ContainsKey($Name)) {
        return $mapIDs[$Name]
    }
    if ($Name -match '^\d+$') {
        return [int] $Name
    }
    throw "Unknown map '$Name'; name its folder by numeric map ID or add it to `$mapIDs in tools\compiler\map_ids.ps1."
}

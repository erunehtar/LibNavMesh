local library = {}
LibStub = {
    NewLibrary = function()
        return library
    end,
}
C_Map = {}
SlashCmdList = {}
assert(loadfile("LibNavMesh.lua"))("LibNavMesh")

local gridStep = (533 + 1 / 3) / 256
local heights = string.rep("\0\0", 33025)
local tile = {
    schemaVersion = 1,
    sourceProduct = "test",
    sourceBuild = "test",
    mapID = 30,
    tileY = 31,
    tileX = 31,
    gridSide = 257,
    triangleSlots = 65536,
    triangleCount = 65536,
    originX = 0,
    originZ = 0,
    gridStep = gridStep,
    heightMinimum = 0,
    heightScale = 0,
    maxGridError = 0,
    heightSamples = heights,
}
assert(library.RegisterTile(tile))

local function point(gridX, gridZ)
    return { mapID = 30, worldX = gridZ * gridStep, worldY = gridX * gridStep }
end

local function packLevels(levels)
    local bytes = {}
    for cellIndex = 0, 16383, 2 do
        bytes[#bytes + 1] = string.char(levels[cellIndex] + levels[cellIndex + 1] * 16)
    end
    return table.concat(bytes)
end

local fineOrigin, fineDestination = point(20.5, 21.5), point(27.5, 21.5)
local finePath = assert(library.FindPath(fineOrigin, fineDestination))
local fineWaypoints = assert(library.GetPathWaypoints(finePath))

local levels = {}
for index = 0, 16383 do
    levels[index] = 0
end
for cellZ = 10, 11 do
    for cellX = 10, 11 do
        levels[cellZ * 128 + cellX] = 1
    end
end
local levelMap = packLevels(levels)
assert(#levelMap == 8192)
local adaptiveTile = {}
for key, value in pairs(tile) do
    adaptiveTile[key] = value
end
adaptiveTile.mapID = 32
adaptiveTile.adaptiveLevelMap = levelMap
assert(library.RegisterTile(adaptiveTile))
assert(library.RegisterTile(adaptiveTile))
local adaptivePath = assert(library.FindPath(
    { mapID = 32, worldX = fineOrigin.worldX, worldY = fineOrigin.worldY },
    { mapID = 32, worldX = fineDestination.worldX, worldY = fineDestination.worldY }))
local adaptiveWaypoints = assert(library.GetPathWaypoints(adaptivePath))
assert(#adaptiveWaypoints <= #fineWaypoints)
assert(adaptiveWaypoints[1].worldX == fineOrigin.worldX)
assert(adaptiveWaypoints[#adaptiveWaypoints].worldY == fineDestination.worldY)

local malformed = {}
for key, value in pairs(adaptiveTile) do
    malformed[key] = value
end
malformed.adaptiveLevelMap = "\0"
local invalid, errorCode = library.RegisterTile(malformed)
assert(invalid == nil and errorCode == "INVALID_ARGUMENT")
malformed.adaptiveLevelMap = string.rep("\0", 8192)
local duplicate, duplicateCode = library.RegisterTile(malformed)
assert(duplicate == nil and duplicateCode == "DUPLICATE_TILE")

local function tileCopy(source, mapID, tileY, tileX, originX, originZ)
    local copy = {}
    for key, value in pairs(source) do
        copy[key] = value
    end
    copy.mapID, copy.tileY, copy.tileX = mapID, tileY, tileX
    copy.originX, copy.originZ = originX, originZ
    return copy
end

local seamOrigin = tileCopy(tile, 31, 31, 31, 0, 0)
local seamDestination = tileCopy(tile, 31, 30, 31, 533 + 1 / 3, 0)
local seamLevels = {}
for index = 0, 16383 do
    seamLevels[index] = 0
end
for cellZ = 20, 21 do
    for cellX = 126, 127 do
        seamLevels[cellZ * 128 + cellX] = 1
    end
end
seamOrigin.adaptiveLevelMap = packLevels(seamLevels)
assert(library.RegisterTile(seamOrigin))
assert(library.RegisterTile(seamDestination))
local seamPath = assert(library.FindPath(
    { mapID = 31, worldX = 40.5 * gridStep, worldY = 254.5 * gridStep },
    { mapID = 31, worldX = 40.5 * gridStep, worldY = 257.5 * gridStep }))
local seamWaypoints = assert(library.GetPathWaypoints(seamPath))
assert(#seamWaypoints >= 2)

local largeSeamOrigin = tileCopy(tile, 33, 31, 31, 0, 0)
local largeSeamDestination = tileCopy(tile, 33, 30, 31, 533 + 1 / 3, 0)
largeSeamOrigin.adaptiveLevelMap = string.rep(string.char(0x77), 8192)
largeSeamDestination.adaptiveLevelMap = string.rep("\0", 8192)
assert(library.RegisterTile(largeSeamOrigin))
assert(library.RegisterTile(largeSeamDestination))
local largeSeamPath = assert(library.FindPath(
    { mapID = 33, worldX = 120.5 * gridStep, worldY = 254.5 * gridStep },
    { mapID = 33, worldX = 120.5 * gridStep, worldY = 257.5 * gridStep }))
local largeSeamWaypoints = assert(library.GetPathWaypoints(largeSeamPath))
assert(#largeSeamWaypoints >= 2)

-- The fine side of a seam must reach cells that lie inside a larger leaf of the neighboring tile.
local reverseSeamOrigin = tileCopy(tile, 34, 31, 31, 0, 0)
local reverseSeamDestination = tileCopy(tile, 34, 30, 31, 533 + 1 / 3, 0)
reverseSeamOrigin.adaptiveLevelMap = string.rep("\0", 8192)
reverseSeamDestination.adaptiveLevelMap = string.rep(string.char(0x77), 8192)
assert(library.RegisterTile(reverseSeamOrigin))
assert(library.RegisterTile(reverseSeamDestination))
local reverseSeamPath = assert(library.FindPath(
    { mapID = 34, worldX = 120.5 * gridStep, worldY = 254.5 * gridStep },
    { mapID = 34, worldX = 120.5 * gridStep, worldY = 257.5 * gridStep }))
local reverseSeamWaypoints = assert(library.GetPathWaypoints(reverseSeamPath))
assert(#reverseSeamWaypoints >= 2)

print("adaptive mesh tests passed")

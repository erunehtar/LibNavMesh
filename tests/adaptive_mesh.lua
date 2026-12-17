local support = dofile(arg[0]:match("^(.-)[^/\\]*$") .. "support.lua")
local library = support.loadLibrary()

local gridStep = support.GRID_STEP
assert(library.RegisterTile(support.flatTile({ mapID = 30 })))

local function point(gridX, gridZ)
    return { mapID = 30, worldX = gridZ * gridStep, worldY = gridX * gridStep }
end

-- Merged leaf levels for whole 2-by-2 groups, by cell index, as support.buildTile takes them.
local function mergedLevels(firstCellX, lastCellX, firstCellZ, lastCellZ, level)
    local levels = {}
    for cellZ = firstCellZ, lastCellZ do
        for cellX = firstCellX, lastCellX do
            levels[cellZ * 128 + cellX] = level
        end
    end
    return levels
end

local fineOrigin, fineDestination = point(20.5, 21.5), point(27.5, 21.5)
local finePath = assert(library.FindPath(fineOrigin, fineDestination))
local fineWaypoints = assert(library.GetPathWaypoints(finePath))

local adaptiveTile = support.flatTile({ mapID = 32, levels = mergedLevels(10, 11, 10, 11, 1) })
assert(#adaptiveTile.cellMap == 8192)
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
malformed.cellMap = "\0"
local invalid, errorCode = library.RegisterTile(malformed)
assert(invalid == nil and errorCode == "INVALID_ARGUMENT")
malformed.cellMap = string.rep("\0", 8192)
local duplicate, duplicateCode = library.RegisterTile(malformed)
assert(duplicate == nil and duplicateCode == "DUPLICATE_TILE")

local function seamPair(mapID, originLevels, destinationLevels)
    assert(library.RegisterTile(support.flatTile({ mapID = mapID, levels = originLevels })))
    assert(library.RegisterTile(support.flatTile({ mapID = mapID, tileY = 30, originX = 533 + 1 / 3, levels = destinationLevels })))
end

seamPair(31, mergedLevels(126, 127, 20, 21, 1), nil)
local seamPath = assert(library.FindPath(
    { mapID = 31, worldX = 40.5 * gridStep, worldY = 254.5 * gridStep },
    { mapID = 31, worldX = 40.5 * gridStep, worldY = 257.5 * gridStep }))
assert(#assert(library.GetPathWaypoints(seamPath)) >= 2)

local wholeTile = mergedLevels(0, 127, 0, 127, 7)
seamPair(33, wholeTile, nil)
local largeSeamPath = assert(library.FindPath(
    { mapID = 33, worldX = 120.5 * gridStep, worldY = 254.5 * gridStep },
    { mapID = 33, worldX = 120.5 * gridStep, worldY = 257.5 * gridStep }))
assert(#assert(library.GetPathWaypoints(largeSeamPath)) >= 2)

-- The fine side of a seam must reach cells that lie inside a larger leaf of the neighboring tile.
seamPair(34, nil, wholeTile)
local reverseSeamPath = assert(library.FindPath(
    { mapID = 34, worldX = 120.5 * gridStep, worldY = 254.5 * gridStep },
    { mapID = 34, worldX = 120.5 * gridStep, worldY = 257.5 * gridStep }))
assert(#assert(library.GetPathWaypoints(reverseSeamPath)) >= 2)

local upvalue = support.upvalue
local core = upvalue(library.FindPath, "FindPathCore")
local getSearchLeaf = upvalue(core, "GetSearchLeaf")
local decodeSteepDirection = upvalue(getSearchLeaf, "DecodeSteepDirection")

-- Steep directions survive encoding to within the step of the encoding, and every code stays in the steep range.
local maxError = 0
for index = 0, 7199 do
    local angle = index / 7200 * 2 * math.pi + 0.0001 * (index % 7)
    local gradientX, gradientZ = math.cos(angle) * 3, math.sin(angle) * 3
    local code = support.encodeSteepDirection(gradientX, gradientZ)
    assert(code >= 64 and code <= 65535)
    local decodedX, decodedZ = decodeSteepDirection(code)
    local angleError = math.abs(math.atan2(decodedZ, decodedX) - angle)
    angleError = math.min(angleError, 2 * math.pi - angleError)
    maxError = math.max(maxError, angleError)
end
assert(math.deg(maxError) < 0.004, "steep direction error " .. math.deg(maxError))
for _, direction in ipairs({ { 1, 0 }, { 1, 1 }, { 0, 1 }, { -1, 1 }, { -1, 0 }, { -1, -1 }, { 0, -1 }, { 1, -1 } }) do
    local decodedX, decodedZ = decodeSteepDirection(support.encodeSteepDirection(direction[1] * 2, direction[2] * 2))
    assert(decodedX == direction[1] and decodedZ == direction[2])
end

-- Only a merged group's origin cell names its leaf, and an empty group holds no leaves.
local groupTile = support.flatTile({ mapID = 60, present = { 0, 16384, 32768, 49152 }, levels = mergedLevels(0, 1, 0, 1, 1) })
assert(library.RegisterTile(groupTile))
local tilesByIndex = upvalue(library.RegisterTile, "compiledTilesByIndex")[60]
local function newContext()
    return {
        tiles = tilesByIndex, leaves = {}, portalX = {}, portalY = {},
        portalB = {}, portalList = {}, portalListSide = {}, portalListCount = 0, entranceClusterA = {}, entranceClusterB = {},
        paces = { 1, 1, 1 }, fastestPace = 1,
    }
end
local tileBase = (31 * 64 + 31) * 65536
assert(getSearchLeaf(newContext(), tileBase + 1) == false)
assert(getSearchLeaf(newContext(), tileBase + 128) == false)
assert(getSearchLeaf(newContext(), tileBase + 0))
assert(getSearchLeaf(newContext(), tileBase + 2) == false)

-- The first valid tile sets the data source; tiles from another build are then refused, and a rejected tile sets nothing.
local fresh = support.loadLibrary()
local invalid = support.flatTile({ sourceBuild = "first" })
invalid.cellMap = "\0"
assert(not fresh.RegisterTile(invalid))
assert(fresh.RegisterTile(support.flatTile({ tileX = 10, sourceBuild = "second" })))
local mixed, mixedCode = fresh.RegisterTile(support.flatTile({ tileX = 11 }))
assert(mixed == nil and mixedCode == "DATA_SOURCE_CONFLICT")

-- A tile with an encoding is decoded in place; an unknown encoding or an unreadable field is refused.
local encoded = support.flatTile({ tileX = 12, sourceBuild = "second" })
local plainTriangles = encoded.fineTriangles
encoded.encoding = "unknown"
local _, encodingCode = fresh.RegisterTile(encoded)
assert(encodingCode == "INVALID_ARGUMENT")
encoded.encoding = "zlib-base64"
encoded.cellMap = "not Base64!"
_, encodingCode = fresh.RegisterTile(encoded)
assert(encodingCode == "INVALID_ARGUMENT" and encoded.fineTriangles == plainTriangles)

print("adaptive mesh tests passed")

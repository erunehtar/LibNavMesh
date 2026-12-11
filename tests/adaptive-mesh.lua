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

local function upvalue(fn, wanted)
    for index = 1, math.huge do
        local name, value = debug.getupvalue(fn, index)
        assert(name, "missing upvalue: " .. wanted)
        if name == wanted then
            return value
        end
    end
end

local core = upvalue(library.FindPath, "FindPathCore")
local getSearchLeaf = upvalue(core, "GetSearchLeaf")
local gradient = upvalue(getSearchLeaf, "GetFindPathTriangleGradient")
local patterns = {
    { { 1, 1 }, { 2, 0 }, { 2, 2 } },
    { { 0, 2 }, { 1, 1 }, { 2, 2 } },
    { { 0, 0 }, { 0, 2 }, { 1, 1 } },
    { { 0, 0 }, { 1, 1 }, { 2, 0 } },
}
local encodedSamples = {}
for index = 0, 33024 do
    local encoded = index % 997 == 0 and 65535 or (index * 37 + 19) % 60000
    encodedSamples[index + 1] = string.char(encoded % 256, math.floor(encoded / 256))
end
local sampleData = table.concat(encodedSamples)
local function referenceIndex(x, z)
    return math.floor(z / 2) * 257 + (z % 2 == 0 and math.floor(x / 2) or 129 + math.floor((x - 1) / 2))
end
local function referenceHeight(testTile, x, z)
    local index = referenceIndex(x, z)
    local low, high = string.byte(testTile.heightSamples, index * 2 + 1, index * 2 + 2)
    local encoded = low + high * 256
    if encoded ~= 65535 then
        return testTile.heightMinimum + encoded * testTile.heightScale
    end
end

local heightOffsets = upvalue(gradient, "FIND_PATH_HEIGHT_OFFSETS")
for level = 0, 7 do
    local size = 2 ^ level
    for cellZ = 0, 127, size do
        for cellX = 0, 127, size do
            for triangleType = 1, 4 do
                for index, vertex in ipairs(patterns[triangleType]) do
                    local expected = referenceIndex(cellX * 2 + vertex[1] * size, cellZ * 2 + vertex[2] * size)
                    assert(cellZ * 257 + cellX + heightOffsets[level][triangleType][index] == expected)
                end
            end
        end
    end
end

local missing = 0
for level = 0, 7 do
    local size = 2 ^ level
    local testTile = tileCopy(tile, 50 + level, 31, 31, 0, 0)
    testTile.heightSamples, testTile.heightMinimum, testTile.heightScale = sampleData, -123.5, 0.003
    testTile.adaptiveLevelMap = string.rep(string.char(level * 17), 8192)
    assert(library.RegisterTile(testTile))
    for _, cellZ in ipairs({ 0, math.floor(64 / size) * size, 128 - size }) do
        for _, cellX in ipairs({ 0, math.floor(64 / size) * size, 128 - size }) do
            for triangleType = 0, 3 do
                local a, b, c = (unpack or table.unpack)(patterns[triangleType + 1])
                local heightA = referenceHeight(testTile, cellX * 2 + a[1] * size, cellZ * 2 + a[2] * size)
                local heightB = referenceHeight(testTile, cellX * 2 + b[1] * size, cellZ * 2 + b[2] * size)
                local heightC = referenceHeight(testTile, cellX * 2 + c[1] * size, cellZ * 2 + c[2] * size)
                local actualX, actualZ = gradient(testTile, triangleType * 16384 + cellZ * 128 + cellX)
                if heightA == nil or heightB == nil or heightC == nil then
                    assert(actualX == nil and actualZ == nil)
                    missing = missing + 1
                else
                    local ax, az = (b[1] - a[1]) * gridStep * size, (b[2] - a[2]) * gridStep * size
                    local bx, bz = (c[1] - a[1]) * gridStep * size, (c[2] - a[2]) * gridStep * size
                    local determinant = ax * bz - bx * az
                    assert(actualX == ((heightB - heightA) * bz - (heightC - heightA) * az) / determinant)
                    assert(actualZ == (ax * (heightC - heightA) - bx * (heightB - heightA)) / determinant)
                end
            end
        end
    end
end
assert(missing > 0)

-- A level map may be inconsistent: presence must be checked at the aligned leaf, not the queried fine cell.
local inconsistentTile = tileCopy(tile, 60, 31, 31, 0, 0)
inconsistentTile.triangleCount = 1
inconsistentTile.trianglePresenceMask = string.rep("\0", 8192)
inconsistentTile.adaptiveLevelMap = string.char(16) .. string.rep("\0", 8191)
assert(library.RegisterTile(inconsistentTile))
local collectPortals = upvalue(core, "CollectSearchPortals")
local tilesByIndex = upvalue(library.RegisterTile, "compiledTilesByIndex")[60]
local function newContext()
    return {
        tiles = tilesByIndex, leaves = {}, portalX = {}, portalY = {},
        portalLeafA = {}, portalSideA = {}, portalLeafB = {}, portalSideB = {},
    }
end
local tileBase = (31 * 64 + 31) * 65536
-- Cell 1 lies inside the level-1 leaf at cell 0, so it is not a leaf of its own.
assert(getSearchLeaf(newContext(), tileBase + 1) == false)
local context = newContext()
local leafKey = tileBase + 32768 + 2
local leaf = assert(getSearchLeaf(context, leafKey))
collectPortals(context, leafKey, leaf)
for _, portalKey in ipairs(leaf.portalKeys) do
    for _, other in ipairs({ context.portalLeafA[portalKey], context.portalLeafB[portalKey] }) do
        local neighborID = other - tileBase
        assert(neighborID ~= 0 and neighborID ~= 16384 and neighborID ~= 32768 and neighborID ~= 49152)
    end
end

print("adaptive mesh tests passed")

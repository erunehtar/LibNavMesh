-- Check the structure of one generated tile: the cell map partition, the fine triangle records and the cluster graph.
-- usage: lua tests\validate_tile.lua <generated-tile.lua>
-- validate_map.lua runs this file on every tile of a map.
local tile
LibStub = function()
    return {
        RegisterTile = function(value)
            tile = value
            assert(tile.encoding == "zlib-base64", "tile has the encoding " .. tostring(tile.encoding))
            for _, field in ipairs({ "cellMap", "fineTriangles", "clusterGraph", "groupExtras", "groundMasks", "layerCells", "layerPieces",
                "layerMasks", "layerLinks", "steepExceptions" }) do
                if tile[field] then
                    local compressed = assert(C_EncodingUtil.DecodeBase64(tile[field]), field .. " is not Base64")
                    tile[field] = assert(C_EncodingUtil.DecompressString(compressed, 1), field .. " does not decompress")
                end
            end
            return true
        end,
    }
end
assert(loadfile(assert((...), "expected generated tile path")))()
assert(tile.schemaVersion == 1, "tile has schema version " .. tostring(tile.schemaVersion))
assert(type(tile.sourceProduct) == "string" and tile.sourceProduct ~= "" and type(tile.sourceBuild) == "string" and tile.sourceBuild ~= "",
    "tile does not name its source product and build")
for _, removed in ipairs({ "heightSamples", "trianglePresenceMask", "adaptiveLevelMap", "gridStep", "triangleCount" }) do
    assert(tile[removed] == nil, "tile carries the removed field " .. removed)
end
assert(type(tile.cellMap) == "string" and #tile.cellMap == 8192)
assert(type(tile.fineTriangles) == "string" and #tile.fineTriangles % 32 == 0)

local DIRECTION_X = { [0] = 0, 1, 0, -1, 0 } -- Sample X step of each link direction.
local DIRECTION_Z = { [0] = 0, 0, 1, 0, -1 } -- Sample Z step of each link direction.

local function u16(data, offset)
    local low, high = string.byte(data, offset + 1, offset + 2)
    return low + high * 256
end

-- Every merged group belongs to an aligned square leaf of its level, made of groups of that level.
local function groupValue(groupX, groupZ)
    return u16(tile.cellMap, (groupZ * 64 + groupX) * 2)
end
local function cellLevel(cellX, cellZ)
    local value = groupValue(math.floor(cellX / 2), math.floor(cellZ / 2))
    return value < 24 and value % 8 or 0
end
local merged = 0
local function checkBlock(x, z, parentLevel)
    local current = cellLevel(x, z)
    assert(current <= parentLevel, "invalid adaptive partition")
    if current == parentLevel then
        local size = 2 ^ current
        for dz = 0, size - 1 do
            for dx = 0, size - 1 do
                assert(cellLevel(x + dx, z + dz) == current, "inconsistent adaptive leaf")
                assert(current == 0 or groupValue(math.floor((x + dx) / 2), math.floor((z + dz) / 2)) == groupValue(math.floor(x / 2), math.floor(z / 2)), "merged leaf mixes classes")
            end
        end
        if current > 0 then
            merged = merged + 1
        end
        return
    end
    assert(parentLevel > 0, "invalid adaptive level")
    local half = 2 ^ (parentLevel - 1)
    for dz = 0, 1 do
        for dx = 0, 1 do
            checkBlock(x + dx * half, z + dz * half, parentLevel - 1)
        end
    end
end
checkBlock(0, 0, 7)

-- Fine groups index the records: first the extended groups, which have surface data, then the others, each in cell-map
-- order. Every record other than an extended one holds a present triangle, and every code is a known one.
local groupExtras = tile.groupExtras or ""
assert(type(groupExtras) == "string" and #groupExtras % 16 == 0)
local extendedRecords = #groupExtras / 16
local records = #tile.fineTriangles / 32
assert(extendedRecords <= records, "more extended groups than fine records")
local lastExtended, lastPlain, walkable, steep, absent, empty = -1, extendedRecords - 1, 0, 0, 0, 0
local extendedGroups = {} -- Group of each extended record, groupZ * 64 + groupX.
for groupZ = 0, 63 do
    for groupX = 0, 63 do
        local value = groupValue(groupX, groupZ)
        if value == 0 then
            empty = empty + 1
        elseif value >= 24 then
            local record = value - 24
            if record < extendedRecords then
                assert(record == lastExtended + 1, "extended fine records out of order")
                lastExtended = record
                extendedGroups[record] = groupZ * 64 + groupX
            else
                assert(record == lastPlain + 1, "fine records out of order")
                lastPlain = record
            end
            local any = false
            for triangle = 0, 15 do
                local code = u16(tile.fineTriangles, record * 32 + triangle * 2)
                assert(code <= 3 or code >= 64, "unknown fine triangle code " .. code)
                if code == 0 then
                    absent = absent + 1
                elseif code <= 3 then
                    walkable = walkable + 1
                else
                    steep = steep + 1
                end
                any = any or code ~= 0
            end
            assert(any or record < extendedRecords, "a fine record without a present triangle should be an empty group")
        end
    end
end
assert(lastExtended == extendedRecords - 1 and lastPlain == records - 1, "fine records not referenced by the cell map")

-- Surface fields: each extended group names its cells' ground masks and layer cells; layer cells are numbered in order and
-- own consecutive runs of pieces and links.
local groundMasks, layerCells = tile.groundMasks or "", tile.layerCells or ""
local layerPieces, layerMasks, layerLinks = tile.layerPieces or "", tile.layerMasks or "", tile.layerLinks or ""
assert(#groundMasks % 33 == 0 and #layerCells % 10 == 0 and #layerPieces % 2 == 0 and #layerMasks % 32 == 0 and #layerLinks % 4 == 0,
    "surface field of a wrong size")
local maskedCells, nextGroundMask, nextLayerCell, nextPiece, nextLink = 0, 1, 1, 0, 0
for record = 0, extendedRecords - 1 do
    local any = false
    for quadrant = 0, 3 do
        local ground = u16(groupExtras, record * 16 + quadrant * 2)
        local layer = u16(groupExtras, record * 16 + 8 + quadrant * 2)
        any = any or ground ~= 0 or layer ~= 0
        if ground ~= 0 then
            maskedCells = maskedCells + 1
            assert(ground <= nextGroundMask, "ground masks first referenced out of order")
            nextGroundMask = math.max(nextGroundMask, ground + 1)
        end
        if layer ~= 0 then
            assert(layer == nextLayerCell, "layer cells out of order")
            nextLayerCell = nextLayerCell + 1
            local offset = (layer - 1) * 10
            local group = extendedGroups[record]
            local cell = (group - group % 64) / 64 * 256 + group % 64 * 2 + math.floor(quadrant / 2) * 128 + quadrant % 2
            assert(u16(layerCells, offset) == cell, "layer cell names another cell")
            local firstPiece, pieceCount = u16(layerCells, offset + 2), string.byte(layerCells, offset + 5)
            local a, b, c = string.byte(layerCells, offset + 6, offset + 8)
            local firstLink, linkCount = a + b * 256 + c * 65536, u16(layerCells, offset + 8)
            assert(firstPiece == nextPiece and firstLink == nextLink, "layer pieces or links not consecutive")
            assert(pieceCount > 0 or linkCount > 0, "empty layer cell")
            for piece = firstPiece, firstPiece + pieceCount - 1 do
                local mask = u16(layerPieces, piece * 2)
                assert(mask <= #layerMasks / 32, "invalid layer piece")
            end
            local cellLinks = {}
            for link = firstLink, firstLink + linkCount - 1 do
                cellLinks[link] = true
            end
            for link = firstLink, firstLink + linkCount - 1 do
                local source = string.byte(layerLinks, link * 4 + 1)
                local target = u16(layerLinks, link * 4 + 1)
                local direction, node = target % 8, math.floor(target / 8)
                local sample = string.byte(layerLinks, link * 4 + 4)
                assert(source < 4 + pieceCount and direction <= 4, "invalid layer link")
                assert(direction ~= 0 or (node < 4 + pieceCount and node ~= source), "invalid link within a cell")
                assert(source >= 4 or node >= 4, "a link between two ground triangles")
                -- A ground triangle's link crosses at a point inside the triangle: half a sample toward the neighbor, which
                -- within the cell is the target's sample, named by its own record.
                if source < 4 then
                    local offsetX, offsetZ = DIRECTION_X[direction] * 0.5, DIRECTION_Z[direction] * 0.5
                    if direction == 0 then
                        for other in pairs(cellLinks) do
                            local otherTarget = u16(layerLinks, other * 4 + 1)
                            if string.byte(layerLinks, other * 4 + 1) == node and otherTarget == source * 8 then
                                local otherSample = string.byte(layerLinks, other * 4 + 4)
                                offsetX = (otherSample % 16 - sample % 16) * 0.5
                                offsetZ = (math.floor(otherSample / 16) - math.floor(sample / 16)) * 0.5
                            end
                        end
                    end
                    local x, z = sample % 16 + 0.5 + offsetX - 8, math.floor(sample / 16) + 0.5 + offsetZ - 8
                    local inside = source == 0 and x >= math.abs(z) or source == 1 and z >= math.abs(x)
                        or source == 2 and -x >= math.abs(z) or source == 3 and -z >= math.abs(x)
                    assert(inside, "a ground link crosses outside its triangle")
                end
            end
            nextPiece, nextLink = firstPiece + pieceCount, firstLink + linkCount
        end
    end
    assert(any, "an extended group without surface data")
end
assert(nextGroundMask - 1 == #groundMasks / 33, "ground masks not referenced")
assert(nextLayerCell - 1 == #layerCells / 10 and nextPiece == #layerPieces / 2 and nextLink == #layerLinks / 4,
    "layer records not referenced")

-- Steep exceptions: a triangle count, then per steep fine triangle in increasing ID order its ID and the offset of its pairs,
-- which follow the index contiguously, each a pair count and two slot bytes per pair.
local exceptionTriangles, exceptionPairs = 0, 0
if tile.steepExceptions then
    local data = tile.steepExceptions
    assert(type(data) == "string" and #data >= 2, "steepExceptions of a wrong size")
    exceptionTriangles = u16(data, 0)
    local expectedOffset, lastTriangle = 2 + exceptionTriangles * 4, -1
    assert(exceptionTriangles > 0, "empty steepExceptions")
    for index = 0, exceptionTriangles - 1 do
        local triangle, offset = u16(data, 2 + index * 4), u16(data, 4 + index * 4)
        assert(triangle > lastTriangle, "steep exceptions out of triangle order")
        lastTriangle = triangle
        assert(offset == expectedOffset, "steep exception pairs not contiguous")
        local localTriangle = triangle % 16384
        local cellX, cellZ = localTriangle % 128, math.floor(localTriangle / 128)
        local value = groupValue(math.floor(cellX / 2), math.floor(cellZ / 2))
        assert(value >= 24, "a steep exception names a triangle outside a fine group")
        local code = u16(tile.fineTriangles, (value - 24) * 32 + (cellZ % 2 * 2 + cellX % 2) * 8 + math.floor(triangle / 16384) * 2)
        assert(code >= 64, "a steep exception names a triangle that is not steep")
        local count = string.byte(data, offset + 1)
        assert(count > 0, "a steep exception triangle without pairs")
        local seen = {}
        for pair = 0, count - 1 do
            local from, to = string.byte(data, offset + 2 + pair * 2, offset + 3 + pair * 2)
            from = from % 128
            assert(from >= 1 and to >= 1 and to < 128 and from ~= to, "invalid steep exception slots")
            assert(not seen[from * 256 + to], "duplicate steep exception pair")
            seen[from * 256 + to] = true
        end
        exceptionPairs = exceptionPairs + count
        expectedOffset = offset + 1 + count * 2
    end
    assert(expectedOffset == #data, "steepExceptions has trailing bytes")
end

-- A map compile adds the cluster graph: 16 cluster offsets, then per cluster its entrance portal keys, hub masks, and edge lists.
local entrances, edges = 0, 0
if tile.clusterGraph then
    local data = tile.clusterGraph
    local function u32(offset)
        local a, b, c, d = string.byte(data, offset + 1, offset + 4)
        return a + b * 256 + c * 65536 + d * 16777216
    end
    -- Whether every bit of a 16-bit mask is also set in another, and how many bits two masks share.
    local function contains(outer, inner)
        if inner == 0 or inner == outer then
            return true
        end

        for _ = 1, 16 do
            if inner % 2 == 1 and outer % 2 == 0 then
                return false
            end
            outer, inner = math.floor(outer / 2), math.floor(inner / 2)
        end
        return true
    end
    local function shared(left, right)
        local count = 0
        for _ = 1, 16 do
            if left % 2 == 1 and right % 2 == 1 then
                count = count + 1
            end
            left, right = math.floor(left / 2), math.floor(right / 2)
        end
        return count
    end
    local expectedOffset = 64
    for cluster = 0, 15 do
        local offset = u32(cluster * 4)
        assert(offset == expectedOffset, "cluster blocks must be contiguous and in order")
        local count = u16(data, offset)
        local mode = math.floor(count / 4096)
        count = count % 4096
        assert(mode <= 4)
        assert(count <= 512, "cluster has more entrances than an edge can address")
        offset = offset + 2
        local keys = {}
        for _ = 1, count do
            local key = u32(offset)
            -- Link portals are keyed from 2^30 by their owner record; triangle portals by their owner leaf and side.
            local side = key % 4
            assert(key >= 2 ^ 30 or (side >= 1 and side <= 3), "entrance key has an invalid side")
            assert(not keys[key], "duplicate entrance in a cluster")
            keys[key] = true
            offset = offset + 4
        end
        local reaches, reachedBy = {}, {}
        for index = 0, count - 1 do
            reaches[index], reachedBy[index] = u16(data, offset), u16(data, offset + 2)
            -- Hubs are disjoint strongly connected groups, so an entrance belongs to at most one.
            assert(shared(reaches[index], reachedBy[index]) <= 1, "entrance belongs to more than one hub")
            offset = offset + 4
        end
        for source = 0, count - 1 do
            local edgeCount = u16(data, offset)
            offset = offset + 2
            for _ = 1, edgeCount do
                local low, middle, high = string.byte(data, offset + 1, offset + 3)
                local target = low + middle % 2 * 256
                local cost = math.floor(middle / 2) + high * 128
                assert(target < count and target ~= source, "edge target out of range")
                if mode >= 3 then
                    cost = cost + u16(data, offset + 3) + (mode == 4 and u16(data, offset + 5) or 0)
                end
                assert(cost >= 1, "edge cost out of range")
                assert(contains(reaches[source], reaches[target]), "edge source must reach every hub its target reaches")
                assert(contains(reachedBy[target], reachedBy[source]), "edge target must be reached from every hub reaching its source")
                offset = offset + (mode == 4 and 7 or mode == 3 and 5 or 3)
            end
            edges = edges + edgeCount
        end
        entrances = entrances + count
        expectedOffset = offset
    end
    assert(expectedOffset == #data, "cluster graph has trailing bytes")
end
print("compiler tile test passed: " .. merged .. " merged leaves, " .. records .. " fine records (" .. walkable .. " walkable, "
    .. steep .. " steep, " .. absent .. " absent triangles), " .. empty .. " empty groups, " .. entrances .. " cluster entrances, "
    .. edges .. " cluster edges, " .. maskedCells .. " masked cells, " .. nextPiece .. " layer pieces, " .. nextLink .. " layer links, "
    .. exceptionPairs .. " steep exception pairs on " .. exceptionTriangles .. " triangles")

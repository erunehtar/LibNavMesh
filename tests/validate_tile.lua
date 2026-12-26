-- Check the structure of one generated tile: the cell map partition, the fine triangle records, the cluster graph, its paths and its landmark times.
-- usage: lua tests\validate_tile.lua <generated-tile.lua>
-- validate_map.lua runs this file on every tile of a map.
local tile
LibStub = function()
    return {
        RegisterTile = function(value)
            tile = value
            assert(tile.encoding == "zlib-base64", "tile has the encoding " .. tostring(tile.encoding))
            for _, field in ipairs({ "cellMap", "fineTriangles", "clusterGraph", "clusterPaths", "groupExtras", "groundMasks", "layerCells", "layerPieces",
                "layerMasks", "layerLinks", "linkGaps", "slides", "landmarkTimes" }) do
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
for _, removed in ipairs({ "heightSamples", "trianglePresenceMask", "adaptiveLevelMap", "gridStep", "triangleCount", "steepExceptions" }) do
    assert(tile[removed] == nil, "tile carries the removed field " .. removed)
end
assert(type(tile.cellMap) == "string" and #tile.cellMap == 8192)
assert(type(tile.fineTriangles) == "string" and #tile.fineTriangles % 4 == 0)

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
-- order. Every record other than an extended one holds a present triangle.
local groupExtras = tile.groupExtras or ""
assert(type(groupExtras) == "string" and #groupExtras % 16 == 0)
local extendedRecords = #groupExtras / 16
local records = #tile.fineTriangles / 4
assert(extendedRecords <= records, "more extended groups than fine records")
local lastExtended, lastPlain, walkable, absent, empty = -1, extendedRecords - 1, 0, 0, 0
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
                local code = math.floor(string.byte(tile.fineTriangles, record * 4 + math.floor(triangle / 4) + 1) / 4 ^ (triangle % 4)) % 4
                if code == 0 then
                    absent = absent + 1
                else
                    walkable = walkable + 1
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
local linkedNodes = {} -- Links by cell, source, direction and target: cell * 2^24 + source * 2^16 + direction + target * 8.
local cellPieces = {} -- First piece and piece count of each layer cell, by cell.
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
                local value = u16(layerPieces, piece * 2)
                local mask, moveClass = value % 16384, math.floor(value / 16384)
                assert(mask <= #layerMasks / 32 and moveClass <= 2, "invalid layer piece")
            end
            cellPieces[cell] = { firstPiece, pieceCount }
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
                linkedNodes[cell * 2 ^ 24 + source * 2 ^ 16 + target] = true
                assert(direction ~= 0 or (node < 4 + pieceCount and node ~= source), "invalid link within a cell")
                assert(source >= 4 or node >= 4, "a link between two ground triangles")
                -- A ground triangle's link crosses inside a present triangle of its cell: half a sample toward the neighbor, which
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
                    local held = { [0] = x >= math.abs(z), z >= math.abs(x), -x >= math.abs(z), -z >= math.abs(x) }
                    local codes = string.byte(tile.fineTriangles, record * 4 + quadrant + 1)
                    local inside = held[source]
                    for triangleType = 0, 3 do
                        inside = inside or held[triangleType] and math.floor(codes / 4 ^ triangleType) % 4 > 0
                    end
                    assert(math.floor(codes / 4 ^ source) % 4 > 0, "a link names an absent ground triangle")
                    assert(inside, "a ground link crosses in an absent triangle")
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

-- Link gaps: pairs of neighboring samples, sorted by cell, which linked nodes hold but a step too high apart. The source node holds
-- its sample, as does a target in the same cell.
local linkGaps = tile.linkGaps or ""
assert(#linkGaps % 6 == 0, "link gaps of a wrong size")
do
    local function holds(cell, node, sample)
        local x, z = sample % 16 - 7.5, math.floor(sample / 16) - 7.5
        if node < 4 then
            return node == (x >= math.abs(z) and 0 or z >= math.abs(x) and 1 or -x >= math.abs(z) and 2 or 3)
        end
        local pieces = cellPieces[cell]
        assert(node - 4 < pieces[2], "a link gap names no piece")
        local mask = u16(layerPieces, (pieces[1] + node - 4) * 2) % 16384
        return mask == 0 or math.floor(string.byte(layerMasks, (mask - 1) * 32 + math.floor(sample / 8) + 1) / 2 ^ (sample % 8)) % 2 == 1
    end
    local lastCell = 0
    for gap = 0, #linkGaps / 6 - 1 do
        local cell, sample, source, target = u16(linkGaps, gap * 6), string.byte(linkGaps, gap * 6 + 3), string.byte(linkGaps, gap * 6 + 4), u16(linkGaps, gap * 6 + 4)
        local side, node = target % 8, math.floor(target / 8)
        assert(cell >= lastCell, "link gaps out of order")
        lastCell = cell
        assert(side >= 1 and side <= 4, "a link gap without a side")
        local x, z = sample % 16 + DIRECTION_X[side], math.floor(sample / 16) + DIRECTION_Z[side]
        local leavesCell = x < 0 or x > 15 or z < 0 or z > 15
        assert(linkedNodes[cell * 2 ^ 24 + source * 2 ^ 16 + (leavesCell and side or 0) + node * 8], "a link gap between nodes without a link")
        assert(holds(cell, source, sample) and (leavesCell or holds(cell, node, z * 16 + x)), "a link gap off its nodes")
    end
end

-- Slides: the index of each cluster's first slide, then per slide its mouth, which lies on present ground of the tile, its landing and
-- its drop. A landing on another tile is not checked.
local slideCount, clusterSlides = 0, {}
if tile.slides then
    local data = tile.slides
    assert(type(data) == "string" and #data > 32 and (#data - 32) % 6 == 0, "slides of a wrong size")
    slideCount = (#data - 32) / 6
    assert(u16(data, 0) == 0, "slides do not start with the first cluster's")
    local function u24(offset)
        local low, middle, high = string.byte(data, offset + 1, offset + 3)
        return low + middle * 256 + high * 65536
    end
    local function present(sampleX, sampleZ)
        local cellX, cellZ = math.floor(sampleX / 16), math.floor(sampleZ / 16)
        local value = groupValue(math.floor(cellX / 2), math.floor(cellZ / 2))
        if value < 24 then
            return value > 0
        end
        local x, z = sampleX % 16 - 7.5, sampleZ % 16 - 7.5
        local triangleType = x >= math.abs(z) and 0 or z >= math.abs(x) and 1 or -x >= math.abs(z) and 2 or 3
        return math.floor(string.byte(tile.fineTriangles, (value - 24) * 4 + cellZ % 2 * 2 + cellX % 2 + 1) / 4 ^ triangleType) % 4 > 0
    end
    for cluster = 0, 15 do
        local first, last = u16(data, cluster * 2), cluster < 15 and u16(data, cluster * 2 + 2) or slideCount
        assert(first <= last and last <= slideCount, "slides of the clusters out of order")
        clusterSlides[cluster] = last - first
        for slide = first, last - 1 do
            local mouth, landing = u24(32 + slide * 6), u24(35 + slide * 6)
            local mouthX, mouthZ = cluster % 4 * 512 + mouth % 512, math.floor(cluster / 4) * 512 + math.floor(mouth / 512) % 512
            local landingX, landingZ = mouthX + landing % 512 - 256, mouthZ + math.floor(landing / 512) % 512 - 256
            local drop = math.floor(mouth / 262144) + math.floor(landing / 262144) * 64
            assert(drop < 82 * 32, "a slide drops 82 yd or more")
            assert(present(mouthX, mouthZ), "a slide starts off the ground")
            local inside = landingX >= 0 and landingX < 2048 and landingZ >= 0 and landingZ < 2048
            assert(not inside or present(landingX, landingZ), "a slide lands off the ground")
        end
    end
end

-- A map compile adds the cluster graph: 16 cluster offsets, then per cluster its entrance portal keys, hub masks, and edge lists.
local entrances, edges = 0, 0
local edgeCounts = {} -- Edges of each entrance, by cluster, then entrance index from 0.
local edgeLists = {} -- Source, target and seconds at the default speeds of each edge in turn, by cluster.
local WALK_PACE, SWIM_PACE = 1 / 7, 1.01 / 4.7222218513489 -- Seconds per yard of the landmark times; must match navmesh_compile.
local DEEP_PACE = SWIM_PACE * 4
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
        local tiered = count >= 32768
        local mode = math.floor(count / 4096) % 8
        count = count % 4096
        assert(mode <= 4)
        assert(count <= 512, "cluster has more entrances than an edge can address")
        offset = offset + 2
        local keys = {}
        for _ = 1, count do
            local key = u32(offset)
            -- Link portals are keyed from 2^30 by their owner record, and slides from 2^31 by their tile, cluster and index; triangle
            -- portals by their owner leaf and side.
            local side = key % 4
            assert(key >= 2 ^ 30 or (side >= 1 and side <= 3), "entrance key has an invalid side")
            assert(not keys[key], "duplicate entrance in a cluster")
            keys[key] = true
            local slide = key - 2 ^ 31
            if slide >= 0 and math.floor(slide / 262144) == tile.tileY * 64 + tile.tileX then
                assert(slide % 16384 < (clusterSlides[math.floor(slide / 16384) % 16] or 0), "an entrance names a missing slide")
            end
            offset = offset + 4
        end
        local reaches, reachedBy = {}, {} -- By fall tier, then entrance.
        for tier = 0, 3 do
            reaches[tier], reachedBy[tier] = {}, {}
        end
        for index = 0, count - 1 do
            for tier = 0, 3 do
                reaches[tier][index], reachedBy[tier][index] = u16(data, offset), u16(data, offset + 2)
                -- Hubs are disjoint strongly connected groups, so an entrance belongs to at most one.
                assert(shared(reaches[tier][index], reachedBy[tier][index]) <= 1, "entrance belongs to more than one hub")
                offset = offset + 4
            end
        end
        local anyTiered = false
        edgeCounts[cluster] = { n = count }
        local edgeList = {}
        edgeLists[cluster] = edgeList
        for source = 0, count - 1 do
            -- Where some edge needs a fall limit above the first, each entrance counts its edges up to each limit.
            local tierCounts = {}
            for tier = 0, 3 do
                tierCounts[tier] = u16(data, offset + (tiered and tier * 2 or 0))
                assert(tier == 0 or tierCounts[tier] >= tierCounts[tier - 1], "edge counts must grow with the fall limit")
            end
            anyTiered = anyTiered or tierCounts[3] > tierCounts[0]
            offset = offset + (tiered and 8 or 2)
            local edgeCount, edgeTier = tierCounts[3], 0
            for edge = 1, edgeCount do
                while edge > tierCounts[edgeTier] do
                    edgeTier = edgeTier + 1
                end
                local low, middle, high = string.byte(data, offset + 1, offset + 3)
                local target = low + middle % 2 * 256
                local cost = math.floor(middle / 2) + high * 128
                assert(target < count and target ~= source, "edge target out of range")
                local seconds = cost / 8 * (mode == 1 and SWIM_PACE or mode == 2 and DEEP_PACE or WALK_PACE)
                if mode >= 3 then
                    local swum, deep = u16(data, offset + 3), mode == 4 and u16(data, offset + 5) or 0
                    cost = cost + swum + deep
                    seconds = seconds + swum / 8 * SWIM_PACE + deep / 8 * DEEP_PACE
                end
                edgeList[#edgeList + 1] = source
                edgeList[#edgeList + 1] = target
                edgeList[#edgeList + 1] = seconds
                assert(cost >= 1, "edge cost out of range")
                for tier = edgeTier, 3 do
                    assert(contains(reaches[tier][source], reaches[tier][target]), "edge source must reach every hub its target reaches")
                    assert(contains(reachedBy[tier][target], reachedBy[tier][source]), "edge target must be reached from every hub reaching its source")
                end
                offset = offset + (mode == 4 and 7 or mode == 3 and 5 or 3)
            end
            edges = edges + edgeCount
            edgeCounts[cluster][source] = edgeCount
        end
        assert(anyTiered == tiered, "a cluster without further fall tiers has counts for them")
        entrances = entrances + count
        expectedOffset = offset
    end
    assert(expectedOffset == #data, "cluster graph has trailing bytes")
end

-- Cluster paths: 16 cluster offsets, then per cluster the offset of each entrance's first path, and a path per edge in the graph's order:
-- a header with the count of inner points (bit 14 when none is stored, bit 15 when two surfaces follow), then its points, each an X and
-- a Z in 64ths of a sample from the cluster's corner (bit 15 of X for a slide's mouth, of Z when two surfaces follow).
local pathPoints, missingPaths = 0, 0
if tile.clusterPaths then
    assert(tile.clusterGraph, "cluster paths without a cluster graph")
    local data = tile.clusterPaths
    local function u32(offset)
        local a, b, c, d = string.byte(data, offset + 1, offset + 4)
        return a + b * 256 + c * 65536 + d * 16777216
    end
    -- A stored surface is 0 for the ground, else 1 + the piece's cell in the cluster * 64 + its piece number.
    local function checkSurface(cluster, word)
        if word > 0 then
            local piece, cell = (word - 1) % 64, math.floor((word - 1) / 64)
            local pieces = cellPieces[(math.floor(cluster / 4) * 32 + math.floor(cell / 32)) * 128 + cluster % 4 * 32 + cell % 32]
            assert(pieces and piece < pieces[2], "a path names a missing layer piece")
        end
    end
    local offset = 64
    for cluster = 0, 15 do
        assert(u32(cluster * 4) == offset, "cluster path blocks must be contiguous and in order")
        local counts = edgeCounts[cluster]
        local entranceTable = offset
        offset = offset + counts.n * 4
        for source = 0, counts.n - 1 do
            assert(u32(entranceTable + source * 4) == offset, "entrance paths must be contiguous and in order")
            for _ = 1, counts[source] do
                local header = u16(data, offset)
                offset = offset + 2
                if header == 16384 then
                    missingPaths = missingPaths + 1
                else
                    assert(header % 32768 < 16384, "a path header has stray flags")
                    if header >= 32768 then
                        header = header - 32768
                        checkSurface(cluster, u16(data, offset))
                        checkSurface(cluster, u16(data, offset + 2))
                        offset = offset + 4
                    end
                    for _ = 1, header do
                        local z = u16(data, offset + 2)
                        offset = offset + 4
                        if z >= 32768 then
                            checkSurface(cluster, u16(data, offset))
                            checkSurface(cluster, u16(data, offset + 2))
                            offset = offset + 4
                        end
                    end
                    pathPoints = pathPoints + header
                end
            end
        end
    end
    assert(offset == #data, "cluster paths have trailing bytes")
end

-- Landmark times: the landmark count, the time unit in milliseconds and 16 cluster offsets, then per cluster and entrance, in the graph's
-- order, the time from and to each landmark, 65535 without a way. Along an edge they may not differ by more than the edge takes, or the
-- search's bound could exceed the real time.
local landmarks = 0
if tile.landmarkTimes then
    assert(tile.clusterGraph, "landmark times without a cluster graph")
    local data = tile.landmarkTimes
    local unit
    landmarks, unit = u16(data, 0), u16(data, 2) / 1000
    assert(landmarks >= 1 and unit > 0, "landmark times without landmarks or a time unit")
    local offset = 68
    for cluster = 0, 15 do
        assert(u16(data, 4 + cluster * 4) + u16(data, 6 + cluster * 4) * 65536 == offset, "landmark time blocks must be contiguous and in order")
        local count, edgeList = edgeCounts[cluster].n, edgeLists[cluster]
        for landmark = 0, landmarks - 1 do
            local from, to = {}, {}
            for index = 0, count - 1 do
                local place = offset + (index * landmarks + landmark) * 4
                from[index], to[index] = u16(data, place), u16(data, place + 2)
            end
            for edge = 1, #edgeList, 3 do
                local source, target = edgeList[edge], edgeList[edge + 1]
                local most = edgeList[edge + 2] / unit + 1.01 -- Each time is rounded to the nearest unit.
                assert(from[source] == 65535 or (from[target] ~= 65535 and from[target] - from[source] <= most), "a time from a landmark exceeds a way there")
                assert(to[target] == 65535 or (to[source] ~= 65535 and to[source] - to[target] <= most), "a time to a landmark exceeds a way there")
            end
        end
        offset = offset + count * landmarks * 4
    end
    assert(offset == #data, "landmark times have trailing bytes")
end
print("compiler tile test passed: " .. merged .. " merged leaves, " .. records .. " fine records (" .. walkable .. " walkable, "
    .. absent .. " absent triangles), " .. empty .. " empty groups, " .. entrances .. " cluster entrances, "
    .. edges .. " cluster edges, " .. maskedCells .. " masked cells, " .. nextPiece .. " layer pieces, " .. nextLink .. " layer links, "
    .. slideCount .. " slides, " .. pathPoints .. " path points, " .. missingPaths .. " paths not stored, " .. landmarks .. " landmarks")

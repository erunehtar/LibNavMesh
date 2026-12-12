-- Check the structure of one generated tile: the cell map partition, the fine triangle records and the cluster graph.
local tile
LibStub = function()
    return {
        RegisterTile = function(value)
            tile = value
            return true
        end,
    }
end
assert(loadfile(assert(arg[1], "expected generated tile path")))()
assert(tile.schemaVersion == 1, "tile has schema version " .. tostring(tile.schemaVersion))
assert(type(tile.sourceProduct) == "string" and tile.sourceProduct ~= "" and type(tile.sourceBuild) == "string" and tile.sourceBuild ~= "",
    "tile does not name its source product and build")
for _, removed in ipairs({ "heightSamples", "trianglePresenceMask", "adaptiveLevelMap", "gridStep", "triangleCount" }) do
    assert(tile[removed] == nil, "tile carries the removed field " .. removed)
end
assert(type(tile.cellMap) == "string" and #tile.cellMap == 8192)
assert(type(tile.fineTriangles) == "string" and #tile.fineTriangles % 32 == 0)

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
    return (value >= 1 and value <= 7) and value or 0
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

-- Fine groups index the records in order; every record holds a present triangle, and every code is a known one.
local records = #tile.fineTriangles / 32
local nextRecord, walkable, steep, absent, empty = 0, 0, 0, 0, 0
for groupZ = 0, 63 do
    for groupX = 0, 63 do
        local value = groupValue(groupX, groupZ)
        if value == 0 then
            empty = empty + 1
        elseif value >= 8 then
            assert(value - 8 == nextRecord, "fine records out of order")
            local any = false
            for triangle = 0, 15 do
                local code = u16(tile.fineTriangles, nextRecord * 32 + triangle * 2)
                assert(code == 0 or code == 1 or code >= 64, "unknown fine triangle code " .. code)
                if code == 0 then
                    absent = absent + 1
                elseif code == 1 then
                    walkable = walkable + 1
                else
                    steep = steep + 1
                end
                any = any or code ~= 0
            end
            assert(any, "a fine record without a present triangle should be an empty group")
            nextRecord = nextRecord + 1
        end
    end
end
assert(nextRecord == records, "fine records not referenced by the cell map")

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
        assert(count <= 512, "cluster has more entrances than an edge can address")
        offset = offset + 2
        local keys = {}
        for _ = 1, count do
            local key = u32(offset)
            local side = key % 4
            assert(side >= 1 and side <= 3, "entrance key has an invalid side")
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
                assert(cost >= 1, "edge cost out of range")
                assert(contains(reaches[source], reaches[target]), "edge source must reach every hub its target reaches")
                assert(contains(reachedBy[target], reachedBy[source]), "edge target must be reached from every hub reaching its source")
                offset = offset + 3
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
    .. edges .. " cluster edges")

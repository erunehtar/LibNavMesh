-- Experimental: adaptive quad-merged terrain search.
-- usage: lua tools\benchmark_adaptive.lua <data-dir> [fine|adaptive|adaptive-unbalanced] [originX originY goalX goalY]
-- "fine" runs the same search with every cell at level 0, so both modes share one implementation.
local abs = math.abs
local assert = assert
local byte = string.byte
local char = string.char
local ceil = math.ceil
local clock = os.clock
local collectgarbage = collectgarbage
local concat = table.concat
local error = error
local floor = math.floor
local format = string.format
local getupvalue = debug.getupvalue
local huge = math.huge
local ipairs = ipairs
local lines = io.lines
local loadfile = loadfile
local max = math.max
local min = math.min
local pairs = pairs
local print = print
local setmetatable = setmetatable
local sqrt = math.sqrt
local tonumber = tonumber
local tostring = tostring

local SLOTS = 65536
local PER_TYPE = 16384
local CELLS = 128
local MAX_LEVEL = 7
local TILE_SIZE = 533 + 1 / 3
local STEEP_MARGIN = 1 - 1e-9
local SIZES = { [0] = 1, 2, 4, 8, 16, 32, 64, 128 }

local dataDirectory = assert(arg[1], "usage: benchmark_adaptive.lua <data-dir> [fine|adaptive|adaptive-unbalanced] [coordinates]")
local mode = arg[2] or "adaptive"
assert(mode == "fine" or mode == "adaptive" or mode == "adaptive-unbalanced" or mode == "analyze", "invalid mode: " .. mode)
local origin = { mapID = 0, worldX = tonumber(arg[3]) or -9143.166, worldY = tonumber(arg[4]) or 376.158 }
local destination = { mapID = 0, worldX = tonumber(arg[5]) or -7952.633, worldY = tonumber(arg[6]) or -1139.558 }

local library = {}
LibStub = setmetatable({ NewLibrary = function() return library end }, {
    __call = function() return library end,
})
C_Map = {}
SlashCmdList = {}
assert(loadfile("LibNavMesh.lua"))("LibNavMesh")

--- @param fn function
--- @param wanted string
--- @return any
local function upvalue(fn, wanted)
    for index = 1, huge do
        local name, value = getupvalue(fn, index)
        if not name then
            break
        end
        if name == wanted then
            return value
        end
    end
    error("missing pathfinding helper: " .. wanted)
end

local core = upvalue(library.FindPath, "FindPathCore")
local mapTiles = upvalue(library.RegisterTile, "compiledTiles")
local getGradient = upvalue(core, "GetFindPathTriangleGradient")
local getNeighbor = upvalue(core, "GetFindPathNeighbor")
local neighbors = upvalue(core, "FIND_PATH_NEIGHBORS")
local maxGradientSquared = upvalue(core, "MAX_UPHILL_GRADIENT_SQUARED")
local push = upvalue(core, "PushFindPathHeap")
local pop = upvalue(core, "PopFindPathHeap")
local getSample = upvalue(getGradient, "GetHeightSample")
local patterns = upvalue(getGradient, "FIND_PATH_PATTERNS")
local getCentroid = upvalue(core, "GetFindPathTriangleCentroid")
local centroidSumX = upvalue(getCentroid, "FIND_PATH_CENTROID_X_SUM")
local centroidSumZ = upvalue(getCentroid, "FIND_PATH_CENTROID_Z_SUM")
local isPresent = upvalue(getNeighbor, "FindPathTriangleIsPresent")

local registerTile = library.RegisterTile
library.RegisterTile = function(tile)
    tile.adaptiveLevelMap = nil
    return registerTile(tile)
end

local loaded = 0
for line in lines(dataDirectory .. "\\tiles.xml") do
    local filename = line:match('file="(tile_%d+_%d+%.lua)"')
    if filename then
        assert(loadfile(dataDirectory .. "\\" .. filename))()
        loaded = loaded + 1
    end
end
assert(loaded > 0 and mapTiles[0], "no map 0 tiles loaded")
mapTiles = mapTiles[0]
print(format("Loaded %d tiles; mode %s; route worldX,worldY: (%s, %s) to (%s, %s).",
    loaded, mode, tostring(origin.worldX), tostring(origin.worldY), tostring(destination.worldX), tostring(destination.worldY)))

local tilesByIndex = {}
for _, tile in pairs(mapTiles) do
    tilesByIndex[tile.tileY * 64 + tile.tileX] = tile
end

--- Gradient of one (possibly merged) triangle whose pattern is scaled by the cell block size.
--- @param tile table
--- @param triangleType integer
--- @param cellX integer Block origin cell X.
--- @param cellZ integer Block origin cell Z.
--- @param size integer Block size in cells.
--- @return number? gradientX
--- @return number? gradientZ
local function triangleGradient(tile, triangleType, cellX, cellZ, size)
    local pattern = patterns[triangleType + 1]
    local a, b, c = pattern[1], pattern[2], pattern[3]
    local baseX, baseZ = cellX * 2, cellZ * 2
    local heightA = getSample(tile, baseX + a[1] * size, baseZ + a[2] * size)
    local heightB = getSample(tile, baseX + b[1] * size, baseZ + b[2] * size)
    local heightC = getSample(tile, baseX + c[1] * size, baseZ + c[2] * size)
    if heightA == nil or heightB == nil or heightC == nil then
        return nil
    end
    local step = tile.gridStep * size
    local ax, az = (b[1] - a[1]) * step, (b[2] - a[2]) * step
    local bx, bz = (c[1] - a[1]) * step, (c[2] - a[2]) * step
    local determinant = ax * bz - bx * az
    return ((heightB - heightA) * bz - (heightC - heightA) * az) / determinant,
        (ax * (heightC - heightA) - bx * (heightB - heightA)) / determinant
end

--- Whether all four triangles of a block are present, have heights, and are below the steep limit.
--- @param tile table
--- @param cellX integer
--- @param cellZ integer
--- @param size integer
--- @return boolean
local function blockIsFlat(tile, cellX, cellZ, size)
    for triangleType = 0, 3 do
        if size == 1 and not isPresent(tile, triangleType * PER_TYPE + cellZ * CELLS + cellX) then
            return false
        end
        local gradientX, gradientZ = triangleGradient(tile, triangleType, cellX, cellZ, size)
        if gradientX == nil or gradientX * gradientX + gradientZ * gradientZ > maxGradientSquared * STEEP_MARGIN then
            return false
        end
    end
    return true
end

local levelMaps = {}
local buildSeconds, builtTiles, leafTotal, sampleTotal = 0, 0, 0, 0

--- Build the per-cell leaf level map of one tile. Offline work in a real format.
--- @param tile table
--- @return string
local function buildLevels(tile)
    local levels = {}
    local leaves, samples = 0, 0
    if mode == "fine" then
        for index = 0, CELLS * CELLS - 1 do
            levels[index] = 0
        end
    else
        local flat = { [0] = {} }
        for cellZ = 0, CELLS - 1 do
            for cellX = 0, CELLS - 1 do
                flat[0][cellZ * CELLS + cellX] = blockIsFlat(tile, cellX, cellZ, 1)
            end
        end
        for level = 1, MAX_LEVEL do
            local count, size = floor(CELLS / SIZES[level]), SIZES[level]
            local below = flat[level - 1]
            local current = {}
            flat[level] = current
            local belowCount = count * 2
            for blockZ = 0, count - 1 do
                for blockX = 0, count - 1 do
                    local ok = below[blockZ * 2 * belowCount + blockX * 2] and below[blockZ * 2 * belowCount + blockX * 2 + 1]
                        and below[(blockZ * 2 + 1) * belowCount + blockX * 2] and below[(blockZ * 2 + 1) * belowCount + blockX * 2 + 1]
                    current[blockZ * count + blockX] = ok and blockIsFlat(tile, blockX * size, blockZ * size, size) or false
                end
            end
        end
        local function assign(level, blockX, blockZ)
            local count, size = floor(CELLS / SIZES[level]), SIZES[level]
            if level == 0 or flat[level][blockZ * count + blockX] then
                for z = blockZ * size, blockZ * size + size - 1 do
                    for x = blockX * size, blockX * size + size - 1 do
                        levels[z * CELLS + x] = level
                    end
                end
            else
                for dz = 0, 1 do
                    for dx = 0, 1 do
                        assign(level - 1, blockX * 2 + dx, blockZ * 2 + dz)
                    end
                end
            end
        end
        assign(MAX_LEVEL, 0, 0)
        if mode == "adaptive" then
            -- Restrict neighboring leaves to a 2:1 size ratio.
            local changed = true
            while changed do
                changed = false
                for z = 0, CELLS - 1 do
                    for x = 0, CELLS - 1 do
                        local level = levels[z * CELLS + x]
                        local size = SIZES[level]
                        if level > 0 and x % size == 0 and z % size == 0 then
                            local split = false
                            for k = 0, size - 1 do
                                if (x > 0 and levels[(z + k) * CELLS + x - 1] < level - 1)
                                    or (x + size < CELLS and levels[(z + k) * CELLS + x + size] < level - 1)
                                    or (z > 0 and levels[(z - 1) * CELLS + x + k] < level - 1)
                                    or (z + size < CELLS and levels[(z + size) * CELLS + x + k] < level - 1) then
                                    split = true
                                    break
                                end
                            end
                            if split then
                                for zz = z, z + size - 1 do
                                    for xx = x, x + size - 1 do
                                        levels[zz * CELLS + xx] = level - 1
                                    end
                                end
                                changed = true
                            end
                        end
                    end
                end
            end
        end
    end

    -- Count leaves and unique height samples a sparse format would need.
    local needed = {}
    for z = 0, CELLS - 1 do
        for x = 0, CELLS - 1 do
            local size = SIZES[levels[z * CELLS + x]]
            if x % size == 0 and z % size == 0 then
                leaves = leaves + 1
                local x0, z0, lat = x * 2, z * 2, size * 2
                needed[z0 * 257 + x0], needed[z0 * 257 + x0 + lat] = true, true
                needed[(z0 + lat) * 257 + x0], needed[(z0 + lat) * 257 + x0 + lat] = true, true
                needed[(z0 + size) * 257 + x0 + size] = true
            end
        end
    end
    for _ in pairs(needed) do
        samples = samples + 1
    end

    -- Exactness check: every merged triangle must be below the steep limit and not cross absent data.
    for z = 0, CELLS - 1 do
        for x = 0, CELLS - 1 do
            local level = levels[z * CELLS + x]
            local size = SIZES[level]
            if level > 0 and x % size == 0 and z % size == 0 then
                assert(blockIsFlat(tile, x, z, size), "merged block is not flat")
            end
        end
    end

    local parts = {}
    for index = 0, CELLS * CELLS - 1 do
        parts[index + 1] = char(levels[index])
    end
    builtTiles = builtTiles + 1
    leafTotal = leafTotal + leaves
    sampleTotal = sampleTotal + samples
    return concat(parts)
end

--- @param tile table
--- @return string
local function mapFor(tile)
    local map = levelMaps[tile]
    if not map then
        local started = clock()
        map = buildLevels(tile)
        levelMaps[tile] = map
        collectgarbage("collect")
        buildSeconds = buildSeconds + (clock() - started)
    end
    return map
end

--- @param tile table
--- @param id integer
--- @return integer
local function node(tile, id)
    return (tile.tileY * 64 + tile.tileX) * SLOTS + id
end

--- @param key integer
--- @return table, integer
local function decode(key)
    local id = key % SLOTS
    return assert(tilesByIndex[(key - id) / SLOTS]), id
end

local centroidX, centroidY = {}, {}

--- @param tile table
--- @param id integer
--- @return number worldX
--- @return number worldY
local function centroid(tile, id)
    local key = node(tile, id)
    local cachedX = centroidX[key]
    if cachedX then
        return cachedX, centroidY[key]
    end
    local triangleType = floor(id / PER_TYPE)
    local local_ = id - triangleType * PER_TYPE
    local cellZ = floor(local_ / CELLS)
    local cellX = local_ - cellZ * CELLS
    local size = SIZES[byte(mapFor(tile), cellZ * CELLS + cellX + 1)]
    local gridX = cellX * 2 + centroidSumX[triangleType + 1] / 3 * size
    local gridZ = cellZ * 2 + centroidSumZ[triangleType + 1] / 3 * size
    local worldX = tile.originZ + gridZ * tile.gridStep
    local worldY = tile.originX + gridX * tile.gridStep
    centroidX[key], centroidY[key] = worldX, worldY
    return worldX, worldY
end

local gradientX, gradientZ = {}, {}

--- @param tile table
--- @param id integer
--- @param dx number Travel along worldX.
--- @param dy number Travel along worldY.
--- @return boolean
local function allowed(tile, id, dx, dy)
    local key = node(tile, id)
    local gx = gradientX[key]
    local gz
    if gx then
        gz = gradientZ[key]
    else
        local triangleType = floor(id / PER_TYPE)
        local local_ = id - triangleType * PER_TYPE
        local cellZ = floor(local_ / CELLS)
        local cellX = local_ - cellZ * CELLS
        local size = SIZES[byte(mapFor(tile), cellZ * CELLS + cellX + 1)]
        gx, gz = triangleGradient(tile, triangleType, cellX, cellZ, size)
        assert(gx and gz, "present triangle has missing heights")
        gradientX[key], gradientZ[key] = gx, gz
    end
    return gx * gx + gz * gz <= maxGradientSquared or gx * dy + gz * dx <= 0
end

--- Visit every triangle sharing an edge with a leaf triangle; edge points are overlap midpoints.
--- @param tile table
--- @param id integer
--- @param callback function
local function visit(tile, id, callback)
    local triangleType = floor(id / PER_TYPE)
    local local_ = id - triangleType * PER_TYPE
    local cellZ = floor(local_ / CELLS)
    local cellX = local_ - cellZ * CELLS
    local map = mapFor(tile)
    local level = byte(map, cellZ * CELLS + cellX + 1)
    local size = SIZES[level]
    local step, originX, originZ = tile.gridStep, tile.originX, tile.originZ
    for index = 1, 3 do
        local entry = neighbors[triangleType + 1][index]
        local deltaX, deltaZ = entry[2], entry[3]
        if deltaX == 0 and deltaZ == 0 then
            local nextID = entry[1] * PER_TYPE + cellZ * CELLS + cellX
            if level > 0 or isPresent(tile, nextID) then
                callback(tile, nextID, originZ + (cellZ * 2 + entry[5] / 2 * size) * step, originX + (cellX * 2 + entry[4] / 2 * size) * step)
            end
        elseif deltaX ~= 0 then
            local nextX = deltaX > 0 and cellX + size or cellX - 1
            local other, otherX = tile, nextX
            if nextX >= CELLS then
                other, otherX = mapTiles[(tile.tileY - 1) .. "_" .. tile.tileX], 0
            elseif nextX < 0 then
                other, otherX = mapTiles[(tile.tileY + 1) .. "_" .. tile.tileX], CELLS - 1
            end
            if other then
                local otherMap = mapFor(other)
                local edgeX = (deltaX > 0 and cellX + size or cellX) * 2
                local k = cellZ
                while k < cellZ + size do
                    local otherSize = SIZES[byte(otherMap, k * CELLS + otherX + 1)]
                    local otherZ = k - k % otherSize
                    local lo, hi = max(cellZ, otherZ), min(cellZ + size, otherZ + otherSize)
                    local nextID = entry[1] * PER_TYPE + otherZ * CELLS + (otherX - otherX % otherSize)
                    if otherSize > 1 or isPresent(other, nextID) then
                        callback(other, nextID, originZ + (lo + hi) * step, originX + edgeX * step)
                    end
                    k = hi
                end
            end
        else
            local nextZ = deltaZ > 0 and cellZ + size or cellZ - 1
            local other, otherZ = tile, nextZ
            if nextZ >= CELLS then
                other, otherZ = mapTiles[tile.tileY .. "_" .. (tile.tileX - 1)], 0
            elseif nextZ < 0 then
                other, otherZ = mapTiles[tile.tileY .. "_" .. (tile.tileX + 1)], CELLS - 1
            end
            if other then
                local otherMap = mapFor(other)
                local edgeZ = (deltaZ > 0 and cellZ + size or cellZ) * 2
                local k = cellX
                while k < cellX + size do
                    local otherSize = SIZES[byte(otherMap, otherZ * CELLS + k + 1)]
                    local otherX = k - k % otherSize
                    local lo, hi = max(cellX, otherX), min(cellX + size, otherX + otherSize)
                    local nextID = entry[1] * PER_TYPE + (otherZ - otherZ % otherSize) * CELLS + otherX
                    if otherSize > 1 or isPresent(other, nextID) then
                        callback(other, nextID, originZ + edgeZ * step, originX + (lo + hi) * step)
                    end
                    k = hi
                end
            end
        end
    end
end

--- @param tile table
--- @param position table
--- @return integer
local function locate(tile, position)
    local gridX = (position.worldY - tile.originX) / tile.gridStep
    local gridZ = (position.worldX - tile.originZ) / tile.gridStep
    local cellX = min(floor(gridX / 2), CELLS - 1)
    local cellZ = min(floor(gridZ / 2), CELLS - 1)
    local size = SIZES[byte(mapFor(tile), cellZ * CELLS + cellX + 1)]
    local blockX, blockZ = cellX - cellX % size, cellZ - cellZ % size
    local u = (gridX - blockX * 2) / (2 * size) - 0.5
    local v = (gridZ - blockZ * 2) / (2 * size) - 0.5
    local triangleType
    if abs(u) > abs(v) then
        triangleType = u > 0 and 0 or 2
    else
        triangleType = v > 0 and 1 or 3
    end
    return triangleType * PER_TYPE + blockZ * CELLS + blockX
end

--- @param points table
--- @return number
local function length(points)
    local total = 0
    for i = 2, #points do
        local dx = points[i].worldX - points[i - 1].worldX
        local dy = points[i].worldY - points[i - 1].worldY
        total = total + sqrt(dx * dx + dy * dy)
    end
    return total
end

local function distance(x1, y1, x2, y2)
    local dx, dy = x1 - x2, y1 - y2
    return sqrt(dx * dx + dy * dy)
end

if mode == "analyze" then
    local files = {}
    for line in lines(dataDirectory .. "\\tiles.xml") do
        local filename = line:match('file="(tile_%d+_%d+%.lua)"')
        if filename then
            local y, x = filename:match("tile_(%d+)_(%d+)")
            local handle = assert(io.open(dataDirectory .. "\\" .. filename, "rb"))
            files[tilesByIndex[tonumber(y) * 64 + tonumber(x)]] = handle:seek("end")
            handle:close()
        end
    end

    -- Tile classification by how dominant one height code is, plus on-disk size.
    local classes = { { "empty (no triangles)", 0, 0 }, { "uniform >=99% one height", 0, 0 }, { "mostly uniform 90-99%", 0, 0 },
        { "varied 50-90%", 0, 0 }, { "highly varied <50%", 0, 0 } }
    local totalBytes, totalTiles = 0, 0
    local ordered = {}
    for _, tile in pairs(mapTiles) do
        ordered[#ordered + 1] = tile
    end
    for _, tile in ipairs(ordered) do
        local samples = tile.heightSamples
        local counts, present = {}, 0
        for index = 1, #samples, 2 do
            local code = byte(samples, index) + byte(samples, index + 1) * 256
            if code ~= 65535 then
                counts[code] = (counts[code] or 0) + 1
                present = present + 1
            end
        end
        local dominant = 0
        for _, count in pairs(counts) do
            dominant = max(dominant, count)
        end
        local share = present > 0 and dominant / present or 0
        local index = (tile.triangleCount == 0 or present == 0) and 1 or share >= 0.99 and 2 or share >= 0.9 and 3 or share >= 0.5 and 4 or 5
        classes[index][2] = classes[index][2] + 1
        classes[index][3] = classes[index][3] + files[tile]
        totalBytes, totalTiles = totalBytes + files[tile], totalTiles + 1
    end
    print(format("Tile classes (%d tiles, %.1f MiB of tile source):", totalTiles, totalBytes / 1048576))
    for _, class in ipairs(classes) do
        print(format("  %-26s %4d tiles  %6.1f MiB", class[1], class[2], class[3] / 1048576))
    end

    -- Neighbor-count histogram per leaf side, across tile borders, for both variants.
    local bounds = { 1, 2, 4, 8, 16, 32, 64, 128 }
    for _, variant in ipairs({ "adaptive-unbalanced", "adaptive" }) do
        mode = variant
        levelMaps = {}
        local maps = {}
        local totalLeaves = 0
        for _, tile in ipairs(ordered) do
            maps[tile] = buildLevels(tile)
        end
        local buckets, sides, worst = {}, 0, 0
        for index = 1, #bounds do
            buckets[index] = 0
        end
        for _, tile in ipairs(ordered) do
            local map = maps[tile]
            for cellZ = 0, CELLS - 1 do
                for cellX = 0, CELLS - 1 do
                    local size = SIZES[byte(map, cellZ * CELLS + cellX + 1)]
                    if cellX % size == 0 and cellZ % size == 0 then
                        totalLeaves = totalLeaves + 1
                        for side = 1, 4 do
                            local other, otherMap, fixed, sweepStart = tile, map, nil, nil
                            local horizontal = side <= 2 -- sides 1-2 are along Z at X edges; 3-4 along X at Z edges
                            local coordinate = (side == 1 or side == 3) and -1 or size
                            local base = horizontal and cellX or cellZ
                            local nextCoordinate = base + coordinate
                            local wrapped = nextCoordinate
                            if nextCoordinate >= CELLS or nextCoordinate < 0 then
                                local tileY, tileX = tile.tileY, tile.tileX
                                if horizontal then
                                    tileY = tileY + (nextCoordinate >= CELLS and -1 or 1)
                                else
                                    tileX = tileX + (nextCoordinate >= CELLS and -1 or 1)
                                end
                                other = mapTiles[tileY .. "_" .. tileX]
                                otherMap = other and maps[other]
                                wrapped = nextCoordinate >= CELLS and 0 or CELLS - 1
                            end
                            if otherMap then
                                local count = 0
                                local start = horizontal and cellZ or cellX
                                local k = start
                                while k < start + size do
                                    local lookup = horizontal and (k * CELLS + wrapped) or (wrapped * CELLS + k)
                                    local otherSize = SIZES[byte(otherMap, lookup + 1)]
                                    k = (k - k % otherSize) + otherSize
                                    count = count + 1
                                end
                                sides = sides + 1
                                worst = max(worst, count)
                                for bucket = 1, #bounds do
                                    if count <= bounds[bucket] then
                                        buckets[bucket] = buckets[bucket] + 1
                                        break
                                    end
                                end
                            end
                        end
                    end
                end
            end
        end
        print(format("%s: %d leaves, %d leaf sides with a neighbor, worst case %d neighbors on one side", variant, totalLeaves, sides, worst))
        local previous = 0
        for bucket = 1, #bounds do
            print(format("  %3s%s neighbors: %9d sides (%.4f%%)", previous + 1 == bounds[bucket] and "" or (previous + 1) .. "-", bounds[bucket], buckets[bucket],
                100 * buckets[bucket] / max(1, sides)))
            previous = bounds[bucket]
        end
    end
    return
end

local originTile = assert(mapTiles[floor(32 - origin.worldY / TILE_SIZE) .. "_" .. floor(32 - origin.worldX / TILE_SIZE)])
local goalTile = assert(mapTiles[floor(32 - destination.worldY / TILE_SIZE) .. "_" .. floor(32 - destination.worldX / TILE_SIZE)])
local startNode = node(originTile, locate(originTile, origin))
local goalNode = node(goalTile, locate(goalTile, destination))

collectgarbage("collect")
local initialMemory = collectgarbage("count")
local peakMemory = initialMemory
buildSeconds = 0
local startTime = clock()

local scores, previous, closed = { [startNode] = 0 }, {}, {}
local heap = { scores = {} }
push(heap, startNode, 0)
local expanded = 0
while #heap > 0 do
    local current = pop(heap)
    if not closed[current] then
        closed[current] = true
        if current == goalNode then
            break
        end
        expanded = expanded + 1
        if expanded % 300 == 0 then
            peakMemory = max(peakMemory, collectgarbage("count"))
        end
        local tile, id = decode(current)
        local x, y
        if current == startNode then
            x, y = origin.worldX, origin.worldY
        else
            x, y = centroid(tile, id)
        end
        visit(tile, id, function(other, otherID, edgeX, edgeY)
            local nextNode = node(other, otherID)
            if not closed[nextNode] then
                local nextX, nextY
                if nextNode == goalNode then
                    nextX, nextY = destination.worldX, destination.worldY
                else
                    nextX, nextY = centroid(other, otherID)
                end
                local dx1, dy1 = edgeX - x, edgeY - y
                local dx2, dy2 = nextX - edgeX, nextY - edgeY
                if allowed(tile, id, dx1, dy1) and allowed(other, otherID, dx2, dy2) then
                    local candidate = scores[current] + sqrt(dx1 * dx1 + dy1 * dy1) + sqrt(dx2 * dx2 + dy2 * dy2)
                    if not scores[nextNode] or candidate < scores[nextNode] then
                        scores[nextNode] = candidate
                        previous[nextNode] = { node = current, x = edgeX, y = edgeY }
                        push(heap, nextNode, candidate + distance(nextX, nextY, destination.worldX, destination.worldY))
                    end
                end
            end
        end)
    end
end
assert(closed[goalNode], "no route found")

local points = { { worldX = destination.worldX, worldY = destination.worldY } }
local cursor = goalNode
while cursor ~= startNode do
    local step = assert(previous[cursor])
    points[#points + 1] = { worldX = step.x, worldY = step.y }
    cursor = step.node
    if cursor ~= startNode then
        local tile, id = decode(cursor)
        local x, y = centroid(tile, id)
        points[#points + 1] = { worldX = x, worldY = y }
    end
end
points[#points + 1] = origin
local routeLength = length(points)
assert(abs(routeLength - scores[goalNode]) < max(0.000001, scores[goalNode] * 1e-12), "reconstructed route cost mismatch")

local querySeconds = clock() - startTime - buildSeconds
peakMemory = max(peakMemory, collectgarbage("count"))
collectgarbage("collect")
local retainedMemory = collectgarbage("count") - initialMemory
-- Independent validity check: walk the route on the original fine triangles and apply the engine's directional rule.
local getContaining = upvalue(core, "FindContainingTerrainTriangle")
local isDirectionAllowed = upvalue(core, "IsFindPathDirectionAllowed")
local sampled, violations, uncovered = 0, 0, 0
for index = 1, #points - 1 do
    local from, to = points[index + 1], points[index]
    local dx, dy = to.worldX - from.worldX, to.worldY - from.worldY
    local segment = sqrt(dx * dx + dy * dy)
    local sampleCount = ceil(segment)
    for sample = 0, sampleCount - 1 do
        local t = (sample + 0.5) / sampleCount
        local position = { worldX = from.worldX + dx * t, worldY = from.worldY + dy * t }
        local tile = mapTiles[floor(32 - position.worldY / TILE_SIZE) .. "_" .. floor(32 - position.worldX / TILE_SIZE)]
        local id = tile and getContaining(tile, position)
        sampled = sampled + 1
        if not id then
            uncovered = uncovered + 1
            print(format("  uncovered sample at worldX=%.4f worldY=%.4f (segment %d of %d, tile %s)", position.worldX, position.worldY, index, #points - 1,
                tile and (tile.tileY .. "_" .. tile.tileX) or "none"))
        elseif isDirectionAllowed(tile, id, dx, dy) ~= true then
            violations = violations + 1
        end
    end
end
print(format("%s: %.3f s query; %.3f yd; %d points; %d triangles expanded", mode, querySeconds, routeLength, #points, expanded))
print(format("  fine-mesh validity walk: %d samples, %d directional violations, %d uncovered", sampled, violations, uncovered))
print(format("  retained Lua heap %.1f MiB (query state, caches, %d level maps); sampled peak +%.1f MiB; builder time %.1f s excluded",
    retainedMemory / 1024, builtTiles, (peakMemory - initialMemory) / 1024, buildSeconds))
print(format("  %d tiles touched: %.0f leaf cells/tile; %.0f height samples/tile needed (fine 33025)",
    builtTiles, leafTotal / builtTiles, sampleTotal / builtTiles))
print(format("  sparse storage estimate per tile: %.1f KiB (samples %.1f KiB + 8 KiB packed level map) vs 64.5 KiB fine",
    (sampleTotal / builtTiles * 2) / 1024 + 8, (sampleTotal / builtTiles * 2) / 1024))

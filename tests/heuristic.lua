local library = {}
LibStub = { NewLibrary = function() return library end }
C_Map = {}
SlashCmdList = {}
assert(loadfile("LibNavMesh.lua"))("LibNavMesh")

local function upvalue(fn, wanted)
    for index = 1, math.huge do
        local name, value = debug.getupvalue(fn, index)
        if not name then
            break
        end
        if name == wanted then
            return value
        end
    end
    error("missing upvalue: " .. wanted)
end

local core = upvalue(library.FindPath, "FindPathCore")
local estimate = upvalue(core, "GetFindPathTopologyHeuristic")
local pushHeap = upvalue(core, "PushFindPathHeap")
local popHeap = upvalue(core, "PopFindPathHeap")
local heap = { scores = {} }
for node, score in ipairs({ 5, 2, 2, 5, 1, 1, 2, 2, 3, 1, 3, 1 }) do
    pushHeap(heap, node, score)
end
for _, expected in ipairs({ 5, 10, 6, 12, 3, 8, 2, 7, 9, 11, 1, 4 }) do
    assert(popHeap(heap) == expected)
end
assert(popHeap(heap) == nil)

local patterns = {
    { { 1, 1 }, { 2, 0 }, { 2, 2 } },
    { { 0, 2 }, { 1, 1 }, { 2, 2 } },
    { { 0, 0 }, { 0, 2 }, { 1, 1 } },
    { { 0, 0 }, { 1, 1 }, { 2, 0 } },
}
local step = (533 + 1 / 3) / 256
local tiles = {}
for _, coords in ipairs({ { 31, 31 }, { 30, 31 }, { 32, 31 }, { 31, 30 }, { 31, 32 } }) do
    local y, x = coords[1], coords[2]
    tiles[y .. "_" .. x] = {
        tileY = y,
        tileX = x,
        originX = (31 - y) * 256 * step + (y == 30 and 0.4 * step or 0),
        originZ = (31 - x) * 256 * step + (x == 30 and -0.3 * step or 0),
        gridStep = step + (y == 32 and -0.000001 or 0.0000009),
    }
end

local function triangleID(kind, x, z)
    return kind * 16384 + z * 128 + x
end

local function vertices(kind, x, z)
    local result = {}
    for index, vertex in ipairs(patterns[kind + 1]) do
        result[index] = { 2 * x + vertex[1], 2 * z + vertex[2] }
    end
    return result
end

local function worldPoint(tile, x, z)
    return tile.originZ + z * tile.gridStep, tile.originX + x * tile.gridStep
end

local function centroid(tile, kind, x, z)
    local points = vertices(kind, x, z)
    return worldPoint(tile, (points[1][1] + points[2][1] + points[3][1]) / 3, (points[1][2] + points[2][2] + points[3][2]) / 3)
end

local function distance(ax, ay, bx, by)
    return math.sqrt((ax - bx) ^ 2 + (ay - by) ^ 2)
end

local function samePoint(a, b)
    return a[1] == b[1] and a[2] == b[2]
end

local function sharedEdge(first, second)
    for i = 1, 3 do
        local a, b = first[i], first[i % 3 + 1]
        for j = 1, 3 do
            local c, d = second[j], second[j % 3 + 1]
            if (samePoint(a, c) and samePoint(b, d)) or (samePoint(a, d) and samePoint(b, c)) then
                return a, b
            end
        end
    end
end

local checked = 0
for _, tile in pairs(tiles) do
    for _, cellX in ipairs({ 0, 1, 63, 126, 127 }) do
        for _, cellZ in ipairs({ 0, 1, 63, 126, 127 }) do
            for kind = 0, 3 do
                local globalX, globalZ = -tile.tileY * 128 + cellX, -tile.tileX * 128 + cellZ
                local first = vertices(kind, globalX, globalZ)
                local firstX, firstY = centroid(tile, kind, cellX, cellZ)
                for deltaX = -1, 1 do
                    for deltaZ = -1, 1 do
                        local neighborGlobalX, neighborGlobalZ = globalX + deltaX, globalZ + deltaZ
                        local tileY, tileX = -math.floor(neighborGlobalX / 128), -math.floor(neighborGlobalZ / 128)
                        local neighborTile = tiles[tileY .. "_" .. tileX]
                        if neighborTile then
                            local neighborX, neighborZ = neighborGlobalX + tileY * 128, neighborGlobalZ + tileX * 128
                            for neighborKind = 0, 3 do
                                if deltaX ~= 0 or deltaZ ~= 0 or kind ~= neighborKind then
                                    local a, b = sharedEdge(first, vertices(neighborKind, neighborGlobalX, neighborGlobalZ))
                                    if a then
                                        local edgeX, edgeY = worldPoint(tile,
                                            (a[1] + b[1]) / 2 + tile.tileY * 256,
                                            (a[2] + b[2]) / 2 + tile.tileX * 256)
                                        local secondX, secondY = centroid(neighborTile, neighborKind, neighborX, neighborZ)
                                        local edgeCost = distance(firstX, firstY, edgeX, edgeY) + distance(edgeX, edgeY, secondX, secondY)
                                        for _, goal in ipairs({
                                            { tileY = 31, tileX = 31, cellX = 0, cellZ = 127, triangleType = 0, centroidOffset = 0 },
                                            { tileY = 30, tileX = 31, cellX = 127, cellZ = 0, triangleType = 3, centroidOffset = step },
                                            { tileY = tileY, tileX = tileX, cellX = neighborX, cellZ = neighborZ,
                                                triangleType = neighborKind, centroidOffset = 0 },
                                        }) do
                                            local firstBound = math.max(0, estimate(tile, triangleID(kind, cellX, cellZ), goal))
                                            local secondBound = math.max(0, estimate(neighborTile, triangleID(neighborKind, neighborX, neighborZ), goal))
                                            assert(firstBound <= edgeCost + secondBound + 0.0000001)
                                            checked = checked + 1
                                        end

                                        local goalVertices = vertices(neighborKind, neighborX, neighborZ)
                                        local goalX, goalY = worldPoint(neighborTile,
                                            0.8 * goalVertices[1][1] + 0.1 * goalVertices[2][1] + 0.1 * goalVertices[3][1],
                                            0.8 * goalVertices[1][2] + 0.1 * goalVertices[2][2] + 0.1 * goalVertices[3][2])
                                        local goal = {
                                            tileY = tileY, tileX = tileX, cellX = neighborX, cellZ = neighborZ,
                                            triangleType = neighborKind, centroidOffset = distance(secondX, secondY, goalX, goalY),
                                        }
                                        local bound = math.max(0, estimate(tile, triangleID(kind, cellX, cellZ), goal))
                                        local goalCost = distance(firstX, firstY, edgeX, edgeY) + distance(edgeX, edgeY, goalX, goalY)
                                        assert(bound <= goalCost + 0.0000001)
                                    end
                                end
                            end
                        end
                    end
                end
            end
        end
    end
end
assert(checked > 1000)

local function tile(tileY, originX)
    return {
        schemaVersion = 1, sourceProduct = "test", sourceBuild = "test", mapID = 20,
        tileY = tileY, tileX = 31, gridSide = 257, triangleSlots = 65536, triangleCount = 65536,
        originX = originX, originZ = 0, gridStep = step, heightMinimum = 0, heightScale = 1,
        maxGridError = 0, heightSamples = string.rep("\0", 66050),
    }
end
assert(library.RegisterTile(tile(31, 0)))
assert(library.RegisterTile(tile(30, 2 ^ 21)))
for index = 1, math.huge do
    local name = debug.getupvalue(core, index)
    assert(name, "missing heuristic upvalue")
    if name == "GetFindPathTopologyHeuristic" then
        debug.setupvalue(core, index, function() error("unsafe topology bound used") end)
        local origin = { mapID = 20, worldX = 11 * step, worldY = 11 * step }
        local destination = { mapID = 20, worldX = 15 * step, worldY = 15 * step }
        assert(library.FindPath(origin, destination))
        debug.setupvalue(core, index, estimate)
        break
    end
end
print("heuristic consistency tests passed: " .. checked .. " transitions")

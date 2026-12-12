-- Benchmark the adaptive layout through LibNavMesh's production pathfinder.
-- usage: lua tools\benchmark_adaptive_runtime.lua <data-dir> <adaptive|flat> [originX originY goalX goalY]
-- adaptive uses the compiled cluster graph; flat drops it to measure the whole-map portal search fallback.
local abs = math.abs
local assert = assert
local byte = string.byte
local clock = os.clock
local collectgarbage = collectgarbage
local ceil = math.ceil
local create = coroutine.create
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
local resume = coroutine.resume
local sqrt = math.sqrt
local status = coroutine.status
local tonumber = tonumber
local tostring = tostring

local dataDirectory = assert(arg[1], "usage: benchmark_adaptive_runtime.lua <data-dir> <adaptive|flat> [coordinates]")
local mode = assert(arg[2], "expected adaptive or flat mode")
assert(mode == "adaptive" or mode == "flat", "mode must be adaptive or flat")
local coordinateStart = 3
local origin = { mapID = 0, worldX = tonumber(arg[coordinateStart]) or -9143.166, worldY = tonumber(arg[coordinateStart + 1]) or 376.158 }
local destination = {
    mapID = 0,
    worldX = tonumber(arg[coordinateStart + 2]) or -7952.633,
    worldY = tonumber(arg[coordinateStart + 3]) or -1139.558,
}
local FINE_VALIDATION_STEP = 0.25
local SEAM_NUDGES = { { 0.005, 0.005 }, { 0.005, -0.005 }, { -0.005, 0.005 }, { -0.005, -0.005 } } -- Diagonal offsets that clear any seam gap or corner on every side.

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
local compiledTiles = upvalue(library.RegisterTile, "compiledTiles")
local adaptiveLayouts = upvalue(library.RegisterTile, "adaptiveLevelMaps")
local registerTile = library.RegisterTile
if mode == "flat" then
    library.RegisterTile = function(tile)
        tile.clusterGraph = nil
        return registerTile(tile)
    end
end
local cost = library.PathCost.PLANAR_DISTANCE
local loaded, layouts, loadStarted = 0, 0, clock()
for line in lines(dataDirectory .. "\\tiles.xml") do
    local filename = line:match('file="(tile_%d+_%d+%.lua)"')
    if filename then
        assert(loadfile(dataDirectory .. "\\" .. filename))()
        loaded = loaded + 1
    end
end
assert(loaded > 0 and compiledTiles[origin.mapID], "no map tiles loaded")
for _, tile in pairs(compiledTiles[origin.mapID]) do
    if adaptiveLayouts[tile] then
        layouts = layouts + 1
    end
end
assert(layouts == loaded, "the benchmark requires a compiled layout for every tile")
local loadSeconds = clock() - loadStarted
collectgarbage("collect")
local registeredMemory = collectgarbage("count")

local function routeLength(points)
    local total = 0
    for index = 2, #points do
        local dx = points[index].worldX - points[index - 1].worldX
        local dy = points[index].worldY - points[index - 1].worldY
        total = total + sqrt(dx * dx + dy * dy)
    end
    return total
end

collectgarbage("collect")
local initialMemory = collectgarbage("count")
local peakMemory = initialMemory
local expanded = 0
local queryStarted = clock()
local thread = create(function()
    return core(origin, destination, cost, true, true)
end)
local path
while status(thread) ~= "dead" do
    local ok, value, errorCode, errorMessage = resume(thread)
    assert(ok, tostring(value))
    peakMemory = max(peakMemory, collectgarbage("count"))
    if status(thread) == "dead" then
        assert(value, tostring(errorCode) .. ": " .. tostring(errorMessage))
        path = value
    else
        expanded = value
    end
end
thread = nil
collectgarbage("collect")
local retainedMemory = collectgarbage("count")
local points = assert(library.GetPathWaypoints(path))
print(format("%s route: %.3f yd; %d points; %d expanded; query %.3f s",
    mode, routeLength(points), #points, expanded, clock() - queryStarted))
print(format("  tiles %.3f s / %.1f MiB; query retained +%.1f MiB; sampled peak +%.1f MiB",
    loadSeconds, registeredMemory / 1024, (retainedMemory - initialMemory) / 1024, (peakMemory - initialMemory) / 1024))

do
    local getContaining = upvalue(core, "FindContainingTerrainTriangle")
    local isDirectionAllowed = upvalue(upvalue(upvalue(core, "IsSegmentWalkable"), "IsSegmentInteriorWalkable"), "IsFindPathDirectionAllowed")
    local getGradient = upvalue(isDirectionAllowed, "GetFindPathTriangleGradient")
    local centroidCache = upvalue(upvalue(getContaining, "GetFindPathTriangleCentroid"), "findPathCentroidCache")
    local gradientCache = upvalue(getGradient, "findPathGradientCache")
    local savedLayouts = {}
    for _, tile in pairs(compiledTiles[origin.mapID]) do
        savedLayouts[tile] = adaptiveLayouts[tile]
        adaptiveLayouts[tile] = nil
        centroidCache[tile], gradientCache[tile] = nil, nil
    end
    local checked, violations, uncovered = 0, 0, 0
    for index = 2, #points do
        local from, to = points[index - 1], points[index]
        local dx, dy = to.worldX - from.worldX, to.worldY - from.worldY
        local segment = sqrt(dx * dx + dy * dy)
        local sampleCount = ceil(segment / FINE_VALIDATION_STEP)
        for sample = 0, sampleCount - 1 do
            local t = (sample + 0.5) / sampleCount
            local position = { worldX = from.worldX + dx * t, worldY = from.worldY + dy * t }
            local tileY = floor(32 - position.worldY / (533 + 1 / 3))
            local tileX = floor(32 - position.worldX / (533 + 1 / 3))
            local tile = compiledTiles[origin.mapID][tileY .. "_" .. tileX]
            local triangleID = tile and getContaining(tile, position)
            -- A single point on a cell corner touches triangles the route only passes through, so its triangle choice is ambiguous.
            local atCorner = false
            if tile then
                local halfX = (position.worldY - tile.originX) / tile.gridStep / 2
                local halfZ = (position.worldX - tile.originZ) / tile.gridStep / 2
                atCorner = abs(halfX - floor(halfX + 0.5)) < 0.000001 and abs(halfZ - floor(halfZ + 0.5)) < 0.000001
            end
            checked = checked + 1
            if atCorner then
                checked = checked - 1
            elseif not triangleID then
                -- Tile origins are up to 0.0013 yd off the 533⅓ yd grid, so a sample on a seam can fall a hair outside its tile;
                -- such a sample counts only when every point 0.005 yd away diagonally is present and allowed.
                local seamCovered = true
                for _, nudge in ipairs(SEAM_NUDGES) do
                    local nudged = { worldX = position.worldX + nudge[1], worldY = position.worldY + nudge[2] }
                    local nudgedTile = compiledTiles[origin.mapID][floor(32 - nudged.worldY / (533 + 1 / 3)) .. "_" .. floor(32 - nudged.worldX / (533 + 1 / 3))]
                    local nudgedID = nudgedTile and getContaining(nudgedTile, nudged)
                    if not nudgedID or isDirectionAllowed(nudgedTile, nudgedID, dx, dy) ~= true then
                        seamCovered = false
                    end
                end
                if not seamCovered then
                    uncovered = uncovered + 1
                end
            elseif isDirectionAllowed(tile, triangleID, dx, dy) ~= true then
                violations = violations + 1
                if violations == 1 then
                    local gradientX, gradientZ = getGradient(tile, triangleID)
                    print(format("  first violation at worldX=%.3f worldY=%.3f, tile %s, triangle %d, gradient=(%.3f, %.3f), direction=(%.3f, %.3f), segment %d sample %d",
                        position.worldX, position.worldY, tile.tileY .. "_" .. tile.tileX, triangleID, gradientX, gradientZ, dx, dy, index, sample))
                    print(format("    segment endpoints (%.3f, %.3f) -> (%.3f, %.3f)",
                        from.worldX, from.worldY, to.worldX, to.worldY))
                    for pointIndex = max(1, index - 2), min(#points, index + 1) do
                        print(format("      route[%d] = (%.3f, %.3f)", pointIndex, points[pointIndex].worldX, points[pointIndex].worldY))
                    end
                    local gridX = (position.worldY - tile.originX) / tile.gridStep
                    local gridZ = (position.worldX - tile.originZ) / tile.gridStep
                    local cellX, cellZ = floor(gridX / 2), floor(gridZ / 2)
                    local cellIndex = cellZ * 128 + cellX
                    local packedLevel = byte(savedLayouts[tile], floor(cellIndex / 2) + 1)
                    local level = cellIndex % 2 == 0 and packedLevel % 16 or floor(packedLevel / 16)
                    print(format("    fine grid=(%.3f, %.3f), adaptive level %d", gridX, gridZ, level))
                end
            end
        end
    end
    print(format("  fine-mesh validation: %d samples; %d blocked-direction violations; %d uncovered",
        checked, violations, uncovered))
    assert(violations == 0 and uncovered == 0, "adaptive route failed fine-mesh validation")
end

local longest, longestIndex = 0, 0
for index = 2, #points do
    local dx = points[index].worldX - points[index - 1].worldX
    local dy = points[index].worldY - points[index - 1].worldY
    local segment = sqrt(dx * dx + dy * dy)
    if segment > longest then
        longest, longestIndex = segment, index
    end
end
print(format("  longest waypoint segment %.3f yd at %d: (%.3f, %.3f) -> (%.3f, %.3f)",
    longest, longestIndex,
    points[longestIndex - 1].worldX, points[longestIndex - 1].worldY,
    points[longestIndex].worldX, points[longestIndex].worldY))

-- Benchmark LibNavMesh's production pathfinder on compiled tiles and validate the route against the fine mesh.
-- usage: lua tools\benchmarks\route.lua <data-dir> [originX originY goalX goalY] [--flat] [--obstacles <debug-dir>]
-- The search uses the compiled cluster graph; --flat drops it to search the whole map's portals, which gives the best portal route.
-- --obstacles names a navmesh_compile --debug directory; each validation sample is then also checked against the
-- compiler's blocked-sample bitmaps, and samples a player could not stand on are reported as obstacle violations.
local abs = math.abs
local assert = assert
local byte = string.byte
local clock = os.clock
local collectgarbage = collectgarbage
local ceil = math.ceil
local create = coroutine.create
local dofile = dofile
local error = error
local floor = math.floor
local format = string.format
local getupvalue = debug.getupvalue
local huge = math.huge
local ipairs = ipairs
local lines = io.lines
local loadfile = loadfile
local open = io.open
local max = math.max
local min = math.min
local pairs = pairs
local print = print
local resume = coroutine.resume
local sqrt = math.sqrt
local status = coroutine.status
local tonumber = tonumber
local tostring = tostring

local arguments, flat, obstacleDirectory = {}, false, nil
do
    local index = 1
    while arg[index] do
        if arg[index] == "--obstacles" then
            obstacleDirectory = assert(arg[index + 1], "--obstacles expects a directory")
            index = index + 2
        elseif arg[index] == "--flat" then
            flat = true
            index = index + 1
        else
            arguments[#arguments + 1] = arg[index]
            index = index + 1
        end
    end
end
local dataDirectory = assert(arguments[1], "usage: route.lua <data-dir> [coordinates] [--flat] [--obstacles <debug-dir>]")
local coordinateStart = 2
local origin = { mapID = 0, worldX = tonumber(arguments[coordinateStart]) or -9143.166, worldY = tonumber(arguments[coordinateStart + 1]) or 376.158 }
local destination = {
    mapID = 0,
    worldX = tonumber(arguments[coordinateStart + 2]) or -7952.633,
    worldY = tonumber(arguments[coordinateStart + 3]) or -1139.558,
}
local FINE_VALIDATION_STEP = 0.25
local SEAM_NUDGES = { { 0.005, 0.005 }, { 0.005, -0.005 }, { -0.005, 0.005 }, { -0.005, -0.005 } } -- Diagonal offsets that clear any seam gap or corner on every side.

local support = dofile(arg[0]:match("^(.-)[^/\\]*$") .. "../../tests/support.lua")
local library = support.loadLibrary()
local upvalue = support.upvalue

local core = upvalue(library.FindPath, "FindPathCore")
local compiledTiles = upvalue(library.RegisterTile, "compiledTiles")
local registerTile = library.RegisterTile
if flat then
    library.RegisterTile = function(tile)
        tile.clusterGraph, tile.clusterPaths = nil, nil
        return registerTile(tile)
    end
end
local loadStarted = clock()
local loaded = support.loadMapData(dataDirectory)
assert(loaded > 0 and compiledTiles[origin.mapID], "no map tiles loaded")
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

-- Slides of the found route, by the position of their mouth: they cross steep ground, so the validation skips them.
local slideLandings = {}
local surface = upvalue(core, "Surface")
local buildRoute = surface.BuildRoute
surface.BuildRoute = function(...)
    local route = buildRoute(...)
    for _, routePoint in ipairs(route) do
        if routePoint.slideTo then
            slideLandings[routePoint.worldX .. " " .. routePoint.worldY] = routePoint.slideTo
        end
    end
    return route
end

collectgarbage("collect")
local initialMemory = collectgarbage("count")
local peakMemory = initialMemory
local expanded = 0
local queryStarted = clock()
local thread = create(function()
    return core(origin, destination, nil, true, true)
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
    flat and "flat" or "hierarchical", routeLength(points), #points, expanded, clock() - queryStarted))
print(format("  travel time %.1f s; longest deep water stretch %.1f s", library.GetPathTime(path)))
print(format("  tiles %.3f s / %.1f MiB; query retained +%.1f MiB; sampled peak +%.1f MiB",
    loadSeconds, registeredMemory / 1024, (retainedMemory - initialMemory) / 1024, (peakMemory - initialMemory) / 1024))

do
    local findContainingTerrainTriangle = upvalue(upvalue(core, "LocateEndpoint"), "FindContainingTerrainTriangle")
    local getAdaptiveCell = upvalue(findContainingTerrainTriangle, "GetAdaptiveCell")
    local getLeafCode = upvalue(findContainingTerrainTriangle, "GetLeafCode")
    local gridStep = (533 + 1 / 3) / 256
    -- The fine triangle under a point, and whether it can be walked: merged cells are walkable by the compiler's merge rule, and fine
    -- triangles follow their codes. Nil when the point is off the tile, or on a
    -- cell diagonal, where it touches two triangles and the choice is ambiguous.
    local function fineTriangleAllows(tile, position)
        local gridX = (position.worldY - tile.originX) / gridStep
        local gridZ = (position.worldX - tile.originZ) / gridStep
        if gridX < 0 or gridX >= 256 or gridZ < 0 or gridZ >= 256 then
            return nil
        end
        local cellX, cellZ = floor(gridX / 2), floor(gridZ / 2)
        local x, z = gridX - cellX * 2 - 1, gridZ - cellZ * 2 - 1
        if abs(abs(x) - abs(z)) < 0.000001 then
            return nil
        end
        local triangleType = x > abs(z) and 0 or z > abs(x) and 1 or -x > abs(z) and 2 or 3
        local triangleID = triangleType * 16384 + cellZ * 128 + cellX
        local level = getAdaptiveCell(tile, cellX, cellZ)
        if level > 0 then
            return true, triangleID, level
        end
        local code = getLeafCode(tile, triangleID)
        return code ~= nil and code > 0, triangleID, level
    end
    -- Whether a layer piece of the sample's cell holds the point: a route may cross absent ground on a bridge or floor.
    local function layerHolds(tile, position)
        local sampleX = floor((position.worldY - tile.originX) / gridStep * 8)
        local sampleZ = floor((position.worldX - tile.originZ) / gridStep * 8)
        if sampleX < 0 or sampleX >= 2048 or sampleZ < 0 or sampleZ >= 2048 then
            return false
        end
        local cellX, cellZ = floor(sampleX / 16), floor(sampleZ / 16)
        local _, layerNumber = surface.GetCellSurface(tile, cellX, cellZ)
        if layerNumber == 0 then
            return false
        end
        local firstPiece, pieceCount = surface.ReadLayerCell(tile, layerNumber)
        for piece = firstPiece, firstPiece + pieceCount - 1 do
            if surface.PieceHas(tile, piece, sampleZ % 16 * 16 + sampleX % 16) then
                return true
            end
        end
        return false
    end
    local function tileAt(position)
        return compiledTiles[origin.mapID][floor(32 - position.worldY / (533 + 1 / 3)) .. "_" .. floor(32 - position.worldX / (533 + 1 / 3))]
    end
    -- Blocked-sample bitmaps by tile key, false when a tile has none: a header line, then one bit per sample, row-major by Z.
    local bitmaps = {}
    local function isBlocked(position)
        local key = floor(32 - position.worldY / (533 + 1 / 3)) .. "_" .. floor(32 - position.worldX / (533 + 1 / 3))
        local bitmap = bitmaps[key]
        if bitmap == nil then
            bitmap = false
            local file = open(obstacleDirectory .. "\\blocked_" .. key .. ".bin", "rb")
            if file then
                local header = file:read("*l")
                local originX, originZ, step, side = header:match("^LNMBLOCKED 1 (%S+) (%S+) (%S+) (%d+)$")
                bitmap = { originX = tonumber(originX), originZ = tonumber(originZ), step = tonumber(step), side = tonumber(side), bits = file:read("*a") }
                file:close()
            end
            bitmaps[key] = bitmap
        end
        if not bitmap then
            return false
        end
        local sampleX = floor((position.worldY - bitmap.originX) / bitmap.step)
        local sampleZ = floor((position.worldX - bitmap.originZ) / bitmap.step)
        if sampleX < 0 or sampleX >= bitmap.side or sampleZ < 0 or sampleZ >= bitmap.side then
            return false
        end
        local sample = sampleZ * bitmap.side + sampleX
        local value = byte(bitmap.bits, floor(sample / 8) + 1)
        return floor(value / 2 ^ (sample % 8)) % 2 == 1
    end

    local checked, violations, uncovered, blocked, layered, slides = 0, 0, 0, 0, 0, 0
    local blockedRuns, blockedRun, longestBlockedRun = 0, 0, 0 -- Runs of consecutive blocked samples: one per obstacle crossed or grazed.
    for index = 2, #points do
        local from, to = points[index - 1], points[index]
        local dx, dy = to.worldX - from.worldX, to.worldY - from.worldY
        local segment = sqrt(dx * dx + dy * dy)
        local sampleCount = ceil(segment / FINE_VALIDATION_STEP)
        local landing = slideLandings[from.worldX .. " " .. from.worldY]
        if landing and landing.worldX == to.worldX and landing.worldY == to.worldY then
            slides, sampleCount = slides + 1, 0
        end
        for sample = 0, sampleCount - 1 do
            local t = (sample + 0.5) / sampleCount
            local position = { worldX = from.worldX + dx * t, worldY = from.worldY + dy * t }
            local tile = tileAt(position)
            local allowed, triangleID, level
            if tile then
                allowed, triangleID, level = fineTriangleAllows(tile, position)
                if allowed ~= true and layerHolds(tile, position) then
                    allowed = true
                    layered = layered + 1
                end
            end
            checked = checked + 1
            if obstacleDirectory and isBlocked(position) then
                blocked = blocked + 1
                blockedRun = blockedRun + 1
                if blockedRun == 1 then
                    blockedRuns = blockedRuns + 1
                end
                longestBlockedRun = max(longestBlockedRun, blockedRun)
                if blocked == 1 then
                    print(format("  first obstacle violation at worldX=%.3f worldY=%.3f, segment %d", position.worldX, position.worldY, index))
                end
            else
                blockedRun = 0
            end
            if tile and allowed == nil and triangleID == nil then
                -- Off this tile's grid, handled below; or on a diagonal, which is ambiguous.
                local gridX = (position.worldY - tile.originX) / gridStep
                local gridZ = (position.worldX - tile.originZ) / gridStep
                if gridX >= 0 and gridX < 256 and gridZ >= 0 and gridZ < 256 then
                    checked = checked - 1
                    allowed = true
                end
            end
            if allowed == nil then
                -- Tile origins are up to 0.0013 yd off the 533⅓ yd grid, so a sample on a seam can fall a hair outside its tile;
                -- such a sample counts only when every point 0.005 yd away diagonally is present and allowed.
                local seamCovered = true
                for _, nudge in ipairs(SEAM_NUDGES) do
                    local nudged = { worldX = position.worldX + nudge[1], worldY = position.worldY + nudge[2] }
                    local nudgedTile = tileAt(nudged)
                    if not nudgedTile or fineTriangleAllows(nudgedTile, nudged) ~= true then
                        seamCovered = false
                    end
                end
                if not seamCovered then
                    uncovered = uncovered + 1
                end
            elseif not allowed then
                violations = violations + 1
                if violations == 1 then
                    print(format("  first violation at worldX=%.3f worldY=%.3f, tile %s, triangle %d, level %d, direction=(%.3f, %.3f), segment %d sample %d",
                        position.worldX, position.worldY, tile.tileY .. "_" .. tile.tileX, triangleID, level, dx, dy, index, sample))
                    print(format("    segment endpoints (%.3f, %.3f) -> (%.3f, %.3f)",
                        from.worldX, from.worldY, to.worldX, to.worldY))
                    for pointIndex = max(1, index - 2), min(#points, index + 1) do
                        print(format("      route[%d] = (%.3f, %.3f)", pointIndex, points[pointIndex].worldX, points[pointIndex].worldY))
                    end
                end
            end
        end
    end
    print(format("  fine-mesh validation: %d samples; %d blocked-direction violations; %d uncovered; %d off the ground on a layer; %d slides",
        checked, violations, uncovered, layered, slides))
    if obstacleDirectory then
        print(format("  obstacle validation: %d of %d samples blocked (%.2f yd) in %d runs, longest %.2f yd", blocked, checked,
            blocked * FINE_VALIDATION_STEP, blockedRuns, longestBlockedRun * FINE_VALIDATION_STEP))
    end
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

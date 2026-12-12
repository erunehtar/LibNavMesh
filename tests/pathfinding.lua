local support = dofile(arg[0]:match("^(.-)[^/\\]*$") .. "support.lua")
local clock = 0
debugprofilestop = function()
    clock = clock + 5
    return clock
end
local update
-- The library aliases CreateFrame when it loads, so define the stub first.
CreateFrame = function()
    return { SetScript = function(_, _, handler) update = handler end }
end
local library = support.loadLibrary()
local upvalue = support.upvalue
local gridStep = support.GRID_STEP
local heightScale = 0.0001

local function makeTile(mapID, slopeDegrees, triangleIDs, missingSample, heightAt, scale)
    local gradient = math.tan(math.rad(slopeDegrees))
    local tileHeightScale = scale or heightScale
    local heights = {}
    for gridZ = 0, 256 do
        for gridX = gridZ % 2, 256, 2 do
            local height = heightAt and heightAt(gridX, gridZ) or gradient * math.min(gridX, 2) * gridStep
            local encoded = math.floor(height / tileHeightScale + 0.5)
            if missingSample and gridX == 0 and gridZ == 0 then
                encoded = 65535
            end
            heights[#heights + 1] = string.char(encoded % 256, math.floor(encoded / 256))
        end
    end
    local mask = {}
    for index = 1, 8192 do
        mask[index] = 0
    end
    for _, triangleID in ipairs(triangleIDs) do
        local index = math.floor(triangleID / 8) + 1
        mask[index] = mask[index] + 2 ^ (triangleID % 8)
    end
    for index = 1, #mask do
        mask[index] = string.char(mask[index])
    end
    return support.flatTile({
        mapID = mapID,
        triangleCount = #triangleIDs,
        heightScale = tileHeightScale,
        heightSamples = table.concat(heights),
        trianglePresenceMask = table.concat(mask),
    })
end

local function point(mapID, gridX, gridZ)
    return { mapID = mapID, worldX = gridZ * gridStep, worldY = gridX * gridStep }
end

local function expectPath(origin, destination, expected)
    local path, errorCode, message = library.FindPath(origin, destination)
    assert((path ~= nil) == expected, tostring(errorCode) .. ": " .. tostring(message))
    if not expected then
        assert(errorCode == "NO_PATH")
    end
end

local allTriangles = { 0, 16384, 32768, 49152 }
local steep = makeTile(1, 51, allTriangles)
assert(library.RegisterTile(steep))
assert(library.RegisterTile(steep))
local left = point(1, 1 / 3, 1)
local right = point(1, 5 / 3, 1)
expectPath(left, right, false)
expectPath(right, left, true)
local downhill = assert(library.FindPath(point(1, 1.6, 1), point(1, 0.4, 1)))
local downhillWaypoints = assert(library.GetPathWaypoints(downhill))
for index = 2, #downhillWaypoints do
    assert(downhillWaypoints[index].worldY <= downhillWaypoints[index - 1].worldY)
end
expectPath(point(1, 1.4, 0.9), point(1, 1.6, 0.9), false)
expectPath(point(1, 1.6, 0.9), point(1, 1.4, 0.9), true)
expectPath(point(1, 1.6, 0.9), point(1, 1.6, 1.1), true)

assert(library.RegisterTile(makeTile(2, 49.99, allTriangles)))
expectPath(point(2, 1 / 3, 1), point(2, 5 / 3, 1), true)

local boundaryScale = math.tan(math.rad(50)) * gridStep / 10000
assert(library.RegisterTile(makeTile(8, 50, allTriangles, false, nil, boundaryScale)))
expectPath(point(8, 1 / 3, 1), point(8, 5 / 3, 1), true)

assert(library.RegisterTile(makeTile(7, 50.01, allTriangles)))
expectPath(point(7, 1 / 3, 1), point(7, 5 / 3, 1), false)
expectPath(point(7, 5 / 3, 1), point(7, 1 / 3, 1), true)

assert(library.RegisterTile(makeTile(3, 0, { 0, 32768 })))
expectPath(point(3, 1 / 3, 1), point(3, 5 / 3, 1), false)
expectPath(point(3, 1 / 3, 1), point(3, 1, 5 / 3), false)

local function openCells(mapID, wallX, wallLastZ)
    local triangles = {}
    for cellZ = 0, 9 do
        for cellX = 0, 9 do
            if not (cellX == wallX and cellZ <= wallLastZ) then
                for triangleType = 0, 3 do
                    triangles[#triangles + 1] = triangleType * 16384 + cellZ * 128 + cellX
                end
            end
        end
    end
    return makeTile(mapID, 0, triangles)
end

-- Smoothing drops waypoints on open ground but keeps the bend around missing terrain.
assert(library.RegisterTile(openCells(40, -1, -1)))
local openRoute = assert(library.GetPathWaypoints(assert(library.FindPath(point(40, 3, 3), point(40, 17, 3)))))
assert(#openRoute == 2)
assert(library.RegisterTile(openCells(41, 5, 6)))
local core = upvalue(library.FindPath, "FindPathCore")
local wallRoute = assert(library.GetPathWaypoints(assert(library.FindPath(point(41, 3, 3), point(41, 17, 3)))))
assert(#wallRoute > 2)
for index = 2, #wallRoute do
    for sample = 0, 100 do
        local fraction = sample / 100
        local gridX = (wallRoute[index - 1].worldY + fraction * (wallRoute[index].worldY - wallRoute[index - 1].worldY)) / gridStep
        local gridZ = (wallRoute[index - 1].worldX + fraction * (wallRoute[index].worldX - wallRoute[index - 1].worldX)) / gridStep
        assert(not (gridX > 10 and gridX < 12 and gridZ < 14 - 0.000001))
    end
end

local centroidOffsets = { { 5 / 3, 1 }, { 1, 5 / 3 }, { 1 / 3, 1 }, { 1, 1 / 3 } }
local function triangleID(triangleType, cellX, cellZ)
    return triangleType * 16384 + cellZ * 128 + cellX
end
local function trianglePoint(mapID, triangleType, cellX, cellZ)
    local offset = centroidOffsets[triangleType + 1]
    return point(mapID, cellX * 2 + offset[1], cellZ * 2 + offset[2])
end
for index, fixture in ipairs({
    { 0, 1, 5, 5, 1.5, 1.5 },
    { 0, 3, 5, 5, 1.5, 0.5 },
    { 1, 2, 5, 5, 0.5, 1.5 },
    { 2, 3, 5, 5, 0.5, 0.5 },
    { 0, 2, 6, 5, 2, 1 },
    { 1, 3, 5, 6, 1, 2 },
}) do
    local mapID = 30 + index
    local firstType, secondType, secondX, secondZ, edgeX, edgeZ = (unpack or table.unpack)(fixture)
    assert(library.RegisterTile(makeTile(mapID, 0, {
        triangleID(firstType, 5, 5), triangleID(secondType, secondX, secondZ),
    })))
    local first = trianglePoint(mapID, firstType, 5, 5)
    local second = trianglePoint(mapID, secondType, secondX, secondZ)
    for _, endpoints in ipairs({ { first, second }, { second, first } }) do
        local path = assert(library.FindPath(endpoints[1], endpoints[2]))
        local waypoints = assert(library.GetPathWaypoints(path))
        assert(#waypoints >= 2)
    end
end

assert(library.RegisterTile(makeTile(4, 0, { 32768 }, true)))
local path, code, message = library.FindPath(point(4, 0.3, 0.9), point(4, 0.4, 1))
assert(path == nil and code == "NO_PATH" and message:find("missing height", 1, true))

local function peak(gridX, gridZ)
    if gridX == 1 and gridZ == 1 then
        return 4
    end
    return 0
end
assert(library.RegisterTile(makeTile(6, 0, { 0, 16384 }, false, peak)))
expectPath(point(6, 1, 5 / 3), point(6, 5 / 3, 1), false)
expectPath(point(6, 5 / 3, 1), point(6, 1, 5 / 3), false)

local legacy = makeTile(5, 0, allTriangles)
legacy.trianglePresenceMask = nil
legacy.walkableMask = string.rep("\255", 8192)
assert(not library.RegisterTile(legacy))

local full = makeTile(9, 0, allTriangles)
full.triangleCount = 65536
full.trianglePresenceMask = nil
assert(library.RegisterTile(full))
expectPath(point(9, 1 / 3, 1), point(9, 5 / 3, 1), true)
local fullWithMask = makeTile(9, 0, allTriangles)
fullWithMask.triangleCount = 65536
fullWithMask.trianglePresenceMask = string.rep("\255", 8192)
assert(library.RegisterTile(fullWithMask))

local maskedFirst = makeTile(10, 0, allTriangles)
maskedFirst.triangleCount = 65536
maskedFirst.trianglePresenceMask = string.rep("\255", 8192)
assert(library.RegisterTile(maskedFirst))
local omittedSecond = makeTile(10, 0, allTriangles)
omittedSecond.triangleCount = 65536
omittedSecond.trianglePresenceMask = nil
assert(library.RegisterTile(omittedSecond))

local invalidFull = makeTile(11, 0, allTriangles)
invalidFull.triangleCount = 65536
assert(not library.RegisterTile(invalidFull))
local partialWithoutMask = makeTile(12, 0, allTriangles)
partialWithoutMask.trianglePresenceMask = nil
assert(not library.RegisterTile(partialWithoutMask))

local routeOrigin, routeDestination = point(40, 3, 3), point(40, 17, 3)
local defaultRoute = assert(library.GetPathWaypoints(assert(library.FindPath(routeOrigin, routeDestination))))
local planarRoute = assert(library.GetPathWaypoints(assert(library.FindPath(routeOrigin, routeDestination, library.PathCost.PLANAR_DISTANCE))))
assert(#defaultRoute == #planarRoute)
local invalidPath, invalidCode = library.FindPath(routeOrigin, routeDestination, "unknown")
assert(invalidPath == nil and invalidCode == "INVALID_ARGUMENT")
local invalidTypePath, invalidTypeCode = library.FindPath(routeOrigin, routeDestination, {})
assert(invalidTypePath == nil and invalidTypeCode == "INVALID_ARGUMENT")
local removedCostPath, removedCostCode = library.FindPath(routeOrigin, routeDestination, "LEAST_ASCENT")
assert(removedCostPath == nil and removedCostCode == "INVALID_ARGUMENT")
local function makeFullTile(mapID, tileY, tileX)
    local tile = makeTile(mapID, 0, allTriangles)
    tile.tileY, tile.tileX = tileY, tileX
    tile.originX = (31 - tileY) * 533 + (31 - tileY) / 3
    tile.originZ = (31 - tileX) * 533 + (31 - tileX) / 3
    tile.triangleCount = 65536
    tile.trianglePresenceMask = nil
    return tile
end

for _, tileCoordinates in ipairs({ { 31, 31 }, { 30, 31 }, { 31, 30 } }) do
    assert(library.RegisterTile(makeFullTile(20, tileCoordinates[1], tileCoordinates[2])))
end
local tileSpan = 256
local function crossPoint(gridX, gridZ)
    return point(20, gridX, gridZ)
end
local acrossY = assert(library.FindPath(crossPoint(tileSpan - 3, 100), crossPoint(tileSpan + 3, 100)))
local acrossYWaypoints = assert(library.GetPathWaypoints(acrossY))
assert(acrossYWaypoints[#acrossYWaypoints].worldY > tileSpan * gridStep)
expectPath(crossPoint(tileSpan + 3, 100), crossPoint(tileSpan - 3, 100), true)
expectPath(crossPoint(100, tileSpan - 3), crossPoint(100, tileSpan + 3), true)
expectPath(crossPoint(100, tileSpan + 3), crossPoint(100, tileSpan - 3), true)
expectPath(crossPoint(tileSpan + 3, 100), crossPoint(100, tileSpan + 3), true)

local asyncOrigin, asyncDestination = crossPoint(100, 100), crossPoint(tileSpan + 3, 150)
local syncWaypoints = assert(library.GetPathWaypoints(assert(library.FindPath(asyncOrigin, asyncDestination))))
local asyncWaypoints
local progress = {}
library.FindPathAsync(asyncOrigin, asyncDestination, nil, function(result, errorCode, message)
    assert(result, tostring(errorCode) .. ": " .. tostring(message))
    asyncWaypoints = assert(library.GetPathWaypoints(result))
end, function(expanded, distanceToGoal)
    progress[#progress + 1] = { time = clock, expanded = expanded, distanceToGoal = distanceToGoal }
end)
local frames = 0
while update do
    frames = frames + 1
    assert(frames < 1000)
    update()
    if frames == 1 then
        assert(#progress == 0)
    end
    clock = clock + 1000
end
assert(frames > 1 and #progress > 0 and asyncWaypoints and #asyncWaypoints == #syncWaypoints)
for index, report in ipairs(progress) do
    assert(report.expanded > 0 and report.expanded % 300 == 0)
    assert(type(report.distanceToGoal) == "number" and report.distanceToGoal > 0)
    if index > 1 then
        assert(report.expanded > progress[index - 1].expanded and report.time - progress[index - 1].time >= 1000)
    end
end
for index, waypoint in ipairs(asyncWaypoints) do
    assert(waypoint.worldX == syncWaypoints[index].worldX and waypoint.worldY == syncWaypoints[index].worldY)
end

local adaptiveTile = makeFullTile(70, 31, 31)
adaptiveTile.adaptiveLevelMap = string.rep("\0", 8192)
assert(library.RegisterTile(adaptiveTile))
local progressThread = coroutine.create(function()
    return core(point(70, 20, 20), point(70, 200, 180), library.PathCost.PLANAR_DISTANCE, true, true)
end)
local progressOK, adaptiveExpanded, adaptiveDistance = coroutine.resume(progressThread)
assert(progressOK and adaptiveExpanded == 300 and adaptiveDistance > 0 and adaptiveDistance < 300 * gridStep)

local concurrentCases = {
    { origin = point(70, 20, 20), destination = point(70, 200, 180), cost = library.PathCost.PLANAR_DISTANCE },
    { origin = point(70, 200, 20), destination = point(70, 20, 180), cost = library.PathCost.PLANAR_DISTANCE },
}
for _, case in ipairs(concurrentCases) do
    case.expected = assert(library.GetPathWaypoints(assert(library.FindPath(case.origin, case.destination, case.cost))))
    local activeCase = case
    case.thread = coroutine.create(function() return core(activeCase.origin, activeCase.destination, activeCase.cost, true, false) end)
    case.yields = 0
end
local active = #concurrentCases
while active > 0 do
    for _, case in ipairs(concurrentCases) do
        if coroutine.status(case.thread) ~= "dead" then
            local ok, result = coroutine.resume(case.thread)
            assert(ok, tostring(result))
            if coroutine.status(case.thread) == "dead" then
                local actual = assert(library.GetPathWaypoints(assert(result)))
                assert(#actual == #case.expected)
                for index, waypoint in ipairs(actual) do
                    assert(waypoint.mapID == case.expected[index].mapID)
                    assert(waypoint.worldX == case.expected[index].worldX and waypoint.worldY == case.expected[index].worldY)
                end
                active = active - 1
            else
                case.yields = case.yields + 1
            end
        end
    end
end
assert(concurrentCases[1].yields > 0 and concurrentCases[2].yields > 0)

local corridor = {}
for cellX = 0, 120 do
    for triangleType = 0, 2 do
        corridor[#corridor + 1] = triangleID(triangleType, cellX, 0)
    end
end
assert(library.RegisterTile(makeTile(24, 0, corridor)))
clock = 0
local corridorExpanded, corridorDistance, corridorFinished
library.FindPathAsync(point(24, 1 / 3, 1), point(24, 240 + 5 / 3, 1), nil, function(result)
    assert(result)
    corridorFinished = true
end, function(expanded, distanceToGoal)
    corridorExpanded, corridorDistance = expanded, distanceToGoal
end)
clock = 1000
update()
assert(corridorExpanded == 300 and corridorDistance > 0 and corridorDistance < 240 * gridStep)
while update do
    update()
end
assert(corridorFinished)

local isolated = makeTile(21, 0, allTriangles, false, function(gridX, gridZ)
    if gridX == 11 and gridZ == 11 then
        return 4
    end
    return 0
end)
isolated.triangleCount = 65536
isolated.trianglePresenceMask = nil
assert(library.RegisterTile(isolated))
local isolatedCode, isolatedMessage
library.FindPathAsync(point(21, 1, 1), point(21, 11, 11), nil, function(result, errorCode, message)
    assert(result == nil)
    isolatedCode, isolatedMessage = errorCode, message
end)
assert(update)
update()
assert(not update and isolatedCode == "NO_PATH" and isolatedMessage:find("transition enters", 1, true))

local descending = makeTile(22, 0, { 0, 16384 }, false, function(gridX)
    return 6 - math.tan(math.rad(51)) * math.min(gridX, 2) * gridStep
end, 0.00011)
assert(library.RegisterTile(descending))
expectPath(point(22, 1.2, 1), point(22, 1.6, 1.8), true)

assert(library.RegisterTile(makeTile(23, 0, allTriangles, true)))
local missingPath, missingCode, missingMessage = library.FindPath(point(23, 1.6, 1), point(23, 0.3, 0.9))
assert(missingPath == nil and missingCode == "NO_PATH" and missingMessage:find("missing height", 1, true))

local failureCode, failureMessage
local brokenOrigin = setmetatable({}, { __index = function() error("forced async failure") end })
library.FindPathAsync(brokenOrigin, point(21, 11, 11), nil, function(result, errorCode, message)
    assert(result == nil)
    failureCode, failureMessage = errorCode, message
end)
assert(update)
update()
assert(not update and failureCode == "SEARCH_FAILED" and failureMessage:find("forced async failure", 1, true))

-- A segment that ends exactly on a portal touches the triangle beyond it without entering it.
local isSegmentWalkable = upvalue(core, "IsSegmentWalkable")
local compiledTiles = upvalue(core, "compiledTiles")
local compiledTilesByIndex = upvalue(core, "compiledTilesByIndex")
local function segmentContext(mapID)
    return { mapTiles = compiledTiles[mapID], tiles = compiledTilesByIndex[mapID], leaves = {} }
end
local function walkable(mapID, fromGridX, fromGridZ, toGridX, toGridZ)
    local from, to = point(mapID, fromGridX, fromGridZ), point(mapID, toGridX, toGridZ)
    return isSegmentWalkable(segmentContext(mapID), from.worldX, from.worldY, to.worldX, to.worldY)
end
assert(walkable(3, 2, 1, 1.5, 1.5))
assert(walkable(3, 1.5, 1.5, 2, 1))
assert(not walkable(3, 2, 1, 1.4, 1.6))

-- Neighboring tile grids can leave a hair-wide gap at a seam; a segment crossing it is checked in the tile it enters.
local seamGap = 0.00065
local function makeSeamTile(mapID, tileY, originShift, heightAt)
    local tile = makeTile(mapID, 0, allTriangles, false, heightAt)
    tile.tileY, tile.tileX = tileY, 31
    tile.originX = (31 - tileY) * (533 + 1 / 3) + originShift
    tile.triangleCount = 65536
    tile.trianglePresenceMask = nil
    return tile
end
local function risingFrom(firstGridX, lastGridX)
    return function(gridX)
        return math.tan(math.rad(55)) * math.max(0, math.min(gridX, lastGridX) - firstGridX) * gridStep
    end
end
assert(library.RegisterTile(makeSeamTile(50, 31, -seamGap, risingFrom(254, 256))))
assert(library.RegisterTile(makeSeamTile(50, 30, 0)))
local seamEnd = 256 * gridStep - seamGap
assert(isSegmentWalkable(segmentContext(50), 100.6 * gridStep, seamEnd, 100.6 * gridStep, seamEnd + 3))
assert(not isSegmentWalkable(segmentContext(50), 100.6 * gridStep, seamEnd - 2, 100.6 * gridStep, seamEnd + 3))
assert(library.RegisterTile(makeSeamTile(51, 31, -seamGap)))
assert(library.RegisterTile(makeSeamTile(51, 30, 0, risingFrom(0, 2))))
local seamStart = 256 * gridStep
assert(isSegmentWalkable(segmentContext(51), 100.6 * gridStep, seamEnd - 3, 100.6 * gridStep, seamStart))
assert(not isSegmentWalkable(segmentContext(51), 100.6 * gridStep, seamEnd - 3, 100.6 * gridStep, seamStart + 1))

-- A segment along a seam touches both tiles, so a steep triangle on either side may block it.
local function steepAlongSeam(firstGridX, lastGridX)
    return function(gridX, gridZ)
        local inside = gridX >= firstGridX and gridX <= lastGridX
        return inside and math.tan(math.rad(55)) * math.max(0, math.min(gridZ, 102) - 100) * gridStep or 0
    end
end
assert(library.RegisterTile(makeSeamTile(52, 31, -seamGap, steepAlongSeam(254, 256))))
assert(library.RegisterTile(makeSeamTile(52, 30, 0)))
assert(library.RegisterTile(makeSeamTile(53, 31, -seamGap)))
assert(library.RegisterTile(makeSeamTile(53, 30, 0, steepAlongSeam(0, 2))))
for _, mapID in ipairs({ 52, 53 }) do
    for _, seamLine in ipairs({ seamEnd, seamStart }) do
        assert(not isSegmentWalkable(segmentContext(mapID), 99 * gridStep, seamLine, 103 * gridStep, seamLine))
        assert(isSegmentWalkable(segmentContext(mapID), 103 * gridStep, seamLine, 99 * gridStep, seamLine))
    end
end

-- An endpoint in a seam gap, just outside its nominal tile's grid, still lands on the nearest grid edge.
assert(library.RegisterTile(makeSeamTile(83, 31, -seamGap)))
assert(library.RegisterTile(makeSeamTile(83, 30, 0)))
local gapPoint = { mapID = 83, worldX = 100.6 * gridStep, worldY = 256 * gridStep - seamGap / 2 }
assert(library.FindPath(gapPoint, point(83, 260, 100.6)))
assert(library.FindPath(point(83, 250, 100.6), gapPoint))

-- So does an endpoint just outside a tile whose origin is off the nominal tile grid.
local offsetTile = makeTile(80, 0, allTriangles)
offsetTile.originX, offsetTile.triangleCount, offsetTile.trianglePresenceMask = 0.001, 65536, nil
assert(library.RegisterTile(offsetTile))
assert(library.FindPath({ mapID = 80, worldX = 10, worldY = 0.0009 }, { mapID = 80, worldX = 10, worldY = 20 }))

-- On a shared edge, an endpoint takes the containing triangle with complete heights, even if another's centroid is nearer.
local incomplete = makeTile(81, 0, allTriangles, true)
incomplete.triangleCount, incomplete.trianglePresenceMask = 65536, nil
assert(library.RegisterTile(incomplete))
assert(library.FindPath(point(81, 1.5 - 0.00000001, 0.5 - 0.00000001), point(81, 20, 20)))

-- Origin and destination share a steep triangle, and the direct move climbs it, but a route leaves it downhill, climbs a ramp
-- onto the plateau above the cliff, and walks back down into the triangle.
local function plateauHeight(gridX, gridZ)
    if gridX < 22 then
        return 0
    end
    return math.max(0, 5 - math.max(0, gridZ - 60) * gridStep * 0.25)
end
local plateau = makeTile(82, 0, allTriangles, false, plateauHeight)
plateau.triangleCount, plateau.trianglePresenceMask = 65536, nil
assert(library.RegisterTile(plateau))
local cliffOrigin, cliffDestination = point(82, 21.6, 21), point(82, 21.9, 21)
local detour = assert(library.FindPath(cliffOrigin, cliffDestination))
assert(#assert(library.GetPathWaypoints(detour)) > 2)
assert(library.FindPath(cliffDestination, cliffOrigin))
-- From the cliff's foot every way out of the triangle climbs it, so no route exists.
expectPath(point(82, 21.2, 21), cliffDestination, false)

-- The tile beyond the gap is not loaded.
local uncovered, uncoveredCode = library.FindPath(crossPoint(100, 100), crossPoint(100, 2 * tileSpan + 10))
assert(uncovered == nil and uncoveredCode == "NO_COVERAGE")

print("pathfinding tests passed")

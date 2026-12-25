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

-- Build a tile through the compiler's height rules: present triangles (or "all"), a slope rising along grid X over the first
-- cell, an optional missing height at the grid origin, or a custom height function.
local function makeTile(mapID, slopeDegrees, triangleIDs, missingSample, heightAt, scale)
    local gradient = math.tan(math.rad(slopeDegrees))
    return support.buildTile({
        mapID = mapID,
        scale = scale or heightScale,
        present = triangleIDs ~= "all" and triangleIDs or nil,
        missingSamples = missingSample and { { 0, 0 } } or nil,
        heightAt = heightAt or (slopeDegrees ~= 0 and function(gridX)
            return gradient * math.min(gridX, 2) * gridStep
        end or nil),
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
expectPath(left, right, false) -- Nobody can stand on ground this steep, so neither endpoint has ground near it.
expectPath(right, left, false)

assert(library.RegisterTile(makeTile(2, 49.99, allTriangles)))
expectPath(point(2, 1 / 3, 1), point(2, 5 / 3, 1), true)

local boundaryScale = math.tan(math.rad(50)) * gridStep / 10000
assert(library.RegisterTile(makeTile(8, 50, allTriangles, false, nil, boundaryScale)))
expectPath(point(8, 1 / 3, 1), point(8, 5 / 3, 1), false) -- Exactly 50 degrees already blocks.
expectPath(point(8, 5 / 3, 1), point(8, 1 / 3, 1), false)

assert(library.RegisterTile(makeTile(7, 50.01, allTriangles)))
expectPath(point(7, 1 / 3, 1), point(7, 5 / 3, 1), false)
expectPath(point(7, 5 / 3, 1), point(7, 1 / 3, 1), false)

assert(library.RegisterTile(makeTile(3, 0, { 0, 32768 })))
expectPath(point(3, 1 / 3, 1), point(3, 5 / 3, 1), false)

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
        assert(not (gridX > 10 and gridX < 12 and gridZ < 14 - 0.0001 / gridStep)) -- The walk itself looks 0.0001 yd past a boundary.
    end
end

-- Pulled tight, the route hugs the wall: around its corners (10, 14) and (12, 14), in grid steps.
local wallLength, tightLength = 0, (math.sqrt(7 * 7 + 11 * 11) + 2 + math.sqrt(5 * 5 + 11 * 11)) * gridStep
for index = 2, #wallRoute do
    local from, to = wallRoute[index - 1], wallRoute[index]
    wallLength = wallLength + math.sqrt((to.worldX - from.worldX) ^ 2 + (to.worldY - from.worldY) ^ 2)
end
assert(wallLength > tightLength - 0.001 and wallLength < tightLength + 0.3, ("%.3f yd around the wall, not %.3f"):format(wallLength, tightLength))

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

-- A triangle with a missing height is absent.
assert(library.RegisterTile(makeTile(4, 0, { 32768 }, true)))
local path, code, message = library.FindPath(point(4, 0.3, 0.9), point(4, 0.4, 1))
assert(path == nil and code == "NO_PATH" and message:find("no walkable surface within", 1, true) and message:find("origin", 1, true))

local function peak(gridX, gridZ)
    if gridX == 1 and gridZ == 1 then
        return 4
    end
    return 0
end
assert(library.RegisterTile(makeTile(6, 0, { 0, 16384 }, false, peak)))
expectPath(point(6, 1, 5 / 3), point(6, 5 / 3, 1), false)
expectPath(point(6, 5 / 3, 1), point(6, 1, 5 / 3), false)

-- Tiles of the former height-based schema and malformed packed data are rejected.
local legacy = makeTile(5, 0, allTriangles)
legacy.cellMap, legacy.heightSamples = nil, string.rep("\0\0", 33025)
local legacyResult, legacyCode = library.RegisterTile(legacy)
assert(legacyResult == nil and legacyCode == "INVALID_ARGUMENT")
local shortCellMap = makeTile(11, 0, allTriangles)
shortCellMap.cellMap = "\0"
assert(not library.RegisterTile(shortCellMap))
local raggedRecords = makeTile(12, 0, allTriangles)
raggedRecords.fineTriangles = raggedRecords.fineTriangles .. "\0"
assert(not library.RegisterTile(raggedRecords))

-- Every tile must carry the current schema version and the source of the tiles already registered.
local otherBuild = makeTile(13, 0, allTriangles)
otherBuild.sourceBuild = "other"
local conflict, conflictCode = library.RegisterTile(otherBuild)
assert(conflict == nil and conflictCode == "DATA_SOURCE_CONFLICT")
local oldSchema = makeTile(14, 0, allTriangles)
oldSchema.schemaVersion = 0
local oldSchemaResult, oldSchemaCode, oldSchemaMessage = library.RegisterTile(oldSchema)
assert(oldSchemaResult == nil and oldSchemaCode == "INVALID_ARGUMENT" and oldSchemaMessage:find("schema version 0", 1, true))
local unnamed = makeTile(15, 0, allTriangles)
unnamed.sourceProduct = nil
local unnamedResult, unnamedCode = library.RegisterTile(unnamed)
assert(unnamedResult == nil and unnamedCode == "INVALID_ARGUMENT")

local full = makeTile(9, 0, "all")
assert(library.RegisterTile(full))
expectPath(point(9, 1 / 3, 1), point(9, 5 / 3, 1), true)

local routeOrigin, routeDestination = point(40, 3, 3), point(40, 17, 3)
local defaultRoute = assert(library.GetPathWaypoints(assert(library.FindPath(routeOrigin, routeDestination))))
local explicitRoute = assert(library.GetPathWaypoints(assert(library.FindPath(routeOrigin, routeDestination, {}))))
assert(#defaultRoute == #explicitRoute)
local invalidPath, invalidCode = library.FindPath(routeOrigin, routeDestination, "unknown")
assert(invalidPath == nil and invalidCode == "INVALID_ARGUMENT")
local function makeFullTile(mapID, tileY, tileX)
    local tile = makeTile(mapID, 0, "all")
    tile.tileY, tile.tileX = tileY, tileX
    tile.originX = (31 - tileY) * 533 + (31 - tileY) / 3
    tile.originZ = (31 - tileX) * 533 + (31 - tileX) / 3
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
library.FindPathAsync(asyncOrigin, asyncDestination, function(result, errorCode, message)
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
assert(library.RegisterTile(adaptiveTile))
local progressThread = coroutine.create(function()
    return core(point(70, 20, 20), point(70, 200, 180), nil, true, true)
end)
local progressOK, adaptiveExpanded, adaptiveDistance = coroutine.resume(progressThread)
assert(progressOK and adaptiveExpanded == 300 and adaptiveDistance > 0 and adaptiveDistance < 300 * gridStep)

local concurrentCases = {
    { origin = point(70, 20, 20), destination = point(70, 200, 180) },
    { origin = point(70, 200, 20), destination = point(70, 20, 180) },
}
for _, case in ipairs(concurrentCases) do
    case.expected = assert(library.GetPathWaypoints(assert(library.FindPath(case.origin, case.destination))))
    local activeCase = case
    case.thread = coroutine.create(function() return core(activeCase.origin, activeCase.destination, nil, true, false) end)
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
library.FindPathAsync(point(24, 1 / 3, 1), point(24, 240 + 5 / 3, 1), function(result)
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

local isolated = makeTile(21, 0, { triangleID(0, 0, 0), triangleID(0, 5, 5) })
assert(library.RegisterTile(isolated))
local isolatedCode, isolatedMessage
library.FindPathAsync(trianglePoint(21, 0, 0, 0), trianglePoint(21, 0, 5, 5), function(result, errorCode, message)
    assert(result == nil)
    isolatedCode, isolatedMessage = errorCode, message
end)
assert(update)
update()
assert(not update and isolatedCode == "NO_PATH" and isolatedMessage:find("connects the terrain triangles", 1, true))

assert(library.RegisterTile(makeTile(23, 0, allTriangles, true)))
-- A destination on a triangle absent for a missing height moves to the nearest present triangle.
local missingWaypoints = assert(library.GetPathWaypoints(assert(library.FindPath(point(23, 1.6, 1), point(23, 0.3, 0.9)))))
local missingEnd = missingWaypoints[#missingWaypoints]
assert(missingEnd.worldY ~= 0.3 * gridStep or missingEnd.worldX ~= 0.9 * gridStep)
assert(math.abs(missingEnd.worldY - 0.3 * gridStep) < gridStep and math.abs(missingEnd.worldX - 0.9 * gridStep) < gridStep)

local failureCode, failureMessage
local brokenOrigin = setmetatable({}, { __index = function() error("forced async failure") end })
library.FindPathAsync(brokenOrigin, point(21, 11, 11), function(result, errorCode, message)
    assert(result == nil)
    failureCode, failureMessage = errorCode, message
end)
assert(update)
update()
assert(not update and failureCode == "SEARCH_FAILED" and failureMessage:find("forced async failure", 1, true))

-- A segment that ends exactly on a portal touches the triangle beyond it without entering it.
local isSegmentWalkable = upvalue(upvalue(core, "Surface").ExpandHop, "IsSegmentWalkable")
local compiledTiles = upvalue(core, "compiledTiles")
local compiledTilesByIndex = upvalue(library.RegisterTile, "compiledTilesByIndex")
local function segmentContext(mapID)
    return { mapTiles = compiledTiles[mapID], tiles = compiledTilesByIndex[mapID], leaves = {}, paces = { 1, 1, 1 }, fastestPace = 1 }
end
local function walkable(mapID, fromGridX, fromGridZ, toGridX, toGridZ)
    local from, to = point(mapID, fromGridX, fromGridZ), point(mapID, toGridX, toGridZ)
    return isSegmentWalkable(segmentContext(mapID), from.worldX, from.worldY, to.worldX, to.worldY)
end
assert(walkable(3, 2, 1, 1.5, 1.5))
assert(walkable(3, 1.5, 1.5, 2, 1))
assert(not walkable(3, 2, 1, 1.4, 1.6))

-- Rounding can leave a gap between neighboring tile grids; a segment crossing it is checked in the tile it enters.
local seamGap = 0.0000005
local function makeSeamTile(mapID, tileY, originShift, heightAt)
    local tile = makeTile(mapID, 0, "all", false, heightAt)
    tile.tileY, tile.tileX = tileY, 31
    tile.originX = (31 - tileY) * (533 + 1 / 3) + originShift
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

-- A segment along a seam touches both tiles, so a steep triangle on either side blocks it, both up and down.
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
        assert(not isSegmentWalkable(segmentContext(mapID), 103 * gridStep, seamLine, 99 * gridStep, seamLine))
    end
end

-- An endpoint in a seam gap, just outside its nominal tile's grid, still lands on the nearest grid edge.
assert(library.RegisterTile(makeSeamTile(83, 31, -seamGap)))
assert(library.RegisterTile(makeSeamTile(83, 30, 0)))
local gapPoint = { mapID = 83, worldX = 100.6 * gridStep, worldY = 256 * gridStep - seamGap / 2 }
assert(library.FindPath(gapPoint, point(83, 260, 100.6)))
assert(library.FindPath(point(83, 250, 100.6), gapPoint))

-- So does an endpoint just outside a tile whose origin is rounded off the tile grid.
local offsetTile = makeTile(80, 0, "all")
offsetTile.originX = 0.0000005
assert(library.RegisterTile(offsetTile))
assert(library.FindPath({ mapID = 80, worldX = 10, worldY = 0.0000004 }, { mapID = 80, worldX = 10, worldY = 20 }))

-- On a shared edge, an endpoint takes the present containing triangle, even if an absent one's centroid is nearer.
local incomplete = makeTile(81, 0, "all", true)
assert(library.RegisterTile(incomplete))
assert(library.FindPath(point(81, 1.5 - 0.00000001, 0.5 - 0.00000001), point(81, 20, 20)))

-- A plateau 5 yards up, with a cliff between grid X 21 and 22 that a ramp far along grid Z goes around. A slide leads down the
-- cliff at grid Z 21: it is taken downhill only, and only where its fall is shorter than the limit.
local function plateauHeight(gridX, gridZ)
    return gridX < 22 and 0 or math.max(0, 5 - math.max(0, gridZ - 60) * gridStep * 0.25)
end
local function routeLength(route)
    local length = 0
    for index = 2, #route do
        length = length + math.sqrt((route[index].worldX - route[index - 1].worldX) ^ 2 + (route[index].worldY - route[index - 1].worldY) ^ 2)
    end
    return length
end
local function plateauTile(mapID, heightAt, drop)
    return support.buildTile({ mapID = mapID, heightAt = heightAt, slides = drop and { { mouthX = 178, mouthZ = 168, landingX = 157, landingZ = 168, drop = drop } } })
end
local function slideLength(mapID, options)
    local found = library.FindPath(point(mapID, 30, 21), point(mapID, 10, 21), options)
    return found and routeLength(assert(library.GetPathWaypoints(found))), found
end
assert(library.RegisterTile(plateauTile(82, plateauHeight, 5)))
local slideDistance, slidePath = slideLength(82)
assert(slideDistance < 20.1 * gridStep and math.abs(library.GetPathTime(slidePath) - slideDistance / 7) < 0.001)
local climb = assert(library.FindPath(point(82, 10, 21), point(82, 30, 21)))
assert(routeLength(assert(library.GetPathWaypoints(climb))) > 60 * gridStep)
-- An endpoint on the cliff moves to the nearest ground.
local cliffRoute = assert(library.GetPathWaypoints(assert(library.FindPath(point(82, 10, 21), point(82, 21.3, 21)))))
assert(math.abs(cliffRoute[#cliffRoute].worldY - 21 * gridStep) < 0.05)

-- Every fall must be shorter than the limit, not equal to it: 13 yards unless the options say more.
for index, case in ipairs({ { 12.96, 13, true }, { 13, 13, false }, { 13, 13.05, true }, { 29.96, 30, true }, { 30, 30, false }, { 81.96, 82, true }, { 64, 40, false } }) do
    local mapID, drop, limit, taken = 120 + index, case[1], case[2], case[3]
    assert(library.RegisterTile(plateauTile(mapID, plateauHeight, drop)))
    assert((slideLength(mapID, { maxFallHeight = limit }) < 21 * gridStep) == taken, "slide of " .. drop .. " yd under a limit of " .. limit)
    assert((slideLength(mapID) < 21 * gridStep) == (drop < 13))
end

-- Where the slide is the only way down, there is no way up, and none down under a lower limit.
assert(library.RegisterTile(plateauTile(130, function(gridX) return gridX < 22 and 0 or 5 end, 20)))
assert(slideLength(130, { maxFallHeight = 30 }))
assert(not slideLength(130))
expectPath(point(130, 10, 21), point(130, 30, 21), false)

-- A slide may land on the neighboring tile.
local seamSlide = support.buildTile({
    mapID = 131, tileY = 31, slides = { { mouthX = 2028, mouthZ = 168, landingX = 2051, landingZ = 168, drop = 5 } },
    heightAt = function(gridX) return gridX <= 254 and 5 or 0 end,
})
assert(library.RegisterTile(seamSlide))
assert(library.RegisterTile(makeSeamTile(131, 30, 0)))
local seamRoute = assert(library.GetPathWaypoints(assert(library.FindPath(point(131, 240, 21), point(131, 270, 21)))))
assert(#seamRoute == 4 and routeLength(seamRoute) < 30.1 * gridStep)
expectPath(point(131, 270, 21), point(131, 240, 21), false)

-- Identical tiles must have the same slides, and the field must hold whole records.
assert(not library.RegisterTile(plateauTile(82, plateauHeight, 6)))
local raggedSlides = plateauTile(132, plateauHeight, 5)
raggedSlides.slides = raggedSlides.slides .. "\0"
assert(not library.RegisterTile(raggedSlides))

-- An endpoint off present terrain, as inside carved triangles, snaps to the nearest present triangle within range.
local function holeTile(mapID, tileY, firstCellX, lastCellX, firstCellZ, lastCellZ)
    local triangles = {}
    for cellZ = 0, 127 do
        for cellX = 0, 127 do
            if not (cellX >= firstCellX and cellX <= lastCellX and cellZ >= firstCellZ and cellZ <= lastCellZ) then
                for triangleType = 0, 3 do
                    triangles[#triangles + 1] = triangleType * 16384 + cellZ * 128 + cellX
                end
            end
        end
    end
    local tile = makeTile(mapID, 0, triangles)
    tile.tileY, tile.tileX = tileY, 31
    tile.originX = (31 - tileY) * (533 + 1 / 3)
    return tile
end
local snapRadius = upvalue(core, "ENDPOINT_SNAP_RADIUS")
assert(library.RegisterTile(holeTile(90, 31, 10, 14, 10, 14)))
local hollow = point(90, 23, 25) -- Cells 10 to 14 are absent; the nearest present edge is grid X 20, 3 grid steps away.
local snapped = assert(library.GetPathWaypoints(assert(library.FindPath(hollow, point(90, 60, 25)))))
assert(math.abs(snapped[1].worldY - 20 * gridStep) < 0.02 and snapped[1].worldY < 20 * gridStep)
assert(math.abs(snapped[1].worldX - 25 * gridStep) < 0.02)
local reversed = assert(library.GetPathWaypoints(assert(library.FindPath(point(90, 60, 25), hollow))))
assert(math.abs(reversed[#reversed].worldY - 20 * gridStep) < 0.02)

-- Beyond the snap radius, the search fails and names the endpoint.
local holeCells = math.ceil(snapRadius / (2 * gridStep)) + 2
assert(library.RegisterTile(holeTile(91, 31, 20, 20 + 2 * holeCells, 20, 20 + 2 * holeCells)))
local deep = point(91, 2 * (20 + holeCells) + 1, 2 * (20 + holeCells) + 1)
local deepPath, deepCode, deepMessage = library.FindPath(point(91, 5, 5), deep)
assert(deepPath == nil and deepCode == "NO_PATH" and deepMessage:find("within " .. snapRadius .. " yd of the destination", 1, true))
deepPath, deepCode, deepMessage = library.FindPath(deep, point(91, 5, 5))
assert(deepPath == nil and deepCode == "NO_PATH" and deepMessage:find("of the origin", 1, true))

-- A query may set its own snap radius, and zero turns snapping off.
assert(library.FindPath(hollow, point(90, 60, 25), { snapRadius = 3.1 * gridStep }))
for _, radius in ipairs({ 0, 2.9 * gridStep }) do
    local strictPath, strictCode = library.FindPath(hollow, point(90, 60, 25), { snapRadius = radius })
    assert(strictPath == nil and strictCode == "NO_PATH")
end
assert(library.FindPath(point(90, 50, 25), point(90, 60, 25), { snapRadius = 0 }))
assert(library.FindPath(point(91, 5, 5), deep, { snapRadius = 2 * snapRadius }))

-- The nearest present triangle may lie in the neighboring tile across a seam.
assert(library.RegisterTile(holeTile(92, 31, 115, 127, 0, 127)))
assert(library.RegisterTile(holeTile(92, 30, 1, 0, 1, 0)))
local nearSeam = point(92, 253, 100)
local across = assert(library.GetPathWaypoints(assert(library.FindPath(nearSeam, point(92, 270, 100)))))
assert(across[1].worldY > 256 * gridStep and across[1].worldY < 256 * gridStep + 0.02)

-- The tile beyond the gap is not loaded.
local uncovered, uncoveredCode = library.FindPath(crossPoint(100, 100), crossPoint(100, 2 * tileSpan + 10))
assert(uncovered == nil and uncoveredCode == "NO_COVERAGE")

-- Where floors overlap, an endpoint takes the floor that has a route. Cell 0 is open ground, cell 1 holds only
-- a ramp, and cell 2 holds ground cut off from cell 0 with the end of the ramp above it.
local function record(format, ...)
    local bytes, values = {}, { ... }
    for index = 1, #values do
        local value = values[index]
        for _ = 1, tonumber(format:sub(index, index)) do
            bytes[#bytes + 1] = string.char(value % 256)
            value = math.floor(value / 256)
        end
    end
    return table.concat(bytes)
end
local groundUnderRamp = {}
for triangleType = 0, 3 do
    groundUnderRamp[#groundUnderRamp + 1] = triangleID(triangleType, 0, 0)
    groundUnderRamp[#groundUnderRamp + 1] = triangleID(triangleType, 2, 0)
end
local ramp = makeTile(96, 0, groundUnderRamp)
ramp.groupExtras = record("22222222", 0, 0, 0, 0, 1, 2, 0, 0) .. record("22222222", 0, 0, 0, 0, 3, 0, 0, 0)
ramp.groundMasks, ramp.layerMasks = "", ""
-- Cell, first piece, piece count, first link, link count.
ramp.layerCells = record("22132", 0, 0, 0, 0, 1) .. record("22132", 1, 0, 1, 1, 2) .. record("22132", 2, 1, 1, 3, 1)
ramp.layerPieces = record("2", 0) .. record("2", 0)
-- Source node, target node * 8 + direction, crossing sample.
ramp.layerLinks = record("121", 0, 4 * 8 + 1, 127) .. record("121", 4, 0 * 8 + 3, 112) .. record("121", 4, 4 * 8 + 1, 127) .. record("121", 4, 4 * 8 + 3, 112)
assert(library.RegisterTile(ramp))
local rampFoot, underRamp = point(96, 1, 0.6), point(96, 5, 0.6)
expectPath(rampFoot, underRamp, true)
expectPath(underRamp, rampFoot, true)
local asyncRamp
library.FindPathAsync(rampFoot, underRamp, function(path) asyncRamp = path end)
while not asyncRamp do
    update()
end
assert(#assert(library.GetPathWaypoints(asyncRamp)) >= 2)
-- The retry on another floor prices every kind of movement as the first search did.
do
    local surface = upvalue(upvalue(library.FindPath, "FindPathCore"), "Surface")
    local getPaces, searches, firstPaces = surface.GetPaces, 0, nil
    surface.GetPaces = function(options)
        local paces, swimPace = getPaces(options)
        firstPaces, searches = firstPaces or paces, searches + 1
        for class = 1, 3 do
            assert(math.abs(paces[class] - firstPaces[class]) < 1e-9)
        end
        return paces, swimPace
    end
    assert(library.FindPath(rampFoot, underRamp, { deepWaterPenalty = 3 }))
    surface.GetPaces = getPaces
    assert(searches > 1, "no retry was made")
end

-- An endpoint off every floor moves to the nearest surface, ground or layer piece. Cell 0 is open ground, cell 1 a ramp, and cell 2 two
-- floors of which only the upper joins the ramp; cells 5 and 40 are ground cut off from the rest.
do
    local groundCells = { triangleID(1, 3, 1) } -- Gives the floors' group a record, farther from every point tested than what they move to.
    for _, cellX in ipairs({ 0, 5, 40 }) do
        for triangleType = 0, 3 do
            groundCells[#groundCells + 1] = triangleID(triangleType, cellX, 0)
        end
    end
    local deck = makeTile(97, 0, groundCells)
    deck.groupExtras = record("22222222", 0, 0, 0, 0, 1, 2, 0, 0) .. record("22222222", 0, 0, 0, 0, 3, 0, 0, 0)
    deck.groundMasks, deck.layerMasks = "", ""
    deck.layerCells = record("22132", 0, 0, 0, 0, 1) .. record("22132", 1, 0, 1, 1, 2) .. record("22132", 2, 1, 2, 3, 1)
    deck.layerPieces = record("2", 0) .. record("2", 0) .. record("2", 0)
    deck.layerLinks = record("121", 0, 4 * 8 + 1, 127) .. record("121", 4, 0 * 8 + 3, 112) .. record("121", 4, 5 * 8 + 1, 127) .. record("121", 5, 4 * 8 + 3, 112)
    assert(library.RegisterTile(deck))
    local locate, surface = upvalue(core, "LocateEndpoint"), upvalue(core, "Surface")
    local context = surface.CreateContext(point(97, 0, 0), { 1, 1, 1 }, 13, 1, false)
    local tileIndex = deck.tileY * 64 + deck.tileX
    local lowerFloor, upperFloor = surface.GetNodeLeafKey(tileIndex, 2, 0, 4), surface.GetNodeLeafKey(tileIndex, 2, 0, 5)
    local floorEdge = 6 -- Grid X of the edge of the floors.

    -- Just off the floors, the endpoint moves inside their edge and still offers the floor above.
    local offFloor = point(97, 6.4, 0.6)
    local _, leafKey, _, worldY, otherFloors = locate(context, deck, offFloor, 40)
    assert(leafKey == lowerFloor and math.abs(worldY - floorEdge * gridStep) < 0.02)
    assert(#otherFloors == 1 and otherFloors[1] == upperFloor)
    -- Between the edges of the floors and of the ground in cell 5, at 6 and 10, the nearer one wins.
    assert(select(2, locate(context, deck, point(97, 7.99, 0.6), 40)) == lowerFloor)
    _, leafKey, _, worldY = locate(context, deck, point(97, 8.01, 0.6), 40)
    assert(leafKey < lowerFloor and math.abs(worldY - 10 * gridStep) < 0.02)
    -- The snap radius limits the move to a floor too.
    assert(not locate(context, deck, offFloor, 0.39 * gridStep) and locate(context, deck, offFloor, 0.41 * gridStep))

    -- Routes start and end at the moved point, on the floor that has a route.
    local function expectAtFloor(waypoint)
        assert(math.abs(waypoint.worldY - floorEdge * gridStep) < 0.02)
    end
    local ground = point(97, 1, 0.6)
    expectAtFloor(assert(library.GetPathWaypoints(assert(library.FindPath(offFloor, ground))))[1])
    local toFloor = assert(library.GetPathWaypoints(assert(library.FindPath(ground, offFloor))))
    expectAtFloor(toFloor[#toFloor])

    -- So do the walks of a route that flies, from cell 40 to cell 0 and back.
    local far = point(97, 81, 0.6)
    assert(library.RegisterTravelLinks({
        schemaVersion = deck.schemaVersion, sourceProduct = deck.sourceProduct, sourceBuild = deck.sourceBuild, mapID = 97,
        flightPoints = { 2, far.worldX, far.worldY, 0, 5, ground.worldX, ground.worldY, 0 }, flights = { 2, 5, 100, 5, 2, 100 }, transportStops = {},
        timeUnit = 100, landmarkTimes = string.rep("\0", 16), walkTimes = string.rep("\0", 8),
    }))
    local flying = { groundSpeed = 5, swimSpeed = 5, flightPoints = { [2] = true, [5] = true } }
    local flown = assert(library.GetPathWaypoints(assert(library.FindPath(far, offFloor, flying))))
    expectAtFloor(flown[#flown])
    flown = assert(library.GetPathWaypoints(assert(library.FindPath(offFloor, far, flying))))
    expectAtFloor(flown[1])
end

-- A link point lies on both its pieces, so a segment may reach or leave it on either, and on no other piece.
do
    local surface = support.upvalue(support.upvalue(library.FindPath, "FindPathCore"), "Surface")
    local tileIndex = ramp.tileY * 64 + ramp.tileX
    local context = { tiles = { [tileIndex] = ramp }, paces = { 1, 1, 1 } }
    local westPiece, eastPiece = surface.GetNodeLeafKey(tileIndex, 1, 0, 4), surface.GetNodeLeafKey(tileIndex, 2, 0, 4)
    local function routePoint(gridX, piece, otherPiece)
        local position = point(96, gridX, 0.6)
        return { worldX = position.worldX, worldY = position.worldY, inSurface = piece, outSurface = piece, otherInSurface = otherPiece, otherOutSurface = otherPiece }
    end
    local west, east = routePoint(3, westPiece), routePoint(5, eastPiece)
    for _, link in ipairs({ routePoint(4, eastPiece, westPiece), routePoint(4, westPiece, eastPiece) }) do
        assert(surface.IsRouteSegmentWalkable(context, west, link) and surface.IsRouteSegmentWalkable(context, link, west))
        assert(surface.IsRouteSegmentWalkable(context, east, link) and surface.IsRouteSegmentWalkable(context, link, east))
    end
    assert(not surface.IsRouteSegmentWalkable(context, west, routePoint(4, eastPiece)))
    assert(not surface.IsRouteSegmentWalkable(context, west, routePoint(4, eastPiece, eastPiece + 1)))
end

-- Linked surfaces touch wherever they hold neighboring samples, other than at link gaps. In cell 0 the ground holds the low half of
-- the cell along X and a piece the high half, and their one link crosses at the far end of the line between them.
do
    local surface = support.upvalue(support.upvalue(library.FindPath, "FindPathCore"), "Surface")
    local seam = makeTile(96, 1, { triangleID(0, 0, 0), triangleID(1, 0, 0), triangleID(2, 0, 0), triangleID(3, 0, 0) })
    seam.groupExtras = record("22222222", 1, 0, 0, 0, 1, 0, 0, 0)
    seam.groundMasks = string.char(255, 0):rep(16) .. string.char(255)
    seam.layerMasks = string.char(0, 255):rep(16)
    seam.layerCells, seam.layerPieces = record("22132", 0, 0, 1, 0, 2), record("2", 1)
    -- The ground triangle at the low Z side ends at the diagonal, on sample 7 of row 0.
    seam.layerLinks = record("121", 3, 4 * 8, 7) .. record("121", 4, 3 * 8, 8)
    local tileIndex = seam.tileY * 64 + seam.tileX
    local piece = surface.GetNodeLeafKey(tileIndex, 0, 0, 4)
    local context = { tiles = { [tileIndex] = seam }, leaves = {}, paces = { 1, 1, 1 } }
    local originX, originZ, step = seam.originX, seam.originZ, gridStep / 8
    local function routePoint(sampleX, sampleZ, onSurface)
        return { worldX = originZ + (sampleZ + 0.5) * step, worldY = originX + (sampleX + 0.5) * step, inSurface = onSurface, outSurface = onSurface }
    end
    local function isWalkable(from, to)
        return (surface.IsRouteSegmentWalkable(context, from, to))
    end
    -- Off the link's own crossing, in both directions.
    assert(isWalkable(routePoint(5, 1, 0), routePoint(12, 1.4, piece)) and isWalkable(routePoint(12, 1.4, piece), routePoint(5, 1, 0)))
    -- The surfaces must be the ones held, and a crossing needs a link of the triangle it leaves.
    assert(not isWalkable(routePoint(5, 1, 0), routePoint(12, 1.4, 0)) and not isWalkable(routePoint(5, 1, piece), routePoint(12, 1.4, piece)))
    assert(not isWalkable(routePoint(5, 14, 0), routePoint(12, 14, piece)))
    -- Not across a link gap, which only closes its own pair of samples.
    seam.linkGaps = record("2112", 0, 16 + 7, 3, 4 * 8 + 1) .. record("2112", 0, 16 + 8, 4, 3 * 8 + 3)
    assert(not isWalkable(routePoint(5, 1, 0), routePoint(12, 1, piece)) and not isWalkable(routePoint(12, 1, piece), routePoint(5, 1, 0)))
    assert(isWalkable(routePoint(5, 2, 0), routePoint(12, 2, piece)) and isWalkable(routePoint(12, 2, piece), routePoint(5, 2, 0)))
    -- The travel measured is the length walked, also when the ground alone fails first.
    context.travel = { walked = 0, swum = 0, deep = 0, longestDeep = 0 }
    assert(isWalkable(routePoint(5, 2, 0), routePoint(12, 2, piece)))
    assert(math.abs(context.travel.walked - 7 * step) < 1e-6 and context.travel.swum == 0)
end

-- Water: a lake of cells 20 to 29 lies between two points on its west and east shores, centered on them or reaching far north.
local function lakeTile(mapID, lastCellZ, triangleCode, level)
    local water, levels = {}, {}
    for cellZ = 16, lastCellZ do
        for cellX = 20, 29 do
            water[cellZ * 128 + cellX] = triangleCode
            levels[cellZ * 128 + cellX] = level
        end
    end
    return support.buildTile({ mapID = mapID, water = water, levels = levels })
end
local function near(value, expected, tolerance)
    return math.abs(value - expected) <= (tolerance or 0.001)
end
local function travel(mapID, speeds, fromX, fromZ, toX, toZ)
    local found = assert(library.FindPath(point(mapID, fromX or 36, fromZ or 35), point(mapID, toX or 64, toZ or 35), speeds))
    local seconds, deepSeconds = library.GetPathTime(found)
    return seconds, deepSeconds, assert(library.GetPathWaypoints(found))
end
local walkSpeeds = { groundSpeed = 7, swimSpeed = 4.7222218513489 }
local swimmer = { groundSpeed = 7, swimSpeed = 14 }
local span, lakeSpan = 28 * gridStep, 20 * gridStep
assert(library.RegisterTile(lakeTile(100, 100, 2)))
assert(library.RegisterTile(lakeTile(101, 100, 2, 1)))
assert(library.RegisterTile(lakeTile(103, 100, 3)))
assert(library.RegisterTile(lakeTile(104, 20, 3, 1)))
for _, mapID in ipairs({ 100, 101 }) do
    -- Fine or merged, a wide lake is swum straight across, and the time counts each part at its own speed.
    local seconds, deepSeconds, waypoints = travel(mapID, walkSpeeds, 36, 100, 64, 100)
    assert(#waypoints == 2 and deepSeconds == 0)
    assert(near(seconds, (span - lakeSpan) / 7 + lakeSpan / walkSpeeds.swimSpeed, 0.01))
    -- A fast mount rather goes around when the shore is near; smoothing must not cut back through the water.
    local ridden, _, around = travel(mapID, { groundSpeed = 30, swimSpeed = 4 })
    assert(#around > 2 and ridden < lakeSpan / 4 / 2)
    for index = 1, #around do
        local gridX, gridZ = around[index].worldY / gridStep, around[index].worldX / gridStep
        assert(gridZ <= 32.001 or gridX <= 40.001 or gridX >= 59.999)
    end
end
-- The default speeds are the player's own where the client gives them, else the constants.
assert(travel(100) == travel(100, walkSpeeds))
-- Walking along a shore, a fast swimmer enters the water, and a walker does not.
local swum = travel(100, swimmer, 38, 60, 38, 180)
local walked, _, alongShore = travel(100, walkSpeeds, 38, 60, 38, 180)
assert(#alongShore == 2 and near(walked, 120 * gridStep / 7) and swum < walked * 0.6)
-- Inside the lake, a fast mount leaves the water for the shore when that is faster than swimming along it.
local insideLake, _, insideRoute = travel(101, { groundSpeed = 30, swimSpeed = 4 }, 41, 60, 41, 180)
assert(#insideRoute > 2 and insideLake < 120 * gridStep / 4 / 3)
-- Deep water costs its penalty in the search, but its time is the plain swim time; a low penalty makes it worth crossing.
local shunned, shunnedDeep = travel(104, walkSpeeds)
assert(shunnedDeep == 0)
local crossed, crossedDeep = travel(104, { groundSpeed = 7, swimSpeed = 7, deepWaterPenalty = 1 })
assert(near(crossedDeep, lakeSpan / 7, 0.05) and near(crossed, span / 7, 0.01) and shunned > crossed)
local forced, forcedDeep = travel(103, walkSpeeds, 36, 110, 64, 110)
assert(near(forcedDeep, lakeSpan / walkSpeeds.swimSpeed, 0.05) and near(forced, (span - lakeSpan) / 7 + lakeSpan / walkSpeeds.swimSpeed, 0.05))
-- Invalid options and handles are refused.
for _, speeds in ipairs({ 7, { groundSpeed = 0 }, { swimSpeed = -1 }, { swimSpeed = "fast" }, { groundSpeed = math.huge }, { deepWaterPenalty = 0.5 }, { snapRadius = -1 }, { snapRadius = "far" },
    { maxFallHeight = 12.9 }, { maxFallHeight = "far" }, { maxFallHeight = math.huge } }) do
    local refused, refusedCode = library.FindPath(point(100, 36, 35), point(100, 64, 35), speeds)
    assert(refused == nil and refusedCode == "INVALID_ARGUMENT")
end
local noTime, noTimeCode = library.GetPathTime({})
assert(noTime == nil and noTimeCode == "INVALID_ARGUMENT")
local asyncTime
library.FindPathAsync(point(100, 36, 100), point(100, 64, 100), function(found) asyncTime = library.GetPathTime(found) end, nil, swimmer)
while not asyncTime do
    update()
end
assert(asyncTime == travel(100, swimmer, 36, 100, 64, 100))

-- Landmark times bound the time left from an entrance, and only on a map whose every tile has them.
do
    local surface = upvalue(core, "Surface")
    local function u16(value)
        return string.char(value % 256, math.floor(value / 256))
    end
    -- A graph without edges: entrance 1 in the first cluster, entrances 2 and 3 in the second. Their times are from the landmark, then to it.
    -- hubs optionally gives the masks of the hubs each entrance reaches and is reached by, the same in every fall tier.
    local function landmarkTile(mapID, times, milliseconds, hubs)
        local tile = makeTile(mapID, 0, "all")
        local graphOffsets, graph, timeOffsets, packed = {}, {}, {}, {}
        local graphSize, timesSize = 64, 68
        for cluster = 0, 15 do
            graphOffsets[#graphOffsets + 1], timeOffsets[#timeOffsets + 1] = u16(graphSize) .. u16(0), u16(timesSize) .. u16(0)
            local keys = cluster == 0 and { 1 } or cluster == 1 and { 2, 3 } or {}
            local block = u16(#keys)
            for _, key in ipairs(keys) do
                block = block .. u16(key) .. u16(0)
                packed[#packed + 1] = u16(times[key][1]) .. u16(times[key][2])
                timesSize = timesSize + 4
            end
            for _, key in ipairs(keys) do
                block = block .. (hubs and u16(hubs[key][1]) .. u16(hubs[key][2]) or ("\0"):rep(4)):rep(4)
            end
            block = block .. ("\0"):rep(#keys * 2) -- Edge counts.
            graph[#graph + 1], graphSize = block, graphSize + #block
        end
        tile.clusterGraph = table.concat(graphOffsets) .. table.concat(graph)
        tile.landmarkTimes = u16(1) .. u16(milliseconds or 1000) .. table.concat(timeOffsets) .. table.concat(packed)
        return tile
    end
    local walking = { 1 / 7, 1.01 / 4.7222218513489, 4.04 / 4.7222218513489 }
    local function choose(mapID, toDestination, paces)
        local firstCluster = (31 * 64 + 31) * 16
        local context = { tiles = upvalue(library.RegisterTile, "compiledTilesByIndex")[mapID], destination = { mapID = mapID }, paces = paces or walking }
        return surface.ChooseLandmarkBounds(context, firstCluster, firstCluster + 1, { [1] = -3 }, toDestination)
    end
    local function same(value, expected)
        return math.abs(value - expected) < 1e-9
    end
    local times = { { 10, 30 }, { 50, 5 }, { 52, 65535 } }

    assert(library.RegisterTile(landmarkTile(140, times)))
    assert(library.RegisterTile(landmarkTile(140, times)))
    -- From the landmark, 50 + 2 s to the destination less one unit; to it, 2 - 5 s less one unit. The first promises 41 s, the second 26 s.
    local count, entranceBytes, offsets, constants, scales = choose(140, { [2] = -2 })
    assert(count == 2 and entranceBytes == 4 and offsets[1] == 0 and offsets[2] == 2)
    assert(same(constants[1], 51) and same(scales[1], -1) and same(constants[2], -4) and same(scales[2], 1))
    -- An entrance that cannot reach the landmark leaves only the bound from it, by the nearer entrance.
    count, _, offsets, constants = choose(140, { [2] = -2, [3] = -1 })
    assert(count == 1 and offsets[1] == 0 and same(constants[1], 51))
    -- At twice every speed the stored times count half.
    count, _, _, constants, scales = choose(140, { [2] = -2 }, { walking[1] / 2, walking[2] / 2, walking[3] / 2 })
    assert(count == 2 and same(constants[1], 26.5) and same(scales[1], -0.5))
    -- Without an entrance that reaches the destination there is nothing to bound.
    assert(choose(140, {}) == 0)

    for mapID, second in pairs({ [141] = false, [142] = 500 }) do
        assert(library.RegisterTile(landmarkTile(mapID, times)))
        assert(choose(mapID, { [2] = -2 }) == 2)
        local neighbor = landmarkTile(mapID, times, second or nil)
        neighbor.tileX = 30
        neighbor.landmarkTimes = second and neighbor.landmarkTimes or nil
        assert(library.RegisterTile(neighbor))
        assert(choose(mapID, { [2] = -2 }) == 0, "landmarks used although a tile has none or others")
    end

    local short, graphless, number = landmarkTile(143, times), landmarkTile(143, times), landmarkTile(143, times)
    short.landmarkTimes, graphless.clusterGraph, number.landmarkTimes = short.landmarkTimes:sub(1, 67), nil, 1
    for _, malformed in ipairs({ short, graphless, number }) do
        local result, resultCode = library.RegisterTile(malformed)
        assert(result == nil and resultCode == "INVALID_ARGUMENT")
    end
    local changed = landmarkTile(140, { { 11, 30 }, { 50, 5 }, { 52, 65535 } })
    local result, resultCode = library.RegisterTile(changed)
    assert(result == nil and resultCode == "DUPLICATE_TILE")

    -- Hubs rule walks out: entrance 1 only leads to the first hub, 2 is in the second and 3 in the first.
    assert(library.RegisterTile(landmarkTile(144, times, nil, { { 1, 0 }, { 2, 2 }, { 1, 1 } })))
    local context = { tiles = upvalue(library.RegisterTile, "compiledTilesByIndex")[144], fallTier = 0 }
    local first = (31 * 64 + 31) * 16
    assert(not surface.IsWalkRuledOut(context, first, first + 1), "entrance 3 can be reached")
    assert(not surface.IsWalkRuledOut(context, first, first + 1, nil, { { [2] = -1, [3] = -1 } }))
    assert(surface.IsWalkRuledOut(context, first, first + 1, nil, { { [2] = -1 } }), "entrance 1 does not reach the hub that 2 reaches")
    assert(surface.IsWalkRuledOut(context, first + 1, first), "no hub reaches entrance 1")
    assert(not surface.IsWalkRuledOut(context, first, first), "a walk inside a cluster needs no entrance")
end

-- The player's current speeds are the default: the second and fourth values of GetUnitSpeed.
GetUnitSpeed = function() return 0, 14, 7, 9 end
local mounted = support.loadLibrary()
assert(mounted.RegisterTile(makeTile(110, 0, "all")))
local mountedPath = assert(mounted.FindPath(point(110, 10, 10), point(110, 60, 10)))
assert(near(mounted.GetPathTime(mountedPath), 50 * gridStep / 14))
GetUnitSpeed = nil

print("pathfinding tests passed")

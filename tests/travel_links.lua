-- Test the registration of generated travel links and the routes that use them.
local support = dofile(arg[0]:match("^(.-)[^/\\]*$") .. "support.lua")
local library = support.loadLibrary()

--- Return the travel links of a map with two flight points and one landmark, with fields replaced.
local function travelLinkData(fields)
    local data = {
        schemaVersion = support.SCHEMA_VERSION,
        sourceProduct = support.SOURCE_PRODUCT,
        sourceBuild = support.SOURCE_BUILD,
        mapID = 30,
        flightPoints = { 2, 10, 20, 0, 5, 30, 40, 0 },
        flights = { 2, 5, 100, 5, 2, 120 },
        transportStops = {},
        timeUnit = 100,
        landmarkTimes = string.rep("\0", 16),
        walkTimes = string.rep("\0", 8),
    }
    for field, value in pairs(fields or {}) do
        data[field] = value
    end
    return data
end

local function expectError(code, fields)
    local success, errorCode, message = library.RegisterTravelLinks(travelLinkData(fields))
    assert(success == nil and errorCode == code and type(message) == "string", tostring(errorCode) .. " instead of " .. code)
end

expectError("INVALID_ARGUMENT", { schemaVersion = 0 })
expectError("INVALID_ARGUMENT", { flightPoints = { 2, 10, 20 } })
expectError("INVALID_ARGUMENT", { flightPoints = {}, landmarkTimes = "", walkTimes = "" })
expectError("INVALID_ARGUMENT", { flights = { 2, 5, "far" } })
expectError("INVALID_ARGUMENT", { transportStops = { 241, 1 } })
expectError("INVALID_ARGUMENT", { transportStops = { 241, 1, 2, 10, 20, 0, 300, 60 } })
expectError("INVALID_ARGUMENT", { timeUnit = 0 })
expectError("INVALID_ARGUMENT", { landmarkTimes = "\0" })
expectError("INVALID_ARGUMENT", { walkTimes = "\0" })
expectError("INVALID_ARGUMENT", { encoding = "unknown" })
local success, errorCode = library.RegisterTravelLinks(nil)
assert(success == nil and errorCode == "INVALID_ARGUMENT")

assert(library.RegisterTravelLinks(travelLinkData()))
assert(library.RegisterTravelLinks(travelLinkData()), "the same travel links register again")
expectError("DUPLICATE_TRAVEL_LINKS", { flights = { 2, 5, 101, 5, 2, 120 } })
expectError("DUPLICATE_TRAVEL_LINKS", { walkTimes = "\1" .. string.rep("\0", 7) })
expectError("DATA_SOURCE_CONFLICT", { mapID = 31, sourceBuild = "other" })
assert(library.RegisterTravelLinks(travelLinkData({ mapID = 31 })))
assert(library.RegisterTile(support.flatTile({ mapID = 30 })), "tiles and travel links of one source register together")

-- Routes: a flat tile about 533 yd wide with flight points 2, 5 and 9 in a row along worldX, and a wall between 5 and 9.
local MAP = 40
local function at(worldX, worldY)
    return { mapID = MAP, worldX = worldX, worldY = worldY }
end
local present = {}
local WALL = 100 -- Row of cells without ground, across the whole tile.
for id = 0, 65535 do
    if math.floor(id % 16384 / 128) ~= WALL then
        present[#present + 1] = id
    end
end
local tile = support.buildTile({ mapID = MAP, present = present })
assert(library.RegisterTile(tile))
local wallX = tile.originZ + (WALL + 0.5) * 2 * support.GRID_STEP
local lowX, middleX, highX, rowY = tile.originZ + 20, tile.originZ + 300, wallX + 50, tile.originX + 200
assert(library.RegisterTravelLinks(travelLinkData({
    mapID = MAP,
    flightPoints = { 2, lowX, rowY, 0, 5, middleX, rowY, 0, 9, highX, rowY, 0 },
    flights = { 2, 5, 300, 5, 9, 150, 9, 5, 150 },
    landmarkTimes = string.rep("\0", 24),
    walkTimes = string.rep("\0", 18),
})))
local origin, destination = at(lowX, rowY + 10), at(highX, rowY + 10)
local speeds = { groundSpeed = 5, swimSpeed = 5 }
local function find(from, to, flightPoints)
    return library.FindPath(from, to, { groundSpeed = speeds.groundSpeed, swimSpeed = speeds.swimSpeed, flightPoints = flightPoints })
end
local function near(value, expected)
    return math.abs(value - expected) < 0.01
end

-- Without flights the wall leaves no route, and so do flights that lead nowhere useful, unknown IDs and false entries.
for _, flightPoints in ipairs({ false, {}, { [2] = true, [5] = true }, { [2] = true, [9] = true }, { [77] = true }, { [2] = true, [5] = false, [9] = true } }) do
    local path, code = find(origin, destination, flightPoints or nil)
    assert(path == nil and code == "NO_PATH")
end
local path, code = find(origin, destination, 5)
assert(path == nil and code == "INVALID_ARGUMENT")

-- Two flights in a row are one travel link: walk 10 yd, fly 450 yd, walk 10 yd.
local all = { [2] = true, [5] = true, [9] = true }
path = assert(find(origin, destination, all))
local waypoints = library.GetPathWaypoints(path)
assert(#waypoints == 4 and near(library.GetPathTime(path), 10 / 5 + 450 / 30 + 10 / 5))
local link = waypoints[2].travelLink
assert(link.type == "flight" and link.from == 2 and link.to == 9)
assert(waypoints[2].worldX == lowX and waypoints[3].worldX == highX)
assert(not waypoints[1].travelLink and not waypoints[3].travelLink and not waypoints[4].travelLink)
assert(next(all) and all[2] and all[5] and all[9], "the caller's table is left alone")

-- A flight has a direction: nothing flies back from 5 to 2, so the way back ends on foot.
path = assert(find(destination, origin, all))
waypoints = library.GetPathWaypoints(path)
assert(waypoints[2].travelLink.from == 9 and waypoints[2].travelLink.to == 5)
assert(near(library.GetPathTime(path), 10 / 5 + 150 / 30 + math.sqrt((middleX - lowX) ^ 2 + 100) / 5))

-- A walk faster than the flight is kept, and passes no flight point on purpose.
path = assert(find(origin, at(lowX + 20, rowY + 10), all))
waypoints = library.GetPathWaypoints(path)
assert(#waypoints == 2 and not waypoints[1].travelLink and near(library.GetPathTime(path), 4))

-- A sliced search finds the same route.
local core = support.upvalue(library.FindPath, "FindPathCore")
local findRoute = support.upvalue(library.FindPath, "Surface").FindRoute
local thread = coroutine.create(function()
    return findRoute(core, origin, destination, { groundSpeed = 5, swimSpeed = 5, flightPoints = all }, true, true)
end)
local results
repeat
    results = { coroutine.resume(thread) }
    assert(results[1], results[2])
until coroutine.status(thread) == "dead"
assert(near(library.GetPathTime(results[2]), 10 / 5 + 450 / 30 + 10 / 5))

-- Transports: a map with a dock at each side of its wall, a second map, and three loops: the neutral 241 between the maps, the Alliance's
-- 11167 with three stops, and 285 of the Horde, which has a stop on a map without data.
local WEST, EAST = 50, 51
local function on(mapID, worldX, worldY)
    return { mapID = mapID, worldX = worldX, worldY = worldY }
end
assert(library.RegisterTile(support.buildTile({ mapID = WEST, present = present })))
assert(library.RegisterTile(support.flatTile({ mapID = EAST })))
assert(library.RegisterTravelLinks(travelLinkData({
    mapID = WEST,
    flightPoints = {},
    flights = {},
    transportStops = {
        241, 1, 2, lowX, rowY, 0, 300, 60,
        285, 1, 2, lowX, rowY, 0, 300, 60,
        11167, 1, 3, lowX, rowY + 50, 0, 600, 60,
        11167, 3, 3, highX, rowY + 50, 0, 900, 60,
    },
    landmarkTimes = string.rep("\0", 32),
    walkTimes = string.rep("\0", 32),
})))
assert(library.RegisterTravelLinks(travelLinkData({
    mapID = EAST,
    flightPoints = {},
    flights = {},
    transportStops = { 241, 2, 2, lowX, rowY, 0, 600, 60, 11167, 2, 3, highX, rowY, 0, 300, 40 },
    landmarkTimes = string.rep("\0", 16),
    walkTimes = string.rep("\0", 8),
})))
local function ride(from, to, faction)
    return library.FindPath(from, to, { groundSpeed = 5, swimSpeed = 5, faction = faction })
end

path, code = ride(on(WEST, lowX, rowY + 10), on(EAST, lowX, rowY + 10))
assert(path == nil and code == "NO_COVERAGE", "no route leads to another map without transports")
path, code = ride(on(WEST, lowX, rowY + 10), on(EAST, lowX, rowY + 10), "Neutral")
assert(path == nil and code == "INVALID_ARGUMENT")

-- Half the loop of 241 is waited for: rides of 300 and 600 yd, each with 30 s to speed up and slow down, and two stops of 60 s.
local wait = (300 / 30 + 30 + 60 + 600 / 30 + 30 + 60) / 2
path = assert(ride(on(WEST, lowX, rowY + 10), on(EAST, lowX, rowY + 10), "Horde"))
waypoints = library.GetPathWaypoints(path)
assert(#waypoints == 4 and near(library.GetPathTime(path), 10 / 5 + wait + 300 / 30 + 30 + 10 / 5))
link = waypoints[2].travelLink
assert(link.type == "transport" and link.transport == 241 and link.from == 1 and link.to == 2)
assert(waypoints[2].mapID == WEST and waypoints[3].mapID == EAST)

-- Staying aboard past the second stop waits once, and stops there for its 40 s.
wait = (600 / 30 + 30 + 60 + 300 / 30 + 30 + 40 + 900 / 30 + 30 + 60) / 2
path = assert(ride(on(WEST, lowX, rowY + 60), on(WEST, highX, rowY + 60), "Alliance"))
waypoints = library.GetPathWaypoints(path)
link = waypoints[2].travelLink
assert(link.transport == 11167 and link.from == 1 and link.to == 3)
assert(near(library.GetPathTime(path), 10 / 5 + wait + 600 / 30 + 30 + 40 + 300 / 30 + 30 + 10 / 5))

-- The Horde may not use 11167, and 285 lacks a stop.
path, code = ride(on(WEST, lowX, rowY + 60), on(WEST, highX, rowY + 60), "Horde")
assert(path == nil and code == "NO_PATH")

-- Every transport at once is for debugging only.
library.DEBUG = false
path, code = ride(on(WEST, lowX, rowY + 60), on(WEST, highX, rowY + 60), "All")
assert(path == nil and code == "INVALID_ARGUMENT")
library.DEBUG = true
path = assert(ride(on(WEST, lowX, rowY + 60), on(WEST, highX, rowY + 60), "All"))
assert(library.GetPathWaypoints(path)[2].travelLink.transport == 11167)
library.DEBUG = false

-- An endpoint without a place to walk from is reported as such, not as one no transport reaches.
local message
path, code, message = library.FindPath(on(WEST, wallX, rowY), on(EAST, lowX, rowY), { groundSpeed = 5, swimSpeed = 5, faction = "Horde", snapRadius = 0 })
assert(path == nil and code == "NO_PATH" and message:find("of the origin", 1, true))
path, code, message = ride(on(WEST, lowX, rowY), on(EAST, lowX + 5000, rowY), "Horde")
assert(path == nil and code == "NO_COVERAGE" and message:find("destination tile", 1, true))

-- A path over two maps can be shown; one that changes maps without a travel link cannot.
local snapshot = support.upvalue(library.ShowPath, "SnapshotPathForDisplay")
path = assert(ride(on(WEST, lowX, rowY + 10), on(EAST, lowX, rowY + 10), "Alliance"))
assert(#assert(snapshot(path)) == 4)
library.GetPathWaypoints(path)[2].travelLink = nil
waypoints, code = snapshot(path)
assert(waypoints == nil and code == "INVALID_ARGUMENT")

print("travel link tests passed")

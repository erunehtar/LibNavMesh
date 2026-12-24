-- Test the registration of generated flights and the routes that use them.
local support = dofile(arg[0]:match("^(.-)[^/\\]*$") .. "support.lua")
local library = support.loadLibrary()

--- Return the flights of a map with two flight points and one landmark, with fields replaced.
local function flightData(fields)
    local data = {
        schemaVersion = support.SCHEMA_VERSION,
        sourceProduct = support.SOURCE_PRODUCT,
        sourceBuild = support.SOURCE_BUILD,
        mapID = 30,
        flightPoints = { 2, 10, 20, 0, 5, 30, 40, 0 },
        flights = { 2, 5, 100, 5, 2, 120 },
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
    local success, errorCode, message = library.RegisterFlights(flightData(fields))
    assert(success == nil and errorCode == code and type(message) == "string", tostring(errorCode) .. " instead of " .. code)
end

expectError("INVALID_ARGUMENT", { schemaVersion = 0 })
expectError("INVALID_ARGUMENT", { flightPoints = { 2, 10, 20 } })
expectError("INVALID_ARGUMENT", { flightPoints = {}, landmarkTimes = "", walkTimes = "" })
expectError("INVALID_ARGUMENT", { flights = { 2, 5, "far" } })
expectError("INVALID_ARGUMENT", { timeUnit = 0 })
expectError("INVALID_ARGUMENT", { landmarkTimes = "\0" })
expectError("INVALID_ARGUMENT", { walkTimes = "\0" })
expectError("INVALID_ARGUMENT", { encoding = "unknown" })
local success, errorCode = library.RegisterFlights(nil)
assert(success == nil and errorCode == "INVALID_ARGUMENT")

assert(library.RegisterFlights(flightData()))
assert(library.RegisterFlights(flightData()), "the same flights register again")
expectError("DUPLICATE_FLIGHTS", { flights = { 2, 5, 101, 5, 2, 120 } })
expectError("DUPLICATE_FLIGHTS", { walkTimes = "\1" .. string.rep("\0", 7) })
expectError("DATA_SOURCE_CONFLICT", { mapID = 31, sourceBuild = "other" })
assert(library.RegisterFlights(flightData({ mapID = 31 })))
assert(library.RegisterTile(support.flatTile({ mapID = 30 })), "tiles and flights of one source register together")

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
assert(library.RegisterFlights(flightData({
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

print("flight tests passed")

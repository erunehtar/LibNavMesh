-- Run validate_tile.lua on every generated tile of a map and check that no cluster edge hides that its path swims, split among
-- one process per logical processor, and print the totals; then check the map's travel links, when it has any.
-- usage: lua tests\validate_map.lua <data-map-dir>
local assert = assert
local byte = string.byte
local dofile = dofile
local error = error
local exit = os.exit
local floor = math.floor
local format = string.format
local ipairs = ipairs
local loadfile = loadfile
local next = next
local open = io.open
local pcall = pcall
local print = print
local tonumber = tonumber
local tostring = tostring
local type = type

local directory = arg[0]:match("^(.-)[^/\\]*$")
local support = dofile(directory .. "support.lua")
local worker = support.takeWorker()
local mapDirectory = assert(arg[1], "usage: validate_map.lua <data-map-dir>")
local tiles = support.listMapTilesBySize(mapDirectory)
local EDGE_BYTES = { [0] = 3, [3] = 5, [4] = 7 } -- Bytes per cluster edge, by the edge mode of a cluster with walked edges.
local HIGHEST_FALL = 82 -- Fall limit in yards that allows every edge.
local SWIM_TOLERANCE = 5 -- Yards a dry edge's path may swim: rounding decides which side of a shore a segment along a sample line touches.

--- Return a function that checks the dry cluster edges of a tile: the library must not measure swimming along the stored path of an edge
--- that stores none, or the search takes water for ground. Paths that the library would refuse, and so search again, are only counted.
--- @return fun(tileY: integer, tileX: integer): integer, integer CheckEdges Returns the dry paths measured and refused.
local function CreateEdgeCheck()
    -- The map's ID is only in its tiles, so a first copy of the library reads one.
    local probe = support.loadLibrary()
    assert(loadfile(tiles[#tiles].path))()
    local mapID = next((support.upvalue(probe.RegisterTile, "compiledTilesByIndex")))

    local library = support.loadLibrary()
    local libStub = LibStub
    local mapTiles = support.loadMapDataOnDemand(library, mapID, mapDirectory)
    local core = support.upvalue(library.FindPath, "FindPathCore")
    local surface = support.upvalue(core, "Surface")
    local getClusterBlock = support.upvalue(surface.GetHopPath, "GetClusterBlock")
    local costScale = support.upvalue(surface.GetHopPath, "CLUSTER_COST_SCALE")
    local paces = surface.GetPaces()
    local fallLimit, fallTier = surface.GetFallLimit({ maxFallHeight = HIGHEST_FALL })

    return function(tileY, tileX)
        LibStub = libStub -- validate_tile.lua replaces it.
        local tileIndex = tileY * 64 + tileX
        local measured, refused = 0, 0
        for cluster = tileIndex * 16, tileIndex * 16 + 15 do
            local context = surface.CreateContext({ mapID = mapID, worldX = 0, worldY = 0 }, paces, fallLimit, fallTier, false)
            local block = getClusterBlock(mapTiles, cluster)
            for source = 1, block and block.mode ~= 1 and block.mode ~= 2 and #block.keys or 0 do
                local data, from, edgeBytes = block.data, block.keys[source], EDGE_BYTES[block.mode]
                local offset = block.rows[source] + block.countBytes
                local countLow, countHigh = byte(data, offset - 1, offset) -- The last count holds every edge.
                for edgeOffset = offset, offset + (countLow + countHigh * 256) * edgeBytes - 1, edgeBytes do
                    local low, middle, high, swimLow, swimHigh, deepLow, deepHigh = byte(data, edgeOffset + 1, edgeOffset + edgeBytes)
                    if (swimLow or 0) + (swimHigh or 0) + (deepLow or 0) + (deepHigh or 0) == 0 then
                        local to = block.keys[low + middle % 2 * 256 + 1]
                        -- The path is found by its edge's cost, so this is the search's own expression.
                        local cost = (floor(middle / 2) + high * 128) * (paces[1] * costScale)
                        context.travel = { walked = 0, swum = 0, deep = 0, longestDeep = 0 }
                        local path = surface.ExpandHop(context, from, to, cluster, { [from] = 0, [to] = -cost })
                        if type(path) == "table" and path.points then
                            measured = measured + 1
                            if context.travel.swum > SWIM_TOLERANCE then
                                error(format("the edge from %.0f to %.0f of cluster %d stores no swimming, but its path swims %.2f yd",
                                    from, to, cluster, context.travel.swum))
                            end
                        else
                            refused = refused + 1
                        end
                    end
                end
            end
        end
        return measured, refused
    end
end

if worker then
    local validate = assert(loadfile(directory .. "validate_tile.lua"))
    local checkEdges = CreateEdgeCheck()
    local summary
    local lines = {}
    _G.print = function(text)
        summary = text
    end
    for item in support.claimItems(worker, #tiles) do
        local path = tiles[item].path
        local valid, message = pcall(validate, path)
        if valid then
            local measured, refused
            valid, measured, refused = pcall(checkEdges, tiles[item].tileY, tiles[item].tileX)
            message = measured
            summary = valid and format("%s, %d dry edges measured, %d not", summary, measured, refused)
        end
        local line = valid and "valid\t" .. summary or "invalid\t" .. path .. ": " .. tostring(message)
        lines[#lines + 1] = line:gsub("\n", " ")
    end
    support.finishWorker(lines)
end

local totals, summary, valid, failures = {}, nil, 0, {}
for _, output in ipairs(support.runWorkers(#tiles)) do
    for result, text in output:gmatch("(%l+)\t([^\n]+)") do
        if result == "valid" then
            valid = valid + 1
            summary = text:gsub("^.-: ", "")
            local position = 0
            for number in summary:gmatch("%d+") do
                position = position + 1
                totals[position] = (totals[position] or 0) + tonumber(number)
            end
        else
            failures[#failures + 1] = text
        end
    end
end
assert(valid + #failures == #tiles, "the workers did not check every tile")
for _, failure in ipairs(failures) do
    print("invalid tile " .. failure)
end

-- The totals take the places of the numbers in a tile's own summary.
local position = 0
local text = summary and summary:gsub("%d+", function()
    position = position + 1
    return format("%.0f", totals[position])
end) or ""
print(format("%s: %d of %d tiles passed: %s", mapDirectory, valid, #tiles, text))

--- Check a map's travel links: that they register, that their flight points are in order of their IDs on tiles of the map, that each flight
--- joins two of them, and that the stops of transports are on tiles of the map and in order.
--- @param path string Generated travel link file.
--- @return string summary
local function ValidateTravelLinks(path)
    local library = support.loadLibrary()
    assert(loadfile(path))()
    local _, data = next((support.upvalue(library.RegisterTravelLinks, "mapTravelLinks")))
    local onMap = {}
    for _, tile in ipairs(tiles) do
        onMap[tile.tileY * 64 + tile.tileX] = true
    end
    local points, known, last = data.flightPoints, {}, 0
    for index = 1, #points, 4 do
        local id, worldX, worldY = points[index], points[index + 1], points[index + 2]
        assert(id > last, "flight point " .. id .. " is out of order")
        assert(onMap[floor(32 - worldY / support.TILE_SIZE) * 64 + floor(32 - worldX / support.TILE_SIZE)], "flight point " .. id .. " is on no tile")
        known[id], last = true, id
    end
    for index = 1, #data.flights, 3 do
        local from, to, yards = data.flights[index], data.flights[index + 1], data.flights[index + 2]
        assert(known[from] and known[to] and from ~= to and yards > 0, "flight " .. from .. " to " .. to .. " is invalid")
    end
    local stops, lastPath, lastNumber = data.transportStops, 0, 0
    for index = 1, #stops, 8 do
        local path, number, count, worldX, worldY = stops[index], stops[index + 1], stops[index + 2], stops[index + 3], stops[index + 4]
        assert(path > lastPath or (path == lastPath and number > lastNumber), "stop " .. number .. " of transport " .. path .. " is out of order")
        assert(number >= 1 and number <= count and stops[index + 6] > 0 and stops[index + 7] > 0, "stop " .. number .. " of transport " .. path .. " is invalid")
        assert(onMap[floor(32 - worldY / support.TILE_SIZE) * 64 + floor(32 - worldX / support.TILE_SIZE)], "stop " .. number .. " of transport " .. path .. " is on no tile")
        lastPath, lastNumber = path, number
    end
    return format("%d flights between %d flight points and %d transport stops passed", #data.flights / 3, #points / 4, #stops / 8)
end

local travelLinksPath = mapDirectory .. "/travel_links.lua"
local travelLinksFile = open(travelLinksPath)
local travelLinksValid = true
if travelLinksFile then
    travelLinksFile:close()
    local message
    travelLinksValid, message = pcall(ValidateTravelLinks, travelLinksPath)
    print(travelLinksPath .. ": " .. (travelLinksValid and message or "invalid: " .. tostring(message)))
end
exit(#failures == 0 and travelLinksValid and 0 or 1)

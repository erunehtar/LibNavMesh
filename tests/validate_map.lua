-- Run validate_tile.lua on every generated tile of a map, split among one process per logical processor, and print the totals; then
-- check the map's travel links, when it has any.
-- usage: lua tests\validate_map.lua <data-map-dir>
local assert = assert
local dofile = dofile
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

local directory = arg[0]:match("^(.-)[^/\\]*$")
local support = dofile(directory .. "support.lua")
local worker = support.takeWorker()
local mapDirectory = assert(arg[1], "usage: validate_map.lua <data-map-dir>")
local tiles = support.listMapTilesBySize(mapDirectory)

if worker then
    local validate = assert(loadfile(directory .. "validate_tile.lua"))
    local summary
    local lines = {}
    _G.print = function(text)
        summary = text
    end
    for item in support.claimItems(worker, #tiles) do
        local path = tiles[item].path
        local valid, message = pcall(validate, path)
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

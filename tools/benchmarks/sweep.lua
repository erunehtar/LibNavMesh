-- Run many random synchronous queries on one map's generated data and count their outcomes, to catch routes the search
-- finds but route assembly cannot walk: every "failed walkability verification" outcome is a bug, listed with its endpoints.
-- Origins are uniform over random registered tiles; each destination lies at a random bearing up to the radius away.
-- usage: lua tools\benchmarks\sweep.lua <data-map-dir> <map-id> [count] [seed] [radius]
local assert = assert
local clock = os.clock
local cos = math.cos
local exit = os.exit
local format = string.format
local ipairs = ipairs
local pairs = pairs
local pi = math.pi
local print = print
local random = math.random
local randomseed = math.randomseed
local sin = math.sin
local sort = table.sort
local tonumber = tonumber

local USAGE = "usage: sweep.lua <data-map-dir> <map-id> [count] [seed] [radius]"
local TILE_SIZE = 1600 / 3 -- Yards per side of a map tile.
local WORLD_TILE_CENTER = 32 -- Tile coordinate of the world origin.
local VERIFICATION_FAILURE = "the found route failed walkability verification"

local dataDirectory = assert(arg[1], USAGE)
local mapID = assert(tonumber(arg[2]), USAGE)
local count = tonumber(arg[3]) or 2000
local seed = tonumber(arg[4]) or 11
local radius = tonumber(arg[5]) or 600

local support = dofile(arg[0]:match("^(.-)[^/\\]*$") .. "../../tests/support.lua")
local library = support.loadLibrary()
local core = support.upvalue(library.FindPath, "FindPathCore")
support.loadMapData(dataDirectory)
local tiles = assert(support.upvalue(library.RegisterTile, "compiledTiles")[mapID], "no tiles loaded for the map ID")
local keys = {}
for key in pairs(tiles) do
    keys[#keys + 1] = key
end
sort(keys)

randomseed(seed)
local outcomes, failures, elapsed = {}, {}, 0
for _ = 1, count do
    local tileY, tileX = keys[random(#keys)]:match("^(%d+)_(%d+)$")
    local originX = (WORLD_TILE_CENTER - tileX - random()) * TILE_SIZE
    local originY = (WORLD_TILE_CENTER - tileY - random()) * TILE_SIZE
    local bearing, distance = random() * 2 * pi, random() * radius
    local origin = { mapID = mapID, worldX = originX, worldY = originY }
    local destination = { mapID = mapID, worldX = originX + distance * cos(bearing), worldY = originY + distance * sin(bearing) }
    local start = clock()
    local path, code, message = core(origin, destination, nil, false)
    elapsed = elapsed + clock() - start
    local outcome = path and "path" or code .. ": " .. message:gsub("%d+", "N")
    outcomes[outcome] = (outcomes[outcome] or 0) + 1
    if message == VERIFICATION_FAILURE then
        failures[#failures + 1] = format("%.3f %.3f %.3f %.3f", origin.worldX, origin.worldY, destination.worldX, destination.worldY)
    end
end

local names = {}
for outcome in pairs(outcomes) do
    names[#names + 1] = outcome
end
sort(names)
print(format("%s: %d queries (seed %d, up to %d yd) in %.0f ms", dataDirectory, count, seed, radius, elapsed * 1000))
for _, outcome in ipairs(names) do
    print(format("  %6d  %s", outcomes[outcome], outcome))
end
for _, failure in ipairs(failures) do
    print("  verification failure: " .. failure)
end
exit(#failures == 0 and 0 or 1)

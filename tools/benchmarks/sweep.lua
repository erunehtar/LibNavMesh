-- Run many random synchronous queries on one map's generated data and count their outcomes, to catch routes the search
-- finds but route assembly cannot walk: every "failed walkability verification" outcome is a bug, listed with its endpoints.
-- Origins are uniform over random registered tiles; each destination lies at a random bearing up to the radius away.
-- The queries are split among one process per logical processor, so the search time printed, the sum over the queries, is not
-- comparable with measure.lua.
-- usage: lua tools\benchmarks\sweep.lua <data-map-dir> <map-id> [count] [seed] [radius] [maxFallHeight]
local assert = assert
local clock = os.clock
local ceil = math.ceil
local cos = math.cos
local exit = os.exit
local format = string.format
local ipairs = ipairs
local min = math.min
local pairs = pairs
local pi = math.pi
local print = print
local random = math.random
local randomseed = math.randomseed
local sin = math.sin
local sort = table.sort
local tonumber = tonumber

local USAGE = "usage: sweep.lua <data-map-dir> <map-id> [count] [seed] [radius] [maxFallHeight]"
local TILE_SIZE = 1600 / 3 -- Yards per side of a map tile.
local WORLD_TILE_CENTER = 32 -- Tile coordinate of the world origin.
local QUERIES_PER_ITEM = 5 -- Consecutive queries a worker process takes at a time.
local VERIFICATION_FAILURE = "the found route failed walkability verification"

local support = dofile(arg[0]:match("^(.-)[^/\\]*$") .. "../../tests/support.lua")
local worker = support.takeWorker()
local dataDirectory = assert(arg[1], USAGE)
local mapID = assert(tonumber(arg[2]), USAGE)
local count = tonumber(arg[3]) or 2000
local seed = tonumber(arg[4]) or 11
local radius = tonumber(arg[5]) or 600
local options = { maxFallHeight = tonumber(arg[6]) } -- Empty, for the default limit, when not given.

local itemCount = ceil(count / QUERIES_PER_ITEM)

--- Run this worker's queries and return a line per query: its number, time in milliseconds, outcome and endpoints.
--- @return string[] lines
local function RunQueries()
    local library = support.loadLibrary()
    local core = support.upvalue(library.FindPath, "FindPathCore")
    support.loadMapData(dataDirectory)
    local tiles = assert(support.upvalue(library.RegisterTile, "compiledTiles")[mapID], "no tiles loaded for the map ID")
    local keys = {}
    for key in pairs(tiles) do
        keys[#keys + 1] = key
    end
    sort(keys)

    -- Every worker draws all the queries, so that they depend on the seed alone.
    randomseed(seed)
    local queries = {}
    for index = 1, count do
        local tileY, tileX = keys[random(#keys)]:match("^(%d+)_(%d+)$")
        local originX = (WORLD_TILE_CENTER - tileX - random()) * TILE_SIZE
        local originY = (WORLD_TILE_CENTER - tileY - random()) * TILE_SIZE
        local bearing, distance = random() * 2 * pi, random() * radius
        queries[index] = {
            origin = { mapID = mapID, worldX = originX, worldY = originY },
            destination = { mapID = mapID, worldX = originX + distance * cos(bearing), worldY = originY + distance * sin(bearing) },
        }
    end

    local lines = {}
    for item in support.claimItems(worker, itemCount) do
        for index = (item - 1) * QUERIES_PER_ITEM + 1, min(item * QUERIES_PER_ITEM, count) do
            local origin, destination = queries[index].origin, queries[index].destination
            local start = clock()
            local path, code, message = core(origin, destination, options, false)
            local milliseconds = (clock() - start) * 1000
            local outcome = path and "path" or code .. ": " .. message:gsub("%d+", "N")
            lines[#lines + 1] = format("%d\t%.3f\t%s\t%.3f %.3f %.3f %.3f", index, milliseconds, outcome,
                origin.worldX, origin.worldY, destination.worldX, destination.worldY)
        end
    end
    return lines
end

if worker then
    support.finishWorker(RunQueries())
end

local outcomes, failures, elapsed, finished = {}, {}, 0, 0
for _, output in ipairs(support.runWorkers(itemCount)) do
    for index, milliseconds, outcome, endpoints in output:gmatch("(%d+)\t([%d.]+)\t([^\t\n]+)\t([^\n]+)") do
        finished = finished + 1
        elapsed = elapsed + milliseconds
        outcomes[outcome] = (outcomes[outcome] or 0) + 1
        if outcome:find(VERIFICATION_FAILURE, 1, true) then
            failures[#failures + 1] = { index = tonumber(index), endpoints = endpoints }
        end
    end
end
assert(finished == count, "the workers did not run every query")
sort(failures, function(left, right) return left.index < right.index end)

local names = {}
for outcome in pairs(outcomes) do
    names[#names + 1] = outcome
end
sort(names)
print(format("%s: %d queries (seed %d, up to %d yd), %.0f ms of search", dataDirectory, count, seed, radius, elapsed))
for _, outcome in ipairs(names) do
    print(format("  %6d  %s", outcomes[outcome], outcome))
end
for _, failure in ipairs(failures) do
    print("  verification failure: " .. failure.endpoints)
end
exit(#failures == 0 and 0 or 1)

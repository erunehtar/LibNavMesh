-- Run one library file's path search and print every waypoint with 17 significant digits, to compare two versions of the library.
-- Timing and memory go to stderr. With sample, so does a profile of Lua instructions per function, which slows the search.
-- usage: lua tools\benchmarks\compare_libraries.lua <library.lua> <data-dir> <none|sample> [originX originY goalX goalY]
local assert = assert
local clock = os.clock
local collectgarbage = collectgarbage
local dofile = dofile
local format = string.format
local getinfo = debug.getinfo
local pairs = pairs
local sethook = debug.sethook
local sort = table.sort
local stderr = io.stderr
local stderrWrite = stderr.write
local tonumber = tonumber
local tostring = tostring
local write = io.write

local source = assert(arg[1], "expected library source path")
local dataDirectory = assert(arg[2], "expected data directory")
local profiling = assert(arg[3], "expected none or sample")
assert(profiling == "none" or profiling == "sample", "expected none or sample")
local COORDINATE_START = 4 -- Argument of the first coordinate.
assert(#arg == COORDINATE_START - 1 or #arg == COORDINATE_START + 3, "provide either all four coordinates or none")
local function coordinate(index, default)
    local value = arg[COORDINATE_START + index]
    if not value then
        return default
    end
    return assert(tonumber(value), "coordinates must be numeric")
end
local origin = { mapID = 0, worldX = coordinate(0, -9143.166), worldY = coordinate(1, 376.158) }
local destination = { mapID = 0, worldX = coordinate(2, -7952.633), worldY = coordinate(3, -1139.558) }

local support = dofile(arg[0]:match("^(.-)[^/\\]*$") .. "../../tests/support.lua")
local library = support.loadLibrary({ path = source })
local loadStarted = clock()
local count = support.loadMapData(dataDirectory)
assert(count > 0, "no tiles loaded")
local loadTime = clock() - loadStarted
local samples = {}
local function sample()
    local info = getinfo(2, "Sn")
    local key = format("%s:%d %s", info.short_src, info.linedefined, info.name or "?")
    samples[key] = (samples[key] or 0) + 1
end

collectgarbage("collect")
local memory = collectgarbage("count")
if profiling == "sample" then
    sethook(sample, "", 10000)
end
local started = clock()
local path, code, message = library.FindPath(origin, destination)
local elapsed = clock() - started
sethook()
assert(path, tostring(code) .. ": " .. tostring(message))
local points = assert(library.GetPathWaypoints(path))
stderrWrite(stderr, format("tiles=%d load=%.0fms query=%.0fms points=%d memory_delta=%.1fMiB\n",
    count, loadTime * 1000, elapsed * 1000, #points, (collectgarbage("count") - memory) / 1024))
if profiling == "sample" then
    local ranked = {}
    for key, value in pairs(samples) do
        ranked[#ranked + 1] = { key = key, value = value }
    end
    sort(ranked, function(a, b) return a.value > b.value end)
    for index = 1, #ranked do
        stderrWrite(stderr, format("%7d %s\n", ranked[index].value, ranked[index].key))
    end
end
for index = 1, #points do
    local point = points[index]
    write(format("%d %.17g %.17g\n", point.mapID, point.worldX, point.worldY))
end

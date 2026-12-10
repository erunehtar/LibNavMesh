-- usage: lua tools\benchmark_pathfinding.lua <library.lua> <data-dir> <planar|ascent> <sync|sliced> <sample|none> [originX originY goalX goalY]
local assert = assert
local clock = os.clock
local collectgarbage = collectgarbage
local create = coroutine.create
local format = string.format
local getinfo = debug.getinfo
local getupvalue = debug.getupvalue
local huge = math.huge
local lines = io.lines
local loadfile = loadfile
local match = string.match
local pairs = pairs
local resume = coroutine.resume
local sethook = debug.sethook
local setmetatable = setmetatable
local sort = table.sort
local status = coroutine.status
local stderr = io.stderr
local stderrWrite = stderr.write
local tonumber = tonumber
local tostring = tostring
local write = io.write

local source = assert(arg[1], "expected library source path")
local dataDirectory = assert(arg[2], "expected data directory")
local costName = assert(arg[3], "expected planar or ascent")
local execution = assert(arg[4], "expected sync or sliced")
local profiling = assert(arg[5], "expected sample or none")
assert(costName == "planar" or costName == "ascent")
assert(execution == "sync" or execution == "sliced")
assert(profiling == "sample" or profiling == "none")
assert((not arg[6] and not arg[7] and not arg[8] and not arg[9]) or (arg[6] and arg[7] and arg[8] and arg[9]),
    "provide either all four coordinates or none")
local function coordinate(index, default)
    if not arg[index] then
        return default
    end
    return assert(tonumber(arg[index]), "coordinates must be numeric")
end
local origin = { mapID = 0, worldX = coordinate(6, -9143.166), worldY = coordinate(7, 376.158) }
local destination = { mapID = 0, worldX = coordinate(8, -7952.633), worldY = coordinate(9, -1139.558) }

local library = {}
LibStub = setmetatable({ NewLibrary = function() return library end }, { __call = function() return library end })
C_Map = {}
SlashCmdList = {}
assert(loadfile(source))("LibNavMesh")

local core
for index = 1, huge do
    local name, value = getupvalue(library.FindPath, index)
    assert(name, "missing FindPathCore upvalue")
    if name == "FindPathCore" then
        core = value
        break
    end
end
local count = 0
local loadStarted = clock()
for line in lines(dataDirectory .. "\\tiles.xml") do
    local filename = match(line, 'file="(tile_%d+_%d+%.lua)"')
    if filename then
        assert(loadfile(dataDirectory .. "\\" .. filename))()
        count = count + 1
    end
end
assert(count > 0, "no tiles loaded")
local loadTime = clock() - loadStarted
local cost = costName == "ascent" and library.PathCost.LEAST_ASCENT or library.PathCost.PLANAR_DISTANCE
local samples = {}
local function sample()
    local info = getinfo(2, "Sn")
    local key = format("%s:%d %s", info.short_src, info.linedefined, info.name or "?")
    samples[key] = (samples[key] or 0) + 1
end

collectgarbage("collect")
local memory = collectgarbage("count")
local thread = create(function() return core(origin, destination, cost, execution == "sliced", true) end)
if profiling == "sample" then
    sethook(thread, sample, "", 10000)
end
local yields = 0
local started = clock()
local path
repeat
    local ok, value, code, message = resume(thread)
    assert(ok, tostring(value))
    if status(thread) == "dead" then
        assert(value, tostring(code) .. ": " .. tostring(message))
        path = value
    else
        yields = yields + 1
    end
until status(thread) == "dead"
local elapsed = clock() - started
sethook(thread)
local points = assert(library.GetPathWaypoints(path))
stderrWrite(stderr, format("tiles=%d load=%.3fs query=%.3fs yields=%d points=%d memory_delta=%.1fMiB\n",
    count, loadTime, elapsed, yields, #points, (collectgarbage("count") - memory) / 1024))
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

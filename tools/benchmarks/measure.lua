-- Measure the four performance axes on one map's generated data: synchronous query time and allocation per query on every
-- benchmark route, the library's memory after loading every tile, and the map's data size on disk.
-- usage: lua tools\benchmarks\measure.lua <data-map-dir> [runs]
local assert = assert
local clock = os.clock
local collectgarbage = collectgarbage
local dofile = dofile
local format = string.format
local ipairs = ipairs
local lines = io.lines
local max = math.max
local min = math.min
local open = io.open
local print = print
local sort = table.sort
local tonumber = tonumber
local tostring = tostring
local unpack = unpack

local dataDirectory = assert(arg[1], "usage: measure.lua <data-map-dir> [runs]")
local runs = tonumber(arg[2]) or 11
local ROUTES = {
    { name = "stormwind-blackrock", -9143.166, 376.158, -7952.633, -1139.558 },
    { name = "stratholme-thandol", 3278.867, -3379.094, -2238.133, -2454.267 },
    { name = "plaguelands-stranglethorn", 3278.867, -3379.094, -14244.513, 325.602 },
}

local support = dofile(arg[0]:match("^(.-)[^/\\]*$") .. "../../tests/support.lua")
collectgarbage("collect")
local emptyMemory = collectgarbage("count")
local library = support.loadLibrary()
local core = support.upvalue(library.FindPath, "FindPathCore")
local cost = library.PathCost.PLANAR_DISTANCE

-- Size on disk of the map's tile files and manifest.
local function fileSize(path)
    local file = assert(open(path, "rb"))
    local size = file:seek("end")
    file:close()
    return size
end
local diskBytes = fileSize(dataDirectory .. "\\tiles.xml")
for line in lines(dataDirectory .. "\\tiles.xml") do
    local filename = line:match('file="(tile_%d+_%d+%.lua)"')
    if filename then
        diskBytes = diskBytes + fileSize(dataDirectory .. "\\" .. filename)
    end
end

local loaded = support.loadMapData(dataDirectory)
collectgarbage("collect")
collectgarbage("collect")
local loadedMemory = collectgarbage("count")
print(format("%s: %d tiles; initial footprint %.1f MiB (library and tiles); disk %.1f MiB",
    dataDirectory, loaded, (loadedMemory - emptyMemory) / 1024, diskBytes / 1048576))

local function query(route)
    local origin = { mapID = 0, worldX = route[1], worldY = route[2] }
    local destination = { mapID = 0, worldX = route[3], worldY = route[4] }
    return core(origin, destination, cost, false, true)
end

local function median(values)
    local copy = {}
    for index, value in ipairs(values) do
        copy[index] = value
    end
    sort(copy)
    return copy[(#copy + 1) / 2] or (copy[#copy / 2] + copy[#copy / 2 + 1]) / 2
end

for _, route in ipairs(ROUTES) do
    -- The first query decodes the cluster blocks it touches and keeps them, so warm the cache before measuring.
    local path, errorCode, errorMessage = query(route)
    local outcome = path and format("%d points", #library.GetPathWaypoints(path)) or (tostring(errorCode) .. ": " .. tostring(errorMessage))
    local times, allocations = {}, {}
    for run = 1, runs do
        collectgarbage("collect")
        collectgarbage("stop")
        local before = collectgarbage("count")
        local started = clock()
        query(route)
        times[run] = (clock() - started) * 1000
        allocations[run] = (collectgarbage("count") - before) / 1024
        collectgarbage("restart")
    end
    print(format("  %-26s %7.1f ms (%.1f-%.1f)  %6.2f MiB/query  %s", route.name, median(times),
        min(unpack(times)), max(unpack(times)), median(allocations), outcome))
end

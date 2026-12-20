-- Measure route quality over a set of queries, and compare two runs of it, to judge a change that alters routes or to prove one
-- leaves them unchanged.
-- run writes one line per query, in query order: its number, the travel time in seconds (-1 without a route) and either every
-- waypoint as "worldX worldY kind" separated by semicolons, or the failure. A waypoint's kind is 0 on the ground, 1 on a layer
-- piece, 2 where the route changes between the ground and a piece, 3 at the mouth of a slide. Two runs of a library that leaves
-- routes unchanged write identical files.
-- compare reports routes lost and gained, the spread of travel-time ratios, the slowest changes and small kinks: a left and a
-- right turn of over 10 degrees each among legs under 2 yd, one of them at least 25 degrees, other than at a slide.
-- usage: lua tools\benchmarks\quality.lua run <library.lua> <data-map-dir> <map-id> <queries.txt> <output.txt>
--        lua tools\benchmarks\quality.lua compare <before.txt> <after.txt> [worst]
local assert = assert
local atan2 = math.atan2
local ceil = math.ceil
local concat = table.concat
local deg = math.deg
local dofile = dofile
local error = error
local floor = math.floor
local format = string.format
local ipairs = ipairs
local lines = io.lines
local min = math.min
local open = io.open
local print = print
local setupvalue = debug.setupvalue
local sort = table.sort
local sqrt = math.sqrt
local tonumber = tonumber
local tostring = tostring

local USAGE = "usage: quality.lua run <library.lua> <data-map-dir> <map-id> <queries.txt> <output.txt>\n"
    .. "       quality.lua compare <before.txt> <after.txt> [worst]"
local QUERIES_PER_ITEM = 5 -- Consecutive queries a worker process takes at a time.
local KIND = { GROUND = 0, PIECE = 1, CHANGE = 2, SLIDE = 3 } -- Waypoint kinds written by run.
local KINK = {
    LEG = 2, -- Legs shorter than this, in yards, may form a kink.
    TURN = 10, -- Each way's turn must exceed this, in degrees.
    SHARP = 25, -- And one turn must reach this, in degrees.
}
local TIME_EPSILON = 1e-9 -- Added to both times of a ratio, so a zero-length route compares as equal.
local DEFAULT_WORST = 10 -- Slowest changes listed by compare.

local support = dofile(arg[0]:match("^(.-)[^/\\]*$") .. "../../tests/support.lua")
local worker = support.takeWorker()

--- Read a query file: one query per line, "originX originY destinationX destinationY".
--- @param path string Query file.
--- @return number[][] queries
local function ReadQueries(path)
    local queries = {}
    for line in lines(path) do
        local originX, originY, destinationX, destinationY = line:match("^(%S+) (%S+) (%S+) (%S+)")
        if originX then
            queries[#queries + 1] = { tonumber(originX), tonumber(originY), tonumber(destinationX), tonumber(destinationY) }
        end
    end
    return queries
end

--- Return a route point's kind.
--- @param point LibNavMesh.RoutePoint
--- @return integer kind
local function PointKind(point)
    if point.slideTo then
        return KIND.SLIDE
    end
    local inSurface, outSurface = point.inSurface or point.outSurface, point.outSurface or point.inSurface
    if inSurface == 0 and outSurface == 0 then
        return KIND.GROUND
    elseif inSurface == 0 or outSurface == 0 then
        return KIND.CHANGE
    end
    return KIND.PIECE
end

--- Run this worker's share of the queries and return their lines, keyed by query number.
local function RunQueries(libraryPath, dataDirectory, mapID, queries)
    local library = support.loadLibrary({ path = libraryPath })
    support.loadMapData(dataDirectory)

    -- The route of the last smoothing, which on success is the one the path's waypoints are copied from.
    local core = support.upvalue(library.FindPath, "FindPathCore")
    local smoothPath, smoothIndex = support.upvalue(core, "SmoothPath")
    local route
    setupvalue(core, smoothIndex, function(...)
        route = smoothPath(...)
        return route
    end)

    local results = {}
    for item in support.claimItems(worker, ceil(#queries / QUERIES_PER_ITEM)) do
        for index = (item - 1) * QUERIES_PER_ITEM + 1, min(item * QUERIES_PER_ITEM, #queries) do
            local query = queries[index]
            route = nil
            local path, code, message = library.FindPath({ mapID = mapID, worldX = query[1], worldY = query[2] },
                { mapID = mapID, worldX = query[3], worldY = query[4] })
            if path then
                local waypoints = library.GetPathWaypoints(path)
                assert(route and #route == #waypoints, "the route smoothed last is not the path returned")
                local parts = {}
                for pointIndex, point in ipairs(waypoints) do
                    parts[pointIndex] = format("%.4f %.4f %d", point.worldX, point.worldY, PointKind(route[pointIndex]))
                end
                results[#results + 1] = format("%d\t%.4f\t%s", index, (library.GetPathTime(path)), concat(parts, ";"))
            else
                results[#results + 1] = format("%d\t-1\t%s: %s", index, tostring(code), tostring(message))
            end
        end
    end
    return results
end

--- Read a file written by run.
--- @param path string
--- @return table<integer, { seconds: number, points: number[][]? }> routes By query number.
--- @return integer count Queries in the file.
local function ReadRoutes(path)
    local routes, count = {}, 0
    for line in lines(path) do
        local index, seconds, rest = line:match("^(%d+)\t(%S+)\t(.*)$")
        index, seconds = assert(tonumber(index), "malformed line: " .. line), tonumber(seconds)
        local route = { seconds = seconds }
        if seconds >= 0 then
            local points = {}
            for x, y, kind in rest:gmatch("([^%s;]+) ([^%s;]+) (%d+)") do
                points[#points + 1] = { tonumber(x), tonumber(y), tonumber(kind) }
            end
            route.points = points
        end
        routes[index] = route
        count = count + 1
    end
    return routes, count
end

--- Count a route's small kinks other than at slides.
--- @param points number[][] Waypoints as { worldX, worldY, kind }.
--- @return integer kinks
local function CountKinks(points)
    -- legs[i] joins points[i] and points[i + 1].
    local legs = {}
    for index = 1, #points - 1 do
        local deltaX, deltaY = points[index + 1][1] - points[index][1], points[index + 1][2] - points[index][2]
        legs[index] = sqrt(deltaX * deltaX + deltaY * deltaY)
    end
    local legCount, kinks, index = #legs, 0, 2
    while index <= legCount do
        if legs[index] < KINK.LEG or legs[index - 1] < KINK.LEG then
            -- A run of short legs, and the turns at the points inside it and at its ends.
            local first = legs[index] < KINK.LEG and index or index - 1
            local last = first
            while last <= legCount and legs[last] < KINK.LEG do
                last = last + 1
            end
            local left, right, sharpest, slide = 0, 0, 0, false
            for pointIndex = first > 2 and first or 2, min(last, legCount) do
                local before, point, after = points[pointIndex - 1], points[pointIndex], points[pointIndex + 1]
                local inX, inY = point[1] - before[1], point[2] - before[2]
                local outX, outY = after[1] - point[1], after[2] - point[2]
                local turn = deg(atan2(inX * outY - inY * outX, inX * outX + inY * outY))
                left = turn > left and turn or left
                right = turn < right and turn or right
                local size = turn < 0 and -turn or turn
                sharpest = size > sharpest and size or sharpest
                slide = slide or point[3] == KIND.SLIDE
            end
            if sharpest >= KINK.SHARP and left > KINK.TURN and right < -KINK.TURN and not slide then
                kinks = kinks + 1
            end
            index = last + 1
        else
            index = index + 1
        end
    end
    return kinks
end

--- Return the value at a fraction of a sorted list.
local function Quantile(sorted, fraction)
    return sorted[1 + floor(fraction * (#sorted - 1))]
end

local function Compare(beforePath, afterPath, worstCount)
    local before, beforeCount = ReadRoutes(beforePath)
    local after, afterCount = ReadRoutes(afterPath)
    assert(beforeCount == afterCount, format("the files hold %d and %d queries", beforeCount, afterCount))
    local ratios, changes, lost, gained = {}, {}, {}, {}
    local both, beforeTotal, afterTotal = 0, 0, 0
    local beforeKinks, afterKinks, beforePoints, afterPoints = 0, 0, 0, 0
    for index = 1, beforeCount do
        local old, new = assert(before[index], "missing query " .. index), assert(after[index], "missing query " .. index)
        if old.points then
            beforeKinks = beforeKinks + CountKinks(old.points)
        end
        if new.points then
            afterKinks = afterKinks + CountKinks(new.points)
        end
        if old.points and new.points then
            both = both + 1
            beforeTotal, afterTotal = beforeTotal + old.seconds, afterTotal + new.seconds
            beforePoints, afterPoints = beforePoints + #old.points, afterPoints + #new.points
            ratios[both] = (new.seconds + TIME_EPSILON) / (old.seconds + TIME_EPSILON)
            changes[both] = { index = index, old = old.seconds, new = new.seconds }
        elseif old.points then
            lost[#lost + 1] = index
        elseif new.points then
            gained[#gained + 1] = index
        end
    end
    print(format("%d queries: %d routed by both, %d lost, %d gained", beforeCount, both, #lost, #gained))
    if #lost > 0 then
        print("  lost: " .. concat(lost, " ", 1, min(#lost, 20)))
    end
    if #gained > 0 then
        print("  gained: " .. concat(gained, " ", 1, min(#gained, 20)))
    end
    if both == 0 then
        return
    end
    sort(ratios)
    print(format("time ratio min %.3f, median %.3f, p90 %.3f, p99 %.3f, max %.3f; total %.4f (%.1f s to %.1f s)",
        ratios[1], Quantile(ratios, 0.5), Quantile(ratios, 0.9), Quantile(ratios, 0.99), ratios[both],
        afterTotal / beforeTotal, beforeTotal, afterTotal))
    print(format("waypoints %d to %d; kinks other than at slides %d to %d", beforePoints, afterPoints, beforeKinks, afterKinks))
    sort(changes, function(a, b)
        if a.new - a.old ~= b.new - b.old then
            return a.new - a.old > b.new - b.old
        end
        return a.index < b.index
    end)
    print(format("slowest changes (query: before s, after s, ratio):"))
    for rank = 1, min(worstCount, both) do
        local change = changes[rank]
        print(format("  %d: %.2f, %.2f, %.3f", change.index, change.old, change.new, (change.new + TIME_EPSILON) / (change.old + TIME_EPSILON)))
    end
end

local command = arg[1]
if command == "run" then
    local libraryPath, dataDirectory, mapID, queryPath, outputPath = arg[2], arg[3], tonumber(arg[4]), arg[5], arg[6]
    assert(libraryPath and dataDirectory and mapID and queryPath and outputPath, USAGE)
    local queries = ReadQueries(queryPath)
    if worker then
        support.finishWorker(RunQueries(libraryPath, dataDirectory, mapID, queries))
    end
    local byIndex = {}
    for _, output in ipairs(support.runWorkers(ceil(#queries / QUERIES_PER_ITEM))) do
        for line in output:gmatch("[^\n]+") do
            local index = tonumber(line:match("^(%d+)\t"))
            if not index then
                error("unexpected worker output: " .. line)
            end
            byIndex[index] = line
        end
    end
    local file = assert(open(outputPath, "wb"))
    for index = 1, #queries do
        file:write(assert(byIndex[index], "no result for query " .. index), "\n")
    end
    file:close()
elseif command == "compare" then
    assert(arg[2] and arg[3], USAGE)
    Compare(arg[2], arg[3], tonumber(arg[4]) or DEFAULT_WORST)
else
    error(USAGE)
end

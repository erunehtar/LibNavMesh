-- Profile one map's path search by phase: Lua instructions, memory allocated, calls and expansions, and how much of each phase
-- is segment tests, for one warm synchronous query per route. Counts do not depend on the machine's load, so no quiet machine is
-- needed; time native calls with measure.lua instead, as instructions do not count them.
-- A phase is the outermost wrapped function running: work a phase calls, such as segment tests, counts toward it.
-- usage: lua tools\benchmarks\profile.lua <data-map-dir> [originX originY goalX goalY]
local assert = assert
local collectgarbage = collectgarbage
local dofile = dofile
local format = string.format
local ipairs = ipairs
local print = print
local select = select
local sethook = debug.sethook
local setupvalue = debug.setupvalue
local tonumber = tonumber
local tostring = tostring
local type = type
local unpack = unpack

local USAGE = "usage: profile.lua <data-map-dir> [originX originY goalX goalY]"
local HOOK_INTERVAL = 100 -- Instructions between two calls of the count hook.
local ROUTES = {
    { name = "stormwind-blackrock", -9143.166, 376.158, -7802.323, -1133.700 },
    { name = "stratholme-thandol", 3278.867, -3379.094, -2238.133, -2454.267 },
    { name = "plaguelands-stranglethorn", 3278.867, -3379.094, -14244.513, 325.602 },
}
local OTHER = "rest" -- Phase of work outside every wrapped function.
local PHASES = { -- Report order.
    "endpoint location", "endpoint floods", "cluster search", "stored hop paths", "stored path tests", "straight hop tests", "hop portal searches",
    "whole-map portal search", "assembly", "greedy smoothing", "exhaustive smoothing", "pull tight", "verification", OTHER,
}

local dataDirectory = assert(arg[1], USAGE)
if arg[2] then
    ROUTES = { { name = "query", assert(tonumber(arg[2]), USAGE), assert(tonumber(arg[3]), USAGE), assert(tonumber(arg[4]), USAGE),
        assert(tonumber(arg[5]), USAGE) } }
end

local support = dofile(arg[0]:match("^(.-)[^/\\]*$") .. "../../tests/support.lua")
local library = support.loadLibrary()
local core = support.upvalue(library.FindPath, "FindPathCore")
local Surface = support.upvalue(core, "Surface")
assert(support.loadMapData(dataDirectory) > 0, "no tiles loaded")

-- Tallies of the query being profiled, by phase.
local instructions, segmentInstructions, allocated, calls, expansions = {}, {}, {}, {}, {}
local segmentCalls = {} -- Outermost segment tests, by phase.
local functionCalls = {} -- Calls of each wrapped segment test, by function.
local sizes = {} -- Route points after each step of the last route built.
local phase = nil -- Phase running, nil outside every phase.
local segmentDepth = 0 -- Segment tests running, nested.
local hopDepth = 0 -- Hop expansions running, nested.
local context = nil -- Context of the query, seen first by LocateEndpoint.
local profiling = false
local lastMemory, lastExpanded = 0, 0

--- Return every argument in a table, with their count in n, so nil results survive.
local function Pack(...)
    return { n = select("#", ...), ... }
end

local function Reset()
    for _, name in ipairs(PHASES) do
        instructions[name], segmentInstructions[name], allocated[name], calls[name], expansions[name], segmentCalls[name] = 0, 0, 0, 0, 0, 0
    end
    functionCalls, sizes, phase, segmentDepth, hopDepth, context = {}, {}, nil, 0, 0, nil
end

local function CountHook()
    local name = phase or OTHER
    instructions[name] = instructions[name] + HOOK_INTERVAL
    if segmentDepth > 0 then
        segmentInstructions[name] = segmentInstructions[name] + HOOK_INTERVAL
    end
end

--- Charge memory and expansions since the last switch to the phase that was running.
local function Settle()
    local name = phase or OTHER
    local memory = collectgarbage("count")
    allocated[name] = allocated[name] + memory - lastMemory
    lastMemory = memory
    local expanded = context and context.expanded or 0
    expansions[name] = expansions[name] + expanded - lastExpanded
    lastExpanded = expanded
end

--- End the phase running, and pack the results of its function after charging it, so the table counts toward the rest.
local function Finish(...)
    Settle()
    phase = nil
    return Pack(...)
end

--- Leave a segment test and pass its results through, without allocating.
local function Leave(...)
    segmentDepth = segmentDepth - 1
    return ...
end

--- Leave a hop expansion and pass its results through, without allocating.
local function LeaveHop(...)
    hopDepth = hopDepth - 1
    return ...
end

--- Wrap a function as a phase, unless a phase is already running.
--- @param name string|fun(...): string Phase, or a function of the arguments that returns it.
--- @param fn function
--- @param onReturn? fun(results: table, ...) Called with the results, packed, and the arguments.
--- @return function wrapped
local function WrapPhase(name, fn, onReturn)
    return function(...)
        if phase or not profiling then
            return fn(...)
        end
        Settle()
        phase = type(name) == "function" and name(...) or name
        calls[phase] = calls[phase] + 1
        local results = Finish(fn(...))
        if onReturn then
            onReturn(results, ...)
        end
        return unpack(results, 1, results.n)
    end
end

--- Wrap a segment test, so its instructions count as segment tests of the phase running.
--- @param label string
--- @param fn function
--- @param outside? string|fun(...): string Phase charged when the test runs outside every phase.
--- @return function wrapped
local function WrapSegmentTest(label, fn, outside)
    local function Run(...)
        if not profiling then
            return fn(...)
        end
        functionCalls[label] = (functionCalls[label] or 0) + 1
        if segmentDepth == 0 then
            local name = phase or OTHER
            segmentCalls[name] = segmentCalls[name] + 1
        end
        segmentDepth = segmentDepth + 1
        return Leave(fn(...))
    end
    if outside then
        return WrapPhase(outside, Run)
    end
    return Run
end

-- Phases called by the core. Its upvalues are shared with other functions, so a wrapper only starts a phase when none runs.
local function WrapUpvalue(owner, upvalueName, makeWrapper)
    local value, index = support.upvalue(owner, upvalueName)
    setupvalue(owner, index, makeWrapper(value))
    return value
end
WrapUpvalue(core, "LocateEndpoint", function(fn)
    return WrapPhase("endpoint location", function(queryContext, ...)
        context = context or queryContext
        return fn(queryContext, ...)
    end)
end)
WrapUpvalue(core, "SearchPortalGraph", function(fn)
    return WrapPhase(function(_, cluster, _, _, target)
        if target == nil then
            return "endpoint floods"
        end
        return cluster and "hop portal searches" or "whole-map portal search"
    end, fn)
end)
WrapUpvalue(core, "SearchClusterGraph", function(fn) return WrapPhase("cluster search", fn) end)
local isSegmentWalkable = WrapUpvalue(Surface.ExpandHop, "IsSegmentWalkable", function(fn) return WrapSegmentTest("IsSegmentWalkable", fn, "straight hop tests") end)
WrapUpvalue(isSegmentWalkable, "IsSegmentInteriorWalkable", function(fn) return WrapSegmentTest("IsSegmentInteriorWalkable", fn) end)
local smoothPath = support.upvalue(core, "SmoothPath")
WrapUpvalue(smoothPath, "SmoothPass", function(fn)
    return WrapPhase(function(_, _, exhaustive)
        return exhaustive and "exhaustive smoothing" or "greedy smoothing"
    end, fn, function(results, _, _, exhaustive)
        sizes[exhaustive and "exhaustive" or "greedy"] = #results[1]
    end)
end)
Surface.GetHopPath = WrapPhase("stored hop paths", Surface.GetHopPath)
local buildRoute = Surface.BuildRoute
Surface.BuildRoute = WrapPhase("assembly", buildRoute, function(results, _, nodes)
    sizes.nodes, sizes.assembled = #nodes, #results[1]
end)
Surface.PullTight = WrapPhase("pull tight", Surface.PullTight, function(results)
    sizes.tight = #results[1]
end)
-- A hop expansion tests a stored path's segments outside every phase; any other route segment test outside them is verification.
local expandHop = Surface.ExpandHop
Surface.ExpandHop = function(...)
    hopDepth = hopDepth + 1
    return LeaveHop(expandHop(...))
end
Surface.IsRouteSegmentWalkable = WrapSegmentTest("IsRouteSegmentWalkable", Surface.IsRouteSegmentWalkable, function()
    return hopDepth > 0 and "stored path tests" or "verification"
end)
Surface.IsMixedSegmentWalkable = WrapSegmentTest("IsMixedSegmentWalkable", Surface.IsMixedSegmentWalkable)
local listCorners = Surface.ListCorners
Surface.ListCorners = function(...)
    if profiling then
        functionCalls.ListCorners = (functionCalls.ListCorners or 0) + 1
    end
    return listCorners(...)
end

local function Query(route)
    return library.FindPath({ mapID = 0, worldX = route[1], worldY = route[2] }, { mapID = 0, worldX = route[3], worldY = route[4] })
end

for _, route in ipairs(ROUTES) do
    -- The first query decodes the cluster blocks it touches and keeps them, so warm the cache before profiling.
    local path, code, message = Query(route)
    assert(path, tostring(code) .. ": " .. tostring(message))
    Reset()
    collectgarbage("collect")
    collectgarbage("stop")
    lastMemory, lastExpanded = collectgarbage("count"), 0
    local startMemory = lastMemory
    profiling = true
    sethook(CountHook, "", HOOK_INTERVAL)
    path = Query(route)
    sethook()
    profiling = false
    Settle()
    local totalMemory = collectgarbage("count") - startMemory
    collectgarbage("restart")
    assert(path, "the profiled query found no route")

    local total, totalSegment, totalExpanded = 0, 0, 0
    for _, name in ipairs(PHASES) do
        total, totalSegment, totalExpanded = total + instructions[name], totalSegment + segmentInstructions[name], totalExpanded + expansions[name]
    end
    print(format("%s: %.1f M instructions, %.1f%% in segment tests; %.2f MiB allocated; %d expansions", route.name, total / 1e6,
        100 * totalSegment / total, totalMemory / 1024, totalExpanded))
    print(format("  %-24s %9s %6s %9s %9s %6s %9s %10s", "phase", "M instr", "share", "M in seg", "MiB", "calls", "seg tests", "expansions"))
    for _, name in ipairs(PHASES) do
        if instructions[name] > 0 or calls[name] > 0 then
            print(format("  %-24s %9.2f %5.1f%% %9.2f %9.2f %6d %9d %10d", name, instructions[name] / 1e6, 100 * instructions[name] / total,
                segmentInstructions[name] / 1e6, allocated[name] / 1024, calls[name], segmentCalls[name], expansions[name]))
        end
    end
    print(format("  calls: IsSegmentWalkable %d, IsSegmentInteriorWalkable %d, IsMixedSegmentWalkable %d, IsRouteSegmentWalkable %d, ListCorners %d",
        functionCalls.IsSegmentWalkable or 0, functionCalls.IsSegmentInteriorWalkable or 0, functionCalls.IsMixedSegmentWalkable or 0,
        functionCalls.IsRouteSegmentWalkable or 0, functionCalls.ListCorners or 0))
    print(format("  route: %s nodes, %s assembled, %s after greedy smoothing, %s after exhaustive, %s after pulling tight",
        tostring(sizes.nodes), tostring(sizes.assembled), tostring(sizes.greedy), tostring(sizes.exhaustive), tostring(sizes.tight)))
end

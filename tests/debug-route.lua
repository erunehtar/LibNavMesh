local library = {}
LibStub = {
    NewLibrary = function()
        return library
    end,
}
C_Map = {
    GetBestMapForUnit = function() return nil end,
    GetWorldPosFromMapPos = function(_, position) return 0, { x = position.x * 100, y = position.y * 100 } end,
}
CreateVector2D = function(x, y) return { x = x, y = y } end
SlashCmdList = {}
local clock = 0
debugprofilestop = function() return clock end

local messages = {}
local originalPrint = print
print = function(message)
    messages[#messages + 1] = message
end

local file = assert(io.open("LibNavMesh.lua", "r"))
local source = file:read("*a")
file:close()
local replacements
source, replacements = source:gsub("LibNavMesh%.DEBUG = %a+", "LibNavMesh.DEBUG = true", 1)
assert(replacements == 1)
assert((loadstring or load)(source, "@LibNavMesh.lua"))("LibNavMesh")
local realFindPath, realGetPathWaypoints = library.FindPath, library.GetPathWaypoints

local calls = {}
local hidden = 0
library.FindPath = function(origin, destination, cost)
    calls[#calls + 1] = { origin = origin, destination = destination, cost = cost }
    return {}
end
library.GetPathWaypoints = function()
    return {
        { mapID = 0, worldX = -9117.619, worldY = -443.988 },
        { mapID = 0, worldX = -9249.615, worldY = -505.066 },
    }
end
library.ShowPath = function()
    return {}
end
library.HidePath = function()
    hidden = hidden + 1
    return true
end

local command = assert(SlashCmdList.LIBNAVMESH)
command("route")
assert(#calls == 1 and calls[1].cost == library.PathCost.PLANAR_DISTANCE)
command("route planar")
assert(#calls == 2 and calls[2].cost == library.PathCost.PLANAR_DISTANCE)
command("route   ASCENT  ")
assert(#calls == 3 and calls[3].cost == library.PathCost.LEAST_ASCENT)
assert(calls[3].origin.worldX == calls[1].origin.worldX)
assert(calls[3].destination.worldY == calls[1].destination.worldY)
assert(hidden == 2)

local messageCount = #messages
command("route invalid")
assert(#calls == 3 and hidden == 2)
assert(messages[messageCount + 1] == "Usage: /libnavmesh route [planar | ascent]")
command("route planar extra")
assert(#calls == 3 and hidden == 2)
assert(messages[#messages] == "Usage: /libnavmesh route [planar | ascent]")

local reportedCost = false
for _, message in ipairs(messages) do
    if message:find("cost=LEAST_ASCENT", 1, true) then
        reportedCost = true
    end
end
assert(reportedCost)

local pending
library.GetPathWaypoints = function(path) return path end
library.FindPathAsync = function(origin, destination, _, callback, progressCallback)
    pending = { origin = origin, destination = destination, callback = callback, progress = progressCallback }
end
command("path new")
command("path close 1")
assert(messages[#messages] == "LibNavMesh path 1: add at least two waypoints before closing.")
command("path add 1 0.1 0.2")
command("path add 1 0.2 0.3")
command("path add 1 0.5 0.7")
command("path add 1 0.8 0.8")
assert(not pending)
command("path remove 4")
assert(not pending)
command("path add 1 0.8 0.8")
assert(not pending)
command("path close 1")
assert(pending and pending.progress)
command("path dump")
assert(messages[#messages] == "LibNavMesh path 1: route is unavailable or still routing.")
local reportProgress = pending.progress
clock = 2345
reportProgress(900, 123.4)
assert(messages[#messages] == "LibNavMesh path 1: leg 1/3: searched 900 triangles; search point 123 yd from goal (straight line); 2.3 s elapsed...")
local staleLeg = pending
command("path remove 4")
assert(pending == staleLeg)
local countAfterEdit = #messages
reportProgress(1200, 100)
staleLeg.callback({ staleLeg.origin, staleLeg.destination })
assert(#messages == countAfterEdit)
command("path close 1")
assert(pending ~= staleLeg)
local countAfterReclose = #messages
reportProgress(1200, 100)
assert(#messages == countAfterReclose)
staleLeg.callback({ staleLeg.origin, staleLeg.destination })
assert(#messages == countAfterReclose)
local firstLeg = pending
local preciseWorldX = 13 + 2 ^ -40
firstLeg.callback({
    firstLeg.origin,
    { mapID = 0, worldX = preciseWorldX, worldY = 24 },
    firstLeg.destination,
})
local secondLeg = pending
assert(secondLeg ~= firstLeg)
clock = 3000
secondLeg.callback({ secondLeg.origin, secondLeg.destination })
assert(messages[#messages] == "LibNavMesh path 1: routed 2 legs, 4 points, 64.2 yd planar in 655 ms. Open the World Map to view it.")
command("path dump 1")
assert(messages[#messages - 8] == "LibNavMesh path 1: 3 input waypoints")
assert(messages[#messages - 7] == "input 1: 0 10 20")
assert(messages[#messages - 4] == "LibNavMesh path 1: 4 route points")
assert(messages[#messages - 2] == string.format("route 2: 0 %.17g 24", preciseWorldX))
assert(messages[#messages] == "route 4: 0 50 70")
local hiddenBeforeRemove = hidden
command("path remove 2")
assert(hidden == hiddenBeforeRemove + 1 and pending == secondLeg)
command("path dump 1")
assert(messages[#messages] == "LibNavMesh path 1: route is unavailable or still routing.")
command("path delete")
local countAfterDelete = #messages
secondLeg.progress(1200, 100)
assert(#messages == countAfterDelete)

command("path mode sync")
assert(messages[#messages] == "LibNavMesh path: no such path. Use /libnavmesh path new or /libnavmesh path list.")
command("path new")
command("path mode invalid")
assert(messages[#messages] == "Usage: /libnavmesh path mode <async|sync|sliced>")
command("path mode sync")
assert(messages[#messages]:find("may freeze", 1, true))
clock = 10000
library.FindPath = function(origin, destination, cost)
    assert(cost == nil)
    clock = clock + 125
    return { origin, destination }
end
command("path add 1 0.1 0.2")
command("path add 1 0.2 0.3")
assert(clock == 10000)
command("path close 2")
assert(messages[#messages - 1] == "LibNavMesh path 2: routed 1 legs, 2 points, 14.1 yd planar in 125 ms. Open the World Map to view it.")
assert(messages[#messages] == "LibNavMesh path 2: sync search took 125 ms without frame scheduling; 0 coroutine yields.")

local function upvalue(fn, wanted)
    for index = 1, math.huge do
        local name, value = debug.getupvalue(fn, index)
        assert(name, "missing upvalue: " .. wanted)
        if name == wanted then
            return value, index
        end
    end
end
local handler = upvalue(command, "HandleDebugPathCommand")
local refresh = upvalue(handler, "RefreshDebugPath")
local originalCore, coreIndex = upvalue(refresh, "FindPathCore")
debug.setupvalue(refresh, coreIndex, function(origin, destination, cost, sliced, reportProgress)
    assert(cost == nil and sliced and reportProgress)
    clock = clock + 40
    coroutine.yield()
    coroutine.yield()
    clock = clock + 60
    return { origin, destination }
end)
command("path new")
command("path mode sliced")
command("path add 1 0.1 0.2")
command("path add 1 0.2 0.3")
command("path close 3")
assert(messages[#messages] == "LibNavMesh path 3: sliced search took 100 ms without frame scheduling; 2 coroutine yields.")
command("path dump 3")
assert(messages[#messages] == "route 2: 0 20 30")

debug.setupvalue(refresh, coreIndex, function() error("forced sliced failure") end)
command("path new")
command("path mode sliced")
command("path add 1 0.1 0.2")
command("path add 1 0.2 0.3")
command("path close 4")
assert(messages[#messages]:find("SEARCH_FAILED", 1, true))
assert(messages[#messages]:find("forced sliced failure", 1, true))
debug.setupvalue(refresh, coreIndex, originalCore)

library.FindPath, library.GetPathWaypoints = realFindPath, realGetPathWaypoints
assert(library.RegisterTile({
    schemaVersion = 1, sourceProduct = "test", sourceBuild = "test", mapID = 0,
    tileY = 31, tileX = 31, gridSide = 257, triangleSlots = 65536, triangleCount = 65536,
    originX = 0, originZ = 0, gridStep = (533 + 1 / 3) / 256, heightMinimum = 0, heightScale = 1,
    maxGridError = 0, heightSamples = string.rep("\0", 66050),
}))
local function routedPoints(mode, id)
    command("path new")
    command("path mode " .. mode)
    command("path add 1 0.1 0.2")
    command("path add 1 0.2 0.3")
    command("path close " .. id)
    local firstMessage = #messages
    command("path dump " .. id)
    local points = {}
    for index = firstMessage + 1, #messages do
        if messages[index]:find("^route %d+:") then
            points[#points + 1] = messages[index]
        end
    end
    return points
end
local syncPoints = routedPoints("sync", 5)
local slicedPoints = routedPoints("sliced", 6)
assert(#syncPoints >= 2 and #syncPoints == #slicedPoints)
for index, point in ipairs(syncPoints) do
    assert(point == slicedPoints[index])
end

print = originalPrint
print("debug route command tests passed")

local library = {}
LibStub = {
    NewLibrary = function()
        return library
    end,
}
C_Map = {
    GetBestMapForUnit = function() return nil end,
    GetWorldPosFromMapPos = function(_, position) return 0, position end,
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

local reportProgress
library.FindPathAsync = function(_, _, _, _, progressCallback)
    reportProgress = progressCallback
end
command("path new")
command("path add 1 0.1 0.2")
command("path add 1 0.2 0.3")
assert(reportProgress)
clock = 2345
reportProgress(900, 123.4)
assert(messages[#messages] == "LibNavMesh path 1: leg 1/1: searched 900 triangles; search point 123 yd from goal (straight line); 2.3 s elapsed...")
command("path delete")
local countAfterDelete = #messages
reportProgress(1200, 100)
assert(#messages == countAfterDelete)

print = originalPrint
print("debug route command tests passed")

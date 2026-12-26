local support = dofile(arg[0]:match("^(.-)[^/\\]*$") .. "support.lua")
C_Map = {
    GetBestMapForUnit = function() return nil end,
    GetWorldPosFromMapPos = function(_, position) return 0, { x = position.x * 100, y = position.y * 100 } end,
}
CreateVector2D = function(x, y) return { x = x, y = y } end
-- The library aliases these when it loads; the movement recorder samples them each frame.
local frameScripts, frameEvents = {}, {}
Minimap = {}
local minimapView, minimapLines = nil, {}
CreateFrame = function(_, _, parent)
    local frame = {
        SetAllPoints = function() end,
        GetWidth = function() return 140 end,
        CreateLine = function()
            local line = {
                SetThickness = function() end,
                SetColorTexture = function() end,
                SetStartPoint = function(self, _, _, x, y) self[1], self[2] = x, y end,
                SetEndPoint = function(self, _, _, x, y) self[3], self[4] = x, y end,
                Show = function(self) self.shown = true end,
                Hide = function(self) self.shown = false end,
            }
            minimapLines[#minimapLines + 1] = line
            return line
        end,
        SetScript = function(_, name, handler) frameScripts[name] = handler end,
        RegisterEvent = function(_, event) frameEvents[event] = true end,
        UnregisterAllEvents = function() frameEvents = {} end,
    }
    minimapView = parent and parent == Minimap and frame or minimapView
    return frame
end
local playerX, playerY, playerZ, playerSwimming, playerSpeed = 0, 0, 10, false, 7
UnitPosition = function() return playerX, playerY, playerZ, 0 end
IsSwimming = function() return playerSwimming end
GetUnitSpeed = function() return playerSpeed end
local ticker
C_Timer = { NewTicker = function(_, handler)
    ticker = { handler = handler, Cancel = function(self) self.cancelled = true end }
    return ticker
end }
local minimapRotates, facing = "0", 0
GetCVar = function(name) assert(name == "rotateMinimap") return minimapRotates end
GetPlayerFacing = function() return facing end
C_Minimap = { GetViewRadius = function() return 100 end }
local clock = 0
debugprofilestop = function() return clock end

local messages = {}
local originalPrint = print
print = function(message)
    messages[#messages + 1] = message
end

local library = support.loadLibrary({ debug = true })
local drawMinimap = frameScripts.OnUpdate
local realFindPath, realGetPathWaypoints = library.FindPath, library.GetPathWaypoints

local hidden = 0
library.ShowPath = function()
    return {}
end
library.HidePath = function()
    hidden = hidden + 1
    return true
end

local command = assert(SlashCmdList.LIBNAVMESH)

local pending
library.GetPathWaypoints = function(path) return path end
library.GetPathTime = function() return 5, 0 end
library.FindPathAsync = function(origin, destination, callback, progressCallback)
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
assert(messages[#messages] == "LibNavMesh path 1: routed 2 legs, 4 points, 64.2 yd planar, 10.0 s of travel; found in 655 ms. Open the World Map to view it.")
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
assert(messages[#messages] == "Usage: /libnavmesh path mode <async|sync>")
command("path mode sync")
assert(messages[#messages]:find("may freeze", 1, true))
clock = 10000
library.FindPath = function(origin, destination, options)
    assert(options == nil)
    clock = clock + 125
    return { origin, destination }
end
command("path add 1 0.1 0.2")
command("path add 1 0.2 0.3")
assert(clock == 10000)
command("path close")
assert(messages[#messages - 1] == "LibNavMesh path 2: routed 1 legs, 2 points, 14.1 yd planar, 5.0 s of travel; found in 125 ms. Open the World Map to view it.")
assert(messages[#messages] == "LibNavMesh path 2: sync search took 125 ms without frame scheduling.")

-- Flight points are passed with the searches of the path they were set for.
command("path flights")
assert(messages[#messages]:find("^Usage: /libnavmesh path flights"))
command("path flights 2 x")
assert(messages[#messages]:find("^Usage: /libnavmesh path flights"))
command("path flights 2 5")
assert(messages[#messages] == "LibNavMesh path 2: 2 flight points apply to the next routing.")
library.FindPath = function(origin, destination, options)
    assert(options.flightPoints[2] and options.flightPoints[5])
    origin.travelLink = { type = "flight", from = 2, to = 5 }
    return { origin, destination }
end
library.GetPathWaypoints = function(path)
    return { path[1], path[1], path[2] }
end
command("path close")
assert(messages[#messages - 1] == "LibNavMesh path 2: flies from flight point 2 to 5.")
command("path flights none")
assert(messages[#messages] == "LibNavMesh path 2: 0 flight points apply to the next routing.")

-- So is the faction whose transports they may use.
command("path faction neutral")
assert(messages[#messages]:find("^Usage: /libnavmesh path faction"))
command("path faction all")
assert(messages[#messages] == "LibNavMesh path 2: transports for All apply to the next routing.")
command("path faction Horde")
assert(messages[#messages] == "LibNavMesh path 2: transports for Horde apply to the next routing.")
library.FindPath = function(origin, destination, options)
    assert(options.faction == "Horde" and options.flightPoints == nil)
    origin.travelLink = { type = "transport", transport = 241, from = 1, to = 2 }
    return { origin, destination }
end
command("path close")
assert(messages[#messages - 1]:find("^LibNavMesh path 2: takes transport 241 from stop 1 to 2, boarding on map %d+ at "))
command("path faction none")

-- World coordinates are taken as they are, on the player's map unless one is given.
command("path new")
command("path add world -8878.443 667.429")
assert(messages[#messages] == "LibNavMesh path 3: waypoint 1 = map 0 worldX=-8878.443 worldY=667.429 tile=adt_30_48")
command("path add world 2991 3641.478 1720.853")
assert(messages[#messages] == "LibNavMesh path 3: waypoint 2 = map 2991 worldX=3641.478 worldY=1720.853 tile=adt_28_25")
for _, invalid in ipairs({ "world", "world 1", "world 0 x 1", "world 0 1 2 3" }) do
    command("path add " .. invalid)
    assert(messages[#messages]:find("^Usage: /libnavmesh path add world"))
end
command("path delete")

library.FindPath, library.GetPathWaypoints = realFindPath, realGetPathWaypoints
assert(library.RegisterTile(support.flatTile()))
command("path new")
command("path mode sync")
command("path add 1 0.1 0.2")
command("path add 1 0.2 0.3")
command("path close 4")
command("path dump 4")
assert(messages[#messages]:find("^route %d+:"))

-- The minimap shows the part of a displayed route within its view radius of 100 yd, turned with the player when it rotates.
command("path delete 2")
command("path delete 4")
library.FindPath = function(origin, destination) return { origin, destination } end
library.GetPathWaypoints = function(path) return path end
command("path new")
command("path mode sync")
command("path add world 0 50 0")
command("path add world 0 50 300")
command("path add world 0 500 300")
command("path close")
local function DrawnLine()
    drawMinimap(minimapView)
    local shown
    for _, line in ipairs(minimapLines) do
        if line.shown then
            assert(not shown, "only one leg is in view")
            shown = line
        end
    end
    return shown
end
local function AssertLine(startX, startY, endX, endY)
    local line = assert(DrawnLine())
    for index, expected in ipairs({ startX, startY, endX, endY }) do
        assert(math.abs(line[index] - expected) < 1e-9)
    end
end
AssertLine(0, 35, -70 * math.sqrt(0.75), 35) -- North is up and west is left, at 0.7 units a yard.
minimapRotates, facing = "1", math.pi / 2
AssertLine(35, 0, 35, 70 * math.sqrt(0.75)) -- Facing west, west is up and north is right.
minimapRotates = "0"
playerX = -200
assert(not DrawnLine())
playerX = 0
command("path delete")
assert(not DrawnLine())
library.FindPath, library.GetPathWaypoints = realFindPath, realGetPathWaypoints

-- The movement recorder prints swimming transitions, window speeds and mirror timers.
command("measure")
assert(messages[#messages]:find("^LibNavMesh measure: recording"))
assert(frameEvents.MIRROR_TIMER_START and frameEvents.MIRROR_TIMER_STOP)
clock = 10000
frameScripts.OnUpdate()
playerSwimming, playerSpeed, playerZ = true, 4.72, 8
clock = 10100
frameScripts.OnUpdate()
assert(messages[#messages] == "LibNavMesh measure: swimming starts at worldX=0.000 worldY=0.000 z=8.000; previous z=10.000")
clock = 12100
playerX = 9.44
frameScripts.OnUpdate()
assert(messages[#messages] == "LibNavMesh measure: swim 4.720 yd/s planar, 4.720 yd/s 3D over 2000 ms (GetUnitSpeed 4.720); z 8.000 -> 8.000 at worldX=9.4 worldY=0.0")
frameScripts.OnEvent(nil, "MIRROR_TIMER_START", "EXHAUSTION")
assert(messages[#messages] == "LibNavMesh measure: EXHAUSTION starts at worldX=9.440 worldY=0.000 z=8.000")
command("measure")
assert(messages[#messages] == "LibNavMesh measure: stopped." and not frameScripts.OnUpdate and not next(frameEvents))
clock = 0

-- A benchmark times 12 calls per route and prints the median and the slowest.
command("benchmark")
assert(messages[#messages - 7]:find("^Usage: /libnavmesh benchmark") and messages[#messages] == "  route 7: undercity-gromgol")
for _, invalid in ipairs({ "benchmark 9", "benchmark 1 2", "benchmark 1 flights", "benchmark 1 flights x", "benchmark 1 flights all 2",
    "benchmark 1 faction", "benchmark 1 faction x", "benchmark 1 flights faction all", "benchmark 1 faction all flights all" }) do
    command(invalid)
    assert(not ticker and messages[#messages - 7]:find("^Usage: /libnavmesh benchmark"))
end
local calls = 0
library.FindPath = function(origin, destination, options)
    calls = calls + 1
    clock = clock + calls
    assert(origin.worldX == -9143.166 and options.groundSpeed == 7 and options.flightPoints[2] and options.flightPoints[71])
    return { origin, destination }
end
library.GetPathWaypoints = function(path) return path end
command("benchmark 1 flights 2 71")
for _ = 1, 12 do
    assert(not ticker.cancelled)
    ticker.handler()
end
assert(messages[#messages - 1] == "LibNavMesh benchmark 1 stormwind-blackrock: median 6.5 ms, slowest 12.0 ms; 2 points, 0 flights, 0 transports, 5.0 s of travel")
assert(messages[#messages] == "LibNavMesh benchmark: done in 78 ms." and ticker.cancelled)
-- Routes 6 and 7 keep their own faction, except for "all".
local factions
library.FindPath = function(_, _, options)
    factions[#factions + 1] = options.faction or "none"
    return nil, "NO_PATH"
end
for arguments, expected in pairs({
    ["all"] = { "none", "Alliance", "Horde" },
    ["all faction none"] = { "none", "Alliance", "Horde" },
    ["all faction horde"] = { "Horde", "Alliance", "Horde" },
    ["all flights 2 71 faction all"] = { "All", "All", "All" },
}) do
    factions = {}
    command("benchmark " .. arguments)
    for _ = 1, 84 do
        assert(not ticker.cancelled)
        ticker.handler()
    end
    assert(messages[#messages - 1] == "LibNavMesh benchmark 7 undercity-gromgol: median 0.0 ms, slowest 0.0 ms; NO_PATH" and ticker.cancelled)
    assert(factions[1] == expected[1] and factions[60] == expected[1] and factions[61] == expected[2] and factions[84] == expected[3], arguments)
end
command("benchmark 2")
command("benchmark stop")
assert(ticker.cancelled and messages[#messages] == "LibNavMesh benchmark: stopped.")

print = originalPrint
print("debug command tests passed")

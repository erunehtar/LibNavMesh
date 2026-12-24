# LibNavMesh

LibNavMesh is a library for World of Warcraft addons that finds walking routes through the game world, flies between the flight points you allow, and takes boats, zeppelins and skyboats. It ships precompiled navigation data and searches it in game, around trees, walls and cliffs, over bridges, through buildings and across water, for the fastest route at the player's speed.

## Installation

Install LibNavMesh as a standalone addon, or embed the library directory, including `data` and `textures`, at `Libs\LibNavMesh` inside your addon. LibNavMesh needs LibStub: the standalone addon brings its own copy, and an embedded one loads after yours. For an embedded copy, add this line to your addon's TOC after LibStub and before code that uses LibNavMesh:

```text
Libs\LibNavMesh\LibNavMesh.xml
```

The XML loads the library and its navigation data in order. Retrieve the library through LibStub:

```lua
local LibNavMesh = LibStub("LibNavMesh")
```

## Finding a path

```lua
local origin = { mapID = 0, worldX = -9117.619, worldY = -443.988 }
local destination = { mapID = 0, worldX = -9249.615, worldY = -505.066 }

LibNavMesh.FindPathAsync(origin, destination, function(path, errorCode, message)
    if not path then
        print(errorCode, message)
        return
    end
    local display = LibNavMesh.ShowPath(path)
    -- Later: LibNavMesh.HidePath(display)
end)
```

A position is `{ mapID, worldX, worldY }`. `mapID` is the world map's ID (0 for the Eastern Kingdoms, 1 for Kalimdor), not a UI map ID. `worldX` is the vertical axis on the map and `worldY` the horizontal one; neither is elevation. [docs/COORDINATES.md](docs/COORDINATES.md) shows how to get them from the player's position or a map position.

| Function | Returns |
| --- | --- |
| `FindPathAsync(origin, destination, callback, progressCallback, options)` | Nothing; calls `callback(path, errorCode, message)` once when the search ends |
| `FindPath(origin, destination, options)` | `path`, or `nil, errorCode, message` |
| `GetPathWaypoints(path)` | The path's waypoints, an array of positions |
| `GetPathTime(path)` | Travel time in seconds, and the longest single stretch of deep water in seconds |
| `ShowPath(path)` | A display handle |
| `RefreshPath(path)` | `true`, after redrawing every display of the path |
| `HidePath(display)` | `true`, after removing that display |

On failure, every function that returns something returns `nil`, an error code and a message. A path and a display are opaque handles: pass them to other functions, but do not read or change them.

`FindPathAsync` spreads the search over several frames. `FindPath` finishes in one call; it freezes the game while it searches and can hit the client's script time limit on long routes, so prefer `FindPathAsync`. The optional `progressCallback(expanded, distanceToGoal)` is called at most once per second with the number of search steps so far and the straight-line distance from the current one to the destination. That distance can grow during a detour, and the total work is unknown, so it is not a percentage.

### Options

Every field of the optional `options` table is optional too:

| Field | Meaning | Default |
| --- | --- | --- |
| `groundSpeed` | Speed on the ground, in yards per second | The player's current run speed |
| `swimSpeed` | Swim speed, in yards per second | The player's current swim speed |
| `deepWaterPenalty` | How many times more than other water the search counts deep water, where the player fatigues; at least 1 | 4 |
| `snapRadius` | How far, in yards, an endpoint on no walkable surface may move to reach one; 0 never moves it | 40 |
| `maxFallHeight` | Fall limit, in yards: a route slides down a steep slope only where the fall is shorter than this; at least 13 | 13 |
| `flightPoints` | Flight points the route may fly between, as a table with their `TaxiNodes` IDs as keys: `{ [2] = true, [12] = true }` | None: the route uses no flights |
| `faction` | `"Alliance"` or `"Horde"`, the faction of the player: the route may take that faction's boats, zeppelins and skyboats, and the neutral ones | None: the route uses no transports |

The speeds are read when the search starts, so mounts, forms and buffs count.

Falls shorter than 13 yards do no damage, or shorter than 30 with Safe Fall, or with Feline Grace in cat form. The library does not look for these abilities, so pass 30 for a character that has one. Falls from 65 yards kill a character at full health, or from 82 yards with one of them. The limit applies to each fall on its own: with a limit above the safe height, the damage of several falls on a route adds up, and the library does not add it for you.

### Flights

With `flightPoints`, a route flies wherever that is faster than walking, counting only the time in the air. Both ends of a flight must be in the table; unknown IDs are ignored. The library checks neither faction nor class, so pass only the flight points the character knows and can use. The druid flights out of Moonglade have flight points of their own, 62 (to Rut'theran Village) and 63 (to Thunder Bluff): add them only for druids.

The waypoint where the player boards has a `travelLink`, and the next waypoint is where they land:

```lua
for index, waypoint in ipairs(LibNavMesh.GetPathWaypoints(path)) do
    local link = waypoint.travelLink
    if link then
        print("Take the", link.type, "from", link.from, "to", link.to) -- link.type is "flight" or "transport"
    end
end
```

Flights taken one after another are one travel link, from the first flight point to the last. `GetPathTime` includes the flights. The map shows a flight as a straight blue line, not its real curve. With `FindPathAsync`, the progress distance is to the end of the walk being searched, which may be a flight point.

### Boats, zeppelins and skyboats

With `faction`, a route takes boats, zeppelins and skyboats wherever that is faster, and can lead to another map. Pass the player's faction, which is what `UnitFactionGroup` returns first:

```lua
local options = { faction = (UnitFactionGroup("player")) }
```

The time of a transport includes the average wait, half the time it takes to come around, since the library cannot know where it is. Its travel link has the type `"transport"`: `link.transport` is its `TaxiPath` ID, and `link.from` and `link.to` are the numbers of the stops in the order of its loop. The waypoint with the link is on the dock, and the next one is on the other dock, possibly on another map. Its line is drawn only on maps that show both docks.

### Errors

| Code | Meaning |
| --- | --- |
| `INVALID_ARGUMENT` | A position, option or handle is not valid |
| `NO_COVERAGE` | The data does not cover an endpoint, or the endpoints are on different maps and no transport allowed joins them |
| `NO_PATH` | No route exists, or no walkable surface lies within `snapRadius` of an endpoint |
| `SEARCH_FAILED` | `FindPathAsync` only: the search stopped on an error, such as a script timeout; a route may still exist |
| `UI_UNAVAILABLE` | `ShowPath` only: the World Map is not available |

## What a route accounts for

- **Time.** A route is the fastest the search finds at the given speeds, not the shortest. It swims when that is faster, and avoids deep water unless nothing else comes close, because fatigue kills after about a minute there. `GetPathTime` reports the longest stretch so that you can warn about it.
- **Slopes.** Nobody can walk on surfaces of 50 degrees or more. A route never climbs or crosses them, and goes down one only where the player slides to the bottom in a fall shorter than `maxFallHeight`.
- **Objects.** Trees, fences, walls and buildings block the way, and their floors, stairs, bridges and ramps can be walked on. The data suits the largest player character, so every race fits.
- **Floors.** A position has no height. Where floors overlap, an endpoint is on the ground, and on the floors above it only if the ground has no route.
- **Endpoints on no walkable surface,** for example inside a tree, on a cliff or just off a bridge, move to the nearest one within `snapRadius`, whether ground or the floor of a building, bridge or dock, and the route starts or ends there.

Every segment of a route is checked against these rules before it is returned.

Not modeled yet: jumps, drops, lifts, the Deeprun Tram and portals, and water inside world models such as the Undercity's canals. Lava is never crossed, but the lava inside world models, such as Ironforge's, is not known to the data.

## Editing and displaying a path

`GetPathWaypoints` returns the path's own list, not a copy, so you can edit it. Then call `RefreshPath` to redraw every display of that path. The list must remain a contiguous array of at least two valid positions, which change maps only at a travel link. Invalid edits are not drawn: `RefreshPath` refuses them, and a map redraw that meets them hides the display and prints a message. Editing does not update `GetPathTime`.

Each `ShowPath` call creates an independent display on the World Map, also for a path that is already shown. Keep each display handle and pass it to `HidePath` when done. The line is simplified and rounded for drawing only; the waypoints do not change. When OpenMap's stitched map is active, the line is drawn on it through OpenMap's API, version 2 or newer; OpenMap is optional.

## Documentation

[docs/README.md](docs/README.md) is the project map and the index of the technical documentation. [AGENTS.md](AGENTS.md) holds the rules for coding agents.

## License

LibNavMesh is released under the MIT License. See the [LICENSE](LICENSE) file for details.

# LibNavMesh

LibNavMesh is a reusable library for World of Warcraft addons that provides real-time navigation mesh capabilities. It helps addons reason about traversable terrain and find paths through the game world.

## Goals

- Provide navigation and pathfinding capabilities that WoW addons can use.
- Support real-time navigation queries within the constraints of the WoW addon environment.
- Offer a reusable library that addon authors can integrate into their projects.

## Installation

LibNavMesh requires LibStub to be loaded first. Install it as a standalone addon, or embed the library directory, including `data` and `textures`, at `Libs\LibNavMesh` inside your addon. For an embedded copy, add this line to your addon's TOC after LibStub and before code that uses LibNavMesh:

```text
Libs\LibNavMesh\LibNavMesh.xml
```

The XML loads the library and its bundled terrain tiles in order. The standalone addon uses the same XML. Retrieve the library through LibStub:

```lua
local LibNavMesh = LibStub("LibNavMesh")
```

## Finding and displaying paths

```lua
local origin = { mapID = 0, worldX = -9117.619, worldY = -443.988 }
local destination = { mapID = 0, worldX = -9249.615, worldY = -505.066 }

local path, err, message = LibNavMesh.FindPath(origin, destination)
if not path then
    print(err, message)
    return
end

local display, displayErr, displayMessage = LibNavMesh.ShowPath(path)
if not display then
    print(displayErr, displayMessage)
    return
end

-- Optional: inspect or edit the actual waypoint list.
local waypoints = LibNavMesh.GetPathWaypoints(path)
-- After making edits, redraw all displays of this path:
local refreshed, refreshErr, refreshMessage = LibNavMesh.RefreshPath(path)
if not refreshed then
    print(refreshErr, refreshMessage)
end

-- Later, remove this display without affecting any other displays.
LibNavMesh.HidePath(display)
```

`FindPath` is synchronous and returns an opaque handle for an independent path, or `nil`, an error code (`INVALID_ARGUMENT`, `NO_COVERAGE`, or `NO_PATH`), and a diagnostic message. Pass the handle to other path APIs; do not inspect or modify the handle itself. `GetPathWaypoints(path)` returns the actual mutable array of `{ mapID, worldX, worldY }` positions, not a copy; an unknown handle returns `nil`, `INVALID_ARGUMENT`, and a message. `mapID` is the exported world map ID, not a UI map ID. `worldX` is the vertical-on-map world axis and `worldY` is the horizontal-on-map world axis; neither is elevation.

`FindPathAsync(origin, destination, cost, callback, progressCallback, speeds)` runs the same search over multiple frames and calls `callback(path, errorCode, message)` when it finishes. The optional `progressCallback(expanded, distanceToGoal)` reports the number of search nodes expanded and the current search point's straight-line distance to the destination at most once per second while the search is running. Distance can increase during detours and does not guarantee a route; the total work is unknown, so this is not a percentage. In addition to the errors above, `SEARCH_FAILED` reports an unexpected search error such as a script timeout; it does not mean that no route exists.

The optional third argument selects the cost criterion. Only `LibNavMesh.PathCost.TRAVEL_TIME`, the default, is supported; any other value returns `INVALID_ARGUMENT`. The search minimizes travel time over its graph of shared-edge midpoints, not over every possible path across the terrain.

The optional `speeds` table, the fourth argument of `FindPath` and the last of `FindPathAsync`, sets `groundSpeed` and `swimSpeed` in yards per second and `deepWaterPenalty`, how many times more than other water the search counts deep water, where the player fatigues (default 4, at least 1). Speeds left out are the player's current run and swim speeds, read when the search starts, so mounts, forms and buffs count. An invalid value returns `INVALID_ARGUMENT`.

`GetPathTime(path)` returns the path's travel time in seconds at the speeds it was searched with, and its longest single stretch of deep water in seconds, both without the penalty. Fatigue kills after about a minute, so callers can warn about a long stretch. Editing the waypoints does not update either time.

The current terrain-only implementation searches present triangles across the loaded tiles of one map, crossing tile boundaries through shared edges and routing through the midpoints of those edges. Maps compiled with a cluster graph are searched hierarchically: a precomputed graph of cluster entrances finds the corridor, and short local searches refine it. For walking, it blocks uphill movement on surfaces whose steepest slope exceeds 50 degrees, while allowing downhill and level movement; jumping is not modeled. Placed objects that block a player standing on the terrain, such as trees, walls, fences and buildings, are carved out of the terrain by the compiler. An endpoint that is not on walkable terrain, for example inside a building, is moved to the nearest walkable point within 40 yd, and the route starts or ends there; farther away, the search reports `NO_PATH`. Every segment of the returned route is checked against the walking rules before it is returned. Midpoint routing can miss viable routes, especially near steep triangles; height quantization, surfaces above the terrain such as bridges and building floors, jumps, cross-map routes, and display simplification also limit accuracy. Treat it as a prototype rather than a guarantee that a character can follow the line.

Newly compiled tiles include an adaptive cell layout: safely mergeable terrain is searched at lower resolution, while steep or incomplete areas remain at full resolution. This can change route lengths compared with older fine-only tiles. The returned route is smoothed: waypoints that a straight segment, validated exactly against the fine mesh and the movement rule, makes unnecessary are removed, so routes have far fewer waypoints than triangles crossed. The original height data is still loaded; the adaptive layout and cluster graph currently add to the data size.

`ShowPath(path)` accepts a path handle and returns a unique display handle, or `nil`, `INVALID_ARGUMENT` or `UI_UNAVAILABLE`, and a diagnostic message. Each call creates an independent display, including repeated calls with the same path. A display retains its path until removed. `HidePath(display)` removes only that display and returns `true`; an unknown or already removed display handle returns `nil`, `INVALID_ARGUMENT`, and a message. The caller must retain and remove each display handle when finished.

After editing the actual waypoint list, call `RefreshPath(path)` to redraw all displays of that path. It returns `true`, or `nil`, `INVALID_ARGUMENT`, and a message for an unknown handle or invalid waypoints. The list must remain a contiguous array of at least two valid positions on the same world map. Invalid edits are not drawn; if a map redraw encounters them, the affected displays are hidden and a diagnostic is printed. Map changes, zooming, and other overlay redraws may also use the current waypoints before an explicit refresh. Display simplification and rounding do not change the waypoint list.

For the older single-route convenience workflow, `SetPath(origin, destination)` finds and displays a route and replaces its previous convenience route; `SetDestination(destination)` does the same from the player's current position. Both return `true` or `nil`, an error code, and a message. `ClearDestination()` removes only the convenience route. These calls do not replace or remove displays created with `ShowPath`.

The World Map route overlay uses standalone antialiased, outlined textures and keeps its width approximately constant as the map zoom changes. Its display geometry is simplified and gently rounded in screen space without changing the calculated path. Questie is not required.

When OpenMap's stitched map is active, the overlay uses OpenMap API version 2 or newer for canvas coordinates and drawing above the stitched map art. OpenMap remains optional.

## Technical documentation

See [AGENTS.md](AGENTS.md) for repository-specific guidance for coding agents and [docs/README.md](docs/README.md) for the project map and technical documentation outline.

## License

LibNavMesh is released under the MIT License. See the [LICENSE](LICENSE) file for details.

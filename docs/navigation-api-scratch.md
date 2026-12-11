# Navigation API Scratchpad

Working notes for the navigation prototype, compiled tile data, and future validation. The current public API and its limitations are documented in the [README](../README.md); proposed behavior below is not a guarantee of the current implementation.

## Destination Waypoint

```lua
local success, err, message = LibNavMesh.SetDestination(destination)
LibNavMesh.ClearDestination()
```

`SetDestination` snapshots the player's current world position, finds a route and displays it on the World Map. The origin remains fixed until `SetDestination` is called again; call `ClearDestination` to remove that convenience route. It does not add a destination marker.

The destination uses the same endpoint shape as `FindPath`: `{ mapID = number, worldX = number, worldY = number }`. Its `mapID` must match the player's current map ID. Coordinates use the WoW world-coordinate convention described below: `worldX` is the vertical-on-map axis and `worldY` is the horizontal-on-map axis. Both are planar coordinates, not elevation.

On success, `SetDestination` returns `true`. On failure it returns `nil`, a stable error code, and a diagnostic message:

| Error code | Meaning |
| --- | --- |
| `INVALID_ARGUMENT` | The destination is malformed or is on a different map from the player. |
| `PLAYER_POSITION_UNAVAILABLE` | The client cannot provide the player's current world position. |
| `UI_UNAVAILABLE` | The World Map canvas is unavailable. |
| `NO_COVERAGE` | The route requires navigation data or traversal that is not available. |
| `NO_PATH` | No route was found between the endpoints. |

`ClearDestination` always returns `true`. The convenience calls share one route; `ShowPath` and `HidePath` provide independent displays.

## Coordinate Conventions

Public `worldX` and `worldY` values follow the world-coordinate system returned by `C_Map.GetWorldPosFromMapPos`: `worldX` runs along the vertical axis of the WoW map, while `worldY` runs along its horizontal axis. Both coordinates are planar; neither represents elevation. This orientation is distinct from UI-map-local coordinates returned by `C_Map.GetPlayerMapPosition` or `C_Map.GetMapPosFromWorldPos`, where `x` is horizontal and `y` is vertical.

Whenever a public API accepts or returns local map coordinates, document that coordinate system explicitly. Do not silently treat local map `x/y` as world `worldX/worldY`; use the WoW map conversion APIs between them.

## Pathfinding API and Proposed Improvements

```lua
local path, err = LibNavMesh.FindPath(origin, destination, LibNavMesh.PathCost.LEAST_ASCENT)
```

`FindPath` uses dot access because it does not need a caller-provided receiver. This is deliberate: LibStub gives every consumer the same library table, not a separate library instance for each addon. Dot-versus-colon must be chosen for each function based on whether that function needs `self`, not simply because the function is attached to the library table. Use colon only when receiver state is meaningful; keep per-query scratch data local so one addon's call cannot overwrite another call's state.

`mapID` is the integer ID from the WoW `Map.db2` table that the exporter uses for the exported map coordinate space. The [Wago.tools Map DB2 table](https://wago.tools/db2/Map) lists ID `0` as directory `Azeroth` / Eastern Kingdoms and ID `1` as Kalimdor. This is distinct from a `UIMapID`, such as the zone-map ID returned by [C_Map.GetBestMapForUnit](https://warcraft.wiki.gg/wiki/API:C_Map.GetBestMapForUnit), and from `AreaID`, which identifies a subzone. Do not substitute either of those IDs for the dataset's `mapID`.

- `origin` and `destination` are tables with an integer `mapID` and numeric planar world coordinates: `{ mapID = 0, worldX = number, worldY = number }`. Each endpoint carries its own `mapID` because a route may begin and end on different world maps. `worldX` is the vertical-on-map axis and `worldY` is the horizontal-on-map axis; neither is elevation. Their units, origin, and orientation must match the coordinate frame for that world map.

The prototype resolves each endpoint to a containing terrain triangle and checks the direction of each segment through shared-edge midpoints and intermediate triangle centroids. Boundary selection and midpoint or centroid routing can exclude otherwise viable routes.

The optional cost criterion defaults to `LibNavMesh.PathCost.PLANAR_DISTANCE`. `LibNavMesh.PathCost.LEAST_ASCENT` minimizes planar distance plus the sum of positive elevation changes along these segments, with equal weight per yard. Descents do not cancel climbs and there is no separate steepness penalty; either criterion is limited to the routes represented by this search.

### Route-Quality Goals

These are goals for future work, not additional guarantees of the current prototype. For acceleration, compare against the existing fine-triangle search using the same registered tiles, endpoints, movement rules, and cost criterion.

- Evaluate the trade-off between route quality and speed rather than requiring exact reference cost. A roughly 15-yard difference on the reported 7,512-yard route is a point of reference, not a hard limit; measure results before deciding what is acceptable. The reference optimizes only the current centroid-and-edge-midpoint graph, not all continuous paths over the terrain.
- Preserve the reference search's route availability and existing error-code semantics: an optimization must not turn a valid route into `NO_PATH`, report a route that violates the reference movement rules, or change `NO_COVERAGE` into `NO_PATH`. Unexpected search failures must remain distinguishable from `NO_PATH`. If acceleration data is unavailable or incompatible, use the reference search.
- Preserve the directional walking rule on every traversed triangle: uphill movement is blocked when that triangle's steepest slope exceeds 50 degrees, while downhill and level movement remain allowed. Do not treat an entire steep triangle as categorically impassable. These are terrain-model constraints, not proof that a player can follow the route in game.
- Compare accelerated and reference searches on identical inputs, including arbitrary endpoints, both directions, holes, steep slopes, tile seams, disconnected terrain, and both cost criteria. Report both costs and their difference, and validate reachability and reconstructed segment constraints separately from cost.
- Measure search time, reconstruction time, preprocessing time, generated-data size, and runtime memory alongside route cost. Include the long cross-tile route reported in game and distinguish desktop benchmarks from in-game results.

### Reproducing pathfinding measurements

`tools\benchmark_pathfinding.lua` loads the registered tiles and runs the production pathfinder without frame scheduling. It prints query timing and memory to stderr, and every waypoint with 17 significant digits to stdout. Compare stdout from the original and modified library using the same Lua runtime, tiles, and unrounded endpoint coordinates; the optional four coordinates follow the profiling argument. `sync` performs one unsliced search, while `sliced` resumes immediately after each yield and does not simulate frame delays.

```powershell
lua tools\benchmark_pathfinding.lua "C:\path\to\baseline.lua" data\wowf\1.60.1.71346\azeroth planar sync none > before.txt
lua tools\benchmark_pathfinding.lua LibNavMesh.lua data\wowf\1.60.1.71346\azeroth planar sync none > after.txt
Compare-Object (Get-Content before.txt) (Get-Content after.txt) -SyncWindow 0
```

Use `ascent` for least-ascent routing and `sample` instead of `none` for Lua-instruction sampling. Sampling adds overhead and attributes instructions to the executing Lua function, not time spent inside native calls. Timings are desktop measurements, not WoW frame times, and the reported memory delta is not a peak. The defaults reproduce the rounded coordinates from the reported route, not necessarily the exact in-game inputs.

For a stronger differential check, use `trace` followed by a distinct output file for each run. Each trace records every heap insertion and removal, including node ID and the score at full precision; compare these files as well as stdout. Tracing adds substantial I/O overhead, so do not compare its query timings.

```powershell
lua tools\benchmark_pathfinding.lua "C:\path\to\baseline.lua" data\wowf\1.60.1.71346\azeroth planar sync trace before.trace > before.txt
lua tools\benchmark_pathfinding.lua LibNavMesh.lua data\wowf\1.60.1.71346\azeroth planar sync trace after.trace > after.txt
(Get-FileHash before.trace).Hash -eq (Get-FileHash after.trace).Hash
```

On Windows with Lua 5.1 and 736 Azeroth tiles, three paired runs of the rounded forward planar route had median query times of 4.243 s before and 3.242 s after the search optimizations. All 23 waypoint coordinates matched exactly. The before/after end-of-query memory deltas were approximately 402/325 MiB, excluding the registered tiles; they include uncollected allocations and are not peak measurements. A sliced run produced the same route and 1,285 yields in each version. Reverse planar and both ascent directions also matched exactly.

For the reported route in the live client, the user measured 10,625 ms before and 8,548 ms after, with both logs reporting 23 points and 5,430.0 yd. A subsequent unsliced, single-frame run reported 5,444 ms. These individual measurements include different scheduling and run-to-run effects; the rounded summaries do not establish exact waypoint equality.

The desktop baseline's sampled instruction counts were 9,283 in adaptive-neighbor enumeration, 7,652 in adaptive-cell decoding, 7,190 in neighbor evaluation, 6,219 in heap popping, and 5,169 in gradient computation. These are sample counts, not milliseconds. The comparisons do not establish equivalence for every possible query.

In a separate Lua 5.1 microbenchmark of three million iterations, the index-and-sum loop took 0.037 s, numeric table lookup 0.057 s, lookup using a string retrieved from another table 0.101 s, lookup after converting the index with `tostring` 0.788 s, and locally aliased `string.byte` 0.091 s. These include loop and indexing costs and are not interchangeable operations or in-game measurements. Search-node keys are already numeric; the string tile keys are used at tile lookup and seams, not for each heap operation.

In a subsequent optimization round against commit `78c4b3ab`, three paired Lua 5.1 runs of the rounded forward route had median query times of 3.158 s before and 2.946 s after. End-of-query memory deltas were 325.4 and 245.3 MiB, respectively, including uncollected allocations rather than peak memory. Across forward and reverse planar and ascent routes, plus sliced forward planar, heap insertion/removal sequences, full-precision scores, and returned waypoints matched the baseline. The forward planar trace contained 429,898 insertions and 428,729 removals. Fine and adaptive synthetic fixtures also matched the baseline's waypoint coordinates and error returns.

For the user's exact macro inputs, separate baseline and optimized WoW runs produced identical full-precision dumps of all 23 route points. The optimized synchronous run took 5,244 ms; the earlier baseline run took 5,444 ms, but these individual runs do not establish a reliable speedup. Desktop Lua 5.1 heap traces and waypoint output also matched using the exact in-game inputs.

The forward trace visited 385,676 distinct nodes across 58 tiles, with sparse IDs on most tiles. Lua's table layout is runtime-dependent; numeric array entries can improve locality within each predecessor record, but separate records are not contiguous with one another. In one desktop experiment, replacing those records with seven sparse parallel tables took 3.500 s and a 300.4 MiB end-of-query delta versus 2.975 s and 245.3 MiB for the record representation. A separate per-tile node-table experiment took 3.213 s and 247.2 MiB versus 3.187 s and 245.3 MiB for the global node tables. Neither experiment was retained.

After deferring centroid lookup, further Lua 5.1 experiments on the exact forward route did not show a reliable benefit from adaptive-cell lookup tables, zero-level and zero-packed-cell shortcuts, cached gradient steepness, inlined gradient height decoding, leaf-presence fast paths, precomputed heap-parent indices, or skipping unused uphill calculations. The cached-steepness experiment also increased the end-of-query memory delta from 207.8 to 213.9 MiB. These candidates were not retained.

Precomputing the four triangle-pattern gradient vectors had medians of 3.024 s before and 3.000 s after in ten paired Lua 5.1 desktop runs; the median paired difference was 39 ms. Full heap traces and returned waypoints matched for both costs and directions and for sliced forward planar search. One unprofiled WoW run took 4,805 ms versus the earlier 4,838 ms, and all 23 full-precision route points matched; the individual in-game timings are too close to establish a reliable speedup.

Path smoothing is applied to the returned route: shortcuts are checked leaf by leaf against the directional movement rule and, for `LEAST_ASCENT`, must not increase length plus ascent relative to the route they replace. Smoothing can therefore return a shorter route than the raw search graph. Display-only simplification does not change the returned path.

On success, `FindPath` returns an opaque handle. `GetPathWaypoints(path)` exposes the actual mutable array of planar points:

```lua
{
    { mapID = ..., worldX = ..., worldY = ... }, -- requested origin
    -- smoothed route points; steep terrain keeps extra bends
    { mapID = ..., worldX = ..., worldY = ... }, -- requested destination
}
```

Every returned point includes its numeric `mapID`. The current query uses the compiler's triangle-presence mask and quantized heights to reject uphill movement on surfaces steeper than 50 degrees; it does not return elevation. Cross-tile routes on one map work through shared tile-boundary edges when both tiles are loaded; cross-map routes are not implemented. Exported terrain uses `X, height, Z`; the in-game `worldX` axis corresponds to exported horizontal `Z`, and `worldY` corresponds to exported horizontal `X`. Neither public coordinate is elevation.

Do not assign a different `mapID` to each vertical layer at the same planar location; `mapID` remains the actual exported `Map.db2` coordinate-space ID. Handling ambiguous overlapping surfaces is a future requirement, not a feature of the current terrain-only implementation.

## Getting the Player's Map ID and Planar Coordinates

The documented in-game API chain is `C_Map.GetBestMapForUnit("player")` to get a zone `UIMapID`, `C_Map.GetPlayerMapPosition(uiMapID, "player")` to get its local map position, then `C_Map.GetWorldPosFromMapPos(uiMapID, mapPosition)` to get `continentID, worldPosition`. The Warcraft Wiki lists these APIs for Classic Era 1.15.9. The returned `worldPosition.x` and `worldPosition.y` provide the planar values for the API's `worldX` and `worldY` fields, not terrain elevation; in-game testing confirmed `worldPosition.x` follows the vertical-on-map axis, while `worldPosition.y` follows the horizontal-on-map axis. The export-tile cross-check documented below confirms how these world axes correspond to terrain `X,Z`. `continentID` is the candidate source for the numeric route `mapID`.

Before using those returns directly, verify in the target client that `continentID` matches the exported `Map.db2` ID (`0` for Eastern Kingdoms, `1` for Kalimdor), `worldPosition.x` aligns with exported horizontal `Z`, and `worldPosition.y` aligns with exported horizontal `X`. These APIs may return no position when the map or unit position is unavailable, so the caller must handle absent results.

Run this in chat while outdoors. The printed values are labeled in order: UI map ID, `continentID`, `worldX`, `worldY`, viewer tile X, viewer tile Y.

```text
/run local u=C_Map.GetBestMapForUnit("player");local p=C_Map.GetPlayerMapPosition(u,"player");local m,w=C_Map.GetWorldPosFromMapPos(u,p);print("ui,map,worldX,worldY,vX,vY",u,m,w.x,w.y,math.floor(32-w.y/533.333),math.floor(32-w.x/533.333))
```

An in-game check at Brackwell Pumpkin Patch in Elwynn Forest returned `UIMapID = 1429`, `continentID = 0`, and `worldPosition = (-9701.60, -906.54)`, yielding viewer tile `(X=33, Y=50)` and filename `adt_33_50.obj`. Visual inspection in wow.export confirmed that tile, and the file exists in the current export. Its first vertex is `X=-533.333, Z=-9600`, consistent with the world-coordinate axes being transposed relative to exported horizontal `X,Z`.

References: [C_Map.GetBestMapForUnit](https://warcraft.wiki.gg/wiki/API:C_Map.GetBestMapForUnit), [C_Map.GetPlayerMapPosition](https://warcraft.wiki.gg/wiki/API:C_Map.GetPlayerMapPosition), and [C_Map.GetWorldPosFromMapPos](https://warcraft.wiki.gg/wiki/API:C_Map.GetWorldPosFromMapPos).

## Converting World Coordinates to ADT Tile Indices

The exporter names files in its internal `Y_X` order, but the viewer presents coordinates as `(X,Y)` and those axes are transposed when converted to the internal tile indices. For coordinates aligned to the exported terrain frame, calculate `viewerTileX = floor(32 - worldY / TILE_SIZE)` and `viewerTileY = floor(32 - worldX / TILE_SIZE)`, where `TILE_SIZE = 533.333333...`; the matching filename is `adt_<viewerTileX>_<viewerTileY>.obj`. In internal filename/schema order, `tileY = viewerTileX` and `tileX = viewerTileY`.

The relationship was checked against the origins of `adt_25_56.obj`, `adt_25_55.obj`, `adt_24_56.obj`, and `adt_24_55.obj`, and visually confirmed for Brackwell Pumpkin Patch with `adt_33_50.obj`. At tile boundaries, floating-point rounding can select either neighbor, so the runtime should check adjacent tile candidates near a boundary rather than rely on a single rounded result.

On failure, return `nil`, a stable error code, and optionally a diagnostic message:

| Error code | Meaning |
| --- | --- |
| `INVALID_ARGUMENT` | A required argument is malformed or out of range. |
| `NO_COVERAGE` | The compiled navigation data does not cover an endpoint or region required by the query. |
| `NO_PATH` | Relevant navigation data is available, but no route can be produced, including when an endpoint is not on present terrain, a height sample is missing, or no permitted walking route connects the endpoints. |

`FindPath` is synchronous: it returns a route or failure immediately and does not wait for or trigger a data load. Most callers only need to check whether `path` is present. Callers that need to react differently can branch on the three stable error codes; the optional diagnostic message may explain endpoint matching failures, but is not a stable value to parse. The library reports failures as return values rather than throwing errors for ordinary query outcomes. It does not own UI or decide how a consumer should display failures.

## Compiled Heightfield Data

The C++ converter prototype is documented in [heightfield-compiler.md](./heightfield-compiler.md). It emits one Lua data chunk per terrain tile, registered through `LibNavMesh.RegisterTile`. Each tile stores 33,025 quantized terrain heights, a 65,536-slot triangle presence mask when needed, and an adaptive level map computed from slope and triangle presence. Neighbor relationships are inferred rather than serialized.

The runtime implements A* over triangle centroids and bounded nearest-centroid endpoint matching. It traverses tile boundaries on the same map, but does not implement step-height filtering or clearance.

In-game testing (debug builds only): `/libnavmesh path new`, `/libnavmesh path mode <async|sync|sliced>`, `/libnavmesh path add [uiMapId] [x] [y]` (UI-map-local coordinates, as 0-1 fractions or 0-100 percentages; not world coordinates), `/libnavmesh path remove [index]`, `/libnavmesh path close [id]`, `/libnavmesh path select [id]`, `/libnavmesh path delete [id]`, `/libnavmesh path list`, and `/libnavmesh path dump [id]`. Closing a path with at least two waypoints routes each consecutive pair and draws the combined route on the World Map. Adding or removing waypoints does not start a search; removal clears the displayed route, and closing again reroutes it. On completion, the reported planar length sums the distances between all unsimplified route points, across every leg. A closed path rejects further waypoints. Keep `worldX/worldY` distinct from the exporter's `X/Z` axes when consuming the heightfield.

`path dump` prints the input waypoints and completed route points as map ID and full-precision world coordinates. It reports when a route is unavailable or still running. Enable `/chatlog` before dumping to save the output in the client's chat log. Debug paths are in memory and are lost on UI reload, so a dump command added after a path was created cannot recover that earlier path after reloading.

The default `async` mode spreads searches across frames. Set `sync` before closing the path to time the unsliced search in one frame, or set `sliced` to resume the same coroutine immediately without frame scheduling. Both report search-only elapsed time and yield count; garbage collection and operating-system scheduling can still affect timings. They can freeze the client or hit its script time limit; use them only for debugging. Changing mode affects the next routing, not one already in progress. Reload before each comparison to reset library caches; other consumers can warm them again.

```text
/libnavmesh path new
/libnavmesh path mode sync
/libnavmesh path add 1429 33.4 52.0
/libnavmesh path add 1428 29.8 47.2
/libnavmesh path close 1
```

Replace `sync` with `sliced` to measure coroutine yielding without frame delays, or omit the mode line for normal asynchronous routing. Compare dumped waypoints as well as timings; equal route lengths alone do not prove equal routes.

On the reported forward route, one profiled WoW run took 6,022 ms and returned the same full-precision route as the baseline. Its largest measured self times were 1,204 ms for the neighbor visitor, 914 ms for adaptive-neighbor enumeration, 801 ms for gradient lookup or computation, 501 ms for adaptive-cell decoding, 473 ms for heap popping, and 467 ms for triangle-centroid lookup or computation. These are one instrumented run, not unprofiled timings.

An experiment prompted by that profile deferred centroid lookup until it was needed, while retaining the original centroid at sliced progress yields. Three paired Lua 5.1 desktop runs with the exact in-game endpoints had median query times of 3.096 s before and 2.798 s after; their end-of-query deltas were 245.4 and 207.8 MiB, including uncollected allocations. Full heap traces and returned waypoints matched for forward and reverse planar and ascent searches and a sliced forward planar search. In WoW, one profiled run took 5,496 ms and reduced centroid calls from 632,109 to 383,716. A separate unprofiled synchronous run took 4,838 ms, versus the earlier 5,244 ms; these individual timings can vary. Both new in-game dumps matched the baseline's 23 full-precision route points.

An expanded WoW profile of that route measured 203 ms self time in 1,206,282 height-sample calls, 202 ms in 1,215,961 leaf-presence calls, 27 ms in 92,039 triangle-presence calls, and 10 ms in 5,738 cross-tile-neighbor calls. A separate desktop probe found 1,138,849 of 1,467,202 adaptive-cell calls decoded level zero. Profiling overhead and run-to-run variation mean these values are not uninstrumented performance measurements.

## Decisions To Validate

- Validate the converter on both steep terrain and a tile with missing triangles before choosing a route-test fixture.
- Cross-map paths require explicit navigation links between map datasets. The initial single-tile terrain slice can only route within its available map coverage; different endpoint `mapID` values do not become connected merely because both datasets exist.
- Confirm whether the terrain-only fixture has overlapping walkable surfaces. Do not overload `mapID` to distinguish vertical layers; if the planar inputs cannot distinguish the surface, follow the documented `NO_PATH` behavior.
- Validate the current 50-degree walking rule, quantization precision, and future step/clearance thresholds against measurable in-game tests.
- Choose whether generated tile chunks are loaded in the main addon or in dependent, region-specific data addons.
- Check route behavior at the single tile's boundary before specifying cross-tile connectivity in detail.

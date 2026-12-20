# Path Search Optimization

Goals, how to measure, current figures, and what has been tried, including what was rejected, so the same idea is not retried blindly. Terms such as leaf, cell map, portal, entrance, edge and hub are defined in the [glossary](glossary.md). Entries with their full measurements up to 2026-12-13 are in the Git history of this file.

## Goals and Constraints

- Minimize path-query latency; sub-100 ms for medium routes is the aspirational target. Speed is tuned after the world features are correct (see [world-features.md](world-features.md#order)).
- The raw search result may differ slightly from the optimal route, provided the smoothed route is not noticeably worse in travel time. Compare finished routes, not only raw search cost.
- Do as much work offline in the compiler as possible. Any change that substantially increases data size on disk or in memory needs a discussion before it is adopted.
- The search must not decode data into larger tables; see the [field budget](navmesh-compiler.md#field-budget).

## Measuring

Benchmarks run with the Lua 5.1 interpreter described in [navmesh-compiler.md](navmesh-compiler.md#testing-compiled-tiles). Desktop timings are not in-game timings, but the ratio is steady enough to compare changes: 1.85 to 1.89 for a warm synchronous query (see [In-Game Reference](#in-game-reference-2026-12-18)).

Every change is measured on four axes, before and after (see [AGENTS.md](../AGENTS.md#performance-measurements)). `measure.lua` takes the first three for one map, and the size of its data:

```powershell
tools\lua51\bin\lua51.exe tools\benchmarks\measure.lua data\<product>\<version>\azeroth
```

- **Search speed**: synchronous query time on every benchmark route, as the median of 11 warm runs; the first query, which decodes and keeps the cluster blocks it touches, is not counted. Alternate the old and new versions over several rounds: run-to-run noise is a few percent.
- **Search memory**: the `collectgarbage("count")` difference over one query with the collector stopped, as the median of the same runs.
- **Initial footprint**: `collectgarbage("count")` after loading the library and every tile of the map, less the count before; in game, `GetAddOnMemoryUsage` before any search.
- **Disk**: the total size of `data/`, for example `(Get-ChildItem data -Recurse -File | Measure-Object Length -Sum).Sum / 1MB`; `measure.lua` also prints the size of the map it loads.

**One route.** `route.lua <map-data-dir> [originX originY goalX goalY] [--flat] [--obstacles <debug-dir>]` runs the library's search, reports the route's length, points, expansions and time, and checks it every quarter yard against the fine triangles, other than on its slides, independently of the search. `--flat` drops the cluster graphs and searches the whole portal graph, which gives the best portal route to compare with, slowly. `--obstacles` also looks each sample up in the bitmaps of a [compiler debug folder](navmesh-compiler.md#compiler-forms) and reports samples where the terrain is blocked; on a bridge or another floor above the terrain that is expected.

**Many routes.** The benchmark routes are too few to catch rare faults. `sweep.lua <map-data-dir> <map-id> [count] [seed] [radius] [maxFallHeight]` runs seeded random queries on one map (2,000 by default, each destination at most 600 yd away, with the default fall limit), counts each outcome and lists every route the search found but verification refused. It exits nonzero if any exist, so the target is 0 on every map. The search time it prints is summed over busy cores, so use `measure.lua` to compare speed.

**The same routes.** `compare_libraries.lua <library.lua> <map-data-dir> <none|sample> [originX originY goalX goalY]` checks that a change leaves routes unchanged. It prints every waypoint with 17 significant digits to stdout, and timing and memory to stderr. Run it on both versions of the library and compare the outputs:

```powershell
tools\lua51\bin\lua51.exe tools\benchmarks\compare_libraries.lua "C:\path\to\baseline.lua" data\<product>\<version>\azeroth none > before.txt
tools\lua51\bin\lua51.exe tools\benchmarks\compare_libraries.lua LibNavMesh.lua data\<product>\<version>\azeroth none > after.txt
Compare-Object (Get-Content before.txt) (Get-Content after.txt) -SyncWindow 0
```

`sample` instead of `none` samples Lua instructions per function; it slows the search and does not count time inside native calls.

**In game**, with debugging enabled locally, the reference measurement is this macro:

```text
/libnavmesh path new
/libnavmesh path mode sync
/libnavmesh path add 1429 33.4 52.0
/libnavmesh path add 1428 29.8 47.2
/libnavmesh path close
```

`sync` reports the search time of one unsliced call, and can freeze the client or hit its script time limit; `async`, the default, spreads the search across frames. Reload before each comparison so no warm caches carry over, and compare ranges over several runs. `/libnavmesh path dump [id]` prints the waypoints with full precision; enable `/chatlog` first to save them.

### Benchmark Routes

| Name | Origin (worldX, worldY) | Destination (worldX, worldY) | Class | Notes |
| --- | --- | --- | --- | --- |
| stormwind-blackrock | -9143.166, 376.158 | -7952.633, -1139.558 | medium | Stormwind front entrance (Elwynn Forest) to the ramp at the south entrance of Blackrock Mountain (Burning Steppes); tiles `adt_31_49` to `adt_34_46`. The default route of the tools. |
| stratholme-thandol | 3278.867, -3379.094 | -2238.133, -2454.267 | long | North of Eastern Plaguelands to Thandol Span (Wetlands); tiles `adt_38_25` to `adt_36_36`. |
| plaguelands-stranglethorn | 3278.867, -3379.094 | -14244.513, 325.602 | very long | North of Eastern Plaguelands to the south of Stranglethorn Vale, through Dun Algaz; tiles `adt_38_25` to `adt_31_58`. |

## Current Figures

### In-Game Reference (2026-12-18)

The figures to compare later in-game measurements with, taken with [slides](#slides-instead-of-walkable-steep-ground-2026-12-18) in place but before the [clearance](#clearance-from-obstacles-2026-12-18); they replace all earlier ones. Each is taken over 12 synchronous `FindPath` calls, 3 seconds apart:

| Route | Median | Slowest | Desktop | Ratio |
| --- | --- | --- | --- | --- |
| stormwind-blackrock | 424 ms | 433 ms | 228 ms | 1.86 |
| stratholme-thandol | 671 ms | 694 ms | 355 ms | 1.89 |
| plaguelands-stranglethorn | 2,903 ms | 3,018 ms | 1,571 ms | 1.85 |

The initial footprint with all three maps loaded is 144.0 MiB, by `GetAddOnMemoryUsage` right after a reload; the desktop footprints of the three maps add up to 143.7 MiB.

The times were measured with this macro, with each route's coordinates. Line 12 is the result: the count, the median, the slowest, and an error code or nil:

```text
/run local t,d={},debugprofilestop C_Timer.NewTicker(3,function()local s,_,e=d(),LibStub("LibNavMesh").FindPath({mapID=0,worldX=-9143.166,worldY=376.158},{mapID=0,worldX=-7952.633,worldY=-1139.558})t[#t+1]=d()-s sort(t)print("SB",#t,t[6],t[#t],e)end,12)
```

### Straighter Corners (2026-12-20)

Two changes against small left and right kinks. A segment may step between the ground and a layer piece, or between two pieces, wherever they touch, other than at the tile's [link gaps](navmesh-compiler.md#linkgaps); before, it could only do so at the one point stored per link. And the corners that smoothing leaves are [pulled tight](path-search.md#smoothing-and-verification) instead of staying where the search passed. Desktop Lua 5.1; each time is the median of the medians of eight rounds of `measure.lua`, with the range in parentheses, and the order of before and after swapped every round:

| Axis | Before | After |
| --- | --- | --- |
| stormwind-blackrock, 81 and 59 points | 241 ms (234 to 245), 18.45 MiB | 334 ms (316 to 348), 18.20 MiB |
| stratholme-thandol, 183 and 164 points | 380 ms (363 to 390), 26.89 MiB | 476 ms (451 to 502), 26.35 MiB |
| plaguelands-stranglethorn, 446 and 398 points | 1,722 ms (1,641 to 1,740), 83.24 MiB | 1,548 ms (1,528 to 1,588), 77.33 MiB |
| Initial footprint, Azeroth / Kalimdor / 2991 | 61.8 / 77.7 / 2.9 MiB | 62.2 / 79.0 / 2.9 MiB |
| Disk, Azeroth / Kalimdor / 2991 | 31.9 / 39.8 / 1.3 MiB | 32.2 / 40.5 / 1.3 MiB |
| Disk, all data | 73.0 MiB | 74.0 MiB |

- **Short and medium searches are slower, the longest is faster:** 39% and 25% more time, and 10% less. The time goes to pulling tight, which adds 20 million Lua instructions to the 46 million of a search on stormwind-blackrock. The second smoothing pass now looks only 32 waypoints ahead, which saves more the longer the route is.
- **Routes have 72% fewer small kinks** other than at slides: 31,832 before, 21,370 with the crossings alone and 9,013 with both, over 12,769 random and flight point routes on the three maps. Those left lie at about 620 places that many of the routes share.
- **Travel is 0.8 to 1.3% faster** in total, depending on the set of routes. No route is lost, and none is more than 1.5 s slower.
- **Searches allocate 1 to 7% less.**
- **Footprint and disk grow by up to 2%,** the price of `linkGaps`: 499 bytes per tile on Azeroth and 1,299 on Kalimdor.
- **In game,** stormwind-blackrock takes 593 ms (median of 12, slowest 612), stratholme-thandol 861 ms (slowest 895) and plaguelands-stranglethorn 2,709 ms (slowest 2,825), against 424, 671 and 2,903 ms in the [reference](#in-game-reference-2026-12-18), which predates the clearance.

### Clearance From Obstacles (2026-12-18)

The compiler keeps routes twice the player's radius from obstacles [where there is room](world-features.md#clearance). Desktop Lua 5.1; each time is the median of the medians of eight rounds of `measure.lua`, with the range in parentheses, and the order of before and after swapped every round:

| Axis | Before | After |
| --- | --- | --- |
| stormwind-blackrock, 81 points | 228 ms (225 to 248), 18.65 MiB | 233 ms (225 to 248), 18.45 MiB |
| stratholme-thandol, 175 and 183 points | 361 ms (354 to 384), 26.74 MiB | 367 ms (356 to 386), 26.89 MiB |
| plaguelands-stranglethorn, 405 and 446 points | 1,598 ms (1,561 to 1,699), 82.04 MiB | 1,647 ms (1,621 to 1,720), 83.24 MiB |
| Initial footprint, Azeroth / Kalimdor / 2991 | 62.2 / 78.6 / 2.9 MiB | 61.8 / 77.7 / 2.9 MiB |
| Disk, Azeroth / Kalimdor / 2991 | 32.1 / 40.1 / 1.3 MiB | 31.9 / 39.8 / 1.3 MiB |
| Disk, all data | 73.5 MiB | 73.0 MiB |

- **The longest search is about 3% slower,** in seven of the eight rounds. The other two are 2% slower by their medians, which is within the noise. Two searches allocate 1% more. Both are the price of the clearance: routes have more points, and more ground cells carry a mask, 9% more bytes of `groundMasks` per tile on Azeroth.
- **Footprint and disk shrink by about 1%,** because the dropped floors leave fewer layer pieces and links.
- **Routes keep clear.** The stormwind-blackrock route spends 18 yd within 0.75 yd of collision instead of 55.
- **Travel takes 0.1 to 0.2% longer** in total, over about 12,770 random and flight point routes on the three maps. One of them has no route anymore, and 10 take over 5% and 3 s longer.
- **Routes have more small kinks,** where they turn left and right within a few yards: 18 to 39% more, depending on the set of routes.
- **Compiling the three maps takes 5 min 51 s** instead of 3 min 46 s.
- Not measured in game.

### Slides Instead of Walkable Steep Ground (2026-12-18)

Steep ground is absent from the data, and the ways down it are [slides](path-search.md#slides). Desktop Lua 5.1, with the default fall limit; each time is the range of the medians of three alternating rounds of `measure.lua`:

| Axis | Before | After |
| --- | --- | --- |
| stormwind-blackrock, 77 and 81 points | 246 to 248 ms, 20.65 MiB | 227 to 229 ms, 18.65 MiB |
| stratholme-thandol, 132 and 175 points | 361 to 364 ms, 28.89 MiB | 354 to 358 ms, 26.74 MiB |
| plaguelands-stranglethorn, 336 and 405 points | 1,598 to 1,610 ms, 85.60 MiB | 1,566 to 1,584 ms, 82.04 MiB |
| Initial footprint, Azeroth / Kalimdor / 2991 | 84.9 / 111.7 / 4.9 MiB | 62.2 / 78.6 / 2.9 MiB |
| Disk, Azeroth / Kalimdor / 2991 | 52.4 / 71.5 / 3.3 MiB | 32.1 / 40.1 / 1.3 MiB |
| Disk, all data | 127.2 MiB | 73.5 MiB |

- **Every axis improves.** Searches are 2 to 8% faster and allocate 4 to 10% less.
- **The data shrinks by 42%,** because a triangle's uphill direction is no longer stored: `fineTriangles` falls from 35,749 to 3,528 bytes per tile on Azeroth, while `slides` adds 3,243.
- **Routes change on purpose.** On 3,400 to 3,800 random queries per map that had a route before, 5% (2991) to 9% (Azeroth) have none under the default limit, and the rest take 5% (2991), 13% (Azeroth) and 20% (Kalimdor) more travel time in total. Between flight points, 2% have none, and the rest take 2% (Azeroth) and 8% (Kalimdor) longer.
- **No route failed verification,** on 2,000 random queries per map with the default limit and 3,000 per map with each of the limits 20, 30, 65 and 82 yd.
- **In game,** see the [reference](#in-game-reference-2026-12-18) above. The version before the change was not measured there.

### Cleanup (2026-12-16)

Before and after the cleanup of the library, compiler and tools. Desktop Lua 5.1; each time is the range of three alternating rounds of `measure.lua`:

| Axis | Before | After |
| --- | --- | --- |
| stormwind-blackrock, 77 points | 245 to 267 ms, 20.65 MiB | 245 to 246 ms, 20.65 MiB |
| stratholme-thandol, 132 points | 371 to 391 ms, 28.89 MiB | 364 to 367 ms, 28.89 MiB |
| plaguelands-stranglethorn, 336 points | 1,611 to 1,615 ms, 85.60 MiB | 1,599 to 1,709 ms, 85.60 MiB |
| Initial footprint, Azeroth / Kalimdor / 2991 | 86.8 / 114.0 / 5.0 MiB | 85.1 / 111.7 / 4.9 MiB |
| Disk, Azeroth / Kalimdor / 2991 | 225.8 / 295.1 / 12.2 MiB | 221.0 / 289.1 / 11.9 MiB |
| Disk, all data | 533.1 MiB | 521.9 MiB |

- **Search speed and memory are unchanged.** The 1,709 ms is the first of the three rounds; the other two took 1,599 and 1,600 ms.
- **Footprint and disk shrink by about 2%,** because layer pieces no longer store heights, which only the removed `worldZ` of endpoints read.
- **Routes are identical,** to the last digit of every waypoint, on 3,000 random queries per map up to 1,200 yd, the three benchmark routes and the Blackrock Mountain ramp.
- Not measured in game.

### Compressed Tile Files (2026-12-16)

Packed fields are stored as zlib data in Base64 instead of escaped Lua strings, and decoded by `RegisterTile` as each tile loads. Desktop Lua 5.1, the medians of three alternating rounds before and after, on a busier machine than the figures above:

| Axis | Before | After |
| --- | --- | --- |
| stormwind-blackrock | 289 to 302 ms, 20.65 MiB | 275 to 299 ms, 20.65 MiB |
| stratholme-thandol | 419 to 448 ms, 28.89 MiB | 416 to 462 ms, 28.89 MiB |
| plaguelands-stranglethorn | 1,890 to 2,019 ms, 85.60 MiB | 1,822 to 1,975 ms, 85.60 MiB |
| Initial footprint, Azeroth | 84.9 MiB | 85.0 MiB |
| Disk, Azeroth / Kalimdor / 2991 | 221.0 / 289.1 / 11.9 MiB | 52.4 / 71.5 / 3.3 MiB |
| Disk, all data | 521.9 MiB | 127.2 MiB |
| Loading all three maps | 4,657 to 5,483 ms | 2,499 to 2,605 ms |

- **The data is the same:** every field of all 1,754 tiles decodes to its former bytes, so search speed and memory differ only by noise. The footprint grows by under 0.1 MiB, for the decoding code.
- **Confirmed working in game,** where the client's own decoder does the work; load time there was not measured.

## Findings

### In-Game Operation Costs (2026-12-12)

A temporary debug command (since removed) timed single operations in game, about one million of each, and reported nanoseconds per operation over an empty loop. Results, net of the loop:

| Operation | In game | Desktop Lua 5.1 |
| --- | --- | --- |
| `j % 7`, `array[j]`, `record.field`, `weak[record]` | 4–12 ns | 4–8 ns |
| `(j - j % 7) / 7`, `j < 100 and j or 100` | 13–15 ns | 5–10 ns |
| `hash[key]`, key about 1e9 (hash part) | 24 ns | 16 ns |
| `2 ^ (j % 8)` | 26 ns | 16 ns |
| Lua function call | 44 ns | 15 ns |
| `sqrt`, `floor`, `min`, `bit.band` | 45–53 ns | 17–23 ns |
| `byte(s, j)` | 62 ns | 33 ns |
| `byte(s, j, j + 3)` and decode | 116 ns | 56 ns |
| New three-element table | 189 ns | 172 ns |
| Number-to-string key `(j % 64) .. "_31"` and lookup | 291 ns | 227 ns |

Every C function call, and every Lua function call, costs about four to five table reads in game; the gap is larger than on the desktop. Hot code should avoid `floor`, `min`, `max`, `abs` and small helper calls, decode each packed value once, and never build string keys. Packed strings use 1 byte per byte, against 16 bytes per array value and about 40 per hash entry, so tables are only worth it for small or query-scoped data.

### Phase Breakdown (2026-12-13)

Shares of a warm query, measured on terrain-only data, before walkable surfaces and water; measure again before tuning:

| Phase | stormwind-blackrock | stratholme-thandol |
| --- | --- | --- |
| Query, median | 87 ms | 152 ms |
| Endpoint floods | 9% | 11% |
| Cluster search, about 6 µs per expansion | 56% | 37% |
| Portal searches of hops that no straight line walks | 25% | 31% |
| Greedy smoothing pass | 3% | 4% |
| Exhaustive smoothing pass | 6% | 16% |
| Verification, straight-line checks, the rest | 1% | 2% |

It was taken by wrapping the phase functions with `debug.setupvalue`, found by searching upvalues recursively from `FindPathCore`. `os.clock` ticks in whole milliseconds on Windows, so use means, not medians, for phases shorter than that.

### What Made the Search Fast

From 3,030 ms to 91 ms for stormwind-blackrock on terrain-only data, 2026-12-11 to 2026-12-13:

- **The cluster graph** (3,030 to about 160 ms). With a straight-line heuristic, A\* over the leaves floods every dead end, because mountains make routes about three times longer than the straight line. Clusters of 32 cells were the best balance: 16 enlarge the abstract search, 64 the endpoint floods and refinement.
- **Reachability hubs** (226 s to 38 ms for an unreachable destination). No group of entrances dominates, so one "main component" would not do; 16 hubs prove most answers before the search, at 8 bytes per entrance, or 20 with a pair of masks per fall tier.
- **Portals instead of triangle centroids.** Centroids of large merged leaves distort costs so much that the search chose a wrong corridor.
- **Entrances group only mutually reachable portals,** which costs more entrances than grouping by position, but loses no connection next to steep terrain.
- **Pulling tight, what did not help:** walking only the part of a trial line near the corner (the final check then failed too often, 5% more instructions), trying places past the middle of the range (no clear gain), and testing first where the last line was blocked (2% fewer, for 50 lines of code).
- **A second smoothing pass with a short look-ahead.** Trying the next 32 waypoints instead of every later one takes a third fewer instructions for smoothing on stormwind-blackrock, for the same travel time on 12,769 test routes.
- **Straight-line hops.** Most hops need no portal search; that removed about two thirds of them for routes about 0.1% longer.
- **Reading packed data in place,** with as few C calls and table allocations as possible: search leaves are arrays, portal lists are shared per query, an expanded node is marked by negating its cost, and the heap push is inlined in the two hottest loops. Relaxing edges inline instead of through a closure, and caching cluster blocks per query, cut the cluster search by about a quarter.

### Tried and Rejected

| Idea | Result |
| --- | --- |
| Weighted A\* over the leaves, heuristic × 1.2 to 5 | Up to four times faster, but still above 120,000 expansions, since it floods the dead end anyway |
| Weighted heuristic in the cluster search, × 1.1 to 1.5 | Total time barely moves until routes get noticeably longer, up to 6.4%, as the hops it picks cost more to refine |
| Reusing the endpoint floods for the first and last hops | Would save under 1% |
| Heights in the tiles | 63% of the former format; the search needs only each triangle's class |
| Measuring routes in parallel | Raised the medians by 4 to 12% |

## Idea Backlog

Same routes:

- Allocate less per query; leaf arrays and the `portalX`, `portalY` and `portalB` entries were most of what was left.

Same quality if done carefully:

- A landmark (ALT) heuristic for the cluster search. Landmark distances are admissible lower bounds, so taking the larger of them and the straight-line bound keeps the search optimal with fewer expansions. It is also what [off-mesh links](world-features.md#step-3-off-mesh-links) need.
- Precompute the routes of hops whose straight line is blocked, at a disk cost.
- Move the points where a route enters and leaves water (see [Straightened Lengths](world-features.md#straightened-lengths)).

Trading quality for speed:

- A second hierarchy level for very long routes; coarser abstraction gives worse coarse paths.

Size:

- Merge more terrain into larger convex regions; fewer fine records shrink `fineTriangles` and speed up portal searches.

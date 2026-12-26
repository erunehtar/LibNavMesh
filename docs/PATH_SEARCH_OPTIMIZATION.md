# Path Search Optimization

Goals, how to measure, and what has been tried, including what was rejected, so the same idea is not retried blindly. The measurements themselves are in [BENCHMARKS.md](BENCHMARKS.md). Terms such as leaf, cell map, portal, entrance, edge and hub are defined in the [glossary](GLOSSARY.md).

## Goals and Constraints

- Minimize path-query latency; sub-100 ms for medium routes is the aspirational target. Speed is tuned after the world features are correct (see [WORLD_FEATURES.md](WORLD_FEATURES.md#order)).
- The raw search result may differ slightly from the optimal route, provided the smoothed route is not noticeably worse in travel time. Compare finished routes, not only raw search cost.
- Do as much work offline in the compiler as possible. Any change that substantially increases data size on disk or in memory needs a discussion before it is adopted.
- The search must not decode data into larger tables; see the [field budget](NAVMESH_COMPILER.md#field-budget).

## Measuring

Benchmarks run with the Lua 5.1 interpreter described in [NAVMESH_COMPILER.md](NAVMESH_COMPILER.md#testing-compiled-tiles). Desktop timings are not in-game timings, but the ratio is steady enough to compare changes: 1.85 to 1.89 for a warm synchronous query (see the [in-game reference](BENCHMARKS.md#in-game-reference-2026-12-18)).

Every change is measured on four axes, before and after (see [AGENTS.md](../AGENTS.md#performance-measurements)). `measure.lua` takes the first three for one map, and the size of its data:

```powershell
tools\lua51\bin\lua51.exe tools\benchmarks\measure.lua data\<product>\<version>\azeroth
```

- **Search speed**: synchronous query time on every benchmark route, as the median of 11 warm runs; the first query, which decodes and keeps the cluster blocks it touches, is not counted. Alternate the old and new versions over several rounds: run-to-run noise is a few percent.
- **Search memory**: the `collectgarbage("count")` difference over one query with the collector stopped, as the median of the same runs.
- **Initial footprint**: `collectgarbage("count")` after loading the library and every tile of the map, less the count before; in game, `GetAddOnMemoryUsage` before any search.
- **Disk**: the total size of `data/`, for example `(Get-ChildItem data -Recurse -File | Measure-Object Length -Sum).Sum / 1MB`; `measure.lua` also prints the size of the map it loads.

**One route.** `route.lua <map-data-dir> [originX originY goalX goalY] [--flat] [--obstacles <debug-dir>]` runs the library's search, reports the route's length, points, expansions and time, and checks it every quarter yard against the fine triangles, other than on its slides, independently of the search. `--flat` drops the cluster graphs and searches the whole portal graph, which gives the best portal route to compare with, slowly. `--obstacles` also looks each sample up in the bitmaps of a [compiler debug folder](NAVMESH_COMPILER.md#compiler-forms) and reports samples where the terrain is blocked; on a bridge or another floor above the terrain that is expected.

**Many routes.** The benchmark routes are too few to catch rare faults. `sweep.lua <map-data-dir> <map-id> [count] [seed] [radius] [maxFallHeight]` runs seeded random queries on one map (2,000 by default, each destination at most 600 yd away, with the default fall limit), counts each outcome and lists every route the search found but verification refused. It exits nonzero if any exist, so the target is 0 on every map. The search time it prints is summed over busy cores, so use `measure.lua` to compare speed.

**The same routes.** `compare_libraries.lua <library.lua> <map-data-dir> <none|sample> [originX originY goalX goalY]` checks that a change leaves routes unchanged. It prints every waypoint with 17 significant digits to stdout, and timing and memory to stderr. Run it on both versions of the library and compare the outputs:

```powershell
tools\lua51\bin\lua51.exe tools\benchmarks\compare_libraries.lua "C:\path\to\baseline.lua" data\<product>\<version>\azeroth none > before.txt
tools\lua51\bin\lua51.exe tools\benchmarks\compare_libraries.lua LibNavMesh.lua data\<product>\<version>\azeroth none > after.txt
Compare-Object (Get-Content before.txt) (Get-Content after.txt) -SyncWindow 0
```

`sample` instead of `none` samples Lua instructions per function; it slows the search and does not count time inside native calls.

**Where the work goes.** `profile.lua <map-data-dir> [originX originY goalX goalY]` runs each benchmark route once warm and breaks the query down by phase: endpoint location and floods, the cluster search, stored hop paths and the tests of their segments, hop portal searches, assembly, the two smoothing passes, pulling tight and verification. For each phase it counts Lua instructions, the part of them spent in segment tests, memory allocated with the collector stopped, calls and expansions, and it prints the route's size after each step. A phase is the outermost one running, so a segment test counts toward the phase that called it. Counts do not depend on the machine's load, so it needs no quiet machine, but it misses time inside native calls: confirm a gain with `measure.lua`.

**Route quality over many queries.** `quality.lua` runs the query sets in [tools/benchmarks/queries/](../tools/benchmarks/queries/) and compares two runs. The random sets (`2991`, `azeroth_random`, `kalimdor_random`, about 3,100 to 3,600 queries each) are short, about 265 yd on average, with endpoints anywhere: caves, bridges, water, ledges. The flight point sets (`azeroth_taxi`, `kalimdor_taxi`, about 1,450 each) join about 45 flight points per map, about 7 km on average; map 2991 has none. Each line of a set is `originX originY destinationX destinationY`.

```powershell
tools\lua51\bin\lua51.exe tools\benchmarks\quality.lua run LibNavMesh.lua data\<product>\<version>\azeroth 0 tools\benchmarks\queries\azeroth_random.txt after.txt
tools\lua51\bin\lua51.exe tools\benchmarks\quality.lua compare before.txt after.txt [worst]
```

- `run` writes one line per query, in query order: its travel time and every waypoint with its kind (ground, layer piece, change between them, slide mouth), or the failure. A change that keeps routes must leave the file byte-identical; compare with `fc.exe /b` or `cmp`.
- `compare` reports routes lost and gained, the spread and total of travel-time ratios, the queries that got slowest, and small kinks other than at slides: a left and a right turn of over 10° each among legs under 2 yd, one of them at least 25°.

**In game**, with debugging enabled locally:

```text
/libnavmesh benchmark <route|all> [flights <all|none|nodeID ...>] [faction <alliance|horde|all|none>]
```

It times 12 synchronous searches per route, one per frame, and prints per route the median, the slowest and the route found, or its failure, then the total time of the run. The [route IDs](#benchmark-routes) are fixed, and so are the speeds, 7 yd/s on the ground and 4.72 yd/s swimming, so a mount or buff changes nothing. The flight points and the faction apply to every route of the call; without them, routes only walk, but for routes 6 and 7, which always use transports. Those two keep their own faction, except with `faction all`, which allows both factions' transports on every route: no player can use them all, so it is only for measuring the most a query can cost. `/libnavmesh benchmark` lists the routes, and `/libnavmesh benchmark stop` cancels. Reload before each comparison so no warm caches carry over. The client stutters while it runs, since each search holds up its frame, and a long search can hit the script time limit.

Figures for stormwind-blackrock from the macro in [In-Game Reference](BENCHMARKS.md#in-game-reference-2026-12-18) are for a destination about 150 yd earlier, -7952.633, -1139.558, and do not compare with this command's.

`/libnavmesh path mode sync` makes a [debug path](PATH_SEARCH.md#debug-commands) report the time of one unsliced search; `async`, the default, spreads the search across frames. `/libnavmesh path dump [id]` prints the waypoints with full precision; enable `/chatlog` first to save them.

### Benchmark Routes

| ID | Name | Origin (worldX, worldY) | Destination (worldX, worldY) | Class | Notes |
| --- | --- | --- | --- | --- | --- |
| 1 | stormwind-blackrock | -9143.166, 376.158 | -7802.323, -1133.700 | medium | Stormwind front entrance (Elwynn Forest) to the ramp at the south entrance of Blackrock Mountain (Burning Steppes); tiles `adt_31_49` to `adt_34_46`. The default route of the tools. |
| 2 | stratholme-thandol | 3278.867, -3379.094 | -2238.133, -2454.267 | long | North of Eastern Plaguelands to Thandol Span (Wetlands); tiles `adt_38_25` to `adt_36_36`. |
| 3 | plaguelands-stranglethorn | 3278.867, -3379.094 | -14244.513, 325.602 | very long | North of Eastern Plaguelands to the south of Stranglethorn Vale, through Dun Algaz; tiles `adt_38_25` to `adt_31_58`. |
| 4 | goldshire-westfall | -9460, 60 | -10500, 1040 | medium | In game only. Walking is the fastest even with every flight point, so it shows what allowing flights costs. |
| 5 | no-route | -1753.603, 1370.604 | -7128.093, 608.659 | none | In game only. No route even with every flight point; with flights, it shows what ruling out every walk costs. |
| 6 | stormwind-diremaul | -8878.693, 667.679 | -4349.733, 1334.217 on Kalimdor | very long | In game only. Stormwind to Dire Maul (Feralas), between maps, always with the Alliance's transports. With every flight point it flies to Booty Bay, takes the boat to Ratchet and flies on. |
| 7 | undercity-gromgol | 1885.400, 236.227 | -12389.697, 153.305 | very long | In game only. Tirisfal Glades to Grom'gol, within one map, always with the Horde's transports: it takes the zeppelin. |

## Tried and Rejected

| Idea | Result |
| --- | --- |
| Weighted A\* over the leaves, heuristic × 1.2 to 5 | Up to four times faster, but still above 120,000 expansions, since it floods the dead end anyway |
| Weighted heuristic in the cluster search, × 1.1 to 1.5 | Total time barely moves until routes get noticeably longer, up to 6.4%, as the hops it picks cost more to refine |
| Reusing the endpoint floods for the first and last hops | Would save under 1% |
| Heights in the tiles | 63% of the former format; the search needs only each triangle's class |
| Measuring routes in parallel | Raised the medians by 4 to 12% |
| Dropping the second smoothing pass | 24 to 32% fewer instructions, but 97 random routes on Azeroth over 1% slower, the worst 60%: pulling tight cannot move a route to the other side of an obstacle |
| Running the second smoothing pass again after pulling tight | Never slower and up to 9% faster on 40 routes, but 28 to 39% more instructions |
| A second smoothing pass looking 8 waypoints ahead | Some routes up to 29% slower |
| Pulling tight coarse to fine: the first pass to 0.5 yd, later passes to 0.05 yd | 14 to 30% more instructions for pulling tight: later passes have more corners than the first, and each takes more steps to settle from 0.5 yd |
| A funnel without cutting loose corners first | Total time 0.03 to 0.06% more on every query set: once a run is tight around an obstacle, no line reaches past it to the faster side |
| A funnel without merging corners | Total time 0.02 to 0.03% less, but 20 to 27% more waypoints than moving corners by trial |
| Remembering 8 or 16 blocked places instead of 4 | No fewer instructions: the few more segments rejected cost as much to find |
| Remembering blocked places in cells with layer pieces too | Under 2% fewer instructions, and a few walkable segments rejected |
| Placing a pulled corner from where its trial line was blocked | No new place to try: the blocked point lies on the line just tested, so the line from the anchor through it is the same line |
| Moving each entrance crossing to the best point of its entrance (kept for later) | Fixes routes that pass a representative portal, such as one going 25 yd past its goal; total time 0.05% less, but 11 to 23 routes per random set over 1% slower, and the second smoothing pass is still needed |
| Landmark bounds from distances in yards instead of travel times | 1 to 15 points more of the expansions left, as water makes a yard take longer |
| Landmark bounds from one direction only, the times from each landmark | Half the data, but 9 to 16 points more of the expansions left |
| Landmarks spread evenly by travel time instead of chosen on training routes | Up to 19 points more of the expansions left; the same on 2991 |
| 16 landmarks instead of 8 | At most 2 points fewer of the expansions left, for twice the data |
| Reading 4 or 8 landmark bounds per entrance instead of 6 | 4 make plaguelands-stranglethorn's cluster search take a third more instructions; 8 save hardly any expansions and read more |
| Allocating less per query to cut garbage collection in game: packed leaves, reused heap arrays, fewer slide tables | Not built: with the collector stopped, stratholme-thandol takes as long in game (279 ms against 277 ms), so collection is not what makes queries slower there than on the desktop |
| Packing each cluster search parent with its cluster in one number, instead of a `parentCluster` table | Allocates 2 to 9% less per query, but takes no fewer instructions: packing and unpacking cost what the table write saves |
| Walking a run on the ground only from where an earlier walk was blocked, and adding up the costs | Loses 7 routes over the query sets: the shorter walk can pass where verification, which walks the whole run, is refused |

## Ideas

Ideas not yet tried are kept in the [backlog](BACKLOG.md), each with what to measure before starting.

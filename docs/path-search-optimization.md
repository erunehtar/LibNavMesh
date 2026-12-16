# Path Search Optimization Log

Running log of the path-search performance work: goals, how to measure, results, and what has been tried. Add a dated entry for every experiment, including rejected ones, so the same idea is not retried blindly. Terms such as leaf, cell map, portal, entrance, edge and hub are defined in the [glossary](glossary.md).

## Goals and Constraints

- Minimize path-query latency; sub-100 ms for medium routes is the aspirational target. Long routes, such as the length of the Eastern Kingdoms, are a later goal.
- The raw search result may differ slightly from the optimal route, provided the smoothed route is not noticeably worse in walking time. Compare final smoothed lengths, not only raw search cost.
- Do as much work offline in the compiler as possible. Any change that substantially increases data size on disk needs a discussion before it is adopted. Data-size reduction is a later task.
- Keep future features in mind: off-mesh links (flight paths, mage portals, hearthstone), liquid areas with roughly half movement speed, and placed-object collision from the compiler. Terrain-only optimization is paused while these are added; see [world-features.md](world-features.md).

## Measuring

Benchmarks run with the stock Lua 5.1.5 interpreter described in [navmesh-compiler.md](./navmesh-compiler.md#testing-compiled-tiles). Desktop timings are not in-game timings, but the ratio has been stable enough to compare changes.

```powershell
tools\lua51\bin\lua51.exe tools\benchmarks\route.lua data\wowf\1.60.1.71427\azeroth adaptive
```

The benchmark runs the production `FindPathCore` in sliced mode, reports the smoothed route length, point count, expansions and query time, and validates the route against the fine mesh.

Every change is measured on four axes, before and after (see [AGENTS.md](../AGENTS.md#performance-measurements)). `tools\benchmarks\measure.lua` takes the first three for one map, and the size of its data:

```powershell
tools\lua51\bin\lua51.exe tools\benchmarks\measure.lua data\wowf\1.60.1.71427\azeroth
```

- **Search speed**: synchronous query time on every benchmark route, as the median of several warm runs (11 by default; the first query, which decodes and keeps the cluster blocks it touches, is not counted). `route.lua` or `compare_libraries.lua` in sync mode give single-run times.
- **Search memory**: the `collectgarbage("count")` difference over one query with the collector stopped, as the median of the same runs.
- **Initial footprint**: `collectgarbage("count")` after loading the library and every tile of the map, less the count before; in game, `GetAddOnMemoryUsage` before any search.
- **Disk**: the total size of `data/`, for example `(Get-ChildItem data -Recurse -File | Measure-Object Length -Sum).Sum / 1MB`; `measure.lua` also prints the size of the map it loads.

The benchmark routes are too few to catch rare faults. `tools\benchmarks\sweep.lua` runs many seeded random synchronous queries on one map (2,000 by default, each origin uniform over the registered tiles and each destination at most 600 yd away), counts each outcome and lists every route the search found but assembly could not walk. It exits nonzero if any exist, so the target is 0 on every map. The queries are split among one process per logical processor and depend on the seed alone; the search time it prints is summed over busy cores, so use `measure.lua` to compare speed:

```powershell
tools\lua51\bin\lua51.exe tools\benchmarks\sweep.lua data\wowf\1.60.1.71427\azeroth 0 2000 11 600
```

In game, the reference measurement is this macro, with debugging enabled locally:

```text
/libnavmesh path new
/libnavmesh path mode sync
/libnavmesh path add 1429 33.4 52.0
/libnavmesh path add 1428 29.8 47.2
/libnavmesh path close
```

The path mode applies to the next routing: `async` (the default) spreads the search across frames, `sync` runs it unsliced in one frame, and `sliced` resumes the coroutine immediately after each yield without frame delays. `sync` and `sliced` report search-only elapsed time and the yield count, and can freeze the client or hit its script time limit. Reload before each comparison so no warm caches carry over. `/libnavmesh path dump [id]` prints the input waypoints and route points with full-precision world coordinates; enable `/chatlog` first to save them to the client's chat log. Compare dumped waypoints as well as timings, since equal route lengths do not prove equal routes.

### Differential Checks

`tools\benchmarks\compare_libraries.lua` checks that a change leaves routes unchanged. It loads the tiles, runs a library file's pathfinder without frame scheduling, prints timing and memory to stderr and every waypoint with 17 significant digits to stdout. Run it on the baseline and modified library with the same runtime, data and endpoints, then compare the outputs:

```powershell
tools\lua51\bin\lua51.exe tools\benchmarks\compare_libraries.lua "C:\path\to\baseline.lua" data\wowf\1.60.1.71427\azeroth planar sync none > before.txt
tools\lua51\bin\lua51.exe tools\benchmarks\compare_libraries.lua LibNavMesh.lua data\wowf\1.60.1.71427\azeroth planar sync none > after.txt
Compare-Object (Get-Content before.txt) (Get-Content after.txt) -SyncWindow 0
```

Optional `originX originY goalX goalY` arguments follow the profiling argument. `sliced` instead of `sync` resumes after each yield. `sample` instead of `none` samples Lua instructions per function; it adds overhead and does not count time inside native calls. For a stronger check, `trace <file>` records every heap removal with its node ID, full-precision score, heap size and a checksum of every live heap entry in heap order, so equal traces mean equal heap contents at every removal; it finds `PopFindPathHeap` by searching upvalues recursively from `FindPathCore`, and pushes are not hooked because the searches inline them. Compare the trace files' hashes as well as stdout, and ignore the timings of traced runs. Traces written before 2026-12-13 also listed each insertion and are not comparable with newer ones.

### Benchmark Routes

| Name | Origin (worldX, worldY) | Destination (worldX, worldY) | Class | Notes |
| --- | --- | --- | --- | --- |
| stormwind-blackrock | -9143.166, 376.158 | -7952.633, -1139.558 | medium | Stormwind front entrance (Elwynn Forest) to the south entrance of Blackrock Mountain (Burning Steppes); tiles `adt_31_49` to `adt_34_46`. The default benchmark route. The destination lies on a ramp that the obstacle rules `any` and `medial` wall off, so with obstacles the route is also measured to the ramp's foot, -7959.9, -1157.7. |
| plaguelands-stranglethorn | 3278.867, -3379.094 | -14244.513, 325.602 | unreachable | North of Eastern Plaguelands to the south of Stranglethorn Vale; tiles `adt_38_25` to `adt_31_58`. Unreachable on terrain alone and with obstacles carved: carving only removes terrain, so the Dun Algaz pass needs walkable surfaces (step 1 of [world-features.md](world-features.md#step-1-walkable-surfaces)). |
| stratholme-thandol | 3278.867, -3379.094 | -2238.133, -2454.267 | long | North of Eastern Plaguelands to Thandol Span (Wetlands); tiles `adt_38_25` to `adt_36_36`. A reachable long route. |

More routes (short, long, cross-tile, unreachable) will be added when needed.

## Baseline (2026-12-11, commit 01ac977b)

| Measure | stormwind-blackrock |
| --- | --- |
| In game, sync | 4,750 ms |
| Desktop Lua 5.1 | 3.03–3.09 s |
| Smoothed route | 5,429.963 yd, 23 points |
| Expanded leaves | 385,500 |
| Query memory | +81.6 MiB retained, +208 MiB sampled peak |

In-game CPU profile, with profiling overhead (self and inclusive ms; inclusive times overlap):

| Section | Self | Inclusive | Calls |
| --- | --- | --- | --- |
| search core | 357 | 6,022 | 1 |
| adaptive neighbors | 914 | 4,603 | 385,676 |
| neighbor visitor | 1,204 | 2,945 | 1,192,312 |
| gradient | 801 | 1,251 | 1,154,051 |
| triangle centroid | 467 | 655 | 632,109 |
| adaptive cell | 501 | 655 | 1,715,583 |
| heap pop | 473 | 473 | 428,717 |
| heap push | 147 | 178 | 429,886 |
| portal crossing | 67 | 97 | 126,906 |
| smoothing | 0 | 57 | 1 |
| straighten | 1 | 1 | 1 |

### Initial Observations

- Smoothing and straightening are negligible; nearly all time is the A\* search.
- Cost is dominated by the number of expansions (385,500 leaves for a 5,430 yd route, about three neighbors each), so reducing expansions likely matters more than per-node micro-optimization.
- Per-node work repeatedly decodes triangle IDs, looks up adaptive cells, and reads gradients and centroids through per-tile caches of two-element tables. Those values could be precomputed offline or stored in flat arrays.
- The adaptive search uses only straight-line distance as its heuristic.

### Expansion Analysis (2026-12-11)

Instrumenting the neighbor visitor on the baseline route showed where the expansions go:

- The search touched 58 tiles; expanded leaves span about 3,400 by 5,100 yd, reaching south into Duskwood even though the destination is northeast of the origin.
- The straight-line distance is about 1,930 yd, but the route is 5,430 yd (2.8 times longer) because mountains force a detour through Redridge. A\* with a straight-line heuristic must expand every leaf whose straight-line estimate is below the true cost, which floods most of the region. This is the dominant cost, not per-node overhead.
- Of 385,676 expanded leaves, 317,335 are fine (level 0) and 137,281 are steep. Across the whole map, 3,511,364 of 3,821,941 leaves are fine; merged leaves cover most of the area, but fine leaves dominate the node count because steep and borderline terrain, and the cells around it, never merge.
- Each expansion costs about 7.7 µs on the desktop with about three neighbor callbacks.

Conclusion: per-node tuning can give perhaps two to three times, but reaching the target requires guiding the search away from dead ends, most likely with a precomputed hierarchy.

## Experiments

Each entry records the idea, the change, the measurements against the previous best, and whether it was kept.

| Date | Experiment | Desktop time | Expansions | Route | Result |
| --- | --- | --- | --- | --- | --- |
| 2026-12-11 | Baseline | 3.03–3.09 s | 385,500 | 5,429.963 yd | Reference |
| 2026-12-11 | Weighted A\*, heuristic × 1.2 | 1.99 s | 314,696 | 5,453.9 yd | Not adopted yet; see below |
| 2026-12-11 | Weighted A\*, heuristic × 1.5 | 1.64 s | 261,542 | 5,436.2 yd | Not adopted yet |
| 2026-12-11 | Weighted A\*, heuristic × 2 | 1.17 s | 193,597 | 5,431.1 yd | Not adopted yet |
| 2026-12-11 | Weighted A\*, heuristic × 3 | 0.86 s | 142,987 | 5,469.6 yd | Not adopted yet |
| 2026-12-11 | Weighted A\*, heuristic × 5 | 0.78 s | 122,585 | 5,492.3 yd | Not adopted yet |
| 2026-12-11 | Hierarchy prototype, centroid costs | — | — | 7,014.4 yd | Rejected: wrong corridor |
| 2026-12-11 | Hierarchy prototype, portal graph, 32-cell clusters | 0.088 s | 13,036 | 5,408.720 yd | Promising; see below |
| 2026-12-11 | Hierarchical search in the library, full Azeroth data | 0.144–0.175 s (313 ms in game) | 16,800 | 5,410.462 yd | Adopted; see below |
| 2026-12-11 | Reachability hubs, unreachable plaguelands-stranglethorn | 226 s → 38 ms | 4.97 M → 5,785 | `NO_PATH` | Adopted; see below |
| 2026-12-12 | Cheaper cluster search expansions | abstract 98–101 → 71–72 ms (243 ms in game) | 7,866 entrances, unchanged | 5,414.801 yd, unchanged | Adopted; see below |
| 2026-12-12 | Fewer C calls and decodes on the hot path | 140–154 → 125–135 ms (203 ms in game); long route 274–278 → 227–230 ms | unchanged | unchanged | Adopted; see below |

Weighted A\* (multiplying the heuristic in the heap score; scratch copy, not committed) gives up to about four times fewer seconds with smoothed routes within about 1% of the optimum, but expansions plateau above 120,000 because the search still floods the dead end before turning. It remains a cheap fallback and may combine with a hierarchy; it is not adopted on its own yet.

### Hierarchical Search Prototype (2026-12-11)

A desktop-only prototype (not in the library) tested an HPA*-style hierarchy built from the existing tile data, over the 130 tiles from tileY 26–38 and tileX 45–54:

1. **Portal graph.** Graph nodes are portals, the shared edges between adjacent leaves, located at their midpoints. Moving through a leaf from one of its portals to another costs the straight-line distance and is checked against the steep-uphill rule on that leaf. Every segment of a raw route therefore lies inside one leaf and obeys the movement rules, without centroids.
2. **Clusters.** Leaves are grouped by the square block of fine cells containing their origin cell, 32 by 32 cells (about 133 yd).
3. **Entrances.** Border portals between two clusters are grouped into contiguous runs on the same border line, and each run keeps its middle portal, split into runs of at most 60 yd. Portals touching a steep leaf are not grouped, because neighboring portals along a border are not necessarily mutually reachable; each becomes its own entrance.
4. **Offline intra-cluster costs.** Dijkstra from every entrance inside its cluster gives directed costs to the other entrances of that cluster.
5. **Query.** A forward search inside the origin's cluster connects the origin to its entrances, and a reverse search inside the destination's cluster connects entrances to the destination. A\* over the abstract graph with a straight-line heuristic follows, then each abstract hop is refined by A\* inside its cluster, and the library's `SmoothPath` runs on the result.

A first version priced steps through triangle centroids, as the fine search does for steep leaves. Centroids of large merged leaves distorted costs so much that it chose a different corridor (7,014 yd smoothed). A version that picked one representative per run even next to steep leaves lost connectivity and found no route.

Results on stormwind-blackrock:

| Measure | Baseline | Prototype |
| --- | --- | --- |
| Desktop query | 3,030 ms | 88 ms (endpoints 4, abstract 52, refinement 15, smoothing 17) |
| Smoothed route | 5,429.963 yd, 23 points | 5,408.720 yd, 16 points |
| Raw route cost | — | 5,949.1 yd; the portal-graph optimum from a flat Dijkstra is 5,834.2 yd (+2%) |
| Expansions | 385,500 leaves | 6,106 abstract nodes plus 6,930 portals in refinement |
| Fine-mesh validation | pass | pass (21,642 samples, no violations) |

Cluster size comparison on the same 130 tiles and route (60 yd maximum entrance run):

| Cluster | Clusters | Entrances | Intra edges | Query (endpoints / abstract / refine / smooth) | Smoothed route |
| --- | --- | --- | --- | --- | --- |
| 16 cells (~67 yd) | 6,910 | 94,789 | 1,719,424 | 112 ms (2 / 78 / 8 / 24) | 5,426.1 yd |
| 32 cells (~133 yd) | 1,897 | 46,392 | 1,278,636 | 88 ms (4 / 52 / 15 / 17) | 5,408.7 yd |
| 64 cells (~267 yd) | 499 | 22,620 | 969,301 | 135 ms (28 / 42 / 44 / 21) | 5,418.7 yd |

Smaller clusters make the abstract search larger; larger clusters make the endpoint and refinement searches larger. 32 cells is the best balance on this route and has the best smoothed length.

Prototype graph statistics for the 130 tiles: 3,393,604 leaves, 5,168,784 portals, 1,897 clusters, 46,392 entrances, and 1,278,636 intra-cluster edges, computed in about 2.5 minutes of desktop Lua. Extrapolated to all 736 Azeroth tiles, that is roughly 260,000 entrances and 7 million intra-cluster edges. A compact encoding (one-byte target index within the cluster and a two-byte cost) would be on the order of 20–25 MB on disk, about 4–5% of the current data; the steep-entrance rule causes most of the edge count and is the first thing to reduce.

The flat Dijkstra over the static portal graph processed about 3.6 million portals in 7.5 s, about 2 µs per node versus about 7.7 µs per leaf in the production search, which shows the gain from precomputed static costs alone.

### Hierarchical Search in the Library (2026-12-11)

The prototype was moved into the compiler and the library, replacing the leaf A\* entirely; the design is documented in [path-search.md](./path-search.md). Decisions made along the way:

- **Least-ascent cost removed.** The library has not shipped, so the feature was dropped rather than carried into the new search; it can return later if there is demand. Only planar distance is supported.
- **Heights remain for debugging only.** No ground-height API is planned, so heights can later be replaced by per-leaf steepness data (see the backlog).
- **Walkability is verified, not assumed.** After smoothing, every segment of the returned route is checked again against presence and the steep-uphill rule, with segments on a cell line also checked 0.002 yd to each side. A route that fails is reported as `NO_PATH`. The benchmark's independent fine-mesh sampling has found no violations in any run.
- **Map compilation.** The compiler compiles a whole map in one run (`--map-input`/`--map-output`) so the cluster graph crosses tile seams; `tools/compiler/compile_all_tiles.ps1` calls it once per map. A full regeneration of all maps takes about 29 minutes with 24 threads and peaks at 5 GB. The first version gave each cost worker arrays sized to every portal of the map and peaked at 10 GB; an out-of-memory exception in a worker thread then ended the Kalimdor compile without a message. Each cluster is now searched on a local copy of its portal graph (byte-identical output), and worker errors are reported.

**Entrance grouping.** Grouping steep-adjacent portals into singletons, as in the prototype, made entrances and edges explode across the map. Instead, a border portal joins its run's representative only when bounded searches show that both reach each other within 1.5 × their gap + 4 yd, in both directions and on both sides of the border. This keeps every grouped portal mutually reachable, so no connectivity is lost, at the cost of more entrances than the prototype (105,184 versus 46,392 on the 130-tile region).

**Edge pruning.** An intra-cluster edge i→k is dropped when another entrance j gives D(i,j) + D(j,k) ≤ D(i,k) + abs + rel × D(i,k), with both parts strictly shorter than the edge so replacements cannot form a cycle. Region sweeps on stormwind-blackrock:

| Grouping | Prune abs / rel | Edges | Region data | Query | Smoothed route |
| --- | --- | --- | --- | --- | --- |
| Prototype runs | 0 / 0 | 1.28 M | 62 MB | ~132 ms | — |
| Prototype runs | 2 yd / 3% | 542 k | 51 MB | 121 ms | 5,420.1 yd |
| Mutual reachability | 0 / 0 | 1.9 M | 72 MB | 186 ms | 5,406.0 yd |
| Mutual reachability | 2 yd / 3% | 777 k | 55 MB | 161 ms | 5,410.5 yd |

Mutual reachability with 2 yd / 3% pruning was adopted: it is correct by construction, and pruning removes about 60% of edges for a 0.1% longer route.

**Weighted abstract heuristic.** Multiplying the abstract search's heuristic cut its time from 72 ms (w = 1) to 42 ms (1.5), 34 ms (2) and 26 ms (3) on the region data. Route quality was not measured yet, so it is not adopted.

**Results** on the regenerated data (all 736 Azeroth tiles):

| Measure | Baseline | Hierarchical search |
| --- | --- | --- |
| Desktop query | 3,030 ms | 144–175 ms (abstract 60–71, refinement 56–70 over 60 cluster searches, smoothing 27) |
| In-game query (sync macro) | 4,750 ms | 313 ms |
| Smoothed route | 5,429.963 yd, 23 points | 5,410.462 yd, 28 points |
| Expansions | 385,500 leaves | 16,800 |
| Query memory retained | — | +4.5 MiB (sampled peak +20.2 MiB) |
| Fine-mesh validation | pass | pass (21,657 samples, no violations) |

The flat portal search, used when a map lacks cluster graphs or the hierarchy finds no route, takes 6.96 s for the same route (608,700 expansions, 5,405.7 yd), more than twice the old leaf search. Unreachable destinations paid for both searches; see [Reachability Hubs](#reachability-hubs-2026-12-11).

**Data size.** Graph totals: Azeroth 494,472 entrances and 4.0 M edges (18.1 MB binary), Kalimdor 691,838 and 5.2 M (23.9 MB), map 2991 25,948 and 153 k (0.7 MB). Because every byte is written as a `\ddd` escape, the tile files grow much more than the binary size:

| Map | Before | After |
| --- | --- | --- |
| Azeroth | 219.6 MB | 293.9 MB |
| Kalimdor | 292.0 MB | 389.9 MB |
| 2991 | 9.5 MB | 12.5 MB |
| Total | 521.1 MB | 696.3 MB (+34%) |

### Reachability Hubs (2026-12-11)

A long route from the north of Eastern Plaguelands (3278.867, -3379.094) to the south of Stranglethorn Vale (-14244.513, 325.602) hit the script time limit in game. On the desktop the abstract search exhausted 62,000 entrances in about 1 s and found no route, then the flat fallback searched 4.9 million portals for 225 s before also returning `NO_PATH`. The route is genuinely unreachable with terrain alone: from the same origin, Arathi Highlands and the Wetlands route, but Dun Morogh does not. The most likely cause is the pass at Dun Algaz between the Wetlands and Loch Modan, which runs through placed objects that the compiler does not include yet; this cuts the northern Eastern Kingdoms off from the south.

Unreachable queries needed a fast answer. Measurements over the abstract graphs (entrances as nodes, intra-cluster edges):

| Map | Entrances | Strongly connected groups | Single-entrance groups | Largest groups |
| --- | --- | --- | --- | --- |
| Azeroth | 247,236 | 117,673 | 112,178 | 34,697; 32,048; 13,366; 7,634 |
| Kalimdor | 345,919 | 175,781 | 168,078 | 87,890; 18,521; 5,649 |

Most groups are single entrances on steep slopes, which can be walked down but not up. No group dominates, so a "main component" scheme does not work: with only the largest group as reference, proving `NO_PATH` could still require searching up to 170,000 entrances. Using the K largest groups as hubs (random entrance pairs, desktop analysis):

| Map | Hubs | Pairs proven connected by a hub | Pairs connected without any hub | Search to prove `NO_PATH`: p99 / max |
| --- | --- | --- | --- | --- |
| Azeroth | 1 | 700 of 4,000 | 351 | 162,882 / 164,150 |
| Azeroth | 4 | 1,002 | 9 | 3,978 / 9,700 |
| Azeroth | 16 | 1,063 | 1 | 680 / 3,300 |
| Azeroth | 32 | 1,020 | 0 | 398 / 1,392 |
| Kalimdor | 16 | 1,160 | 0 | 766 / 3,486 |

Sixteen hubs were adopted: two 16-bit masks per entrance, 18.9 MB more on disk in total (+2.7%). A query first combines the masks of the entrances reached by the endpoint floods. If no hub links them, any route must avoid every hub, so the search skips hub entrances and stays small. The flat fallback no longer runs after the hierarchy fails.

Results on the regenerated data:

| Query | Before | After |
| --- | --- | --- |
| Eastern Plaguelands to Stranglethorn Vale (unreachable), desktop | 226 s | 38 ms |
| Same, in game (async) | over 220 s, stopped | 116 ms |
| Eastern Plaguelands to Arathi Highlands, desktop | 0.85 s | 0.35 s |
| Eastern Plaguelands to the Wetlands, desktop | 1.0 s | 0.44 s |
| stormwind-blackrock, desktop | 0.17 s | 0.19 s, same route |

The earlier northern-route timings were taken while a compile was running, so part of that difference is load. A new compiler test checks that the hub masks are consistent along every edge; it caught a dangling-reference bug in the first version that silently dropped edges from the reachability pass.

### Single Exhaustive Smoothing Pass (2026-12-11)

On the reachable long route `stratholme-thandol`, the desktop query took about 325 ms: abstract search 72 ms, 86 refinement searches 117 ms, smoothing 131 ms. Smoothing ran a greedy pass (2,229 to 81 points, 18 ms), then repeated exhaustive passes until the route stopped shrinking (81 to 68 points, 66 ms; then 68 to 68, 50 ms). A second exhaustive pass can never shrink the route: from each kept waypoint, the farthest walkable later waypoint found by the first exhaustive pass is still a candidate, and every candidate beyond it was already tested and blocked. Smoothing now runs one greedy and one exhaustive pass, with identical output.

| Query | Before | After |
| --- | --- | --- |
| stratholme-thandol, desktop (benchmark, sliced) | 0.395 s | 0.338 s, same route (7,400.508 yd, 68 points) |
| Same, in game (sync) | 690 ms | 598 ms |
| stormwind-blackrock, desktop | 0.190 s | 0.187 s, same route |

Both routes pass the fine-mesh validation with no violations. The long route now spends about 120 ms in refinement, 87 ms in smoothing (mostly the exhaustive pass: 2,763 segment tests over 81 points) and 75 ms in the abstract search.

### Straight-Line Hops (2026-12-11)

Before refining an abstract hop with a portal search, the query tests the straight segment between the hop's two points with the same exact walkability test as smoothing and verification; when it passes, the hop needs no search. Most hops cross open ground, but the remaining ones are on steep or broken terrain and cost the most.

| Query | Before | After |
| --- | --- | --- |
| stratholme-thandol, refinement searches | 86 | 31 (29 hops, 2 endpoint floods) |
| stratholme-thandol, desktop (benchmark, sliced) | 0.338 s, 7,400.508 yd, 68 points | 0.301 s, 7,408.561 yd (+0.11%), 66 points |
| Same, in game (sync) | 598 ms | 559 ms |
| stormwind-blackrock, refinement searches | 60 | 20 |
| stormwind-blackrock, desktop | 0.187 s, 5,410.462 yd, 28 points | 0.163–0.176 s, 5,414.746 yd (+0.08%), 27 points |
| Same, in game (sync) | 313 ms | 291 ms |

Routes are slightly longer because a straight hop pins the route to both entrance points, which gives smoothing different input. On the long route the remaining searches take 95 ms: the 29 blocked hops 70 ms (about 390 expansions each), the origin flood 15 ms and the destination flood 10 ms. Storing intra-cluster routes offline would remove the 70 ms at a disk cost; the first and last hops could also reuse the endpoint floods' parents instead of searching again.

The benchmark's fine-mesh validation reported one uncovered sample on stormwind-blackrock. Compiled tile origins are up to 0.00065 yd off the 533⅓ yd grid, so a sample 0.0003 yd from a tile seam fell outside the tile the validator computed; points 0.001 yd away were present and allowed on both tiles. The validator now accepts a sample it cannot locate only when all four diagonal points 0.001 yd away are present and allowed.

### Weighted Abstract Heuristic and Segment Check Fixes (2026-12-11)

Multiplying the cluster search's straight-line heuristic by a weight was measured on 100 random routes per continent (at least 1,500 yd apart) plus both Azeroth benchmark routes, comparing smoothed lengths with the unweighted search:

| Weight | Azeroth total time | Mean / worst length change | Kalimdor total time | Mean / worst length change |
| --- | --- | --- | --- | --- |
| 1.0 | 18.7 s | 0 / 0 | 51.0 s | 0 / 0 |
| 1.1 | 17.5 s | -0.07% / +0.49% | 48.1 s | -0.01% / +0.66% |
| 1.2 | 19.6 s | +0.02% / +2.6% | 65.1 s | +0.12% / +1.5% |
| 1.3 | 18.7 s | +0.21% / +3.4% | 44.1 s | +0.39% / +4.0% |
| 1.5 | 20.4 s | +0.78% / +6.4% | 36.7 s | +1.09% / +5.4% |

The abstract search is only part of a query: higher weights pick hops that cost more to refine and smooth, and the total time barely moves until routes become noticeably longer. The weight was not adopted.

The sweep found reachable routes reported as `NO_PATH` because the final verification rejected them. The search allowed every step, but the segment test that smoothing and verification share rejected some of them:

- **A step ending on a diagonal or leaf boundary.** Rounding left a vanishing piece past the end, which was checked against the triangle beyond the portal; that triangle may be steep or missing. Crossings within 0.000001 yd of either end of a piece, and a final remainder of that length, are now ignored.
- **A step starting or ending at a tile seam.** Tile origins are up to 0.0013 yd off the 533⅓ yd grid, leaving a gap of up to 0.0026 yd between neighboring grids. A probe in the gap was clamped into the tile behind the step, or onto the far grid edge, shifting the geometry. The walk now moves to the tile the step is heading into and resumes where the step enters its grid; a step that ends in the gap only touches the seam.

The independent fine-mesh validation of 60 random routes then found one real safety gap, present before these changes: a 20.8 yd step running along a Kalimdor seam inside the gap, with a steep triangle on the far side that forbids its heading. Segments on a cell line are also checked to each side, but only when they lie within 0.0001 yd of a line of the starting tile's grid, so a seam line of the neighboring tile was missed. The tolerance is now 0.003 yd and the side offset 0.005 yd, both wider than the largest seam gap; this only makes the test stricter. The validator's seam nudges grew from 0.001 to 0.005 yd for the same reason.

After the fixes, 300 random routes (150 per continent, at least 1,000 yd apart) had no raw step rejected by the segment test and no verification failure, and all 60 validated routes passed the fine-mesh check with no violations. New tests cover steps that start or end on a diagonal next to a missing triangle, steps that start or end at a seam with a gap, and steps along a seam with a steep triangle on either side; the old library fails three of them, including the unsafe seam case.

| Query | Before | After |
| --- | --- | --- |
| stormwind-blackrock, desktop | 5,414.746 yd, 27 points | 5,414.801 yd, 27 points, 0.16–0.17 s |
| stratholme-thandol, desktop | 7,408.561 yd, 66 points | 7,408.503 yd, 67 points, 0.29 s |

### Cheaper Cluster Search Expansions (2026-12-12)

An in-game phase profile of stormwind-blackrock (with `scriptProfile` enabled, so about 2.2 times the desktop times in every phase) put 182.6 of 339.1 ms in the abstract search: 36 ms in `SearchClusterGraph` itself, 47 ms in 15,733 `GetClusterBlock` calls (about two per expanded entrance), 30 ms in 27,354 `GetEntranceInfo` calls, and most of the rest in the `Relax` closure and heap. The profiler is kept out of the library for now.

Changes, all with byte-identical routes:

- The intra-cluster edge loop relaxes its targets inline instead of calling the `Relax` closure, which remains for the origin and destination.
- Each query caches cluster blocks by global cluster index, so an expansion no longer repeats the tile and per-tile cache lookups.
- Entrance positions and clusters are cached in flat per-query arrays instead of one table per entrance.
- Blocks decode with inline `byte` reads, and hub masks are read only when needed: the endpoint hub check reads them for the endpoint clusters, and hub membership is decoded per block only when the search avoids hubs.

Desktop times of the abstract search, measured by wrapping `SearchClusterGraph`; the first query after loading also decodes the blocks it touches (636 on stormwind-blackrock), which stay cached:

| Query | Before | After |
| --- | --- | --- |
| stormwind-blackrock, first query | 98–101 ms | 71–72 ms |
| stormwind-blackrock, warm | 67–85 ms | 59–63 ms |
| stratholme-thandol, first query | 99–102 ms | 79–85 ms |
| stratholme-thandol, warm | 74–91 ms | 69–70 ms |
| stormwind-blackrock, in game (sync) | 291 ms | 243 ms first query, about 229 ms after |
| plaguelands-stranglethorn (unreachable), desktop | 63 ms | 62 ms |

The in-game reference of 291 ms predates commit f3e7ce43, so part of the in-game difference may come from that commit. The search still reads 166,572 edges to expand 7,866 entrances (about 21 each, at about 0.35 µs per edge) and pops about 10,000 stale heap entries, so further per-node work has little left to gain; the remaining levers are fewer expansions (a landmark heuristic) or fewer edges per entrance.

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

### Fewer C Calls and Decodes on the Hot Path (2026-12-12)

Runtime-only changes, with byte-identical routes on both benchmark routes and 61 more random Azeroth queries (28 routes and 33 `NO_PATH`):

- Integer division and floors on the hot path use `%` arithmetic instead of `floor`, and `min`/`max`/`abs` in the segment walk became comparisons. Presence bits are tested with `%` against two small tables instead of `floor` and `2 ^ n`.
- The segment walk looks tiles up by integer index instead of building `"tileY_tileX"` strings, decodes each leaf's level once per leaf step instead of up to three times per triangle, reads the presence bit and the query's leaf cache inline, and no longer allocates a table per leaf step.
- A merged leaf skips its height reads: the compiler merges only complete cells below the steep limit, so its gradient is never read. A scan of every merged triangle on all three maps (2,949,252) found none missing heights or steep at runtime.
- Gradients decode their three heights inline, and the portal search relaxes neighbors inline instead of through a closure call.

| Query (desktop) | Before | After |
| --- | --- | --- |
| stormwind-blackrock | 140–154 ms | 125–135 ms |
| stratholme-thandol | 274–278 ms | 227–230 ms |
| stormwind-blackrock, in game (sync), first query | 243 ms | 203 ms |
| Same, in game, second query | about 229 ms | 190 ms |

Fine-mesh validation still passes with no violations. In game, both the first and a repeated query are about 17% faster.

### Compact Tile Format (2026-12-12)

The tile format was reworked so that the runtime reads what the search needs instead of deriving it from heights; see [Current Tile Schema](navmesh-compiler.md#current-tile-schema) and [Field Budget](navmesh-compiler.md#field-budget):

- Heights, the presence mask and the level map were replaced by a cell map of 2-byte entries per 2-by-2 cell group and 32-byte records of 2-byte triangle codes for fine groups only. A code marks a triangle absent, walkable or steep, and a steep code stores its uphill direction to within 0.004 degrees. The compiler classifies slopes with the runtime's former formula on the same quantized heights.
- Cluster graph edges shrank from 4 to 3 bytes (9-bit target, 15-bit cost); the compiler stops with an error naming the tile and cluster if a cluster exceeds 512 entrances or an edge 4,095.875 yd.
- Packed strings use short decimal escapes, so the files are plain ASCII. Every tile still names its schema version, product and build; a first version moved them into one `source.lua` per data version, but nothing then tied a tile to that registration, so tiles from two embedded data versions could mix.

Every one of the 48.2 million Azeroth triangle slots decodes to the same class and direction code as the old data read by the old runtime. Of 63 Azeroth queries (the benchmark routes and 60 random ones), 51 return identical routes and every query keeps its result; the other 12 differ by at most 10.9 yd (0.2%). They come from the grid step alone: the old tiles stored 2.083333333333333 and the runtime now uses the exact constant, one ulp away, and the old runtime given that constant returns the new routes byte for byte.

| Measure (desktop) | Before | After |
| --- | --- | --- |
| stormwind-blackrock | 125–135 ms | 113–116 ms |
| stratholme-thandol | 227–230 ms | 192–202 ms |
| stormwind-blackrock, in game (sync), first query | 203 ms | 194 ms |
| Same, in game, repeated queries | about 190 ms | 178–202 ms |
| stratholme-thandol, in game (sync) | not measured | 316–357 ms |
| Azeroth memory | 73 MiB | 48.2 MiB |
| Disk, all three maps | 715 MiB | 297 MiB |

Fine-mesh validation passes with no violations or uncovered samples. In game the gain is smaller than on the desktop, about 4% on the first query; repeated queries ranged from 178 to 202 ms, as frame work and garbage collection steps vary between runs.

### Fewer Per-Query Allocations (2026-12-13)

Measuring allocation per phase with the collector stopped showed that per-leaf and per-portal records, not search scratch tables, made up about three quarters of a query's allocation. On stormwind-blackrock (warm block cache, 14.6 MiB): `AddSearchPortal` 4.4 MiB (six hash entries per portal), `GetEntranceInfo` 2.5 MiB (four per entrance), new leaf records 2.5 MiB, and per-leaf portal lists 1.4 MiB; each search's `distance`, `parent`, `closed` and heap tables made up most of the rest. A hash entry costs about 40 bytes, and doubling growth discards about as much again.

Runtime-only changes:

- A search leaf is a six-slot array instead of a table with named fields, and its portals sit in one shared list per query, addressed by the leaf's first index and count.
- The portal owner and side are decoded from the portal key instead of stored; the other leaf and its side are packed into one number. Entrances share the portal midpoint tables, which use the same expression.
- The portal and cluster searches mark an expanded node by negating its cost in `distance` instead of in a `closed` table; the endpoint floods return negated costs, which the cluster search negates back. A zero cost closes to -0, which the pop tells apart with `1 / cost`.

Routes and full heap traces are byte-identical on both benchmark routes, and 120 random Azeroth queries (62 routes, 58 failures) give identical output.

| Measure (desktop, warm median) | Before | After |
| --- | --- | --- |
| stormwind-blackrock | 110 ms, 14.6 MiB allocated | 101 ms, 10.0 MiB |
| stratholme-thandol | 197 ms, 25.8 MiB | 175 ms, 15.8 MiB |
| plaguelands-stranglethorn (unreachable) | 30 ms, 5.3 MiB | 24 ms, 2.8 MiB |
| 120 random Azeroth queries, total | 3,164 ms | 2,748 ms |
| stormwind-blackrock, in game (sync) | 194 ms first query, 178–202 ms repeated | 150–175 ms, first and repeated queries alike |
| stratholme-thandol, in game (sync) | 316–357 ms | 280–290 ms |

In game, addon memory rose from 118 to 137 MB over the first query, which also decodes and keeps the cluster blocks it touches, and peaked at 164 MB over more than ten queries. The peak is set by when the collector runs, not by the allocation per query, so it stays near the earlier 160 MB; fewer allocations mean more queries between collections. In-game times vary between runs by as much as the gain, likely from incremental garbage collection steps and frame work, so compare ranges over several runs rather than single queries.

### Micro-Optimizations (2026-12-13)

Runtime-only changes:

- The searches keep the heap size in a local and pass it, with the scores array, to `PushFindPathHeap` and `PopFindPathHeap` instead of reading `#heap` and `heap.scores`; a pop no longer clears the vacated slot, since entries past the size are never read.
- The heap push is inlined in the cluster search's intra-cluster edge loop and in the portal search's portal loop; the `Relax` closures still call the function.
- `CollectSearchPortals` reads the cell map inline instead of calling `GetAdaptiveCell`, checks the query's leaf cache before calling `GetSearchLeaf`, and registers portals inline; `AddSearchPortal` is gone.

Routes and heap traces are byte-identical on both benchmark routes, sliced stormwind-blackrock gives identical output, and 120 seeded random Azeroth queries (70 routes, 50 `NO_PATH`) give identical output. The trace check was confirmed to catch a deliberately broken push that left routes unchanged.

Desktop medians of 11 queries per route, with baseline and new run alternately three times on an otherwise idle machine. Each cell gives the median of the three rounds, with their range in parentheses:

| Measure (desktop) | Before | After |
| --- | --- | --- |
| stormwind-blackrock | 93 ms (92–96) | 91 ms (88–91) |
| stratholme-thandol | 161 ms (160–162) | 153 ms (152–163) |
| plaguelands-stranglethorn (unreachable) | 22 ms (22–22) | 21 ms (21–22) |
| 120 random Azeroth queries, total | 1,573 ms (1,572–1,581) | 1,523 ms (1,495–1,587) |
| stormwind-blackrock, in game (sync) | 150–175 ms | about 152 ms on average |
| stratholme-thandol, in game (sync) | 280–290 ms | about 270 ms on average |

The medians are 2–5% lower. In one of the three rounds, stratholme-thandol and the random total came out 1% slower than the baseline, which is within run-to-run noise. A set measured earlier while another game was running put the new code 4–6% ahead in all three rounds on every route. The baseline is faster than in the previous entry (93 against 101 ms) only because the machine was quieter. In game, stormwind-blackrock averages about 152 ms, at the low end of the previous entry's 150–175 ms range, and stratholme-thandol about 270 ms, against 280–290 ms; both are consistent with the desktop gain, though the earlier in-game figures are ranges rather than averages.

### Phase Breakdown (2026-12-13)

A throwaway harness loaded the library and Azeroth tiles through `tests/support.lua` and wrapped the phase functions with `debug.setupvalue`, found by searching upvalues recursively from `FindPathCore`: the two endpoint floods, `SearchClusterGraph`, the per-hop `IsSegmentWalkable` checks and `SearchPortalGraph` calls, both `SmoothPass` calls and the final verification. Each route ran once to warm the cluster block cache, then 11 times in sync mode. `os.clock` ticks in whole milliseconds on Windows, so a median of a sub-millisecond phase rounds to zero; the table gives query medians and per-phase means, which the rounding does not bias. Instrumented and plain query times agreed within 1 ms, and the phases plus the remainder add up to the query time.

| Phase (desktop) | stormwind-blackrock | stratholme-thandol | plaguelands-stranglethorn (unreachable) |
| --- | --- | --- | --- |
| Query, median | 87 ms | 152 ms | 20 ms |
| Origin flood | 2.9 ms (3%), 868 expansions | 10.0 ms (7%), 2,761 | 9.7 ms (48%), 2,761 |
| Destination flood | 4.9 ms (6%), 1,354 | 6.2 ms (4%), 1,705 | 10.4 ms (51%), 3,013 |
| Cluster search | 48.6 ms (56%), 7,866 | 56.0 ms (37%), 8,217 | 0.1 ms, 11 |
| Hop straight-line checks | 0.6 ms (1%), 56 checks | 1.9 ms (1%), 82 | – |
| Hop portal searches, middle hops | 21.5 ms (25%), 18 searches, 4,980 expansions | 45.9 ms (30%), 27 searches, 10,874 | – |
| Hop portal searches, first and last hops | none; both straight lines walkable | 0.9 ms (1%), 2 searches, 328 expansions | – |
| Fast smoothing pass | 2.9 ms (3%), 248 segment checks | 5.9 ms (4%), 573 | – |
| Exhaustive smoothing pass | 4.9 ms (6%), 396 segment checks | 24.9 ms (16%), 2,481 | – |
| Final verification | 0.2 ms | 1.0 ms (1%) | – |
| Remainder (setup, hub linking, path build) | 0.5 ms | 0.8 ms | 0.2 ms |

stormwind-blackrock has 58 hops, of which 38 pass the straight-line check and 18 need a portal search; stratholme-thandol has 84 hops and 29 searches. No hop search other than the first and last runs inside the origin or destination cluster, so reusing the endpoint floods would save at most 0.9 ms (0.6%) on the long route and nothing on the medium one. The cluster search is the largest phase on reachable routes, at about 6 µs per expansion, followed by the middle-hop portal searches; the exhaustive smoothing pass matters only on long routes. An unreachable query is almost entirely the two endpoint floods.

### Obstacles Carved into the Terrain (2026-12-13)

Step 1 of [world-features.md](world-features.md#carving-current-data) carves placed-object collision out of the terrain and snaps endpoints that land off it. The four axes, measured on Azeroth with `tools/benchmarks/measure.lua` (median of 11 warm sync runs), before (obstacles off) and after with the default `medial` rule and the measured 1.15 yd step height:

| Axis | Before | After (`medial`) |
| --- | --- | --- |
| stormwind-blackrock | 88 ms, 9.96 MiB per query | `NO_PATH` in 10 ms, 1.54 MiB: the destination is walled off on a ramp |
| stormwind to the ramp's foot | 91 ms, 9.95 MiB | 133 ms, 13.20 MiB |
| stormwind to the ramp's foot, in game (sync) | about 152 ms on average, to the original stormwind-blackrock destination | about 225 ms on average, to Burning Steppes 31.9, 50.3 near the ramp's foot |
| stratholme-thandol | 154 ms, 15.79 MiB | 194 ms, 15.81 MiB |
| stratholme-thandol, in game (sync) | about 270 ms on average | about 335 ms on average, 365 ms on the first query; the same 97-point, 7,489.1 yd route as on the desktop |
| plaguelands-stranglethorn (unreachable) | 20 ms, 2.84 MiB | 23 ms, 3.08 MiB |
| Initial footprint, Azeroth | 48.3 MiB | 52.3 MiB |
| Disk, Azeroth | 122.4 MiB | 130.7 MiB |
| Initial footprint, all three maps | 117 MiB | 126.4 MiB |
| Disk, all three maps | 296.9 MiB | 315.5 MiB |

Every axis worsens, because the data now models obstacles: about 12% more leaves stay fine around them, and routes that walked through trees, fences and buildings go around them. The `centroid` rule and the known places are compared in [world-features.md](world-features.md#measurements). Endpoint snapping runs once per endpoint and only when it lands off present terrain, so it costs nothing on these routes.

## Idea Backlog

### Search Performance

Ideas are grouped by whether they can change the returned path.

- Same paths; these change only how the search runs, not its result:
  - Allocate less per query: after [Fewer Per-Query Allocations](#fewer-per-query-allocations-2026-12-13), a stormwind-blackrock query still creates about 10 MiB of temporary tables, mostly leaf arrays and the `portalX`, `portalY` and `portalB` entries; the search scratch tables are the rest.
- Same quality if done carefully:
  - Landmark (ALT) heuristic for the abstract search, the largest phase (37–56% of reachable queries; see [Phase Breakdown](#phase-breakdown-2026-12-13)): landmark distances are admissible lower bounds, so taking their `max` with the straight-line bound keeps the abstract search optimal with fewer expansions; only the choice among equal-cost paths may differ.
  - Faster refinement: precompute intra-cluster routes offline for hops whose straight line is blocked (disk cost; neutral only if the stored routes are the same optimal routes the query computes now, not approximations). Middle-hop portal searches take 25–30% of reachable queries. Reusing the endpoint floods for the first and last hops was measured at under 1% and is not worth pursuing.
- Trades quality for speed:
  - A second hierarchy level for long routes; coarser abstraction gives worse coarse paths.
  - Cheaper exhaustive smoothing, for example a bounded look-ahead, measured against walking time; less thorough smoothing leaves longer paths.
  - Bounded-suboptimal search with smoothing to recover quality; like the weighted abstract heuristic, which was measured and not adopted.

### Size on Disk

- Reduce the node count further, for example by merging more terrain into larger convex regions; fewer fine records also shrink `fineTriangles`, the largest field, and speed up portal searches.

### Features

- Off-mesh links (flight paths, portals, hearthstone) as extra abstract-graph edges.

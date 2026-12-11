# Path Search Optimization Log

Running log of the path-search performance work: goals, how to measure, results, and what has been tried. Add a dated entry for every experiment, including rejected ones, so the same idea is not retried blindly.

## Goals and Constraints

- Minimize path-query latency; sub-100 ms for medium routes is the aspirational target. Long routes, such as the length of the Eastern Kingdoms, are a later goal.
- The raw search result may differ slightly from the optimal route, provided the smoothed route is not noticeably worse in walking time. Compare final smoothed lengths, not only raw search cost.
- Do as much work offline in the compiler as possible. Any change that substantially increases data size on disk needs a discussion before it is adopted. Data-size reduction is a later task.
- Keep future features in mind: off-mesh links (flight paths, mage portals, hearthstone), liquid areas with roughly half movement speed, and placed-object collision from the compiler.

## Measuring

Benchmarks run with the stock Lua 5.1.5 interpreter described in [heightfield-compiler.md](./heightfield-compiler.md#testing-compiled-tiles). Desktop timings are not in-game timings, but the ratio has been stable enough to compare changes.

```powershell
tools\lua51\bin\lua51.exe tools\benchmark_adaptive_runtime.lua data\wowf\1.60.1.71346\azeroth adaptive
```

The benchmark runs the production `FindPathCore` in sliced mode, reports the smoothed route length, point count, expansions and query time, and validates the route against the fine mesh.

In game, the reference measurement is this macro, with debugging enabled locally:

```text
/libnavmesh path new
/libnavmesh path mode sync
/libnavmesh path add 1429 33.4 52.0
/libnavmesh path add 1428 29.8 47.2
/libnavmesh path close 1
```

### Benchmark Routes

| Name | Origin (worldX, worldY) | Destination (worldX, worldY) | Class | Notes |
| --- | --- | --- | --- | --- |
| stormwind-blackrock | -9143.166, 376.158 | -7952.633, -1139.558 | medium | Stormwind front entrance (Elwynn Forest) to the south entrance of Blackrock Mountain (Burning Steppes); tiles `adt_31_49` to `adt_34_46`. The default benchmark route. |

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

- Smoothing and straightening are negligible; nearly all time is the A* search.
- Cost is dominated by the number of expansions (385,500 leaves for a 5,430 yd route, about three neighbors each), so reducing expansions likely matters more than per-node micro-optimization.
- Per-node work repeatedly decodes triangle IDs, looks up adaptive cells, and reads gradients and centroids through per-tile caches of two-element tables. Those values could be precomputed offline or stored in flat arrays.
- The adaptive search uses only straight-line distance as its heuristic.

## Experiments

Each entry records the idea, the change, the measurements against the previous best, and whether it was kept.

| Date | Experiment | Desktop time | Expansions | Route | Result |
| --- | --- | --- | --- | --- | --- |
| 2026-12-11 | Baseline | 3.03–3.09 s | 385,500 | 5,429.963 yd | Reference |

## Idea Backlog

- Flatten per-tile caches (gradients, centroids, steepness) into flat arrays or precomputed compiler output.
- Precompute leaf adjacency and portal geometry offline instead of walking leaf edges at query time.
- Reduce the node count further, for example by merging more terrain into larger convex regions.
- Hierarchical search: a precomputed coarse graph (tile or region portals) searched first, then refined locally. This also suits off-mesh links such as flight paths and portals.
- Better heuristics, such as landmark (ALT) lower bounds, or bounded-suboptimal search with smoothing to recover quality.
- Micro-optimizations: inline hot helpers, avoid closures and callbacks in the inner loop, and cheaper heap and closed-set storage.

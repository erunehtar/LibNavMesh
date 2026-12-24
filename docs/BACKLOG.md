# Backlog

Work held for later, one section per item, written so it can be picked up without other context. Remove an item once it ships; Git keeps its history.

## Compiler

### Re-encode only the cells the restore loop changes

- **Area:** compiler, `CullSurfaces` in [navmesh_compile.cpp](../tools/compiler/navmesh_compile.cpp).
- **Goal:** cut compile time. Tile compile plus culling take about 85% of Kalimdor's compile time.
- **Current behavior:** `CullSurfaces` runs `encode()` once. If the clearance margin removed any floor (`margin` has an entry with `kept == false`), it builds the wide graph with `connect()` and enters the restore loop (`while (true)` after the first `encode()`). Each pass calls `dropMargin(true)`, then `encode()` and `connect()` again on the whole tile, and restores the floors the clearance cut off. A tile can run `encode()` up to 4 times. This happens in both tile rounds: the first compile (`CompileTile`) and the resume from the cache (`ResumeTile`).
- **Idea:** after the first pass, re-encode and reconnect only the cells whose floors changed in that pass, plus the neighbors their pieces and edges reach, and keep the rest of the encoding and graph from the previous pass.
- **Risks:** the output must stay byte-identical to `data/`. Piece numbering and span order (`pieceOfSpan`, `out.pieces`) come from a whole-tile encode, and the restore loop maps wide pieces to narrow ones by span order, so a partial encode has to reproduce the same numbering. This is the hardest part, and why it's deferred.
- **Before starting:** bring a plan for keeping the numbering identical before changing code. Count how many tiles enter the restore loop, and how many passes each runs, to size the gain.
- **Done when:** `2991`, `azeroth` and `kalimdor` compile byte-identical to `data/` (see [NAVMESH_COMPILER.md](NAVMESH_COMPILER.md)), and each map's total compile time is reported before and after.

### Allow slides that end safely in water

- **Area:** compiler, `SlideTracer` in [navmesh_compile.cpp](../tools/compiler/navmesh_compile.cpp).
- **Goal:** open the few slides that end in water deep enough to cancel the fall. They are rare, but players who know them use them on their routes.
- **Current behavior:** a slide into water counts as any other fall, so a query refuses it when its drop is not under `maxFallHeight`, and slides of 82 yd or more are not stored (see [Falling into Water](PLAYER_MOVEMENT.md#falling-into-water)).
- **Idea:** store a drop of 0 for a slide when the water everywhere within 3 yd of all five traced landings is deep enough: the swim depth, 1.52 yd, for falls under 30 yd, and 5 yd for higher ones. Slides of 82 yd or more that pass can be kept too. The data format and the search stay the same.
- **Risks:** where a slide ends is hard to predict: one ended about 2.6 yd from its traced landing, in water too shallow to swim in, and did damage. Slides end at the shore, where the depth changes within a yard or two, so a margin too small sends players into a harmful or deadly fall.
- **Size:** checked around the middle landing only, 96 of the stored slides of 13 to 82 yd pass on the three maps, 5 of them of 30 yd or more. Many are on remote islands. Slides of 82 yd or more were not counted.
- **Before starting:** try several of the slides that pass in game, to check that the 3 yd margin holds.
- **Done when:** tests cover landings in deep water, in shallow water and near the shore, the opened slides are judged in game, [PLAYER_MOVEMENT.md](PLAYER_MOVEMENT.md#falling-into-water) describes the new rule, and every axis of [BENCHMARKS.md](BENCHMARKS.md) is reported before and after.

## Path search

### Stormwind route swims the canal past a faster street route

- **Area:** the cluster graph in [navmesh_compile.cpp](../tools/compiler/navmesh_compile.cpp) or the cluster search and hop refinement in [LibNavMesh.lua](../LibNavMesh.lua); the cause is not found yet.
- **Goal:** the route from Stormwind's Trade District to its harbor stays on the streets when that is faster.
- **Current behavior:** on map 0, from worldX -8829.835, worldY 626.555 to worldX -8648.57, worldY 1332.42, the route takes 157.7 s at 7 yd/s and swims 196 yd of canal. A search of the whole portal graph, without clusters, finds a dry street route of 142.6 s. At 14 yd/s the two take 99.7 s and 71.3 s. Benchmark route 6 (`stormwind-diremaul`) swims the canal too.
- **Known so far:**
  - The canals' water is right in the data: they are swum from wall to wall, except strips along the walls.
  - The landmark bounds are not the cause: without them the routes take the same time.
  - The loss shows near the harbor gate, in cluster 31502. The route to worldX -8656, worldY 890 takes 51.9 s, but the one to worldX -8660, worldY 905, 16 yd farther over continuous floor, takes 66.8 s, against 52.0 s in the whole portal graph.
- **Suspects, not verified:** a missing or too slow edge between entrances, an entrance whose representative portal lies in the water (see [Move entrance crossings](#move-entrance-crossings-to-the-best-point-of-the-entrance)), or smoothing that picks the wrong way.
- **Before starting:** do not test with swim speeds near zero: the compiler keeps only the edges that win at a few run-to-swim ratios, so such queries miss dry routes that exist.
- **Next step:** compare the entrances and edge costs of the cluster route with the whole-graph route around cluster 31502.
- **Done when:** the cause is known and fixed, the route stays dry in game, no `quality.lua` set gets slower routes that are not explained, and every axis of [BENCHMARKS.md](BENCHMARKS.md) is reported before and after.

### Snap endpoints to building floors, not only terrain

- **Area:** runtime, `LocateEndpoint` in [LibNavMesh.lua](../LibNavMesh.lua).
- **Goal:** an endpoint slightly off a building's floor, bridge or dock moves onto it.
- **Current behavior:** an endpoint on a floor uses that floor. When no floor holds it, the ring search considers only terrain triangles, not layer pieces (see [Query](PATH_SEARCH.md#query)). In a city built over culled terrain that finds nothing, or terrain on the wrong side of a wall. On map 0, worldX -8878.443, worldY 667.429 lies 0.35 yd off Stormwind's floor, and every route from it, walking or not, fails with `NO_PATH` and "no walkable terrain within 40 yd of the origin".
- **Idea:** also offer the sample centers of the layer pieces in each ring's cells to `Consider`, and prefer terrain when both are about equally close.
- **Risks:**
  - Several floors can hold the nearest sample. The snap returns one leaf, while an endpoint on a floor also returns the others in `otherFloors`, so a snapped one needs them too.
  - The nearest piece can be a roof or a ledge that nothing reaches, where the terrain a little farther works today.
  - Reading the pieces of every cell in range makes the snap slower.
- **Before starting:** settle how close counts as about equal, and count how many `quality.lua` endpoints would move.
- **Done when:** tests cover a point just off a floor, one between a floor and terrain, and one under several floors; the Stormwind point gives a route in game; the messages and docs no longer say only terrain is searched; and every axis of [BENCHMARKS.md](BENCHMARKS.md) is reported before and after.

### Funnel over stored hop corridors

- **Area:** compiler, `clusterPaths` in [navmesh_compile.cpp](../tools/compiler/navmesh_compile.cpp); runtime, `SmoothPath`, `SmoothPass` and `Surface.PullTight` in [LibNavMesh.lua](../LibNavMesh.lua).
- **Goal:** cut search time. The two smoothing passes and pulling tight take about 55 to 65% of a query's instructions on the benchmark routes, almost all of it segment tests (see `profile.lua`).
- **Current behavior:** each hop between two entrances follows its stored path, the points the compiler kept after straightening it with the runtime's two smoothing passes (see [Cluster Paths](NAVMESH_COMPILER.md#cluster-paths)). Stored paths make up 96 to 99% of the length of the benchmark routes and 66 to 71% on the random sets of `quality.lua`, with fewer than 3 points per hop. The runtime then smooths the whole route again and pulls its corners tight, each step by trial segment tests. Skipping a step costs quality: without pulling tight, small kinks double or triple on every set and routes are 1 to 1.5% slower in total, the worst 2.6 times.
- **Idea:** store each hop's corridor, the leaves it crosses, instead of its points, and straighten the whole route with the simple funnel algorithm ([Mononen](https://digestingduck.blogspot.com/2010/03/simple-stupid-funnel-algorithm.html)): one pass of 2D cross products over the portal edges, with no segment tests. Hops chain at their entrance's representative portal, so the corridors join into one, and the funnel may slide each crossing along that portal's edge. The endpoint hops already come as portal sequences from their floods.
- **Risks:**
  - The funnel never leaves its corridor, and the second smoothing pass does: dropping that pass made 97 random routes on Azeroth over 1% slower, the worst 60%. A shortcut check after the funnel may still be needed.
  - A masked triangle is not wholly walkable, so its stretch needs a corridor of samples, or its stored points as anchors.
  - Links are zero-width portals; slides and changes between ground and water pace must restart the funnel, which minimizes length, not time.
  - Corridors are longer than stored paths, and `clusterPaths` is already the largest field: about 27% of the data on disk and 37% of its decoded size on Azeroth and Kalimdor. The footprint and the disk grow.
  - Each final segment still passes the runtime's segment test once, as verification does now.
- **Before starting:** prototype at runtime without changing the data: take each hop's corridor from the cluster's portal search instead of its stored path, run the funnel over the whole route, and compare routes with `quality.lua` on all five sets. In the same run, count the leaves per hop corridor and the share in masked cells, to estimate the data's growth.
- **Done when:** routes match the current quality on `quality.lua` and in game, and every axis of [BENCHMARKS.md](BENCHMARKS.md) is reported before and after.

### Move entrance crossings to the best point of the entrance

- **Area:** runtime, hop refinement (`ExpandHops`) and route assembly in [LibNavMesh.lua](../LibNavMesh.lua).
- **Goal:** better routes, and fewer bends for smoothing and pulling tight to fix.
- **Current behavior:** an entrance groups border portals up to 60 yd apart, and the cluster route crosses it at its representative, the first portal of the group. A route can detour through it: query 3430 of `queries/2991.txt` overshoots its goal by 25 yd, and the search's estimate is 40% high. Smoothing drops 66 to 77% of the entrance crossings on the benchmark routes, and pulling tight moves corners near the others.
- **Idea:** move each crossing to the best point of its entrance's span, with flood costs in the endpoint clusters and a straight line between clusters. A scratch prototype (a `Surface.RefineCrossings` step in `ExpandHops`) was measured but not kept, so it must be written again.
- **Risks:** the prototype lost no route and cut total time by 0.05%, with 68 to 82 routes per random set over 1% faster but 11 to 23 over 1% slower, and it added 0.1 to 1.6 M instructions per query. The second smoothing pass was still needed. Whether it lightens pulling tight was not measured.
- **Before starting:** explain the slower routes before changing code. Count pulling tight's tests on corners at entrance crossings against the rest, with `profile.lua`-style counts, to size what this could save.
- **Done when:** no random set has routes over 1% slower that are not explained, the routes are judged in game, and every axis of [BENCHMARKS.md](BENCHMARKS.md) is reported before and after.

### Move where routes enter and leave water

- **Area:** runtime smoothing and pulling tight in [LibNavMesh.lua](../LibNavMesh.lua); possibly the compiler's straightening.
- **Goal:** routes that do not clip water a small bend would avoid.
- **Current behavior:** smoothing drops waypoints and pulling tight moves corners along their legs, but neither bends a straight segment, so a route may swim a stretch the shore would avoid. From Light's Hope Chapel to the Thandol Span it swims 30 yd near worldX 1006, worldY −2889, and no penalty up to 30% changes that (see [Straightened Lengths](WORLD_FEATURES.md#straightened-lengths)).
- **Idea:** add a corner where a segment enters or leaves water, and move it along the shore to where the route is fastest.
- **Risks:** new corners add waypoints and tests; the compiler's stored lengths would no longer match routes unless its straightening does the same.
- **Before starting:** count how many `quality.lua` routes swim stretches a bend could avoid, and how much time it would save.
- **Done when:** the Light's Hope Chapel route avoids that stretch in game, and `quality.lua` and every axis of [BENCHMARKS.md](BENCHMARKS.md) are reported before and after.

### Second hierarchy level for very long routes

- **Area:** compiler, the cluster graph; runtime, `SearchClusterGraph` in [LibNavMesh.lua](../LibNavMesh.lua).
- **Goal:** faster very long routes; the cluster search is 18% of plaguelands-stranglethorn's instructions.
- **Current behavior:** one level of clusters, 32 by 32 fine cells (about 133 yd), 16 per tile. [Landmarks](PATH_SEARCH.md#landmarks) already cut the cluster search to 15,391 expansions on plaguelands-stranglethorn, and to 38 to 41% of what the straight-line bound took on the flight point sets.
- **Idea:** group clusters into larger regions with their own entrances and edges, search the coarse level first and refine it through the cluster level.
- **Risks:** a coarser abstraction gives worse coarse routes, so this trades quality for speed; it adds data and compile time.
- **Before starting:** count the expansions it would save on top of the landmarks, on the benchmark and flight point routes; the landmarks keep routes optimal but for rounding, so there may be too little left to gain.
- **Done when:** `quality.lua` shows the quality cost, and every axis of [BENCHMARKS.md](BENCHMARKS.md) is reported before and after.

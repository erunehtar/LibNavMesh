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

## Path search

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

### Allocate less per query

- **Area:** runtime, the leaf and portal tables of `SearchContext` in [LibNavMesh.lua](../LibNavMesh.lua).
- **Goal:** less garbage collection in game, where a query is about 1.85 times slower than on the desktop.
- **Current behavior:** a query allocates 5.3, 5.5 and 19.9 MiB on the benchmark routes. Each leaf the search touches gets a table, `{ cluster, pace, false, 0 }` from `GetSearchLeaf`, 18,000 to 65,000 per query, and `portalX`, `portalY` and `portalB` take an entry per portal the portal searches see; the cluster search keeps entrance midpoints on the cached cluster blocks, except for links, slides and entrances whose tiles are not both loaded. The heap arrays are made again for each search of a query.
- **Idea:** pack a leaf into one number in `context.leaves` (first portal, count and pace class; the cluster comes from the key), keep portal midpoints in arrays parallel to `portalList`, and reuse the heap arrays across the searches of one query.
- **Risks:** the packing must fit Lua 5.1 doubles exactly, and unpacking must stay off C calls on the node search's hot path.
- **Before starting:** count allocation per structure with `profile.lua` to rank them.
- **Done when:** routes are byte-identical on `quality.lua`, and every axis of [BENCHMARKS.md](BENCHMARKS.md) is reported before and after, with whether the in-game to desktop ratio improves.

### Landmark (ALT) heuristic for the cluster search

- **Area:** compiler, a new per-map field; runtime, `SearchClusterGraph` in [LibNavMesh.lua](../LibNavMesh.lua).
- **Goal:** fewer expansions in the cluster search, which takes 19 to 36% of a query's instructions; plaguelands-stranglethorn expands 36,000 entrances.
- **Current behavior:** the cluster search is A\* with a straight-line heuristic, which mountains and water make loose.
- **Idea:** the compiler picks 8 to 16 landmarks per map and stores yard distances from each to every entrance, over the most permissive fall tier. The forward bound is `fastestPace * (d(L, t) - d(L, v))`, with d(L, t) taken as at most the smallest d(L, e) over the destination cluster's entrances that reach t, and the heuristic is the larger of that and the straight-line bound. It stays admissible for every tier and pace. [Off-mesh links](WORLD_FEATURES.md#step-3-off-mesh-links) need the same kind of bound.
- **Risks:** footprint and disk grow by the distance tables. Routes should stay the same, except where equal costs break ties differently.
- **Before starting:** compute the distances in a scratch script, and count the expansions the bound saves on the benchmark routes before changing the compiler.
- **Done when:** expansions and every axis of [BENCHMARKS.md](BENCHMARKS.md) are reported before and after, and `quality.lua` shows no route lost and no unexplained slower route.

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
- **Goal:** faster very long routes; the cluster search is 36% of plaguelands-stranglethorn's instructions.
- **Current behavior:** one level of clusters, 32 by 32 fine cells (about 133 yd), 16 per tile.
- **Idea:** group clusters into larger regions with their own entrances and edges, search the coarse level first and refine it through the cluster level.
- **Risks:** a coarser abstraction gives worse coarse routes, so this trades quality for speed; it adds data and compile time.
- **Before starting:** weigh it against the landmark heuristic, which keeps routes optimal, by counting the expansions each would save on the benchmark and taxi routes.
- **Done when:** `quality.lua` shows the quality cost, and every axis of [BENCHMARKS.md](BENCHMARKS.md) is reported before and after.

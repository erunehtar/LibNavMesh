# World Features

Plan for compiling the parts of the world the navigation data does not yet model: placed objects, liquids, surfaces above or below the terrain, and off-mesh links. The compiler handles terrain only (see [navmesh-compiler.md](navmesh-compiler.md)), so path-search optimization on terrain alone is paused: these features change the graph, its costs and the benchmark routes, and measurements made before them would not carry over (see [Phase Breakdown](path-search-optimization.md#phase-breakdown-2026-12-13)). Terms such as leaf, cell map, portal and cluster are defined in the [glossary](glossary.md).

## Order

Each step is implemented, validated and measured before the next one starts, and each can ship on its own:

1. **Obstacles carved into the terrain.** Placed objects that block the ground mark the terrain triangles under them absent. No schema change.
2. **Costs in time, and liquids.** The search cost changes from yards to seconds, and liquid triangles get their own classes and movement costs. Schema change.
3. **Layered surfaces.** Bridges, docks, ramps, building floors and interiors such as Ironforge and the Undercity become extra walkable layers linked to the terrain. Schema change.
4. **Off-mesh links.** Flight paths first, then portals and the hearthstone. Needs an admissible heuristic that accounts for links, such as landmarks.

[Jumps and drops](#jumps-and-drops) are not a separate step: step 1 keeps what they need, and they are implemented with step 3, whose height data they share.

Designing the layer schema first, so that steps 1 and 2 land in it directly, would save one schema change but delay every visible result; it was considered and not chosen.

Every step extends fine-mesh validation and, where useful, the [benchmark routes](path-search-optimization.md#benchmark-routes), and records its measured disk and memory cost in the [field budget](navmesh-compiler.md#field-budget). Agents do not bump the schema, LibStub or TOC versions; schema changes are prepared and the user decides on the bump.

## Inputs

The export already contains what steps 1 to 3 need; see [README.md](README.md) for the file formats:

- `adt_<Y>_<X>_ModelPlacementInformation.csv`: the M2 and WMO instances each tile places, with position, rotation and scale (431 of the 736 Azeroth tiles have one).
- `.phys.obj` collision meshes beside the model OBJs under `world/` (5,337 in the current snapshot). After the exporter fix, every Azeroth M2 placement has one; an empty one belongs exactly to the models whose metadata gives a zero collision sphere and box (bushes, plants, critters), and only two WMOs (8 placements) have none. Rule: no `.phys.obj` means no collision.
- `<wmo>_set<sets>_ModelPlacementInformation.csv`: the doodads of a WMO, which its own collision mesh excludes; only map 2991 and one Azeroth WMO have one in the current snapshot.
- The DB2 CSVs at the version root, from which the compiler reads the player's collision size.
- `liquid_<Y>_<X>.json`: per chunk, the liquid instances with their liquid type, extent bitmap, height levels and vertex data.

Step 4 needs data the export lacks: the `TaxiNodes`, `TaxiPath` and `TaxiPathNode` DB2 tables for flight paths.

## Step 1: Obstacles

The compiler places each collision mesh from the placement files, finds where it meets the walkable ground with too little headroom for a player, and marks the terrain triangles there absent. Objects standing beside the terrain without blocking it change nothing.

Implemented (2026-12-13); the compiler side is described in [navmesh-compiler.md](navmesh-compiler.md#obstacles) and the runtime's endpoint snapping in [path-search.md](path-search.md#query). Decisions:

- **Band.** Collision blocks a sample of the 0.26 yd raster when, within the player's radius, it reaches into `(ground + stepHeight, ground + playerHeight]`. Collision up to step height is ground, so floors and paving at ground level stay walkable; a deck or roof above the player's height is walked under. Radius and height are read per version from the DB2 tables (0.3472 and 2.4274 yd here); the step height is 1.15 yd, inside the 1.134 to 1.169 yd range measured in game; gnomes step up only to their own height and jump the rare ledge between that and 1.15 yd (see [player-movement.md](player-movement.md#step-height)).
- **Inputs.** No `.phys.obj` means no collision; empty ones are skipped. Placements repeated across tile files are kept once. WMO doodads are placed wherever their CSV exists.
- **Merging.** A cell holding any blocked sample stays fine, so merged leaves stay entirely free and the runtime needs no change beyond snapping.
- **Jump data.** The compiler keeps each blocked sample's obstacle top above the ground and reports it: of Azeroth's 32.8 million blocked samples, 14% are under 1 yd, 14% 1 to 1.5 yd, 14% 1.5 to 2 yd, 25% 2 to 3 yd, 20% 3 to 5 yd and 13% higher.
- **Endpoint snap radius.** Over Azeroth's carved triangles, the distance from a carved centroid to the nearest present triangle has a median of 1.0 yd, a 99.9th percentile of 10 to 12 yd and a maximum of 26 to 29 yd depending on the rule, so the runtime searches 40 yd.
- **Rule.** `medial`, chosen on 2026-12-13 once the step height was measured (see [Narrow Gaps](#narrow-gaps) and [Measurements](#measurements)).

### Narrow Gaps

The terrain grid is 2.083 yd, so doorways and the gaps between trees can be only one or two triangles wide, and the rule that decides when an object blocks a triangle decides whether such gaps stay open. Candidates to try and compare on real places:

- Block every triangle the object's footprint touches. Safe, but may close real gaps.
- Block a triangle when a point that matters, such as its centroid, lies within a player's collision radius of the object. Follows how the player actually collides, and a gap stays open when it is wider than the player.
- Keep a finer grid only around objects. Most precise, at a data cost.

A rule based on the share of the triangle the object covers is not the first choice: the share says little about whether a player fits through.

The compiler implements three rules over the raster (`--obstacle-rule`): `any` carves a triangle holding any blocked sample; `medial` one holding a blocked sample in its medial triangle, where raw routes run; `centroid` one whose sample nearest its centroid is blocked. With the provisional 0.56 yd step height, `any` and `medial` kept routes off obstacles but carved shut the doorway on the main road between Redridge and Burning Steppes, near worldX −8545, worldY −2560, which every race walks through, and sent routes from Elwynn to Burning Steppes on a detour of about 2,000 yd; `centroid` kept it open but its routes crossed blocked samples in runs up to 2.25 yd. The low rubble on that road was the cause: with the measured 1.15 yd step height it counts as ground, the doorway is about 10 yd wide in the blocked-sample raster, and `medial` keeps it open while its routes cross at most 0.25 yd of blocked samples, a single sample. `centroid` still crosses runs up to 2.75 yd, so `medial` was chosen.

### Measurements

Objects break merged leaves into fine cells around them, which adds fine records, portals and cluster entrances, so measure disk, memory and query time against the terrain-only data.

Azeroth, `wowf/1.60.1.71346`, desktop Lua 5.1, sync, median of 11 warm runs (`tools/benchmarks/measure.lua`), step height 1.15 yd; `none` is the same compiler with obstacles off, identical to the previous data. Obstacle runs are stretches of a route's validation samples that fall on blocked raster samples (`tools/benchmarks/route.lua --obstacles`):

| | none | medial | centroid |
| --- | --- | --- | --- |
| Carved triangles | 0 | 815,229 | 464,281 |
| Leaves | 15.26 M | 17.08 M | 17.43 M |
| Portals | 23.22 M | 25.58 M | 26.17 M |
| Cluster entrances | 494,472 | 500,234 | 501,120 |
| Initial footprint | 48.3 MiB | 52.3 MiB | 52.5 MiB |
| Disk (Azeroth) | 122.4 MiB | 130.7 MiB | 131.5 MiB |
| stormwind-blackrock | 88 ms, 9.96 MiB, 27 points | `NO_PATH`, 10 ms, 1.54 MiB | 135 ms, 13.35 MiB, 47 points |
| stormwind to the ramp's foot (−7959.9, −1157.7) | 91 ms, 9.95 MiB, 5,395 yd | 133 ms, 13.20 MiB, 5,429 yd | 133 ms, 13.33 MiB, 5,425 yd |
| stratholme-thandol | 154 ms, 15.79 MiB, 7,412 yd | 194 ms, 15.81 MiB, 7,489 yd | 212 ms, 20.41 MiB, 7,462 yd |
| plaguelands-stranglethorn (`NO_PATH`) | 20 ms, 2.84 MiB | 23 ms, 3.08 MiB | 25 ms, 3.15 MiB |
| Obstacle runs crossed, stratholme-thandol | 58 runs, longest 5.5 yd | 6 runs, longest 0.25 yd | 15 runs, longest 2.25 yd |
| Obstacle runs crossed, stormwind to the ramp's foot | 50 runs, longest 11.75 yd | 1 run, 0.25 yd | 9 runs, longest 2.75 yd |

Every axis worsens, as expected: the data now models obstacles, and routes that walked through trees, fences and buildings go around them. Memory and disk grow by about 8% and 7%; query time grows by 26 to 46% on the reachable routes, with the longer, more winding routes and the extra fine leaves around objects. Fine-mesh validation found no violations under either rule. With every map regenerated under `medial`, the whole data grows from 296.9 to 315.5 MiB on disk (6%) and from 117 to 126.4 MiB in memory once loaded (8%). With the 0.56 yd step height `any` closed the same gaps as `medial` and carved 1.35 M triangles; it was not recompiled.

Known places:

- **Blackrock Mountain.** The stormwind-blackrock destination lies on the ramp down into the mountain (WMO `md_cavetunnel01`), where the ramp passes through ground level. The ramp's sides and its part inside the headroom band wall off the terrain under it, so the destination is an island under `medial` and the route fails; under `centroid` it stays connected through a crossed corner. The ramp is a layered surface for step 3; until then the benchmark also measures the route to the ramp's foot.
- **Dun Algaz.** plaguelands-stranglethorn stays unreachable under every rule. Carving only removes triangles, so step 1 cannot connect anything that terrain alone did not; the pass needs layered surfaces (step 3).
- **Redridge.** See [Narrow Gaps](#narrow-gaps).
- **Elwynn forests.** Model 7549691, common in Elwynn's forests, has a cone-shaped collision hull about 26 yd across at the ground, so each placement blocks a ring that wide. Confirmed in game on 2026-12-13 at the placement at worldX −9463.3, worldY 209.1, west of Goldshire: walking at the trunk from the four sides stopped the player 10.6 to 14.9 yd from it, each stop 0.1 to 0.5 yd short of the compiled blocked area, so the trees do block that far out and the compiled edge is at most about half a yard optimistic there.
- **Stormwind gate, Goldshire, farms and the Brackwell fence:** to check in game with `/libnavmesh path`, together with the step height and the gap width.

## Step 2: Costs in Time, and Liquids

Water and later flight paths need costs in seconds rather than yards: the cluster graph's edge costs, the portal search's costs and the heuristic all change units. The straight-line heuristic divided by the fastest movement speed stays admissible.

Liquid triangles use the triangle codes 2 to 63 reserved for terrain classes. A lake is large and flat, so merged leaves need a liquid class too, using the cell map values reserved for merged-leaf classes; otherwise liquids would stay at full resolution and multiply the fine records. Swimming costs more time than walking; measure the speed ratio in game rather than assuming one. Deep water, where fatigue applies, is likely blocked.

### Lava and Slime

Whether lava and slime are passable could be a runtime choice. Storing them as their own classes costs no disk or memory, since the codes are reserved, and reading a per-query flag where a triangle's class is a liquid costs almost no CPU. The cluster graph is the obstacle: its edge costs and hub masks are computed offline under one assumption. If it is compiled with lava blocked, the abstract search cannot find routes that need lava even when lava is allowed; if it is compiled with lava passable, blocking lava at runtime makes the abstract routes fail during refinement and fall back to the slow flat search. Supporting both would need a second set of edges and hub masks for clusters that contain lava or slime.

Decision (2026-12-13): lava and slime are compiled as blocking for now, with their own classes, so that a runtime choice can be added later if the share of clusters it affects makes the second edge set affordable.

## Step 3: Layered Surfaces

A surface above or below the terrain at the same planar position cannot be represented today: a triangle is named by its grid position, so a tile holds one surface. See the open question in [coordinates.md](coordinates.md#open-questions).

The likely approach is a voxel pass in the compiler over the terrain and the collision meshes: columns of stacked spans, keeping the spans with enough headroom for a player, grouped into walkable layers. The terrain stays the compact base layer, extra layers are stored only where objects add surfaces, and their edges link to terrain leaves as portals, as tile seams do now. Terrain under a low deck becomes unwalkable through the headroom check.

The runtime then needs layer-aware segment walks, so that a segment across a bridge is checked against the deck rather than the ground beneath it, and smoothing and verification follow layers through their links. An endpoint also needs a layer, and the client likely provides no player height, so the layer must be inferred, for example from the nearest surface or the layer of the previous position. Thandol Span, the destination of the stratholme-thandol route, is the first test case.

## Jumps and Drops

Players can jump over low, thin obstacles such as fences, jump up ledges and oversized stairs that are too high to walk up, and drop down from any height, taking fall damage past some height. A route that uses these is shorter, and without them some places are unreachable on the data even though players reach them easily.

The rules have the same shape as the steep rule, which lets a move go downhill but not uphill:

- **Step:** a rise up to the walkable step height is ordinary walking in both directions.
- **Jump up:** a rise above the step height and up to the jump height is passable in both directions, upward by jumping.
- **Drop:** a rise above the jump height is passable only downward, and only up to a safe fall height unless fall damage is allowed.
- **Jump over:** an obstacle whose top is below the jump height above the ground on both sides, and whose depth along the move fits within a jump's horizontal reach, is passable in both directions.

The search already handles one-way moves: steep triangles are directional, and the cluster graph's edges and hub masks are directed. A jumpable obstacle could be a triangle class that a segment may cross only if its length through such triangles fits in a jump; a ledge or drop is directional between neighboring leaves, like a steep code's uphill direction. Jumps and drops should cost more time than walking the same distance, so that routes do not use them for trivial gains.

Step 1 marks obstacles blocking but should keep, inside the compiler, each blocked area's height above the ground on either side, so that the jump-over rule can later reclassify low obstacles without redoing the obstacle pass. Ledges, stairs and drops need the surface heights the step 3 voxel pass produces, which is why they are implemented with it. Route consumers may also want jump and drop waypoints marked, so that a guide can tell the player to jump.

Jump height, jump reach, step height and the safe fall height must be measured in game rather than assumed. Known references so far:

- Jump height is very close to the height of the fence around Princess's pen at the Brackwell Pumpkin Patch in Elwynn Forest, which players hop over to fight her. That fence's collision mesh in the export gives a first estimate, to confirm in game.
- Jump reach on flat ground was measured in game on 2026-12-13 at about 5.8 yd at base run speed. A script recorded the player's position on each frame and printed the distance from leaving the ground to landing: 17 jumps read 5.73 to 5.87 yd, with a mean of about 5.79. The 0.07 yd steps are one frame of movement, so the true value lies near the mean rather than the maximum. Ground run speed measured from position change over 2 s intervals was 7.0 yd/s (6.99 to 7.02), matching `GetUnitSpeed`.
- This matches the commonly cited movement constants, which have not been verified against the client: gravity of about 19.29 yd/s² and a jump launch speed of about 7.96 yd/s. They give an airtime of about 0.825 s, or 5.77 yd at 7 yd/s. Airtime does not depend on run speed, so reach scales as about 0.825 × speed: about 8.1 yd with a 40% speed increase and about 9.2 yd with 60%. The same constants put the jump apex at about 1.64 yd (v² / 2g), a second estimate of the jump height to compare with the fence.
- Falls of up to 13 yd do no damage, and a fall of about 65 yd costs about 99% of a character's health. Rogues with Safe Fall and druids with Feline Grace get 17 yd more on both thresholds: no damage up to 30 yd, and 99% at about 82 yd. These figures come from player experience; confirm them in game.

Because the perks shift both thresholds by the same 17 yd, a few height buckets are enough for drops:

| Drop height | Without the perks | With Safe Fall or Feline Grace |
| --- | --- | --- |
| Up to 13 yd | No damage | No damage |
| 13 to 30 yd | Damage | No damage |
| 30 to 65 yd | Heavy damage | Damage |
| Over 65 yd | Fatal or nearly so | Heavy damage, up to about 82 yd |

Drops up to 13 yd are safe for every character and can be compiled as plain one-way moves. Storing a bucket per drop, about 2 bits, would let a query choose its limit at runtime, from the character's perks and whether fall damage is acceptable. Jumps that rely on movement exploits, such as climbing steep slopes by repeated jumping, are out of scope.

## Step 4: Off-Mesh Links

Each flight master becomes a link between the leaves at its position, with an edge per `TaxiPath` route. Flight time is not stored in the data and speed varies along a flight; a model fitted from logged flights, for example a fixed takeoff and landing overhead plus the flown length from `TaxiPathNode` over a cruise speed, or a cost per path segment if speed follows segment length, may avoid measuring every route. Which flight paths a character knows is only visible in game while the flight map is open, so the runtime needs the caller or a recorder to supply the usable nodes. Faction comes from the node data.

Links can make a route cheaper than the straight line, which breaks the current heuristic. Landmark distances computed offline over the graph with every possible link stay admissible for any subset of links. The hearthstone's destination depends on the character's bind point, so it needs its own bound.

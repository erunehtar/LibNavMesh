# World Features

How the compiled data models the parts of the world beyond bare terrain: placed objects and their floors, water, and what is still planned, with the decisions behind each. The byte layouts are in [NAVMESH_COMPILER.md](NAVMESH_COMPILER.md#current-tile-schema), the search in [PATH_SEARCH.md](PATH_SEARCH.md), the terms in the [glossary](GLOSSARY.md). Measurements of earlier stages are in the Git history of this file.

## Order

1. **Walkable surfaces**: done.
2. **Costs in time, and liquids**: done.
3. **[Off-mesh links](#step-3-off-mesh-links)**: flight paths first, then portals and the hearthstone. Not started.

[Jumps and drops](#jumps-and-drops) are not numbered: they build on steps 1 and 2 and can come before or after step 3.

Correctness comes first and search speed is tuned afterward. Every change is measured before and after on the four axes of [AGENTS.md](../AGENTS.md#performance-measurements), with the disk and memory cost recorded in the [field budget](NAVMESH_COMPILER.md#field-budget). Agents do not bump the schema, LibStub or TOC versions; nothing has been released, so the format changes in place at schema version 1 and the user decides when that ends.

## Step 1: Walkable Surfaces

The compiler builds a column heightfield per tile: terrain and every placed object's collision, M2, WMO and WMO doodad alike, are rasterized onto a 0.26 yd raster, 16 samples per cell side, and each sample keeps the heights at which a player can stand. It replaced a first version that carved whole terrain triangles out wherever an object blocked them, which cut corners or closed gaps, turned bridges into obstacles, and could connect nothing that terrain alone did not. The compiler has its own heightfield rather than using Recast, so that the output keeps the runtime's grid form.

Rules:

- **A floor is walkable** when its surface slopes under 50°, it has the player's height of headroom up to the next surface, and no collision within the player's radius reaches into the band from step height to player height above it. The radius test is exact per sample rather than an erosion of the raster, which would move walls by up to a sample. A player can stand at a ledge, so drops block nothing. The values are in [PLAYER_MOVEMENT.md](PLAYER_MOVEMENT.md).
- **Routes keep clear where there is room.** Floors within twice the player's radius of collision, or at a ledge of a placed object, are dropped unless the floors around them need them to connect (see [Clearance](#clearance)).
- **Terrain is a surface, not a solid,** so a cave or a buried interior under it keeps its headroom. Overlapping collision merges, so a rock embedded in the ground replaces the ground with its own top. Terrain counts as collision only for floors away from terrain level, such as a deck against a hillside.
- **Merged tops keep the flags of every surface within step height of the highest,** as in Recast, so a steep edge does not hide the deck or tread it borders.
- **Floors join within step height.** A floor within step height of the terrain is ground, and the terrain triangles' codes govern its slopes. Every other floor belongs to a layer piece, the part of a floor inside one cell, which is walkable by its own slope.
- **Walls are exact.** A cell that objects only partly block stores which of its 256 samples a player can stand on. Coarser masks were rejected: on Azeroth, 8×8 masks would have blocked 26% more samples and 4×4 masks 76% more.
- **The graph is conservative.** A ground triangle is one node, reached only through its largest walkable piece, so every path in the graph is a real path. Smaller pieces can be walked on, but a route cannot start there: such an endpoint snaps.

On Azeroth 96.5% of samples hold one floor, and 406 of 736 tiles hold a column with more, up to 19 in Karazhan; on Kalimdor up to 13, on map 2991 up to 12.

### Clearance

The shortest route touches every corner it turns, and at exactly the player's radius a player who follows it by hand catches on trees, fences and poles. The compiler therefore keeps a route's center 0.69 yd, twice the player's radius, from collision wherever there is room. A larger player radius would do the same in the open but would also close real doorways and gaps, down to 0.69 yd wide; the clearance closes none. It is not a preference of the search, which still takes a narrow passage when the shortest way leads through one.

- **Peeling.** The floors without full clearance are removed from the outside in, each only if its neighbors stay connected without it. A narrow passage is thus left as a line of samples, and gets the floors beside it back. A floor more than 4 samples from any with full clearance stays, so narrow dead ends do too.
- **Ledges.** A floor of a placed object beside a drop is peeled in the same way, by one sample.
- **Steep terrain is left alone.** Nobody walks on it, and a [slide](PATH_SEARCH.md#slides) needs only the player's radius. The floors along its edge stay, because slides start and land there.
- **Tile borders are left alone,** so that tiles still join the same, and a route may pass closer to an object there.
- **Connections are checked in the encoding too.** It holds one piece of ground per triangle and nothing through the corner of a cell, so a line of samples can connect on the raster but not in the data. The compiler encodes each tile without and with the clearance, and where two triangles or pieces that connected no longer do within a few steps, the cells between them keep all their floors. That is about 37 cells per tile on Azeroth.

### Unreachable Ground

The terrain runs on under placed models and whole cities, and much of a map is scenery no player reaches: mountain ranges, the ocean floor, roofs and the tops of walls. Open sky does not mark reachable ground, since players cannot fly and many unreachable places are open to the sky. The compiler keeps only the floors a player can reach. It starts from places known to be reachable and follows the moves the runtime allows:

- **Flight points seed reachability.** Each flight master's flight point, a `TaxiNodes` row with the Alliance or Horde bit in `Flags`, seeds the walkable floor nearest to it in its column, within step height. Every one lies within 0.61 yd of a floor, and the compiler reports any that has none. Nodes without either bit are transport markers, quest-path waypoints and unused nodes, and some lie on unreachable ground (`Generic, World target` is on the terrain buried under Stormwind), so they do not seed. A map without flight masters, such as map 2991 or an instance, is seeded by open ground instead: the ground of a column without collision at any height.
- **Walking joins floors both ways** within step height, inside tiles and across their seams. Steep terrain, 50° or more, joins nothing: nobody walks on it. It stays unless it touches only dropped ground, such as steep terrain sealed under a ramp, where a bare steep sample would keep the ramp from covering a [buried cliff](#buried-cliffs) and cut the ramp off from the ground above.
- **Slides lead one way,** from the floors at a stored [slide](#slides)'s mouth to those where it lands, whatever fall limit a query uses.
- **Links are not modeled yet** (boats, zeppelins, elevators, portals), so ground that only a link reaches is dropped. The top of Teldrassil, reached only by the portal from Rut'theran Village, is dropped for now.
- **Everything the flood misses is dropped,** ground and layer pieces alike. Interiors reached through doors or stairs, such as Karazhan and the Undercity, stay. The terrain buried under city streets is dropped.

Compared with seeding from open sky, this drops about 9.3 million yd² more on Azeroth and 14.0 million on Kalimdor, two thirds of it in regions under 10,000 yd². The large regions were checked in game: on Azeroth the ocean, Gilneas, the range between Tirisfal and Silverpine and other mountain ranges; on Kalimdor the land around Razorfen Kraul, the range between Orgrimmar and Azshara, the Azshara bowl and other mountains. All of them are unreachable.

A roofed pocket that a player could only drop into is dropped too, since no walk leads out. With `--report`, the compiler counts those beside a kept floor with room to fall: 17,692 on Azeroth, 33,906 on Kalimdor, 798 on map 2991. Routes into them wait for [Jumps and Drops](#jumps-and-drops).

### Slides

Ground of 50 degrees or more cannot be walked in any direction. A player who steps onto it [slides](PLAYER_MOVEMENT.md#sliding) down the steepest line, without control, and the whole way is one fall. The search once walked down and across such ground as if it were gentle, so routes led over deadly cliffs. Now steep ground is absent from the data, and the useful ways down it are stored as one-way slides with the height of the fall. The data keeps every fall a player can survive, and each query chooses its limit.

- **Tracing.** From every edge where gentle ground meets a steep triangle that falls away from it, the compiler follows the steepest line down the terrain, in steps of 0.05 yd, to the first gentle ground. It does so from five points along the edge, since a player does not leave it at an exact spot, and keeps the slide only if all five land within 5 yd of the middle one. The largest of the five drops counts.
- **Refused** are slides that drop 82 yd or more, which nobody survives, that meet an obstacle or a hole in the terrain, or that get stuck in a steep pit.
- **Choosing.** Most edges of a cliff lead to the same place, so a slide is kept only when every other way from its mouth to its landing, over ground and the slides already kept, is longer than 1.25 times its length plus 10 yd. Lower falls are kept first, so a slide is never dropped in favor of a way that needs a higher fall. A slide that is the only way down always stays.
- **Not covered:** slides that start from a layer piece, such as a bridge over a cliff, and slides down the steep sides of placed objects. Only a few were found at layer pieces.

| | Azeroth | Kalimdor | 2991 |
| --- | --- | --- | --- |
| Slides that land | 777,379 | 977,414 | 18,766 |
| Kept, drop under 13 yd | 244,331 | 303,302 | 5,455 |
| Kept, 13 to 30 yd | 94,416 | 117,701 | 2,477 |
| Kept, 30 to 65 yd | 49,767 | 64,795 | 1,279 |
| Kept, 65 to 82 yd | 6,830 | 10,486 | 191 |

### Overlapping Floors

A position has no height, so an endpoint stands on the ground even where only a floor above it can be reached, such as the ramp to Blackrock Mountain's doorway at worldX −7802.3, worldY −1133.7, over a ledge no route reaches. When the first floors have no route, `Surface.SearchOtherFloors` searches again on the other layer pieces under each endpoint, bottom up, and returns the first route. Where the ground and a floor above it are both reachable, an endpoint means the ground. Over 36,000 random queries this found 134 more routes and lost none; only queries that fail at first take longer.

Endpoints once took an optional height and tiles stored each layer piece's. It was removed: the client gives addons no height to pass, so nothing could use it.

### Buried Cliffs

Stairs and ramps often cover a cliff in the terrain. Where the cliff comes within step height of their floor, the floor counts as ground and takes the code of the terrain triangle below it, so a steep code there closes the floor. Found in game at the gateway before Zul'Gurub's stairs (worldX −11908 to −11924, worldY −1066). A steep triangle is coded walkable when the floor of placed objects covers it, under three conditions:

- **Covered:** the floor lies above the terrain at every walkable sample of the triangle, none of them swum.
- **Gentle:** the plane fitted to the floor's heights is under the slope limit. The heightfield's flags cannot tell, since the terrain's floor is always flagged walkable and merged floors share their flags.
- **Even:** no sample's floor is more than step height from a walkable neighboring sample's, within the tile.

This recodes 1,788 triangles on Azeroth, 2,197 on Kalimdor and 46 on map 2991. Not solved: a triangle that is only partly covered, such as at the side of a staircase, stays steep over its whole area, so a floor may still be closed there (41,946 on Azeroth).

### Known Places

Places to check after a change to the surfaces:

- **Blackrock Mountain.** The stormwind-blackrock destination (worldX −7952.6, worldY −1139.6) is on the ramp into the mountain (WMO `md_cavetunnel01`), 8.3 yd above the terrain sealed under it. The ramp joins the terrain at its foot, near −7959.9, −1157.7.
- **Burning Steppes lavabridge** (M2, worldX −8507, worldY −2560). The deck, about 2.3 yd above the ground, is joined to the road at both ends.
- **Redridge road doorway** (worldX −8545, worldY −2560). About 10 yd wide, with low rubble that counts as ground at a 1.15 yd step height.
- **Thandol Span and Dun Algaz.** The plaguelands-stranglethorn route crosses both; neither is passable on terrain alone.
- **Goldshire fence** (worldX −9474.5, worldY 167). Its end is walled off to within one sample.
- **Elwynn trees.** Model 7549691 has a cone-shaped collision hull about 26 yd across at the ground, so each one blocks a ring that wide. That is right: in game, walking at the one at worldX −9463.3, worldY 209.1 stopped the player 10.6 to 14.9 yd from the trunk, within half a yard of the compiled edge.
- **Sunken Temple** (tile 39_51). Its stairs lead from above the lake down to dry halls; the liquid data leaves the water out over the middle.
- **Eastern Plaguelands tunnel** (worldX 2929, worldY −2696). Routes pass along a row of layer links without doubling back.

## Step 2: Costs in Time, and Liquids

### Step 2 Decisions

- **Time is the only cost.** Distance as a second criterion would need a second set of cluster edges.
- **Speeds are per query; the data holds none.** Run and swim speed vary per character and moment, and effects change one without the other. Tiles store lengths per class, walked, swum and in deep water, which the search converts with the query's speeds. Inside a cluster with water the cheapest path depends on the ratio of the speeds, so the compiler keeps every path that is cheapest at some ratio.
- **Deep water is swimmable, at a penalty of 4 by default,** so routes avoid fatigue unless nothing else comes close. A penalty does not make a route survivable, so a route reports its longest stretch of deep water.
- **Shallow water is ground.** Water a character does not swim in does not slow it.
- **Swimming counts 1% more than its real time** (`TRAVEL.SWIM_PENALTY`), so that the dry route wins a near tie. That decides Stormwind to Blackrock for the bridge at Lake Everstill, which is 2.2 s faster than the water. Penalties up to 5% changed at most 3 of 170 random routes.

### Inputs Found

- **`liquid_<Y>_<X>.json`** holds per chunk its liquid instances: a `liquidType`, an extent `bitmap` over 8×8 cells, `minHeightLevel` and `maxHeightLevel`, and 9×9 `height` and `depth` vertex data where heights vary. `terrainChunkPosition` gives the worldX and worldY of the chunk's high corner; chunks, bitmap rows and vertex rows run from the high corner, rows along worldX and columns along worldY, lowest bit first. An empty bitmap covers the whole chunk, and heights that are all 0 mean a flat surface at `minHeightLevel`. A liquid cell covers exactly one fine cell.
- **Deep water** is each chunk's `deep` mask, one bit per cell. A liquid chunk without an attribute block, which the exporter writes as the number 0, is deep throughout, so deep water is all the open ocean beyond an edge, not a line. The bits mark fatigue: off Westfall the bar started and refilled within half a second of the compiled edge (checked in game). Map 2991 has none.
- **Water or hazard.** A liquid type whose `LiquidType` name contains `Magma` or `Lava`, or that has a `SpellID`, is a blocking hazard; every other type is water. No other column tells them apart: lava, the Un'Goro tar pits and Felwood's fel liquids share their sound bank and material, yet the last two are harmless. The only row with a spell is Naxxramas slime, and terrain holds no slime. The compiler prints each type a map uses with its class, so a new type shows in the build log.
- **WMO liquids** come in a `<wmo>_set<sets>.liquid.json` beside each WMO that has any (see [EXPORTED_ASSETS.md](EXPORTED_ASSETS.md#wmo-liquid-json-liquidjson)): per group a `LiquidType` ID and a grid of tiles with corner heights in the WMO's own frame, placed with the WMO. They hold Stormwind's canals, the Undercity's slime, Ironforge's and Blackrock's magma and the water of caves and dungeons. They are classed by the same rule as terrain liquid; `WMO Slime` has no spell, so it is water. They have no deep mask, so they are never deep. The only terrain lava on Azeroth is in tiles 33_44, 33_46, 34_46 and 35_47.

### Water in the Data

- **Swim floor.** Water at least 1.52 yd deep becomes a floor at the height of a swimmer's feet, the surface minus the swim depth, and replaces the bed. It meets the bed exactly where swimming starts, so the step, headroom and radius rules hold for a swimmer unchanged, and open water needs no layer. Floors between the bed and the surface are dropped, since water is one flat surface that runs through any building it reaches; those more than a step below the bed, such as a cave under a lake, stay. Where the liquid data leaves a cell out, it holds no water.
- **WMO liquid** applies the same rules to the floor under it, its bed. Over the terrain, with no walkable collision more than a step above the terrain below its surface, it joins the terrain's liquid, and the higher surface wins where both cover a sample. Over a floor of placed collision, the bed is the highest walkable floor under the surface: deep enough water adds a swim floor there as a layer piece, and floors from a step below the bed up to the swimmer, or up to a hazard's surface, are dropped. A piece is swum when most of its samples are on such a swim floor, on a tie too. A swim floor alone does not make its column count as collision, so open water still seeds the reachable ground.
- **Classes.** A triangle takes the class most of its walkable samples have. A block of cells wholly of one water class merges whatever its bed.
- **Gaps and hazards.** Samples where water ends more than step height above its neighbor, as at a waterfall, are masked out, as are samples under a hazard.
- **Entrances** of the cluster graph join only border portals with the same classes on both sides. Edges are searched at run-to-swim ratios of 0.75, 1.48 and 3.0 and deep water penalties of 1.5, 4 and 10.
- **Steep shores trap swimmers.** A shore triangle that is steep and partly dry stays steep: a route can [slide](#slides) into the water there but not climb out. Of 400 random pairs from water to ground 10 to 60 yd away, 22 on map 2991 and 53 on Azeroth had a way in and none out. Most of those shores really are too steep; about a third are low enough to jump out, which waits for [Jumps and Drops](#jumps-and-drops).
- **Diving is not modeled.** Water whose surface is blocked by collision is closed, although about four fifths of it leaves room to swim under.

Routes that swim take 0.5 to 1.0% longer than the best one in the mean, and 13% at most, against the flat portal search on map 2991.

### Straightened Lengths

A path between portal midpoints zigzags, by 4% over open water and 7% over broken ground, so the search once preferred the slower of two routes. The compiler therefore straightens the path of every entrance pair with the same two passes and tests as the runtime's smoothing, and stores the length of the result. It does not [pull corners tight](PATH_SEARCH.md#smoothing-and-verification) as the runtime does afterward, so the stored length can exceed the finished route slightly. The compiler's segment test repeats the runtime's `IsSegmentWalkable` operation for operation, with its constants and its tile size, so the two agree even on a segment that grazes a sample line, a diagonal or a leaf boundary: a laxer test stored lines that the runtime refuses, and routes curled. The compiler also places portal crossings as the runtime does, and walks a step between two crossings that a straight segment cannot over the samples of its leaf, as route assembly does, so the stored length includes the detour. Straightening never cuts across a [slide](PATH_SEARCH.md#slides): its mouth and landing stay, so a path that takes a slide reaches its mouth, where the runtime starts it, and is priced as the slide it takes; a walk straight to the landing is a different path. Stored points lie on the half-sample grid, so a straightened segment often runs exactly through a sample corner or along a sample line, where rounding alone decides which side sample a walk checks, and the game's rounding may differ from the compiler's: the compiler finds such ties exactly, in integers on that grid, and keeps a segment only if it passes whichever way each tie breaks.

Edges are dropped when a route through another entrance is at most 1 yd plus 1% longer. Over 257 random routes that leaves a mean excess time of 0.26%; 2 yd plus 3% left 0.52% for a third less data, and 0.5 yd plus 0.5% left 0.22% for a quarter more.

Not solved: smoothing drops waypoints and pulls corners toward a shorter route, but never bends a straight segment, so a route may still clip water that a small bend would avoid. From Light's Hope Chapel to the Thandol Span it swims 30 yd near worldX 1006, worldY −2889, and no penalty up to 30% changes that. Moving the points where a route enters and leaves water is the next step.

### Lava and Slime

Lava is compiled as blocking. Making it a choice per query would cost nothing in the triangle codes, but the cluster graph is computed under one assumption: it would need a second set of edges and hub masks for the clusters that hold lava. Worth it only if few clusters do.

## Jumps and Drops

Players can jump over low, thin obstacles such as fences, jump up ledges and oversized stairs that are too high to walk up, and drop down from any height, taking fall damage past some height. Drops down steep terrain are done, as [slides](#slides). A route that uses these is shorter, and without them some places are unreachable on the data even though players reach them easily.

The rules are in [PLAYER_MOVEMENT.md](PLAYER_MOVEMENT.md#rules), with the measured and reference values for jump height, reach and fall damage. What the implementation can build on:

- **The search already handles one-way falls:** a drop off a ledge can be stored as a slide is, with its height, and falls under the same limit; a jumpable obstacle could be a cell class that a segment may cross only if its length through such cells fits in a jump.
- **The heightfield holds the heights these rules need:** obstacle tops above the floors on either side, and the difference between neighboring floors. Tiles store no heights, so the compiler has to derive the links.
- **Jumps and drops should cost more time** than walking the same distance, so that routes do not use them for trivial gains.
- **Route consumers may want jump and drop waypoints marked,** so that a guide can tell the player to jump.

Jumps that rely on movement exploits, such as climbing steep slopes by repeated jumping, are out of scope. Values still to measure are listed in [PLAYER_MOVEMENT.md](PLAYER_MOVEMENT.md#still-to-measure).

## Step 3: Off-Mesh Links

Flight paths need the `TaxiNodes`, `TaxiPath` and `TaxiPathNode` DB2 tables, which the [export](EXPORTED_ASSETS.md#re-exporting-the-source-data) includes but the compiler does not read yet.

Each flight master becomes a link between the leaves at its position, with an edge per `TaxiPath` route. Flight time is not stored in the data and speed varies along a flight; a model fitted from logged flights, for example a fixed takeoff and landing overhead plus the flown length from `TaxiPathNode` over a cruise speed, or a cost per path segment if speed follows segment length, may avoid measuring every route. Which flight paths a character knows is only visible in game while the flight map is open, so the runtime needs the caller or a recorder to supply the usable nodes. Faction comes from the node data.

Links can make a route cheaper than the straight line, which breaks the current heuristic. Landmark distances computed offline over the graph with every possible link stay admissible for any subset of links. The hearthstone's destination depends on the character's bind point, so it needs its own bound.

## Backlog

- **Cell view in game**: a debug command that draws the cells around the player on the world map, colored by kind (ground, water, absent, layer) and the slides, so a wrong route can be checked on the spot. It has to stay limited to a small area, since a zone holds far too many cells to draw.
- **Path editor in game**: create paths on the world map and edit their waypoints freely. Such a path keeps the stops the user placed, and only the legs whose stops change are routed again. `snapRadius` and the waypoint functions are meant for it.

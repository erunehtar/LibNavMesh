# World Features

How the compiled data models the parts of the world beyond bare terrain: placed objects and their floors, water, and what is still planned, with the decisions behind each. The byte layouts are in [NAVMESH_COMPILER.md](NAVMESH_COMPILER.md#current-tile-schema), the search in [PATH_SEARCH.md](PATH_SEARCH.md), the terms in the [glossary](GLOSSARY.md). Measurements of earlier stages are in the Git history of this file.

## Order

1. **Walkable surfaces**: done.
2. **Costs in time, and liquids**: done.
3. **[Travel links](#step-3-travel-links)**: flight links and transport links are done; teleport links and the hearthstone link are planned.

[Jumps and drops](#jumps-and-drops) are not numbered: they build on steps 1 and 2 and come after step 3.

Correctness comes first and search speed is tuned afterward. Every change is measured before and after on the four axes of [AGENTS.md](../AGENTS.md#performance-measurements), with the disk and memory cost recorded in the [field budget](NAVMESH_COMPILER.md#field-budget). Agents do not bump the schema, LibStub or TOC versions; nothing has been released, so the format changes in place at schema version 1 and the user decides when that ends.

## Step 1: Walkable Surfaces

The compiler builds a column heightfield per tile: terrain and every placed object's collision, M2, WMO and WMO doodad alike, are rasterized onto a 0.26 yd raster, 16 samples per cell side, and each sample keeps the heights at which a player can stand. It replaced a first version that carved whole terrain triangles out wherever an object blocked them, which cut corners or closed gaps, turned bridges into obstacles, and could connect nothing that terrain alone did not. The compiler has its own heightfield rather than using Recast, so that the output keeps the runtime's grid form.

Rules:

- **A floor is walkable** when its surface slopes under 50°, it has the player's height of headroom up to the next surface, and no collision within the player's radius reaches into the band from step height to player height above it. The radius test is exact per sample rather than an erosion of the raster, which would move walls by up to a sample. A player can stand at a ledge, so drops block nothing. The values are in [PLAYER_MOVEMENT.md](PLAYER_MOVEMENT.md).
- **Routes keep clear where there is room.** Floors within twice the player's radius of collision, or at a ledge of a placed object, are dropped unless the floors around them need them to connect (see [Clearance](#clearance)).
- **Terrain is a surface, not a solid,** so a cave or a buried interior under it keeps its headroom. Overlapping collision merges, so a rock embedded in the ground replaces the ground with its own top. Terrain counts as collision only for floors away from terrain level, such as a deck against a hillside.
- **A merged floor lies at its highest walkable surface,** and is hidden only when the collision merged with it rises more than step height above that. So a steep edge does not hide the deck or tread it borders, and does not lift it either. Recast puts the floor at the merged top instead, which let routes climb steep sides sample by sample, each within step height of the last.
- **Floors join within step height.** A floor within step height of the terrain is ground, and the terrain triangles' codes govern its slopes. Every other floor belongs to a layer piece, the part of a floor inside one cell, which is walkable by its own slope. So does ground that a triangle cannot hold, as below.
- **Walls are exact.** A cell that objects only partly block stores which of its 256 samples a player can stand on. Coarser masks were rejected: on Azeroth, 8×8 masks would have blocked 26% more samples and 4×4 masks 76% more.
- **The graph holds real paths only.** A ground triangle is one node, reached only through its largest walkable piece. Objects can cut a triangle into several pieces, and a way can lead through a small one, such as a ledge beside a wall. A smaller piece that a route needs therefore becomes a layer piece with links of its own, joined with those of the cell's other triangles it touches, if they have the same movement class. Ground on a triangle too steep to stand on is left out, but a floor covering part of one counts as such a piece (see [Buried Cliffs](#buried-cliffs)).
- **Pieces no route needs are dropped.** Most smaller pieces are scraps of a few samples that lead nowhere or double another way, and each costs data. One is dropped when its neighbors all connect without it in at most 6 more steps from node to node, the smallest first. Its samples go back to the ground mask: a route can cross them but not start there, so such an endpoint snaps. Pieces on a tile border stay, as they may lead into the next tile, and so do those that would change which piece of a triangle is the largest. On Azeroth this drops 215,078 of 270,047 pieces.

On Azeroth 96.5% of samples hold one floor, and 406 of 736 tiles hold a column with more, up to 19 in Karazhan; on Kalimdor up to 13, on map 2991 up to 12.

### Clearance

The shortest route touches every corner it turns, and at exactly the player's radius a player who follows it by hand catches on trees, fences and poles. The compiler therefore keeps a route's center 0.69 yd, twice the player's radius, from collision wherever there is room. A larger player radius would do the same in the open but would also close real doorways and gaps, down to 0.69 yd wide; the clearance closes none. It is not a preference of the search, which still takes a narrow passage when the shortest way leads through one.

- **Peeling.** The floors without full clearance are removed from the outside in, each only if its neighbors stay connected without it. A narrow passage is thus left as a line of samples, and gets the floors beside it back. A floor more than 4 samples from any with full clearance stays, so narrow dead ends do too.
- **Steep collision counts from its foot.** A steep triangle that rises past step height within the clearance, or just beyond it, counts from where it leaves the floor, since a player bumps into the foot of a tree root before the part above step height. Low collision that a player steps onto does not count. Each triangle is judged alone, so a foot made of several short triangles is not recognized.
- **Ledges.** A floor of a placed object beside a drop is peeled in the same way, by one sample.
- **Steep terrain is left alone.** Nobody walks on it, and a [slide](PATH_SEARCH.md#slides) needs only the player's radius. The floors along its edge stay, because slides start and land there.
- **Tile borders are left alone,** so that tiles still join the same, and a route may pass closer to an object there.
- **Connections are checked in the encoding too.** Ground triangles open no side through the corner of a cell, so a line of samples can connect on the raster but not in the data. The compiler encodes each tile without and with the clearance, and where two triangles or pieces that connected no longer do within a few steps, the cells between them keep all their floors. That is about 15 cells per tile on Azeroth.

### Corner Contacts

Ground triangles open no side through the corner or the center of a cell, yet beside steep ground or an object, two of them may touch only there. Where nothing else connects the two within a cell's width, the touching sample becomes a [layer piece](NAVMESH_COMPILER.md#layerpieces), whose links can cross there. Both samples do when a link would otherwise leave the other's triangle to reach the crossing. Contacts within a tile are found before its slides are traced. Those across a tile border show only once the tiles are joined, so their tiles are encoded again, from the same cache as tiles with ground to cull. No slide starts or lands on such a sample.

### Unreachable Ground

The terrain runs on under placed models and whole cities, and much of a map is scenery no player reaches: mountain ranges, the ocean floor, roofs and the tops of walls. Open sky does not mark reachable ground, since players cannot fly and many unreachable places are open to the sky. The compiler keeps only the floors a player can reach. It starts from places known to be reachable and follows the moves the runtime allows:

- **Flight points seed reachability.** Each flight master's flight point, a `TaxiNodes` row with the Alliance or Horde bit in `Flags`, seeds the walkable floor nearest to it in its column, within step height. Every one lies within 0.61 yd of a floor, and the compiler reports any that has none. Nodes without either bit are transport markers, quest-path waypoints and unused nodes, and some lie on unreachable ground (`Generic, World target` is on the terrain buried under Stormwind), so they do not seed. A map without flight masters, such as map 2991 or an instance, is seeded by open ground instead: the ground of a column without collision at any height.
- **Walking joins floors both ways** within step height, inside tiles and across their seams. Steep terrain, 50° or more, joins nothing: nobody walks on it. It stays unless it touches only dropped ground, such as steep terrain sealed under a ramp, where a bare steep sample would keep the ramp from covering a [buried cliff](#buried-cliffs) and cut the ramp off from the ground above.
- **Slides lead one way,** from the floors at a stored [slide](#slides)'s mouth to those where it lands, whatever fall limit a query uses.
- **[Travel links](#step-3-travel-links) are not modeled yet**, so ground that only a travel link reaches is dropped. The top of Teldrassil, reached only by the portal from Rut'theran Village, is dropped for now.
- **Everything the flood misses is dropped,** ground and layer pieces alike. Interiors reached through doors or stairs, such as Karazhan and the Undercity, stay. The terrain buried under city streets is dropped.

Compared with seeding from open sky, this drops about 9.3 million yd² more on Azeroth and 14.0 million on Kalimdor, two thirds of it in regions under 10,000 yd². The large regions were checked in game: on Azeroth the ocean, Gilneas, the range between Tirisfal and Silverpine and other mountain ranges; on Kalimdor the land around Razorfen Kraul, the range between Orgrimmar and Azshara, the Azshara bowl and other mountains. All of them are unreachable.

A roofed pocket that a player could only drop into is dropped too, since no walk leads out. With `--report`, the compiler counts those beside a kept floor with room to fall: 17,692 on Azeroth, 33,906 on Kalimdor, 798 on map 2991. Routes into them wait for [Jumps and Drops](#jumps-and-drops).

### Slides

Ground of 50 degrees or more cannot be walked in any direction. A player who steps onto it [slides](PLAYER_MOVEMENT.md#sliding) down the steepest line, without control, and the whole way is one fall. The search once walked down and across such ground as if it were gentle, so routes led over deadly cliffs. Now steep ground is absent from the data, and the useful ways down it are stored as one-way slides with the height of the fall. The data keeps every fall a player can survive, and each query chooses its limit.

- **Tracing.** From every edge where gentle ground meets a steep triangle that falls away from it, the compiler follows the steepest line down the terrain, in steps of 0.05 yd, to the first gentle ground. It does so from five points along the edge, since a player does not leave it at an exact spot, and keeps the slide only if all five land within 5 yd of the middle one. The largest of the five drops counts.
- **Refused** are slides that drop 82 yd or more, which nobody survives, that meet an obstacle or a hole in the terrain, or that get stuck in a steep pit.
- **Choosing.** Most edges of a cliff lead to the same place, so a slide is kept only when every other way from its mouth to its landing, over ground and the slides already kept, is longer than 1.25 times its length plus 10 yd. Lower falls are kept first, so a slide is never dropped in favor of a way that needs a higher fall. A slide that is the only way down always stays.
- **Not covered:** slides that start from a layer piece, such as a bridge over a cliff, and slides down the steep sides of placed objects. Only a few were found at layer pieces. Nor can a slide land on a layer piece, so one that ends on a floor covering part of a steep triangle counts as meeting an obstacle.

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
- **Gentle:** the plane fitted to the floor's heights is under the slope limit.
- **Even:** no sample's floor is more than step height from a walkable neighboring sample's, within the tile.

This recodes 800 triangles on Azeroth, 583 on Kalimdor and 28 on map 2991.

Where a floor covers only part of a steep triangle, as at the end of a bridge or the side of a staircase, the triangle stays steep and its covered samples become [layer pieces](GLOSSARY.md#walkable-surfaces) with links of their own where a route needs them (5,603 such triangles on Azeroth, 10,716 on Kalimdor and 472 on map 2991). They need no slope test: only collision under the slope limit raises a floor above the terrain, so a sample whose floor lies above it is walkable whatever the terrain's slope. The bare samples stay closed, and only [slides](#slides) cross them. Found at the end of the Redridge bridge near worldX −9473, worldY −2968, where the terrain drops at about 63° under the level deck.

Not solved: a triangle that is covered whole by a floor that is not gentle or even, or has too few samples to tell, stays closed (1,346 on Azeroth, 662 on Kalimdor and 32 on map 2991).

### Known Places

Places to check after a change to the surfaces:

- **Blackrock Mountain.** The ramp into the mountain (WMO `md_cavetunnel01`) is, at worldX −7952.6, worldY −1139.6, 8.3 yd above the terrain sealed under it. The ramp joins the terrain at its foot, near −7959.9, −1157.7.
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

## Step 3: Travel Links

Travel links do not enter the cluster graph. A query that can use some builds a small graph of its own over the walking search, described under [Search](#travel-link-search), so the cluster graph, its landmarks and its heuristic stay those of walking, and a query without travel links costs what it did.

### Flight Links

Each `TaxiPath` row between two flight points of a map is a flight link.

- **Flight time** is the straight-line length through the route's `TaxiPathNode` points at 30 yd/s, without a fixed part for takeoff and landing. Timed in game, Lakeshire to Darkshire took 60.8 s against 60.4 s from its length, and Darkshire to Sentinel Hill 93.3 s against 93.1 s, and Ironforge to Thelsamar 101.5 s against 101.2 s. The excess does not grow with the length, so it is likely a delay at landing, and is left out. No flight on Kalimdor has been timed; Mount Hyjal's may be faster.
- **Connected flights** are flown as one, without landing between them. No row of the taxi tables holds such a route; the game seems to join the points of its flights and, at some flight points, to leave out those around the one in the middle. Timed in game, Sentinel Hill to Ironforge circled at Stormwind's gate and took 325.4 s, 14.6 s less than its two flights together, and Thelsamar to Stormwind passed in front of Ironforge's gate and took 278.6 s, 40.6 s less. The saving seems to belong to the flight point in the middle: large at Stormwind, Ironforge and the Undercity, none at most others, though this rests on timers of unknown origin. No rule tried on the route points gives it everywhere, neither a fixed number of points left out, nor a distance from the flight point, nor joining where the two routes come close. So the times are added up, which makes a flight through those cities seem 15 to 75 s slow.
- **The caller chooses the flights.** Which flight points a character knows is only visible in game while the flight map is open, so the caller passes them with every query: `options.flightPoints = { [nodeID] = true }`, by `TaxiNodes` ID, the `nodeID` that the game's taxi API returns. A flight is used only when both its ends are in the table. Without the table, or with an empty one, a route uses no flights; unknown IDs are ignored. The library reads the table when the search starts and neither records nor saves it.
- **No rules of its own.** No flight joins opposing factions, so the library checks no faction, and it checks no class either. The druids' flights out of Moonglade leave from nodes of their own, 62 to Rut'theran Village and 63 to Thunder Bluff, and are sometimes a druid's only way out, so a caller adds the node when the player is a druid. The Eastern Plaguelands towers, 84 to 87, are likewise up to the caller. These nodes have a `CharacterBitNumber` of 0, so the game may not report them as known (not checked in game).
- **Cost** is the flight time alone. Players often prefer a flight to a shorter walk, so nothing is added to discourage one.
- **Left out:** the four flights to and from Alterac Valley, which cross maps, and the second of two identical rows from Plaguewood Tower to Northpass Tower.

**Data.** One generated file per map, [`travel_links.lua`](NAVMESH_COMPILER.md#travel-links), since no flight joins the two continents: per flight point its ID, position, floor and landmark times; per flight its two IDs and its length, so that the speed stays a constant of the library; and the walking time between every two flight points, as a lower bound. Azeroth has 131 flights between 34 flight points and Kalimdor 160 between 37.

**Route.** Waypoints stay a flat list. The waypoint at the boarding point has `travelLink = { type = "flight", from = nodeID, to = nodeID }`, and the next waypoint is the arrival point. The map shows a flight as a straight line in a color of its own, since its real curve would need the route's points in memory. Flights taken one after another become one travel link, from the first flight point to the last, since the game flies them as one.

### Travel Link Search

The nodes of the small graph are the origin, the destination and the ends of the usable travel links, on every map that a transport may lead to; without transports, only on the map of the query. Its edges are the travel links, whose times are known, and the walks between nodes, which start as lower bounds: from [landmarks](PATH_SEARCH.md#landmarks) and the straight line for a walk from the origin or to the destination, and from the stored times between flight points, scaled to the query's speeds as landmark times are.

1. Find the fastest route through the small graph.
2. If one of its walks is still a lower bound, run the cluster search for that walk, put its cost in the graph and go back to 1. A walk without a route is removed.
3. Otherwise the route is the fastest: every other was slower even by its lower bounds. Only its walks are then refined and smoothed.

A landmark bound holds only for a walk that leaves its cluster, so two nodes in one cluster use the straight line. Endpoints with other floors under them use it too.

A walk leads to a travel link or to the destination, never to another walk. Two walks are no faster than the one between their ends, but by the rounding of costs could seem so, and the route would then pass a flight point for no reason.

The walks of a query on one map share a search context, and each endpoint is located and flooded once. Walks to and from a flight point on a layer piece start on its stored floor.

**Walks that do not exist** are ruled out by the [hubs](PATH_SEARCH.md#reachability-hubs) where possible: a walk between two clusters leaves by an entrance that reaches every hub the arrival entrance reaches, and every hub that reaches the first reaches the second. The search looks for such a pair among the entrances around both ends, or, at an end already flooded, only those its flood reached. It checks every walk of a route this way before it searches any of them, so a walk that does not exist needs no flood at its flight point, the largest cost of a walk that fails, and wastes no search of the route's other walks. Once it rules out a walk from the origin or to the destination, it checks all the others at that end too: ruling out one per solving of the small graph made the solving the largest cost of a query without a route.

Checked on the desktop with 64 random long queries per map, each with half or all of one faction's flight points, at 7 and at 14 yd/s:

- **Correctness:** every fourth query was also searched with every walk exact, and gave the same time. No walk was faster than its lower bound, no walk that the hubs ruled out exists, and no route was slower than walking by more than 0.5 s.
- **Walking searches:** 2 in the median, at most 4 for 90% of the queries with a route, and at most 12. A short query, about 265 yd, needed only the plain walking search.
- **Work:** over the queries with a route, 29 to 51% fewer Lua instructions in total than without flights, as two short walks often replace one long one. Single long queries took up to 2.6 times as many.
- **No route:** the hubs rule out most walks. The no-route [benchmark route](PATH_SEARCH_OPTIMIZATION.md#benchmark-routes) with every flight point runs no walking search, for 1.2 times the instructions of the walking query that fails, and 1.5 to 1.6 times with the transports of a faction, where ruling out one walk per solving took 1.9 and 5.5 to 6.3 times. Over 96 long queries per map, one without a route takes at most 2.8 M instructions, instead of 23.6 M.

**Thunder Bluff** can be reached only by flight, since its lifts are not modeled. Its flight point accordingly has no stored walk to it, which accounts for every missing pair in `walkTimes`.

Teleport and hearthstone links fit the same graph as more edges.

### Transport Links

Boats, zeppelins and skyboats run in loops between docks. Their routes are in the same tables as flights: a route is a list of `TaxiPathNode` points, some of which change maps, and the vehicle stops at the points with a `Delay`, for that many seconds.

- **Travel time** is the length of the curve through the route's points from one stop to the next, at 30 yd/s, plus 30 s for speeding up after one stop and slowing down before the next. The first and last points of the route, and the two on either side of a map change, only shape the curve. The table holds no speeds or times, so these rules come from trips timed in game, from departure to docking: Zephras Isle to Mulgore took 154.8 s against 155.9 s by the rules, the way back 102 s against 103.3 s, and Ratchet to Booty Bay 107.2 s against 106.9 s. The vehicle keeps moving behind the loading screen, so its length does not count.
- **Waiting** adds half of the loop's time, the average for a player who arrives at a random moment, since the library cannot know where the vehicle is. The wait for one trip can be anything from none to the whole loop.
- **Staying aboard** past a stop adds the ride and the stop's delay, but no second wait. So every two stops of a route are joined by a link of their own.
- **The caller names the faction:** `options.faction` is `"Alliance"` or `"Horde"`, the value that `UnitFactionGroup("player")` returns, and allows the transports of that faction and the neutral ones. Without it, a route uses none. Unlike flight points, transports need no discovery, so there is nothing else to choose.
- **Which routes run, and for whom,** is in no client table, so the library lists it by `TaxiPath` ID. Everything else comes from the client tables.

| `TaxiPath` | Stops | Faction |
| --- | --- | --- |
| 292 | Menethil Harbor, Theramore | Alliance |
| 293 | Rut'theran Village, Auberdine | Alliance |
| 303 | Feathermoon Stronghold, Forgotten Coast | Alliance |
| 11167 | Menethil Harbor, Southshore, Auberdine, in this order | Alliance |
| 11398 | Dalaran, Zephras Isle | Alliance |
| 11616 | Auberdine, Stormwind | Alliance |
| 285 | Orgrimmar, Grom'gol | Horde |
| 301 | Undercity, Grom'gol | Horde |
| 302 | Orgrimmar, Undercity | Horde |
| 11457 | Skywatcher Plateau, Zephras Isle | Horde |
| 241 | Ratchet, Booty Bay | Neutral |
| 11391 | Steamwheedle Port, Powderfuse Port | Neutral |

Path 295, from Menethil Harbor to Auberdine, is not in service, and path 436, at Naxxramas, has a single stop.

- **Boarding points.** A stop is the position of the vehicle. Players board from a dock or platform beside it, level with its deck, so boarding never needs a jump. The compiler takes the nearest place a walk reaches, at most 20 yd away, on a floor from 20 yd below the vehicle's position to 8 yd above it, and never the water: docks lie about 6 yd above the position of a boat, up to 4 yd above that of a skyboat, and about 18 yd below that of a zeppelin.
- **Between maps.** Origin and destination may be on different maps when a transport joins them. Each walk stays on its own map.
- **Display.** A transport between Azeroth and Kalimdor is drawn as a straight line on a map that shows both, like a flight. Zephras Isle has no known place on the world map, so a route there is drawn up to one dock and from the other.

The Deeprun Tram and elevators are not modeled.

### Teleport Links

Teleport links come later, because the client tables give only their entrance. An `AreaTrigger` row holds the position and size of the area that teleports, but no destination: its `AreaTriggerActionSetID` leads to a table with only an ID and flags. Every table that could be exported was searched for the two triggers of the portal between Rut'theran Village (542) and Darnassus (527), and none links a trigger to its exit or marks it as a teleport; the `Waypoint` tables, which might have, are empty. The hotfix cache has nothing either. Search again only if the game build changes. The exits would have to be recorded in game.

## Backlog

- **Cell view in game**: a debug command that draws the cells around the player on the world map, colored by kind (ground, water, absent, layer) and the slides, so a wrong route can be checked on the spot. It has to stay limited to a small area, since a zone holds far too many cells to draw.
- **Path editor in game**: create paths on the world map and edit their waypoints freely. Such a path keeps the stops the user placed, and only the legs whose stops change are routed again. `snapRadius` and the waypoint functions are meant for it.

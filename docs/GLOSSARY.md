# Navigation Glossary

Terms used by the navmesh compiler, the generated tile data and the path search. Exported asset terms (ADT, WMO, doodad, …) are in the [exported assets](EXPORTED_ASSETS.md#asset-terms). Sizes are for one tile unless stated otherwise.

## Terrain and Tiles

- **Map**: one world coordinate space with its own map ID, such as Azeroth or Kalimdor. A route leads to another map only by a transport link.
- **Tile**: a 533⅓ by 533⅓ yd square of a map, compiled from one exported ADT terrain file and named by its `tileY_tileX` position. The tile index is `tileY * 64 + tileX`.
- **Seam**: the shared border between two neighboring tiles. Tile origins lie exactly on the tile grid; the search tolerates only a gap or overlap from rounding there.
- **Grid**: the 257 by 257 terrain sample positions of a tile, 533⅓/256 yd (about 2.08 yd, the grid step) apart. Heights exist at these points in the export, but are used only by the compiler.
- **Cell**: a square of 2 by 2 grid steps (about 4.17 yd); a tile has 128 by 128 cells. Its two diagonals split it into four triangles that meet at its center.
- **Triangle type**: which of a cell's four triangles is meant, 0 to 3, one per cell side.
- **Canonical triangle ID**: a triangle's number within its tile, `type * 16,384 + cellZ * 128 + cellX`, from 0 to 65,535. Each ID is a triangle slot, whether or not terrain is there.
- **Absent triangle**: a slot with no usable terrain, such as a terrain hole, a triangle missing a height, or a carved triangle. It cannot be entered from the ground.
- **Raster sample**: one point of the compiler's 0.26 yd raster, 16 by 16 per cell. Where objects stand, walkability is decided and stored per sample.
- **Floor**: a height at one raster sample where a player can stand, on the terrain, an object or the water. A sample can have several, one above the other.
- **Terrain level**: within the step height of the terrain, or of the swim floor where the player swims. A floor there counts as ground.
- **Carved triangle**: a terrain triangle the compiler codes absent because it has no walkable sample, as under a wall or in ground sealed inside a model.
- **Headroom band**: the heights above a floor, from the step height up to the player's height, where collision within the player's radius blocks a player standing there. Collision below the band can be stepped on; collision above it is walked under.
- **Blocked sample**: a raster sample with terrain but no walkable floor at terrain level.
- **Steep triangle**: a triangle sloped 50 degrees or more, unless the gentle floor of a placed object covers it whole. Nobody can stand on it, so the data codes it absent, and a route goes down it only by a [slide](#search-graph).
- **Walkable triangle**: a present triangle that is not steep, or whose steep terrain is covered by a gentle floor; every direction is allowed.

## Adaptive Layout

- **Fine cell**: a cell kept at full resolution, so each of its four triangles has its own code. Fine cells are where terrain is steep, borderline or incomplete, where water and ground mix, and where a cell has a ground mask, layer pieces, links or a carved triangle.
- **Merged leaf** or **merged cell**: an aligned square of 2, 4, … 128 cells per side collapsed into one big cell with the same four-triangle layout. The compiler merges only where every triangle inside is present and not steep, or wholly of one water class, so a merged leaf is always walkable ground, swum water or deep water.
- **Level**: the size of a merged cell, 1 to 7, for 2 to 128 cells per side.
- **Leaf**: one triangle of the adaptive layout, either a fine triangle or one of the four triangles of a merged cell. Leaves are the areas the search moves through; each has three sides.
- **Leaf key**: a number naming one leaf on a map, `tile index * 65,536 + canonical triangle ID` of the leaf's origin (lowest) cell.
- **Group**: an aligned 2 by 2 block of cells, the unit of the cell map. A group is either inside one merged leaf or made of four fine cells.
- **Cell map**: the tile field `cellMap`, one 2-byte entry per group (4,096 entries). It tells, for any cell, either the level and class (ground, swum or deep water) of the merged leaf covering it, or where its fine group's triangle codes are stored, or that the whole group is absent.
- **Fine record**: 4 bytes in the tile field `fineTriangles` holding the sixteen triangle codes of one fine group; only groups with at least one present triangle get one.
- **Triangle code**: the 2-bit value of a fine triangle: 0 absent or steep, 1 walkable, 2 swum water, 3 deep water.

## Walkable Surfaces

- **Masked cell**: a fine cell that objects only partly block. Its ground mask holds one bit per raster sample, set where a player can stand at terrain level, other than on layer pieces.
- **Layer piece**: the connected floors away from terrain level within one cell, such as a piece of a bridge deck, ground that a route needs but that is cut off from the largest walkable piece of its triangle or touches other ground only at the corner of a cell, or a floor covering part of a steep triangle. Each has its own mask and is a leaf of its own.
- **Layer link**: a stored connection between a layer piece and a neighboring piece or ground triangle, with the sample where the search crosses it.
- **Link gap**: a pair of neighboring samples where two linked surfaces are a step too high apart, so that a segment cannot step across there.
- **Unreachable ground**: ground and layer pieces that no walk or slide from a flight point reaches, such as terrain buried under a city, mountain ranges and the ocean floor. The compiler drops it.
- **Swim floor**: the height of a swimmer's feet, the water's surface minus the swim depth. It replaces the bed as the ground of water deep enough to swim in.
- **Deep water**: water where the player fatigues, as the client's data marks it.

## Search Graph

- **Portal**: the shared edge between two adjacent leaves, or a layer link. The search uses a portal's midpoint; the route crosses it where route assembly chooses. When the leaves differ in size, the portal is the smaller leaf's whole side. The search moves from portal to portal, crossing one leaf at a time in a straight line.
- **Portal key**: a number naming a portal, `owner leaf key * 4 + side`, where the owner is the leaf whose whole side the portal is and the side is 1 to 3. Link portals have keys of their own from 2^30, and slides from 2^31.
- **Portal graph**: all portals of a map, connected through the leaves they border. It is not stored; the search discovers it from the cell map as it goes.
- **Slide**: a one-way move down steep ground, from its **mouth**, on the gentle ground above, to its **landing**, on the first gentle ground below. It stores its **drop**, the height of the fall, and a query takes it only when the drop is less than its fall limit. Because a slide has no way back, reachability is directional: A may reach B while B cannot reach A.
- **Fall tier**: one of the fall limits the cluster graph is built for, 13, 30, 65 and 82 yd. A slide belongs to the lowest tier above its drop.

## Travel Links

The search uses flight and transport links; the others are planned. See [WORLD_FEATURES.md](WORLD_FEATURES.md#step-3-travel-links). Jumps, drops and slides are movement, not travel links.

- **Travel link**: a stored connection between two places that the player crosses by some means other than moving over the ground or water. Not to be confused with a [layer link](#walkable-surfaces), which joins walkable surfaces.
- **Flight link**: a travel link from one flight master to another.
- **Transport link**: a travel link by boat, zeppelin or skyboat, between two **stops** of its loop.
- **Teleport link**: a travel link through an in-game portal. "Portal" alone always means the [search graph's](#search-graph).
- **Hearthstone link**: a travel link from anywhere to the character's bind point.
- **Boarding point** and **arrival point**: where the player takes a travel link, and where it leaves them.

## Hierarchy

- **Cluster**: a square of 32 by 32 fine cells (about 133 yd), 16 per tile. Every leaf belongs to the cluster containing its origin cell.
- **Entrance**: a group of neighboring portals on one cluster border, up to 60 yd long, represented by its first portal (the representative); a portal joins only if it and the representative can reach each other by a short path on both sides of the border. Entrances are the nodes of the abstract graph, and each one links the two clusters on either side of its border.
- **Edge**: a precomputed directed path from one entrance of a cluster to another entrance of the same cluster, stored as its straightened length in eighths of a yard, or a length per movement class where the cluster holds both ground and water. It belongs to the fall tier of the highest fall on it. An edge is omitted when going through a third entrance is barely longer.
- **Cluster graph** or **abstract graph**: all entrances and edges of a map. Stored per tile in the `clusterGraph` field; it lets a long route be planned over a few thousand entrances instead of millions of portals.
- **Hub**: one of the 16 largest groups of entrances on a map that can all reach each other (a strongly connected group), typically a big open region.
- **Hub mask**: two 16-bit masks per entrance and fall tier, listing the hubs it can reach and the hubs that can reach it. If the origin reaches a hub that reaches the destination, a route is certain before any search.
- **Landmark**: one of up to 8 entrances per map whose travel times from and to every other entrance are stored, in the `landmarkTimes` field. They bound the time from any entrance to the destination, which keeps the abstract search from exploring the wrong way.
- **Training route**: a random route the compiler judges landmark candidates on, by how many expansions each would save.

## Query Phases

- **Endpoint location**: finding the leaf under the origin and the destination.
- **Endpoint snap**: moving an endpoint that lies on no floor to the nearest walkable ground or layer piece within the snap radius, so a route can start inside a tree or a wall.
- **Endpoint flood**: a portal search inside the origin's cluster (forward) and the destination's cluster (backward) that connects each endpoint to the entrances it can use.
- **Abstract search**: A\* over the cluster graph from the origin's entrances to the destination's entrances.
- **Refinement**: turning each abstract hop into real portals, by a portal search limited to that hop's cluster.
- **Straight-line hop**: an abstract hop whose straight segment already passes the segment walk, so it needs no refinement.
- **Flat search**: A\* over the whole portal graph, used when a map has no cluster graph or a hop cannot be refined. It also serves to check the cluster search.
- **Segment walk**: the exact test of whether a straight segment is walkable: it follows the segment leaf by leaf and triangle by triangle and checks that each one can be walked.
- **Smoothing**: removing waypoints by replacing runs of them with longer straight segments that pass the segment walk.
- **Pulling tight**: moving the corners that smoothing leaves to where the route is shortest, and splitting or dropping them where that helps.
- **Verification**: a final segment walk over every segment of the returned route; a failure makes the query return `NO_PATH`.

## Generated Data

- **Data source**: the client product and build the data was compiled from. Every tile names it, and the first tile registered fixes it for the session, so tiles from another build are refused.
- **Schema version**: the version of the generated data format. The runtime rejects data of another version.
- **Map form** and **tile form**: the ways to run the compiler. The map form compiles a map's tiles with its cluster graph, and the tile form inspects one tile.

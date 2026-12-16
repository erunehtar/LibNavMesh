# World Features

Plan for compiling the parts of the world the navigation data does not yet model well: placed objects, surfaces above or below the terrain, liquids and off-mesh links. The compiler handles terrain and carves placed-object collision out of it (see [navmesh-compiler.md](navmesh-compiler.md)); this plan replaces that carving with walkable surfaces. Path-search optimization on the current data is paused: these features change the graph, its costs and the benchmark routes, and measurements made before them would not carry over (see [Phase Breakdown](path-search-optimization.md#phase-breakdown-2026-12-13)). Terms such as leaf, cell map, portal and cluster are defined in the [glossary](glossary.md).

## Order

Each step is implemented, validated and measured before the next one starts, and each can ship on its own:

1. **Walkable surfaces.** A column heightfield over the terrain and every placed object's collision, M2, WMO and doodad alike, keeps the surfaces a player can stand on and groups them into layers. It replaces the current carving of obstacles out of the terrain and the separate layered-surfaces step planned before: bridges, docks, ramps, building floors and interiors such as Ironforge and the Undercity become layers in the same pass that walls off obstacles. Schema change.
2. **Costs in time, and liquids.** The search cost changes from yards to seconds, and liquid surfaces get their own classes and movement costs. Schema change.
3. **Off-mesh links.** Flight paths first, then portals and the hearthstone. Needs an admissible heuristic that accounts for links, such as landmarks.

[Jumps and drops](#jumps-and-drops) are not a separate step: they build on the obstacle tops and ledge heights the step 1 heightfield produces, once it ships.

Every step extends fine-mesh validation and, where useful, the [benchmark routes](path-search-optimization.md#benchmark-routes), and records its measured disk and memory cost in the [field budget](navmesh-compiler.md#field-budget). As [AGENTS.md](../AGENTS.md#performance-measurements) requires, every change is measured before and after on all four axes: synchronous search speed on every benchmark route, search memory per query, initial memory footprint with all data loaded, and data size on disk; an axis that worsens says why. Agents do not bump the schema, LibStub or TOC versions; schema changes are prepared and the user decides the format and the bump.

## Inputs

The export already contains what steps 1 and 2 need; see [README.md](README.md) for the file formats:

- `adt_<Y>_<X>_ModelPlacementInformation.csv`: the M2 and WMO instances each tile places, with position, rotation and scale (431 of the 736 Azeroth tiles have one).
- `.phys.obj` collision meshes beside the model OBJs under `world/` (5,337 in the current snapshot). After the exporter fix, every Azeroth M2 placement has one; an empty one belongs exactly to the models whose metadata gives a zero collision sphere and box (bushes, plants, critters), and only two WMOs (8 placements) have none. Rule: no `.phys.obj` means no collision.
- `<wmo>_set<sets>_ModelPlacementInformation.csv`: the doodads of a WMO, which its own collision mesh excludes; only map 2991 and one Azeroth WMO have one in the current snapshot.
- The DB2 CSVs at the version root, from which the compiler reads the player's collision size.
- `liquid_<Y>_<X>.json`: per chunk, the liquid instances with their liquid type, extent bitmap, height levels and vertex data (step 2).

Step 3 needs data the export lacks: the `TaxiNodes`, `TaxiPath` and `TaxiPathNode` DB2 tables for flight paths.

## Step 1: Walkable Surfaces

### Why Carving Is Replaced

The current data (on main, compiled with `--obstacle-rule medial`) treats the terrain as the only surface and removes from it whole fine triangles, half of a 4.17 yd cell, wherever collision reaches into the headroom band above the ground (see [Carving](#carving-current-data)). That model fails in three ways:

- **Thin corners are cut or gaps closed.** A triangle is either kept or carved, so an object that only clips a triangle leaves its corner walkable: the end of a Goldshire fence near worldX −9474.5, worldY 167 is cut by about 1.25 yd. A stricter rule such as `any` closes real gaps instead (see [Narrow Gaps](#narrow-gaps)). No rule over whole triangles is right on both sides.
- **Surfaces become obstacles.** Collision is measured only against the terrain under it, so a bridge deck or ramp that passes through the headroom band is carved as an obstacle instead of walked on: the Burning Steppes lavabridge M2 near worldX −8507, worldY −2560, and the Blackrock Mountain ramp (WMO `md_cavetunnel01`) near worldX −7952, worldY −1139, which turns the stormwind-blackrock destination into an island.
- **Nothing can be added.** Carving only removes terrain, so it cannot connect places that terrain alone does not, such as the Dun Algaz pass or Thandol Span.

M2 and WMO collision must be treated alike: whether a mesh is a model or a world model says nothing about whether it is a floor, a wall or a deck.

### Approach

Decided (2026-12-14): the compiler builds its own column heightfield in `tools/compiler/navmesh_compile.cpp`, rather than using Recast, so that the output can stay in the runtime's grid form and the existing placement and raster code is reused.

- **Rasterize.** Terrain, M2, WMO and WMO doodad collision are rasterized together into columns on the existing 0.26 yd raster (`kRasterStep`, 16 samples per cell side), each column holding the solid spans the meshes occupy. Placement loading (`LoadObstacles`, `ObstacleSet`, `PlacedInstance` and the transforms validated for both row types, see [navmesh-compiler.md](navmesh-compiler.md#obstacles)) and the per-tile raster (`RasterizeObstacles`, `ClippedHeightRange`, `PointTriangleDistanceSquared`, `CellTerrainHeights`) are reused.
- **Keep walkable tops.** A span's top is walkable when it has at least the player's height of headroom up to the next span above (2.43 yd), its surface slopes under 50°, and no collision within the player's radius (0.347 yd) of the sample reaches the band from step height to player height above it. Radius and height are read per version from the DB2 tables by `ReadPlayerSize`; the 1.15 yd step height and the 50° slope limit stay constants at the top of the compiler (see [player-movement.md](player-movement.md)). Terrain under a low deck loses its headroom and drops out; a deck high enough to walk under leaves the ground below walkable.
- **Group into layers.** Walkable tops whose neighbors lie within the step height of each other are connected; connected tops form layers. The terrain stays the base layer, and extra layers exist only where objects add surfaces.

Phase 1 settled the details (2026-12-14):

- **Terrain is a surface, not a solid.** The terrain adds a span of zero thickness at each sample's ground, the height carving used, so floors under it, such as caves and buried WMO interiors, keep their headroom up to the terrain above them. Collision spans that overlap merge, so a rock embedded in the ground replaces the ground with its own top.
- **Merged tops keep the flags of the highest surface,** or of every surface within step height of it, as Recast does, so that a steep edge does not hide the deck or tread it borders, and collision up to step height above a floor stays walkable, as under carving.
- **The radius is applied by the band test of carving, not by eroding the raster.** Carving's test, collision within the player's radius reaching `(floor + stepHeight, floor + playerHeight]`, is exact per sample; it now runs against every walkable top instead of the ground alone. Eroding by whole samples would move walls by up to one sample. Drops are not eroded: a player can stand at a ledge. Terrain triangles count as collision only for floors away from terrain level, such as a deck against a hillside.
- **Terrain floors connect as the terrain does.** Two neighboring floors at terrain level are connected whatever their height difference, since the terrain's steep codes already govern its slopes; connecting them only within step height split every cliff into one-sample-wide strips.
- **Layers are ranks.** A floor's layer is its rank among the walkable floors of its column, from the bottom, so each layer holds one height per sample. A connected surface changes layer where it passes over or under another floor, as a bridge deck does over its gorge; such a change is a link between layers, the counterpart of a portal.
- **Output.** Still grid-based: cells are named by their position, with no polygons. Finer cells replace whole-triangle carving near objects, so a corner or a gap follows the raster rather than the 2.083 yd terrain grid, and extra layers are stored only where they exist, linked to their neighbors through portals as tile seams are now. The encoding is chosen in phase 2.

### Phases

1. **Compiler prototype (done 2026-12-14, see [Phase 1 Results](#phase-1-results)).** The heightfield and layer grouping, behind a compiler flag, with debug output: an OBJ of the walkable tops per layer and a per-tile bitmap like today's `--obstacle-debug`. It is checked on four places:
   - Goldshire: the fence end near worldX −9474.5, worldY 167 is walled off to within one raster sample, and the blocked ring of tree model 7549691 at worldX −9463.3, worldY 209.1 still matches the stops measured in game (see [Known Places](#known-places)).
   - The Burning Steppes lavabridge near worldX −8507, worldY −2560: the deck is a walkable layer joined to the road at both ends, and the doorway on the Redridge road near worldX −8545, worldY −2560 stays open.
   - The Blackrock Mountain ramp near worldX −7952, worldY −1139: the ramp is a walkable layer joined to the terrain at its foot, and the terrain under it is walkable only where it has headroom.
   - Thandol Span, the destination of the stratholme-thandol route: the bridge is a layer above the gorge.
2. **Data format (done 2026-12-14, see [Phase 2 Format](#phase-2-format)).** Choose the encoding of fine cells and layers and size it on all of Azeroth: bytes per tile in the [field budget](navmesh-compiler.md#field-budget), against today's 130.7 MiB on disk and 52.3 MiB in memory. The runtime must read it directly at search time, without decoding into larger tables. The user decides the schema change and its version; see [Phase 2 Format](#phase-2-format).
3. **Runtime (done 2026-12-14, see [Phase 3 Results](#phase-3-results)).** Layer-aware portal search and segment walks, so that a segment across a bridge is checked against the deck rather than the ground beneath it; smoothing and verification that follow layers through their links; a cluster graph built over layers; and layer-aware endpoints. The client likely provides no player height, so an endpoint's layer is inferred, for example from the surface nearest a supplied height or from the layer of the previous position, and the endpoint snap radius is measured again.
4. **Regenerate and measure (done 2026-12-14, see [Phase 4 Results](#phase-4-results)).** Regenerate every map, extend fine-mesh validation (`tools/benchmarks/route.lua --obstacles`) to layers, run the benchmark routes, and record the four axes and the field budget.

### Phase 1 Results

The prototype runs with `--surfaces <dir>` (see [navmesh-compiler.md](navmesh-compiler.md#build-and-run)); it leaves the compiled data unchanged, so the four performance axes are unchanged, and with `--obstacle-rule medial` the compiler still writes byte-identical tiles and bitmaps. The tile form writes an OBJ of the walkable floors per layer and a floor dump with each floor's height and component, which the checks below read; the four places were checked on 2026-12-14 against `wowf/1.60.1.71346`:

- **Goldshire.** The fence end near worldX −9474.5, worldY 167 is walled off sample for sample: the terrain-level bitmap differs from carving's exact blocked-sample raster there by one sample, where carving left a 1.25 yd corner of a triangle walkable. The blocked ring of tree model 7549691 at worldX −9463.3, worldY 209.1 matches carving's to within one sample, and the cone above the ring is not a floor. Over the whole tile `adt_31_49`, 140,662 samples are blocked under both, 10,569 only under carving and 1,937 only under the prototype; most of the former lie inside buildings, whose floors sit just above step height over the ground and are now walkable surfaces.
- **Burning Steppes lavabridge.** The deck, about 2.3 yd above the ground near worldX −8507, worldY −2560, is a walkable floor in the tile's main component, joined to the road at both ends; the ground under it lacks the headroom and drops out. The doorway on the Redridge road near worldX −8545, worldY −2560 (tile `adt_36_48`) stays open, about 10 yd wide, with the gate's arch above it as extra layers.
- **Blackrock Mountain ramp.** The ramp near worldX −7952, worldY −1139 is a layer above the terrain, joined to it at its foot, and the terrain under it stays walkable only where it has headroom. The stormwind-blackrock destination has two floors, the ground and the ramp 8.3 yd above it, both in the tile's main component, where carving made it an island.
- **Thandol Span.** The bridge is a layer over the gorge, connected to the terrain at the tile's north end, with two or more floors per column along it; the stratholme-thandol destination is on terrain at the bridge's north end. The span continues into the next tile, and components are counted within tiles only, so crossing it end to end waits for the runtime's cross-tile links.

Azeroth, compiled with `--obstacle-rule none --surfaces` on a 24-thread desktop: the tiles took 10 min 52 s, against about 13 min for carving, and the whole run 12 min 43 s. Of 3.09 billion raster samples:

| Walkable floors in a column | Samples | Share |
| --- | --- | --- |
| None | 11.5 M | 0.4% |
| One | 2,980 M | 96.5% |
| Two | 44.1 M | 1.4% |
| Three | 36.5 M | 1.2% |
| Four or more | 14.9 M | 0.5% |

- 406 of the 736 tiles hold a column with more than one floor. The most floors in one column is 19, in Karazhan near worldX −11071, worldY −1977; the Blackrock Mountain tile reaches 13.
- 172 M floors lie above another floor in their column, 5.6% of the 3.25 billion floors; 188 M floors are away from terrain level, and 25.4 M samples have ground but no walkable floor within step height of it.
- 26.2 M neighbor connections change layer. Within tiles there are 449,415 components, 364,403 never at terrain level and 392,357 smaller than a cell (256 samples): roofs, crates and the tops of other objects no route can reach. Phase 2 should drop components that touch neither terrain level nor a larger surface, as Recast drops regions below a minimum area.
- The terrain-level bitmaps take 203 MB.

### Phase 2 Format

Decided by the user (2026-12-14):

- **Exact masks on the ground.** A cell that objects only partly block stores which of its 16×16 raster samples a player can stand on, 32 bytes, so walls follow the prototype sample for sample. Measured on the Azeroth bitmaps: 437,730 such cells (3,623 more are blocked whole), about 13.4 MiB, 26% over today's 52.3 MiB in memory; 8×8 masks would have cost 3.3 MiB but blocked 6.7 M more samples (26%), and 4×4 masks 0.8 MiB and 19.4 M more samples (76%).
- **Unreachable surfaces are dropped.** Components are joined across tile seams, and every surface no path from open ground reaches is dropped; interiors reached through doors or stairs, such as Karazhan and the Undercity, stay. Since phase 3 this covers the ground too: terrain sealed inside models is culled (see [Sealed Ground](#sealed-ground)).
- **Endpoints take an optional height.** With it, the runtime picks the floor nearest the height; without it, the terrain-level floor or the column's only floor. Each extra layer therefore stores its height.
- **The schema stays at version 1:** nothing has been released, so the format changes in place.

Measured before choosing the nodes: of the 1.15 M ground triangles that objects partly block on Azeroth, 493,181 hold more than one walkable piece, usually a wall or fence through the triangle, and the pieces other than the largest hold 3.0 M samples; 242,460 masked cells hold more than one piece. A triangle therefore cannot be one node whose whole walkable part is reachable, and per-piece masks would have tripled the cost. The format keeps one node per triangle and makes the graph conservative instead:

- **The mask is the truth for standing; the graph uses each triangle's largest piece.** A cell's ground mask keeps every walkable sample, so segment walks, smoothing and verification accept every sample a player can stand on. The search reaches a triangle only through its largest walkable piece: the compiler opens a side between two triangles only where their largest pieces touch, so every graph path is a real path. A sample in a smaller piece is walkable but is not a node; an endpoint there snaps to a node, as an endpoint in a carved triangle does today.
- **A sample belongs to the triangle containing its center,** and a sample on a diagonal to the lower triangle type of the two.
- **Layer pieces are cell-sized nodes.** In each cell, the floors away from terrain level that connect within the cell form a piece; it has its own mask, its height range, and explicit links. Ground and layers stay separate: a floor within step height of the terrain is ground, and the triangles' steep codes still apply to it; a layer floor is walkable by its slope, so a piece carries no codes.
- **Links are explicit and stored in both cells.** Every connection that involves a layer piece, to another piece or to a ground triangle, in the same cell, a neighboring cell or the neighboring tile, is a link with the sample where it crosses, which the runtime uses as the portal point.

Encoding, all little-endian, in schema 1:

- **Record order.** `fineTriangles` holds first the records of extended groups, the 2-by-2 groups with a cell that has a ground mask, layer pieces or links, in cell-map order, then the other records in cell-map order. Extended groups always have a record, even over a terrain hole, and never merge; neither do cells with a carved triangle. The runtime tells an extended record by its index: it is below `#groupExtras / 16`.
- **`groupExtras`:** 16 bytes per extended record: for its four cells in quadrant order (`cellZ % 2 * 2 + cellX % 2`), a uint16 ground mask number, then a uint16 layer cell number; 0 means none, otherwise the 1-based record number in `groundMasks` or `layerCells`.
- **`groundMasks`:** 33 bytes per distinct mask of the tile: 32 bytes with one bit per sample, bit `sampleX % 8` of byte `sampleZ * 2 + sampleX / 8`, set where a player can stand at terrain level; then one byte of open sides: bit `t` when triangle `t`'s outer side (type 0 faces +X, 1 +Z, 2 −X, 3 −Z) connects to the neighboring cell's facing triangle, and bit `4 + t` when triangle `t` connects to triangle `t + 1` (mod 4) of the same cell. A triangle with no walkable sample is coded absent. In a cell without a mask every present triangle is walkable throughout.
- **`layerCells`:** 10 bytes per cell with layer pieces or links, numbered in the order the extended groups name them: uint16 cell (`cellZ * 128 + cellX`), so the runtime can find a link record's cell from its index; uint16 first piece (0-based in `layerPieces`), uint8 piece count, uint24 first link (0-based in `layerLinks`), uint16 link count.
- **`layerPieces`:** 6 bytes per piece, bottom up within its cell: uint16 mask number (0 for every sample of the cell, else 1-based in `layerMasks`), then int16 lowest and highest floor height in eighths of a yard.
- **`layerMasks`:** 32 bytes per distinct partial piece mask, laid out as a ground mask.
- **`layerLinks`:** 4 bytes per link, grouped by cell and sorted: uint8 source node, uint16 holding the direction in its low 3 bits (0 same cell, 1 +X, 2 +Z, 3 −X, 4 −Z) and the target node above them, uint8 crossing sample (`sampleZ * 16 + sampleX` in the source cell). A cell's nodes are its ground triangles 0 to 3 and its layer pieces as 4 and up, so a cell holds at most 252 pieces. A link to the neighboring tile names the node in the neighbor's cell. A ground triangle's link crosses inside the triangle: half a sample from its sample's center toward the neighbor lies in the triangle's closed region, so a cell's corner sample, which belongs to one of the two triangles meeting there, never links across the other one's side (since phase 4; see [Steep Exceptions](#steep-exceptions)).
- **`steepExceptions`:** the portal pairs of steep triangles whose walkability differs from the steep rule (see [Steep Exceptions](#steep-exceptions)): a uint16 count of triangles, then per triangle in increasing ID order a uint16 canonical triangle ID and a uint16 byte offset of its pairs within the field; at that offset a uint8 pair count, then per pair a uint8 from slot, plus 128 when the pair is walkable, and a uint8 to slot. A slot names a portal of the triangle: 1 to 3 its sides, as the runtime numbers them, and 4 + k the link in the k-th record of its cell's layer links. Tiles without exceptions omit the field.

Tiles without surface data omit the fields. Under `--obstacle-rule surfaces` the compiler writes this encoding, and since phase 3 builds the cluster graph over triangles, layer pieces and links, which the runtime reads as described in [Walkable Surfaces](path-search.md#walkable-surfaces).

Measured on Azeroth on 2026-12-14 (`--obstacle-rule surfaces`, 755,524 ms for the whole run; every tile passes `tests/validate_tile.lua`, and on the four phase 1 tiles every ground mask matches the phase 1 bitmap sample for sample):

- 437,724 masked cells (414,055 distinct masks within their tiles), 31,144 triangles carved whole, 237,986 extended groups.
- 568,494 of 1,916,787 layer pieces are reached from terrain level; the rest are dropped. The Undercity's floors, from −66 to −43 yd under the ruins, are kept, so a walkable path reaches them.
- 1,899,042 links in 383,921 layer cells.

| Field | Bytes on Azeroth |
| --- | --- |
| `fineTriangles` | 33,567,712 (28,030,000 under `medial`: cells with surface data stay fine) |
| `groupExtras` | 3,807,776 |
| `groundMasks` | 13,663,815 |
| `layerCells` | 3,071,368 (3,839,210 since phase 3 added the cell) |
| `layerPieces` | 3,410,964 |
| `layerMasks` | 12,372,416 |
| `layerLinks` | 7,596,168 |

Initial footprint with all of Azeroth loaded: 95.3 MiB, against 52.3 MiB under `medial` (+82%); disk 252.1 MiB against 130.7 MiB (+93%), as the masks are dense binary and most of their bytes are written as escapes. The ground masks cost what was expected; the layers, about 26 MB, were not priced before. The user accepted the cost as measured (2026-12-14), keeping exact masks on layers rather than 8×8 masks, which would have saved about 9 MiB. Search time and memory per query are not measured, since the runtime ignores the new fields until phase 3.

### Phase 3 Results

The runtime reads the surfaces in place, as described in [Walkable Surfaces](path-search.md#walkable-surfaces); the main choices:

- **Search over the graph, cross where the masks allow.** The portal search and cluster graph keep midpoints; route assembly then picks crossings on masked sides and at links, and walks a hop that a straight line cannot over the samples of its leaf.
- **One surface per segment.** Every route point carries the surface on each side; ground segments use the triangle walk plus the masks, layer segments the pieces and their links, and smoothing and verification never join points across a change of surface.
- **Layer pieces and link portals get their own keys** below 2^31, so they fit the uint32 cluster entrance keys; `layerCells` gained a uint16 cell, so a cluster graph's link key leads back to its record.
- **Endpoints take an optional `worldZ`.** It picks the floor nearest it within 1 yd; without it, an endpoint takes the ground, and the other floors there if the ground has no route (see [Overlapping Floors](#overlapping-floors)).

Measured on Azeroth compiled with `--obstacle-rule surfaces`, against the `medial` data and runtime on main, with `tools/benchmarks/measure.lua` (median of 11 warm runs, desktop Lua 5.1). "Runtime" is the phase 3 runtime alone (719 s compile, largest cluster 313 entrances); "culled" adds [Sealed Ground](#sealed-ground) (1,075 s compile, largest cluster 263). All 736 tiles pass `tests/validate_tile.lua` in both.

| Axis | `medial` | Runtime | Culled |
| --- | --- | --- | --- |
| stormwind-blackrock | 11 ms, 1.54 MiB, `NO_PATH` | 19 ms, 1.79 MiB, `NO_PATH` | 253 ms, 19.57 MiB, 66 points |
| stratholme-thandol | 212 ms, 15.81 MiB, 97 points | 362 ms, 25.18 MiB, 128 points | 336 ms, 25.36 MiB, 127 points |
| plaguelands-stranglethorn | 26 ms, 3.08 MiB, `NO_PATH` | 1,750 ms, 95.63 MiB, 302 points | 1,646 ms, 95.80 MiB, 294 points |
| Initial footprint | 52.3 MiB | 97.8 MiB | 92.8 MiB |
| Disk, Azeroth | 130.7 MiB | 258.2 MiB | 241.6 MiB |

- Against `medial`, every axis is worse. The graph has more leaves and portals, the layer pieces and their links, and route assembly and the walks read the masks; the footprint and disk add phase 2's accepted cost plus the cell in `layerCells` and the larger cluster graphs. Culling recovers 5% of the footprint and 6% of the disk.
- **stormwind-blackrock** routes once sealed ground is culled: 5,469 yd in 66 points, ending on the Blackrock Mountain ramp. Its time and memory are not comparable with the `NO_PATH` columns, which stop early. Before culling, the destination took the ground sealed under the ramp, and routed only with `worldZ` on the ramp (176.3 or 177.1 yd); to the ramp's foot (−7959.9, −1157.7), `tools/benchmarks/route.lua` took 298 ms for 5,441 yd in 64 points, against 165 ms for 5,429 yd in 49 points under `medial`.
- **plaguelands-stranglethorn** now crosses from the north of the Eastern Kingdoms to the south, which terrain alone could not; the abstract search expands about 130,000 nodes.
- **Validation.** `route.lua` now accepts a sample off the ground rules when a layer piece holds it; the three routes pass with 0 violations, with 132 to 2,311 samples on layers. 200 random queries up to 600 yd apart (seed 7) gave 122 routes under `medial`, 123 with the runtime and 124 culled, no verification failure, and 2,121, 2,567 and 2,459 ms in all. That sample was too small: phase 4's 2,000 queries per map found about 1.4% of found routes failing verification, fixed as described in [Steep Exceptions](#steep-exceptions).
- Kalimdor and map 2991 are not measured, and `data/` is not regenerated; both are phase 4.

### Sealed Ground

The terrain heightmap runs on under placed models, so a model with walls and a deck, such as the Blackrock Mountain ramp, encloses terrain with headroom that every per-sample test accepts. Under the ramp at the stormwind-blackrock destination the deck is 8.3 yd above the ground and the ramp's side walls reach into the terrain along its whole edge, but phase 1 counted the pocket in the main component: it joined any two neighboring terrain-level floors whatever their height difference, and the pocket's ground met open ground only up a buried cliff rising 3 to 7 yd per raster sample, from 146 to 245 yd. Decided by the user (2026-12-14), the compiler now culls such ground:

- **Floors join within step height only,** terrain-level floors included; slopes up to about 77° at the raster's 0.26 yd stay joined. Across a seam, two terrain-level floors still open the side between their triangles, whose steep codes rule on the slope, but join components only within step height.
- **Open ground seeds reachability:** the ground of a column without collision at any height. Ground and layer pieces that no step-height path joins to open ground, across tile seams, are dropped; a culled sample is blocked in its ground mask and in the `--surfaces` bitmaps.
- **Two passes.** Masks are encoded per tile, before tiles are joined, so a tile culls its unseeded components that stay inside it; after the join, the tiles holding a border component that no tile's open ground reaches are compiled again with those components named, which the deterministic component numbering allows. On Azeroth the second pass adds about 6 minutes.

On Azeroth, 36.7 M samples are culled, beside 25.4 M blocked by the headroom rules; 585,418 triangles are carved whole, against 31,144. The largest culls lie under rock models on mountain ridges, such as along the Burning Steppes' east edge (tile 39_46, where 722,000 of 936,000 samples without terrain-level ground have a walkable floor at least 2.43 yd above), and inside walled structures such as Karazhan (tile 35_52). Kept layer pieces fall from 568,494 to 491,997 under the stricter joining; the Undercity keeps all 10,237 of its pieces below −30 yd. A roofed pocket that a player could only drop into from a cliff is culled too, since no walk leads back out. The compiler counts, within tiles, the culled pockets beside a kept floor more than step height above them with room to fall: 15,721 on Azeroth (5.5 M samples, 35,084 of them right below a ledge), 56,477 on Kalimdor (8.6 M samples, 105,725) and 2,143 on map 2991 (0.7 M samples, 6,636). The largest on Azeroth holds 2.2 M samples near worldX 0, worldY 198, entered from 39 samples; others lie behind the walls west of Stormwind and behind the Greymane Wall. Routes that drop into them wait for [Jumps and Drops](#jumps-and-drops).

### Steep Exceptions

Phase 4's sweeps of 2,000 random queries per map found about 1.4% of found routes failing verification: route assembly could not walk a hop the search had chosen. All of them crossed a steep triangle or reached a layer link at a tile seam:

- **The search's steep rule is a stand-in.** The portal search and the cluster graph allow a move across a steep triangle between two portals when the line between the portals' midpoints does not climb. Route assembly crosses at the portals' actual crossings, which move off the midpoint wherever the triangle's cell or its neighbor has a ground mask, and must stay on the mask; a notch in the mask can leave no walk that never climbs, and a moved crossing can turn the line uphill.
- **Layer links on a tile seam.** A link's crossing computed in one tile can lie a hair inside the neighboring tile's raster, as tile origins are up to 0.0013 yd off the grid; the layer walk now ignores the first and last 0.003 yd of a segment, as the ground walk already did at seams.
- **Links a ground triangle cannot reach.** A cell's corner sample belongs to one of the two triangles meeting there, and the compiler linked it to a layer floor across the other triangle's side, where no walk inside its own triangle reaches the crossing. The compiler now keeps a ground link only when its crossing lies in the triangle.

Fixes, decided by the user (2026-12-14) to favor exactness over size, with nothing loosened:

- **Route assembly walks a hop as far as the rules allow.** A hop a straight segment cannot walk goes from its start to any sample of the leaf within one sample of the crossing that it reaches in a straight walkable segment, over neighboring samples, then straight to its end; every segment of the walk passes the same test verification applies, and a step that fails it is banned and the walk sought again.
- **Steep exceptions make the search exact.** `tools/compiler/steep_exceptions.lua` runs the runtime's own hop test (`Surface.IsLeafHopWalkable`) on every directed pair of portals of every steep fine triangle whose cell or outer neighbor has a ground mask, or whose cell has layer links, and writes each pair where it differs from the steep rule, in either direction. The map's graph is then built with `--steep-exceptions` (until 2026-12-16, by compiling the whole map a second time): the cluster graph follows them, and tiles store them in `steepExceptions`, which the portal search reads for steep leaves. The tool also checks compiled data: it reports every pair whose effective rule still differs from the walk, and must report none.
- **Endpoints are tested exactly.** A move between an endpoint and a portal of a steep leaf, and an origin and destination in one steep leaf, use the same hop test at query time.

### Phase 4 Results

Every map in `data/` is regenerated with `--obstacle-rule surfaces` and steep exceptions, in two passes per map as `compile_all_tiles.ps1` then ran them: compile, find the exceptions, compile again. Since 2026-12-16 a graph stage replaces the second pass, and the times below are history (see [Compile Time](navmesh-compiler.md#compile-time)). Every tile passes `tests/validate_tile.lua`, and the exceptions tool reports 0 pairs that differ from the walk on every map.

| Map | Compile, pass 1 + exceptions + pass 2 | Steep exceptions | Ground links dropped | Largest cluster | Most floors in a column |
| --- | --- | --- | --- | --- | --- |
| Azeroth | 1,103 + 131 + 1,119 s | 95,924 pairs on 46,807 triangles, 417 KiB | 55,585 | 263 | 19, in 406 of 736 tiles with more than one |
| Kalimdor | 1,405 + 261 + 1,417 s | 178,023 pairs on 87,107 triangles, 774 KiB | 69,254 | 446 | 13, in 560 of 988 tiles |
| 2991 | 47 + 7 + 45 s | 3,640 pairs on 1,730 triangles, 16 KiB | 2,515 | 173 | 12, in 27 of 30 tiles |

The four axes, desktop Lua 5.1, `tools/benchmarks/measure.lua` (median of 11 warm sync runs), against the `medial` data on main and the first surfaces compile without the [Steep Exceptions](#steep-exceptions) fixes ("culled" in [Phase 3 Results](#phase-3-results)):

| Axis | `medial` | Culled | Phase 4 |
| --- | --- | --- | --- |
| stormwind-blackrock | 11 ms, 1.54 MiB, `NO_PATH` | 253 ms, 19.57 MiB, 66 points | 239 ms, 22.79 MiB, 70 points |
| stratholme-thandol | 212 ms, 15.81 MiB, 97 points | 336 ms, 25.36 MiB, 127 points | 331 ms, 26.17 MiB, 129 points |
| plaguelands-stranglethorn | 26 ms, 3.08 MiB, `NO_PATH` | 1,646 ms, 95.80 MiB, 294 points | 1,533 ms, 96.60 MiB, 305 points |
| Initial footprint, Azeroth | 52.3 MiB | 92.8 MiB | 93.3 MiB |
| Initial footprint, Kalimdor | 71.3 MiB | 122.0 MiB | 122.6 MiB |
| Initial footprint, 2991 | 2.8 MiB | 4.8 MiB | 4.8 MiB |
| Disk, Azeroth | 130.7 MiB | 241.6 MiB | 242.3 MiB |
| Disk, Kalimdor | 178.1 MiB | 314.3 MiB | 315.8 MiB |
| Disk, 2991 | 6.6 MiB | 11.7 MiB | 11.8 MiB |
| Disk, all data | 315.4 MiB | 567.6 MiB | 569.9 MiB |

- Against `medial`, every axis is worse, as accepted in phases 2 and 3; the user decided (2026-12-14) that correctness comes first and search speed is tuned afterward. Against the culled compile, the exceptions and the dropped ground links cost 0.5 to 0.6 MiB of footprint and 0.7 to 1.5 MiB of disk per large map; search time is within run-to-run noise or better, and memory per query rises by up to 3.2 MiB on stormwind-blackrock, where route assembly walks hops over leaf samples.
- **Correctness.** `tools/benchmarks/sweep.lua` ran 2,000 random queries per map up to 600 yd apart (seed 11) and 10,000 more (seed 23). The culled compile failed verification on 20, 17 and 9 of 1,405, 1,371 and 638 found routes on Azeroth, Kalimdor and 2991; phase 4 has none in 36,000 queries and 20,739 found routes: 1,404, 1,370 and 637 at seed 11, and 7,039, 6,975 and 3,314 at seed 23.
- **In game** (WoW Forever, sync mode, warm average): stratholme-thandol 580 ms and plaguelands-stranglethorn 2,680 ms, about 1.75 times the desktop medians; stormwind-blackrock to a nearby destination on the Blackrock Mountain approach (worldX −8013.1, worldY −1201.1) took 380 ms. stratholme-thandol now runs through a tunnel that the terrain alone did not hold, and stormwind-blackrock crosses Lake Everstill on its bed, under the Redridge docks, until [liquids](#step-2-costs-in-time-and-liquids) are modeled.

### Build 71427

`data/` was regenerated for `wowf/1.60.1.71427` on 2026-12-15 with the same compiler and options. Terrain and placements are unchanged from 71346; the difference is 545 WMO doodad files that the earlier export lacked and one collision mesh it had truncated, so more props now block or carry layers. Desktop Lua 5.1, `tools/benchmarks/measure.lua`, both builds measured in the same session:

| Axis | 71346 | 71427 |
| --- | --- | --- |
| stormwind-blackrock | 233 ms, 22.79 MiB, 70 points | 235 ms, 22.74 MiB, 66 points |
| stratholme-thandol | 322 ms, 26.17 MiB, 129 points | 330 ms, 26.51 MiB, 140 points |
| plaguelands-stranglethorn | 1,515 ms, 96.60 MiB, 305 points | 1,538 ms, 97.12 MiB, 316 points |
| Initial footprint, Azeroth | 93.3 MiB | 93.8 MiB |
| Initial footprint, Kalimdor | 122.6 MiB | 123.0 MiB |
| Initial footprint, 2991 | 4.8 MiB | 4.8 MiB |
| Disk, all data | 569.9 MiB | 572.7 MiB |

- Footprint and disk rise by at most 0.7% because of the added props. stratholme-thandol is about 3% slower in both of two runs; the other two routes are within run-to-run noise.
- Every tile passes `tests/validate_tile.lua`, the exceptions tool reports 0 differing pairs, and the sweeps of [Phase 4 Results](#phase-4-results) have no verification failure in 36,000 queries and 20,738 found routes. The largest cluster is unchanged on every map.

### Overlapping Floors

A map pin has no height, so an endpoint without `worldZ` stood on the ground even where only a floor above it could be reached. Found in game on 2026-12-15: from Stormwind to worldX −7802.3, worldY −1133.7 on the ramp to Blackrock Mountain's doorway failed, because the ground there is a ledge at 179 yd on a cliff too steep to climb, under the ramp at 215 yd. When the first floors have no route, `Surface.SearchOtherFloors` now searches again on the other layer pieces under each endpoint without a height, bottom up, and returns the first route. An endpoint with a height still names one floor. Where the ground and a floor above it are both reachable, a pin means the ground.

The route is found in 68 points and 5,612 yd, in 294 ms on the desktop and 504 ms in game (sync). The four axes on Azeroth, before and after, on the `wowf/1.60.1.71427` data, each the faster of two medians, desktop Lua 5.1 with the game running:

| Axis | Before | After |
| --- | --- | --- |
| stormwind-blackrock | 247 ms, 22.74 MiB | 241 ms, 22.74 MiB |
| stratholme-thandol | 340 ms, 26.51 MiB | 347 ms, 26.51 MiB |
| plaguelands-stranglethorn | 1,583 ms, 97.12 MiB | 1,563 ms, 97.12 MiB |
| Initial footprint, Azeroth | 93.7 MiB | 93.7 MiB |
| Disk, all data | 572.7 MiB | 572.7 MiB |

The benchmark routes do not retry, so their differences are noise. Queries that fail on overlapping floors take longer: the 2,000-query sweeps took 1.6%, 1.1% and 3.3% longer on Azeroth, Kalimdor and 2991. Over the 36,000 queries of [Phase 4 Results](#phase-4-results), 20,872 routes are found instead of 20,738, none is lost, and none fails verification.

### Buried Cliffs

Stairs and ramps often cover a cliff in the terrain. Where the cliff comes within step height of their floor, the floor counts as ground and is walked on the terrain triangle below it, which the compiler coded steep from the buried terrain's slope. The floor could then be walked down but not up. Found in game on 2026-12-16 at the gateway before Zul'Gurub's stairs (worldX −11908 to −11924, worldY −1066): the stairs climb at about 38° over a cliff rising from 69.8 to 77.3 yd, so eastbound routes left the gateway at its south edge and went around a pillar, while westbound ones went straight through.

A steep triangle is now coded walkable when the floor of placed objects covers it, under three conditions:

- **Covered:** the floor lies above the terrain at every walkable sample of the triangle, none of them swum.
- **Gentle:** the plane fitted to the floor's heights is no steeper than the slope limit. The heightfield's own flags cannot tell, since the terrain's floor is always flagged walkable and merged floors share their flags.
- **Even:** no sample's floor is more than step height from a walkable neighboring sample's, within the tile.

Every other steep triangle keeps its code. The format and the runtime are unchanged. The compiler prints the counts:

| Map | Coded walkable | Kept steep, floor steep or uneven | Kept steep, partly covered | Tiles changed |
| --- | --- | --- | --- | --- |
| Azeroth | 1,788 | 4,131 | 41,946 | 206 of 736 |
| Kalimdor | 2,197 | 5,093 | 90,048 | 305 of 988 |
| 2991 | 46 | 93 | 1,403 | 12 of 30 |

Not solved: a triangle that is only partly covered, such as at the side of a staircase, stays steep over its whole area, so a floor may still be one-way there.

The axes before and after, desktop Lua 5.1, medians of two `tools/benchmarks/measure.lua` runs on each data set:

| Axis | Before | After |
| --- | --- | --- |
| stormwind-blackrock | 246 to 251 ms, 20.62 MiB | 247 to 257 ms, 20.65 MiB |
| stratholme-thandol | 369 to 371 ms, 28.89 MiB | 369 to 381 ms, 28.89 MiB |
| plaguelands-stranglethorn | 1,613 to 1,624 ms, 85.59 MiB | 1,618 to 1,663 ms, 85.60 MiB |
| Initial footprint, Azeroth | 86.8 MiB | 86.8 MiB |
| Initial footprint, Kalimdor | 114.1 MiB | 114.1 MiB |
| Initial footprint, 2991 | 5.0 MiB | 5.0 MiB |
| Disk, all data | 533.2 MiB | 533.1 MiB |

- The first pair of runs was level and the second up to 3% slower, which is within run-to-run noise. Memory per query rises by at most 0.03 MiB, as two of the routes change by a point.
- The route from Stormwind to the stairs is 3,922 yd instead of 3,932 yd, and its last stretch, from worldX −11900, worldY −886, 282.8 yd instead of 292.4 yd. The user confirmed the route through the gateway in game.
- Every tile passes `tests/validate_tile.lua` and no steep portal pair disagrees with the data. Over 12,000 random queries per map (seeds 11 and 23), no route fails verification, and 9,521 routes are found on Azeroth instead of 9,511, 9,299 on Kalimdor as before, and 4,037 on 2991 instead of 4,035.

### Measuring Step 1

The baseline is the current `medial` data in [Measurements](#measurements). Phase 4 measures, before and after, on Azeroth with `tools/benchmarks/measure.lua`: search time and memory per query on every benchmark route, the initial footprint with all data loaded, and disk size, for Azeroth and for all generated data. Routes that should change:

- stormwind-blackrock, `NO_PATH` under `medial`, should reach the ramp.
- plaguelands-stranglethorn, unreachable on terrain, should cross Dun Algaz if the pass is a layer.
- stratholme-thandol should end on Thandol Span.

Finer cells near objects and extra layers will cost disk and memory; the field budget entry must say how much and what it buys.

### Open Questions

- How many layers a position holds in practice, and how many tiles hold any: answered for Azeroth in [Phase 1 Results](#phase-1-results). 96.5% of samples hold one floor and 3.1% more, in 406 of 736 tiles, up to 19 in Karazhan; on Kalimdor up to 13, in 560 of 988 tiles, and on map 2991 up to 12, in 27 of 30 (see [Phase 4 Results](#phase-4-results)).
- Whether the cluster graph's limit of 512 entrances per cluster holds once layers add portals: it holds on every map, at most 263 on Azeroth, 446 on Kalimdor and 173 on map 2991 (see [Phase 4 Results](#phase-4-results)). Kalimdor is within 15% of the limit.
- Whether endpoints need a height argument in the public API to pick a layer: they take an optional `worldZ` (see [Phase 2 Format](#phase-2-format)). Once sealed ground is culled, the stormwind-blackrock destination on the ramp no longer needs it.

### Carving (Current Data)

The data on main carves obstacles out of the terrain; the compiler side is described in [navmesh-compiler.md](navmesh-compiler.md#obstacles) and the runtime's endpoint snapping in [path-search.md](path-search.md#query). It is superseded by the approach above and kept as the baseline. Decisions (2026-12-13):

- **Band.** Collision blocks a sample of the 0.26 yd raster when, within the player's radius, it reaches into `(ground + stepHeight, ground + playerHeight]`. Collision up to step height is ground, so floors and paving at ground level stay walkable; a deck or roof above the player's height is walked under. Radius and height are read per version from the DB2 tables (0.3472 and 2.4274 yd here); the step height is 1.15 yd, inside the 1.134 to 1.169 yd range measured in game; gnomes step up only to their own height and jump the rare ledge between that and 1.15 yd (see [player-movement.md](player-movement.md#step-height)).
- **Inputs.** No `.phys.obj` means no collision; empty ones are skipped. Placements repeated across tile files are kept once. WMO doodads are placed wherever their CSV exists.
- **Merging.** A cell holding any blocked sample stays fine, so merged leaves stay entirely free and the runtime needs no change beyond snapping.
- **Jump data.** The compiler keeps each blocked sample's obstacle top above the ground and reports it: of Azeroth's 32.8 million blocked samples, 14% are under 1 yd, 14% 1 to 1.5 yd, 14% 1.5 to 2 yd, 25% 2 to 3 yd, 20% 3 to 5 yd and 13% higher.
- **Endpoint snap radius.** Over Azeroth's carved triangles, the distance from a carved centroid to the nearest present triangle has a median of 1.0 yd, a 99.9th percentile of 10 to 12 yd and a maximum of 26 to 29 yd depending on the rule, so the runtime searches 40 yd.
- **Rule.** `medial`, chosen once the step height was measured (see [Narrow Gaps](#narrow-gaps) and [Measurements](#measurements)).

### Narrow Gaps

The terrain grid is 2.083 yd, so doorways and the gaps between trees can be only one or two triangles wide, and the rule that decides when an object blocks a triangle decides whether such gaps stay open. The compiler implements three rules over the raster (`--obstacle-rule`): `any` carves a triangle holding any blocked sample; `medial` one holding a blocked sample in its medial triangle, where raw routes run; `centroid` one whose sample nearest its centroid is blocked.

With the provisional 0.56 yd step height, `any` and `medial` kept routes off obstacles but carved shut the doorway on the main road between Redridge and Burning Steppes, near worldX −8545, worldY −2560, which every race walks through, and sent routes from Elwynn to Burning Steppes on a detour of about 2,000 yd; `centroid` kept it open but its routes crossed blocked samples in runs up to 2.25 yd. The low rubble on that road was the cause: with the measured 1.15 yd step height it counts as ground, the doorway is about 10 yd wide in the blocked-sample raster, and `medial` keeps it open while its routes cross at most 0.25 yd of blocked samples, a single sample. `centroid` still crosses runs up to 2.75 yd, so `medial` was chosen. Every rule trades cut corners against closed gaps; the finer cells of the walkable-surfaces step remove the trade.

### Measurements

Objects break merged leaves into fine cells around them, which adds fine records, portals and cluster entrances, so carving was measured against the terrain-only data. These figures are the baseline for step 1.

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

### Known Places

- **Blackrock Mountain.** The stormwind-blackrock destination lies on the ramp down into the mountain (WMO `md_cavetunnel01`), where the ramp passes through ground level. The ramp's sides and its part inside the headroom band wall off the terrain under it, so the destination is an island under `medial` and the route fails; under `centroid` it stays connected through a crossed corner. The ramp becomes a layer in step 1; until then the benchmark also measures the route to the ramp's foot.
- **Burning Steppes lavabridge.** The bridge M2 near worldX −8507, worldY −2560 reaches into the headroom band and is carved as an obstacle; it becomes a layer in step 1.
- **Dun Algaz.** plaguelands-stranglethorn stays unreachable under every rule. Carving only removes triangles, so it cannot connect anything that terrain alone did not; the pass needs walkable surfaces (step 1).
- **Redridge.** See [Narrow Gaps](#narrow-gaps).
- **Goldshire fence.** Under `medial`, the fence end near worldX −9474.5, worldY 167 is cut by about 1.25 yd: the corner of a triangle the fence only clips stays walkable.
- **Elwynn forests.** Model 7549691, common in Elwynn's forests, has a cone-shaped collision hull about 26 yd across at the ground, so each placement blocks a ring that wide. Confirmed in game on 2026-12-13 at the placement at worldX −9463.3, worldY 209.1, west of Goldshire: walking at the trunk from the four sides stopped the player 10.6 to 14.9 yd from it, each stop 0.1 to 0.5 yd short of the compiled blocked area, so the trees do block that far out and the compiled edge is at most about half a yard optimistic there.
- **Stormwind gate, farms and the Brackwell fence:** to check in game with `/libnavmesh path`, together with the step height and the gap width.

## Step 2: Costs in Time, and Liquids

Water and later flight paths need costs in seconds rather than yards: the cluster graph's edge costs, the portal search's costs and the heuristic all change units. The straight-line heuristic divided by the fastest movement speed stays admissible.

Liquid triangles use the triangle codes 2 to 63 reserved for terrain classes. A lake is large and flat, so merged leaves need a liquid class too, using the cell map values reserved for merged-leaf classes; otherwise liquids would stay at full resolution and multiply the fine records. Swimming costs more time than walking; measure the speed ratio in game rather than assuming one. Liquids land in the step 1 layer format: a liquid surface can be rasterized into the heightfield as spans with their own class, which also handles water under a bridge or a dock.

### Step 2 Decisions

Decided by the user (2026-12-14):

- **Time is the only cost.** `PathCost.PLANAR_DISTANCE` is replaced by a travel-time criterion: every search cost, cluster edge and heuristic is in seconds, and routes report their time. Distance is not kept as a second criterion, which would need a second set of cluster edge costs.
- **Liquid classes come from the `LiquidType` DB2 table,** exported beside the other DB2 CSVs and read per version, as the player's size is. The liquid files hold only `liquidType` IDs from the client's table (1250 on 95% of Azeroth's liquid instances, 1325, 1240, 1288, 1297 and about 20 more across the maps), so water, magma and slime cannot be told apart without it.
- **Deep water is swimmable, with its own class and a time penalty,** so routes avoid fatigue unless nothing else reaches the destination. A penalty does not make a route survivable: fatigue kills after about 70 s (see [player-movement.md](player-movement.md#swimming)). Proposed: a route reports its longest single stretch of deep water in seconds, since the bar refills quickly between stretches, so the caller can warn or refuse past 60 s.
- **Measure before building.** Swim speed, the water depth at which a player starts to swim and the extent of fatigue are measured in game with `/libnavmesh measure` (see [player-movement.md](player-movement.md#swimming)) before the compiler uses them.
- **Shallow water is ground.** Water a character does not swim in does not slow it (user, 2026-12-15), so it has no class or cost of its own.
- **Speeds are per query; the data holds no speed** (decided 2026-12-14). Ground and swim speed vary per character and per moment: mounts and many abilities change ground speed, druid aquatic form changes swim speed, and speeds may also differ between versions. `FindPath` therefore takes optional speeds per query (ground, swim, and the deep-water penalty), defaulting to the player's current run and swim speeds, the second and fourth values of `GetUnitSpeed("player")`, read once when the query starts so that mounts, buffs and forms count. The client returns both even when the player stands still in water: 7 and 4.7222218513489 yd/s unmounted, the same on land (checked in game 2026-12-15). The swim speed is not a simple fraction of the run speed, and effects change one without the other, so neither is derived from the other. Constants in `LibNavMesh.lua` chosen per `WOW_PROJECT_ID` are only the fallback, at the client's full precision (7 and 4.7222218513489), when the client gives no speeds, as in the desktop tools; the deep-water penalty has no client value and stays a constant. The compiler stores lengths per class (walking, swimming, deep water) rather than seconds, and the runtime converts them with the query's speeds, so costs are exact for every character and the data stays valid when speeds change. Inside a cluster that holds liquid, the cheapest path between two entrances depends on the ground-to-swim ratio, so the compiler keeps every path that is cheapest at some ratio, usually one or two per entrance pair, and the runtime takes the cheapest at the query's speeds; clusters without liquid keep one edge with one length. The heuristic divides the straight-line distance by the query's fastest speed, ground or swim, so it stays admissible.

### Inputs Found

Checked on `wowf/1.60.1.71346` (2026-12-14):

- `liquid_<Y>_<X>.json` exists for 591 Azeroth tiles. Each chunk holds instances with a `liquidType`, a `liquidObject`, an extent `bitmap` over its 8×8 cells, `minHeightLevel` and `maxHeightLevel`, and 9×9 `height` and `depth` vertex data where heights vary; `terrainChunkPosition` gives the worldX and worldY of the chunk's high corner. Chunks, bitmap rows and vertex rows run from the tile's high corner, rows along worldX and columns along worldY, with the lowest bit first; an empty bitmap covers the whole chunk, and heights that are all 0 mean a flat surface at `minHeightLevel`. A liquid cell covers exactly one fine cell.
- Each chunk's `deep` attribute is a 64-bit mask, one bit per cell. On Azeroth 3,262 ocean chunks (type 1250) hold a partial mask and no other liquid type sets one; the bits form the inner edge of the deep area, for example off Westfall near worldX −10000, worldY 2433. A liquid chunk without an attribute block, which the exporter writes as the number 0 instead of a string, is deep throughout: on both continents such chunks, 76,083 on Azeroth and 97,514 on Kalimdor, continue the set side of the partial masks (checked 2026-12-15), so deep water is all the open ocean beyond that edge, not a line. Map 2991 has none. The bits mark fatigue (checked in game 2026-12-15): swimming north off Westfall near worldY 1446, where the mask puts the edge at worldX −9275.0, the fatigue bar started at −9273.9 on the way out and began to refill at −9277.3 on the way back, both within half a second of swimming past the edge.
- WMO liquids, inside world models such as the Undercity's canals, are not exported; only ADT liquid is modeled until they are.
- `LiquidType` in `wowf/1.60.1.71427` cannot be classed by `SoundBank`, `MaterialID` or a `Flags` bit: the remastered rows give lava (1174, 1177, 1267, 1295), the Un'Goro tar pits (1284) and Felwood's fel liquids (1268, 1269, 1347 to 1349) the same SoundBank 2 and material 13, and no flag bit is set on every lava row and on neither the tar nor the fel rows. Yet the fel liquids are harmless water of another color, and the tar pits slow a player as water does without hurting (both confirmed by the user, 2026-12-14). No row has a `SpellID` except Naxxramas slime. Rule (decided by the user, 2026-12-15): a type whose `Name` contains `Magma` or `Lava`, or whose `SpellID` is set, is a blocking hazard; every other type is water. The only row with a spell is Naxxramas slime (21, spell 28801), which hurts (user, 2026-12-14); the other slime rows (4, 8, 12, 20) have none and count as water. No terrain liquid on Azeroth, Kalimdor or map 2991 is slime: slime appears only in WMO liquids, which are not exported. The compiler prints each liquid type a map uses with its class, so a new or renamed type shows in the build log, as the playable-race selection does. Whether movement in tar matches the swim speed is measured with `/libnavmesh measure`.

### Step 2 Phases

1. **Measure and export.** In game: swim speed, swim depth and the fatigue line against the `deep` bits. Export: `LiquidType` (and `LiquidMaterial` if the client has it) beside the DB2 CSVs.
2. **Compiler prototype.** Rasterize ADT liquid into the step 1 heightfield: where the liquid is deeper than the swim depth, the liquid surface becomes a swim floor with the liquid's class and the bed below it stops being a floor; shallower water leaves the bed ordinary ground. Magma and slime block. Checked on Lake Everstill, which stormwind-blackrock now crosses on its bed, the Westfall fatigue line, a magma field in Searing Gorge or Burning Steppes, and water under the Redridge docks.
3. **Format and per-class lengths.** Liquid classes in triangle codes, merged-leaf values and layer pieces; cluster edges with a length per class, and extra edges where the cheapest path depends on the speed ratio. Sized on all maps; the user decides the format.
4. **Runtime (done 2026-12-15, see [Phase 4 Results](#phase-4-results-travel-time)).** Per-query speeds with per-project defaults, costs in seconds per class, the heuristic as straight-line distance over the fastest speed, the public cost criterion, and routes that report time.
5. **Regenerate and measure (done 2026-12-15, see [Phase 5 Results](#phase-5-results-data-with-water))** all maps on the four axes and the field budget, and extend fine-mesh validation and the sweeps to liquid classes.

The reading and classing part of phase 2 runs since 2026-12-15 with `--swim-depth` (see [navmesh-compiler.md](navmesh-compiler.md#build-and-run)). Every type's cell count matches a separate count of the export, and map 2991's tiles are byte-identical with and without the option, so the four axes are unchanged. Areas in square yards at the measured swim depth of 1.52 yd, over terrain only:

| Map | Shallow | Swum | Deep | Hazard |
| --- | --- | --- | --- | --- |
| Azeroth | 1,330,964 | 19,894,599 | 86,285,360 | 49,795 |
| Kalimdor | 1,168,467 | 26,650,422 | 110,472,726 | 1,598 |
| 2991 | 86,116 | 395,182 | 0 | 0 |

### Phase 2 Results: Swim Floors

Since 2026-12-15 `--swim-depth` with `--surfaces` also makes swum water a floor of the heightfield. The floor lies at the height of a swimmer's feet, the liquid surface minus the swim depth, rather than at the surface. It therefore meets the bed exactly where swimming starts, and the existing step, headroom and radius rules hold for a swimmer without special cases. It replaces the terrain as the base floor of its column, so open water is a single floor, as open ground is, and needs no layer. Floors under swum water and under a hazard's surface are dropped; those more than a step below the bed, such as a cave under a lake, stay.

Checked on `wowf/1.60.1.71427` at 1.52 yd:

| Map | Shore pairs | Not connected | Swum samples blocked by collision |
| --- | --- | --- | --- |
| Azeroth | 1,160,413 | 608 | 1,067,215 |
| Kalimdor | 1,551,901 | 159 | 779,784 |
| 2991 | 64,659 | 29 | 41,831 |

- **Shores.** A shore pair is two neighboring raster samples, 0.26 yd apart and without placed collision, of which one is swum. The Azeroth sites inspected, 11 of its 13 tiles with unconnected pairs, are the lips of waterfalls, and spots where the client's liquid layer ends over ground that lies deep under its surface. The sites on the other two maps were not inspected.
- **Lake Everstill** (tile 36_49): all swum water is one connected region, joined to the shore and to the objects that slope into it, and the bed is no longer a floor.
- **Westfall** (29_49): swum and deep water are one connected region. Objects such as the sunken boat are joined to the water where their sides are gentle enough; which of them is the boat the user climbed was not matched.
- **Stormwind docks** (29_48): the beam tops the user measured, 1.33 to 1.57 yd above the water, are floors that swimming does not reach, so they wait for the jumps step. The water under the pier is sealed off by the pier's sides at the surface.
- **Lava** (33_46, 34_46): no floor remains under its surface; floors above it, and dry ones below the bed, stay. The only terrain lava on Azeroth is in tiles 33_44, 33_46, 34_46 and 35_47, so any other lava, such as Ironforge's, must come from world models, whose liquids are not exported. Routes do not avoid it.
- **Diving is not modeled.** Where collision blocks the surface, about four fifths of the blocked samples on Azeroth leave room to swim under it; such water is closed to routes.
- **Submerged buildings are flooded.** Water is one flat surface that runs straight through any building it reaches, so no room below the waterline is dry unless the liquid data says otherwise (user, 2026-12-15). The compiler follows that data cell by cell: a cell its bitmap leaves out holds no water. The Sunken Temple (tile 39_51) is the known case, reported by the user: its stairs lead from the top, above the lake, down to dry halls before the dungeon portal. The bitmap leaves out the water over the middle of the temple, around the terrain hole its stairs go through, and the prototype joins the shore, the lake's surface, the top at 38.8 and the halls down to -113.9 in one connected region. The halls that reach out under the lake bed stay dry by the rule for floors below the bed. The floors dropped around it, between the bed and the surface, are nearly all single floors stepping up the temple's outside; about 10,000 raster columns there hold more than one, and were not inspected. Dropping every floor under swum water, inside models too, is therefore right.

The compiled data does not change: under `--obstacle-rule surfaces` the option only reports, and tiles 36_49 and 29_48 are byte-identical to the previous compiler's, as is the heightfield dump of 36_49 without the option. The four axes are therefore unchanged.

### Phase 3 Results: Format and Per-Class Lengths

Since 2026-12-15 `--swim-depth` under `--obstacle-rule surfaces` writes water into the tiles. Accepted by the user and read by the runtime since [phase 4](#phase-4-results-travel-time):

- **Triangle codes 2 and 3** are swum and deep water. A triangle takes the class most of its walkable samples have, water on a tie. A triangle on a shore that is steep and partly dry keeps its steep code, since leaving the water there means climbing it: routes can slide into the water but not climb out.
- **Merged water.** A block of cells wholly of one water class merges whatever its bed, as the surface is flat. Its cell map value is its level plus 8 times its code minus one: 1 to 7 ground, 9 to 15 swum, 17 to 23 deep. Fine records start at 24 instead of 8, with or without `--swim-depth`, so one comparison still tells a merged leaf from a fine group.
- **Layer pieces need no class:** swum water is always its column's base floor, so it is ground in the format, never a layer.
- **Gaps and hazards.** Samples of water that ends more than step height above its neighbor, where the client's liquid layer stops or at a waterfall, are masked out, as are samples under a hazard, so no triangle crosses them.
- **Cluster edges.** The upper bits of a cluster's entrance count, from bit 12, say how its edges are stored: 0 all walked, 1 all swum, 2 all deep, each in today's 3 bytes; 3 walked and swum, 5 bytes: target and walked length as today, then a uint16 swum length; 4 any mix with deep water, 7 bytes, with a uint16 deep length more. Lengths are in eighths of a yard. Where the cheapest path depends on the speeds, several edges share a target, and the runtime takes the cheapest.
- **Compiled speed ratios.** Edges are searched at run-to-swim ratios of 0.75, 1.48 and 3.0, from aquatic form to a fast mount, and at deep water penalties of 1.5, 4 and 10, and a further edge is kept only where no kept one is within the pruning tolerance of 2 yd plus 3%. On map 2991 the mean excess over the exact cost between entrances of clusters with water is 3.3 to 4.1% at ten ratios from 0.75 to 4; five ratios with a tolerance of 0.5 yd plus 1% give 3.1 to 4.0% for 11% more edges in those clusters. Nearly all of the excess comes from the pruning that clusters without water have too.
- **Entrances** join only border portals with the same classes on both sides.

One pass of each map, without [Steep Exceptions](#steep-exceptions), which need the phase 4 runtime, against the current data, which holds 1.2 MiB of them:

| Axis | Current data | With water |
| --- | --- | --- |
| Initial footprint, Azeroth | 93.8 MiB | 84.4 MiB |
| Initial footprint, Kalimdor | 123.5 MiB | 111.6 MiB |
| Initial footprint, 2991 | 4.6 MiB | 4.7 MiB |
| Disk, Azeroth | 243.9 MiB | 220.9 MiB |
| Disk, Kalimdor | 317.0 MiB | 288.5 MiB |
| Disk, 2991 | 11.8 MiB | 11.9 MiB |
| Disk, all data | 572.7 MiB | 521.3 MiB |

- **Both large maps shrink,** because open water merges where its bed stayed fine: `fineTriangles` falls by 21% on Azeroth and 20% on Kalimdor. The cluster graphs shrink by 1 and 3% despite the longer edges, and grow by 18% on 2991. Search time and memory per query are in [Phase 4 Results](#phase-4-results-travel-time).
- **Extra edges** are 4.4% of all edges on Azeroth, 4.0% on Kalimdor and 3.7% on 2991.
- **Limits hold.** The largest cluster has 241 entrances on Azeroth, 446 on Kalimdor, as before, and 179 on 2991, of 512. No sample pair where water ends above its neighbor is left across a tile seam.
- **Steep shores** are common: 61,308 of 158,234 shore triangles on Azeroth and 62,213 of 206,360 on Kalimdor. [Phase 4](#phase-4-results-travel-time) checks whether they close off water that players do leave on foot.
- Every tile passes a copy of `tests/validate_tile.lua` adapted to the format.

### Phase 4 Results: Travel Time

Since 2026-12-15 the runtime reads the water and searches by travel time, as described in [Travel Time](path-search.md#travel-time). `FindPath` and `FindPathAsync` take optional speeds, `PathCost.TRAVEL_TIME` replaces `PLANAR_DISTANCE`, and `GetPathTime` returns a route's time and its longest stretch of deep water. The default deep water penalty is 4 (accepted by the user, 2026-12-15).

`tools/benchmarks/measure.lua` on Azeroth (median of 11 warm runs, desktop Lua 5.1), the previous runtime on the data without water against this one on the first pass with water, which lacks the 1.2 MiB of steep exceptions on all maps:

| Axis | Before | With water and time |
| --- | --- | --- |
| stormwind-blackrock | 235 ms, 22.74 MiB | 232 ms, 20.01 MiB |
| stratholme-thandol | 331 ms, 26.51 MiB | 361 ms, 27.22 MiB |
| plaguelands-stranglethorn | 1,537 ms, 97.12 MiB | 1,690 ms, 92.74 MiB |
| Initial footprint | 93.7 MiB | 84.6 MiB |
| Disk, Azeroth | 243.9 MiB | 220.9 MiB |

- **Two routes are slower,** by 9 and 10%, and one takes 3% more memory. The routes themselves differ, and the likely causes, not separated, are the multiplication by a pace at each step, edges with several lengths, and smoothing, which compares times where a segment crosses water.
- **Speeds change the routes.** On stormwind-blackrock a walker swims 157 yd and takes 791 s, a rider at 14 yd/s goes around and swims 9 yd, and a swimmer at 10 yd/s swims 1,311 yd. Plaguelands-stranglethorn takes a walker 3,101 s.
- **Near the exact optimum.** Against the flat portal search on map 2991, the routes that swim (85 to 102 of 256 found, up to 500 yd apart) take 0.5 to 1.0% longer in the mean, at most 13%, for a walker, a rider and a fast swimmer. On stormwind-blackrock the flat search finds 784 s against 791 s.
- **No verification failure** in 4,000 random queries on map 2991, compiled with its steep exceptions.

**Steep shores trap swimmers.** From random water to ground 10 to 60 yd away, 22 of 400 pairs on map 2991 and 53 of 400 on Azeroth have a route into the water and none out of it, and for 28 and 34 more the way out takes over 30 s longer than the way in. Some of the ground may be cliff tops that no route reaches; they were not told apart. The slopes are real: of 4,540 steep shore triangles on map 2991, 63% are steeper than 60 degrees. Measured from the swim floor to the triangle's highest dry sample, 19% rise within step height, 35% within the 2.0 yd or so that a jump out of the water reaches, and 65% higher. Leaving the water over the low ones waits for [Jumps and Drops](#jumps-and-drops), as decided.

### Phase 5 Results: Data With Water

All three maps were compiled in two passes on 2026-12-15 with `--swim-depth 1.52`, which `compile_all_tiles.ps1` now passes, and `data/` holds the result. Against the data and runtime before step 2:

| Axis | Before | Now |
| --- | --- | --- |
| stormwind-blackrock | 235 ms, 22.74 MiB | 238 ms, 20.07 MiB |
| stratholme-thandol | 331 ms, 26.51 MiB | 374 ms, 27.34 MiB |
| plaguelands-stranglethorn | 1,537 ms, 97.12 MiB | 1,727 ms, 92.97 MiB |
| Initial footprint, Azeroth / Kalimdor / 2991 | 93.8 / 123.5 / 4.6 MiB | 85.1 / 112.3 / 4.7 MiB |
| Disk, Azeroth / Kalimdor / 2991 | 243.9 / 317.0 / 11.8 MiB | 221.8 / 290.3 / 11.9 MiB |

- **Two routes are 12 to 13% slower to find,** for the reasons given in phase 4, and 2,000 random queries on Azeroth take 46.8 s instead of 38.4 s, partly because 173 more of them have a route. Not tuned yet.
- **More places are reachable.** Of 10,000 random queries up to 600 yd apart, 7,923 find a route on Azeroth (7,079 before), 7,778 on Kalimdor (7,013) and 3,385 on 2991 (3,343).
- **Checks.** Every tile passes `tests/validate_tile.lua`, no steep portal pair disagrees with the data, and no route of 12,000 random queries on each large map, or of 14,000 on map 2991, fails verification.

### Straightened Lengths

On foot, Stormwind to Blackrock swam across the lake in Redridge although the bridge is 2.2 s faster. Cluster edges stored the length of the path between portal midpoints, which zigzags from cell to cell, and the route is straightened only after the search has chosen it. The excess depends on the ground: 4% by the lake, whose open water is large cells, and 7% by the bridge, so the search compared 137.4 s with 139.5 s where the finished routes take 132.1 s and 129.9 s.

Since 2026-12-15 the compiler straightens the path of every entrance pair as the runtime's `SmoothPath` does, with the same tests for ground, masked cells, steep triangles, layer pieces and time in water, and stores the length of the result. The data format is unchanged. Two values were tuned with it, on 40 tiles between Stormwind and Blackrock and 257 random routes at each of two speeds, against the fastest route any variant found:

| Edge pruning | Mean excess time | Cluster graph |
| --- | --- | --- |
| 2 yd + 3%, zigzag lengths | 0.61% | 1.41 MB |
| 2 yd + 3% | 0.52% | 1.07 MB |
| 1 yd + 1%, adopted | 0.26% | 1.59 MB |
| 0.5 yd + 0.5% | 0.22% | 2.00 MB |
| 0.25 yd + 0.2% | 0.17% | 2.31 MB |

- **Pruning** at 2 yd plus 3% drops too much once lengths are straight, since a detour through another entrance is then rarely much longer, and the allowances add up along a route.
- **Swimming counts 1% more than its real time** (`TRAVEL.SWIM_PENALTY`), so that the dry route wins a near tie; reported times leave it out. With straightened lengths that decides the Redridge crossing for the bridge. Penalties of 2 to 5% changed at most 3 of 170 random routes at either speed, so it stays at 1%.

On the whole maps, with the same runtime:

| Axis | Zigzag lengths | Straightened |
| --- | --- | --- |
| stormwind-blackrock | 349 ms, 20.07 MiB | 341 ms, 20.64 MiB |
| stratholme-thandol | 504 ms, 27.34 MiB | 501 ms, 28.72 MiB |
| plaguelands-stranglethorn | 2,408 ms, 93.10 MiB | 2,269 ms, 85.37 MiB |
| Initial footprint, Azeroth / Kalimdor / 2991 | 85.0 / 111.8 / 4.9 MiB | 86.2 / 113.4 / 5.0 MiB |
| Disk, Azeroth / Kalimdor / 2991 | 221.8 / 290.3 / 11.9 MiB | 224.4 / 293.5 / 12.1 MiB |

The footprint and disk grow by about 1% because pruning keeps more edges, 10% more on Azeroth. The search's estimate now exceeds the finished route by about 1% instead of 9 to 10%, and straightening adds 12 s to a 17 minute compile. `data/` holds all three maps compiled this way. Every tile passes `tests/validate_tile.lua`, no steep portal pair disagrees with the data, and 10,500 random queries over the three maps find the same number of routes as before, 0.2% faster in total, with no verification failure.

**Lines along a cell edge (2026-12-16).** The compiler's segment test left out two checks of the runtime's `IsSegmentWalkable`: a segment along a cell line is also checked 0.005 yd to each side, and a piece on a leaf's diagonal against both triangles. Cluster borders are cell lines, so many edges were stored at the length of a line the runtime refuses, and the search chose moves that were far longer to walk. On Stormwind to Blackrock an edge of 4.2 yd near worldX −9600, worldY −1640 was walked as a loop of about 95 yd, which smoothing cut down to a visible curl. With both checks in the compiler the curl is gone and the route takes 785.0 s instead of 789.8 s at default speeds. Of the straight Azeroth edges along a line, in clusters without water, the runtime refuses 1,158 of 221,909 instead of 33,621 of 254,340. Walking about 1% of the edges of those clusters as the runtime does, 18 are over 10% plus 2 yd longer than stored instead of 177, the worst by 29 yd instead of 218. Giving the compiler the runtime's finer probe distances as well did not improve this meaningfully, so they were left alone.

| Axis | Before | With both checks |
| --- | --- | --- |
| stormwind-blackrock | 257 ms, 20.64 MiB | 257 ms, 20.60 MiB |
| stratholme-thandol | 387 ms, 28.71 MiB | 388 ms, 28.71 MiB |
| plaguelands-stranglethorn | 1,752 ms, 85.37 MiB | 1,698 ms, 84.95 MiB |
| Initial footprint, Azeroth / Kalimdor / 2991 | 86.2 / 113.4 / 5.0 MiB | 86.8 / 114.1 / 5.0 MiB |
| Disk, Azeroth / Kalimdor / 2991 | 224.4 / 293.5 / 12.1 MiB | 225.9 / 295.2 / 12.2 MiB |

The footprint and disk grow by 0.6 to 0.7% because pruning can no longer drop an edge in favor of a route that cannot be walked at its stored length. Only `clusterGraph` changes in the data. Every tile passes `tests/validate_tile.lua`, and 8,000 random queries over the three maps have the same outcomes as before, with no verification failure.

**Links touched without crossing (2026-12-16).** In the Eastern Plaguelands tunnel near worldX 2929, worldY −2696, the route from Stratholme to the Thandol Span overshot a link between two layer pieces by 4 yd and came back. The lengths there are right, and they make the search follow a row of links along a cell line, touching some without crossing. Smoothing let a segment end at such a link only on the piece the route had recorded for it, so it refused the straight line that arrives on the other piece. Route points at a link between two pieces now keep both, and `Surface.IsRouteSegmentWalkable`, which smoothing and verification share, accepts either. The route no longer doubles back there and takes 1,009.5 s instead of 1,010.3 s. Of 2,811 found routes in 4,500 random queries over the three maps, 25 get shorter, by up to 36 yd, one gets 0.5 yd longer, and no outcome changes. The compiler's straightening keeps the stricter rule, so a stored length can be slightly too long at such a link; the data is unchanged.

| Axis (Azeroth) | Before | Either piece |
| --- | --- | --- |
| stormwind-blackrock | 271 to 273 ms, 20.60 MiB | 267 to 275 ms, 20.62 MiB |
| stratholme-thandol | 413 to 416 ms, 28.71 MiB | 411 to 412 ms, 28.89 MiB |
| plaguelands-stranglethorn | 1,802 to 1,804 ms, 84.95 MiB | 1,808 to 1,813 ms, 85.59 MiB |
| Initial footprint | 86.8 MiB | 86.8 MiB |
| Disk | 225.9 MiB | 225.9 MiB |

Memory per query rises by up to 0.8%, for the second piece kept at each link point.

Not solved: smoothing can drop a waypoint but not move one, so a route may still clip water that a small bend would avoid. From Light's Hope Chapel to the Thandol Span it swims 30 yd near worldX 1006, worldY −2889, and no penalty up to 30% changes that. Moving the points where a route enters and leaves water is the next step.

### Lava and Slime

Whether lava and slime are passable could be a runtime choice. Storing them as their own classes costs no disk or memory, since the codes are reserved, and reading a per-query flag where a triangle's class is a liquid costs almost no CPU. The cluster graph is the obstacle: its edge costs and hub masks are computed offline under one assumption. If it is compiled with lava blocked, the abstract search cannot find routes that need lava even when lava is allowed; if it is compiled with lava passable, blocking lava at runtime makes the abstract routes fail during refinement and fall back to the slow flat search. Supporting both would need a second set of edges and hub masks for clusters that contain lava or slime.

Decision (2026-12-13): lava and slime are compiled as blocking for now, with their own classes, so that a runtime choice can be added later if the share of clusters it affects makes the second edge set affordable.

## Jumps and Drops

Players can jump over low, thin obstacles such as fences, jump up ledges and oversized stairs that are too high to walk up, and drop down from any height, taking fall damage past some height. A route that uses these is shorter, and without them some places are unreachable on the data even though players reach them easily.

The rules have the same shape as the steep rule, which lets a move go downhill but not uphill:

- **Step:** a rise up to the walkable step height is ordinary walking in both directions.
- **Jump up:** a rise above the step height and up to the jump height is passable in both directions, upward by jumping.
- **Drop:** a rise above the jump height is passable only downward, and only up to a safe fall height unless fall damage is allowed.
- **Jump over:** an obstacle whose top is below the jump height above the ground on both sides, and whose depth along the move fits within a jump's horizontal reach, is passable in both directions.

The search already handles one-way moves: steep triangles are directional, and the cluster graph's edges and hub masks are directed. A jumpable obstacle could be a cell class that a segment may cross only if its length through such cells fits in a jump; a ledge or drop is directional between neighboring leaves or layers, like a steep code's uphill direction. Jumps and drops should cost more time than walking the same distance, so that routes do not use them for trivial gains.

The step 1 heightfield holds what these rules need: the obstacle tops above the walkable surface on either side for jump-over, and the height difference between neighboring walkable tops, within or across layers, for ledges, stairs and drops. The rules can then reclassify those places without redoing the heightfield. Route consumers may also want jump and drop waypoints marked, so that a guide can tell the player to jump.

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

## Step 3: Off-Mesh Links

Each flight master becomes a link between the leaves at its position, with an edge per `TaxiPath` route. Flight time is not stored in the data and speed varies along a flight; a model fitted from logged flights, for example a fixed takeoff and landing overhead plus the flown length from `TaxiPathNode` over a cruise speed, or a cost per path segment if speed follows segment length, may avoid measuring every route. Which flight paths a character knows is only visible in game while the flight map is open, so the runtime needs the caller or a recorder to supply the usable nodes. Faction comes from the node data.

Links can make a route cheaper than the straight line, which breaks the current heuristic. Landmark distances computed offline over the graph with every possible link stay admissible for any subset of links. The hearthstone's destination depends on the character's bind point, so it needs its own bound.

## Backlog

- **Cell view in game**: a debug command that draws the cells around the player on the world map, colored by kind (ground, water, steep, absent, layer), so a wrong route can be checked on the spot. It has to stay limited to a small area, since a zone holds far too many cells to draw.

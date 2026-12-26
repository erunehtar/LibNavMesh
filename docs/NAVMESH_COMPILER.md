# Navmesh Compiler

`tools/compiler/navmesh_compile.cpp` turns exported terrain, placed objects and water into Lua data files that register with LibNavMesh. Each tile file stores an adaptive cell layout, a walkability code for every triangle the layout keeps at full resolution, the exact shape of walls and extra floors where objects stand, and the tile's part of the map's cluster graph. Heights are used only inside the compiler, which also traces where a player slides down steep ground. What the data models, and why, is in [WORLD_FEATURES.md](WORLD_FEATURES.md); terms such as leaf, cell map, portal and entrance are in the [glossary](GLOSSARY.md).

## Build and Run

In VS Code, run **Tasks: Run Task**, then **Compile exported terrain tiles**, and enter the product and version to compile. The task needs PowerShell 7 (`pwsh`), CMake and the Visual Studio 2022 C++ build tools. It runs `tools/compiler/compile_all_tiles.ps1`, which builds the compiler and compiles every `maps/<map>/adt_*.obj` of `export/<product>/<version>/` into `data/<product>/<version>/<map>/tile_<Y>_<X>.lua`, and the flights and transport stops of a map into `travel_links.lua` beside its tiles.

Only the selected build is compiled, and `data/tiles.xml` then includes only that build, because overlapping tiles of different builds cannot be registered together. Other builds in `export/` and `data/` are left untouched. The script also takes `-DataRoot <dir>`, to compile into another folder and compare it with `data/`. Map IDs come from `tools/compiler/map_ids.ps1`: 0 for `azeroth`, 1 for `kalimdor`, and the number itself for a folder named by one, as wow.export does when the client gives a map no directory name. Any other folder name fails; add its verified ID there. Exports with neither vertices nor faces are reported and skipped; malformed or unsupported geometry stops the task. Lua files that no current export represents are neither deleted nor included in the manifests.

To build the compiler by hand:

```powershell
$build = ".\tools\compiler\build"
cmake -S .\tools\compiler -B $build -G "Visual Studio 17 2022" -A x64
cmake --build $build --config Release
```

### Compiler Forms

```powershell
navmesh_compile --map-input <map-dir> --map-output <data-map-dir> --map-id <id> --source-product <product> --source-build <build> [--debug <dir>] [--report]
navmesh_compile --input <tile.obj> --debug <dir> [--report]
```

- **The map form** compiles every `adt_<Y>_<X>.obj` in the directory on all cores, joins the tiles and traces the slides between them, floods [reachability](WORLD_FEATURES.md#unreachable-ground) over the map, culls what it leaves unreached, adds the cluster graph, and writes the map's [travel links](#travel-links).
- **The tile form** inspects one tile: it prints its statistics and writes only debug output. It uses the placements of the tile and its eight neighbors and floods the tile alone, from open ground. It drops the layer pieces the flood leaves unreached but keeps all ground, since only the map form can tell whether ground is reachable.

`--debug <dir>` writes, for every tile with a blocked sample, `blocked_<Y>_<X>.bin`: a text header line `LNMBLOCKED 1 <originX> <originZ> <step> <side>`, then one bit per raster sample, row-major by Z then X, least significant bit first, set where the terrain has no walkable floor at its level. The tile form also writes:

- `surfaces_<Y>_<X>.obj`, in the terrain OBJ's frame, with the walkable floors of every cell holding collision as objects `layer0`, `layer1` and up, by their rank in their column from the bottom. Up to about 350 MB.
- `surfaces_<Y>_<X>.bin`: a text header line `LNMSURFACES 2 <originX> <originZ> <step> <side>`, then per raster sample, row-major by Z then X, a float32 ground height (NaN over a terrain hole), a uint8 floor count, a uint8 liquid class (0 shallow, 1 swum, 2 deep, 3 hazard, 255 none) and, per floor from the bottom, a float32 height and a uint32 component number within the tile. About 40 to 60 MB.

Keep the debug folder outside `data/`.

### Compile Time

Kalimdor takes the longest and needs the most memory. The compiler prints each stage's time and, under `Thread time`, how long all threads together spent in each part of the tile compile. What to keep in mind when changing it:

- **No C++ streams in threads.** Constructing a stream takes a lock shared by the whole process; one per OBJ line made 24 threads take over 20 s for tiles that 24 processes compiled in 0.7 s. Keep streams, and anything else that uses the C++ locale, out of code that runs per line or per value in the workers.
- **Each tile is rasterized once.** Its state at the cull point (columns, spans, floors, components, liquids) is written to a folder `navmesh_compile_<map>_<n>` in the system temp folder, compressed with zstd at level 1, which is about 5 times faster than zlib at its fastest level for a cache about 40% larger. Held in memory instead, even packed but not compressed, it would take over 30 GB. After the map-wide flood, the tiles with unreached ground or [corner contacts](WORLD_FEATURES.md#corner-contacts) across their borders resume from it to cull and encode again, and each file is deleted once its tile is done; the folder is removed when the compile ends. The cache reaches about 8 GB for Azeroth and about 11 GB for Kalimdor, so the temp drive needs room for it.
- **Tiles with unreached ground are encoded twice,** before the flood, because slides are traced on encoded tiles, and after it. Tracing slides on the cached raster instead would remove that, but `SlideTracer` would need a rewrite.
- **The [clearance](WORLD_FEATURES.md#clearance) encodes each tile several times,** once without it and again until every connection holds.

## Current Tile Schema

The compiler accepts terrain tiles with a 533⅓ yd horizontal extent, a 257-by-257 coordinate lattice, the checked four-pattern triangle topology, and at most 65,536 canonical triangle slots. It validates grid alignment, triangle mapping, duplicate slots, edge manifoldness, and fixed neighbor relationships; unsupported geometry fails explicitly.

The generated data has schema version 1. Each tile file calls `LibNavMesh.RegisterTile` with:

- `schemaVersion`, `sourceProduct` and `sourceBuild`: the data format and the client product and build the tile was compiled from. The runtime rejects another schema version, and the first registered tile sets the data source: a tile from another product or build is refused with `DATA_SOURCE_CONFLICT`, so embedded copies of different data versions cannot mix. Registering the same tile again succeeds, so several embedded copies can coexist; different data for a registered tile is refused.
- `mapID`, `tileY` and `tileX`: the exported map ID and tile `Y_X` identity.
- `originX` and `originZ`: the exported `X,Z` grid origin, exactly `(31 - tileY) * 533⅓` and `(31 - tileX) * 533⅓`. It comes from the tile index, as exported vertices are rounded. WoW planar `worldX` maps to exported `Z`; `worldY` maps to exported `X`. The grid spacing is the constant 533⅓/256 yd.
- `encoding`: `"zlib-base64"`, how the packed fields that follow are encoded. Without it, `RegisterTile` takes the fields as plain bytes, as the tests do.
- The packed fields below.

| Field | Record | Stores |
| --- | --- | --- |
| [`cellMap`](#cellmap) | 2 bytes per 2-by-2 group of cells | Whether the group is merged into a larger leaf, or where its triangle codes are |
| [`fineTriangles`](#finetriangles) | 4 bytes per fine group | The code of each triangle: absent, walkable or water |
| [`groupExtras`](#groupextras) | 16 bytes per extended group | Which ground mask and layer cell each of the group's cells uses |
| [`groundMasks`](#groundmasks) | 33 bytes per distinct mask | Where a player can stand on the ground of a cell, and which triangle sides are open |
| [`layerCells`](#layercells) | 10 bytes per cell with layers or links | Where the cell's layer pieces and links are |
| [`layerPieces`](#layerpieces) | 2 bytes per piece | The shape of a floor above or below the ground |
| [`layerMasks`](#layermasks) | 32 bytes per distinct mask | The samples a partial layer piece covers |
| [`layerLinks`](#layerlinks) | 4 bytes per link | Where a player can step between the ground and a piece, or between two pieces |
| [`linkGaps`](#linkgaps) | 6 bytes per gap | Where two linked nodes are next to each other but a step too high apart |
| [`slides`](#slides) | 6 bytes per slide | Where a player can slide down steep ground, and how far the fall is |
| [`clusterGraph`](#cluster-graph-layout) | variable | The tile's part of the map-wide search graph |
| [`clusterPaths`](#cluster-paths) | variable | The straightened path of every edge of the tile's cluster graph |
| [`landmarkTimes`](#landmark-times) | 4 bytes per entrance and landmark | Travel times between the tile's cluster entrances and the map's landmarks |

The fields from `groupExtras` to `slides` are left out of a tile that has no records for them. In every layout below, numbers of more than one byte are little-endian, byte offsets count from 0, and bit 0 is the least significant bit.

### Cells, Triangles and Samples

A tile has 128 by 128 cells, with `cellX` growing along exported X and `cellZ` along exported Z. The layouts share these numbers:

- **Group:** an aligned 2-by-2 block of cells, numbered `groupZ * 64 + groupX`, where `groupX` is `cellX / 2` rounded down.
- **Quadrant:** a cell's place in its group, `cellZ % 2 * 2 + cellX % 2`.
- **Triangle type:** a cell's two diagonals split it into four triangles, numbered by the cell side they touch: 0 is +X, 1 is +Z, 2 is −X and 3 is −Z.
- **Canonical triangle ID:** `type * 16,384 + cellZ * 128 + cellX`, 16 bits: `cellX` in bits 0–6, `cellZ` in bits 7–13 and the type in bits 14–15. A triangle of a merged leaf has the ID of the leaf's origin cell, the one with the lowest `cellX` and `cellZ`.
- **Sample:** a cell has 16 by 16 raster samples, about 0.26 yd apart, numbered `sampleZ * 16 + sampleX`. A sample belongs to the triangle that contains its center, and a sample on a diagonal to the lower type of the two.
- **Node:** a surface of a cell: 0 to 3 are its ground triangles by type, and 4 and up its layer pieces from the bottom up.

Which triangles are neighbors follows from these numbers, so it is not stored; the compiler checks it. The sides of a triangle are numbered 1 to 3, and each leads to one neighbor:

| Type | Side 1 | Side 2 | Side 3 |
| --- | --- | --- | --- |
| 0 (+X) | type 1, same cell | type 3, same cell | type 2, +X cell |
| 1 (+Z) | type 0, same cell | type 2, same cell | type 3, +Z cell |
| 2 (−X) | type 0, −X cell | type 1, same cell | type 3, same cell |
| 3 (−Z) | type 1, −Z cell | type 0, same cell | type 2, same cell |

### Field Encoding

Each packed field is compressed in the zlib format (Deflate with a checksum) at the highest level, then written as one Base64 string literal, so the files stay plain ASCII text for Git and addon-host scanners. The compiler decodes every field again as it writes it and stops if the bytes differ. `RegisterTile` decodes the fields as the tile loads, with the client's native `C_EncodingUtil.DecodeBase64` and `C_EncodingUtil.DecompressString`, so searches read the same plain bytes as if they had been stored directly. On a client without `C_EncodingUtil` it returns `UNSUPPORTED_CLIENT`. The byte layouts below describe the decoded fields.

### cellMap

8,192 bytes: one uint16 per group, in group order, so a group's value is at byte `group * 2`. It is the first thing read for any position.

| Value | Meaning |
| --- | --- |
| 0 | Fine group whose sixteen triangles are all absent; it has no record |
| 1–7 | Part of a merged leaf of walkable ground |
| 9–15 | Part of a merged leaf of swum water |
| 17–23 | Part of a merged leaf of deep water |
| 24 and up | Fine group; the value minus 24 is the index of its record in `fineTriangles` |

Values 8 and 16 are unused. For a merged leaf, the value splits into bits:

| Bits | Meaning |
| --- | --- |
| 0–2 | Level, 1 to 7: the leaf is a square of `2 ^ level` cells per side |
| 3–4 | Class: 0 ground, 1 swum water, 2 deep water. The leaf's four triangles all have the code `class + 1` |

Every group a merged leaf covers holds the same value. The leaf's origin cell is the cell's coordinates rounded down to a multiple of the leaf's size. See [Adaptive Cell Merging](#adaptive-cell-merging) for what may merge.

### fineTriangles

4 bytes per record: one per cell of the group, in quadrant order. Each holds the cell's four triangle codes, 2 bits each:

| Byte | Cell of the group |
| --- | --- |
| 0 | Quadrant 0: even `cellX`, even `cellZ` |
| 1 | Quadrant 1: odd `cellX`, even `cellZ` |
| 2 | Quadrant 2: even `cellX`, odd `cellZ` |
| 3 | Quadrant 3: odd `cellX`, odd `cellZ` |

| Bits | 0–1 | 2–3 | 4–5 | 6–7 |
| --- | --- | --- | --- | --- |
| Triangle | Type 0 | Type 1 | Type 2 | Type 3 |

A group has a record when it is fine and has a present triangle or [surface fields](#surface-fields). The triangle code says whether a player can be on the triangle and how they move there:

| Code | Meaning |
| --- | --- |
| 0 | Absent: no terrain, a missing height, steep ground of 50 degrees or more, or no sample a player can stand on |
| 1 | Walkable in every direction: not steep, or steep terrain under a gentle floor (see [Buried Cliffs](WORLD_FEATURES.md#buried-cliffs)) |
| 2 | Water the player swims in |
| 3 | Deep water, where the player fatigues |

For example, the byte `D5` is binary `11 01 01 01`: types 0, 1 and 2 are walkable and type 3 is deep water. Steep ground is stored as absent, because a player can neither walk nor stop on it; the ways down it are in [`slides`](#slides).

### Adaptive Cell Merging

Aligned 2-by-2, 4-by-4, … 128-by-128 blocks of cells collapse into one larger cell, keeping the four-triangle layout, but only when every fine triangle inside, and each of the four larger triangles, is present, has heights, and is below the steep limit. A block wholly of one water class merges whatever its bed. Steep, borderline and incomplete areas, and cells with a ground mask, layer pieces, links or a carved triangle, stay at full resolution. The classification of every point is therefore unchanged.

The runtime relies on this rule: a merged leaf has no stored code and is treated as present and not steep. Merging is also what keeps the data small, since only fine cells carry triangle codes. Triangles keep the canonical ID of their block's origin cell. Neighbors across a size change are found by walking the shared edge; 96.5% of leaf sides have one neighbor.

### Surface Fields

These fields describe what the terrain triangles cannot: walls and objects standing on the ground, and floors above or below it. The groups of cells with a ground mask, layer pieces or links are *extended*. They always have a record in `fineTriangles`, even over a terrain hole, and their records come first, in cell-map order, before the other records in cell-map order. The runtime tells an extended record by its index: it is below `#groupExtras / 16`.

A cell's surface data is reached in steps: `cellMap` gives the group's record, the same record index in `groupExtras` gives the cell's ground mask and layer cell, and the layer cell gives its pieces and links.

#### groupExtras

16 bytes per extended record, eight uint16 numbers: first the ground masks of the group's four cells, then their layer cells.

| Bytes | Meaning |
| --- | --- |
| 0–1, 2–3, 4–5, 6–7 | Ground mask number of quadrants 0, 1, 2 and 3 |
| 8–9, 10–11, 12–13, 14–15 | Layer cell number of quadrants 0, 1, 2 and 3 |

A number is the 1-based record in `groundMasks` or `layerCells`. Ground mask 0 means that every present triangle of the cell is walkable throughout, and layer cell 0 that the cell has no pieces or links.

#### groundMasks

33 bytes per distinct mask of the tile; cells with the same mask share a record.

**Bytes 0–31, standing room.** One bit per sample, set where a player can stand at terrain level, other than on ground that is stored as a [layer piece](#layerpieces). Sample (`sampleX`, `sampleZ`) is bit `sampleX % 8` of byte `sampleZ * 2 + floor(sampleX / 8)`, so each row of samples along X takes two bytes: the even byte holds `sampleX` 0–7 and the odd byte 8–15. A segment may cross the cell only over set samples, and an endpoint on a clear sample is moved.

**Byte 32, open sides.** One bit per pair of neighboring triangles, set where a player can walk between them: the largest walkable pieces of the two touch. The portal search reads this byte instead of the samples.

| Bit | Side |
| --- | --- |
| 0 | Type 0 to the +X cell |
| 1 | Type 1 to the +Z cell |
| 2 | Type 2 to the −X cell |
| 3 | Type 3 to the −Z cell |
| 4 | Type 0 to type 1 of the same cell |
| 5 | Type 1 to type 2 |
| 6 | Type 2 to type 3 |
| 7 | Type 3 to type 0 |

#### layerCells

10 bytes per cell with layer pieces or links, in the order the extended records name them.

| Bytes | Type | Meaning |
| --- | --- | --- |
| 0–1 | uint16 | The cell, `cellZ * 128 + cellX`: `cellX` in bits 0–6, `cellZ` in bits 7–13, bits 14–15 zero |
| 2–3 | uint16 | Index of its first piece in `layerPieces`, from 0 |
| 4 | uint8 | Number of pieces, at most 252 |
| 5–7 | uint24 | Index of its first link in `layerLinks`, from 0 |
| 8–9 | uint16 | Number of links |

The cell is stored so that a link's cell can be found from the link's index alone, which a link portal key needs.

#### layerPieces

2 bytes per piece, a uint16: the mask number in bits 0–13 and the movement class in bits 14–15. Mask number 0 means that the piece covers every sample of its cell; any other number is the 1-based record in `layerMasks`, so a tile holds at most 16,383 partial masks. The class is 0 where the piece is walked, 1 where it is swum and 2 in deep water; 3 is not used. Ground takes its triangle's class; the swim floor of [WMO water](WORLD_FEATURES.md#water-in-the-data) is always 1. A piece is one connected floor of a cell away from terrain level, such as a bridge deck, ground that a route needs outside its triangle's largest walkable piece or touching other ground only at a [corner](WORLD_FEATURES.md#corner-contacts), or a floor covering part of a steep triangle (see [Walkable Surfaces](WORLD_FEATURES.md#step-1-walkable-surfaces)). The pieces of a cell are stored from the bottom up, and the k-th, from 0, is the cell's node `4 + k`. Pieces are walkable in every direction; their heights are not stored.

#### layerMasks

32 bytes per distinct partial piece: one bit per sample, set where the piece has floor, laid out as bytes 0–31 of a [ground mask](#groundmasks).

#### layerLinks

4 bytes per link, grouped by cell and sorted by source, direction and target within it. A link is a place where a player can step between two nodes, at least one of which is a layer piece.

| Bytes | Type | Meaning |
| --- | --- | --- |
| 0 | uint8 | Source node, in the link's own cell |
| 1–2 | uint16 | Bits 0–2: direction to the target's cell. Bits 3–15: target node in that cell |
| 3 | uint8 | Sample of the source's cell where the link crosses: `sampleX` in bits 0–3, `sampleZ` in bits 4–7 |

| Direction | 0 | 1 | 2 | 3 | 4 |
| --- | --- | --- | --- | --- | --- |
| Target's cell | same cell | +X | +Z | −X | −Z |

Directions 5 to 7 are unused. The other sample of a crossing is the facing one in the target's cell. Both cells store the link, each as its own source, also across a tile border. A ground triangle's link crosses in a triangle that is present: half a sample from its sample's center toward the neighbor lies in the closed region of the link's own triangle or, beside a diagonal of the cell, of another triangle with a code other than 0. The compiler takes a crossing in the link's own triangle where there is one.

The sample is only where the search's portal lies. The nodes of a link touch wherever they hold neighboring samples, and a segment may step from one to the other at any of them, except at a [link gap](#linkgaps).

#### linkGaps

6 bytes per gap, sorted by cell, then sample, source, side and target. A gap is a pair of neighboring samples held by two linked nodes whose floors lie more than a step apart there, such as beside a ramp that rises off the ground it starts on. Tiles store no heights, so without gaps the runtime could not tell such a place from one where a player can step across. Only pairs of linked nodes are stored, as no segment steps between others.

| Bytes | Type | Meaning |
| --- | --- | --- |
| 0–1 | uint16 | Cell of the source's sample, `cellZ * 128 + cellX` |
| 2 | uint8 | That sample, as in `layerLinks` |
| 3 | uint8 | Source node |
| 4–5 | uint16 | Bits 0–2: side the neighboring sample lies on, 1 to 4 as the directions above, also within the cell. Bits 3–15: target node in the neighboring sample's cell |

Each gap is stored twice, once from either side, also across a tile border. A ground node here means any ground of that triangle in the mask, not only its largest piece.

#### slides

Each slide is a one-way move down steep ground: from its mouth, a sample at the edge of the gentle ground above, to its landing, a sample on the first gentle ground below (see [Slides](WORLD_FEATURES.md#slides)). The field starts with 32 bytes, sixteen uint16, one per cluster in order: the index of the cluster's first slide, from 0. A cluster's slides end where the next cluster's start, and the last cluster's at the end of the field. A slide belongs to the cluster its mouth lies in. Its 6 bytes are two uint24:

| Bits | Bytes 0–2 | Bytes 3–5 |
| --- | --- | --- |
| 0–8 | Mouth's sample X within the cluster, 0 to 511 | Landing's sample X minus the mouth's, plus 256 |
| 9–17 | Mouth's sample Z within the cluster, 0 to 511 | Landing's sample Z minus the mouth's, plus 256 |
| 18–23 | Low 6 bits of the drop | High 6 bits of the drop |

The drop is in 1/32 yd, rounded up, so that a fall is never stored shorter than it is. It is always less than 82 yd. A landing can lie on a neighboring tile. Both ends lie on a triangle with a code other than 0, on a sample of its largest piece where the cell has a ground mask.

### Cluster Graph Layout

The tile is divided into 4 by 4 clusters of 32 by 32 cells, numbered `floor(cellZ / 32) * 4 + floor(cellX / 32)`. For each, `clusterGraph` stores its entrances and the lengths of the paths between them, which the abstract search follows instead of single triangles.

**Bytes 0–63** are sixteen uint32 byte offsets, one per cluster in order, from the start of the field to the cluster's block. A block holds, in this order, for `n` entrances:

| Size | Type | Meaning |
| --- | --- | --- |
| 2 bytes | uint16 | Bits 0–11: number of entrances, `n`. Bits 12–14: edge mode, 0 to 4. Bit 15: 1 when the entrances count their edges per fall tier |
| 4 × `n` bytes | uint32 each | Portal key of each entrance |
| 16 × `n` bytes | eight uint16 each | Hub masks of each entrance, for each fall tier from the lowest: the hubs it can reach, then the hubs that can reach it |
| the rest | | For each entrance, its edge counts, then its edges |

**Portal key.** Bits 30 and 31 tell the three kinds apart.

| Bits | Triangle side (both 0) | Link (bit 30 is 1) |
| --- | --- | --- |
| 0–1 | Side, 1 to 3 | Bits 0–17: index of the link in the tile's `layerLinks` |
| 2–17 | Canonical ID of the triangle that owns the portal | (as above) |
| 18–23 | `tileX` of the owner | `tileX` of the owner |
| 24–29 | `tileY` of the owner | `tileY` of the owner |

A slide has bit 31 set. Its bits 0–13 are its index in its cluster, bits 14–17 the cluster, and bits 18–29 its tile as above. A slide that starts in one cluster and lands in another is an entrance of both: the first has edges to it, the second edges from it.

Two leaves share a portal, and one owns it: the smaller triangle, or the one with the lower key when both have the same size; for a link, the layer piece, or the lower-keyed of two pieces. An entrance lies on the border of two clusters and is listed in both, so its owner can be in a neighboring tile. See [Walkable Surfaces](PATH_SEARCH.md#walkable-surfaces).

**Fall tiers.** The graph is built for four fall limits: 13, 30, 65 and 82 yd. An edge belongs to the lowest tier whose limit is above every fall on its path. An entrance's edges are sorted by tier. When bit 15 of the cluster's first uint16 is set, four uint16 counts come before them, the number of edges up to and including each tier; otherwise all its edges are of the first tier and one uint16 counts them. The search reads the edges up to its own tier and stops.

**Hub masks.** Bit `h` stands for the map's `h`-th largest hub at that tier, from 0. The search compares the masks of two entrances to tell whether a route between them exists; an entrance whose own two masks share a bit belongs to that hub (see [Reachability Hubs](PATH_SEARCH.md#reachability-hubs)).

**Edges.** An edge is a one-way path from the entrance to another one of the cluster. Its first 3 bytes are a uint24:

| Bits | Meaning |
| --- | --- |
| 0–8 | Target: index of the entrance in this block, from 0 |
| 9–23 | Length, in eighths of a yard |

The cluster's edge mode says what the length measures and what follows it:

| Mode | Bytes per edge | Bytes 0–2: target and length | Bytes 3–4 | Bytes 5–6 |
| --- | --- | --- | --- | --- |
| 0 | 3 | Walked | | |
| 1 | 3 | Swum | | |
| 2 | 3 | In deep water | | |
| 3 | 5 | Walked | Swum, uint16 | |
| 4 | 7 | Walked | Swum, uint16 | In deep water, uint16 |

All lengths are in eighths of a yard. The search multiplies each by the player's pace for that kind of movement. Several edges may lead to the same target where the cheapest path depends on the player's speeds.

A cluster may have at most 512 entrances and an edge's first length may be at most 32,767 eighths (4,095.875 yd); the compiler stops with an error naming the tile and cluster if either limit is exceeded. A map is searched hierarchically only when every registered tile of it carries a cluster graph.

### Cluster Paths

`clusterPaths` stores, for every edge of `clusterGraph`, the path the compiler straightened to measure it (see [Straightened Lengths](WORLD_FEATURES.md#straightened-lengths)), so a query follows it instead of searching the cluster again. A path runs from the source entrance's crossing to the target's; only the points between them are stored, since the runtime places the entrances itself. Every segment of a stored path passes the runtime's segment test: the compiler places crossings as the runtime does, and a step between two crossings that a straight segment cannot cross is walked over the samples of its leaf, as route assembly walks it. A path with a step that no such walk crosses is not stored. A path that ends with a slide into another cluster stops before the slide's mouth, which the runtime adds.

**Bytes 0–63** are sixteen uint32 byte offsets, one per cluster in order, from the start of the field to the cluster's block. A block holds, for the `n` entrances of the cluster in `clusterGraph`, `n` uint32 byte offsets from the start of the field to each entrance's first path, then the paths of its edges, in the order of its edges in `clusterGraph`. A path is:

| Size | Type | Meaning |
| --- | --- | --- |
| 2 bytes | uint16 | Bits 0–13: number of inner points, `m`. Bit 14 alone: no path is stored, and the runtime searches the hop. Bit 15: the two surfaces below follow |
| 4 bytes | two uint16 | Only with bit 15: the surface the path leaves its source entrance on, and the one it reaches its target on |
| the rest | | `m` points |

A point is two uint16, then two more when bit 15 of the second is set:

| Size | Meaning |
| --- | --- |
| 2 bytes | Bits 0–14: X from the cluster's corner, in 64ths of a raster sample. Bit 15: the mouth of a slide, whose landing is the next point |
| 2 bytes | Bits 0–14: Z from the cluster's corner, in 64ths of a raster sample. Bit 15: the two surfaces below follow |
| 4 bytes | The surface the path reaches the point on, then the one it leaves it on |

Without the surfaces, both are the ground. A stored surface is 0 for the ground, else 1 + the piece's cell in the cluster, `(cellZ % 32) * 32 + cellX % 32`, times 64, plus its piece number from 0; a piece number above 62 cannot be stored. Portal midpoints and sample centers fall exactly on the 1/64-sample grid; a crossing on a half-diagonal is rounded to it, within 0.002 yd. A point where the surface changes, other than a slide's two ends, is a link crossing, which lies on both. The compiler marks a path missing when a point lies outside the cluster or a piece cannot be stored.

### Landmark Times

`landmarkTimes` stores the travel time of every cluster entrance from and to each of the map's landmarks, which the abstract search uses to bound the time left (see [Landmarks](PATH_SEARCH.md#landmarks)).

| Bytes | Type | Meaning |
| --- | --- | --- |
| 0–1 | uint16 | Number of landmarks, `k`: 8, or fewer on a map with fewer entrances to choose from |
| 2–3 | uint16 | Time unit in milliseconds, the smallest in which the map's longest time fits |
| 4–67 | sixteen uint32 | Byte offset from the start of the field to each cluster's block |
| the rest | | Per cluster, for each entrance in the order of `clusterGraph`, `k` pairs of uint16: the time from the landmark, then the time to it; 65535 where there is no way |

The count and the unit are the same in every tile of a map. An entrance is listed in both its clusters, so its times are stored twice, which lets the search find them from the entrance's index alone.

**Times** follow the edges of every fall tier, with their stored lengths, at 7 yd/s walking and 4.7222218513489 yd/s swimming, with the 1% swimming penalty and 4 times the cost in deep water. These are the runtime's defaults, and `LANDMARK.PACES` in the library must match them.

**Choosing the landmarks.** The compiler spreads 32 candidates over the map's largest hub, links and slides left out, each the entrance farthest by travel time from those before it. It then finds the times of up to 120 training routes, from 40 random entrances to two random ones each and to one 60 to 900 s away, and works out which candidates would save each entrance their searches expand. It keeps 8, one at a time, each the one that saves the largest share on top of those already kept, with every route counting the same. The random seed is fixed, so a map always compiles to the same data.

### Travel Links

`travel_links.lua` holds the flights within a map, the stops of transports on it, and what bounds the walks to and from both, for the [travel link search](WORLD_FEATURES.md#travel-link-search). It calls `LibNavMesh.RegisterTravelLinks` with `schemaVersion`, `sourceProduct`, `sourceBuild`, `mapID` and `encoding`, as a tile has them, and:

| Field | Type | Stores |
| --- | --- | --- |
| `flightPoints` | 4 numbers per flight point, by ascending ID | `TaxiNodes` ID; worldX and worldY of the place where a walk to it ends; leaf key of the layer piece it is on, or 0 on the ground |
| `flights` | 3 integers per flight | IDs of the flight points it leaves and reaches, and its length in yards along the points of `TaxiPathNode` |
| `transportStops` | 8 numbers per stop, by path and place in the loop | `TaxiPath` ID; number of the stop in the loop, from 1; stops of the loop; worldX and worldY of the boarding point; its leaf key, as for flight points; yards to the next stop; seconds the vehicle waits there |
| `timeUnit` | integer | Milliseconds per unit of the times below, the smallest in which the longest fits |
| `landmarkTimes` | packed, 4 uint16 per flight point, then per stop, and [landmark](#landmark-times) | Bounds on walks to and from it |
| `walkTimes` | packed, 1 uint16 per ordered pair | Walking time from each flight point and stop to each, flight points first, row by row; 0 from one to itself |

- **Flight points** are those with a flight. A walk ends at the center of the sample nearest to the flight master's position on the floor they stand on, among samples of a node the search reaches, at most 10 yd away; on the ground, samples on a cell's diagonal are passed over, as the runtime may put them in either triangle. A flight point without such a sample is reported and left out with its flights.
- **Stops** are those of every `TaxiPath` with two or more, in service or not, which the library decides. How the way to the next stop is measured and the boarding point found is in [Transport Links](WORLD_FEATURES.md#transport-links). A stop without a boarding point is reported and left out, and the library then does not use its transport. Stops do not seed [reachability](WORLD_FEATURES.md#unreachable-ground).
- **`landmarkTimes`**, for a flight point or stop `p` and a landmark `L`: the time from `L` to `p`; the time from `p`'s surroundings to `L` that a walk to `p` may count on; then, for walks that start at `p`, the same from `L`, and the time from `p` to `L`. A walk from `v` to `p` takes at least `time(L, p) - time(L, v)` by the first and `time(v, L)` less the second; a walk from `p` to `t` at least `time(L, t)` less the third and the fourth less `time(t, L)`.
- **`walkTimes`** of two flight points in one cluster are the straight line's, since a walk between them may pass no entrance.
- **All are lower bounds on walks**, at the paces of the landmark times and over the edges and slides of every fall tier, rounded so that no bound grows. 65535 means no bound in `landmarkTimes` and no way in `walkTimes`.

### Field Budget

Generated data is loaded in full when the addon loads, so every byte of a tile costs memory for the whole session. Each field has to earn its place by speeding up a search phase or by being needed for correct routes. Decoded bytes per tile, averaged over Azeroth's 736 tiles:

| Field | Bytes per tile | Read by |
| --- | --- | --- |
| `clusterPaths` | 44,863 | Hop expansion: replaces the hop portal searches and most of route assembly |
| `clusterGraph` | 16,403 | Endpoint floods, abstract search |
| `groundMasks` | 16,978 | Endpoint location, portal searches, route assembly, segment walks |
| `layerMasks` | 11,522 | Endpoint location, route assembly, segment walks |
| `cellMap` | 8,192 | Every phase except the abstract search |
| `landmarkTimes` | 7,174 | Abstract search: 58 to 95% fewer instructions in that phase, 17 to 20% fewer per query |
| `layerLinks` | 6,709 | Portal searches, segment walks |
| `groupExtras` | 5,032 | Every phase that reads a mask or a layer |
| `layerCells` | 3,877 | Every phase that reads a layer |
| `fineTriangles` | 2,448 | Endpoint location, leaf walkability in portal searches, segment walks |
| `slides` | 1,439 | Portal searches, cluster graph endpoints, route assembly |
| `layerPieces` | 1,010 | Every phase that reads a layer |
| `linkGaps` | 142 | Segment walks; needed for correct routes, it speeds up nothing |

| | Azeroth | Kalimdor | 2991 |
| --- | --- | --- | --- |
| Memory once loaded | 88.2 MiB | 97.1 MiB | 4.9 MiB |
| Disk | 37.9 MiB | 42.2 MiB | 1.9 MiB |

A new field, or a field that grows, must state its measured bytes per tile here, the phase it speeds up and by how much, measured on the [benchmark routes](PATH_SEARCH_OPTIMIZATION.md#benchmark-routes). It must be read directly at search time, without decoding into larger tables, and data that can be resolved offline should be folded into existing codes by the compiler rather than shipped for the runtime to evaluate.

## Placed Objects

**Inputs.** Each `adt_<Y>_<X>_ModelPlacementInformation.csv` row names a model OBJ relative to the CSV; its collision mesh is the `.phys.obj` beside it. A row without one has no collision and is skipped and counted; an empty `.phys.obj` (bushes, plants, critters) is loaded and skipped. Rows repeated in several tiles' files are kept once, by `Type` and `ModelId`. A WMO's collision mesh excludes its doodads, so when a `<wmo>_ModelPlacementInformation.csv` exists beside the WMO's OBJ, its rows are placed too. A WMO's `<wmo>.liquid.json` beside its OBJ holds its liquid, read once per placement after the liquid types. Each distinct mesh is read once, on all cores, and shared by its placements.

**Transforms.** Rows use wow.export's Blender convention: the model OBJ's `(x, y, z)` is the native Z-up `(x, -z, y)`; it is scaled by `ScaleFactor`, rotated by the Euler angles (`RotationZ`, `RotationX`, `RotationY + 90`) in degrees, applied about X, then Y, then Z, and moved to (`17066.667 − PositionX`, `−(17066.667 − PositionZ)`, `PositionY`). The result `(x, y, z)` is the terrain frame's `(x, z, −y)`, that is exported X, height and Z. A WMO doodad row is placed by its quaternion (`RotationW`, `RotationX`, `RotationY`, `RotationZ`), scale and position in the WMO's native frame, then by the WMO's own transform. A WMO's liquid grid lies in the same native frame and is placed the same way; a raster sample lies under a wet tile when its center does, mapped back into that frame, and its surface interpolates the tile's four corner heights.

**Player size.** The collision radius and height are read from the DB2 CSVs at the export's version root, two folders above the map directory, as described in [PLAYER_MOVEMENT.md](PLAYER_MOVEMENT.md#collision-cylinder); the compiler prints the races it selected and the values with the race and sex they come from. The client data does not hold the step height, the 50° slope limit and the swim depth, so they are constants at the top of the compiler, with the raster step.

**Surfaces.** Each tile is sampled on a 2,048 by 2,048 raster, 16 samples per cell side (0.26 yd), which becomes the column heightfield of [Walkable Surfaces](WORLD_FEATURES.md#step-1-walkable-surfaces).

**Reports.** The compiler prints the placement counts, the WMO liquid types with their class and tiles, the floors per column, the flight points seeding reachability and any without a floor within step height, the components the flood reaches, the water classes and areas, where WMO liquid lies over the terrain or over placed collision, the steep triangles under floors, the floors dropped and kept for clearance and the bytes of each field. These counts come from work the compile does anyway. `--report` adds two that need work of their own, which nothing in the data uses: the culled pockets a player could drop into, and in the map form the endpoint snap report, which gives, for every carved triangle, the horizontal distance from its centroid to the nearest present triangle, with the farthest sites in world coordinates. Since culling carves whole [unreachable](WORLD_FEATURES.md#unreachable-ground) mountain ranges and the ocean floor, that distance mostly measures culled areas, not the [snap radius](PATH_SEARCH.md#query) an endpoint inside a tree or a wall needs.

## Testing Compiled Tiles

Desktop tests and benchmarks use Lua 5.1, the language version of the game client; later versions have different number types and VM performance. The [Validate compiled data](#validate-compiled-data) task builds it; to build it by hand, run `cmake -S tools\lua51 -B tools\lua51\build` and `cmake --build tools\lua51\build --config Release`. Either way CMake downloads the official Lua 5.1.5 source, verifies its hash, and writes `tools\lua51\bin\lua51.exe`; the build and binary directories are ignored by Git.

The game client's Lua is compiled with fast floating point (`/fp:fast`), while the desktop interpreter and the compiler use precise floating point. In game, numbers keep the full 53 bits of a double, infinity and subnormals behave normally, but `NaN ~= NaN` is false, so a NaN check must not rely on a value differing from itself. The compiler may also reorder or fuse operations, so the same arithmetic can round differently in game, so a result decided right at a boundary, such as a segment grazing an obstacle or a piece edge, or two costs compared for equality, may come out differently in game than on the desktop or in the compiler. Data and code should not depend on bit-identical floating-point results across the three; decide on the integer sample grid, or leave a margin.

- **`tools\lua51\bin\lua51.exe tests\run.lua`** runs every suite, all at once and each in its own process: `pathfinding.lua` tests walking constraints, slides, holes, seams, endpoint location, options and registration, `adaptive_mesh.lua` tests traversal across resolution and tile boundaries, `debug_commands.lua` tests the debug `path` commands, and `travel_links.lua` tests the registration of travel links. Suites and benchmarks share their WoW API stubs, library loading, data loading and tile builders through `tests\support.lua`; its tile builder takes heights and codes them with the compiler's rules, so tests describe terrain by its shape.
- **`tools\lua51\bin\lua51.exe tests\validate_map.lua <map-data-dir>`** checks every tile of a map: the adaptive partition, the order and codes of the fine records, the surface fields, the slides, the cluster graph, and that no landmark time breaks the bound along an edge; that no cluster edge stores only walking while the library measures over 5 yd of swimming along its path; then the map's flights. `validate_tile.lua <tile.lua>` checks one tile, without its edges' paths.
- **`tools\lua51\bin\lua51.exe tools\benchmarks\sweep.lua`** runs many random queries; see [Measuring](PATH_SEARCH_OPTIMIZATION.md#measuring).

The last two run one process per logical processor through `support.runWorkers`; set the `NUMBER_OF_PROCESSORS` environment variable lower to leave cores free. Each worker takes items from its own list, then from the end of the others', claiming each by creating a file exclusively. Workers return their results through `support.finishWorker` when they end: one that printed as it went would fill its pipe and wait for the workers read before it.

### Validate Compiled Data

In VS Code, run **Tasks: Run Task**, then **Validate compiled data**, and enter the product and version to check, without compiling. It runs `tools\compiler\validate_data.ps1`, which builds the [Lua 5.1 interpreter](#testing-compiled-tiles) or brings it up to date, then checks every map folder of `data/<product>/<version>/`, whether or not `data/tiles.xml` loads that build. Pass `-DataRoot <dir>` to check another folder with the same layout. The checks are:

| Check | Runs | Fails when |
| --- | --- | --- |
| Test suites | `tests\run.lua`, once | a suite fails |
| Tiles | `tests\validate_map.lua`, per map | a tile is invalid |
| Sweep | `tools\benchmarks\sweep.lua` with 2,000 queries, seed 11, up to 600 yd, per map | a found route fails verification |

The checks run one after another, since each already uses every core. A failed check does not stop the others. The script ends with the result and time in milliseconds of each check, and exits with code 1 if any failed. A folder with a name unknown to `tools/compiler/map_ids.ps1` fails its sweep check. On a 12-core desktop the tiles of all maps take about 5,000 ms and a sweep about 8,000 ms per large map.

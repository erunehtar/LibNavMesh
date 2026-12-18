# Navmesh Compiler

`tools/compiler/navmesh_compile.cpp` turns exported terrain, placed objects and water into Lua data files that register with LibNavMesh. Each tile file stores an adaptive cell layout, a walkability code for every triangle the layout keeps at full resolution, the exact shape of walls and extra floors where objects stand, and the tile's part of the map's cluster graph. Heights are used only inside the compiler. What the data models, and why, is in [world-features.md](world-features.md); terms such as leaf, cell map, portal and entrance are in the [glossary](glossary.md).

## Build and Run

In VS Code, run **Tasks: Run Task**, then **Compile exported terrain tiles**, and enter the product and version to compile. The task needs PowerShell 7 (`pwsh`), CMake, the Visual Studio 2022 C++ build tools and the [Lua 5.1 interpreter](#testing-compiled-tiles). It runs `tools/compiler/compile_all_tiles.ps1`, which builds the compiler and compiles every `maps/<map>/adt_*.obj` of `export/<product>/<version>/` in three stages per map:

1. The **map form** of the compiler writes the tiles without a cluster graph into `staging/` in the build folder.
2. `tools/compiler/steep_exceptions.lua` finds the [steep exceptions](world-features.md#steep-exceptions) in those tiles.
3. The **graph form** adds the cluster graph and the exceptions and writes the finished tiles to `data/<product>/<version>/<map>/tile_<Y>_<X>.lua`.

The staged tiles and the exceptions file stay in the build folder, so the last two stages can be run again alone after a change to the graph or to the runtime's walk rules.

Only the selected build is compiled, and `data/tiles.xml` then includes only that build, because overlapping tiles of different builds cannot be registered together. Other builds in `export/` and `data/` are left untouched. The script also takes `-DataRoot <dir>`, to compile into another folder and compare it with `data/`. Map IDs come from `tools/compiler/map_ids.ps1`: 0 for `azeroth`, 1 for `kalimdor`, and the number itself for a folder named by one, as wow.export does when the client gives a map no directory name. Any other folder name fails; add its verified ID there. Exports with neither vertices nor faces are reported and skipped; malformed or unsupported geometry stops the task. Lua files that no current export represents are neither deleted nor included in the manifests.

To build the compiler by hand:

```powershell
$build = ".\tools\compiler\build"
cmake -S .\tools\compiler -B $build -G "Visual Studio 17 2022" -A x64
cmake --build $build --config Release
```

### Compiler Forms

```powershell
navmesh_compile --map-input <map-dir> --map-output <staged-map-dir> --map-id <id> --source-product <product> --source-build <build> [--debug <dir>]
navmesh_compile --graph-input <staged-map-dir> --map-output <data-map-dir> --steep-exceptions <file> --map-id <id> --source-product <product> --source-build <build>
navmesh_compile --input <tile.obj> --debug <dir>
```

- **The map form** compiles every `adt_<Y>_<X>.obj` in the directory on all cores.
- **The graph form** reads every `.lua` tile in its input folder, so the folder must hold one map and no stale tiles; a tile of another map, build or format stops it. The exceptions file has one line per portal pair, `tileY tileX triangle fromSlot toSlot walkable`. An exception that names a triangle that is not a steep fine one, or a portal it lacks, also stops it, since the file then comes from other data.
- **The tile form** inspects one tile: it prints its statistics and writes only debug output. It uses the placements of the tile and its eight neighbors, and keeps ground that reaches the tile's border, which only the map form can decide on.

`--debug <dir>` writes, for every tile with a blocked sample, `blocked_<Y>_<X>.bin`: a text header line `LNMBLOCKED 1 <originX> <originZ> <step> <side>`, then one bit per raster sample, row-major by Z then X, least significant bit first, set where the terrain has no walkable floor at its level. The tile form also writes:

- `surfaces_<Y>_<X>.obj`, in the terrain OBJ's frame, with the walkable floors of every cell holding collision as objects `layer0`, `layer1` and up, by their rank in their column from the bottom. Up to about 350 MB.
- `surfaces_<Y>_<X>.bin`: a text header line `LNMSURFACES 2 <originX> <originZ> <step> <side>`, then per raster sample, row-major by Z then X, a float32 ground height (NaN over a terrain hole), a uint8 floor count, a uint8 liquid class (0 shallow, 1 swum, 2 deep, 3 hazard, 255 none) and, per floor from the bottom, a float32 height and a uint32 component number within the tile. About 40 to 60 MB.

Keep the debug folder outside `data/`.

### Compile Time

`compile_all_tiles.ps1` regenerates the three maps in 4 min 25 s on a 12-core, 24-thread desktop (2026-12-16): about 2 min 9 s for Kalimdor, 1 min 40 s for Azeroth and 9 s for map 2991, without the steep exceptions. Kalimdor needs the most memory, about 6.4 GB. The compiler prints each stage's time and, under `Thread time`, how long all threads together spent in each part of the tile compile. What to keep in mind when changing it:

- **No C++ streams in threads.** Constructing a stream takes a lock shared by the whole process; one per OBJ line made 24 threads take over 20 s for tiles that 24 processes compiled in 0.7 s. Keep streams, and anything else that uses the C++ locale, out of code that runs per line or per value in the workers.
- **Dropping sealed ground compiles about half the tiles a second time.** Keeping their rasters in memory would save most of that, at the cost of several gigabytes.

## Current Tile Schema

The compiler accepts terrain tiles with a 533⅓ yd horizontal extent, a 257-by-257 coordinate lattice, the checked four-pattern triangle topology, and at most 65,536 canonical triangle slots. It validates grid alignment, triangle mapping, duplicate slots, edge manifoldness, and fixed neighbor relationships; unsupported geometry fails explicitly.

The generated data has schema version 1. Each tile file calls `LibNavMesh.RegisterTile` with:

- `schemaVersion`, `sourceProduct` and `sourceBuild`: the data format and the client product and build the tile was compiled from. The runtime rejects another schema version, and the first registered tile sets the data source: a tile from another product or build is refused with `DATA_SOURCE_CONFLICT`, so embedded copies of different data versions cannot mix. Registering the same tile again succeeds, so several embedded copies can coexist; different data for a registered tile is refused.
- `mapID`, `tileY` and `tileX`: the exported map ID and tile `Y_X` identity.
- `originX` and `originZ`: the exported `X,Z` grid origin. WoW planar `worldX` maps to exported `Z`; `worldY` maps to exported `X`. The grid spacing is the constant 533⅓/256 yd.
- `encoding`: `"zlib-base64"`, how the packed fields that follow are encoded. Without it, `RegisterTile` takes the fields as plain bytes, as the tests do.
- The packed fields below.

| Field | Record | Stores |
| --- | --- | --- |
| [`cellMap`](#cellmap) | 2 bytes per 2-by-2 group of cells | Whether the group is merged into a larger leaf, or where its triangle codes are |
| [`fineTriangles`](#finetriangles) | 32 bytes per fine group | The code of each triangle: absent, walkable, water, or steep with its uphill direction |
| [`groupExtras`](#groupextras) | 16 bytes per extended group | Which ground mask and layer cell each of the group's cells uses |
| [`groundMasks`](#groundmasks) | 33 bytes per distinct mask | Where a player can stand on the ground of a cell, and which triangle sides are open |
| [`layerCells`](#layercells) | 10 bytes per cell with layers or links | Where the cell's layer pieces and links are |
| [`layerPieces`](#layerpieces) | 2 bytes per piece | The shape of a floor above or below the ground |
| [`layerMasks`](#layermasks) | 32 bytes per distinct mask | The samples a partial layer piece covers |
| [`layerLinks`](#layerlinks) | 4 bytes per link | Where a player can step between the ground and a piece, or between two pieces |
| [`steepExceptions`](#steepexceptions) | variable | Crossings of steep triangles for which the uphill rule gives the wrong answer |
| [`clusterGraph`](#cluster-graph-layout) | variable | The tile's part of the map-wide search graph |

The fields from `groupExtras` to `steepExceptions` are left out of a tile that has no records for them. In every layout below, numbers of more than one byte are little-endian, byte offsets count from 0, and bit 0 is the least significant bit.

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

32 bytes per record: sixteen uint16 triangle codes. The code of a triangle is at byte `record * 32 + quadrant * 8 + type * 2`:

| Bytes | Cell of the group | Codes |
| --- | --- | --- |
| 0–7 | Quadrant 0: even `cellX`, even `cellZ` | Types 0, 1, 2, 3 |
| 8–15 | Quadrant 1: odd `cellX`, even `cellZ` | Types 0, 1, 2, 3 |
| 16–23 | Quadrant 2: even `cellX`, odd `cellZ` | Types 0, 1, 2, 3 |
| 24–31 | Quadrant 3: odd `cellX`, odd `cellZ` | Types 0, 1, 2, 3 |

A group has a record when it is fine and has a present triangle or [surface fields](#surface-fields). The triangle code says whether a player can be on the triangle and how they move there:

| Code | Meaning |
| --- | --- |
| 0 | Absent: no terrain, a missing height, or no sample a player can stand on |
| 1 | Walkable in every direction: not steep, or steep terrain under a gentle floor (see [Buried Cliffs](world-features.md#buried-cliffs)) |
| 2 | Water the player swims in |
| 3 | Deep water, where the player fatigues |
| 4–63 | Reserved; the runtime reads them as absent |
| 64–65,535 | Steep, 50 degrees or more: the code minus 64 is the uphill direction |

**Uphill direction.** The direction takes the whole range from 64 up, 65,472 values, rather than bits of its own. It is a point on the boundary of the square from −1 to 1, seen from its center, with 16,368 steps along each side:

- `side = floor((code - 64) / 16368)`
- `step = (code - 64) % 16368`
- `u = step / 8184 - 1`, from −1 up to just under 1

| Side | Codes | Direction along X | Direction along Z |
| --- | --- | --- | --- |
| 0 | 64–16,431 | 1 | `u` |
| 1 | 16,432–32,799 | `-u` | 1 |
| 2 | 32,800–49,167 | −1 | `-u` |
| 3 | 49,168–65,535 | `u` | −1 |

For example, the bytes `28 60` are code 24,616: side 1, step 8,184, `u = 0`, so the triangle climbs straight along +Z. The direction is kept to within 0.004 degrees. The steepness is not stored: the search only takes the dot product of the direction with a move, and blocks the move when it is positive, which means uphill.

### Adaptive Cell Merging

Aligned 2-by-2, 4-by-4, … 128-by-128 blocks of cells collapse into one larger cell, keeping the four-triangle layout, but only when every fine triangle inside, and each of the four larger triangles, is present, has heights, and is below the steep limit. A block wholly of one water class merges whatever its bed. Steep, borderline and incomplete areas, and cells with a ground mask, layer pieces, links or a carved triangle, stay at full resolution. The classification of every point is therefore unchanged, and no directional rule applies to a merged triangle.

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

**Bytes 0–31, standing room.** One bit per sample, set where a player can stand at terrain level. Sample (`sampleX`, `sampleZ`) is bit `sampleX % 8` of byte `sampleZ * 2 + floor(sampleX / 8)`, so each row of samples along X takes two bytes: the even byte holds `sampleX` 0–7 and the odd byte 8–15. A segment may cross the cell only over set samples, and an endpoint on a clear sample is moved.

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

2 bytes per piece: a uint16 mask number. 0 means that the piece covers every sample of its cell; any other number is the 1-based record in `layerMasks`. A piece is one connected floor of a cell away from terrain level, such as a bridge deck. The pieces of a cell are stored from the bottom up, and the k-th, from 0, is the cell's node `4 + k`. Pieces are always walkable in every direction and never water, so they need no code; their heights are not stored.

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

Directions 5 to 7 are unused. The other sample of a crossing is the facing one in the target's cell. Both cells store the link, each as its own source, also across a tile border. A ground triangle's link crosses inside the triangle: half a sample from its sample's center toward the neighbor lies in the triangle's closed region.

#### steepExceptions

The search decides whether a steep triangle can be crossed from one portal to another by the line between their midpoints, which is sometimes wrong (see [Steep Exceptions](world-features.md#steep-exceptions)). This field lists the pairs whose answer differs. It starts with a directory sorted by triangle ID, for binary search:

| Bytes | Type | Meaning |
| --- | --- | --- |
| 0–1 | uint16 | Number of triangles, `n` |
| `2 + 4i` to `3 + 4i` | uint16 | Canonical ID of triangle `i` |
| `4 + 4i` to `5 + 4i` | uint16 | Byte offset of its pairs, from the start of the field |

The pairs follow the directory. At a triangle's offset are:

| Bytes | Type | Meaning |
| --- | --- | --- |
| 0 | uint8 | Number of pairs |
| `1 + 2j` | uint8 | Bits 0–6: slot the move comes from. Bit 7: 1 when the move is walkable, 0 when it is not |
| `2 + 2j` | uint8 | Slot the move goes to |

A slot names a portal of the triangle: 1 to 3 are its sides, numbered as in [Cells, Triangles and Samples](#cells-triangles-and-samples), and `4 + k` is the k-th link of its cell, from 0.

### Cluster Graph Layout

The tile is divided into 4 by 4 clusters of 32 by 32 cells, numbered `floor(cellZ / 32) * 4 + floor(cellX / 32)`. For each, `clusterGraph` stores its entrances and the lengths of the paths between them, which the abstract search follows instead of single triangles.

**Bytes 0–63** are sixteen uint32 byte offsets, one per cluster in order, from the start of the field to the cluster's block. A block holds, in this order, for `n` entrances:

| Size | Type | Meaning |
| --- | --- | --- |
| 2 bytes | uint16 | Bits 0–11: number of entrances, `n`. Bits 12–15: edge mode, 0 to 4 |
| 4 × `n` bytes | uint32 each | Portal key of each entrance |
| 4 × `n` bytes | two uint16 each | Hub masks of each entrance: the hubs it can reach, then the hubs that can reach it |
| the rest | | For each entrance, a uint16 number of edges, then its edges |

**Portal key.** Bit 30 tells the two kinds apart; bit 31 is zero.

| Bits | Triangle side (bit 30 is 0) | Link (bit 30 is 1) |
| --- | --- | --- |
| 0–1 | Side, 1 to 3 | Bits 0–17: index of the link in the tile's `layerLinks` |
| 2–17 | Canonical ID of the triangle that owns the portal | (as above) |
| 18–23 | `tileX` of the owner | `tileX` of the owner |
| 24–29 | `tileY` of the owner | `tileY` of the owner |

Two leaves share a portal, and one owns it: the smaller triangle, or the one with the lower key when both have the same size; for a link, the layer piece, or the lower-keyed of two pieces. An entrance lies on the border of two clusters and is listed in both, so its owner can be in a neighboring tile. See [Walkable Surfaces](path-search.md#walkable-surfaces).

**Hub masks.** Bit `h` stands for the map's `h`-th largest hub, from 0. The search compares the masks of two entrances to tell whether a route between them exists; an entrance whose own two masks share a bit belongs to that hub (see [Reachability Hubs](path-search.md#reachability-hubs)).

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

A cluster may have at most 512 entrances and an edge's first length may be at most 32,767 eighths (4,095.875 yd); the compiler stops with an error naming the tile and cluster if either limit is exceeded. The largest cluster has 241 entrances on Azeroth, 446 on Kalimdor and 179 on map 2991, so Kalimdor is within 15% of the limit. A map is searched hierarchically only when every registered tile of it carries a cluster graph.

### Field Budget

Generated data is loaded in full when the addon loads, so every byte of a tile costs memory for the whole session. Each field has to earn its place by speeding up a search phase or by being needed for correct routes. Decoded bytes per tile, averaged over Azeroth's 736 tiles (2026-12-16):

| Field | Bytes per tile | Read by |
| --- | --- | --- |
| `fineTriangles` | 35,749 | Endpoint location, leaf walkability in portal searches, segment walks |
| `clusterGraph` | 26,161 | Endpoint floods, abstract search |
| `groundMasks` | 16,381 | Endpoint location, portal searches, route assembly, segment walks |
| `layerMasks` | 14,463 | Endpoint location, route assembly, segment walks |
| `layerLinks` | 8,910 | Portal searches, segment walks |
| `cellMap` | 8,192 | Every phase except the abstract search |
| `groupExtras` | 4,989 | Every phase that reads a mask or a layer |
| `layerCells` | 4,852 | Every phase that reads a layer |
| `layerPieces` | 1,311 | Every phase that reads a layer |
| `steepExceptions` | 505 | Portal searches across steep triangles |

| | Azeroth | Kalimdor | 2991 |
| --- | --- | --- | --- |
| Memory once loaded | 85.1 MiB | 111.7 MiB | 4.9 MiB |
| Disk | 52.4 MiB | 71.5 MiB | 3.3 MiB |

A new field, or a field that grows, must state its measured bytes per tile here, the phase it speeds up and by how much, measured on the [benchmark routes](path-search-optimization.md#benchmark-routes). It must be read directly at search time, without decoding into larger tables, and data that can be resolved offline should be folded into existing codes by the compiler rather than shipped for the runtime to evaluate. Triangle codes are 2 bytes; 1-byte codes would halve `fineTriangles`, but would leave 192 steep directions, about 1.9 degrees apart, which changes routes.

## Placed Objects

**Inputs.** Each `adt_<Y>_<X>_ModelPlacementInformation.csv` row names a model OBJ relative to the CSV; its collision mesh is the `.phys.obj` beside it. A row without one has no collision and is skipped and counted; an empty `.phys.obj` (bushes, plants, critters) is loaded and skipped. Rows repeated in several tiles' files are kept once, by `Type` and `ModelId`. A WMO's collision mesh excludes its doodads, so when a `<wmo>_ModelPlacementInformation.csv` exists beside the WMO's OBJ, its rows are placed too. Each distinct mesh is read once, on all cores, and shared by its placements.

**Transforms.** Rows use wow.export's Blender convention: the model OBJ's `(x, y, z)` is the native Z-up `(x, -z, y)`; it is scaled by `ScaleFactor`, rotated by the Euler angles (`RotationZ`, `RotationX`, `RotationY + 90`) in degrees, applied about X, then Y, then Z, and moved to (`17066.667 − PositionX`, `−(17066.667 − PositionZ)`, `PositionY`). The result `(x, y, z)` is the terrain frame's `(x, z, −y)`, that is exported X, height and Z. A WMO doodad row is placed by its quaternion (`RotationW`, `RotationX`, `RotationY`, `RotationZ`), scale and position in the WMO's native frame, then by the WMO's own transform.

**Player size.** The collision radius and height are read from the DB2 CSVs at the export's version root, two folders above the map directory, as described in [player-movement.md](player-movement.md#collision-cylinder); the compiler prints the races it selected and the values with the race and sex they come from. The client data does not hold the step height, the 50° slope limit and the swim depth, so they are constants at the top of the compiler, with the raster step.

**Surfaces.** Each tile is sampled on a 2,048 by 2,048 raster, 16 samples per cell side (0.26 yd), which becomes the column heightfield of [Walkable Surfaces](world-features.md#step-1-walkable-surfaces).

**Reports.** The compiler prints the placement counts, the floors per column, the sealed pockets a player could drop into, the water classes and areas, the steep triangles under floors, the bytes of each field, and the endpoint snap report: for every carved triangle, the horizontal distance from its centroid to the nearest present triangle, with the farthest sites in world coordinates. The [snap radius](path-search.md#query) is judged against that distance. Its median is 2 to 4 yd and its 99th percentile 58 to 98 yd, beyond the default radius of 40 yd, because wide areas of sealed ground lie far from any ground a player can reach.

## Testing Compiled Tiles

Desktop tests and benchmarks use Lua 5.1, the language version of the game client; later versions have different number types and VM performance. Build a stock Lua 5.1.5 interpreter with `cmake -S tools\lua51 -B tools\lua51\build` and `cmake --build tools\lua51\build --config Release`, which downloads the official source, verifies its hash, and writes `tools\lua51\bin\lua51.exe`; the build and binary directories are ignored by Git.

- **`lua tests\run.lua`** runs every suite, all at once and each in its own process: `pathfinding.lua` tests walking constraints, holes, seams, endpoint location, options and registration, `adaptive_mesh.lua` tests traversal across resolution and tile boundaries and the steep direction encoding, and `debug_commands.lua` tests the debug `path` commands. Suites and benchmarks share their WoW API stubs, library loading, data loading and tile builders through `tests\support.lua`; its tile builder takes heights and codes them with the compiler's rules, so tests describe terrain by its shape.
- **`lua tests\validate_map.lua <map-data-dir>`** checks every tile of a map: the adaptive partition, the order and codes of the fine records, the surface fields, the steep exceptions and the cluster graph. `validate_tile.lua <tile.lua>` checks one.
- **`lua tools\compiler\steep_exceptions.lua <map-data-dir> <map-id> [output-file]`** writes the exceptions when given a file. Without one it checks finished data, and exits nonzero if any portal pair disagrees with it.
- **`lua tools\benchmarks\sweep.lua`** runs many random queries; see [Measuring](path-search-optimization.md#measuring).

The last three run one process per logical processor through `support.runWorkers`; set the `NUMBER_OF_PROCESSORS` environment variable lower to leave cores free. Each worker takes items from its own list, then from the end of the others', claiming each by creating a file exclusively. Workers return their results through `support.finishWorker` when they end: one that printed as it went would fill its pipe and wait for the workers read before it.

### Validate Compiled Data

In VS Code, run **Tasks: Run Task**, then **Validate compiled data**, and enter the product and version to check, without compiling. It runs `tools\compiler\validate_data.ps1`, which checks every map folder of `data/<product>/<version>/`, whether or not `data/tiles.xml` loads that build. Pass `-DataRoot <dir>` to check another folder with the same layout. The checks are:

| Check | Runs | Fails when |
| --- | --- | --- |
| Test suites | `tests\run.lua`, once | a suite fails |
| Tiles | `tests\validate_map.lua`, per map | a tile is invalid |
| Steep exceptions | `tools\compiler\steep_exceptions.lua`, per map | a portal pair disagrees with the data |
| Sweep | `tools\benchmarks\sweep.lua` with 2,000 queries, seed 11, up to 600 yd, per map | a found route fails verification |

The checks run one after another, since each already uses every core. A failed check does not stop the others. The script ends with the result and time in milliseconds of each check, and exits with code 1 if any failed. A folder with a name unknown to `tools/compiler/map_ids.ps1` fails its steep exceptions and sweep checks. On a 12-core desktop the tiles of all maps take about 5,000 ms, the steep exceptions 8,000 ms on Azeroth and 14,000 ms on Kalimdor, and a sweep about 8,000 ms per large map.

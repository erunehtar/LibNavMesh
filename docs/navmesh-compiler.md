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
- `cellMap`: 4,096 little-endian uint16 values, one per aligned 2-by-2 group of cells in row-major order (`groupZ * 64 + groupX`). Values below 24 name a merged leaf covering the group, an aligned square of 2 to 128 cells per side: its level, 1 to 7, plus 8 for swum water or 16 for deep water. 0 marks a fine group whose sixteen triangles are all absent. A value of 24 or more is 24 plus the index of the group's record in `fineTriangles`.
- `fineTriangles`: one 32-byte record per fine group that has a present triangle or [surface fields](#surface-fields), holding sixteen little-endian uint16 triangle codes indexed by `(cellZ % 2 * 2 + cellX % 2) * 4 + type`.
- The [surface fields](#surface-fields), in tiles that have any.
- `clusterGraph`: the tile's clusters of the map-wide search graph; see [Cluster Graph Layout](#cluster-graph-layout).

A triangle code is 0 for an absent triangle, including one with a missing height or without a walkable sample; 1 for a present triangle that is not steep, or whose steep terrain lies under a gentle floor (see [Buried Cliffs](world-features.md#buried-cliffs)); 2 for water the player swims in; and 3 for deep water, where the player fatigues. Codes 4 to 63 are reserved, and the runtime reads them as absent. A code of 64 or more marks a steep triangle and records its uphill direction: the code minus 64 is a position on the boundary of the unit square, walked counterclockwise from the bottom of the `x = 1` edge in 16,368 steps per side, so the direction is kept to within 0.004 degrees. The runtime uses only the sign of the direction's dot product with a move, so the gradient's length is not stored.

The canonical triangle ID is `type * 16,384 + cellZ * 128 + cellX`, with four fixed triangle types in each 128-by-128 cell grid. Neighbor relationships are implicit and verified during compilation rather than stored.

Each packed field is compressed in the zlib format (Deflate with a checksum) at the highest level, then written as one Base64 string literal, so the files stay plain ASCII text for Git and addon-host scanners. The compiler decodes every field again as it writes it and stops if the bytes differ. `RegisterTile` decodes the fields as the tile loads, with the client's native `C_EncodingUtil.DecodeBase64` and `C_EncodingUtil.DecompressString`, so searches read the same plain bytes as if they had been stored directly. On a client without `C_EncodingUtil` it returns `UNSUPPORTED_CLIENT`. The byte layouts below describe the decoded fields.

### Adaptive Cell Merging

Aligned 2-by-2, 4-by-4, … 128-by-128 blocks of cells collapse into one larger cell, keeping the four-triangle layout, but only when every fine triangle inside, and each of the four larger triangles, is present, has heights, and is below the steep limit. A block wholly of one water class merges whatever its bed. Steep, borderline and incomplete areas, and cells with a ground mask, layer pieces, links or a carved triangle, stay at full resolution. The classification of every point is therefore unchanged, and no directional rule applies to a merged triangle.

The runtime relies on this rule: a merged leaf has no stored code and is treated as present and not steep. Merging is also what keeps the data small, since only fine cells carry triangle codes. Triangles keep the canonical ID of their block's origin cell. Neighbors across a size change are found by walking the shared edge; 96.5% of leaf sides have one neighbor.

### Surface Fields

The groups of cells with a ground mask, layer pieces or links are *extended*. They always have a record in `fineTriangles`, even over a terrain hole, and their records come first, in cell-map order, before the other records in cell-map order. The runtime tells an extended record by its index: it is below `#groupExtras / 16`. All numbers are little-endian.

- **`groupExtras`:** 16 bytes per extended record: for its four cells in quadrant order (`cellZ % 2 * 2 + cellX % 2`), a uint16 ground mask number, then a uint16 layer cell number; 0 means none, otherwise the 1-based record number in `groundMasks` or `layerCells`.
- **`groundMasks`:** 33 bytes per distinct mask of the tile: 32 bytes with one bit per sample, bit `sampleX % 8` of byte `sampleZ * 2 + sampleX / 8`, set where a player can stand at terrain level; then one byte of open sides: bit `t` when triangle `t`'s outer side (type 0 faces +X, 1 +Z, 2 −X, 3 −Z) connects to the neighboring cell's facing triangle, and bit `4 + t` when triangle `t` connects to triangle `t + 1` (mod 4) of the same cell. A side is open only where the largest walkable pieces of its two triangles touch. In a cell without a mask every present triangle is walkable throughout. A sample belongs to the triangle containing its center, and a sample on a diagonal to the lower triangle type of the two.
- **`layerCells`:** 10 bytes per cell with layer pieces or links, numbered in the order the extended groups name them: uint16 cell (`cellZ * 128 + cellX`), uint16 first piece (0-based in `layerPieces`), uint8 piece count, uint24 first link (0-based in `layerLinks`), uint16 link count.
- **`layerPieces`:** 2 bytes per piece, bottom up within its cell: a uint16 mask number, 0 for every sample of the cell, else 1-based in `layerMasks`.
- **`layerMasks`:** 32 bytes per distinct partial piece mask, laid out as a ground mask.
- **`layerLinks`:** 4 bytes per link, grouped by cell and sorted: uint8 source node, uint16 holding the direction in its low 3 bits (0 same cell, 1 +X, 2 +Z, 3 −X, 4 −Z) and the target node above them, uint8 crossing sample (`sampleZ * 16 + sampleX` in the source cell). A cell's nodes are its ground triangles 0 to 3 and its layer pieces as 4 and up, so a cell holds at most 252 pieces. Both cells store the link, and a link to the neighboring tile names the node in the neighbor's cell. A ground triangle's link crosses inside the triangle: half a sample from its sample's center toward the neighbor lies in the triangle's closed region.
- **`steepExceptions`:** a uint16 count of triangles, then per triangle in increasing ID order a uint16 canonical triangle ID and a uint16 byte offset of its pairs within the field; at that offset a uint8 pair count, then per pair a uint8 from slot, plus 128 when the pair is walkable, and a uint8 to slot. A slot names a portal of the triangle: 1 to 3 its sides, as the runtime numbers them, and 4 + k the link in the k-th record of its cell's layer links. Tiles without exceptions omit the field.

### Cluster Graph Layout

`clusterGraph` starts with sixteen little-endian uint32 byte offsets, one per cluster in row-major order within the tile, each measured from the start of the string. A cluster block holds:

1. A uint16 with the entrance count in its low 12 bits and the edge mode above them.
2. One uint32 portal key per entrance: `ownerLeafKey * 4 + side`, with side 1 to 3, or a link portal's key from 2^30 (see [Walkable Surfaces](path-search.md#walkable-surfaces)).
3. Two uint16 hub masks per entrance: the hubs it can reach, then the hubs that can reach it (see [Reachability Hubs](path-search.md#reachability-hubs)).
4. For each entrance, a uint16 edge count followed by that many edges.

An edge starts with 3 bytes, the target's index within the cluster in the low 9 bits and a length in eighths of a yard in the high 15 bits. In edge modes 0, 1 and 2 that is the whole edge, and its length is walked, swum or in deep water. In mode 3 the length is the walked part, followed by a uint16 swum length; mode 4 adds a uint16 length of deep water after that. Several edges may lead to the same target where the cheapest path depends on the player's speeds.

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

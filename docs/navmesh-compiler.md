# Navmesh Compiler

`tools/compiler/navmesh_compile.cpp` converts exported terrain tile OBJs into Lua data chunks that register with LibNavMesh. Each chunk stores an adaptive cell layout, a walkability code for every triangle the layout keeps at full resolution, and, when a whole map is compiled together, the tile's part of the map's cluster graph used by hierarchical path search. Heights are used only inside the compiler, to classify slopes and merge cells; the runtime never sees them. Placed objects that block the ground are carved out of the terrain (see [Obstacles](#obstacles)); the objects themselves are not stored. Terms such as leaf, cell map, portal, entrance, edge and hub are defined in the [glossary](glossary.md).

## Build and Run

Build the standalone C++20 tool with CMake:

```powershell
$build = ".\tools\compiler\build"
cmake -S .\tools\compiler -B $build -G "Visual Studio 17 2022" -A x64
cmake --build $build --config Release
```

The build folder is ignored by Git.

In VS Code, run **Tasks: Run Task**, then **Compile all exported terrain tiles** to build the compiler and compile every `export/<product>/<version>/maps/<map>/adt_*.obj`. Enter the product and version to load when prompted; all discovered builds are compiled, but only the selected build is included by `data/tiles.xml` because overlapping tiles from different builds cannot be registered together. Each map is compiled in map mode, so its cluster graph can follow portals across tile seams, with `--obstacle-rule surfaces` and in three stages: the map form compiles the tiles without a cluster graph into `staging/` in the build folder, `tools/compiler/steep_exceptions.lua` finds the [steep exceptions](world-features.md#steep-exceptions) in those tiles with one process per CPU core, and the graph form adds the cluster graph and the exceptions and writes the finished tiles to `data/`. The staged tiles and the exceptions file are kept in the build folder, so the last two stages can be run again alone after a change to the graph or to the runtime's walk rules. Output goes to `data/<product>/<version>/<map>/tile_<Y>_<X>.lua`, preserving the source filename's coordinate order, with generated manifests at map and version level. The root addon XML loads the selected manifest, including when the library is embedded. The task requires PowerShell 7 (`pwsh`), CMake, and Visual Studio 2022 C++ build tools; it shows the compiler's progress, with estimated time remaining for the long phases, as it runs.

The task compiles every map directory under each exported version's `maps` folder. It uses map IDs 0 for the `azeroth` folder and 1 for `kalimdor`, and treats any folder named by a number (wow.export uses the map ID when the client gives a map no directory name) as that map ID. Any other folder name fails rather than guessing an ID; add its verified map ID to `$mapIDs` in `tools/compiler/map_ids.ps1`. Exports with neither vertices nor faces are reported and omitted; malformed or unsupported geometry stops the task. Existing Lua files not represented by the current exports are not deleted or included in the newly generated manifests.

Compile a whole map with its source product and build:

```powershell
& "$build\Release\navmesh_compile.exe" `
  --map-input ".\export\wowf\1.60.1.71427\maps\azeroth" `
  --map-output ".\data\wowf\1.60.1.71427\azeroth" `
  --map-id 0 `
  --source-product wowf `
  --source-build 1.60.1.71427
```

Map mode compiles every `adt_<Y>_<X>.obj` in the input directory on all CPU cores, builds the map's cluster graph, and writes one Lua file per tile, printing an `Output:` line for each. Tiles without geometry are reported and skipped. See [Compile Time](#compile-time) for how long it takes.

The graph form builds the cluster graph from tiles the map form compiled with `--no-graph`, and stores the steep exceptions:

```powershell
& "$build\Release\navmesh_compile.exe" `
  --graph-input "<staged map folder>" `
  --map-output ".\data\wowf\1.60.1.71427\azeroth" `
  --steep-exceptions "<exceptions file>" `
  --map-id 0 `
  --source-product wowf `
  --source-build 1.60.1.71427
```

It reads every `.lua` tile in the input folder, so the folder must hold one map and no stale tiles; a tile of another map, build or format stops it.

A single tile can still be compiled with `--input <adt.obj> --output <tile.lua>` and the same `--map-id`, `--source-product` and `--source-build` options. Such a tile has no cluster graph, and a map with any tile lacking one is searched without the hierarchy (see below). Its obstacles come from its own placement file and those of its eight neighbors, so objects across a seam carve it too.

The tile and map forms take two obstacle options and two prototype options, for walkable surfaces and liquids; the last two options belong to the map and graph forms:

- `--obstacle-rule none|any|medial|centroid|surfaces` chooses how blocked samples carve fine triangles (see [Obstacles](#obstacles)). `none` compiles terrain only, as before step 1. The default is `medial`; see [world-features.md](world-features.md#carving-current-data). `surfaces` replaces carving with the walkable-surfaces format of [Phase 2 Format](world-features.md#phase-2-format): ground masks, layer pieces and links, joined across tile seams in the map form and within the tile in the tile form. Ground that no step-height path joins to open ground is culled; the map form compiles the tiles holding such ground across a seam a second time (see [Sealed Ground](world-features.md#sealed-ground)), and the tile form keeps ground that reaches the tile's border. The runtime reads it since phase 3, and `data/` is generated with it since phase 4.
- `--obstacle-debug <dir>` writes, for every tile with a blocked sample, `blocked_<Y>_<X>.bin`: a text header line `LNMBLOCKED 1 <originX> <originZ> <step> <side>`, then one bit per raster sample, row-major by Z then X, least significant bit first. `tools\benchmarks\route.lua --obstacles <dir>` checks routes against these bitmaps. The tile form also writes `obstacles_<Y>_<X>.obj`, in the terrain OBJ's frame, with the placed collision reaching the tile as object `collision` and the carved triangles, raised 0.05 yd, as object `carved`, to inspect over the terrain OBJ. Keep the directory outside `data/`, for example in a scratch folder; the Azeroth bitmaps take several hundred megabytes.
- `--swim-depth <yards>` runs the terrain liquid prototype of [step 2](world-features.md#step-2-phases): it reads each tile's `liquid_<Y>_<X>.json` and the version's `LiquidType-enUS.csv`, prints every liquid type the tiles use with its class (water or hazard), and prints the area that is shallow, swum, deep or hazard. Water at least that deep is swum; shallower water is walked through like dry ground. With `--surfaces` or `--obstacle-rule surfaces`, swum water also becomes a floor of that heightfield, at the height of a swimmer's feet, replacing the bed below it, and hazards lose every floor under their surface (see [Phase 2 Results: Swim Floors](world-features.md#phase-2-results-swim-floors)). Under `--obstacle-rule surfaces` it writes the water into the tiles in the format of [Phase 3 Results](world-features.md#phase-3-results-format-and-per-class-lengths); under the other rules the compiled data is unchanged, and without the option liquids are not read. A liquid type missing from the table stops the compiler.
- `--no-graph`, in the map form only, leaves the cluster graph to the graph form.
- `--steep-exceptions <file>`, in the graph form only, reads the portal pairs of steep triangles whose walkability differs from the steep rule, one per line as `tileY tileX triangle fromSlot toSlot walkable`, as `lua tools\compiler\steep_exceptions.lua <data-map-dir> <map-id> <file>` writes them from the tiles the graph form reads. The tool splits the tiles among one process per logical processor. The cluster graph follows them, and each tile stores its own in `steepExceptions`. The compiler stops if an exception names a triangle that is not a steep fine one or a portal it lacks, which means the file comes from other data. Run the tool without a file on the finished tiles to check them: it must report no pair that disagrees with the data.
- `--surfaces <dir>` also builds the column heightfield of phase 1 of [walkable surfaces](world-features.md#step-1-walkable-surfaces) for every tile and prints its totals; the compiled data is unchanged, so combine it with `--obstacle-rule none` to skip carving. It writes, for every tile with a sample whose ground has no walkable floor within step height, `blocked_<Y>_<X>.bin` in the `--obstacle-debug` bitmap format, so `route.lua --obstacles <dir>` checks routes against it. The tile form also writes `surfaces_<Y>_<X>.obj`, in the terrain OBJ's frame, with the walkable floors of every cell holding collision as objects `layer0`, `layer1` and up by their rank in their column from the bottom, and `surfaces_<Y>_<X>.bin`: a text header line `LNMSURFACES 1 <originX> <originZ> <step> <side>`, then per raster sample, row-major by Z then X, a float32 ground height (NaN over a terrain hole), a uint8 floor count, with `--swim-depth` a uint8 liquid class (0 shallow, 1 swum, 2 deep, 3 hazard, 255 none; the header then starts with `LNMSURFACES 2`) and, per floor from the bottom, a float32 height and a uint32 component number within the tile. A tile's dump takes about 40 to 60 MB and its OBJ up to about 350 MB.

The tool writes one Lua file per tile. Keep compiled chunks under `data/<product>/<version>/<map>/` inside the LibNavMesh addon, using the source product, build, and map. The root XML loads the generated tile manifest after `LibNavMesh.lua`; separate load-on-demand data addons are deferred until load time is addressed. Generated data of another schema version is rejected and must be regenerated.

## Compile Time

`compile_all_tiles.ps1` regenerates the three maps in 4 min 39 s on a 12-core, 24-thread desktop (2026-12-16), against about 86 minutes before, with every file byte-identical. Seconds by map, the old pass having run twice:

| Stage | Azeroth before | Azeroth | Kalimdor before | Kalimdor |
| --- | --- | --- | --- | --- |
| Load collision meshes | 49 | 0.4 | 27 | 0.2 |
| Compile tiles | 596 | 39 | 743 | 50 |
| Compile tiles again, culling sealed ground | 269 | 27 | 359 | 36 |
| Build the cluster graph | 93 | 26 | 125 | 33 |
| Write tiles | 17 | 0.6 | 22 | 0.8 |
| Find steep exceptions | 131 | 22 | 261 | 38 |

The exceptions stage has since dropped to about 8 s on Azeroth and 14 s on Kalimdor (see [Check Time](#check-time)); the total above predates that.

What made the difference, largest first:

- **No streams in threads.** Constructing a C++ stream takes a lock shared by the whole process. One per OBJ line kept the threads waiting on each other: 24 terrain-only tiles took 0.7 s in 24 processes and over 20 s in 24 threads. OBJ files are now read whole and parsed with `std::from_chars`, and tiles are formatted into a string. Keep streams, and anything else that uses the C++ locale, out of code that runs per line or per value in the workers.
- **One compile instead of two.** Only the cluster graph and the `steepExceptions` field depend on the exceptions, so the graph form rebuilds just those.
- **Border runs, tile writing and the exceptions tool** run on all cores.
- **The surface raster** skips columns without collision, rejects floors by height before measuring distances, and clips a triangle along X once per raster column. The arithmetic and its order are unchanged, so the data is too.

The compiler prints each stage's time, and under `Thread time` how long all threads together spent in each part of the tile compile. What remains is spread evenly over the surface raster. Culling sealed ground still compiles about half the tiles a second time; keeping their rasters in memory would save most of that, at the cost of several gigabytes.

Kalimdor needs the most memory, about 6.4 GB while compiling its tiles and 5.8 GB while building its graph.

The four axes of path-search measurement are unchanged, since the data is byte-identical.

## Current Tile Schema

The compiler accepts terrain tiles with a 533.333-yard horizontal extent, a 257-by-257 coordinate lattice at 533.333/256-yard spacing, the checked four-pattern triangle topology, and at most 65,536 canonical triangle slots. It validates grid alignment, triangle mapping, duplicate slots, edge manifoldness, and fixed neighbor relationships; unsupported geometry fails explicitly.

The generated data has schema version 1. Each tile file calls `LibNavMesh.RegisterTile` with:

- `schemaVersion`, `sourceProduct` and `sourceBuild`: the data format and the client product and build the tile was compiled from. The runtime rejects another schema version, and the first registered tile sets the data source: a tile from another product or build is refused with `DATA_SOURCE_CONFLICT`, so embedded copies of different data versions cannot mix. Carrying them in every tile costs about 85 bytes of disk per tile and three table fields in memory; Lua stores each distinct string once.
- `mapID`, `tileY` and `tileX`: the exported map ID and tile `Y_X` identity.
- `originX` and `originZ`: the exported `X,Z` grid origin. WoW planar `worldX` maps to exported `Z`; `worldY` maps to exported `X`. The grid spacing is the constant 533⅓/256 yd.
- `cellMap`: 4,096 little-endian uint16 values, one per aligned 2-by-2 group of cells in row-major order (`groupZ * 64 + groupX`). Values below 24 name a merged leaf covering the group, an aligned square of 2 to 128 cells per side: its level, 1 to 7, plus 8 for swum water or 16 for deep water. 0 marks a fine group whose sixteen triangles are all absent. A value of 24 or more is 24 plus the index of the group's record in `fineTriangles`.
- `fineTriangles`: one 32-byte record per fine group that has a present triangle, in cell-map order, holding sixteen little-endian uint16 triangle codes indexed by `(cellZ % 2 * 2 + cellX % 2) * 4 + type`.
- In map mode, `clusterGraph`: the tile's clusters of the map-wide abstract search graph, described under [Cluster Graph](path-search.md#cluster-graph) and laid out as in [Cluster Graph Layout](#cluster-graph-layout).
- Under `--obstacle-rule surfaces` only: `groupExtras`, `groundMasks`, `layerCells`, `layerPieces`, `layerMasks` and `layerLinks`, and extended groups' records first in `fineTriangles`, as described in [Phase 2 Format](world-features.md#phase-2-format); with `--steep-exceptions`, `steepExceptions` in tiles that have any.

A triangle code is 0 for an absent triangle, including one with a missing height, 1 for a present triangle that is not steep or whose steep terrain lies under a gentle floor (see [Buried Cliffs](world-features.md#buried-cliffs)), 2 for water the player swims in, and 3 for deep water, where the player fatigues. Codes 4 to 63 are reserved, and the runtime reads them as absent. A code of 64 or more marks a steep triangle and records its uphill direction: the code minus 64 is a position on the boundary of the unit square, walked counterclockwise from the bottom of the `x = 1` edge in 16,368 steps per side, so the direction is kept to within 0.004 degrees. The runtime uses only the sign of the direction's dot product with a move, so the gradient's length is not stored.

The canonical triangle ID is `type * 16,384 + cellZ * 128 + cellX`, with four fixed triangle types in each 128-by-128 cell grid. Neighbor relationships are implicit and verified during compilation rather than repeated in each tile file. Adaptive traversal enumerates all neighbors along a leaf edge, including tile seams. The compiler classifies slopes from heights quantized to 16 bits per tile, exactly as the runtime did when it read heights. An absent code also marks a triangle carved by placed-object collision (see [Obstacles](#obstacles)), so the format is unchanged. Jumps are not yet handled.

Packed strings are written as short Lua string literals joined with `table.concat`, which avoids deeply nested concatenation expressions that exceed the WoW Lua parser's syntax-depth limit. Printable bytes other than the backslash and the quote are written as themselves and every other byte as a decimal escape, so the files stay plain ASCII text for Git and addon-host scanners. An escape is padded to three digits only when a digit follows it, because Lua reads up to three digits; this was verified in game.

### Cluster Graph Layout

`clusterGraph` starts with sixteen little-endian uint32 byte offsets, one per cluster in row-major order within the tile, each measured from the start of the string. A cluster block holds a uint16 with the entrance count in its low 12 bits and the edge mode above them, then one uint32 portal key per entrance (`ownerLeafKey * 4 + side`, with side 1 to 3, or a link portal's key from 2^30 under `--obstacle-rule surfaces`; see [Walkable Surfaces](path-search.md#walkable-surfaces)), then two uint16 hub masks per entrance (the hubs it can reach, then the hubs that can reach it; see [Reachability Hubs](path-search.md#reachability-hubs)), then for each entrance a uint16 edge count followed by that many little-endian edges. An edge starts with 3 bytes, the target's index within the cluster in the low 9 bits and a length in eighths of a yard in the high 15 bits. In edge modes 0, 1 and 2 that is the whole edge, and its length is walked, swum or in deep water. In mode 3 the length is the walked part, followed by a uint16 swum length; mode 4 adds a uint16 length of deep water after that. Several edges may lead to the same target where the cheapest path depends on the player's speeds. A cluster may therefore have at most 512 entrances and an edge's first length may be at most 32,767 eighths (4,095.875 yd); the compiler stops with an error naming the tile and cluster if either limit is exceeded. The largest cluster in the current data has 263 entrances and the costliest edge 873 yd. A map is searched hierarchically only when every registered tile of it carries a cluster graph.

### Field Budget

Generated data is loaded in full when the addon loads, so every byte of a tile costs memory for the whole session. Each field has to earn its place by speeding up a search phase or by being needed for correct routes. The table lists the bytes per tile, averaged over Azeroth (736 tiles), and the phases that read each field:

| Field | Bytes per tile | Read by | Purpose |
| --- | --- | --- | --- |
| `cellMap` | 8,192 | Every phase: endpoint location, portal searches (endpoint floods, refinement, flat search) and segment walks (straight hops, smoothing, verification) | The leaf covering each cell, and the record of a fine group |
| `fineTriangles` | 38,084 (1,190 records) | Endpoint location, leaf walkability in portal searches, segment walks | Presence and steep uphill direction of each fine triangle |
| `clusterGraph` | 23,113 | Abstract search | Precomputed costs between cluster entrances; see [Cluster Graph Layout](#cluster-graph-layout) |
| of which edges | 16,298 (5,433 edges) | Abstract search | Directed cost to each other entrance worth keeping |
| of which portal keys | 2,687 | Endpoint floods, refinement | Matching portals to their entrances |
| of which hub masks | 2,687 | Abstract search setup | Proving a route exists before searching; see [Reachability Hubs](path-search.md#reachability-hubs) |
| of which counts and offsets | 1,440 | Abstract search | Locating cluster blocks and edge lists |

Measured in Lua 5.1 on the desktop, the three maps took 117 MiB of memory once loaded (Azeroth 48.2 MiB, Kalimdor 66.4 MiB, map 2991 2.5 MiB) and 297 MiB on disk before obstacles. Carving obstacles under the `medial` rule grows them to 126.4 MiB in memory (Azeroth 52.3 MiB, Kalimdor 71.3 MiB, map 2991 2.8 MiB) and 315.5 MiB on disk (Azeroth 130.7 MiB, Kalimdor 178.1 MiB, map 2991 6.6 MiB), because cells holding a blocked sample stay fine: Azeroth gains about 12% more leaves (see [world-features.md](world-features.md#measurements)). Heights are not stored: they were 63% of the previous format, and the compiler now reduces them to the triangle codes the search reads. Merged leaves cost only their cell map entries, so smoother terrain is cheaper.

Since the data holds walkable surfaces and water (2026-12-15), the averages over Azeroth are, in bytes per tile: `cellMap` 8,192, `fineTriangles` 35,749, `clusterGraph` 23,537, `groundMasks` 16,381, `layerMasks` 14,463, `layerLinks` 8,910, `groupExtras` 4,989, `layerCells` 4,852, `layerPieces` 3,933 and `steepExceptions` 532. The three maps take 202 MiB once loaded and 524 MiB on disk.

A new field, or a field that grows, must state its measured bytes per tile here, the phase it speeds up and by how much, measured on the [benchmark routes](path-search-optimization.md#benchmark-routes). It must be read directly at search time, without decoding into larger tables, and data that can be resolved offline, such as buildings, trees or liquids, should be folded into existing codes by the compiler rather than shipped for the runtime to evaluate. Triangle codes are 2 bytes; 1-byte codes would halve `fineTriangles`, but would leave 192 steep directions, about 1.9 degrees apart, which changes routes.

## Obstacles

Before compiling tiles, the compiler places every collision mesh the map's placement files name and rasterizes it per tile; this is step 1 of [world-features.md](world-features.md#carving-current-data), whose decisions and measurements it records.

**Inputs.** Each `adt_<Y>_<X>_ModelPlacementInformation.csv` row names a model OBJ relative to the CSV; its collision mesh is the `.phys.obj` beside it. A row without one has no collision and is skipped and counted; an empty `.phys.obj` (bushes, plants, critters) is loaded and skipped. Rows repeated in several tiles' files are kept once, by `Type` and `ModelId`. A WMO's collision mesh excludes its doodads, so when a `<wmo>_ModelPlacementInformation.csv` exists beside the WMO's OBJ, its rows are placed too. Each distinct mesh is read once, on all cores, and shared by its placements.

**Transforms.** Rows use wow.export's Blender convention: the model OBJ's `(x, y, z)` is the native Z-up `(x, -z, y)`; it is scaled by `ScaleFactor`, rotated by the Euler angles (`RotationZ`, `RotationX`, `RotationY + 90`) in degrees, applied about X, then Y, then Z, and moved to (`17066.667 − PositionX`, `−(17066.667 − PositionZ)`, `PositionY`). The result `(x, y, z)` is the terrain frame's `(x, z, −y)`, that is exported X, height and Z. A WMO doodad row is placed by its quaternion (`RotationW`, `RotationX`, `RotationY`, `RotationZ`), scale and position in the WMO's native frame, then by the WMO's own transform. The compiler prints a calibration statistic: for every M2 placement whose origin lies on terrain, the lowest collision vertex minus the ground under the origin. On Azeroth its median is about −0.5 yd and its 90th percentile 0, as expected of objects set slightly into the ground; a wrong axis or rotation order would scatter it by yards.

**Player size.** The collision radius and height are read from the DB2 CSVs at the export's version root, two folders above the map directory, as described in [player-movement.md](player-movement.md#collision-cylinder); the compiler prints the races it selected and the values with the race and sex they come from. The headroom band uses the largest radius and height. The step height, 1.15 yd, is not capped at the gnomes' lower collision height (see [player-movement.md](player-movement.md#step-height)). The step height, the 50° slope limit and the raster step are constants at the top of the compiler, because the client data does not hold them.

**Raster.** Each tile is sampled on a 2,048 by 2,048 raster, 16 samples per cell side (0.26 yd). A sample is blocked when a collision triangle lies within the player's radius of it horizontally and the triangle's height over the square of that radius around the sample reaches into the headroom band `(ground + stepHeight, ground + playerHeight]`; the ground is the terrain under the sample, interpolated from the quantized heights. Collision within step height of the ground counts as ground, so floors and paving at ground level stay walkable, and collision entirely below the ground or above the band, such as a bridge deck or a roof high enough to walk under, is ignored. Samples on absent terrain are not tested. For later jump-over work the compiler keeps, per blocked sample, the top of the blocking collision above the ground, and prints a histogram of it; it is not written.

**Carving.** `--obstacle-rule` decides which fine triangles the blocked samples carve:

- `any`: a triangle with any blocked sample in it, including samples on its edges.
- `medial`: a triangle with a blocked sample in its medial triangle, the one joining its edge midpoints. Raw routes run between portal midpoints, which stay inside medial triangles, so they never cross a blocked sample; corners that an object only clips stay open.
- `centroid`: a triangle whose sample nearest its centroid is blocked.

A carved triangle is coded absent and counted as carved. A cell with any blocked sample never merges, so merged leaves stay entirely free and the runtime's merge rule holds; the compiler checks this for every tile.

**Reports.** The map form prints the placement counts, the carved triangles, the blocked samples by obstacle top, the calibration statistic, and the endpoint snap report: for every carved triangle, the horizontal distance from its centroid to the nearest present triangle, as a median, 99th and 99.9th percentiles and maximum, with the farthest sites in world coordinates. That distance is what the runtime's endpoint snap radius must cover (see [path-search.md](path-search.md#query)).

## Testing Compiled Tiles

Identical repeated tile registrations succeed so multiple embedded copies can coexist; conflicting data for the same map and tile is rejected. Embedded copies containing older generated tile data must be updated before they can register tiles with the current runtime.

Desktop tests and benchmarks should use Lua 5.1, the language version of the game client; later versions have different number types and VM performance. Build a stock Lua 5.1.5 interpreter with `cmake -S tools\lua51 -B tools\lua51\build` and `cmake --build tools\lua51\build --config Release`, which downloads the official source, verifies its hash, and writes `tools\lua51\bin\lua51.exe`; the build and binary directories are ignored by Git. With Lua 5.1 available, run `lua tests\run.lua` to run every suite, all at once and each in its own process: `tests\pathfinding.lua` tests walking constraints, holes, seams, endpoint location and registration, `tests\adaptive_mesh.lua` tests adaptive traversal across resolution and tile boundaries and the steep direction encoding, and `tests\debug_commands.lua` tests the debug `path` commands. The pathfinding and adaptive tests also cover path smoothing. Suites and benchmarks share their WoW API stubs, library loading, generated data loading and tile builders through `tests\support.lua`; its tile builder takes heights and codes them with the compiler's rules, so tests still describe terrain by its shape. Pass a generated tile, `lua tests\run.lua <generated-tile.lua>`, to also run `tests\validate_tile.lua`, which checks the adaptive partition, the order and codes of the fine records, the surface fields, including that every ground link crosses inside its triangle, the structure of the steep exceptions, and the structure of the cluster graph when present.

Run `lua tests\validate_map.lua <map-data-dir>` to run `validate_tile.lua` on every tile of a map and print the totals; it lists each invalid tile and exits nonzero if there is one.

`validate_map.lua`, `tools\compiler\steep_exceptions.lua` and `tools\benchmarks\sweep.lua` run one process per logical processor through `support.runWorkers`; set the `NUMBER_OF_PROCESSORS` environment variable lower to leave cores free. Each worker takes items from its own list, then from the end of the others', claiming each by creating a file exclusively. Workers return their results through `support.finishWorker` when they end: one that printed as it went would fill its pipe and wait for the workers read before it.

### Validate Compiled Data

In VS Code, run **Tasks: Run Task**, then **Validate compiled data** to check whatever is in `data/`, without compiling. It runs `tools\compiler\validate_data.ps1`, which needs PowerShell 7 and the Lua 5.1 interpreter above, and finds every `data/<product>/<version>/<map>` folder, whether or not `data/tiles.xml` loads it. Pass `-DataRoot <dir>` to check another folder with the same layout. The checks are:

| Check | Runs | Fails when |
| --- | --- | --- |
| Test suites | `tests\run.lua`, once | a suite fails |
| Tiles | `tests\validate_map.lua`, per map | a tile is invalid |
| Steep exceptions | `tools\compiler\steep_exceptions.lua --strict`, per map | a portal pair disagrees with the data |
| Sweep | `tools\benchmarks\sweep.lua` with 2,000 queries, seed 11, up to 600 yd, per map | a found route fails verification |

The checks run one after another, since each already uses every core. A failed check does not stop the others. The script ends with the result and time in milliseconds of each check, and exits with code 1 if any failed. Map folders get their IDs from `tools/compiler/map_ids.ps1`, as in the compile task; the steep exceptions and sweep checks of a folder with an unknown name fail.

Without `--strict`, `steep_exceptions.lua` exits with code 0 however many pairs disagree. The compile task relies on that, because the staged tiles it examines have no exceptions yet.

### Check Time

The checks run after a compile, before and after they were sped up on 2026-12-16, in milliseconds on a 12-core, 24-thread desktop. Medians of three rounds alternating both versions, except the 10,000-query sweep, run once:

| Check | Before | After |
| --- | --- | --- |
| `tests\run.lua` | 2,772 | 1,499 |
| Validate every tile, three maps | 102,619 | 5,199 |
| Steep exceptions, Azeroth | 17,212 | 8,159 |
| Steep exceptions, Kalimdor | 30,698 | 14,117 |
| Steep exceptions, 2991 | 1,668 | 1,043 |
| Sweep, Azeroth, 2,000 queries | 48,330 | 8,255 |
| Sweep, Azeroth, 10,000 queries | 223,951 | 24,274 |

- **Suites.** Building test tiles took most of the time. Flat terrain now skips the height and slope arithmetic, and the suites run at once.
- **Validation** started a process per tile; `validate_map.lua` checks a whole map.
- **Steep exceptions.** The tool rebuilt a leaf's samples for every portal pair and now keeps the last leaf's. A fixed split of the tiles gave some processes 4.6 times the work of others; workers now share them dynamically, largest files first, and load only the tiles they read.
- **Sweep.** The time is search work, with garbage collection about 3% of it, so it is split among processes.

Results are unchanged: the same exceptions, validation totals, sweep outcomes and test tiles. `measure.lua` stays sequential, since measuring its routes in parallel raised their medians by 4 to 12%. The library and the data are untouched, so the four axes of path-search measurement are too.

## Adaptive Cell Merging

Aligned 2-by-2, 4-by-4, … 128-by-128 blocks of cells collapse into one larger cell, keeping the four-triangle layout, but only when every fine triangle inside, and each of the four larger triangles, is present, has heights, and is below the steep limit. Steep, borderline, and incomplete areas stay at full resolution, so blocked and walkable classification of every point is unchanged and no directional rule applies to a merged triangle. The cell map gives the leaf size of each cell in one `string.byte` call; triangles keep the canonical ID of their block's origin cell. Neighbors across a size change are enumerated by walking the shared edge, with the edge point at the midpoint of the overlap.

The C++ compiler computes these layouts from quantized heights and emits the ready-to-query cell map in the tile files. No in-game layout decoding, quadtree construction, or partition validation is performed; generated layouts are trusted like the other compiled tile contents. The runtime relies on the merge rule: a merged leaf has no stored code and is treated as present and not steep. Only fine cells carry triangle codes, so merging is also what keeps the data small.

Run `lua tools\benchmarks\route.lua <map-data-dir> adaptive|flat [originX originY goalX goalY] [--obstacles <debug-dir>]` to benchmark the actual library search. `adaptive` registers the tiles as compiled and uses the hierarchy; `flat` drops the cluster graphs to time the flat portal search. The benchmark samples route interiors every quarter yard and checks each sample against the fine triangle under it and the directional transition rule, independently of the leaf traversal; cells inside merged leaves count as walkable by the merge rule, which the compiler enforces. With `--obstacles`, each sample is also looked up in the compiler's blocked-sample bitmap and reported as an obstacle violation when a player could not stand there. Desktop Lua timings are not in-game timings.

The benchmark validates the smoothed route that `FindPath` returns. The original desktop prototype, before routing refinements and smoothing, found a 7,707 yd route for the reported long route versus 7,512 yd for the fine search, with 566,700 versus 2,039,700 triangle expansions. Its sampled fine-mesh validation found no blocked-direction violations or uncovered samples; this is not an exhaustive safety guarantee or an in-game result.

A since-removed standalone prototype measured the neighbor leaves per leaf side, counted across tile borders, for balanced and unbalanced merging. On all 736 Azeroth tiles, unbalanced merging produced 3,821,941 leaves; 96.5% of leaf sides had one neighbor, 2.95% two, 0.48% three or four, 0.05% five to eight, and only 67 sides (0.0004%) had more than eight, with a worst case of 128. Balancing is applied per tile, so the balanced variant's remaining sides with more than two neighbors are all at tile borders.

# Navmesh Compiler

`tools/compiler/navmesh_compile.cpp` converts exported terrain tile OBJs into Lua data chunks that register with LibNavMesh. Each chunk stores an adaptive cell layout, a walkability code for every triangle the layout keeps at full resolution, and, when a whole map is compiled together, the tile's part of the map's cluster graph used by hierarchical path search. Heights are used only inside the compiler, to classify slopes and merge cells; the runtime never sees them. Object collision data is not included. Terms such as leaf, cell map, portal, entrance, edge and hub are defined in the [glossary](glossary.md).

## Build and Run

Build the standalone C++17 tool with CMake:

```powershell
$build = Join-Path $env:LOCALAPPDATA "LibNavMeshCompilerBuild"
cmake -S .\tools\compiler -B $build -G "Visual Studio 17 2022" -A x64
cmake --build $build --config Release
```

In VS Code, run **Tasks: Run Task**, then **Compile all exported terrain tiles** to build the compiler and compile every `export/<product>/<version>/maps/<map>/adt_*.obj`. Enter the product and version to load when prompted; all discovered builds are compiled, but only the selected build is included by `data/tiles.xml` because overlapping tiles from different builds cannot be registered together. Each map is compiled in one compiler run (map mode) so its cluster graph can follow portals across tile seams. Output goes to `data/<product>/<version>/<map>/tile_<Y>_<X>.lua`, preserving the source filename's coordinate order, with generated manifests at map and version level. The root addon XML loads the selected manifest, including when the library is embedded. The task requires PowerShell 7 (`pwsh`), CMake, and Visual Studio 2022 C++ build tools; it shows the compiler's progress, with estimated time remaining for the long phases, as it runs.

The task compiles every map directory under each exported version's `maps` folder. It uses map IDs 0 for the `azeroth` folder and 1 for `kalimdor`, and treats any folder named by a number (wow.export uses the map ID when the client gives a map no directory name) as that map ID. Any other folder name fails rather than guessing an ID; add its verified map ID to `$mapIDs` in `tools/compiler/compile_all_tiles.ps1`. Exports with neither vertices nor faces are reported and omitted; malformed or unsupported geometry stops the task. Existing Lua files not represented by the current exports are not deleted or included in the newly generated manifests.

Compile a whole map with its source product and build:

```powershell
& "$build\Release\navmesh_compile.exe" `
  --map-input ".\export\wowf\1.60.1.71346\maps\azeroth" `
  --map-output ".\data\wowf\1.60.1.71346\azeroth" `
  --map-id 0 `
  --source-product wowf `
  --source-build 1.60.1.71346
```

Map mode compiles every `adt_<Y>_<X>.obj` in the input directory on all CPU cores, builds the map's cluster graph, and writes one Lua file per tile, printing an `Output:` line for each. Tiles without geometry are reported and skipped. Regenerating every map takes about 30 minutes on a 24-thread desktop and needs about 5 GB of memory for Kalimdor.

A single tile can still be compiled with `--input <adt.obj> --output <tile.lua>` and the same `--map-id`, `--source-product` and `--source-build` options. Such a tile has no cluster graph, and a map with any tile lacking one is searched without the hierarchy (see below).

The tool writes one Lua file per tile. Keep compiled chunks under `data/<product>/<version>/<map>/` inside the LibNavMesh addon, using the source product, build, and map. The root XML loads the generated tile manifest after `LibNavMesh.lua`; separate load-on-demand data addons are deferred until load time is addressed. Generated data of another schema version is rejected and must be regenerated.

## Current Tile Schema

The compiler accepts terrain tiles with a 533.333-yard horizontal extent, a 257-by-257 coordinate lattice at 533.333/256-yard spacing, the checked four-pattern triangle topology, and at most 65,536 canonical triangle slots. It validates grid alignment, triangle mapping, duplicate slots, edge manifoldness, and fixed neighbor relationships; unsupported geometry fails explicitly.

The generated data has schema version 1. Each tile file calls `LibNavMesh.RegisterTile` with:

- `schemaVersion`, `sourceProduct` and `sourceBuild`: the data format and the client product and build the tile was compiled from. The runtime rejects another schema version, and the first registered tile sets the data source: a tile from another product or build is refused with `DATA_SOURCE_CONFLICT`, so embedded copies of different data versions cannot mix. Carrying them in every tile costs about 85 bytes of disk per tile and three table fields in memory; Lua stores each distinct string once.
- `mapID`, `tileY` and `tileX`: the exported map ID and tile `Y_X` identity.
- `originX` and `originZ`: the exported `X,Z` grid origin. WoW planar `worldX` maps to exported `Z`; `worldY` maps to exported `X`. The grid spacing is the constant 533⅓/256 yd.
- `cellMap`: 4,096 little-endian uint16 values, one per aligned 2-by-2 group of cells in row-major order (`groupZ * 64 + groupX`). A value of 1 to 7 is the level of the merged leaf covering the group, an aligned square of 2 to 128 cells per side. 0 marks a fine group whose sixteen triangles are all absent. A value of 8 or more is 8 plus the index of the group's record in `fineTriangles`. The remaining values are reserved, for example for terrain classes of merged leaves.
- `fineTriangles`: one 32-byte record per fine group that has a present triangle, in cell-map order, holding sixteen little-endian uint16 triangle codes indexed by `(cellZ % 2 * 2 + cellX % 2) * 4 + type`.
- In map mode, `clusterGraph`: the tile's clusters of the map-wide abstract search graph, described under [Cluster Graph](path-search.md#cluster-graph) and laid out as in [Cluster Graph Layout](#cluster-graph-layout).

A triangle code is 0 for an absent triangle, including one with a missing height, and 1 for a present triangle that is not steep. Codes 2 to 63 are reserved for later terrain classes such as liquids, and the runtime reads them as absent. A code of 64 or more marks a steep triangle and records its uphill direction: the code minus 64 is a position on the boundary of the unit square, walked counterclockwise from the bottom of the `x = 1` edge in 16,368 steps per side, so the direction is kept to within 0.004 degrees. The runtime uses only the sign of the direction's dot product with a move, so the gradient's length is not stored.

The canonical triangle ID is `type * 16,384 + cellZ * 128 + cellX`, with four fixed triangle types in each 128-by-128 cell grid. Neighbor relationships are implicit and verified during compilation rather than repeated in each tile file. Adaptive traversal enumerates all neighbors along a leaf edge, including tile seams. The compiler classifies slopes from heights quantized to 16 bits per tile, exactly as the runtime did when it read heights. Step-height, clearance, water, hazards, and placed-object collision are not yet handled.

Packed strings are written as short Lua string literals joined with `table.concat`, which avoids deeply nested concatenation expressions that exceed the WoW Lua parser's syntax-depth limit. Printable bytes other than the backslash and the quote are written as themselves and every other byte as a decimal escape, so the files stay plain ASCII text for Git and addon-host scanners. An escape is padded to three digits only when a digit follows it, because Lua reads up to three digits; this was verified in game.

### Cluster Graph Layout

`clusterGraph` starts with sixteen little-endian uint32 byte offsets, one per cluster in row-major order within the tile, each measured from the start of the string. A cluster block holds a uint16 entrance count, then one uint32 portal key per entrance (`ownerLeafKey * 4 + side`, with side 1 to 3), then two uint16 hub masks per entrance (the hubs it can reach, then the hubs that can reach it; see [Reachability Hubs](path-search.md#reachability-hubs)), then for each entrance a uint16 edge count followed by that many 3-byte little-endian edges, each holding the target's index within the cluster in its low 9 bits and the cost in eighths of a yard in its high 15 bits. A cluster may therefore have at most 512 entrances and an edge may cost at most 32,767 eighths (4,095.875 yd); the compiler stops with an error naming the tile and cluster if either limit is exceeded. The largest cluster in the current data has 263 entrances and the costliest edge 873 yd. A map is searched hierarchically only when every registered tile of it carries a cluster graph.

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

Measured in Lua 5.1 on the desktop, the three maps take 117 MiB of memory once loaded (Azeroth 48.2 MiB, Kalimdor 66.4 MiB, map 2991 2.5 MiB) and 297 MiB on disk. Heights are not stored: they were 63% of the previous format, and the compiler now reduces them to the triangle codes the search reads. Merged leaves cost only their cell map entries, so smoother terrain is cheaper.

A new field, or a field that grows, must state its measured bytes per tile here, the phase it speeds up and by how much, measured on the [benchmark routes](path-search-optimization.md#benchmark-routes). It must be read directly at search time, without decoding into larger tables, and data that can be resolved offline, such as buildings, trees or liquids, should be folded into existing codes by the compiler rather than shipped for the runtime to evaluate. Triangle codes are 2 bytes; 1-byte codes would halve `fineTriangles`, but would leave 192 steep directions, about 1.9 degrees apart, which changes routes.

## Testing Compiled Tiles

Identical repeated tile registrations succeed so multiple embedded copies can coexist; conflicting data for the same map and tile is rejected. Embedded copies containing older generated tile data must be updated before they can register tiles with the current runtime.

Desktop tests and benchmarks should use Lua 5.1, the language version of the game client; later versions have different number types and VM performance. Build a stock Lua 5.1.5 interpreter with `cmake -S tools\lua51 -B tools\lua51\build` and `cmake --build tools\lua51\build --config Release`, which downloads the official source, verifies its hash, and writes `tools\lua51\bin\lua51.exe`; the build and binary directories are ignored by Git. With Lua 5.1 available, run `lua tests\run.lua` to run every suite, each in its own process: `tests\pathfinding.lua` tests walking constraints, holes, seams, endpoint location and registration, `tests\adaptive_mesh.lua` tests adaptive traversal across resolution and tile boundaries and the steep direction encoding, and `tests\debug_commands.lua` tests the debug `path` commands. The pathfinding and adaptive tests also cover path smoothing. Suites and benchmarks share their WoW API stubs, library loading, generated data loading and tile builders through `tests\support.lua`; its tile builder takes heights and codes them with the compiler's rules, so tests still describe terrain by its shape. Pass a generated tile, `lua tests\run.lua <generated-tile.lua>`, to also run `tests\validate_tile.lua`, which checks the adaptive partition, the order and codes of the fine records, and the structure of the cluster graph when present.

## Adaptive Cell Merging

Aligned 2-by-2, 4-by-4, … 128-by-128 blocks of cells collapse into one larger cell, keeping the four-triangle layout, but only when every fine triangle inside, and each of the four larger triangles, is present, has heights, and is below the steep limit. Steep, borderline, and incomplete areas stay at full resolution, so blocked and walkable classification of every point is unchanged and no directional rule applies to a merged triangle. The cell map gives the leaf size of each cell in one `string.byte` call; triangles keep the canonical ID of their block's origin cell. Neighbors across a size change are enumerated by walking the shared edge, with the edge point at the midpoint of the overlap.

The C++ compiler computes these layouts from quantized heights and emits the ready-to-query cell map in the tile files. No in-game layout decoding, quadtree construction, or partition validation is performed; generated layouts are trusted like the other compiled tile contents. The runtime relies on the merge rule: a merged leaf has no stored code and is treated as present and not steep. Only fine cells carry triangle codes, so merging is also what keeps the data small.

Run `lua tools\benchmarks\route.lua <map-data-dir> adaptive|flat [originX originY goalX goalY]` to benchmark the actual library search. `adaptive` registers the tiles as compiled and uses the hierarchy; `flat` drops the cluster graphs to time the flat portal search. The benchmark samples route interiors every quarter yard and checks each sample against the fine triangle under it and the directional transition rule, independently of the leaf traversal; cells inside merged leaves count as walkable by the merge rule, which the compiler enforces. Desktop Lua timings are not in-game timings.

The benchmark validates the smoothed route that `FindPath` returns. The original desktop prototype, before routing refinements and smoothing, found a 7,707 yd route for the reported long route versus 7,512 yd for the fine search, with 566,700 versus 2,039,700 triangle expansions. Its sampled fine-mesh validation found no blocked-direction violations or uncovered samples; this is not an exhaustive safety guarantee or an in-game result.

A since-removed standalone prototype measured the neighbor leaves per leaf side, counted across tile borders, for balanced and unbalanced merging. On all 736 Azeroth tiles, unbalanced merging produced 3,821,941 leaves; 96.5% of leaf sides had one neighbor, 2.95% two, 0.48% three or four, 0.05% five to eight, and only 67 sides (0.0004%) had more than eight, with a worst case of 128. Balancing is applied per tile, so the balanced variant's remaining sides with more than two neighbors are all at tile borders.

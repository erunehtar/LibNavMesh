# Terrain Heightfield Compiler

`tools/compiler/navmesh_compile.cpp` converts exported terrain tile OBJs into Lua data chunks that register with LibNavMesh. Each chunk stores a heightfield, a per-triangle presence mask, an adaptive cell layout computed offline from quantized heights, and, when a whole map is compiled together, the tile's part of the map's cluster graph used by hierarchical path search. Object collision data is not included.

## Build and Run

Build the standalone C++17 tool with CMake:

```powershell
$build = Join-Path $env:LOCALAPPDATA "LibNavMeshCompilerBuild"
cmake -S .\tools\compiler -B $build -G "Visual Studio 17 2022" -A x64
cmake --build $build --config Release
```

In VS Code, run **Tasks: Run Task**, then **Compile all exported terrain tiles** to build the compiler and compile every `export/<product>/<version>/maps/<map>/adt_*.obj`. Enter the product and version to load when prompted; all discovered builds are compiled, but only the selected build is included by `data/tiles.xml` because overlapping tiles from different builds cannot be registered together. Each map is compiled in one compiler run (map mode) so its cluster graph can follow portals across tile seams. Output goes to `data/<product>/<version>/<map>/tile_<Y>_<X>.lua`, preserving the source filename's coordinate order, with generated manifests at map and version level. The root addon XML loads the selected manifest, including when the library is embedded. The task requires PowerShell 7 (`pwsh`), CMake, and Visual Studio 2022 C++ build tools; it shows the compiler's progress, with estimated time remaining for the long phases, as it runs.

The task compiles every map directory under each exported version's `maps` folder. It uses map IDs 0 for the `azeroth` folder and 1 for `kalimdor`, and treats any folder named by a number (wow.export uses the map ID when the client gives a map no directory name) as that map ID. Any other folder name fails rather than guessing an ID; add its verified map ID to `$mapIDs` in `tools/compiler/compile_all_tiles.ps1`. Exports with neither vertices nor faces are reported and omitted; malformed or unsupported geometry stops the task. Existing Lua files not represented by the current exports are not deleted or included in the newly generated manifests.

Compile a whole map with explicit source metadata:

```powershell
& "$build\Release\navmesh_compile.exe" `
  --map-input ".\export\wowf\1.60.1.71346\maps\azeroth" `
  --map-output ".\data\wowf\1.60.1.71346\azeroth" `
  --map-id 0 `
  --source-product wowf `
  --source-build 1.60.1.71346
```

Map mode compiles every `adt_<Y>_<X>.obj` in the input directory on all CPU cores, builds the map's cluster graph, and writes one Lua file per tile, printing an `Output:` line for each. Tiles without geometry are reported and skipped. Regenerating every map takes about 30 minutes on a 24-thread desktop and needs about 5 GB of memory for Kalimdor.

A single tile can still be compiled with `--input <adt.obj> --output <tile.lua>` and the same metadata options. Such a tile has no cluster graph, and a map with any tile lacking one is searched without the hierarchy (see below).

The tool writes one Lua file per tile. Keep compiled chunks under `data/<product>/<version>/<map>/` inside the LibNavMesh addon, using the source product, build, and map. The root XML loads the generated tile manifest after `LibNavMesh.lua`; separate load-on-demand data addons are deferred until load time is addressed. Older generated tiles containing `walkableMask` are incompatible with this pre-release format and must be regenerated.

## Current Tile Schema

The compiler accepts terrain tiles with a 533.333-yard horizontal extent, a 257-by-257 coordinate lattice at 533.333/256-yard spacing, the checked four-pattern triangle topology, and at most 65,536 canonical triangle slots. It validates grid alignment, triangle mapping, duplicate slots, edge manifoldness, and fixed neighbor relationships; unsupported geometry fails explicitly.

Each tile file calls `LibNavMesh.RegisterTile` with:

- Source product/build, exported map ID, and tile `Y_X` identity.
- The exported `X,Z` grid origin and spacing. WoW planar `worldX` maps to exported `Z`; `worldY` maps to exported `X`.
- 33,025 little-endian uint16 height samples in checkerboard-grid order. Code `65535` means that sample is absent; the remaining codes are decoded with `heightMinimum` and `heightScale`.
- When `triangleCount` is less than 65,536, an 8,192-byte, least-significant-bit-first `trianglePresenceMask` indexed by canonical triangle ID. A bit is set exactly when the source triangle exists, regardless of slope; a clear bit marks a missing triangle. When `triangleCount` is 65,536, the mask may be omitted and every triangle is present. For compatibility, the runtime also accepts a full all-ones mask.
- An 8,192-byte `adaptiveLevelMap`, containing two row-major cell levels per byte, low nibble first. Levels 0 through 7 represent aligned square leaves of 1 through 128 fine cells per side. The compiler constructs a complete, unbalanced quadtree partition; the runtime uses these bytes directly. Older tiles without a layout retain fine-resolution traversal.
- In map mode, a `clusterGraph` string holding the tile's clusters of the map-wide abstract search graph, described under [Cluster Graph](#cluster-graph). It requires `adaptiveLevelMap`.

The height sample grid uses lattice coordinates `gridX,gridZ` from 0 through 256, with samples where `(gridX + gridZ) % 2 == 0`. Its zero-based sample index is `(gridZ / 2) * 257 + gridX / 2` for even `gridZ`, and `(gridZ / 2) * 257 + 129 + (gridX - 1) / 2` for odd `gridZ`.

The canonical triangle ID is `type * 16,384 + cellZ * 128 + cellX`, with four fixed triangle types in each 128-by-128 cell grid. Neighbor relationships are implicit and verified during compilation rather than repeated in each tile file. Adaptive traversal enumerates all neighbors along a leaf edge, including tile seams. Slope values are not stored; the runtime derives them from quantized heights. Step-height, clearance, water, hazards, and placed-object collision are not yet handled.

The packed height payload is 66,050 bytes per tile, plus 8,192 bytes for the adaptive layout, another 8,192 bytes for the mask on partial tiles, and the variable-size cluster graph, before Lua source escaping. Each byte is emitted as a three-digit decimal Lua escape inside short string literals joined with `table.concat`; this avoids deeply nested concatenation expressions that exceed the WoW Lua parser's syntax-depth limit.

## Testing Compiled Tiles

Identical repeated tile registrations succeed so multiple embedded copies can coexist; conflicting data for the same map and tile is rejected. Embedded copies containing older generated tile data must be updated before they can register tiles with the current runtime.

Desktop tests and benchmarks should use Lua 5.1, the language version of the game client; later versions have different number types and VM performance. Build a stock Lua 5.1.5 interpreter with `cmake -S tools\lua51 -B tools\lua51\build` and `cmake --build tools\lua51\build --config Release`, which downloads the official source, verifies its hash, and writes `tools\lua51\bin\lua51.exe`; the build and binary directories are ignored by Git. With Lua 5.1 available, run `lua tests\run.lua` to run every suite, each in its own process: `tests\pathfinding.lua` tests walking constraints, holes, seams and endpoint location, `tests\adaptive_mesh.lua` tests adaptive traversal across resolution and tile boundaries, and `tests\debug_commands.lua` tests the debug `path` commands. The pathfinding and adaptive tests also cover path smoothing. Suites and benchmarks share their WoW API stubs, library loading and tile builders through `tests\support.lua`. Pass a generated tile, `lua tests\run.lua <generated-tile.lua> [expected-triangle-count]`, to also run `tests\tile_output.lua`, which checks the presence mask, adaptive partition, merged-triangle slope and presence constraints, and the structure of the cluster graph when present.

## Adaptive Cell Merging

Aligned 2-by-2, 4-by-4, … 128-by-128 blocks of cells collapse into one larger cell, keeping the four-triangle layout, but only when every fine triangle inside, and each of the four larger triangles, is present, has heights, and is below the steep limit. Steep, borderline, and incomplete areas stay at full resolution, so blocked and walkable classification of every point is unchanged and no directional rule applies to a merged triangle. A per-tile level map gives the leaf size of each cell in one `string.byte` lookup; triangles keep the canonical ID of their block's origin cell. Neighbors across a size change are enumerated by walking the shared edge, with the edge point at the midpoint of the overlap.

The C++ compiler computes these layouts from the same quantized heights used by the runtime and emits the ready-to-query level maps in the tile files. No in-game layout decoding, quadtree construction, or partition validation is performed; generated layouts are trusted like the other compiled tile contents. The runtime relies on the merge rule: it never reads heights for a merged leaf and treats it as present and not steep. Tiles lacking a layout are treated as fine-resolution cells. This remains an experimental additive format and still requires the full fine height data; it does not reduce total data size.

Run `lua tools\benchmarks\route.lua <data-dir> adaptive|flat [originX originY goalX goalY]` to benchmark the actual library search. `adaptive` registers the tiles as compiled and uses the hierarchy; `flat` drops the cluster graphs to time the flat portal search. The benchmark samples route interiors every quarter yard against the original fine mesh and directional transition rule. Desktop Lua timings are not in-game timings.

The benchmark validates the smoothed route that `FindPath` returns. The original desktop prototype, before routing refinements and smoothing, found a 7,707 yd route for the reported long route versus 7,512 yd for the fine search, with 566,700 versus 2,039,700 triangle expansions. Its sampled fine-mesh validation found no blocked-direction violations or uncovered samples; this is not an exhaustive safety guarantee or an in-game result.

A since-removed standalone prototype measured the neighbor leaves per leaf side, counted across tile borders, for balanced and unbalanced merging. On all 736 Azeroth tiles, unbalanced merging produced 3,821,941 leaves; 96.5% of leaf sides had one neighbor, 2.95% two, 0.48% three or four, 0.05% five to eight, and only 67 sides (0.0004%) had more than eight, with a worst case of 128. Balancing is applied per tile, so the balanced variant's remaining sides with more than two neighbors are all at tile borders.

## Path Search

`FindPath` searches a graph of portals. A portal is the full shared edge between two adjacent leaves, located at its midpoint; it belongs to the smaller leaf, or to the one with the lower key when both have the same size. Moving through a leaf from one of its portals to another costs the straight-line distance between their midpoints and is allowed only if the steep-uphill rule permits that direction on the leaf. Each raw route segment therefore lies inside one leaf and obeys the movement rules. Portals are discovered lazily from the level maps, crossing tile seams and size changes. Only planar distance is supported; the least-ascent cost was removed before the library shipped.

### Cluster Graph

The map is divided into clusters of 32 by 32 fine cells (about 133 yd), 16 per tile, by each leaf's origin cell. Border portals between two clusters are grouped into entrances: contiguous portals on the same border line, spanning at most 60 yd, where a portal joins the group's first portal (its representative) only if bounded searches show that both can reach each other within 1.5 times their gap plus 4 yd, in both directions and on both sides of the border. Steep terrain therefore never merges portals that are not mutually reachable. For every entrance the compiler runs Dijkstra over the portal graph inside each of its clusters and stores directed costs to the cluster's other entrances. An edge i→k is dropped when a route through another entrance j is at most 2 yd plus 3% longer, so the abstract graph keeps the alternatives that matter.

`clusterGraph` starts with sixteen little-endian uint32 byte offsets, one per cluster in row-major order within the tile, each measured from the start of the string. A cluster block holds a uint16 entrance count, then one uint32 portal key per entrance (`ownerLeafKey * 4 + side`, with side 1 to 3), then two uint16 hub masks per entrance (the hubs it can reach, then the hubs that can reach it; see below), then for each entrance a uint16 edge count followed by that many pairs of uint16 target index within the cluster and uint16 cost in eighths of a yard (1 to 65,534). A map is searched hierarchically only when every registered tile of it carries a cluster graph.

### Reachability Hubs

Steep slopes make many moves one-way: a slope can be walked down but not up. Reachability between entrances is therefore directed, and an unreachable destination would otherwise make the abstract search exhaust everything the origin can reach, which can be half a continent. The compiler finds the strongly connected groups of entrances (sets that can all reach each other) and takes the 16 largest of each map as hubs. Each entrance records a 16-bit mask of the hubs it can reach and a mask of the hubs that can reach it; an entrance whose two masks share a bit belongs to that hub.

### Query

A query locates both endpoints, accepting one up to 0.002 grid units (about 0.004 yd) outside its tile's grid so that a point in a seam gap still lands on the nearest grid edge; where an endpoint lies on a boundary it takes a containing triangle with complete heights, then the one with the nearest centroid. Two endpoints in the same leaf are joined by a straight segment unless that climbs a steep triangle, in which case the route is searched like any other, since it may leave the leaf and walk back down into it. Otherwise the query floods the origin's cluster forward and the destination's cluster backward over the portal graph to connect them to their entrances, and runs A* with a straight-line heuristic over the abstract graph. If a hub is reachable from an origin entrance and reaches a destination entrance, a route is certain and the search runs normally. Otherwise every route avoids all hubs, so the search skips hub entrances: it either finds such a route or fails after a few thousand entrances at most. Each abstract hop is then walked in a straight line when the segment between its two points passes the walkability test used for smoothing, and otherwise refined by an A* search over portals limited to that hop's cluster. Maps without cluster graphs, and the unexpected case of a hop that cannot be refined, use a flat A* over the whole portal graph instead.

### Smoothing and Verification

The raw route is smoothed before it is returned. A greedy pass walks forward from each waypoint and keeps the farthest later waypoint reachable by a straight segment, so most intermediate waypoints disappear. Reachability is not monotonic along a route, so a second pass retries every later waypoint, farthest first; a third pass could not shrink the route further, because each waypoint's farthest walkable successor stays a candidate and every candidate beyond it already failed. A segment is walkable only if every leaf it crosses is checked exactly: the segment is split at each leaf's diagonals, every triangle it covers must be present, and the directional rule must allow the segment's heading, which takes one dot product per triangle. A segment that only ends on a diagonal or leaf boundary, within 0.000001 yd, touches the triangle beyond it without entering it, so that triangle is not checked. A segment lying on a cell line within 0.003 yd is also checked 0.005 yd to either side, so that triangles on both sides of the line must allow it. Compiled tile origins are up to 0.0013 yd off the 533⅓ yd grid, so neighboring tile grids can leave a gap or overlap of up to 0.0026 yd at a seam; the boundary tolerance and offset cover it. A segment crossing a seam gap resumes where it enters the next tile's grid, in the tile it is heading into, and a segment that ends in the gap only touches the seam.

Finally, every segment of the returned route is checked again with the same test; if any fails, `FindPath` reports `NO_PATH` instead of returning a route that could break the uphill rule. Smoothing never lengthens a route.

After reloading the addon in game with debugging enabled, `/libnavmesh path ...` builds and displays routes through map waypoints, and `/libnavmesh clear` removes every debug route. These commands require debugging to be enabled locally before reloading the addon.

# Terrain Heightfield Compiler

`tools/navmesh_compile.cpp` converts one exported terrain tile OBJ into a Lua data chunk that registers with LibNavMesh. It stores a heightfield, a per-triangle presence mask, and an adaptive cell layout computed offline from quantized heights. Object collision data is not included.

## Build and Run

Build the standalone C++17 tool with CMake:

```powershell
$build = Join-Path $env:LOCALAPPDATA "LibNavMeshCompilerBuild"
cmake -S .\tools -B $build -G "Visual Studio 17 2022" -A x64
cmake --build $build --config Release
```

In VS Code, run **Tasks: Run Task**, then **Compile all exported terrain tiles** to build the compiler and compile every `export/<product>/<version>/maps/<map>/adt_*.obj`. Enter the product and version to load when prompted; all discovered builds are compiled, but only the selected build is included by `data/tiles.xml` because overlapping tiles from different builds cannot be registered together. Output goes to `data/<product>/<version>/<map>/tile_<Y>_<X>.lua`, preserving the source filename's coordinate order, with generated manifests at map and version level. The root addon XML loads the selected manifest, including when the library is embedded. The task requires Windows PowerShell, CMake, and Visual Studio 2022 C++ build tools.

The task compiles every map directory under each exported version's `maps` folder. It uses map IDs 0 for the `azeroth` folder and 1 for `kalimdor`, and treats any folder named by a number (wow.export uses the map ID when the client gives a map no directory name) as that map ID. Any other folder name fails rather than guessing an ID; add its verified map ID to `$mapIDs` in `tools/compile_all_tiles.ps1`. Exports with neither vertices nor faces are reported and omitted; malformed or unsupported geometry stops the task. Existing Lua files not represented by the current exports are not deleted or included in the newly generated manifests.

Convert a tile with explicit source metadata:

```powershell
& "$build\Release\navmesh_compile.exe" `
  --input ".\export\wowf\1.60.1.71309\maps\azeroth\adt_33_41.obj" `
  --output ".\data\wowf\1.60.1.71309\azeroth\tile_33_41.lua" `
  --map-id 0 `
  --source-product wowf `
  --source-build 1.60.1.71309
```

The tool writes one Lua file per tile. Keep compiled chunks under `data/<product>/<version>/<map>/` inside the LibNavMesh addon, using the source product, build, and map. The root XML loads the generated tile manifest after `LibNavMesh.lua`; separate load-on-demand data addons are deferred until load time is addressed. Older generated tiles containing `walkableMask` are incompatible with this pre-release format and must be regenerated.

## Current Tile Schema

The compiler accepts terrain tiles with a 533.333-yard horizontal extent, a 257-by-257 coordinate lattice at 533.333/256-yard spacing, the checked four-pattern triangle topology, and at most 65,536 canonical triangle slots. It validates grid alignment, triangle mapping, duplicate slots, edge manifoldness, and fixed neighbor relationships; unsupported geometry fails explicitly.

Each tile file calls `LibNavMesh.RegisterTile` with:

- Source product/build, exported map ID, and tile `Y_X` identity.
- The exported `X,Z` grid origin and spacing. WoW planar `worldX` maps to exported `Z`; `worldY` maps to exported `X`.
- 33,025 little-endian uint16 height samples in checkerboard-grid order. Code `65535` means that sample is absent; the remaining codes are decoded with `heightMinimum` and `heightScale`.
- When `triangleCount` is less than 65,536, an 8,192-byte, least-significant-bit-first `trianglePresenceMask` indexed by canonical triangle ID. A bit is set exactly when the source triangle exists, regardless of slope; a clear bit marks a missing triangle. When `triangleCount` is 65,536, the mask may be omitted and every triangle is present. For compatibility, the runtime also accepts a full all-ones mask.
- An 8,192-byte `adaptiveLevelMap`, containing two row-major cell levels per byte, low nibble first. Levels 0 through 7 represent aligned square leaves of 1 through 128 fine cells per side. The compiler constructs a complete, unbalanced quadtree partition; the runtime uses these bytes directly. Older tiles without a layout retain fine-resolution traversal.

The height sample grid uses lattice coordinates `gridX,gridZ` from 0 through 256, with samples where `(gridX + gridZ) % 2 == 0`. Its zero-based sample index is `(gridZ / 2) * 257 + gridX / 2` for even `gridZ`, and `(gridZ / 2) * 257 + 129 + (gridX - 1) / 2` for odd `gridZ`.

The canonical triangle ID is `type * 16,384 + cellZ * 128 + cellX`, with four fixed triangle types in each 128-by-128 cell grid. Neighbor relationships are implicit and verified during compilation rather than repeated in each tile file. Adaptive traversal enumerates all neighbors along a leaf edge, including tile seams. Slope values are not stored; the runtime derives them from quantized heights. Step-height, clearance, water, hazards, and placed-object collision are not yet handled.

The fine search uses straight-line distance and lower bounds derived from the fixed triangle topology. The adaptive search uses straight-line distance because variable-sized triangles invalidate those topology bounds. For maps with exceptionally large tile origins, fine search also falls back to straight-line distance to avoid precision loss.

The packed height payload is 66,050 bytes per tile, plus 8,192 bytes for the adaptive layout and another 8,192 bytes for the mask on partial tiles, before Lua source escaping. Each byte is emitted as a three-digit decimal Lua escape inside short string literals joined with `table.concat`; this avoids deeply nested concatenation expressions that exceed the WoW Lua parser's syntax-depth limit.

## Testing Compiled Tiles

Identical repeated tile registrations succeed so multiple embedded copies can coexist; conflicting data for the same map and tile is rejected. Embedded copies containing older generated tile data must be updated before they can register tiles with the current runtime.

Desktop tests and benchmarks should use Lua 5.1, the language version of the game client; later versions have different number types and VM performance. Build a stock Lua 5.1.5 interpreter with `cmake -S tools\lua51 -B tools\lua51\build` and `cmake --build tools\lua51\build --config Release`, which downloads the official source, verifies its hash, and writes `tools\lua51\bin\lua51.exe`; the build and binary directories are ignored by Git. With Lua 5.1 available, run `lua tests\directional-pathfinding.lua` from the repository root to test walking constraints and holes, `lua tests\heuristic.lua` to check topology-bound consistency, `lua tests\adaptive-mesh.lua` to test adaptive traversal across resolution and tile boundaries, and `lua tests\debug-route.lua` to test debug route argument handling. The directional and adaptive tests also cover path smoothing. Run `lua tests\compiler-output.lua <generated-tile.lua> [expected-triangle-count]` to check the presence mask, adaptive partition, and merged-triangle slope and presence constraints.

## Adaptive Cell Merging

Aligned 2-by-2, 4-by-4, … 128-by-128 blocks of cells collapse into one larger cell, keeping the four-triangle layout, but only when every fine triangle inside, and each of the four larger triangles, is present, has heights, and is below the steep limit. Steep, borderline, and incomplete areas stay at full resolution, so blocked and walkable classification of every point is unchanged and no directional rule applies to a merged triangle. A per-tile level map gives the leaf size of each cell in one `string.byte` lookup; triangles keep the canonical ID of their block's origin cell. Neighbors across a size change are enumerated by walking the shared edge, with the edge point at the midpoint of the overlap.

Run `lua tools\benchmark_adaptive.lua <data-dir> [fine|adaptive|adaptive-unbalanced] [originX originY goalX goalY]` for the standalone search prototype and `lua tools\benchmark_adaptive.lua <data-dir> analyze` for all-tile size and neighbor histograms. `fine` uses the same search with every cell at level 0. Its reference route lengths match the production fine search. These standalone measurements build levels in memory and do not test the library integration.

The C++ compiler computes these layouts from the same quantized heights used by the runtime and emits the ready-to-query level maps in the tile files. No in-game layout decoding, quadtree construction, or partition validation is performed; generated layouts are trusted like the other compiled tile contents. If any tile in a map contains a layout, that map uses adaptive neighbor traversal, with tiles lacking a layout treated as fine-resolution cells. This remains an experimental additive format and still requires the full fine height data; it does not reduce total data size.

Run `lua tools\benchmark_adaptive_runtime.lua <data-dir> fine` or `lua tools\benchmark_adaptive_runtime.lua <data-dir> adaptive [planar|ascent] [originX originY goalX goalY]` to benchmark the actual library search. The benchmark requires layouts for every tile in adaptive mode and samples route interiors every quarter yard against the original fine mesh and directional transition rule. Desktop Lua timings are not in-game timings.

The benchmark validates the smoothed route that `FindPath` returns. The original desktop prototype, before routing refinements and smoothing, found a 7,707 yd route for the reported long route versus 7,512 yd for the fine search, with 566,700 versus 2,039,700 triangle expansions. Its sampled fine-mesh validation found no blocked-direction violations or uncovered samples; this is not an exhaustive safety guarantee or an in-game result.

Run `lua tools\benchmark_adaptive.lua <data-dir> analyze` to build both variants for every tile and print tile classes plus a histogram of neighbor leaves per leaf side, counted across tile borders. On all 736 Azeroth tiles, unbalanced merging produced 3,821,941 leaves; 96.5% of leaf sides had one neighbor, 2.95% two, 0.48% three or four, 0.05% five to eight, and only 67 sides (0.0004%) had more than eight, with a worst case of 128. Balancing is applied per tile, so the balanced variant's remaining sides with more than two neighbors are all at tile borders.

## Adaptive Route Construction and Smoothing

On adaptive maps the search prices each step through the point where the route crosses the shared edge between two leaves. Next to a steep triangle the crossing is the edge midpoint, because the directional rule pins the portal. Between two non-steep triangles it is the point on the edge, found with a Fermat (shortest-path) construction toward the goal, so it can slide along the edge. Neighbor lookups across a tile seam resolve cells inside merged leaves to their canonical leaf. When the reconstructed route enters and leaves a free leaf along the same edge line, the waypoint is the midpoint of the two crossings pushed 0.5 yd into the leaf instead of the leaf centroid, which avoids spikes. Waypoints are then straightened along their portal edges, again kept 0.5 yd inside.

The finished route is smoothed before it is returned. A greedy pass walks forward from each waypoint and keeps the farthest later waypoint reachable by a straight segment, so most intermediate waypoints disappear. Reachability is not monotonic along a route, so one or more further passes retry every later waypoint, farthest first, until the route stops shrinking. A segment is walkable only if every leaf it crosses is checked exactly: the segment is split at each leaf's diagonals, every triangle it covers must be present, and the directional rule must allow the segment's heading, which takes one dot product per triangle. Segments cross tile seams freely, and a probe that overshoots a tile edge by a tiny amount is clamped back inside. In least-ascent mode a shortcut must also not cost more than the route it replaces, with ascent integrated along the segment. Smoothing therefore never lengthens a planar route or breaks the movement rules, and it can return a shorter route than the raw search.

Smoothing the route from the Stormwind entrance to the south entrance of Blackrock Mountain on a desktop reduced it from 1,146 to 23 waypoints and about 5,430 yd. Bends remain where steep terrain forces them. Desktop timings are not in-game timings.

After reloading the addon in game with debugging enabled, run `/libnavmesh sample` to see the candidate tile and whether its data registered, interpolate terrain height, and report triangle presence and the unsigned steepest surface angle. This diagnostic does not test pathfinding or confirm that a movement threshold matches gameplay.

Run `/libnavmesh route planar` or `/libnavmesh route ascent` to find and display the fixed test route using planar distance or planar distance plus uphill gain, respectively. `/libnavmesh route` defaults to planar distance; the selected cost appears in the output. Use `/libnavmesh clear` to remove the debug route. These commands require debugging to be enabled locally before reloading the addon.

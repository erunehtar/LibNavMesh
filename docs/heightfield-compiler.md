# Terrain Heightfield Compiler

`tools/navmesh_compile.cpp` converts one exported terrain tile OBJ into a Lua data chunk that registers with LibNavMesh. The current schema stores a compact heightfield and a per-triangle presence mask; it does not classify slopes, encode movement rules, or include object collision data.

## Build and Run

Build the standalone C++17 tool with CMake:

```powershell
$build = Join-Path $env:LOCALAPPDATA "LibNavMeshCompilerBuild"
cmake -S .\tools -B $build -G "Visual Studio 17 2022" -A x64
cmake --build $build --config Release
```

In VS Code, run **Tasks: Run Task**, then **Compile all exported terrain tiles** to build the compiler and compile every `export/<product>/<version>/maps/<map>/adt_*.obj`. Enter the product and version to load when prompted; all discovered builds are compiled, but only the selected build is included by `data/tiles.xml` because overlapping tiles from different builds cannot be registered together. Output goes to `data/<product>/<version>/<map>/tile_<Y>_<X>.lua`, preserving the source filename's coordinate order, with generated manifests at map and version level. The root addon XML loads the selected manifest, including when the library is embedded. The task requires Windows PowerShell, CMake, and Visual Studio 2022 C++ build tools.

The task uses map IDs 0 for Azeroth and 1 for Kalimdor and fails on unknown map directories rather than guessing an ID. Add verified world map IDs to `tools/compile_all_tiles.ps1` before compiling other maps. Exports with neither vertices nor faces are reported and omitted; malformed or unsupported geometry stops the task. Existing Lua files not represented by the current exports are not deleted or included in the newly generated manifests.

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

The compiler accepts terrain tiles with a 533.333-unit horizontal extent, a 257-by-257 coordinate lattice at 533.333/256-unit spacing, the checked four-pattern triangle topology, and at most 65,536 canonical triangle slots. It validates grid alignment, triangle mapping, duplicate slots, edge manifoldness, and fixed neighbor relationships; unsupported geometry fails explicitly.

Each tile file calls `LibNavMesh.RegisterTile` with:

- Source product/build, exported map ID, and tile `Y_X` identity.
- The exported `X,Z` grid origin and spacing. WoW planar `worldX` maps to exported `Z`; `worldY` maps to exported `X`.
- 33,025 little-endian uint16 height samples in checkerboard-grid order. Code `65535` means that sample is absent; the remaining codes are decoded with `heightMinimum` and `heightScale`.
- When `triangleCount` is less than 65,536, an 8,192-byte, least-significant-bit-first `trianglePresenceMask` indexed by canonical triangle ID. A bit is set exactly when the source triangle exists, regardless of slope; a clear bit marks a missing triangle. When `triangleCount` is 65,536, the mask may be omitted and every triangle is present. For compatibility, the runtime also accepts a full all-ones mask.

The height sample grid uses lattice coordinates `gridX,gridZ` from 0 through 256, with samples where `(gridX + gridZ) % 2 == 0`. Its zero-based sample index is `(gridZ / 2) * 257 + gridX / 2` for even `gridZ`, and `(gridZ / 2) * 257 + 129 + (gridX - 1) / 2` for odd `gridZ`.

The canonical triangle ID is `type * 16,384 + cellZ * 128 + cellX`, with four fixed triangle types in each 128-by-128 cell grid. Neighbor relationships are implicit in that topology and are verified during compilation rather than repeated in each tile file. The runtime uses fixed neighbor offsets and checks the presence mask and tile boundaries during each search; no per-triangle adjacency data needs to be baked or allocated. Slope values are not stored; the runtime derives them from quantized heights. Step-height, clearance, water, hazards, and placed-object collision are not yet handled.

The search uses straight-line distance and lower bounds derived from the fixed triangle topology. The topology bounds conservatively account for grid-spacing tolerance, tile seams, and the destination's offset from its triangle centroid; they remain lower bounds for both planar distance and distance plus ascent. For maps with exceptionally large tile origins, the search falls back to straight-line distance to avoid precision loss. These bounds need no additional compiled data.

The packed height payload is 66,050 bytes per tile, with an additional 8,192 bytes for the mask on partial tiles, before Lua source escaping. Each byte is emitted as a three-digit decimal Lua escape inside short string literals joined with `table.concat`; this avoids deeply nested concatenation expressions that exceed the WoW Lua parser's syntax-depth limit.

## Testing Compiled Tiles

Identical repeated tile registrations succeed so multiple embedded copies can coexist; conflicting data for the same map and tile is rejected. Embedded copies containing older generated tile data must be updated before they can register tiles with the current runtime.

With Lua 5.1 available, run `lua tests\directional-pathfinding.lua` from the repository root to test walking constraints and holes, `lua tests\heuristic.lua` to check topology-bound consistency, and `lua tests\debug-route.lua` to test debug route argument handling. Run `lua tests\compiler-output.lua <generated-tile.lua> [expected-triangle-count]` to check a generated tile's presence mask.

After reloading the addon in game with debugging enabled, run `/libnavmesh sample` to see the candidate tile and whether its data registered, interpolate terrain height, and report triangle presence and the unsigned steepest surface angle. This diagnostic does not test pathfinding or confirm that a movement threshold matches gameplay.

Run `/libnavmesh route planar` or `/libnavmesh route ascent` to find and display the fixed test route using planar distance or planar distance plus uphill gain, respectively. `/libnavmesh route` defaults to planar distance; the selected cost appears in the output. Use `/libnavmesh clear` to remove the debug route. These commands require debugging to be enabled locally before reloading the addon.

# Terrain Heightfield Compiler

`tools/navmesh_compile.cpp` converts one exported terrain tile OBJ into a Lua data chunk that registers with LibNavMesh. The current schema is a compact heightfield and a per-triangle slope-threshold mask (`walkableMask` in the current schema); it does not contain a pathfinder or object collision data.

## Build and Run

Build the standalone C++17 tool with CMake:

```powershell
$build = Join-Path $env:LOCALAPPDATA "LibNavMeshCompilerBuild"
cmake -S .\tools -B $build -G "Visual Studio 17 2022" -A x64
cmake --build $build --config Release
```

In VS Code, run **Tasks: Run Task**, then **Compile all exported terrain tiles** to build the compiler and compile every `export/<product>/<version>/maps/<map>/adt_*.obj`. Enter the product and version to load when prompted; all discovered builds are compiled, but only the selected build is included by `data/tiles.xml` because overlapping tiles from different builds cannot be registered together. Output goes to `data/<product>/<version>/<map>/tile_<Y>_<X>.lua`, preserving the source filename's coordinate order, with generated manifests at map and version level. The root addon XML loads the selected manifest, including when the library is embedded. The task requires Windows PowerShell, CMake, and Visual Studio 2022 C++ build tools.

The task uses map IDs 0 for Azeroth and 1 for Kalimdor and fails on unknown map directories rather than guessing an ID. Add verified world map IDs to `tools/compile_all_tiles.ps1` before compiling other maps. Exports with neither vertices nor faces are reported and omitted; malformed or unsupported geometry stops the task. Existing Lua files not represented by the current exports are not deleted or included in the newly generated manifests.

Convert a tile with explicit source metadata and an explicit slope limit:

```powershell
& "$build\Release\navmesh_compile.exe" `
  --input ".\export\wowf\1.60.1.71309\maps\azeroth\adt_33_41.obj" `
  --output ".\data\wowf\1.60.1.71309\azeroth\tile_33_41.lua" `
  --map-id 0 `
  --source-product wowf `
  --source-build 1.60.1.71309 `
  --max-slope-degrees 50
```

`--max-slope-degrees` is required. The task uses 50 degrees, based on user-reported reverse-engineering of the Classic 1.12.1 client; it is a useful diagnostic threshold, not a complete movement rule or a verified threshold for every client build. The tool writes one Lua file per tile. Keep compiled chunks under `data/<product>/<version>/<map>/` inside the LibNavMesh addon, using the source product, build, and map. The root XML loads the generated tile manifest after `LibNavMesh.lua`; separate load-on-demand data addons are deferred until load time is addressed.

## Current Tile Schema

The compiler accepts terrain tiles with a 533.333-unit horizontal extent, a 257-by-257 coordinate lattice at 533.333/256-unit spacing, the checked four-pattern triangle topology, and at most 65,536 canonical triangle slots. It validates grid alignment, triangle mapping, duplicate slots, edge manifoldness, and fixed neighbor relationships; unsupported geometry fails explicitly.

Each tile file calls `LibNavMesh.RegisterTile` with:

- Source product/build, exported map ID, and tile `Y_X` identity.
- The exported `X,Z` grid origin and spacing. WoW planar `worldX` maps to exported `Z`; `worldY` maps to exported `X`.
- 33,025 little-endian uint16 height samples in checkerboard-grid order. Code `65535` means that sample is absent; the remaining codes are decoded with `heightMinimum` and `heightScale`.
- An 8,192-byte, least-significant-bit-first slope-threshold mask indexed by canonical triangle ID. A bit is set only when the source triangle exists and its calculated slope is at or below the requested limit. A clear bit alone does not distinguish a missing triangle from a steeper-than-threshold triangle, and must not be used as an undirected pathfinding obstacle.

The height sample grid uses lattice coordinates `gridX,gridZ` from 0 through 256, with samples where `(gridX + gridZ) % 2 == 0`. Its zero-based sample index is `(gridZ / 2) * 257 + gridX / 2` for even `gridZ`, and `(gridZ / 2) * 257 + 129 + (gridX - 1) / 2` for odd `gridZ`.

The canonical triangle ID is `type * 16,384 + cellZ * 128 + cellX`, with four fixed triangle types in each 128-by-128 cell grid. Neighbor relationships are implicit in that topology and are verified during compilation rather than repeated in each tile file. Slope values themselves are not stored. Step-height, clearance, water, hazards, and placed-object collision are not yet handled.

The packed height and mask payload is 74,242 bytes per full tile before Lua source escaping. Each byte is emitted as a three-digit decimal Lua escape inside short string literals joined with `table.concat`; this avoids deeply nested concatenation expressions that exceed the WoW Lua parser's syntax-depth limit. A generated source file is about 305 KB in the current prototype. This is a measurement for the current encoding, not a final package-size target.

## Testing Compiled Tiles

The task's 50-degree slope limit is a diagnostic classification threshold; downhill movement on steeper faces and the current Classic Era client's behavior still need separate validation. Identical repeated tile registrations succeed so multiple embedded copies can coexist; conflicting data for the same map and tile is rejected.

After reloading the addon in game with debugging enabled, run `/libnavmesh sample` to see the candidate tile and whether its data registered, interpolate terrain height, and report the triangle's unsigned steepest surface angle. The displayed mask indicates whether the triangle passes the configured symmetric slope test; it is not by itself a gameplay movement result. This diagnostic does not test pathfinding or confirm that any movement threshold matches gameplay.

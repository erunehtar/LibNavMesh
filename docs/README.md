# LibNavMesh Documentation

The technical documentation for working on LibNavMesh. The project has two halves: a desktop compiler turns geometry exported from the game client into navigation data, one Lua file per map tile, and the library loads that data in game and searches it for routes. The documents below cover each half, and the player's movement limits and the coordinate systems that both share.

## Project Map

| Path | Contents |
| --- | --- |
| `LibNavMesh.lua` | The library: tile registration, path search, World Map display, and debug commands |
| `LibNavMesh.xml` | Loads the library and the data manifest, standalone or embedded |
| `data/` | Generated navigation data, one Lua file per map tile, and its manifests |
| `export/` | Assets exported from the game client, the compiler's input; see [EXPORTED_ASSETS.md](EXPORTED_ASSETS.md) |
| `tools/compiler/` | The navmesh compiler and the scripts that run and check it |
| `tools/benchmarks/` | Desktop benchmarks and route checks |
| `tools/lua51/` | Builds the Lua 5.1 interpreter that tests and benchmarks use |
| `tests/` | Desktop test suites and data validators |

## Documents

- [GLOSSARY.md](GLOSSARY.md): the terms used by the compiler, the data and the search.
- [COORDINATES.md](COORDINATES.md): positions, map IDs and axes, how to get the player's position, and how world coordinates map to tile files.
- [PLAYER_MOVEMENT.md](PLAYER_MOVEMENT.md): the player's size, slope and step limits, speeds, jumps and falls, with the source or measurement behind each value.
- [EXPORTED_ASSETS.md](EXPORTED_ASSETS.md): the files exported from the game client, their layout and formats, and how to re-export them.
- [WORLD_FEATURES.md](WORLD_FEATURES.md): how placed objects, floors and water are modeled, the decisions behind it, and the plans for jumps, drops and off-mesh links.
- [NAVMESH_COMPILER.md](NAVMESH_COMPILER.md): building and running the compiler, the generated data format, and how to test it.
- [PATH_SEARCH.md](PATH_SEARCH.md): how `FindPath` searches the data, from the portal graph and the cluster hierarchy to smoothing and verification.
- [PATH_SEARCH_OPTIMIZATION.md](PATH_SEARCH_OPTIMIZATION.md): how to measure, the benchmark routes, and what has been tried.
- [BENCHMARKS.md](BENCHMARKS.md): dated measurements of speed, memory and data size, oldest first, with what changed between them.
- [BACKLOG.md](BACKLOG.md): the backlog, with enough detail on each item to pick it up later.

## Workflow

1. [Re-export](EXPORTED_ASSETS.md#re-exporting-the-source-data) the game data, only when the game build changes or a new export option is needed.
2. [Compile](NAVMESH_COMPILER.md#build-and-run) the exported build into `data/`.
3. [Validate](NAVMESH_COMPILER.md#validate-compiled-data) the compiled data, which also builds the Lua 5.1 interpreter that the tests and benchmarks use, and runs the desktop test suites and a route sweep per map.
4. Check the routes in game.
5. [Measure](PATH_SEARCH_OPTIMIZATION.md#measuring) the change on all four axes, before and after, and record the figures in [BENCHMARKS.md](BENCHMARKS.md).

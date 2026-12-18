# LibNavMesh Documentation

## Project Map

| Path | Contents |
| --- | --- |
| `LibNavMesh.lua` | The library: tile registration, path search, World Map display, and debug commands |
| `LibNavMesh.xml` | Loads the library and the data manifest, standalone or embedded |
| `data/` | Generated navigation data, one Lua file per map tile, and its manifests |
| `export/` | Assets exported from the game client, the compiler's input; described below |
| `tools/compiler/` | The navmesh compiler and the scripts that run and check it |
| `tools/benchmarks/` | Desktop benchmarks and route checks |
| `tools/lua51/` | Builds the Lua 5.1 interpreter that tests and benchmarks use |
| `tests/` | Desktop test suites and data validators |

## Documents

- [navmesh-compiler.md](navmesh-compiler.md): building and running the compiler, the generated data format, and how to test it.
- [path-search.md](path-search.md): how `FindPath` searches the data, from the portal graph and the cluster hierarchy to smoothing and verification.
- [path-search-optimization.md](path-search-optimization.md): how to measure, the benchmark routes, current figures, and what has been tried.
- [world-features.md](world-features.md): how placed objects, floors and water are modeled, the decisions behind it, and the plans for jumps, drops and off-mesh links.
- [player-movement.md](player-movement.md): the player's size, slope and step limits, speeds, jumps and falls, with the source or measurement behind each value.
- [coordinates.md](coordinates.md): positions, map IDs and axes, how to get the player's position, and how world coordinates map to tile files.
- [glossary.md](glossary.md): the terms used by the compiler, the data and the search.

The rest of this document describes the exported assets.

## Exported Assets

The files in `export/` are extracted and converted from a World of Warcraft client build by `wow.export-cli` (see [Re-exporting the Source Data](#re-exporting-the-source-data)). They are geometry and placement data, **not a completed navmesh**. The details below are based on the exporter implementation and the current export snapshot; asset availability and optional sidecars vary with the client build and export settings.

### Asset Terms

- **ADT** — map-tile data containing terrain and references to placed objects.
- **CASC** — the game's content-addressable storage system for game assets.
- **CSV** — delimited text table; these placement files use semicolons.
- **Doodad** — a model instance placed on terrain or inside a WMO.
- **Doodad set** — a selectable group of doodad placements associated with a WMO.
- **FileDataID** — the numeric identifier used by the client to refer to an asset.
- **M2 / M3** — World of Warcraft model formats used for props, creatures, and other model assets.
- **MTL** — Wavefront OBJ material-library sidecar.
- **Navmesh** — navigation mesh used by pathfinding to represent traversable space.
- **OBJ** — Wavefront text format for mesh vertices, normals, texture coordinates, and faces.
- **WMO** — World Model Object; a larger world structure, commonly a building or environment piece, with geometry groups and possibly doodads.

### What Is Verified

The directory patterns, OBJ records, CSV headers and delimiters, JSON `fileType` values, and model-axis conversion below were checked against the exporter and files in the current snapshot. The exporter does not normalize placement transforms into a common schema; correctly composing those transforms in a downstream navmesh tool still requires validation for each row type.

### Directory Layout

```text
export/
└── <product>/<version>/
    ├── <Table>-<locale>.csv
    ├── maps/<map-directory>/
    │   ├── adt_<tileY>_<tileX>.obj
    │   ├── adt_<tileY>_<tileX>_ModelPlacementInformation.csv
    │   └── liquid_<tileY>_<tileX>.json
    ├── models/<category>/<generated-name>/
    │   ├── <fileDataID>.obj
    │   ├── <fileDataID>.phys.obj
    │   └── <fileDataID>.json
    └── world/<game-asset-path>/
        ├── <model>.obj
        ├── <model>.phys.obj
        ├── <model>.json
        └── <model>_ModelPlacementInformation.csv
```

- The CLI treats `--out` as a root and appends the selected build's product ID and version. For example, `--out "<addon folder>\export"` produces `export/<product>/<version>/`; the tables and the `maps/`, `models/`, `world/` and other asset directories go inside that version folder.
- `maps/` contains tile geometry and per-tile placements. The map directory name is the exporter's map name (for example, `azeroth`). Filenames are `adt_<tileY>_<tileX>` in the exporter's own naming, where `tileY` is the horizontal position on the map and `tileX` the vertical one. The wow.export map viewer swaps the two names, so the tile it shows as `(X,Y)` is `adt_<X>_<Y>.obj`: the numbers are in the same order (see [coordinates.md](coordinates.md#world-coordinates-to-tile-indices)).
- `world/` preserves known game asset paths. A WMO exported for a particular doodad set is named with a `_set<number>` suffix.
- `models/` holds models whose original game path is not known. `<category>` is often `unknown`, but can be another folder such as `creature` or `world`, and generated names include the CASC `FileDataID`. These paths come from the exporter's list of file names, which it downloads from the wow.export server, or from GitHub when that server is not available. The two lists name some models differently, so the same model can be in another folder in another export. Find models through `ModelFile` in the placement files, not by a fixed path.
- `<Table>-<locale>.csv` files at the version root are DB2 tables exported as semicolon-delimited CSV with a header row; fields may be double-quoted. There is one file per table and exported locale, such as `ChrRaces-enUS.csv`, and one export can include several locales. The compiler reads only the `enUS` files: the player's collision size from `ChrRaces`, `ChrRaceXChrModel`, `ChrModel`, `CreatureDisplayInfo` and `CreatureModelData` (see [player-movement.md](player-movement.md#collision-cylinder)), and the kind of each liquid from `LiquidType`.
- `liquid_<tileY>_<tileX>.json` holds the liquids of a tile that has any (see [world-features.md](world-features.md#inputs-found)).
- A WMO's doodads are placed by `<wmo>_set<sets>_ModelPlacementInformation.csv` beside the WMO's `<wmo>_set<sets>.obj`, where `<sets>` names the exported doodad sets, for example `20690_set1-2-3-4-5`. Not every WMO has one.
- A `.phys.obj` is a sibling of its model OBJ when collision geometry is available and collision export is enabled, which is the default. Not every model has one.

### File Formats

#### Wavefront OBJ (`.obj`)

OBJ files contain triangle meshes in the usual text form: `v` positions, `vn` normals, optional `vt` texture coordinates, and `f` faces. Face indices are one-based OBJ indices. The exporter writes triangle faces; a file may contain multiple named groups. The current snapshot's OBJs are geometry-only and do not reference an MTL or extracted texture image.

There are two important kinds of OBJ:

- **Terrain tiles** (`maps/<map>/adt_<Y>_<X>.obj`) are triangulated ADT ground geometry. Their vertices are in map/world coordinates, with Y as elevation. Terrain holes follow the exporter's hole setting. Terrain is the ground collision surface; it is not emitted as a separate `.phys.obj`.
- **Model meshes** (`world/.../*.obj` and `models/.../*.obj`) are the model's visual geometry in its local origin. M2 and M3 are model formats; WMO is a world-model format that can contain multiple groups and doodad sets.

The OBJ writer converts model vertex axes to its Y-up frame (`source X,Y,Z` becomes exported `X,Z,-Y`). Terrain vertices are emitted as `X,height,Z`. No unit scaling is applied by the mesh writer.

For example, collision OBJ faces use the standard vertex/normal references:

```obj
v <x> <y> <z>
vn <nx> <ny> <nz>
g Collision
f 1//1 2//2 3//3
```

#### Collision OBJ (`.phys.obj`)

These are collision meshes, not a second copy of the visual mesh:

- M2 and M3 collision geometry comes from collision-specific vertex and index data in the model.
- WMO collision geometry comes from collision-enabled WMO groups and faces; faces marked as non-colliding are excluded.
- Terrain collision comes from the terrain tile OBJ itself.

Collision OBJs contain geometry only. They do not encode per-triangle walkability, surface type, cost, or other navmesh flags. Their vertices are model-local, so place and scale them using the corresponding placement record. An absent `.phys.obj` means no collision file was written; it does not prove that the asset is non-collidable.

#### Placement CSV (`*_ModelPlacementInformation.csv`)

CSV files use a semicolon (`;`) delimiter. `ModelFile` paths are relative to the CSV's directory in the default export configuration and point to the visual `.obj`; where collision geometry exists, the corresponding filename with `.phys.obj` can be used instead.

Per-ADT placement files have this header:

```text
ModelFile;PositionX;PositionY;PositionZ;RotationX;RotationY;RotationZ;RotationW;ScaleFactor;ModelId;Type;FileDataID;DoodadSetIndexes;DoodadSetNames
```

Rows describe objects placed by that ADT, including M2 doodads, WMOs, and, when enabled, game objects. `Type` identifies the row kind (commonly `m2`, `wmo`, or `gobj`); `FileDataID` identifies the source asset; `ModelId` is the placement's unique ID when available. WMO rows may also list the selected doodad-set indexes and names.

An example row from the current export is:

```text
..\..\world\expansion09\doodads\exterior\10xp_waterplane01.obj;14305.65234375;-2861.430908203125;30390.5234375;90;0;0;;9.7490234375;70920521;m2;5097445;0;
```

WMO placement files describe doodads embedded in a WMO and have this header:

```text
ModelFile;PositionX;PositionY;PositionZ;RotationW;RotationX;RotationY;RotationZ;ScaleFactor;DoodadSet;FileDataID
```

The two CSV schemas do **not** use the same rotation column order or guarantee the same rotation representation. Values are exported from their source placement records rather than normalized into one universal transform format. Check the row type and source format before applying a transform; do not assume that every `RotationX/Y/Z/W` tuple is a quaternion in the same order.

Per-ADT rows hold Euler angles in degrees, with `RotationW` empty or 0; WMO doodad rows hold a quaternion in `W, X, Y, Z` order in the WMO's frame. The transforms the compiler validated for both are in [navmesh-compiler.md](navmesh-compiler.md#placed-objects).

#### Model Metadata JSON (`.json`)

The JSON sidecars of models are descriptive metadata, not geometry:

- M2 metadata (`"fileType": "m2"`) includes the `FileDataID`, source name, internal name, texture and material references, skeleton/skin information, and model bounds where available.
- WMO metadata (`"fileType": "wmo"`) includes the `FileDataID`, source name, version and counts, groups, materials, doodad sets, and related references.

Texture references in JSON do not mean the texture image was exported. The current snapshot contains OBJ, collision OBJ, CSV, and JSON files; it has no separate MTL or texture-image files.

### Using the Exported Data as Navmesh Input

1. Select the required `maps/<map>/adt_<Y>_<X>.obj` tiles as ground geometry.
2. Read each tile's placement CSV and resolve `ModelFile` relative to that CSV. Use a matching `.phys.obj` when present if the navmesh should follow collision rather than render geometry.
3. Apply each placement's position, rotation, and scale to the model-local geometry. Validate coordinate and rotation conventions for the row type before combining meshes; the CSV does not provide a single normalized transform schema.
4. Treat the result as input geometry only. A navmesh builder still needs to decide walkability, slope/step limits, area flags, and other navigation rules.

### Re-exporting the Source Data

The assets are exported with `wow.export-cli`, the command-line tool in the `cli` folder of [this wow.export fork](https://github.com/erunehtar/wow.export/tree/cli/cli); its README covers the setup. Run it without arguments to choose everything in an interactive dialog, which also shows the command that does the same, or pass the options directly:

```powershell
wow.export-cli export --source local --local-path "<WoW installation root>" --product <product> --maps 0,1,2991 --tables ChrRaces,CreatureDisplayInfo,CreatureModelData,ChrModel,ChrRaceXChrModel,LiquidType,LiquidMaterial,TaxiNodes,TaxiPath,TaxiPathNode,PlayerCondition --locale enUS --format csv --out "<addon folder>\export"
```

- `wow.export-cli builds --source local --local-path "<WoW installation root>"` lists the installed products and versions, and `wow.export-cli maps` with the same options and `--product <product>` lists the maps. `--maps` takes map IDs, folder names or names. Add `--version <version>` to select one of several builds of a product.
- The compiler needs `ChrRaces`, `ChrRaceXChrModel`, `ChrModel`, `CreatureDisplayInfo`, `CreatureModelData` and `LiquidType`, as CSV in the `enUS` locale. `--locale` also takes a comma-separated list or `all`, but must include `enUS`. The compiler does not read the other tables: the `Taxi` tables are for the planned [flight paths](world-features.md#step-3-off-mesh-links), and `LiquidMaterial` and `PlayerCondition` are for reference.
- Keep the terrain defaults, which include collision meshes, liquids, placements, WMOs with their doodad sets, M2 models and terrain holes.
- Add `--skip-existing` to continue an export that was stopped or had failures. `wow.export-cli --help` lists every option.

Each build goes to its own `export/<product>/<version>/` folder, so builds are never mixed. Then compile the new build as described in [navmesh-compiler.md](navmesh-compiler.md#build-and-run).

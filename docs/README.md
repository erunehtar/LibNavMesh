# Exported Asset Data

This document describes the files in the addon's `export/` directory and how
they can be used as input to a navigation-mesh build. The assets are extracted
and converted from a selected World of Warcraft client build by `wow.export`.
They are geometry and placement data, **not a completed navmesh**: they do not
contain walkability, area costs, links, or pathfinding data.

The details below are based on the exporter implementation and the current
export snapshot. Asset availability and optional sidecars vary with the client
build and export settings.

## Glossary

- **ADT** — map-tile data containing terrain and references to placed objects.
- **CASC** — the game's content-addressable storage system for game assets.
- **CSV** — delimited text table; these placement files use semicolons.
- **Doodad** — a model instance placed on terrain or inside a WMO.
- **Doodad set** — a selectable group of doodad placements associated with a WMO.
- **FileDataID** — the numeric identifier used by the client to refer to an asset.
- **M2 / M3** — World of Warcraft model formats used for props, creatures, and
  other model assets.
- **MTL** — Wavefront OBJ material-library sidecar.
- **Navmesh** — navigation mesh used by pathfinding to represent traversable
  space.
- **OBJ** — Wavefront text format for mesh vertices, normals, texture
  coordinates, and faces.
- **WMO** — World Model Object; a larger world structure, commonly a building
  or environment piece, with geometry groups and possibly doodads.

### What Is Verified

The directory patterns, OBJ records, CSV headers and delimiters, JSON
`fileType` values, and model-axis conversion below were checked against the
exporter and files in the current snapshot. The exporter does not normalize
placement transforms into a common schema; correctly composing those transforms
in a downstream navmesh tool still requires validation for each row type.

## Directory Layout

```text
export/
└── <product>/<version>/
    ├── <Table>-enUS.csv
    ├── maps/<map-directory>/
    │   ├── adt_<tileY>_<tileX>.obj
    │   └── adt_<tileY>_<tileX>_ModelPlacementInformation.csv
    ├── models/unknown/<generated-name>/
    │   ├── <fileDataID>.obj
    │   ├── <fileDataID>.phys.obj
    │   └── <fileDataID>.json
    └── world/<game-asset-path>/
        ├── <model>.obj
        ├── <model>.phys.obj
        ├── <model>.json
        └── <model>_ModelPlacementInformation.csv
```

- The CLI treats `--out` as a root and appends the selected build's product ID
  and version. For example, `--out "...\LibNavMesh\export"` for `wowf`
  `1.60.1.71309` produces `export/wowf/1.60.1.71309/`; the `maps/`, `models/`,
  and `world/` directories go inside that version folder.
- `maps/` contains tile geometry and per-tile placements. The map directory name is the exporter's map name (for example, `azeroth`). Filenames use the exporter's internal `Y_X` order, while wow.export displays tile coordinates as `(X,Y)`; viewer `(X,Y)` corresponds to filename `adt_<X>_<Y>.obj` because the axes are transposed during conversion.
- `world/` preserves known game asset paths. A WMO exported for a particular
  doodad set is named with a `_set<number>` suffix.
- `models/unknown/` is used when the exporter cannot resolve a useful asset
  path. Generated names include the CASC `FileDataID`.
- `<Table>-enUS.csv` files at the version root are DB2 tables exported as semicolon-delimited CSV with a header row; fields may be double-quoted. The compiler reads the player's collision size from `ChrRaces`, `ChrRaceXChrModel`, `ChrModel`, `CreatureDisplayInfo` and `CreatureModelData` (see [player-movement.md](player-movement.md#collision-cylinder)).
- A WMO's doodads are placed by `<wmo>_set<sets>_ModelPlacementInformation.csv` beside the WMO's `<wmo>_set<sets>.obj`, where `<sets>` names the exported doodad sets, for example `20690_set1-2-3-4-5`. Only some WMOs have one in the current snapshot (map 2991 and one Azeroth WMO).
- A `.phys.obj` is a sibling of its model OBJ when collision geometry is
  available and collision export is enabled. Not every model has one.

## File Formats

### Wavefront OBJ (`.obj`)

OBJ files contain triangle meshes in the usual text form: `v` positions,
`vn` normals, optional `vt` texture coordinates, and `f` faces. Face indices
are one-based OBJ indices. The exporter writes triangle faces; a file may
contain multiple named groups. The current snapshot's OBJs are geometry-only
and do not reference an MTL or extracted texture image.

There are two important kinds of OBJ:

- **Terrain tiles** (`maps/<map>/adt_<Y>_<X>.obj`) are triangulated ADT ground
  geometry. Their vertices are in map/world coordinates, with Y as elevation.
  Terrain holes follow the exporter's hole setting. Terrain is the ground
  collision surface; it is not emitted as a separate `.phys.obj`.
- **Model meshes** (`world/.../*.obj` and `models/.../*.obj`) are the model's
  visual geometry in its local origin. M2 and M3 are model formats; WMO is a
  world-model format that can contain multiple groups and doodad sets.

The OBJ writer converts model vertex axes to its Y-up frame (`source X,Y,Z`
becomes exported `X,Z,-Y`). Terrain vertices are emitted as `X,height,Z`.
No unit scaling is applied by the mesh writer.

For example, collision OBJ faces use the standard vertex/normal references:

```obj
v <x> <y> <z>
vn <nx> <ny> <nz>
g Collision
f 1//1 2//2 3//3
```

### Collision OBJ (`.phys.obj`)

These are collision meshes, not a second copy of the visual mesh:

- M2 and M3 collision geometry comes from collision-specific vertex and index
  data in the model.
- WMO collision geometry comes from collision-enabled WMO groups and faces;
  faces marked as non-colliding are excluded.
- Terrain collision comes from the terrain tile OBJ itself.

Collision OBJs contain geometry only. They do not encode per-triangle
walkability, surface type, cost, or other navmesh flags. Their vertices are
model-local, so place and scale them using the corresponding placement record.
An absent `.phys.obj` means no collision file was written; it does not prove
that the asset is non-collidable.

### Placement CSV (`*_ModelPlacementInformation.csv`)

CSV files use a semicolon (`;`) delimiter. `ModelFile` paths are relative to
the CSV's directory in the default export configuration and point to the
visual `.obj`; where collision geometry exists, the corresponding filename
with `.phys.obj` can be used instead.

Per-ADT placement files have this header:

```text
ModelFile;PositionX;PositionY;PositionZ;RotationX;RotationY;RotationZ;RotationW;ScaleFactor;ModelId;Type;FileDataID;DoodadSetIndexes;DoodadSetNames
```

Rows describe objects placed by that ADT, including M2 doodads, WMOs, and,
when enabled, game objects. `Type` identifies the row kind (commonly `m2`,
`wmo`, or `gobj`); `FileDataID` identifies the source asset; `ModelId` is the
placement's unique ID when available. WMO rows may also list the selected
doodad-set indexes and names.

An example row from the current export is:

```text
..\..\world\expansion09\doodads\exterior\10xp_waterplane01.obj;14305.65234375;-2861.430908203125;30390.5234375;90;0;0;;9.7490234375;70920521;m2;5097445;0;
```

WMO placement files describe doodads embedded in a WMO and have this header:

```text
ModelFile;PositionX;PositionY;PositionZ;RotationW;RotationX;RotationY;RotationZ;ScaleFactor;DoodadSet;FileDataID
```

The two CSV schemas do **not** use the same rotation column order or guarantee
the same rotation representation. Values are exported from their source
placement records rather than normalized into one universal transform format.
Check the row type and source format before applying a transform; do not assume
that every `RotationX/Y/Z/W` tuple is a quaternion in the same order.

Per-ADT rows hold Euler angles in degrees, with `RotationW` empty or 0; WMO doodad rows hold a quaternion in `W, X, Y, Z` order in the WMO's frame. The transforms the compiler validated for both are in [navmesh-compiler.md](navmesh-compiler.md#obstacles).

### Model Metadata JSON (`.json`)

JSON sidecars are descriptive metadata, not geometry:

- M2 metadata (`"fileType": "m2"`) includes the `FileDataID`, source name,
  internal name, texture and material references, skeleton/skin information,
  and model bounds where available.
- WMO metadata (`"fileType": "wmo"`) includes the `FileDataID`, source name,
  version and counts, groups, materials, doodad sets, and related references.

Texture references in JSON do not mean the texture image was exported. The
current snapshot contains OBJ, collision OBJ, CSV, and JSON files; it has no
separate MTL or texture-image files.

## Using the Exported Data as Navmesh Input

1. Select the required `maps/<map>/adt_<Y>_<X>.obj` tiles as ground geometry.
2. Read each tile's placement CSV and resolve `ModelFile` relative to that
   CSV. Use a matching `.phys.obj` when present if the navmesh should follow
   collision rather than render geometry.
3. Apply each placement's position, rotation, and scale to the model-local
   geometry. Validate coordinate and rotation conventions for the row type
   before combining meshes; the CSV does not provide a single normalized
   transform schema.
4. Treat the result as input geometry only. A navmesh builder still needs to
   decide walkability, slope/step limits, area flags, and other navigation
   rules.

## Re-exporting the Source Data

To regenerate these assets, export the required maps from the desired local
WoW installation with collision export and skip-existing enabled. Set the
output to this add-on's `export` directory, and keep each game's exported data
separate so files from different installations or builds are not mixed.

Use this command as a template, replacing each placeholder with the matching
installation, build, maps, and output directory:

```powershell
.\nw.exe --auto-export --source local --local-path "<WoW installation root>" --product "<product>" --version "<version>" --maps "<map IDs>" --export-collision --skip-existing --out "<add-on export directory>"
```

## Navmesh Compiler

The C++ terrain converter, batch task, output schema, and build instructions are documented in [navmesh-compiler.md](./navmesh-compiler.md). Compiled Lua chunks belong under `data/<product>/<version>/<map>/`, matching their export's product, version, and map.

## Path Search

How `FindPath` searches the compiled data at runtime, from the portal graph and the cluster hierarchy to smoothing and verification, is documented in [path-search.md](./path-search.md).

## Path Search Optimization

The running log of path-search performance work, with the benchmark routes, the baseline, and every experiment tried, is in [path-search-optimization.md](./path-search-optimization.md).

## World Features

The plan and order for compiling walkable surfaces (placed objects and layers), liquids and off-mesh links, with the decisions taken so far, is in [world-features.md](./world-features.md).

## Coordinates and Map IDs

The endpoint shape, the `mapID` and world-axis conventions, how to get the player's position in game, and how world coordinates map to exported tile files are documented in [coordinates.md](./coordinates.md).

## Player Movement

The player's collision size, slope and step limits, speeds, jumps and fall heights, with the source or measurement behind each value, are documented in [player-movement.md](./player-movement.md).

## Navigation Glossary

The terms used by the compiler, the generated data and the path search, such as leaf, cell map, portal, cluster, entrance, edge and hub, are defined in [glossary.md](./glossary.md).

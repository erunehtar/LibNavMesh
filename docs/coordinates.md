# Coordinates and Map IDs

How the library's public positions relate to WoW's coordinate APIs and to the exported terrain tiles.

## Endpoints

Every position passed to or returned by the path APIs is a table `{ mapID = number, worldX = number, worldY = number }`. Each endpoint carries its own `mapID` because a route may one day begin and end on different world maps.

`mapID` is the integer ID from the WoW `Map.db2` table that the exporter uses for the exported coordinate space. The [Wago.tools Map DB2 table](https://wago.tools/db2/Map) lists ID `0` as directory `Azeroth` / Eastern Kingdoms and ID `1` as Kalimdor. It is distinct from a `UIMapID`, such as the zone-map ID returned by `C_Map.GetBestMapForUnit`, and from an `AreaID`, which identifies a subzone. Do not substitute either for `mapID`.

## Axes

`worldX` and `worldY` follow the world coordinates returned by `C_Map.GetWorldPosFromMapPos`: `worldX` runs along the vertical axis of the WoW map and `worldY` along its horizontal axis. Both are planar; neither is elevation. UI-map-local coordinates, returned by `C_Map.GetPlayerMapPosition` or `C_Map.GetMapPosFromWorldPos`, use `x` horizontal and `y` vertical instead.

Exported terrain vertices are `X, height, Z`. The in-game `worldX` axis corresponds to exported horizontal `Z`, and `worldY` to exported horizontal `X`.

## Getting the Player's Position

`C_Map.GetBestMapForUnit("player")` gives a zone `UIMapID`, `C_Map.GetPlayerMapPosition(uiMapID, "player")` gives the local map position, and `C_Map.GetWorldPosFromMapPos(uiMapID, mapPosition)` gives `continentID, worldPosition`. `continentID` is the route `mapID`, and `worldPosition.x` and `worldPosition.y` are `worldX` and `worldY`. In-game testing confirmed that `worldPosition.x` follows the vertical-on-map axis. These APIs may return nothing when the map or unit position is unavailable, so callers must handle absent results. WoW's coordinate APIs do not provide terrain elevation.

Run this in chat while outdoors. It prints the UI map ID, `continentID`, `worldX`, `worldY`, and the viewer tile X and Y:

```text
/run local u=C_Map.GetBestMapForUnit("player");local p=C_Map.GetPlayerMapPosition(u,"player");local m,w=C_Map.GetWorldPosFromMapPos(u,p);print("ui,map,worldX,worldY,vX,vY",u,m,w.x,w.y,math.floor(32-w.y/533.333),math.floor(32-w.x/533.333))
```

At Brackwell Pumpkin Patch in Elwynn Forest it returned `UIMapID = 1429`, `continentID = 0` and `worldPosition = (-9701.60, -906.54)`, giving viewer tile `(X=33, Y=50)` and filename `adt_33_50.obj`, confirmed visually in wow.export. That tile's first vertex is `X=-533.333, Z=-9600`, consistent with the world axes being transposed relative to exported `X, Z`.

References: [C_Map.GetBestMapForUnit](https://warcraft.wiki.gg/wiki/API:C_Map.GetBestMapForUnit), [C_Map.GetPlayerMapPosition](https://warcraft.wiki.gg/wiki/API:C_Map.GetPlayerMapPosition) and [C_Map.GetWorldPosFromMapPos](https://warcraft.wiki.gg/wiki/API:C_Map.GetWorldPosFromMapPos).

## World Coordinates to Tile Indices

The exporter names files `<tileY>_<tileX>`, where `tileY` is the horizontal position on the map and `tileX` the vertical one. The wow.export map viewer swaps the two names and shows the same numbers, in the same order, as `(X,Y)`. With `TILE_SIZE = 533.333333...`:

- `viewerTileX = floor(32 - worldY / TILE_SIZE)`
- `viewerTileY = floor(32 - worldX / TILE_SIZE)`
- the filename is `adt_<viewerTileX>_<viewerTileY>.obj`; in internal filename and schema order, `tileY = viewerTileX` and `tileX = viewerTileY`.

The formula was checked against the origins of `adt_25_56`, `adt_25_55`, `adt_24_56` and `adt_24_55`, and visually for `adt_33_50`. At tile boundaries floating-point rounding can select either neighbor, so a lookup near a boundary should check the adjacent tile as well.

## Open Questions

- Cross-map routes need explicit navigation links between map datasets; two endpoints with different `mapID` values are not connected merely because both datasets are loaded.
- Overlapping walkable surfaces at the same planar position cannot be told apart by `worldX, worldY` alone, and positions carry no height: the client gives addons none, and map pins have none. An endpoint therefore stands on the ground, and on the floors above it only when the ground has no route (see [Overlapping Floors](world-features.md#overlapping-floors)). Do not overload `mapID` to represent vertical layers; it must stay the `Map.db2` ID.

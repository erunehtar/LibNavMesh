-- MIT License
--
-- Copyright (c) 2026 Erunehtar
--
-- Permission is hereby granted, free of charge, to any person obtaining a copy
-- of this software and associated documentation files (the "Software"), to deal
-- in the Software without restriction, including without limitation the rights
-- to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
-- copies of the Software, and to permit persons to whom the Software is
-- furnished to do so, subject to the following conditions:
--
-- The above copyright notice and this permission notice shall be included in all
-- copies or substantial portions of the Software.
--
-- THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
-- IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
-- FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
-- AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
-- LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
-- OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
-- SOFTWARE.

------------------------------------------------------------------------------------------------------------------------
-- LibNavMesh: A library for World of Warcraft addons that provides real-time navigation mesh capabilities.
------------------------------------------------------------------------------------------------------------------------

local MAJOR, MINOR = "LibNavMesh", 1
local addonName = ...
assert(LibStub, MAJOR .. " requires LibStub")
assert(type(addonName) == "string" and addonName ~= "", MAJOR .. " requires the loading addon name")

--- Shared public API table returned by LibStub.
--- @class LibNavMesh
--- @field RegisterTile fun(tile: LibNavMesh.CompiledTile): boolean?, LibNavMesh.RegisterTileErrorCode?, string? Register compiled tile data for navigation.
local LibNavMesh = LibStub:NewLibrary(MAJOR, MINOR)
if not LibNavMesh then
    return -- no upgrade needed
end

------------------------------------------------------------------------------------------------------------------------
-- Aliases
------------------------------------------------------------------------------------------------------------------------

-- Lua local aliases
local abs = math.abs
local assert = assert
local atan = math.atan
local byte = string.byte
local char = string.char
local cocreate = coroutine.create
local concat = table.concat
local coresume = coroutine.resume
local costatus = coroutine.status
local coyield = coroutine.yield
local deg = math.deg
local error = error
local floor = math.floor
local format = string.format
local gmatch = string.gmatch
local huge = math.huge
local ipairs = ipairs
local lower = string.lower
local match = string.match
local max = math.max
local min = math.min
local next = next
local pairs = pairs
local print = print
local rad = math.rad
local rep = string.rep
local setmetatable = setmetatable
local sort = table.sort
local sqrt = math.sqrt
local sub = string.sub
local tan = math.tan
local tinsert = table.insert
local tonumber = tonumber
local tostring = tostring
local tremove = table.remove
local type = type
local unpack = unpack

-- WoW API local aliases
local CreateFrame = _G.CreateFrame
local CreateFromMixins = _G.CreateFromMixins
local CreateVector2D = _G.CreateVector2D
local DebugProfileStop = _G.debugprofilestop
local GetBestMapForUnit = C_Map.GetBestMapForUnit
local GetMapPosFromWorldPos = C_Map.GetMapPosFromWorldPos
local GetPlayerMapPosition = C_Map.GetPlayerMapPosition
local GetWorldPosFromMapPos = C_Map.GetWorldPosFromMapPos
local HookSecureFunc = _G.hooksecurefunc

------------------------------------------------------------------------------------------------------------------------
-- Constants
------------------------------------------------------------------------------------------------------------------------

-- World and tile geometry
local WORLD_TILES_PER_AXIS = 64 -- Tiles per side of a map's tile grid.
local WORLD_TILE_CENTER = WORLD_TILES_PER_AXIS / 2 -- Tile coordinate of the world origin.
local TILE_SIZE = 533 + (1 / 3) -- Yards per side of a map tile.
local TILE_GRID_SIDE = 257 -- Lattice samples per side of a tile grid.
local TILE_GRID_LAST = TILE_GRID_SIDE - 1 -- Highest grid coordinate of a tile, and grid steps per tile side.
local TILE_GRID_STEP = TILE_SIZE / TILE_GRID_LAST -- Yards between neighboring grid samples.
local TILE_CELLS_PER_AXIS = 128 -- Fine cells per side of a tile; each cell spans two grid steps.
local TILE_LAST_CELL = TILE_CELLS_PER_AXIS - 1 -- Highest cell coordinate of a tile.

-- Compiled tile data layout (see docs/navmesh-compiler.md)
local TILE_SCHEMA_VERSION = 1 -- Generated data schema this runtime reads; must match the compiler's kSchemaVersion.
local TILE_TRIANGLE_SLOTS = 65536 -- Triangle IDs per tile: four triangle types for each cell.
local TILE_TRIANGLES_PER_TYPE = TILE_CELLS_PER_AXIS * TILE_CELLS_PER_AXIS -- Triangle IDs of each triangle type.
local TILE_GROUPS_PER_AXIS = TILE_CELLS_PER_AXIS / 2 -- Aligned 2-by-2 cell groups per side of a tile; the cell map has one uint16 per group.
local CELL_MAP_BYTE_COUNT = TILE_GROUPS_PER_AXIS * TILE_GROUPS_PER_AXIS * 2 -- Bytes of a cell map.
local CELL_MAP_EMPTY = 0 -- Cell map value of a fine group whose triangles are all absent.
local CELL_MAP_FINE_BASE = 8 -- Cell map values from this up index a fine record; values 1 to 7 are merged leaf levels.
local FINE_RECORD_BYTES = 32 -- Bytes of a fine record: 16 uint16 triangle codes, (cellZ % 2 * 2 + cellX % 2) * 4 + type.
local TRIANGLE_ABSENT = 0 -- Fine triangle code: no terrain, or a missing height.
local TRIANGLE_WALKABLE = 1 -- Fine triangle code: present and not steep. Codes 2 to 63 are reserved and read as absent.
local TRIANGLE_STEEP_BASE = 64 -- Fine triangle codes from this up are steep; the rest is the uphill direction.
local STEEP_DIRECTION_HALF_SIDE = 8184 -- Steep direction steps per half side of the unit square.
local STEEP_DIRECTION_SIDE = STEEP_DIRECTION_HALF_SIDE * 2 -- Steep direction steps per side of the unit square.

-- Uphill direction on each side of the unit square, by side + 1: x = base + scale * u and z = base + scale * u for u in [-1, 1).
local STEEP_DIRECTION_X_BASE = { 1, 0, -1, 0 }
local STEEP_DIRECTION_X_SCALE = { 0, -1, 0, 1 }
local STEEP_DIRECTION_Z_BASE = { 0, 1, 0, -1 }
local STEEP_DIRECTION_Z_SCALE = { 1, 0, -1, 0 }

-- Adaptive quadtree levels
local ADAPTIVE_LEVEL_SIZES = { [0] = 1, 2, 4, 8, 16, 32, 64, 128 } -- Leaf side length in cells for each adaptive level.
local ADAPTIVE_LEVEL_ALIGNED = {} -- Each cell coordinate aligned down to each level's leaf origin.
for level = 0, 7 do
    local aligned, size = {}, ADAPTIVE_LEVEL_SIZES[level]
    for cell = 0, TILE_LAST_CELL do
        aligned[cell] = cell - cell % size
    end
    ADAPTIVE_LEVEL_ALIGNED[level] = aligned
end

-- Terrain sampling and walkability
local TILE_ENDPOINT_GRID_TOLERANCE = 0.002 -- Grid units a route endpoint may lie outside its tile grid; covers seam gaps from tile origins up to 0.0013 yd off the tile grid.
local PARALLEL_EPSILON = 0.000000000001 -- Below this, a denominator or slope difference counts as zero.
local TRIANGLE_WEIGHT_EPSILON = 0.0000001 -- Include edge points despite floating-point rounding.
local ENDPOINT_SNAP_RADIUS = 40 -- Yards searched for present terrain around an endpoint that is not on it, such as one inside a placed object.
local ENDPOINT_SNAP_INSET = 0.01 -- Yards a snapped endpoint is moved from the nearest triangle's edge toward its centroid.

-- Leaf triangle geometry
-- Vertices of each triangle type as {x, z}, in units of half its leaf side.
local FIND_PATH_PATTERNS = {
    { { 1, 1 }, { 2, 0 }, { 2, 2 } },
    { { 0, 2 }, { 1, 1 }, { 2, 2 } },
    { { 0, 0 }, { 0, 2 }, { 1, 1 } },
    { { 0, 0 }, { 1, 1 }, { 2, 0 } },
}

-- Sum of each triangle type's vertex coordinates in units of half its leaf side; a third of it is the centroid.
local FIND_PATH_CENTROID_X_SUM = { 5, 3, 1, 3 }
local FIND_PATH_CENTROID_Z_SUM = { 3, 5, 3, 1 }

-- Neighbor type, cell X/Z offset, and twice the shared-edge midpoint in cell coordinates.
local FIND_PATH_NEIGHBORS = {
    { { 1, 0, 0, 3, 3 }, { 3, 0, 0, 3, 1 }, { 2, 1, 0, 4, 2 } },
    { { 0, 0, 0, 3, 3 }, { 2, 0, 0, 1, 3 }, { 3, 0, 1, 2, 4 } },
    { { 0, -1, 0, 0, 2 }, { 1, 0, 0, 1, 3 }, { 3, 0, 0, 1, 1 } },
    { { 1, 0, -1, 2, 0 }, { 0, 0, 0, 3, 1 }, { 2, 0, 0, 1, 1 } },
}

-- Side (1 to 3) of each triangle type that crosses its cell edge, and the side facing each other type in the same cell.
local FIND_PATH_EXTERNAL_SIDE, FIND_PATH_FACING_SIDE = {}, {}
for triangleType = 1, 4 do
    FIND_PATH_FACING_SIDE[triangleType] = {}
    for side = 1, 3 do
        local entry = FIND_PATH_NEIGHBORS[triangleType][side]
        if entry[2] ~= 0 or entry[3] ~= 0 then
            FIND_PATH_EXTERNAL_SIDE[triangleType] = side
        else
            FIND_PATH_FACING_SIDE[triangleType][entry[1] + 1] = side
        end
    end
end

-- Portal graph search
local FIND_PATH_ORIGIN = -1 -- Pseudo-node key of the route origin.
local FIND_PATH_DESTINATION = -2 -- Pseudo-node key of the route destination.
local PORTAL_SIDE_SLOTS = 4 -- Portal key stride: owner leaf key * PORTAL_SIDE_SLOTS + owner side.
local FIND_PATH_YIELD_INTERVAL = 300 -- Expanded nodes between yields of a sliced search.

-- Cluster graph search
local CLUSTER_CELLS = 32 -- Fine cells per side of a search cluster; must match navmesh_compile.
local CLUSTERS_PER_AXIS = TILE_CELLS_PER_AXIS / CLUSTER_CELLS -- Search clusters per side of a tile.
local CLUSTERS_PER_TILE = CLUSTERS_PER_AXIS * CLUSTERS_PER_AXIS -- Search clusters per tile.
local CLUSTER_GRAPH_HEADER_BYTES = CLUSTERS_PER_TILE * 4 -- Bytes of a cluster graph's offset table, one uint32 per cluster.
local CLUSTER_COST_SCALE = 1 / 8 -- Yards per unit of a stored intra-cluster cost.
local CLUSTER_EDGE_BYTES = 3 -- Bytes of a cluster graph edge: target entrance index + cost * 512, little-endian.
local CLUSTER_HUB_BITS = 16 -- Reachability hubs recorded per cluster entrance.

-- Segment walkability and path smoothing
local PATH_SMOOTH_PROBE_STEP = 0.0001 -- Yards past a leaf boundary used to identify the next leaf.
local PATH_SMOOTH_TIE_TOLERANCE = 0.000001 -- Treat a segment this close to a triangle diagonal as lying on both triangles.
local PATH_SMOOTH_CROSSING_TOLERANCE = 0.000001 -- Yards within which a segment ending on a diagonal or leaf boundary only touches it.
local PATH_SMOOTH_EDGE_TOLERANCE = 0.01 -- Yards a segment may extend past loaded terrain and still count as walkable.
local PATH_SMOOTH_SEAM_TOLERANCE = 0.01 -- Grid units a probe may overshoot a tile edge and still count as inside it.
local PATH_BOUNDARY_TOLERANCE = 0.003 -- Yards within which a segment is treated as lying on a leaf boundary line; covers tile origins up to 0.0013 yd off the grid.
local PATH_BOUNDARY_OFFSET = 0.005 -- Yards to each side at which a segment on a leaf boundary is also checked; must clear the widest seam gap.
local PATH_SMOOTH_YIELD_INTERVAL = 500 -- Segment tests between yields of a sliced search.

-- Asynchronous searches
local ASYNC_FRAME_BUDGET_MS = 8 -- Milliseconds per frame spent advancing asynchronous searches.
local ASYNC_PROGRESS_INTERVAL_MS = 1000 -- Milliseconds between progress callbacks of an asynchronous search.

-- Route overlay
-- Texture folder, whether the library loads as its own addon or embedded in another addon's Libs folder.
local TEXTURE_DIR = "Interface\\AddOns\\" .. addonName .. (addonName == MAJOR and "\\textures\\" or "\\Libs\\LibNavMesh\\textures\\")
local PATH_LINE_TEXTURE = TEXTURE_DIR .. "path-line.png" -- Texture of a route line segment.
local PATH_CAP_TEXTURE = TEXTURE_DIR .. "path-cap.png" -- Texture of a route line end cap.
local PATH_WIDTH = 3 -- Route line width in screen units.
local PATH_QUAD_SCALE = 16 / 12 -- Line texture quad width per unit of visible line width, including the antialiasing fringe.
local PATH_MIN_SEGMENT_LENGTH = 4 -- Yards below which a displayed route vertex is merged into a longer segment.

-- Route overlay drawing settings.
local PATH_OVERLAY = {
    COLOR = { 1, 0.2, 0.1, 1 }, -- Route line color as red, green, blue, alpha.
    COARSE_SIMPLIFY_RATIO = 0.175, -- Half-widths of deviation removed before rounding corners.
    FINE_SIMPLIFY_RATIO = 0.125, -- Half-widths of deviation removed after rounding corners.
    ROUND_MIN_DISTANCE_RATIO = 0.001, -- Half-widths below which a rounded point repeats the previous one.
    ROUND_MIN_BEND = 0.001, -- Direction change below which a corner is not rounded.
    ROUND_STEPS = 4, -- Segments of a rounded corner.
    REVERSAL_COSINE = -0.95, -- Turn cosine below which a route line is split instead of joined.
    MIN_CANVAS_DISTANCE_SQUARED = 0.00000001, -- Squared canvas distance below which a point repeats the previous one.
    REDRAW_SCALE_CHANGE = 0.25, -- Relative zoom change that redraws the route before zooming settles.
    SIMPLIFY_TOLERANCE = 2.5, -- Yards of deviation removed from a route before drawing it.
    MIN_SEGMENT_LENGTH_SQUARED = 0.000001, -- Squared yards below which a segment counts as a point.
    MAX_FRAME_LEVEL = 10000, -- Highest map frame level accepted as valid.
}

------------------------------------------------------------------------------------------------------------------------
-- Types and state
------------------------------------------------------------------------------------------------------------------------

--- Route optimization criteria for FindPath.
--- @enum LibNavMesh.PathCost
LibNavMesh.PathCost = {
    PLANAR_DISTANCE = "PLANAR_DISTANCE",
}

--- Debugging flag for development and troubleshooting. Set to true to enable debug output.
LibNavMesh.DEBUG = false

--- Product and build the registered tiles were compiled from; every tile must share them.
--- @class LibNavMesh.DataSource
--- @field sourceProduct string Source client product.
--- @field sourceBuild string Source client build.

--- Compiled terrain tile emitted by navmesh_compile; see docs/navmesh-compiler.md for the byte layouts.
--- @class LibNavMesh.CompiledTile
--- @field schemaVersion integer Generated data schema version.
--- @field sourceProduct string Source client product.
--- @field sourceBuild string Source client build.
--- @field mapID integer Exported map coordinate-space ID.
--- @field tileY integer Export filename's first tile coordinate.
--- @field tileX integer Export filename's second tile coordinate.
--- @field originX number Exported terrain X coordinate at grid origin.
--- @field originZ number Exported terrain Z coordinate at grid origin.
--- @field cellMap string One little-endian uint16 per 2-by-2 cell group: a merged leaf level, or the group's fine record.
--- @field fineTriangles string Fine records of 16 little-endian uint16 triangle codes.
--- @field clusterGraph string? Packed cluster entrances and intra-cluster costs for hierarchical search.

--- Stable registration errors returned for generated data.
--- @alias LibNavMesh.RegisterTileErrorCode
---| "INVALID_ARGUMENT"
---| "DUPLICATE_TILE"
---| "DATA_SOURCE_CONFLICT"

local dataSource --- @type LibNavMesh.DataSource? Source of the first registered tile.
--- Registered tiles indexed by map ID, then tile key.
--- @type table<integer, table<string, LibNavMesh.CompiledTile>>
local compiledTiles = {}
--- Registered tiles indexed by map ID, then tile index (tileY * 64 + tileX).
--- @type table<integer, table<integer, LibNavMesh.CompiledTile>>
local compiledTilesByIndex = {}
local mapTileCounts = {} --- @type table<integer, integer> Registered tiles per map ID.
local mapClusterGraphCounts = {} --- @type table<integer, integer> Registered tiles with a cluster graph per map ID.
local hierarchicalMaps = {} --- @type table<integer, boolean> Maps whose every registered tile has a cluster graph.

------------------------------------------------------------------------------------------------------------------------
-- Data registration
------------------------------------------------------------------------------------------------------------------------

--- Check whether a value is a finite number.
--- @param value any Number value to check.
--- @return boolean isFinite True when the value is finite.
local function IsFiniteNumber(value)
    return type(value) == "number" and value == value and value ~= huge and value ~= -huge
end

--- Return the adaptive level and aligned leaf origin for a fine cell.
--- @param tile LibNavMesh.CompiledTile Compiled tile.
--- @param cellX integer Fine cell X.
--- @param cellZ integer Fine cell Z.
--- @return integer level Quadtree level; zero means an original-resolution cell.
--- @return integer leafX Aligned fine-cell X origin.
--- @return integer leafZ Aligned fine-cell Z origin.
--- @return integer size Leaf size in fine cells per axis.
local function GetAdaptiveCell(tile, cellX, cellZ)
    -- Byte offset of the cell's 2-by-2 group: ((cellZ - cellZ % 2) / 2 * TILE_GROUPS_PER_AXIS + (cellX - cellX % 2) / 2) * 2.
    local offset = (cellZ - cellZ % 2) * TILE_GROUPS_PER_AXIS + cellX - cellX % 2
    local low, high = byte(tile.cellMap, offset + 1, offset + 2)
    local level = low + high * 256
    if level == CELL_MAP_EMPTY or level >= CELL_MAP_FINE_BASE then
        return 0, cellX, cellZ, 1
    end
    local aligned = ADAPTIVE_LEVEL_ALIGNED[level]
    return level, aligned[cellX], aligned[cellZ], ADAPTIVE_LEVEL_SIZES[level]
end

--- Return the code of a leaf triangle: TRIANGLE_WALKABLE for a merged leaf, its stored code for a fine one.
--- @param tile LibNavMesh.CompiledTile Compiled tile.
--- @param triangleID integer Canonical triangle ID.
--- @return integer? code Triangle code, or nil when the ID lies inside a merged leaf without naming it.
local function GetLeafCode(tile, triangleID)
    local localTriangleID = triangleID % TILE_TRIANGLES_PER_TYPE
    local cellX = localTriangleID % TILE_CELLS_PER_AXIS
    local cellZ = (localTriangleID - cellX) / TILE_CELLS_PER_AXIS
    local oddX, oddZ = cellX % 2, cellZ % 2
    local offset = (cellZ - oddZ) * TILE_GROUPS_PER_AXIS + cellX - oddX
    local low, high = byte(tile.cellMap, offset + 1, offset + 2)
    local value = low + high * 256
    if value >= CELL_MAP_FINE_BASE then
        local triangleType = (triangleID - localTriangleID) / TILE_TRIANGLES_PER_TYPE
        offset = (value - CELL_MAP_FINE_BASE) * FINE_RECORD_BYTES + (oddZ * 2 + oddX) * 8 + triangleType * 2
        low, high = byte(tile.fineTriangles, offset + 1, offset + 2)
        return low + high * 256
    elseif value == CELL_MAP_EMPTY then
        return TRIANGLE_ABSENT
    end
    -- A merged leaf is named by its origin cell only.
    local size = ADAPTIVE_LEVEL_SIZES[value]
    if cellX % size ~= 0 or cellZ % size ~= 0 then
        return nil
    end
    return TRIANGLE_WALKABLE
end

--- Return the uphill direction of a steep triangle code, as a gradient whose length is not meaningful.
--- @param code integer Steep triangle code, at least TRIANGLE_STEEP_BASE.
--- @return number gradientX Uphill direction along exported X.
--- @return number gradientZ Uphill direction along exported Z.
local function DecodeSteepDirection(code)
    local value = code - TRIANGLE_STEEP_BASE
    local step = value % STEEP_DIRECTION_SIDE
    local side = (value - step) / STEEP_DIRECTION_SIDE + 1
    local u = step / STEEP_DIRECTION_HALF_SIDE - 1
    return STEEP_DIRECTION_X_BASE[side] + STEEP_DIRECTION_X_SCALE[side] * u, STEEP_DIRECTION_Z_BASE[side] + STEEP_DIRECTION_Z_SCALE[side] * u
end

--- Return barycentric weights when a point is inside a triangle.
--- @param x number Point X coordinate.
--- @param z number Point Z coordinate.
--- @param a integer[] First triangle vertex as {x, z}.
--- @param b integer[] Second triangle vertex as {x, z}.
--- @param c integer[] Third triangle vertex as {x, z}.
--- @return number? weightA First barycentric weight, or nil when outside the triangle.
--- @return number? weightB Second barycentric weight.
--- @return number? weightC Third barycentric weight.
local function GetTriangleWeights(x, z, a, b, c)
    local denominator = (b[2] - c[2]) * (a[1] - c[1]) + (c[1] - b[1]) * (a[2] - c[2])
    if abs(denominator) < PARALLEL_EPSILON then
        return nil
    end

    local weightA = ((b[2] - c[2]) * (x - c[1]) + (c[1] - b[1]) * (z - c[2])) / denominator
    local weightB = ((c[2] - a[2]) * (x - c[1]) + (a[1] - c[1]) * (z - c[2])) / denominator
    local weightC = 1 - weightA - weightB
    if weightA < -TRIANGLE_WEIGHT_EPSILON or weightB < -TRIANGLE_WEIGHT_EPSILON or weightC < -TRIANGLE_WEIGHT_EPSILON then
        return nil
    end
    return weightA, weightB, weightC
end

--- Register one generated terrain tile, accepting identical repeated registrations.
--- Every tile must come from the same source product and build as the first one registered, so embedded copies of
--- different data versions cannot mix.
--- @param tile LibNavMesh.CompiledTile Tile data emitted by navmesh_compile.
--- @return boolean? success True on success; nil when validation fails.
--- @return LibNavMesh.RegisterTileErrorCode? errorCode Stable failure code, or nil on success.
--- @return string? message Diagnostic for a failure, or nil on success.
function LibNavMesh.RegisterTile(tile)
    if type(tile) == "table" and tile.schemaVersion ~= TILE_SCHEMA_VERSION then
        return nil, "INVALID_ARGUMENT", "generated data has schema version " .. tostring(tile.schemaVersion)
            .. "; this library reads version " .. TILE_SCHEMA_VERSION
    end
    -- Packed contents are trusted like the rest of the generated data; only their shapes are checked.
    local invalidTile = type(tile) ~= "table"
        or type(tile.sourceProduct) ~= "string"
        or type(tile.sourceBuild) ~= "string"
        or not IsFiniteNumber(tile.mapID)
        or tile.mapID < 0
        or tile.mapID ~= floor(tile.mapID)
        or not IsFiniteNumber(tile.tileY)
        or tile.tileY < 0
        or tile.tileY >= WORLD_TILES_PER_AXIS
        or tile.tileY ~= floor(tile.tileY)
        or not IsFiniteNumber(tile.tileX)
        or tile.tileX < 0
        or tile.tileX >= WORLD_TILES_PER_AXIS
        or tile.tileX ~= floor(tile.tileX)
        or not IsFiniteNumber(tile.originX)
        or not IsFiniteNumber(tile.originZ)
        or type(tile.cellMap) ~= "string"
        or #tile.cellMap ~= CELL_MAP_BYTE_COUNT
        or type(tile.fineTriangles) ~= "string"
        or #tile.fineTriangles % FINE_RECORD_BYTES ~= 0
        or (tile.clusterGraph ~= nil and (type(tile.clusterGraph) ~= "string" or #tile.clusterGraph < CLUSTER_GRAPH_HEADER_BYTES))
    if invalidTile then
        return nil, "INVALID_ARGUMENT", "tile metadata or packed data does not match schema version " .. TILE_SCHEMA_VERSION
    end
    if dataSource and (tile.sourceProduct ~= dataSource.sourceProduct or tile.sourceBuild ~= dataSource.sourceBuild) then
        return nil, "DATA_SOURCE_CONFLICT", "tile from " .. tile.sourceProduct .. " " .. tile.sourceBuild .. " conflicts with registered data from "
            .. dataSource.sourceProduct .. " " .. dataSource.sourceBuild
    end

    local mapTiles = compiledTiles[tile.mapID]
    if not mapTiles then
        mapTiles = {}
        compiledTiles[tile.mapID] = mapTiles
    end

    local tileKey = tile.tileY .. "_" .. tile.tileX
    local existing = mapTiles[tileKey]
    if existing then
        local identical = existing.originX == tile.originX
            and existing.originZ == tile.originZ
            and existing.cellMap == tile.cellMap
            and existing.fineTriangles == tile.fineTriangles
            and existing.clusterGraph == tile.clusterGraph
        if identical then
            return true
        end
        return nil, "DUPLICATE_TILE", "tile is already registered for this map ID"
    end

    if not dataSource then
        dataSource = { sourceProduct = tile.sourceProduct, sourceBuild = tile.sourceBuild }
    end
    mapTiles[tileKey] = tile
    local tilesByIndex = compiledTilesByIndex[tile.mapID]
    if not tilesByIndex then
        tilesByIndex = {}
        compiledTilesByIndex[tile.mapID] = tilesByIndex
    end
    tilesByIndex[tile.tileY * WORLD_TILES_PER_AXIS + tile.tileX] = tile
    mapTileCounts[tile.mapID] = (mapTileCounts[tile.mapID] or 0) + 1
    if tile.clusterGraph then
        mapClusterGraphCounts[tile.mapID] = (mapClusterGraphCounts[tile.mapID] or 0) + 1
    end
    -- A cluster graph is only usable when it was compiled together with every neighboring tile.
    hierarchicalMaps[tile.mapID] = mapClusterGraphCounts[tile.mapID] == mapTileCounts[tile.mapID]
    return true
end

------------------------------------------------------------------------------------------------------------------------
-- Path handles and route overlay
------------------------------------------------------------------------------------------------------------------------

--- A planar world position in the exported map coordinate frame.
--- @class LibNavMesh.WorldPosition
--- @field mapID integer Exported map coordinate-space ID.
--- @field worldX number Planar world coordinate on WoW's vertical-on-map axis.
--- @field worldY number Planar world coordinate on WoW's horizontal-on-map axis; not elevation.

--- Ordered positions from a path origin to its destination.
--- @alias LibNavMesh.Waypoints LibNavMesh.WorldPosition[]

--- Opaque handle identifying a calculated path.
--- @class LibNavMesh.PathHandle

--- Maps each path handle to its waypoint list without keeping the handle alive.
local pathWaypoints = setmetatable({}, { __mode = "k" }) --- @type table<LibNavMesh.PathHandle, LibNavMesh.Waypoints>

--- Create a handle for a route's waypoint list.
--- @param waypoints LibNavMesh.Waypoints Ordered route points.
--- @return LibNavMesh.PathHandle handle Opaque route handle.
local function CreatePathHandle(waypoints)
    local handle = {} --- @type LibNavMesh.PathHandle
    pathWaypoints[handle] = waypoints
    return handle
end

--- Return the actual mutable waypoint list for a calculated path.
--- @param path LibNavMesh.PathHandle Path returned by FindPath.
--- @return LibNavMesh.Waypoints? waypoints The path's waypoint list, or nil for an invalid handle.
--- @return "INVALID_ARGUMENT"? errorCode Stable failure code.
--- @return string? message Diagnostic failure message.
function LibNavMesh.GetPathWaypoints(path)
    local waypoints = pathWaypoints[path]
    if not waypoints then
        return nil, "INVALID_ARGUMENT", "path handle is unknown"
    end
    return waypoints
end

--- Stable error codes returned by destination-setting calls.
--- @alias LibNavMesh.SetDestinationErrorCode
---| "INVALID_ARGUMENT"
---| "PLAYER_POSITION_UNAVAILABLE"
---| "UI_UNAVAILABLE"
---| "NO_COVERAGE"
---| "NO_PATH"

--- Stable errors returned when displaying or removing a path.
--- @alias LibNavMesh.PathDisplayErrorCode
---| "INVALID_ARGUMENT"
---| "UI_UNAVAILABLE"

--- The World Map methods required to attach and position the path overlay provider.
--- @class LibNavMesh.WorldMapCanvas : Frame
--- @field AddDataProvider fun(self: LibNavMesh.WorldMapCanvas, provider: LibNavMesh.PathOverlayProvider) Attach a data provider to this map canvas.
--- @field GetCanvas fun(self: LibNavMesh.WorldMapCanvas): Frame Return the frame used for map-coordinate positioning.
--- @field GetMapID fun(self: LibNavMesh.WorldMapCanvas): integer Return the currently displayed UI map ID.
--- @field GetPinFrameLevelsManager fun(self: LibNavMesh.WorldMapCanvas): LibNavMesh.MapPinFrameLevelsManager? Return the map's pin frame-level manager.
--- @field OnCanvasScaleChanged fun(self: LibNavMesh.WorldMapCanvas)? Canvas scale-change callback.
--- @field ScrollContainer LibNavMesh.WorldMapScrollContainer The map's scrolling and zooming container.

--- Frame-level information for the map's named pin layers.
--- @class LibNavMesh.MapPinFrameLevelsManager
--- @field GetValidFrameLevel fun(self: LibNavMesh.MapPinFrameLevelsManager, frameLevelType: string): number Return the frame level for a named layer.

--- The map scroll container's zoom interface.
--- @class LibNavMesh.WorldMapScrollContainer : Frame
--- @field GetCanvasScale fun(self: LibNavMesh.WorldMapScrollContainer): number Current map canvas scale.

--- Optional OpenMap API used while its stitched map is active.
--- @class LibNavMesh.OpenMapAPI
--- @field IsStitched fun(): boolean Whether the stitched map is active.
--- @field ArtTopLevel fun(): number? Highest frame level used by the stitched map art.
--- @field CanvasFromWorldPos fun(continent: integer, worldX: number, worldY: number): number?, number? Convert world coordinates to normalized coordinates on the map canvas.

--- Overlay provider state and map access used to display a path.
--- @class LibNavMesh.PathOverlayProvider
--- @field GetMap fun(self: LibNavMesh.PathOverlayProvider): LibNavMesh.WorldMapCanvas Return the owning map canvas.
--- @field drawnScale number? Canvas scale used to draw the current path.
--- @field observedScale number? Previous canvas scale observed by the zoom driver.
--- @field zoomDriver Frame? Frame that tracks smooth map zoom.
--- @field drawnOpenMap LibNavMesh.OpenMapAPI? OpenMap API used for the last refresh.
--- @field drawnOpenMapArtTop number? OpenMap art level used for the last refresh.
--- @field drawnFrameLevel number? Map frame level used for the last refresh.
--- @field openMapWarning boolean? Whether an unsupported OpenMap API was already reported.
--- @field frameLevelWarning boolean? Whether an unavailable map frame level was already reported.

--- Opaque handle identifying one independently displayed path.
--- @class LibNavMesh.PathDisplayHandle

--- Rendering state for one displayed path.
--- @class LibNavMesh.PathOverlay
--- @field path LibNavMesh.PathHandle? Path displayed by this overlay.
--- @field pathView Frame? Frame containing this route's segments.
--- @field pathSegmentTextures Texture[] Reusable segment textures.
--- @field pathCapTextures Texture[] Reusable end caps.
--- @field invalidPathWarning boolean? Whether invalid waypoints were already reported.

local pathOverlays = {}       --- @type table<LibNavMesh.PathDisplayHandle, LibNavMesh.PathOverlay> Displayed overlays by handle.
local unusedPathOverlays = {} --- @type LibNavMesh.PathOverlay[] Hidden overlays kept for reuse.
local legacyPathHandle        --- @type LibNavMesh.PathDisplayHandle? Route shown by SetPath and SetDestination.
local pathOverlayProvider     --- @type LibNavMesh.PathOverlayProviderMixin? Data provider attached to the World Map.

--- Validate the map ID and planar coordinates of a world-position-like value.
--- @param worldPosition any World-position-like value to validate.
--- @return boolean isValid True when the value has a valid map ID and finite coordinates.
local function IsValidWorldPosition(worldPosition)
    return type(worldPosition) == "table"
        and IsFiniteNumber(worldPosition.mapID)
        and worldPosition.mapID == floor(worldPosition.mapID)
        and IsFiniteNumber(worldPosition.worldX)
        and IsFiniteNumber(worldPosition.worldY)
end

--- Validate and copy the current waypoints for display.
--- @param path LibNavMesh.PathHandle Path to display.
--- @return LibNavMesh.Waypoints? snapshot Validated waypoint snapshot, or nil on failure.
--- @return "INVALID_ARGUMENT"? errorCode Stable failure code.
--- @return string? message Diagnostic failure message.
local function SnapshotPathForDisplay(path)
    local waypoints = pathWaypoints[path]
    if not waypoints then
        return nil, "INVALID_ARGUMENT", "path handle is unknown"
    end

    -- Count keys explicitly so holes and non-array entries cannot be hidden by Lua's length operator.
    local count = 0
    for index in pairs(waypoints) do
        if type(index) ~= "number" or index < 1 or index ~= floor(index) then
            return nil, "INVALID_ARGUMENT", "path must be a contiguous array of world positions"
        end
        count = count + 1
    end

    if count < 2 then
        return nil, "INVALID_ARGUMENT", "path must contain at least two world positions"
    end

    local snapshot = {}
    for index = 1, count do
        local point = waypoints[index]
        if not IsValidWorldPosition(point) or (index > 1 and point.mapID ~= snapshot[1].mapID) then
            return nil, "INVALID_ARGUMENT", "path must contain valid positions on the same map"
        end
        snapshot[index] = { mapID = point.mapID, worldX = point.worldX, worldY = point.worldY }
    end
    return snapshot
end

local SimplifyPathForOverlay --- @type fun(path: LibNavMesh.Waypoints): LibNavMesh.Waypoints Forward declaration; defined with the route helpers.

--- Read the player's current map ID and planar world coordinates.
--- @return LibNavMesh.WorldPosition? worldPosition Current player world position, or nil when unavailable.
local function GetPlayerWorldPosition()
    local uiMapID = GetBestMapForUnit("player")
    if not uiMapID then
        return nil
    end

    local uiMapPosition = GetPlayerMapPosition(uiMapID, "player")
    if not uiMapPosition then
        return nil
    end

    local mapID, worldPosition = GetWorldPosFromMapPos(uiMapID, uiMapPosition)
    if not mapID or not worldPosition then
        return nil
    end

    local playerWorldPosition = {
        mapID = mapID,
        worldX = worldPosition.x,
        worldY = worldPosition.y,
    }
    if not IsValidWorldPosition(playerWorldPosition) then
        return nil
    end

    return playerWorldPosition
end

--- Convert a world position to normalized coordinates on a displayed UI map.
--- @param worldPosition LibNavMesh.WorldPosition Exported planar position to convert.
--- @param uiMapID integer UI map ID whose normalized coordinates are needed.
--- @return Vector2DMixin? uiMapPosition Normalized UI-map-local coordinates, or nil when the map does not match.
local function GetUIMapPosition(worldPosition, uiMapID)
    local mapID, uiMapPosition = GetMapPosFromWorldPos(worldPosition.mapID, CreateVector2D(worldPosition.worldX, worldPosition.worldY), uiMapID)
    if mapID ~= uiMapID then
        return nil
    end
    return uiMapPosition
end

--- Get OpenMap's API and art level when its stitched map is active.
--- @return LibNavMesh.OpenMapAPI? openMap Active OpenMap API, if any.
--- @return number? artTop Highest stitched-map art frame level, if available.
local function GetOpenMapContext()
    local openMap = _G["OpenMapAPI"] --- @type LibNavMesh.OpenMapAPI?
    if type(openMap) ~= "table" or type(openMap.IsStitched) ~= "function" or not openMap.IsStitched() then
        return nil, nil
    end
    local artTop = type(openMap.ArtTopLevel) == "function" and openMap.ArtTopLevel() or nil
    return openMap, artTop
end

--- Choose the map highlight layer or a level above active OpenMap art.
--- @param map LibNavMesh.WorldMapCanvas World Map frame.
--- @param artTop number? Highest frame level used by OpenMap's stitched art.
--- @return number? frameLevel Frame level for the overlay, or nil when unavailable.
local function GetOverlayFrameLevel(map, artTop)
    if type(map.GetPinFrameLevelsManager) ~= "function" then
        return nil
    end

    local manager = map:GetPinFrameLevelsManager()
    if not manager or type(manager.GetValidFrameLevel) ~= "function" then
        return nil
    end

    local highlightLevel = manager:GetValidFrameLevel("PIN_FRAME_LEVEL_MAP_HIGHLIGHT")
    if not IsFiniteNumber(highlightLevel) or highlightLevel < 0 or highlightLevel > PATH_OVERLAY.MAX_FRAME_LEVEL then
        return nil
    end

    if artTop ~= nil and (not IsFiniteNumber(artTop) or artTop >= PATH_OVERLAY.MAX_FRAME_LEVEL) then
        return nil
    end
    return max(highlightLevel, artTop and artTop + 1 or highlightLevel)
end

--- Convert a world position to normalized coordinates on the active map canvas.
--- @param worldPosition LibNavMesh.WorldPosition Position in WoW planar world coordinates.
--- @param uiMapID integer Displayed UI map ID.
--- @param openMap LibNavMesh.OpenMapAPI? Active OpenMap API, if the map is stitched.
--- @return Vector2DMixin? position Canvas-local position, or nil when it cannot be mapped.
local function GetOverlayPosition(worldPosition, uiMapID, openMap)
    if openMap then
        local x, y = openMap.CanvasFromWorldPos(worldPosition.mapID, worldPosition.worldX, worldPosition.worldY)
        if type(x) ~= "number" or type(y) ~= "number" or not IsFiniteNumber(x) or not IsFiniteNumber(y) then
            return nil
        end
        return CreateVector2D(x, y)
    end
    return GetUIMapPosition(worldPosition, uiMapID)
end

--- Manage the path overlay attached to the World Map canvas.
--- @class LibNavMesh.PathOverlayProviderMixin : LibNavMesh.PathOverlayProvider
local PathOverlayProviderMixin = {}

--- A point in canvas units, with y increasing downwards.
--- @class LibNavMesh.CanvasPoint
--- @field x number
--- @field y number

--- Simplify a canvas polyline within a screen-space tolerance, preserving both endpoints.
--- @param points LibNavMesh.CanvasPoint[] Canvas-local path points.
--- @param tolerance number Maximum distance from a removed point to the retained segment.
--- @return LibNavMesh.CanvasPoint[] simplified Display-only path points.
local function SimplifyCanvasPath(points, tolerance)
    if #points < 3 then
        return points
    end

    -- Iteratively split spans at points outside the screen-space tolerance.
    local keep = { [1] = true, [#points] = true }
    local pending = { { 1, #points } }
    local toleranceSquared = tolerance * tolerance
    while #pending > 0 do
        local range = tremove(pending)
        local start, finish = points[range[1]], points[range[2]]
        local dx, dy = finish.x - start.x, finish.y - start.y
        local lengthSquared = dx * dx + dy * dy
        local farthest, farthestSquared = nil, toleranceSquared
        for index = range[1] + 1, range[2] - 1 do
            local px, py = points[index].x - start.x, points[index].y - start.y
            local projection = lengthSquared > 0 and (px * dx + py * dy) / lengthSquared or 0
            projection = max(0, min(1, projection))

            local distanceX, distanceY = px - projection * dx, py - projection * dy
            local distanceSquared = distanceX * distanceX + distanceY * distanceY
            if distanceSquared > farthestSquared then
                farthest, farthestSquared = index, distanceSquared
            end
        end

        if farthest then
            keep[farthest] = true
            pending[#pending + 1] = { range[1], farthest }
            pending[#pending + 1] = { farthest, range[2] }
        end
    end

    local simplified = {}
    for index, point in ipairs(points) do
        if keep[index] then
            simplified[#simplified + 1] = point
        end
    end
    return simplified
end

--- Remove adjacent coincident points before calculating segment directions.
--- @param points LibNavMesh.CanvasPoint[] Canvas-local path points.
--- @return LibNavMesh.CanvasPoint[] distinct Points with nonzero-length segments.
local function DistinctCanvasPoints(points)
    local distinct = {}
    for _, point in ipairs(points) do
        local previous = distinct[#distinct]
        if not previous or point.x ~= previous.x or point.y ~= previous.y then
            distinct[#distinct + 1] = point
        end
    end
    return distinct
end

--- Round eligible corners without letting the thick line fold over its inner edge.
--- @param points LibNavMesh.CanvasPoint[] Canvas-local path points.
--- @param halfWidth number Half the width including the antialiasing fringe.
--- @return LibNavMesh.CanvasPoint[] rounded Display-only path points.
local function RoundCanvasPath(points, halfWidth)
    if #points < 3 then
        return points
    end

    local rounded = { points[1] }
    local minimumDistanceSquared = (halfWidth * PATH_OVERLAY.ROUND_MIN_DISTANCE_RATIO) ^ 2

    -- Append a point unless it nearly repeats the last one.
    local function AddPoint(point)
        local previous = rounded[#rounded]
        local dx, dy = point.x - previous.x, point.y - previous.y
        if dx * dx + dy * dy > minimumDistanceSquared then
            rounded[#rounded + 1] = point
        end
    end

    for index = 2, #points - 1 do
        local previous, corner, following = points[index - 1], points[index], points[index + 1]
        local inX, inY = corner.x - previous.x, corner.y - previous.y
        local outX, outY = following.x - corner.x, following.y - corner.y
        local inLength = sqrt(inX * inX + inY * inY)
        local outLength = sqrt(outX * outX + outY * outY)
        inX, inY = inX / inLength, inY / inLength
        outX, outY = outX / outLength, outY / outLength

        -- Limit the quadratic corner cut so the thick line does not fold over itself.
        local bend = sqrt((outX - inX) ^ 2 + (outY - inY) ^ 2)
        local dot = inX * outX + inY * outY
        local cut = bend > PATH_OVERLAY.ROUND_MIN_BEND and min(2 * halfWidth / bend, inLength / 2, outLength / 2) or 0
        if cut >= halfWidth / 2 and cut * (1 + dot) >= halfWidth * bend then
            local startX, startY = corner.x - inX * cut, corner.y - inY * cut
            local endX, endY = corner.x + outX * cut, corner.y + outY * cut
            for step = 0, PATH_OVERLAY.ROUND_STEPS do
                local t = step / PATH_OVERLAY.ROUND_STEPS
                local u = 1 - t
                AddPoint({
                    x = u * u * startX + 2 * u * t * corner.x + t * t * endX,
                    y = u * u * startY + 2 * u * t * corner.y + t * t * endY,
                })
            end
        else
            AddPoint(corner)
        end
    end

    -- Preserve the actual endpoint even if it is very close to the previous point.
    local last = points[#points]
    local previous = rounded[#rounded]
    if last.x ~= previous.x or last.y ~= previous.y then
        rounded[#rounded + 1] = last
    end
    return rounded
end

--- Position a texture's four vertices on a quad in canvas coordinates.
--- @param texture Texture Texture to position.
--- @param view Frame Parent of the texture.
--- @param ax number Start left x.
--- @param ay number Start left y.
--- @param bx number Start right x.
--- @param by number Start right y.
--- @param cx number End left x.
--- @param cy number End left y.
--- @param dx number End right x.
--- @param dy number End right y.
local function DrawPathQuad(texture, view, ax, ay, bx, by, cx, cy, dx, dy)
    local minX, maxX = min(ax, bx, cx, dx), max(ax, bx, cx, dx)
    local minY, maxY = min(ay, by, cy, dy), max(ay, by, cy, dy)
    texture:ClearAllPoints()
    texture:SetPoint("TOPLEFT", view, "TOPLEFT", minX, -minY)
    texture:SetPoint("BOTTOMRIGHT", view, "TOPLEFT", maxX, -maxY)
    texture:SetVertexOffset(UPPER_LEFT_VERTEX, ax - minX, minY - ay)
    texture:SetVertexOffset(LOWER_LEFT_VERTEX, bx - minX, maxY - by)
    texture:SetVertexOffset(UPPER_RIGHT_VERTEX, cx - maxX, minY - cy)
    texture:SetVertexOffset(LOWER_RIGHT_VERTEX, dx - maxX, maxY - dy)
end

--- Obtain a reusable antialiased path texture.
--- @param view Frame Parent frame.
--- @param textures Texture[] Texture pool.
--- @param index integer Texture index.
--- @param asset string Addon texture path.
--- @return Texture texture The texture at the requested index.
local function GetPathTexture(view, textures, index, asset)
    local texture = textures[index]
    if not texture then
        texture = view:CreateTexture(nil, "OVERLAY")
        texture:SetTexture(asset, "CLAMP", "CLAMP", "LINEAR")
        texture:SetSnapToPixelGrid(false)
        texture:SetTexelSnappingBias(0)
        textures[index] = texture
    end
    texture:SetVertexColor(unpack(PATH_OVERLAY.COLOR))
    texture:Show()
    return texture
end

--- Draw one continuous run of canvas points with shared mitered joins.
--- @param provider LibNavMesh.PathOverlay Overlay state.
--- @param points LibNavMesh.CanvasPoint[] Canvas-local path points.
--- @param halfWidth number Half the width including the antialiasing fringe.
--- @param segmentCount integer Number of segment textures already used.
--- @param capCount integer Number of cap textures already used.
--- @return integer segmentCount Updated segment count.
--- @return integer capCount Updated cap count.
local function DrawPathRun(provider, points, halfWidth, segmentCount, capCount)
    if #points < 2 then
        return segmentCount, capCount
    end

    points = SimplifyCanvasPath(points, halfWidth * PATH_OVERLAY.COARSE_SIMPLIFY_RATIO)
    points = DistinctCanvasPoints(points)

    if #points < 2 then
        return segmentCount, capCount
    end

    points = RoundCanvasPath(points, halfWidth)
    points = SimplifyCanvasPath(points, halfWidth * PATH_OVERLAY.FINE_SIMPLIFY_RATIO)
    points = DistinctCanvasPoints(points)

    if #points < 2 then
        return segmentCount, capCount
    end

    -- Simplification can create a reversal that was not present in the original run.
    for index = 2, #points - 1 do
        local before, point, after = points[index - 1], points[index], points[index + 1]
        local ax, ay = point.x - before.x, point.y - before.y
        local bx, by = after.x - point.x, after.y - point.y
        local lengths = sqrt((ax * ax + ay * ay) * (bx * bx + by * by))
        if ax * bx + ay * by < PATH_OVERLAY.REVERSAL_COSINE * lengths then
            local first, second = {}, {}
            for pointIndex = 1, index do first[#first + 1] = points[pointIndex] end

            for pointIndex = index, #points do second[#second + 1] = points[pointIndex] end
            segmentCount, capCount = DrawPathRun(provider, first, halfWidth, segmentCount, capCount)
            return DrawPathRun(provider, second, halfWidth, segmentCount, capCount)
        end
    end

    -- Unit left normal and length of each segment.
    local normals, lengths = {}, {}
    for index = 1, #points - 1 do
        local dx = points[index + 1].x - points[index].x
        local dy = points[index + 1].y - points[index].y
        local length = sqrt(dx * dx + dy * dy)
        lengths[index] = length
        normals[index] = { x = -dy / length, y = dx / length }
    end

    -- Join segments with capped outer miters and pulled-back inner edges.
    local leftStarts, rightStarts, leftEnds, rightEnds = {}, {}, {}, {}
    leftStarts[1] = { x = normals[1].x * halfWidth, y = normals[1].y * halfWidth }
    rightStarts[1] = { x = -leftStarts[1].x, y = -leftStarts[1].y }

    for index = 2, #points - 1 do
        local previous, following = normals[index - 1], normals[index]
        local sumX, sumY = previous.x + following.x, previous.y + following.y
        local denominator = 1 + previous.x * following.x + previous.y * following.y
        local cross = previous.x * following.y - previous.y * following.x
        local side = cross >= 0 and 1 or -1
        local miterScale = halfWidth / denominator
        local miterLength = sqrt(sumX * sumX + sumY * sumY) * miterScale
        if miterLength > halfWidth * 2 then
            miterScale = miterScale * halfWidth * 2 / miterLength
        end

        local outer = { x = -side * sumX * miterScale, y = -side * sumY * miterScale }
        local pullback = min(halfWidth * abs(cross) / denominator, lengths[index - 1] / 2, lengths[index] / 2)
        local innerEnd = {
            x = side * previous.x * halfWidth - previous.y * pullback,
            y = side * previous.y * halfWidth + previous.x * pullback,
        }
        local innerStart = {
            x = side * following.x * halfWidth + following.y * pullback,
            y = side * following.y * halfWidth - following.x * pullback,
        }
        if side == 1 then
            leftEnds[index - 1], leftStarts[index] = innerEnd, innerStart
            rightEnds[index - 1], rightStarts[index] = outer, outer
        else
            rightEnds[index - 1], rightStarts[index] = innerEnd, innerStart
            leftEnds[index - 1], leftStarts[index] = outer, outer
        end
    end
    leftEnds[#normals] = { x = normals[#normals].x * halfWidth, y = normals[#normals].y * halfWidth }
    rightEnds[#normals] = { x = -leftEnds[#normals].x, y = -leftEnds[#normals].y }

    for index = 1, #points - 1 do
        local start, finish = points[index], points[index + 1]
        local startLeft, startRight = leftStarts[index], rightStarts[index]
        local endLeft, endRight = leftEnds[index], rightEnds[index]
        segmentCount = segmentCount + 1
        local texture = GetPathTexture(provider.pathView, provider.pathSegmentTextures, segmentCount, PATH_LINE_TEXTURE)
        DrawPathQuad(texture, provider.pathView,
            start.x + startLeft.x, start.y + startLeft.y, start.x + startRight.x, start.y + startRight.y,
            finish.x + endLeft.x, finish.y + endLeft.y, finish.x + endRight.x, finish.y + endRight.y)
    end

    -- End caps: a half-width quad past each end of the run, textured with one half of the round cap.
    for _, index in ipairs({ 1, #points }) do
        local point = points[index]
        local normal = index == 1 and normals[1] or normals[#normals]
        local offset = { x = normal.x * halfWidth, y = normal.y * halfWidth }
        local direction = index == 1 and -1 or 1
        local dx, dy = normal.y * halfWidth * direction, -normal.x * halfWidth * direction
        capCount = capCount + 1
        local texture = GetPathTexture(provider.pathView, provider.pathCapTextures, capCount, PATH_CAP_TEXTURE)
        DrawPathQuad(texture, provider.pathView,
            point.x + offset.x, point.y + offset.y, point.x - offset.x, point.y - offset.y,
            point.x + offset.x + dx, point.y + offset.y + dy,
            point.x - offset.x + dx, point.y - offset.y + dy)
        local edge = index == 1 and 0 or 1
        texture:SetTexCoord(0.5, 0, 0.5, 1, edge, 0, edge, 1)
    end
    return segmentCount, capCount
end

--- Hide all displayed path overlays.
function PathOverlayProviderMixin:RemoveAllData()
    for _, overlay in pairs(pathOverlays) do
        if overlay.pathView then
            overlay.pathView:Hide()
        end
    end
end

--- Reposition and show the path overlays for the currently displayed map.
function PathOverlayProviderMixin:RefreshAllData()
    self:RemoveAllData()

    if not next(pathOverlays) then
        return
    end
    local openMap, artTop = GetOpenMapContext()
    self.drawnOpenMap, self.drawnOpenMapArtTop = openMap, artTop

    if openMap and (type(openMap.ArtTopLevel) ~= "function" or type(openMap.CanvasFromWorldPos) ~= "function") then
        if not self.openMapWarning then
            print("LibNavMesh: OpenMap API version 2 or newer is required to display routes on its stitched map.")
            self.openMapWarning = true
        end
        return
    end
    self.openMapWarning = nil
    local map = self:GetMap()
    local frameLevel = GetOverlayFrameLevel(map, artTop)
    self.drawnFrameLevel = frameLevel

    if not frameLevel then
        if not self.frameLevelWarning then
            print("LibNavMesh: the World Map does not provide a usable overlay frame level.")
            self.frameLevelWarning = true
        end
        return
    end
    self.frameLevelWarning = nil

    local canvas = map:GetCanvas()
    local uiMapID = map:GetMapID()
    local canvasWidth, canvasHeight = canvas:GetSize()
    local scale = map.ScrollContainer:GetCanvasScale()
    if not IsFiniteNumber(scale) or scale <= 0 then
        self.drawnScale = nil
        return
    end
    self.drawnScale = scale

    local halfWidth = PATH_WIDTH * PATH_QUAD_SCALE / (2 * scale)
    for _, overlay in pairs(pathOverlays) do
        local waypoints, _, message = SnapshotPathForDisplay(overlay.path)
        if not waypoints then
            if not overlay.invalidPathWarning then
                print("LibNavMesh: cannot display path: " .. message)
                overlay.invalidPathWarning = true
            end
        else
            overlay.invalidPathWarning = nil

            if not overlay.pathView then
                overlay.pathView = CreateFrame("Frame", nil, canvas)
            end
            overlay.pathView:SetParent(canvas)
            overlay.pathView:SetFrameStrata(canvas:GetFrameStrata())
            overlay.pathView:SetFrameLevel(frameLevel)
            overlay.pathView:ClearAllPoints()
            overlay.pathView:SetPoint("TOPLEFT", canvas, "TOPLEFT", 0, 0)
            overlay.pathView:SetSize(canvasWidth, canvasHeight)

            local points, segmentCount, capCount = {}, 0, 0
            for _, pathPoint in ipairs(SimplifyPathForOverlay(waypoints)) do
                local position = GetOverlayPosition(pathPoint, uiMapID, openMap)
                if not position then
                    segmentCount, capCount = DrawPathRun(overlay, points, halfWidth, segmentCount, capCount)
                    points = {}
                else
                    -- Drop a point too close to the previous one, and start a new run at a sharp reversal, which a mitered join cannot draw.
                    local point = { x = canvasWidth * position.x, y = canvasHeight * position.y }
                    local previous = points[#points]
                    local dx, dy = previous and point.x - previous.x or 0, previous and point.y - previous.y or 0
                    if not previous or dx * dx + dy * dy > PATH_OVERLAY.MIN_CANVAS_DISTANCE_SQUARED then
                        if #points >= 2 then
                            local before = points[#points - 1]
                            local prevX, prevY = previous.x - before.x, previous.y - before.y
                            local dot = prevX * dx + prevY * dy
                            local lengths = sqrt((prevX * prevX + prevY * prevY) * (dx * dx + dy * dy))
                            if dot < PATH_OVERLAY.REVERSAL_COSINE * lengths then
                                segmentCount, capCount = DrawPathRun(overlay, points, halfWidth, segmentCount, capCount)
                                points = { previous }
                            end
                        end
                        points[#points + 1] = point
                    end
                end
            end
            segmentCount, capCount = DrawPathRun(overlay, points, halfWidth, segmentCount, capCount)

            for index = segmentCount + 1, #overlay.pathSegmentTextures do
                overlay.pathSegmentTextures[index]:Hide()
            end

            for index = capCount + 1, #overlay.pathCapTextures do
                overlay.pathCapTextures[index]:Hide()
            end
            overlay.pathView:Show()
        end
    end
end

--- Refresh the overlay after the World Map changes maps.
function PathOverlayProviderMixin:OnMapChanged()
    self:RefreshAllData()
end

--- Refresh the overlay after the map canvas changes size.
function PathOverlayProviderMixin:OnCanvasSizeChanged()
    self:RefreshAllData()
end

--- Attach the path overlay provider to the World Map if available.
--- @return LibNavMesh.PathOverlayProviderMixin? provider The provider, or nil when the World Map is unavailable.
local function GetPathOverlayProvider()
    local worldMapFrame = WorldMapFrame --- @type LibNavMesh.WorldMapCanvas?
    if not worldMapFrame or not worldMapFrame.AddDataProvider or not MapCanvasDataProviderMixin then
        return nil
    end

    if not pathOverlayProvider then
        pathOverlayProvider = CreateFromMixins(MapCanvasDataProviderMixin, PathOverlayProviderMixin)
        worldMapFrame:AddDataProvider(pathOverlayProvider)
        local provider = pathOverlayProvider
        provider.zoomDriver = CreateFrame("Frame", nil, worldMapFrame:GetCanvas())

        provider.zoomDriver:SetScript("OnUpdate", function()
            if not next(pathOverlays) then
                return
            end

            local openMap, artTop = GetOpenMapContext()
            if openMap ~= provider.drawnOpenMap or artTop ~= provider.drawnOpenMapArtTop then
                provider:RefreshAllData()
                return
            end

            if provider.openMapWarning then
                if openMap and type(openMap.ArtTopLevel) == "function" and type(openMap.CanvasFromWorldPos) == "function" then
                    provider:RefreshAllData()
                end
                return
            end

            local frameLevel = GetOverlayFrameLevel(worldMapFrame, artTop)
            if frameLevel ~= provider.drawnFrameLevel then
                provider:RefreshAllData()
                return
            end

            if provider.frameLevelWarning then
                return
            end

            local scale = worldMapFrame.ScrollContainer:GetCanvasScale()
            if not IsFiniteNumber(scale) or scale <= 0 then
                return
            end

            -- Redraw after zoom settles or its scale changes enough to noticeably affect line width.
            local settled = scale == provider.observedScale
            provider.observedScale = scale
            local needsRedraw = not provider.drawnScale or (scale ~= provider.drawnScale and (settled or abs(scale / provider.drawnScale - 1) > PATH_OVERLAY.REDRAW_SCALE_CHANGE))
            if needsRedraw then
                provider:RefreshAllData()
            end
        end)
    end

    return pathOverlayProvider
end

--- Find and display a route from the player's current position.
--- @param destinationWorldPosition LibNavMesh.WorldPosition Goal point on the player's current exported map.
--- @return boolean? success True on success; nil when the request fails.
--- @return LibNavMesh.FindPathErrorCode|LibNavMesh.SetDestinationErrorCode? errorCode Stable failure code, or nil on success.
--- @return string? message Diagnostic for a failure, or nil on success.
function LibNavMesh.SetDestination(destinationWorldPosition)
    if not IsValidWorldPosition(destinationWorldPosition) then
        return nil, "INVALID_ARGUMENT", "destination must include an integer mapID and finite worldX/worldY coordinates"
    end

    local originWorldPosition = GetPlayerWorldPosition()
    if not originWorldPosition then
        return nil, "PLAYER_POSITION_UNAVAILABLE", "the player's current world position is unavailable"
    end

    if originWorldPosition.mapID ~= destinationWorldPosition.mapID then
        return nil, "INVALID_ARGUMENT", "destination must be on the player's current map"
    end

    return LibNavMesh.SetPath(originWorldPosition, destinationWorldPosition)
end

--- Clear the convenience route without affecting independently displayed paths.
--- @return boolean success Always true after clearing the convenience route.
function LibNavMesh.ClearDestination()
    if legacyPathHandle then
        LibNavMesh.HidePath(legacyPathHandle)
        legacyPathHandle = nil
    end
    return true
end

------------------------------------------------------------------------------------------------------------------------
-- Path search
------------------------------------------------------------------------------------------------------------------------

--- Stable error codes returned by pathfinding calls.
--- @alias LibNavMesh.FindPathErrorCode
---| "INVALID_ARGUMENT"
---| "NO_COVERAGE"
---| "NO_PATH"
---| "SEARCH_FAILED"

--- Find a present triangle containing an endpoint.
--- @param tile LibNavMesh.CompiledTile Compiled tile.
--- @param worldPosition LibNavMesh.WorldPosition Endpoint to locate.
--- @return integer? triangleID Present triangle containing the endpoint.
local function FindContainingTerrainTriangle(tile, worldPosition)
    local gridX = (worldPosition.worldY - tile.originX) / TILE_GRID_STEP
    local gridZ = (worldPosition.worldX - tile.originZ) / TILE_GRID_STEP
    local tolerance = TILE_ENDPOINT_GRID_TOLERANCE
    if gridX < -tolerance or gridX > TILE_GRID_LAST + tolerance or gridZ < -tolerance or gridZ > TILE_GRID_LAST + tolerance then
        return nil
    end
    -- An endpoint in the seam gap between neighboring tile grids lies on the nearest edge of this grid.
    gridX = max(0, min(TILE_GRID_LAST, gridX))
    gridZ = max(0, min(TILE_GRID_LAST, gridZ))

    -- At shared boundaries, choose the present containing triangle with the nearest centroid.
    local selectedTriangleID
    local selectedDistance = huge
    local cellX = min(floor(gridX / 2), TILE_CELLS_PER_AXIS - 1)
    local cellZ = min(floor(gridZ / 2), TILE_CELLS_PER_AXIS - 1)
    -- Check the endpoint's cell and the ring of eight around it, since an endpoint on a cell edge also lies in triangles beyond it.
    for radius = 0, 1 do
        for deltaZ = -radius, radius do
            for deltaX = -radius, radius do
                if radius == 0 or abs(deltaX) == radius or abs(deltaZ) == radius then
                    local nearbyCellX = cellX + deltaX
                    local nearbyCellZ = cellZ + deltaZ
                    local cellInBounds = nearbyCellX >= 0 and nearbyCellX < TILE_CELLS_PER_AXIS
                        and nearbyCellZ >= 0 and nearbyCellZ < TILE_CELLS_PER_AXIS
                    if cellInBounds then
                        local _, leafX, leafZ, size = GetAdaptiveCell(tile, nearbyCellX, nearbyCellZ)
                        for triangleType = 0, 3 do
                            local triangleID = triangleType * TILE_TRIANGLES_PER_TYPE + leafZ * TILE_CELLS_PER_AXIS + leafX
                            -- The endpoint in the pattern's units, half the leaf side.
                            local pattern = FIND_PATH_PATTERNS[triangleType + 1]
                            local x = (gridX - leafX * 2) / size
                            local z = (gridZ - leafZ * 2) / size
                            local code = GetTriangleWeights(x, z, pattern[1], pattern[2], pattern[3]) ~= nil and GetLeafCode(tile, triangleID)
                            if code and (code == TRIANGLE_WALKABLE or code >= TRIANGLE_STEEP_BASE) then
                                local deltaX = gridX - (leafX * 2 + FIND_PATH_CENTROID_X_SUM[triangleType + 1] / 3 * size)
                                local deltaZ = gridZ - (leafZ * 2 + FIND_PATH_CENTROID_Z_SUM[triangleType + 1] / 3 * size)
                                local distance = deltaX * deltaX + deltaZ * deltaZ
                                if distance < selectedDistance then
                                    selectedTriangleID, selectedDistance = triangleID, distance
                                end
                            end
                        end
                    end
                end
            end
        end
    end

    if not selectedTriangleID then
        return nil
    end
    return selectedTriangleID
end

--- Return the point of a triangle nearest to a point, all in one plane.
--- @param x number Point X.
--- @param z number Point Z.
--- @param ax number First vertex X.
--- @param az number First vertex Z.
--- @param bx number Second vertex X.
--- @param bz number Second vertex Z.
--- @param cx number Third vertex X.
--- @param cz number Third vertex Z.
--- @return number nearestX Nearest point X.
--- @return number nearestZ Nearest point Z.
local function GetNearestTrianglePoint(x, z, ax, az, bx, bz, cx, cz)
    local area = (bx - ax) * (cz - az) - (cx - ax) * (bz - az)
    local d1 = (bx - ax) * (z - az) - (x - ax) * (bz - az)
    local d2 = (cx - bx) * (z - bz) - (x - bx) * (cz - bz)
    local d3 = (ax - cx) * (z - cz) - (x - cx) * (az - cz)
    if (area > 0 and d1 >= 0 and d2 >= 0 and d3 >= 0) or (area < 0 and d1 <= 0 and d2 <= 0 and d3 <= 0) then
        return x, z
    end

    local bestX, bestZ, bestDistance = ax, az, huge
    local vertices = { ax, az, bx, bz, cx, cz, ax, az }
    for index = 1, 5, 2 do
        local startX, startZ, endX, endZ = vertices[index], vertices[index + 1], vertices[index + 2], vertices[index + 3]
        local deltaX, deltaZ = endX - startX, endZ - startZ
        local t = ((x - startX) * deltaX + (z - startZ) * deltaZ) / (deltaX * deltaX + deltaZ * deltaZ)
        t = max(0, min(1, t))
        local nearX, nearZ = startX + deltaX * t, startZ + deltaZ * t
        local distance = (nearX - x) * (nearX - x) + (nearZ - z) * (nearZ - z)
        if distance < bestDistance then
            bestX, bestZ, bestDistance = nearX, nearZ, distance
        end
    end
    return bestX, bestZ
end

--- Locate an endpoint's present triangle, or move the endpoint to the nearest present triangle within ENDPOINT_SNAP_RADIUS.
--- Placed-object collision carves terrain triangles, so an endpoint inside a building or against a tree may lie on none.
--- @param mapTiles table<string, LibNavMesh.CompiledTile> Compiled tiles of the endpoint's map, by "tileY_tileX".
--- @param tile LibNavMesh.CompiledTile Compiled tile containing the endpoint.
--- @param worldPosition LibNavMesh.WorldPosition Endpoint to locate.
--- @return LibNavMesh.CompiledTile? tile Tile of the located triangle, or nil when no present terrain is in range.
--- @return integer? triangleID Located triangle.
--- @return number? worldX Endpoint worldX, moved onto the triangle when it was snapped.
--- @return number? worldY Endpoint worldY, moved onto the triangle when it was snapped.
local function LocateEndpoint(mapTiles, tile, worldPosition)
    local worldX, worldY = worldPosition.worldX, worldPosition.worldY
    local triangleID = FindContainingTerrainTriangle(tile, worldPosition)
    if triangleID then
        return tile, triangleID, worldX, worldY
    end

    -- Search square rings of cells outward; a ring is at least its index minus one cell sides from the endpoint.
    local cellSide = TILE_GRID_STEP * 2
    local cellX = floor((worldY - tile.originX) / cellSide)
    local cellZ = floor((worldX - tile.originZ) / cellSide)
    local bestTile, bestTriangleID, bestX, bestY, bestCenterX, bestCenterY
    local bestDistance = ENDPOINT_SNAP_RADIUS * ENDPOINT_SNAP_RADIUS
    for radius = 0, floor(ENDPOINT_SNAP_RADIUS / cellSide) + 1 do
        if bestTriangleID and bestDistance <= ((radius - 1) * cellSide) ^ 2 then
            break
        end
        for deltaZ = -radius, radius do
            for deltaX = -radius, radius do
                if abs(deltaX) == radius or abs(deltaZ) == radius then
                    -- Cells past the tile's edge belong to its neighbors; tileY falls as exported X, and so the cell X, grows.
                    local nearbyX, nearbyZ = cellX + deltaX, cellZ + deltaZ
                    local nearbyCellX, nearbyCellZ = nearbyX % TILE_CELLS_PER_AXIS, nearbyZ % TILE_CELLS_PER_AXIS
                    local nearbyTile = mapTiles[(tile.tileY - (nearbyX - nearbyCellX) / TILE_CELLS_PER_AXIS) .. "_"
                        .. (tile.tileX - (nearbyZ - nearbyCellZ) / TILE_CELLS_PER_AXIS)]
                    if nearbyTile then
                        local _, leafX, leafZ, size = GetAdaptiveCell(nearbyTile, nearbyCellX, nearbyCellZ)
                        local gridX = (worldY - nearbyTile.originX) / TILE_GRID_STEP
                        local gridZ = (worldX - nearbyTile.originZ) / TILE_GRID_STEP
                        for triangleType = 0, 3 do
                            local nearbyTriangleID = triangleType * TILE_TRIANGLES_PER_TYPE + leafZ * TILE_CELLS_PER_AXIS + leafX
                            local code = GetLeafCode(nearbyTile, nearbyTriangleID)
                            if code and (code == TRIANGLE_WALKABLE or code >= TRIANGLE_STEEP_BASE) then
                                local pattern = FIND_PATH_PATTERNS[triangleType + 1]
                                local a, b, c = pattern[1], pattern[2], pattern[3]
                                local originX, originZ = leafX * 2, leafZ * 2
                                local nearX, nearZ = GetNearestTrianglePoint(gridX, gridZ, originX + a[1] * size, originZ + a[2] * size,
                                    originX + b[1] * size, originZ + b[2] * size, originX + c[1] * size, originZ + c[2] * size)
                                local distance = ((nearX - gridX) ^ 2 + (nearZ - gridZ) ^ 2) * TILE_GRID_STEP * TILE_GRID_STEP
                                if distance < bestDistance or (distance == bestDistance and not bestTriangleID) then
                                    bestTile, bestTriangleID, bestDistance = nearbyTile, nearbyTriangleID, distance
                                    bestX = nearbyTile.originZ + nearZ * TILE_GRID_STEP
                                    bestY = nearbyTile.originX + nearX * TILE_GRID_STEP
                                    bestCenterX = nearbyTile.originZ + (originZ + FIND_PATH_CENTROID_Z_SUM[triangleType + 1] / 3 * size) * TILE_GRID_STEP
                                    bestCenterY = nearbyTile.originX + (originX + FIND_PATH_CENTROID_X_SUM[triangleType + 1] / 3 * size) * TILE_GRID_STEP
                                end
                            end
                        end
                    end
                end
            end
        end
    end
    if not bestTriangleID then
        return nil
    end

    -- Move the point off the triangle's edge, so the search and verification see it inside the triangle.
    local towardX, towardY = bestCenterX - bestX, bestCenterY - bestY
    local length = sqrt(towardX * towardX + towardY * towardY)
    if length > 0 then
        local step = min(ENDPOINT_SNAP_INSET, length / 2) / length
        bestX, bestY = bestX + towardX * step, bestY + towardY * step
    end
    return bestTile, bestTriangleID, bestX, bestY
end

-- The A* searches keep a binary min-heap as two parallel arrays, node keys and their scores, plus a size in a local of their own.
-- Slots past the size hold stale entries that are never read. SearchPortalGraph and SearchClusterGraph inline the push in
-- their hottest loops; keep those copies in step with PushFindPathHeap.

--- Push an A* state onto a binary min-heap.
--- @param heap integer[] Node keys in heap order.
--- @param scores number[] Estimated total cost at insertion, in heap order.
--- @param size integer Heap size before the push.
--- @param node integer Node key to insert.
--- @param score number Estimated total cost.
--- @return integer size Heap size after the push.
local function PushFindPathHeap(heap, scores, size, node, score)
    size = size + 1
    local index = size

    while index > 1 do
        local parent = (index - index % 2) / 2
        local parentScore = scores[parent]
        if parentScore <= score then
            break
        end
        heap[index] = heap[parent]
        scores[index] = parentScore
        index = parent
    end
    heap[index] = node
    scores[index] = score
    return size
end

--- Pop the lowest estimated-score node from an A* heap.
--- @param heap integer[] Node keys in heap order.
--- @param scores number[] Estimated total cost at insertion, in heap order.
--- @param size integer Heap size before the pop.
--- @return integer? node Lowest-score node, or nil when empty.
--- @return integer size Heap size after the pop.
local function PopFindPathHeap(heap, scores, size)
    if size == 0 then
        return nil, 0
    end
    local result = heap[1]
    local last = heap[size]
    local lastScore = scores[size]
    size = size - 1

    if size > 0 then
        local index = 1
        while true do
            local left = index * 2
            if left > size then
                break
            end

            local right = left + 1
            local smallest = left
            local smallestScore = scores[left]
            if right <= size then
                local rightScore = scores[right]
                if rightScore < smallestScore then
                    smallest, smallestScore = right, rightScore
                end
            end

            if lastScore <= smallestScore then
                break
            end
            heap[index] = heap[smallest]
            scores[index] = smallestScore
            index = smallest
        end
        heap[index] = last
        scores[index] = lastScore
    end
    return result, size
end

--- A route endpoint inside a leaf, used as a pseudo-node by portal searches.
--- @class LibNavMesh.SearchEndpoint
--- @field worldX number Position on the vertical-on-map axis.
--- @field worldY number Position on the horizontal-on-map axis.
--- @field leafKey integer Leaf containing the endpoint.

--- A leaf triangle as seen by one query, with its portals once they are enumerated.
--- An array rather than named fields: thousands are created per query, and an array part is smaller and faster to read than a hash part.
--- @class LibNavMesh.SearchLeaf
--- @field [1] integer Global cluster index of the leaf.
--- @field [2] boolean Whether uphill movement across the leaf is blocked.
--- @field [3] number Uphill direction along exported X, of no meaningful length; zero unless steep, the only case it is read.
--- @field [4] number Uphill direction along exported Z; zero unless steep.
--- @field [5] integer|false Index of the leaf's first portal in the query's portal list, or false until its portals are enumerated.
--- @field [6] integer Number of portals on the leaf's sides.

--- Per-query state shared by the portal searches of one route.
--- @class LibNavMesh.SearchContext
--- @field mapTiles table<string, LibNavMesh.CompiledTile> Map tiles by tile key ("tileY_tileX").
--- @field tiles table<integer, LibNavMesh.CompiledTile> Map tiles by tile index (tileY * 64 + tileX).
--- @field leaves table<integer, LibNavMesh.SearchLeaf|false> Leaves by leaf key, or false for an absent triangle or a key that names no leaf.
--- @field portalX table<integer, number> Portal midpoint on the vertical-on-map axis, set when a portal or entrance is first seen; not proof of registration.
--- @field portalY table<integer, number> Portal midpoint on the horizontal-on-map axis.
--- @field portalB table<integer, integer> Other leaf key * PORTAL_SIDE_SLOTS + its side, set only for registered portals, so test this, not portalX, for registration; the owner and its side are the portal key.
--- @field portalList integer[] Portal keys of every enumerated leaf, each leaf's portals contiguous.
--- @field portalListSide integer[] Leaf side (1 to 3) holding each portal of portalList.
--- @field portalListCount integer Number of entries in portalList.
--- @field entranceClusterA table<integer, integer> Cluster of the entrance portal's owner leaf, by portal key; set with the midpoint.
--- @field entranceClusterB table<integer, integer|false> Cluster of the leaf across the entrance portal, or false off the map, by portal key.
--- @field endpoints table<integer, LibNavMesh.SearchEndpoint> Route origin and destination by pseudo-node key.
--- @field destination LibNavMesh.WorldPosition Route destination, for progress reports.
--- @field expanded integer Nodes expanded so far by every search of the query.
--- @field sliced boolean Whether to yield periodically.
--- @field reportProgress boolean? Whether yields carry progress data.

--- Return the leaf data for a leaf key, creating it on first use.
--- @param context LibNavMesh.SearchContext Query state.
--- @param leafKey integer Tile index * TILE_TRIANGLE_SLOTS + canonical triangle ID.
--- @return LibNavMesh.SearchLeaf|false leaf Leaf data, or false for an absent triangle or a key that names no leaf.
local function GetSearchLeaf(context, leafKey)
    local leaf = context.leaves[leafKey]
    if leaf ~= nil then
        return leaf
    end

    local triangleID = leafKey % TILE_TRIANGLE_SLOTS
    local tileIndex = (leafKey - triangleID) / TILE_TRIANGLE_SLOTS
    local tile = context.tiles[tileIndex]
    -- The compiler merges only walkable cells, so a merged leaf is never steep and its gradient is never read.
    local code = GetLeafCode(tile, triangleID)
    local steep = false
    local gradientX, gradientZ = 0, 0
    if code ~= TRIANGLE_WALKABLE then
        if not code or code < TRIANGLE_STEEP_BASE then
            context.leaves[leafKey] = false
            return false
        end
        steep = true
        gradientX, gradientZ = DecodeSteepDirection(code)
    end
    local localTriangleID = triangleID % TILE_TRIANGLES_PER_TYPE
    local leafX = localTriangleID % TILE_CELLS_PER_AXIS
    local leafZ = (localTriangleID - leafX) / TILE_CELLS_PER_AXIS
    local clusterX, clusterZ = leafX % CLUSTER_CELLS, leafZ % CLUSTER_CELLS
    leaf = {
        tileIndex * CLUSTERS_PER_TILE + (leafZ - clusterZ) / CLUSTER_CELLS * CLUSTERS_PER_AXIS + (leafX - clusterX) / CLUSTER_CELLS,
        steep,
        gradientX,
        gradientZ,
        false,
        0,
    }
    context.leaves[leafKey] = leaf
    return leaf
end

--- Enumerate the portals on every side of a leaf, across tile seams and resolution changes.
--- The owner of a portal is the smaller leaf, or the one with the lower key when sizes match; the portal is the owner's whole side.
--- A portal is registered on first sight, by setting its midpoint and portalB entry; an entrance seen first by the cluster
--- search already has the same midpoint, but no portalB entry yet.
--- Call at most once per leaf and query, when leaf[5] is false: a second call would append duplicates to the shared portal list.
--- This runs for every leaf a query reaches, so it inlines GetAdaptiveCell, the cache hit of GetSearchLeaf and the portal registration.
--- @param context LibNavMesh.SearchContext Query state.
--- @param leafKey integer Leaf to enumerate.
--- @param leaf LibNavMesh.SearchLeaf Its leaf data; receives the position and number of its portals in the query's portal list.
local function CollectSearchPortals(context, leafKey, leaf)
    local leaves, portalX, portalY, portalB = context.leaves, context.portalX, context.portalY, context.portalB
    local portalList, portalListSide = context.portalList, context.portalListSide
    local firstIndex = context.portalListCount + 1
    local index = firstIndex - 1
    local tiles = context.tiles
    local triangleID = leafKey % TILE_TRIANGLE_SLOTS
    local tileIndex = (leafKey - triangleID) / TILE_TRIANGLE_SLOTS
    local tile = tiles[tileIndex]
    local tileBase = leafKey - triangleID
    local localTriangleID = triangleID % TILE_TRIANGLES_PER_TYPE
    local triangleType = (triangleID - localTriangleID) / TILE_TRIANGLES_PER_TYPE
    local leafX = localTriangleID % TILE_CELLS_PER_AXIS
    local leafZ = (localTriangleID - leafX) / TILE_CELLS_PER_AXIS
    local entries = FIND_PATH_NEIGHBORS[triangleType + 1]

    -- Leaf size, read from the cell map as GetAdaptiveCell does.
    local offset = (leafZ - leafZ % 2) * TILE_GROUPS_PER_AXIS + leafX - leafX % 2
    local low, high = byte(tile.cellMap, offset + 1, offset + 2)
    local level = low + high * 256
    local size = 1
    if level ~= CELL_MAP_EMPTY and level < CELL_MAP_FINE_BASE then
        size = ADAPTIVE_LEVEL_SIZES[level]
    end

    -- A neighbor leaf comes from the query's leaf cache; on a miss, GetSearchLeaf decides whether it exists and caches the answer.
    for side = 1, 3 do
        local entry = entries[side]
        local neighborType, deltaX, deltaZ = entry[1], entry[2], entry[3]
        if deltaX == 0 and deltaZ == 0 then
            local neighborKey = tileBase + (neighborType * TILE_TRIANGLES_PER_TYPE + leafZ * TILE_CELLS_PER_AXIS + leafX)
            local neighborLeaf = leaves[neighborKey]
            if neighborLeaf == nil then
                neighborLeaf = GetSearchLeaf(context, neighborKey)
            end
            if neighborLeaf then
                -- Both triangles share the cell and its size, so the lower key owns the portal.
                local neighborSide = FIND_PATH_FACING_SIDE[neighborType + 1][triangleType + 1]
                local portalKey
                if leafKey < neighborKey then
                    portalKey = leafKey * PORTAL_SIDE_SLOTS + side
                    if not portalB[portalKey] then
                        portalX[portalKey] = tile.originZ + (leafZ * 4 + entry[5] * size) * TILE_GRID_STEP / 2
                        portalY[portalKey] = tile.originX + (leafX * 4 + entry[4] * size) * TILE_GRID_STEP / 2
                        portalB[portalKey] = neighborKey * PORTAL_SIDE_SLOTS + neighborSide
                    end
                else
                    portalKey = neighborKey * PORTAL_SIDE_SLOTS + neighborSide
                    if not portalB[portalKey] then
                        local neighborEntry = FIND_PATH_NEIGHBORS[neighborType + 1][neighborSide]
                        portalX[portalKey] = tile.originZ + (leafZ * 4 + neighborEntry[5] * size) * TILE_GRID_STEP / 2
                        portalY[portalKey] = tile.originX + (leafX * 4 + neighborEntry[4] * size) * TILE_GRID_STEP / 2
                        portalB[portalKey] = leafKey * PORTAL_SIDE_SLOTS + side
                    end
                end
                index = index + 1
                portalList[index] = portalKey
                portalListSide[index] = side
            end
        else
            local horizontal = deltaX ~= 0
            local first = horizontal and leafZ or leafX
            local last = first + size
            local neighborSide = FIND_PATH_EXTERNAL_SIDE[neighborType + 1]
            local neighborEntry = FIND_PATH_NEIGHBORS[neighborType + 1][neighborSide]
            local previousNeighborID
            local segment = first
            while segment < last do
                local nextSegment = segment + 1
                local fineX = horizontal and (leafX + (deltaX > 0 and size or -1)) or segment
                local fineZ = horizontal and segment or (leafZ + (deltaZ > 0 and size or -1))
                local neighborTile, neighborTileIndex = tile, tileIndex --- @type LibNavMesh.CompiledTile?, integer
                if fineX < 0 or fineX >= TILE_CELLS_PER_AXIS or fineZ < 0 or fineZ >= TILE_CELLS_PER_AXIS then
                    -- Increasing grid X is decreasing tileY; increasing grid Z is decreasing tileX.
                    local tileY, tileX = tile.tileY, tile.tileX
                    if triangleType == 0 then
                        tileY, fineX = tileY - 1, 0
                    elseif triangleType == 2 then
                        tileY, fineX = tileY + 1, TILE_LAST_CELL
                    elseif triangleType == 1 then
                        tileX, fineZ = tileX - 1, 0
                    else
                        tileX, fineZ = tileX + 1, TILE_LAST_CELL
                    end
                    neighborTileIndex = tileY * WORLD_TILES_PER_AXIS + tileX
                    neighborTile = tileY >= 0 and tileY < WORLD_TILES_PER_AXIS and tileX >= 0 and tileX < WORLD_TILES_PER_AXIS and tiles[neighborTileIndex] or nil
                end

                if neighborTile then
                    -- Neighbor leaf origin and size, read from the cell map as GetAdaptiveCell does.
                    -- A fine cell inside a merged leaf resolves to the leaf's origin, which names the leaf.
                    offset = (fineZ - fineZ % 2) * TILE_GROUPS_PER_AXIS + fineX - fineX % 2
                    low, high = byte(neighborTile.cellMap, offset + 1, offset + 2)
                    level = low + high * 256
                    local neighborX, neighborZ, neighborSize = fineX, fineZ, 1
                    if level ~= CELL_MAP_EMPTY and level < CELL_MAP_FINE_BASE then
                        local aligned = ADAPTIVE_LEVEL_ALIGNED[level]
                        neighborX, neighborZ, neighborSize = aligned[fineX], aligned[fineZ], ADAPTIVE_LEVEL_SIZES[level]
                    end
                    local neighborID = neighborType * TILE_TRIANGLES_PER_TYPE + neighborZ * TILE_CELLS_PER_AXIS + neighborX
                    local neighborKey = neighborTileIndex * TILE_TRIANGLE_SLOTS + neighborID
                    nextSegment = (horizontal and neighborZ or neighborX) + neighborSize
                    if nextSegment > last then
                        nextSegment = last
                    end
                    if neighborID ~= previousNeighborID then
                        local neighborLeaf = leaves[neighborKey]
                        if neighborLeaf == nil then
                            neighborLeaf = GetSearchLeaf(context, neighborKey)
                        end
                        if neighborLeaf then
                            -- The smaller leaf owns the portal; the lower key breaks a tie.
                            local portalKey
                            if size < neighborSize or (size == neighborSize and leafKey < neighborKey) then
                                portalKey = leafKey * PORTAL_SIDE_SLOTS + side
                                if not portalB[portalKey] then
                                    portalX[portalKey] = tile.originZ + (leafZ * 4 + entry[5] * size) * TILE_GRID_STEP / 2
                                    portalY[portalKey] = tile.originX + (leafX * 4 + entry[4] * size) * TILE_GRID_STEP / 2
                                    portalB[portalKey] = neighborKey * PORTAL_SIDE_SLOTS + neighborSide
                                end
                            else
                                portalKey = neighborKey * PORTAL_SIDE_SLOTS + neighborSide
                                if not portalB[portalKey] then
                                    portalX[portalKey] = neighborTile.originZ + (neighborZ * 4 + neighborEntry[5] * neighborSize) * TILE_GRID_STEP / 2
                                    portalY[portalKey] = neighborTile.originX + (neighborX * 4 + neighborEntry[4] * neighborSize) * TILE_GRID_STEP / 2
                                    portalB[portalKey] = leafKey * PORTAL_SIDE_SLOTS + side
                                end
                            end
                            index = index + 1
                            portalList[index] = portalKey
                            portalListSide[index] = side
                        end
                    end
                    previousNeighborID = neighborID
                end
                segment = nextSegment
            end
        end
    end
    context.portalListCount = index
    leaf[5], leaf[6] = firstIndex, index - firstIndex + 1
end

--- Make sure a portal known only by its key is registered with the query.
--- @param context LibNavMesh.SearchContext Query state.
--- @param portalKey integer Portal key: owner leaf key * 4 + owner side.
--- @return boolean known Whether the portal exists in the loaded terrain.
local function EnsureSearchPortal(context, portalKey)
    if context.portalB[portalKey] then
        return true
    end
    local side = portalKey % PORTAL_SIDE_SLOTS
    local ownerKey = (portalKey - side) / PORTAL_SIDE_SLOTS
    local triangleID = ownerKey % TILE_TRIANGLE_SLOTS
    if not context.tiles[(ownerKey - triangleID) / TILE_TRIANGLE_SLOTS] then
        return false
    end
    local owner = GetSearchLeaf(context, ownerKey)
    if owner and not owner[5] then
        CollectSearchPortals(context, ownerKey, owner)
    end
    return context.portalB[portalKey] ~= nil
end

--- Return the midpoint and both clusters of a portal from its key alone, without enumerating leaves.
--- @param context LibNavMesh.SearchContext Query state.
--- @param portalKey integer Portal key: owner leaf key * 4 + owner side.
--- @return number? worldX Midpoint on the vertical-on-map axis, or nil if the owner's tile is not loaded.
--- @return number? worldY Midpoint on the horizontal-on-map axis.
--- @return integer? clusterA Cluster of the owner leaf.
--- @return integer? clusterB Cluster of the leaf across the owner's side, or nil if its tile is not loaded.
local function GetEntranceInfo(context, portalKey)
    local cachedClusterA = context.entranceClusterA[portalKey]
    if cachedClusterA then
        return context.portalX[portalKey], context.portalY[portalKey], cachedClusterA, context.entranceClusterB[portalKey] or nil
    end

    local tiles = context.tiles
    local side = portalKey % PORTAL_SIDE_SLOTS
    local ownerKey = (portalKey - side) / PORTAL_SIDE_SLOTS
    local triangleID = ownerKey % TILE_TRIANGLE_SLOTS
    local tileIndex = (ownerKey - triangleID) / TILE_TRIANGLE_SLOTS
    local tile = tiles[tileIndex]
    if not tile then
        return nil
    end
    local localTriangleID = triangleID % TILE_TRIANGLES_PER_TYPE
    local triangleType = (triangleID - localTriangleID) / TILE_TRIANGLES_PER_TYPE
    local leafX = localTriangleID % TILE_CELLS_PER_AXIS
    local leafZ = (localTriangleID - leafX) / TILE_CELLS_PER_AXIS
    local _, _, _, size = GetAdaptiveCell(tile, leafX, leafZ)
    local entry = FIND_PATH_NEIGHBORS[triangleType + 1][side]
    local worldX = tile.originZ + (leafZ * 4 + entry[5] * size) * TILE_GRID_STEP / 2
    local worldY = tile.originX + (leafX * 4 + entry[4] * size) * TILE_GRID_STEP / 2
    local clusterA = tileIndex * CLUSTERS_PER_TILE + (leafZ - leafZ % CLUSTER_CELLS) / CLUSTER_CELLS * CLUSTERS_PER_AXIS
        + (leafX - leafX % CLUSTER_CELLS) / CLUSTER_CELLS

    -- The owner's side is wholly covered by one neighbor leaf, so any fine cell across it identifies that leaf.
    local clusterB = clusterA --- @type integer?
    local deltaX, deltaZ = entry[2], entry[3]
    if deltaX ~= 0 or deltaZ ~= 0 then
        local fineX = deltaX > 0 and leafX + size or deltaX < 0 and leafX - 1 or leafX
        local fineZ = deltaZ > 0 and leafZ + size or deltaZ < 0 and leafZ - 1 or leafZ
        local neighborTileIndex = tileIndex --- @type integer?
        if fineX < 0 or fineX >= TILE_CELLS_PER_AXIS or fineZ < 0 or fineZ >= TILE_CELLS_PER_AXIS then
            local tileY, tileX = tile.tileY, tile.tileX
            if fineX >= TILE_CELLS_PER_AXIS then
                tileY, fineX = tileY - 1, 0
            elseif fineX < 0 then
                tileY, fineX = tileY + 1, TILE_LAST_CELL
            elseif fineZ >= TILE_CELLS_PER_AXIS then
                tileX, fineZ = tileX - 1, 0
            else
                tileX, fineZ = tileX + 1, TILE_LAST_CELL
            end
            neighborTileIndex = tileY * WORLD_TILES_PER_AXIS + tileX
            if tileY < 0 or tileY >= WORLD_TILES_PER_AXIS or tileX < 0 or tileX >= WORLD_TILES_PER_AXIS then
                neighborTileIndex = nil
            end
        end
        local neighborTile = neighborTileIndex and tiles[neighborTileIndex]
        if neighborTile then
            local _, neighborX, neighborZ = GetAdaptiveCell(neighborTile, fineX, fineZ)
            clusterB = neighborTileIndex * CLUSTERS_PER_TILE + (neighborZ - neighborZ % CLUSTER_CELLS) / CLUSTER_CELLS * CLUSTERS_PER_AXIS
                + (neighborX - neighborX % CLUSTER_CELLS) / CLUSTER_CELLS
        else
            clusterB = nil
        end
    end
    -- The same expression as the portal search's, so a portal registered either way has one midpoint.
    context.portalX[portalKey], context.portalY[portalKey] = worldX, worldY
    context.entranceClusterA[portalKey], context.entranceClusterB[portalKey] = clusterA, clusterB or false
    return worldX, worldY, clusterA, clusterB
end

--- Search the portal graph, optionally restricted to one cluster.
--- A forward search follows walking direction from the source; a reverse search finds what can walk to the source.
--- Moving inside a leaf between two portals, or between a portal and an endpoint, is one straight segment checked against
--- the leaf's uphill rule. Two portals on the same leaf side are never joined, since that segment would run along the boundary.
--- @param context LibNavMesh.SearchContext Query state.
--- @param cluster integer? Cluster the search may not leave, or nil for the whole map.
--- @param reverse boolean Whether to search incoming moves.
--- @param source integer Source node: a portal key or an endpoint pseudo-node key.
--- @param target integer? Node at which to stop, or nil to search the whole cluster.
--- @return table<integer, number> distance Cost of every reached node, negated once the node is expanded; a search without a target expands every node it reaches.
--- @return table<integer, integer> parent Previous node of every reached node.
local function SearchPortalGraph(context, cluster, reverse, source, target)
    local portalX, portalY = context.portalX, context.portalY
    local portalB, portalList, portalListSide = context.portalB, context.portalList, context.portalListSide
    local endpoints = context.endpoints
    local targetEndpoint = target and endpoints[target]
    local targetX, targetY
    if target then
        targetX = targetEndpoint and targetEndpoint.worldX or portalX[target]
        targetY = targetEndpoint and targetEndpoint.worldY or portalY[target]
    end

    -- An expanded node's cost is stored negated, which marks it closed without a table of its own: costs are never negative,
    -- so `cost < known` already rejects a closed node. A cost of zero closes to -0, which only the pop below tells apart.
    local distance, parent = { [source] = 0 }, {}
    local heap, scores = {}, {} --- @type integer[], number[]
    local heapSize = PushFindPathHeap(heap, scores, 0, source, 0)

    -- Reused per expanded node: the current node, its position and cost.
    local current, currentX, currentY, currentCost
    -- Relax one node; the portal loop below inlines this.
    local function Relax(node, nodeX, nodeY, stepCost)
        local cost = currentCost + stepCost
        local known = distance[node]
        if not known or cost < known then
            distance[node], parent[node] = cost, current
            local score = cost
            if targetX then
                local deltaX, deltaY = targetX - nodeX, targetY - nodeY
                score = cost + sqrt(deltaX * deltaX + deltaY * deltaY)
            end
            heapSize = PushFindPathHeap(heap, scores, heapSize, node, score)
        end
    end

    -- Expand the node through one of its leaves; enteredSide is the leaf side holding the node, or 0 for an endpoint.
    local function ExpandThroughLeaf(leafKey, enteredSide)
        local leaf = GetSearchLeaf(context, leafKey)
        if not leaf or (cluster and leaf[1] ~= cluster) then
            return
        end
        local first = leaf[5]
        if not first then
            CollectSearchPortals(context, leafKey, leaf)
            first = leaf[5] --[[@as integer]]
        end

        local steep, gradientX, gradientZ = leaf[2], leaf[3], leaf[4]
        for index = first, first + leaf[6] - 1 do
            local node = portalList[index]
            local known = distance[node]
            if portalListSide[index] ~= enteredSide and not (known and known < 0) then
                local nodeX, nodeY = portalX[node], portalY[node]
                local deltaX, deltaY = nodeX - currentX, nodeY - currentY
                local uphill = gradientX * deltaY + gradientZ * deltaX
                if not steep or (reverse and uphill >= 0 or not reverse and uphill <= 0) then
                    local cost = currentCost + sqrt(deltaX * deltaX + deltaY * deltaY)
                    if not known or cost < known then
                        distance[node], parent[node] = cost, current
                        local score = cost
                        if targetX then
                            local remainingX, remainingY = targetX - nodeX, targetY - nodeY
                            score = cost + sqrt(remainingX * remainingX + remainingY * remainingY)
                        end

                        -- Push onto the heap, as PushFindPathHeap does: sift up from the new last slot.
                        heapSize = heapSize + 1
                        local slot = heapSize
                        while slot > 1 do
                            local up = (slot - slot % 2) / 2
                            local upScore = scores[up]
                            if upScore <= score then
                                break
                            end
                            heap[slot] = heap[up]
                            scores[slot] = upScore
                            slot = up
                        end
                        heap[slot] = node
                        scores[slot] = score
                    end
                end
            end
        end
        if targetEndpoint and targetEndpoint.leafKey == leafKey then
            local deltaX, deltaY = targetX - currentX, targetY - currentY
            local uphill = gradientX * deltaY + gradientZ * deltaX
            if not steep or (reverse and uphill >= 0 or not reverse and uphill <= 0) then
                Relax(target, targetX, targetY, sqrt(deltaX * deltaX + deltaY * deltaY))
            end
        end
    end

    while true do
        current, heapSize = PopFindPathHeap(heap, scores, heapSize)
        if current == nil or current == target then
            break
        end
        -- A stale heap entry finds its node closed; 1 / -0 is negative.
        local cost = distance[current]
        if cost > 0 or (cost == 0 and 1 / cost > 0) then
            distance[current] = -cost
            currentCost = cost
            context.expanded = context.expanded + 1
            local endpoint = endpoints[current]
            if endpoint then
                currentX, currentY = endpoint.worldX, endpoint.worldY
            else
                currentX, currentY = portalX[current], portalY[current]
            end

            if context.sliced and context.expanded % FIND_PATH_YIELD_INTERVAL == 0 then
                if context.reportProgress then
                    local destination = context.destination
                    local deltaX, deltaY = destination.worldX - currentX, destination.worldY - currentY
                    coyield(context.expanded, sqrt(deltaX * deltaX + deltaY * deltaY))
                else
                    coyield()
                end
            end

            if endpoint then
                ExpandThroughLeaf(endpoint.leafKey, 0)
            else
                -- The portal key names the owner and its side; portalB names the other leaf and its side the same way.
                local side = current % PORTAL_SIDE_SLOTS
                ExpandThroughLeaf((current - side) / PORTAL_SIDE_SLOTS, side)
                local other = portalB[current]
                side = other % PORTAL_SIDE_SLOTS
                ExpandThroughLeaf((other - side) / PORTAL_SIDE_SLOTS, side)
            end
        end
    end
    return distance, parent
end

--- Read a little-endian unsigned 16-bit integer.
--- @param data string Packed bytes.
--- @param offset integer Zero-based byte offset.
--- @return integer value Decoded value.
local function ReadUInt16(data, offset)
    local low, high = byte(data, offset + 1, offset + 2)
    return low + high * 256
end

--- Read a little-endian unsigned 32-bit integer.
--- @param data string Packed bytes.
--- @param offset integer Zero-based byte offset.
--- @return integer value Decoded value.
local function ReadUInt32(data, offset)
    local byte1, byte2, byte3, byte4 = byte(data, offset + 1, offset + 4)
    return byte1 + byte2 * 256 + byte3 * 65536 + byte4 * 16777216
end

--- Combine two hub masks.
--- @param left integer Mask of up to CLUSTER_HUB_BITS bits.
--- @param right integer Mask of up to CLUSTER_HUB_BITS bits.
--- @return integer union Bits set in either mask.
local function UnionHubMasks(left, right)
    local union, value = 0, 1
    for _ = 1, CLUSTER_HUB_BITS do
        local leftBit, rightBit = left % 2, right % 2
        if leftBit == 1 or rightBit == 1 then
            union = union + value
        end
        left, right, value = (left - leftBit) / 2, (right - rightBit) / 2, value * 2
    end
    return union
end

--- Report whether two hub masks share a bit.
--- @param left integer Mask of up to CLUSTER_HUB_BITS bits.
--- @param right integer Mask of up to CLUSTER_HUB_BITS bits.
--- @return boolean shared Whether some bit is set in both masks.
local function HubMasksIntersect(left, right)
    while left > 0 and right > 0 do
        local leftBit, rightBit = left % 2, right % 2
        if leftBit == 1 and rightBit == 1 then
            return true
        end
        left, right = (left - leftBit) / 2, (right - rightBit) / 2
    end
    return false
end

--- Decoded entrances of one cluster of a compiled tile.
--- @class LibNavMesh.ClusterBlock
--- @field data string Packed cluster graph of the tile.
--- @field keys integer[] Entrance portal keys.
--- @field indexOf table<integer, integer> Entrance index by portal key.
--- @field rows integer[] Zero-based byte offset of each entrance's edge list.
--- @field maskOffset integer Zero-based byte offset of the entrances' hub mask pairs.
--- @field inHub boolean[]? Whether each entrance belongs to a hub, decoded on first use.

-- Decoded cluster graph blocks by tile and local cluster index.
local clusterBlockCache = setmetatable({}, { __mode = "k" }) --- @type table<LibNavMesh.CompiledTile, table<integer, LibNavMesh.ClusterBlock>>

--- Return the decoded entrance list of a cluster, or nil if its tile has no cluster graph.
--- @param tiles table<integer, LibNavMesh.CompiledTile> Map tiles by tile index.
--- @param cluster integer Global cluster index.
--- @return LibNavMesh.ClusterBlock? block Decoded entrances.
local function GetClusterBlock(tiles, cluster)
    local localCluster = cluster % CLUSTERS_PER_TILE
    local tile = tiles[(cluster - localCluster) / CLUSTERS_PER_TILE]
    local data = tile and tile.clusterGraph
    if not data then
        return nil
    end
    local tileBlocks = clusterBlockCache[tile]
    if not tileBlocks then
        tileBlocks = {}
        clusterBlockCache[tile] = tileBlocks
    end
    local block = tileBlocks[localCluster]
    if not block then
        -- Decoded inline: blocks are decoded on first use during the search, so call overhead per field adds up.
        -- The graph starts with a uint32 offset per cluster; a block holds its entrance count (uint16), the entrance keys
        -- (uint32 each), the hub mask pairs (two uint16 each), then each entrance's edge count (uint16) and edges.
        local byte1, byte2, byte3, byte4 = byte(data, localCluster * 4 + 1, localCluster * 4 + 4)
        local offset = byte1 + byte2 * 256 + byte3 * 65536 + byte4 * 16777216
        local low, high = byte(data, offset + 1, offset + 2)
        local count = low + high * 256
        offset = offset + 2
        local keys, indexOf, rows = {}, {}, {}
        for index = 1, count do
            byte1, byte2, byte3, byte4 = byte(data, offset + 1, offset + 4)
            local key = byte1 + byte2 * 256 + byte3 * 65536 + byte4 * 16777216
            keys[index], indexOf[key] = key, index
            offset = offset + 4
        end
        local maskOffset = offset
        offset = offset + count * 4
        for index = 1, count do
            rows[index] = offset
            low, high = byte(data, offset + 1, offset + 2)
            offset = offset + 2 + (low + high * 256) * CLUSTER_EDGE_BYTES
        end
        block = { data = data, keys = keys, indexOf = indexOf, rows = rows, maskOffset = maskOffset }
        tileBlocks[localCluster] = block
    end
    return block
end

--- Return the hub masks of one entrance of a cluster block.
--- @param block LibNavMesh.ClusterBlock Decoded cluster block.
--- @param index integer Entrance index in the block.
--- @return integer reaches Mask of the hubs the entrance can walk to.
--- @return integer reachedBy Mask of the hubs that can walk to the entrance.
local function GetClusterBlockHubMasks(block, index)
    local offset = block.maskOffset + (index - 1) * 4
    return ReadUInt16(block.data, offset), ReadUInt16(block.data, offset + 2)
end

--- Return whether each entrance of a cluster block belongs to a hub, decoding the flags on first use.
--- @param block LibNavMesh.ClusterBlock Decoded cluster block.
--- @return boolean[] inHub Hub membership by entrance index.
local function GetClusterBlockInHub(block)
    local inHub = block.inHub
    if not inHub then
        inHub = {}
        for index = 1, #block.keys do
            -- An entrance that reaches a hub and is reached from it belongs to that hub.
            inHub[index] = HubMasksIntersect(GetClusterBlockHubMasks(block, index))
        end
        block.inHub = inHub
    end
    return inHub
end

--- Find the sequence of cluster entrances from the origin to the destination over the precomputed cluster graph.
--- @param context LibNavMesh.SearchContext Query state.
--- @param originCluster integer Cluster containing the origin.
--- @param destinationCluster integer Cluster containing the destination.
--- @param fromOrigin table<integer, number> Negated costs from the origin to nodes of its cluster, as SearchPortalGraph leaves them.
--- @param toDestination table<integer, number> Negated costs from nodes of the destination's cluster to the destination.
--- @param avoidHubs boolean Whether to skip hub entrances, which no route can use when no hub links the endpoints.
--- @return integer[]? hops Nodes from the origin to the destination, or nil if the cluster graph has no route.
--- @return integer[]? hopClusters Cluster in which each hop is walked, indexed by the hop's end.
local function SearchClusterGraph(context, originCluster, destinationCluster, fromOrigin, toDestination, avoidHubs)
    local tiles, destination = context.tiles, context.destination
    local destinationX, destinationY = destination.worldX, destination.worldY
    local portalX, portalY = context.portalX, context.portalY
    local entranceClusterA, entranceClusterB = context.entranceClusterA, context.entranceClusterB
    -- An expanded node's cost is stored negated, which marks it closed, as in SearchPortalGraph.
    local distance, parent, parentCluster = { [FIND_PATH_ORIGIN] = 0 }, {}, {}
    local blocks = {} --- @type table<integer, LibNavMesh.ClusterBlock|false> Blocks by cluster, or false without a cluster graph.
    local heap, scores = {}, {} --- @type integer[], number[]
    local heapSize = PushFindPathHeap(heap, scores, 0, FIND_PATH_ORIGIN, 0)

    local current
    -- Relax one node; the edge loop below inlines this for intra-cluster edges.
    local function Relax(node, cost, cluster)
        local known = distance[node]
        if known and cost >= known then
            return
        end
        local nodeX, nodeY
        if node == FIND_PATH_DESTINATION then
            nodeX, nodeY = destination.worldX, destination.worldY
        else
            nodeX, nodeY = GetEntranceInfo(context, node)
            if not nodeX then
                return
            end
        end
        distance[node], parent[node], parentCluster[node] = cost, current, cluster
        local deltaX, deltaY = destination.worldX - nodeX, destination.worldY - nodeY
        heapSize = PushFindPathHeap(heap, scores, heapSize, node, cost + sqrt(deltaX * deltaX + deltaY * deltaY))
    end

    while true do
        current, heapSize = PopFindPathHeap(heap, scores, heapSize)
        if current == nil or current == FIND_PATH_DESTINATION then
            break
        end
        -- A stale heap entry finds its node closed; 1 / -0 is negative.
        local currentCost = distance[current]
        if currentCost > 0 or (currentCost == 0 and 1 / currentCost > 0) then
            distance[current] = -currentCost
            context.expanded = context.expanded + 1
            if context.sliced and context.expanded % FIND_PATH_YIELD_INTERVAL == 0 then
                if context.reportProgress then
                    local endpoint = context.endpoints[current]
                    local currentX, currentY
                    if endpoint then
                        currentX, currentY = endpoint.worldX, endpoint.worldY
                    else
                        currentX, currentY = GetEntranceInfo(context, current)
                    end
                    local deltaX, deltaY = destination.worldX - currentX, destination.worldY - currentY
                    coyield(context.expanded, sqrt(deltaX * deltaX + deltaY * deltaY))
                else
                    coyield()
                end
            end

            if current == FIND_PATH_ORIGIN then
                local block = GetClusterBlock(tiles, originCluster)
                if block then
                    local inHub = avoidHubs and GetClusterBlockInHub(block)
                    for index = 1, #block.keys do
                        local cost = fromOrigin[block.keys[index]]
                        if cost and not (inHub and inHub[index]) then
                            Relax(block.keys[index], -cost, originCluster)
                        end
                    end
                end
                if originCluster == destinationCluster then
                    -- A route that stays in the cluster passes some portal reached from both endpoints.
                    for node, cost in pairs(fromOrigin) do
                        local remaining = toDestination[node]
                        if remaining then
                            Relax(FIND_PATH_DESTINATION, -cost - remaining, originCluster)
                        end
                    end
                end
            else
                -- Every expanded entrance was relaxed first, which cached its clusters.
                -- An entrance borders two clusters: follow its edges in each, skipping a cluster that is missing or repeated.
                local clusterA, clusterB = entranceClusterA[current], entranceClusterB[current]
                for which = 1, 2 do
                    local cluster = which == 1 and clusterA or clusterB
                    local block = nil --- @type LibNavMesh.ClusterBlock|false|nil
                    if cluster and (which == 1 or cluster ~= clusterA) then
                        block = blocks[cluster]
                        if block == nil then
                            block = GetClusterBlock(tiles, cluster) or false
                            blocks[cluster] = block
                        end
                    end
                    local index = block and block.indexOf[current]
                    if block and index then
                        local data, keys = block.data, block.keys
                        local inHub = avoidHubs and GetClusterBlockInHub(block)
                        local offset = block.rows[index]
                        local countLow, countHigh = byte(data, offset + 1, offset + 2)
                        for edgeOffset = offset + 2, offset + (countLow + countHigh * 256) * CLUSTER_EDGE_BYTES - 1, CLUSTER_EDGE_BYTES do
                            -- The low 9 bits are the target index and the high 15 bits the cost.
                            local low, middle, high = byte(data, edgeOffset + 1, edgeOffset + 3)
                            local middleBit = middle % 2
                            local target = low + middleBit * 256 + 1
                            local node = keys[target]
                            local known = distance[node]
                            if not (known and known < 0) and not (inHub and inHub[target]) then
                                local cost = currentCost + ((middle - middleBit) / 2 + high * 128) * CLUSTER_COST_SCALE
                                if not known or cost < known then
                                    -- A portal search may have set the midpoint without the clusters, which the expansion needs.
                                    local nodeX, nodeY --- @type number?, number?
                                    if entranceClusterA[node] then
                                        nodeX, nodeY = portalX[node], portalY[node]
                                    else
                                        nodeX, nodeY = GetEntranceInfo(context, node)
                                    end
                                    if nodeX then
                                        distance[node], parent[node], parentCluster[node] = cost, current, cluster
                                        local deltaX, deltaY = destinationX - nodeX, destinationY - nodeY
                                        local score = cost + sqrt(deltaX * deltaX + deltaY * deltaY)

                                        -- Push onto the heap, as PushFindPathHeap does: sift up from the new last slot.
                                        heapSize = heapSize + 1
                                        local slot = heapSize
                                        while slot > 1 do
                                            local up = (slot - slot % 2) / 2
                                            local upScore = scores[up]
                                            if upScore <= score then
                                                break
                                            end
                                            heap[slot] = heap[up]
                                            scores[slot] = upScore
                                            slot = up
                                        end
                                        heap[slot] = node
                                        scores[slot] = score
                                    end
                                end
                            end
                        end
                    end
                    if cluster == destinationCluster and toDestination[current] then
                        Relax(FIND_PATH_DESTINATION, currentCost - toDestination[current], cluster)
                    end
                end
            end
        end
    end

    if current ~= FIND_PATH_DESTINATION then
        return nil
    end
    local hops = {}
    local node = FIND_PATH_DESTINATION
    while node do
        hops[#hops + 1] = node
        node = parent[node]
    end
    -- Reverse into origin-to-destination order.
    local count = #hops
    for index = 1, floor(count / 2) do
        hops[index], hops[count - index + 1] = hops[count - index + 1], hops[index]
    end
    return hops, parentCluster
end

--- Return the registered tile containing a world position, looked up by tile index without building a string key.
--- @param tiles table<integer, LibNavMesh.CompiledTile> Map tiles by tile index (tileY * 64 + tileX).
--- @param worldX number Position on the vertical-on-map axis.
--- @param worldY number Position on the horizontal-on-map axis.
--- @return LibNavMesh.CompiledTile? tile Tile containing the position, or nil if none is registered.
local function GetTileAtWorldPosition(tiles, worldX, worldY)
    local tileY, tileX = WORLD_TILE_CENTER - worldY / TILE_SIZE, WORLD_TILE_CENTER - worldX / TILE_SIZE
    tileY, tileX = tileY - tileY % 1, tileX - tileX % 1 -- floor without a C call
    if tileY < 0 or tileY >= WORLD_TILES_PER_AXIS or tileX < 0 or tileX >= WORLD_TILES_PER_AXIS then
        return nil
    end
    return tiles[tileY * WORLD_TILES_PER_AXIS + tileX]
end

--- Test whether walking a straight segment stays on present terrain and never climbs a steep triangle.
--- The walk visits each leaf the segment crosses and splits it at the leaf's diagonals, so the cost follows the mesh resolution.
--- @param context LibNavMesh.SearchContext Query state, whose leaves cache the triangles checked.
--- @param startX number Segment start on the vertical-on-map axis.
--- @param startY number Segment start on the horizontal-on-map axis.
--- @param endX number Segment end on the vertical-on-map axis.
--- @param endY number Segment end on the horizontal-on-map axis.
--- @return boolean walkable Whether the whole segment is allowed.
local function IsSegmentInteriorWalkable(context, startX, startY, endX, endY)
    local tiles, leaves = context.tiles, context.leaves
    local deltaX, deltaY = endX - startX, endY - startY
    local length = sqrt(deltaX * deltaX + deltaY * deltaY)
    if length < PATH_SMOOTH_PROBE_STEP then
        return true
    end

    local probeStep = PATH_SMOOTH_PROBE_STEP / length
    local crossingTolerance = PATH_SMOOTH_CROSSING_TOLERANCE / length
    local tile --- @type LibNavMesh.CompiledTile?
    local tileBase, cellMap -- Leaf key base and cell map of the current tile.
    local progress = 0
    -- Hot loop: math functions are replaced by comparisons and VM arithmetic, since each C call costs several table reads.
    -- A segment ending on a leaf boundary must not be checked against the leaf beyond it, which rounding can leave a vanishing piece of.
    while progress < 1 - crossingTolerance do
        local probe = progress + probeStep
        if probe > 1 then
            probe = 1
        end
        local worldX, worldY = startX + probe * deltaX, startY + probe * deltaY
        local gridX, gridZ
        if tile then
            gridX, gridZ = (worldY - tile.originX) / TILE_GRID_STEP, (worldX - tile.originZ) / TILE_GRID_STEP
        end
        if not tile or gridX < 0 or gridX >= TILE_GRID_LAST or gridZ < 0 or gridZ >= TILE_GRID_LAST then
            tile = GetTileAtWorldPosition(tiles, worldX, worldY)
            if not tile then
                -- Off the loaded tiles; allowed only for a vanishing remainder at the segment's end.
                return (1 - progress) * length < PATH_SMOOTH_EDGE_TOLERANCE
            end
            gridX, gridZ = (worldY - tile.originX) / TILE_GRID_STEP, (worldX - tile.originZ) / TILE_GRID_STEP
            local last = TILE_GRID_LAST

            -- A probe in the gap past a tile's edge belongs to the tile the segment is heading into, not the one behind it.
            local neighborY, neighborX = tile.tileY, tile.tileX
            if gridX >= last and deltaY > 0 then
                neighborY = neighborY - 1
            elseif gridX < 0 and deltaY < 0 then
                neighborY = neighborY + 1
            end
            if gridZ >= last and deltaX > 0 then
                neighborX = neighborX - 1
            elseif gridZ < 0 and deltaX < 0 then
                neighborX = neighborX + 1
            end
            local neighbor = (neighborY ~= tile.tileY or neighborX ~= tile.tileX)
                and neighborY >= 0 and neighborY < WORLD_TILES_PER_AXIS and neighborX >= 0 and neighborX < WORLD_TILES_PER_AXIS
                and tiles[neighborY * WORLD_TILES_PER_AXIS + neighborX]
            if neighbor then
                tile = neighbor
                gridX, gridZ = (worldY - tile.originX) / TILE_GRID_STEP, (worldX - tile.originZ) / TILE_GRID_STEP
            end

            -- Neighboring tile grids leave a hair-wide gap at seams, which only touches the seam: resume where the segment enters this grid.
            local gridDeltaX, gridDeltaZ = deltaY / TILE_GRID_STEP, deltaX / TILE_GRID_STEP
            -- Seam handling runs once per tile entered, so it keeps the clearer math functions.
            local enter = progress
            if gridX < 0 and gridDeltaX > 0 then
                enter = max(enter, probe - gridX / gridDeltaX)
            elseif gridX >= last and gridDeltaX < 0 then
                enter = max(enter, probe + (last - gridX) / gridDeltaX)
            end
            if gridZ < 0 and gridDeltaZ > 0 then
                enter = max(enter, probe - gridZ / gridDeltaZ)
            elseif gridZ >= last and gridDeltaZ < 0 then
                enter = max(enter, probe + (last - gridZ) / gridDeltaZ)
            end
            if enter > progress and (min(enter, 1) - progress) * length <= PATH_SMOOTH_SEAM_TOLERANCE * TILE_GRID_STEP then
                if enter >= 1 - crossingTolerance then
                    return true
                end
                progress = enter
                probe = min(1, progress + probeStep)
                worldX, worldY = startX + probe * deltaX, startY + probe * deltaY
                gridX, gridZ = (worldY - tile.originX) / TILE_GRID_STEP, (worldX - tile.originZ) / TILE_GRID_STEP
            end

            -- Seam points can fall a hair outside the tile that owns them, so clamp tiny overshoots.
            if gridX < 0 and gridX > -PATH_SMOOTH_SEAM_TOLERANCE then
                gridX = 0
            elseif gridX >= TILE_GRID_LAST and gridX < TILE_GRID_LAST + PATH_SMOOTH_SEAM_TOLERANCE then
                gridX = TILE_GRID_LAST - PATH_SMOOTH_TIE_TOLERANCE
            end
            if gridZ < 0 and gridZ > -PATH_SMOOTH_SEAM_TOLERANCE then
                gridZ = 0
            elseif gridZ >= TILE_GRID_LAST and gridZ < TILE_GRID_LAST + PATH_SMOOTH_SEAM_TOLERANCE then
                gridZ = TILE_GRID_LAST - PATH_SMOOTH_TIE_TOLERANCE
            end
            if gridX < 0 or gridX >= TILE_GRID_LAST or gridZ < 0 or gridZ >= TILE_GRID_LAST then
                return false
            end
            tileBase = (tile.tileY * WORLD_TILES_PER_AXIS + tile.tileX) * TILE_TRIANGLE_SLOTS
            cellMap = tile.cellMap
        end

        -- The leaf containing the probe, as GetAdaptiveCell finds it; gridX and gridZ are below TILE_GRID_LAST here.
        local leafX, leafZ = (gridX - gridX % 2) / 2, (gridZ - gridZ % 2) / 2
        local size = 1
        local offset = (leafZ - leafZ % 2) * TILE_GROUPS_PER_AXIS + leafX - leafX % 2
        local low, high = byte(cellMap, offset + 1, offset + 2)
        local level = low + high * 256
        if level ~= CELL_MAP_EMPTY and level < CELL_MAP_FINE_BASE then
            size = ADAPTIVE_LEVEL_SIZES[level]
            local aligned = ADAPTIVE_LEVEL_ALIGNED[level]
            leafX, leafZ = aligned[leafX], aligned[leafZ]
        end
        local gridDeltaX, gridDeltaZ = deltaY / TILE_GRID_STEP, deltaX / TILE_GRID_STEP
        -- Segment fraction from the probe to where the segment leaves the leaf, or to its end; the piece is at least one probe step long,
        -- so the walk always advances.
        local leafGridX, leafGridZ = leafX * 2, leafZ * 2
        local exit = 1 - probe
        if gridDeltaX > 0 then
            local leafExit = (leafGridX + size * 2 - gridX) / gridDeltaX
            if leafExit < exit then
                exit = leafExit
            end
        elseif gridDeltaX < 0 then
            local leafExit = (leafGridX - gridX) / gridDeltaX
            if leafExit < exit then
                exit = leafExit
            end
        end
        if gridDeltaZ > 0 then
            local leafExit = (leafGridZ + size * 2 - gridZ) / gridDeltaZ
            if leafExit < exit then
                exit = leafExit
            end
        elseif gridDeltaZ < 0 then
            local leafExit = (leafGridZ - gridZ) / gridDeltaZ
            if leafExit < exit then
                exit = leafExit
            end
        end
        local pieceEnd = probe + (exit > probeStep and exit or probeStep)
        if pieceEnd > 1 then
            pieceEnd = 1
        end

        -- Leaf-local offsets from the center; both diagonals of the leaf split it into its four triangles.
        local offsetX, offsetZ = (gridX - leafGridX) / size - 1, (gridZ - leafGridZ) / size - 1
        local slopeX, slopeZ = gridDeltaX / size, gridDeltaZ / size
        -- A crossing at either end of the piece only touches a diagonal, such as a segment ending on the portal between two triangles;
        -- rounding would otherwise leave a vanishing piece on the diagonal that is checked against the triangle beyond it.
        local first, last = progress + crossingTolerance, pieceEnd - crossingTolerance
        local count, crossingA, crossingB = 1, 0, 0 -- Pieces in the leaf, and the diagonal crossings between them in order; unset crossings are unread.
        local slopeDifference, slopeSum = slopeX - slopeZ, slopeX + slopeZ
        if slopeDifference > PARALLEL_EPSILON or slopeDifference < -PARALLEL_EPSILON then
            local crossing = probe + (offsetZ - offsetX) / slopeDifference
            if crossing > first and crossing < last then
                count, crossingA = 2, crossing
            end
        end
        if slopeSum > PARALLEL_EPSILON or slopeSum < -PARALLEL_EPSILON then
            local crossing = probe - (offsetX + offsetZ) / slopeSum
            if crossing > first and crossing < last then
                count = count + 1
                if count == 2 then
                    crossingA = crossing
                elseif crossing < crossingA then
                    crossingA, crossingB = crossing, crossingA
                else
                    crossingB = crossing
                end
            end
        end

        local leafBase = tileBase + leafZ * TILE_CELLS_PER_AXIS + leafX
        local pieceStart = progress
        for index = 1, count do
            local pieceStop = index == count and pieceEnd or index == 1 and crossingA or crossingB
            local middle = (pieceStart + pieceStop) / 2 - probe
            pieceStart = pieceStop
            local x, z = offsetX + middle * slopeX, offsetZ + middle * slopeZ
            -- Triangle types 0 to 3 lie toward +x, +z, -x and -z of the leaf center; a piece on a diagonal is checked against both triangles.
            -- A steep leaf blocks a piece with any uphill component.
            local absX, absZ = x < 0 and -x or x, z < 0 and -z or z
            for triangleType = 0, 3 do
                local inside
                if triangleType == 0 then
                    inside = x >= absZ - PATH_SMOOTH_TIE_TOLERANCE
                elseif triangleType == 1 then
                    inside = z >= absX - PATH_SMOOTH_TIE_TOLERANCE
                elseif triangleType == 2 then
                    inside = -x >= absZ - PATH_SMOOTH_TIE_TOLERANCE
                else
                    inside = -z >= absX - PATH_SMOOTH_TIE_TOLERANCE
                end
                if inside then
                    local leafKey = leafBase + triangleType * TILE_TRIANGLES_PER_TYPE
                    local leaf = leaves[leafKey]
                    if leaf == nil then
                        leaf = GetSearchLeaf(context, leafKey)
                    end
                    if not leaf or (leaf[2] and leaf[3] * deltaY + leaf[4] * deltaX > 0) then
                        return false
                    end
                end
            end
        end
        progress = pieceEnd
    end
    return true
end

--- Test whether a straight segment is walkable, treating a segment that lies on a leaf boundary as touching both sides.
--- A segment along a cell line borders the leaves on both sides of it, so it is also checked slightly to each side.
--- @param context LibNavMesh.SearchContext Query state, whose leaves cache the triangles checked.
--- @param startX number Segment start on the vertical-on-map axis.
--- @param startY number Segment start on the horizontal-on-map axis.
--- @param endX number Segment end on the vertical-on-map axis.
--- @param endY number Segment end on the horizontal-on-map axis.
--- @return boolean walkable Whether the whole segment is allowed.
local function IsSegmentWalkable(context, startX, startY, endX, endY)
    if not IsSegmentInteriorWalkable(context, startX, startY, endX, endY) then
        return false
    end

    local tile = GetTileAtWorldPosition(context.tiles, startX, startY)
    if not tile then
        return true
    end
    local offset = PATH_BOUNDARY_OFFSET
    if abs(endX - startX) <= PATH_BOUNDARY_TOLERANCE then
        local half = (startX - tile.originZ) / TILE_GRID_STEP / 2
        if abs(half - floor(half + 0.5)) * 2 * TILE_GRID_STEP <= PATH_BOUNDARY_TOLERANCE then
            return IsSegmentInteriorWalkable(context, startX + offset, startY, endX + offset, endY)
                and IsSegmentInteriorWalkable(context, startX - offset, startY, endX - offset, endY)
        end
    elseif abs(endY - startY) <= PATH_BOUNDARY_TOLERANCE then
        local half = (startY - tile.originX) / TILE_GRID_STEP / 2
        if abs(half - floor(half + 0.5)) * 2 * TILE_GRID_STEP <= PATH_BOUNDARY_TOLERANCE then
            return IsSegmentInteriorWalkable(context, startX, startY + offset, endX, endY + offset)
                and IsSegmentInteriorWalkable(context, startX, startY - offset, endX, endY - offset)
        end
    end
    return true
end

--- Drop waypoints that a straight, walkable segment makes unnecessary.
--- @param path LibNavMesh.Waypoints Route waypoints.
--- @param context LibNavMesh.SearchContext Query state, for walkability tests and yielding.
--- @param exhaustive boolean? Whether to try every later waypoint, since reachability is not monotonic along a route.
--- @return LibNavMesh.Waypoints smoothed Route with redundant waypoints removed.
local function SmoothPass(path, context, exhaustive)
    local count = #path
    local goal = path[count]
    local tests = 0
    local function IsWalkable(from, to)
        tests = tests + 1
        if context.sliced and tests % PATH_SMOOTH_YIELD_INTERVAL == 0 then
            if context.reportProgress then
                coyield(context.expanded, sqrt((goal.worldX - path[from].worldX) ^ 2 + (goal.worldY - path[from].worldY) ^ 2))
            else
                coyield()
            end
        end
        local a, b = path[from], path[to]
        return IsSegmentWalkable(context, a.worldX, a.worldY, b.worldX, b.worldY)
    end

    local smoothed = { path[1] }
    local index = 1
    while index < count do
        local reachable = index + 1
        if exhaustive then
            -- Reachability is not monotonic along the route, so look back from the farthest waypoint.
            for candidate = count, index + 2, -1 do
                if IsWalkable(index, candidate) then
                    reachable = candidate
                    break
                end
            end
        else
            -- Grow the reach exponentially, then bisect between the last reachable waypoint and the first blocked one.
            local jump = 2
            local blocked ---@type integer?
            while reachable < count do
                local candidate = min(count, index + jump)
                if IsWalkable(index, candidate) then
                    reachable = candidate
                    jump = jump * 2
                else
                    blocked = candidate
                    break
                end
            end
            while blocked and blocked - reachable > 1 do
                local middle = floor((reachable + blocked) / 2)
                if IsWalkable(index, middle) then
                    reachable = middle
                else
                    blocked = middle
                end
            end
        end
        index = reachable
        smoothed[#smoothed + 1] = path[index]
    end
    return smoothed
end

--- Drop waypoints that a straight, walkable segment makes unnecessary.
--- The first pass is fast but can stop at a blocked probe; a second pass tries every later waypoint.
--- A further exhaustive pass cannot shrink the route: each waypoint's farthest walkable successor is still a candidate, and every candidate past it already failed.
--- @param path LibNavMesh.Waypoints Route waypoints.
--- @param context LibNavMesh.SearchContext Query state, for walkability tests and yielding.
--- @return LibNavMesh.Waypoints smoothed Route with redundant waypoints removed.
local function SmoothPath(path, context)
    return SmoothPass(SmoothPass(path, context), context, true)
end

--- Find a terrain route across the compiled tiles of one map.
--- @param origin LibNavMesh.WorldPosition Route origin.
--- @param destination LibNavMesh.WorldPosition Route destination.
--- @param cost LibNavMesh.PathCost? Optimization criterion; defaults to planar distance.
--- @param sliced boolean Whether to yield during the search.
--- @param reportProgress? boolean Whether to include progress data in yields.
--- @return LibNavMesh.PathHandle? path Opaque path handle on success.
--- @return LibNavMesh.FindPathErrorCode? errorCode Stable failure code.
--- @return string? message Diagnostic failure message.
local function FindPathCore(origin, destination, cost, sliced, reportProgress)
    if not IsValidWorldPosition(origin) or not IsValidWorldPosition(destination) then
        return nil, "INVALID_ARGUMENT", "origin and destination must include integer mapID and finite worldX/worldY coordinates"
    end

    if cost ~= nil and cost ~= LibNavMesh.PathCost.PLANAR_DISTANCE then
        return nil, "INVALID_ARGUMENT", "cost must be a LibNavMesh.PathCost value"
    end

    if origin.mapID ~= destination.mapID then
        return nil, "NO_COVERAGE", "cross-map pathfinding is not implemented"
    end

    local tileY = floor(WORLD_TILE_CENTER - origin.worldY / TILE_SIZE)
    local tileX = floor(WORLD_TILE_CENTER - origin.worldX / TILE_SIZE)
    local mapTiles = compiledTiles[origin.mapID]
    local tile = mapTiles and mapTiles[tileY .. "_" .. tileX]
    if not tile then
        return nil, "NO_COVERAGE", "compiled terrain for the origin tile is not loaded"
    end

    local destinationTileY = floor(WORLD_TILE_CENTER - destination.worldY / TILE_SIZE)
    local destinationTileX = floor(WORLD_TILE_CENTER - destination.worldX / TILE_SIZE)
    local destinationTile = mapTiles[destinationTileY .. "_" .. destinationTileX]
    if not destinationTile then
        return nil, "NO_COVERAGE", "compiled terrain for the destination tile is not loaded"
    end

    -- An endpoint off present terrain moves to the nearest present triangle; the route then starts or ends there.
    local originTriangleID, destinationTriangleID, originX, originY, destinationX, destinationY
    tile, originTriangleID, originX, originY = LocateEndpoint(mapTiles, tile, origin)
    if not tile then
        return nil, "NO_PATH", format("no walkable terrain within %d yd of the origin", ENDPOINT_SNAP_RADIUS)
    end
    destinationTile, destinationTriangleID, destinationX, destinationY = LocateEndpoint(mapTiles, destinationTile, destination)
    if not destinationTile then
        return nil, "NO_PATH", format("no walkable terrain within %d yd of the destination", ENDPOINT_SNAP_RADIUS)
    end
    if originX ~= origin.worldX or originY ~= origin.worldY then
        origin = { mapID = origin.mapID, worldX = originX, worldY = originY }
    end
    if destinationX ~= destination.worldX or destinationY ~= destination.worldY then
        destination = { mapID = destination.mapID, worldX = destinationX, worldY = destinationY }
    end

    local tiles = compiledTilesByIndex[origin.mapID]
    local originLeafKey = (tile.tileY * WORLD_TILES_PER_AXIS + tile.tileX) * TILE_TRIANGLE_SLOTS + originTriangleID
    local destinationLeafKey = (destinationTile.tileY * WORLD_TILES_PER_AXIS + destinationTile.tileX) * TILE_TRIANGLE_SLOTS + destinationTriangleID
    --- @type LibNavMesh.SearchContext
    local context = {
        mapTiles = mapTiles,
        tiles = tiles,
        leaves = {},
        portalX = {},
        portalY = {},
        portalB = {},
        portalList = {},
        portalListSide = {},
        portalListCount = 0,
        entranceClusterA = {},
        entranceClusterB = {},
        endpoints = {
            [FIND_PATH_ORIGIN] = { worldX = origin.worldX, worldY = origin.worldY, leafKey = originLeafKey },
            [FIND_PATH_DESTINATION] = { worldX = destination.worldX, worldY = destination.worldY, leafKey = destinationLeafKey },
        },
        destination = destination,
        expanded = 0,
        sliced = sliced,
        reportProgress = reportProgress,
    }
    local originLeaf = GetSearchLeaf(context, originLeafKey)
    local destinationLeaf = GetSearchLeaf(context, destinationLeafKey)
    if not originLeaf or not destinationLeaf then
        return nil, "NO_PATH", "an endpoint triangle is absent or does not name a leaf"
    end

    -- Inside one leaf, walk straight unless that climbs a steep triangle; a route may still leave the leaf and descend back into it.
    local direct = false
    if originLeafKey == destinationLeafKey then
        local uphill = destinationLeaf[3] * (destination.worldY - origin.worldY) + destinationLeaf[4] * (destination.worldX - origin.worldX)
        direct = not destinationLeaf[2] or uphill <= 0
    end

    -- Cheaply reject a destination that no neighboring leaf may walk into, such as a steep peak.
    if not direct then
        CollectSearchPortals(context, destinationLeafKey, destinationLeaf) -- The first enumeration of the query, so the leaf has none yet.
        local enterable = false
        local first = destinationLeaf[5] --[[@as integer]]
        for index = first, first + destinationLeaf[6] - 1 do
            local portalKey = context.portalList[index]
            local deltaX = destination.worldX - context.portalX[portalKey]
            local deltaY = destination.worldY - context.portalY[portalKey]
            local uphill = destinationLeaf[3] * deltaY + destinationLeaf[4] * deltaX
            if not destinationLeaf[2] or uphill <= 0 then
                enterable = true
                break
            end
        end
        if not enterable then
            return nil, "NO_PATH", "no permitted walking transition enters the destination triangle"
        end
    end

    local nodes --- @type integer[]?
    if direct then
        nodes = { FIND_PATH_ORIGIN, FIND_PATH_DESTINATION }
    elseif hierarchicalMaps[origin.mapID] then
        local originCluster, destinationCluster = originLeaf[1], destinationLeaf[1]
        local fromOrigin = SearchPortalGraph(context, originCluster, false, FIND_PATH_ORIGIN)
        local toDestination = SearchPortalGraph(context, destinationCluster, true, FIND_PATH_DESTINATION)

        -- A route certainly exists when the origin reaches a hub that reaches the destination, or stays in one cluster.
        local linked = false
        if originCluster == destinationCluster then
            for node in pairs(fromOrigin) do
                if toDestination[node] then
                    linked = true
                    break
                end
            end
        end
        if not linked then
            local originReaches, destinationReachedBy = 0, 0
            local originBlock = GetClusterBlock(tiles, originCluster)
            if originBlock then
                for index = 1, #originBlock.keys do
                    if fromOrigin[originBlock.keys[index]] then
                        originReaches = UnionHubMasks(originReaches, (GetClusterBlockHubMasks(originBlock, index)))
                    end
                end
            end
            local destinationBlock = GetClusterBlock(tiles, destinationCluster)
            if destinationBlock then
                for index = 1, #destinationBlock.keys do
                    if toDestination[destinationBlock.keys[index]] then
                        local _, reachedBy = GetClusterBlockHubMasks(destinationBlock, index)
                        destinationReachedBy = UnionHubMasks(destinationReachedBy, reachedBy)
                    end
                end
            end
            linked = HubMasksIntersect(originReaches, destinationReachedBy)
        end

        -- Without a linking hub, any route avoids every hub, which bounds the search that proves there is none.
        local hops, hopClusters = SearchClusterGraph(context, originCluster, destinationCluster, fromOrigin, toDestination, not linked)
        if not hops or not hopClusters then
            return nil, "NO_PATH", "no permitted walking route connects the terrain triangles"
        end
        -- Walk each hop in a straight line when that is allowed, otherwise with a portal search inside its cluster.
        local endpoints, portalX, portalY = context.endpoints, context.portalX, context.portalY
        nodes = { FIND_PATH_ORIGIN }
        for index = 2, #hops do
            local from, to = hops[index - 1], hops[index]
            local fromEndpoint, toEndpoint = endpoints[from], endpoints[to]
            if not fromEndpoint then
                EnsureSearchPortal(context, from)
            end
            if not toEndpoint then
                EnsureSearchPortal(context, to)
            end
            local fromX = fromEndpoint and fromEndpoint.worldX or portalX[from]
            local fromY = fromEndpoint and fromEndpoint.worldY or portalY[from]
            local toX = toEndpoint and toEndpoint.worldX or portalX[to]
            local toY = toEndpoint and toEndpoint.worldY or portalY[to]
            if IsSegmentWalkable(context, fromX, fromY, toX, toY) then
                nodes[#nodes + 1] = to
            else
                local _, parent = SearchPortalGraph(context, hopClusters[to], false, from, to)
                if not parent[to] then
                    nodes = nil
                    break
                end
                local segment, node = {}, to
                while node ~= from do
                    segment[#segment + 1] = node
                    node = parent[node]
                end
                for segmentIndex = #segment, 1, -1 do
                    nodes[#nodes + 1] = segment[segmentIndex]
                end
            end
        end
    end
    if not nodes then
        -- No cluster graph, or a hop could not be walked inside its cluster: search the whole map's portal graph.
        local _, parent = SearchPortalGraph(context, nil, false, FIND_PATH_ORIGIN, FIND_PATH_DESTINATION)
        if not parent[FIND_PATH_DESTINATION] then
            return nil, "NO_PATH", "no permitted walking route connects the terrain triangles"
        end
        local reversed, node = {}, FIND_PATH_DESTINATION
        while node do
            reversed[#reversed + 1] = node
            node = parent[node]
        end
        nodes = {}
        for index = #reversed, 1, -1 do
            nodes[#nodes + 1] = reversed[index]
        end
    end

    local path = {}
    for index = 1, #nodes do
        local node = nodes[index]
        local endpoint = context.endpoints[node]
        path[index] = {
            mapID = origin.mapID,
            worldX = endpoint and endpoint.worldX or context.portalX[node],
            worldY = endpoint and endpoint.worldY or context.portalY[node],
        }
    end
    path = SmoothPath(path, context)

    -- Never return a route that leaves present terrain or climbs a steep triangle.
    for index = 2, #path do
        local from, to = path[index - 1], path[index]
        if not IsSegmentWalkable(context, from.worldX, from.worldY, to.worldX, to.worldY) then
            return nil, "NO_PATH", "the found route failed walkability verification"
        end
    end
    return CreatePathHandle(path), nil
end

------------------------------------------------------------------------------------------------------------------------
-- Public path API
------------------------------------------------------------------------------------------------------------------------

--- Find a terrain route across the compiled tiles of one map, in a single call.
--- Long routes can exceed the client's script time limit; prefer FindPathAsync for them.
--- @param origin LibNavMesh.WorldPosition Route origin.
--- @param destination LibNavMesh.WorldPosition Route destination.
--- @param cost LibNavMesh.PathCost? Optimization criterion; defaults to planar distance.
--- @return LibNavMesh.PathHandle? path Opaque path handle on success.
--- @return LibNavMesh.FindPathErrorCode? errorCode Stable failure code.
--- @return string? message Diagnostic failure message.
function LibNavMesh.FindPath(origin, destination, cost)
    return FindPathCore(origin, destination, cost, false)
end

--- @class LibNavMesh.AsyncSearch
--- @field thread thread Search coroutine.
--- @field callback fun(path: LibNavMesh.PathHandle?, errorCode: LibNavMesh.FindPathErrorCode?, message: string?) Completion callback.
--- @field progressCallback? fun(expanded: integer, distanceToGoal: number) Progress callback.
--- @field nextProgressAt number Earliest time for the next progress notification.
local asyncSearches = {} --- @type LibNavMesh.AsyncSearch[] Pending asynchronous searches, advanced in order.
local asyncDriver --- @type Frame? Frame whose OnUpdate advances asynchronous searches.

--- Resume queued searches until the per-frame time budget is spent.
local function RunAsyncSearches()
    local startedAt = DebugProfileStop()
    while asyncSearches[1] and DebugProfileStop() - startedAt < ASYNC_FRAME_BUDGET_MS do
        local search = asyncSearches[1]
        -- A yield carries the expanded count and the straight-line distance to the goal; the end carries FindPathCore's results.
        local results = { coresume(search.thread) }
        if costatus(search.thread) == "dead" then
            tremove(asyncSearches, 1)
            if results[1] then
                search.callback(results[2], results[3], results[4])
            else
                search.callback(nil, "SEARCH_FAILED", tostring(results[2]))
            end
        elseif search.progressCallback then
            local now = DebugProfileStop()
            if now >= search.nextProgressAt then
                search.nextProgressAt = now + ASYNC_PROGRESS_INTERVAL_MS
                search.progressCallback(results[2], results[3])
            end
        end
    end
    if not asyncSearches[1] then
        if asyncDriver then
            asyncDriver:SetScript("OnUpdate", nil)
        end
    end
end

--- Find a route spread over several frames so long searches do not hit the script time limit.
--- @param origin LibNavMesh.WorldPosition Route origin.
--- @param destination LibNavMesh.WorldPosition Route destination.
--- @param cost LibNavMesh.PathCost? Optimization criterion; defaults to planar distance.
--- @param callback fun(path: LibNavMesh.PathHandle?, errorCode: LibNavMesh.FindPathErrorCode?, message: string?) Called once when the search finishes.
--- @param progressCallback? fun(expanded: integer, distanceToGoal: number) Called at most once per second with search count and straight-line distance.
function LibNavMesh.FindPathAsync(origin, destination, cost, callback, progressCallback)
    asyncSearches[#asyncSearches + 1] = {
        thread = cocreate(function() return FindPathCore(origin, destination, cost, true, progressCallback ~= nil) end),
        callback = callback,
        progressCallback = progressCallback,
        nextProgressAt = progressCallback and DebugProfileStop() + ASYNC_PROGRESS_INTERVAL_MS or 0,
    }
    asyncDriver = asyncDriver or CreateFrame("Frame")
    asyncDriver:SetScript("OnUpdate", RunAsyncSearches)
end

--- Return the perpendicular distance from a point to a finite segment.
--- @param point LibNavMesh.WorldPosition Point to measure.
--- @param startPoint LibNavMesh.WorldPosition Segment start.
--- @param endPoint LibNavMesh.WorldPosition Segment end.
--- @return number distance Perpendicular or endpoint distance.
local function PointToSegmentDistance(point, startPoint, endPoint)
    local deltaX = endPoint.worldX - startPoint.worldX
    local deltaY = endPoint.worldY - startPoint.worldY
    local lengthSquared = deltaX * deltaX + deltaY * deltaY
    if lengthSquared <= PATH_OVERLAY.MIN_SEGMENT_LENGTH_SQUARED then
        deltaX = point.worldX - startPoint.worldX
        deltaY = point.worldY - startPoint.worldY
        return sqrt(deltaX * deltaX + deltaY * deltaY)
    end

    local projection = ((point.worldX - startPoint.worldX) * deltaX + (point.worldY - startPoint.worldY) * deltaY) / lengthSquared
    projection = max(0, min(1, projection))
    deltaX = point.worldX - (startPoint.worldX + projection * deltaX)
    deltaY = point.worldY - (startPoint.worldY + projection * deltaY)
    return sqrt(deltaX * deltaX + deltaY * deltaY)
end

--- Reduce a route polyline for lightweight World Map rendering.
--- @param path LibNavMesh.Waypoints Complete route waypoints.
--- @return LibNavMesh.Waypoints simplifiedPath Display-friendly route polyline.
SimplifyPathForOverlay = function(path)
    if #path <= 2 then
        return path
    end

    local keep = {}

    -- Douglas-Peucker: keep the waypoint farthest from the chord when it exceeds the tolerance, then simplify both halves.
    local function SimplifyRange(startIndex, endIndex)
        if endIndex - startIndex <= 1 then
            return
        end

        local maximumDistance = -1
        local furthestIndex
        for index = startIndex + 1, endIndex - 1 do
            local distance = PointToSegmentDistance(path[index], path[startIndex], path[endIndex])
            if distance > maximumDistance then
                maximumDistance = distance
                furthestIndex = index
            end
        end

        if furthestIndex and maximumDistance > PATH_OVERLAY.SIMPLIFY_TOLERANCE then
            keep[furthestIndex] = true
            SimplifyRange(startIndex, furthestIndex)
            SimplifyRange(furthestIndex, endIndex)
        end
    end

    SimplifyRange(1, #path)

    local simplified = { path[1] }
    for index = 2, #path - 1 do
        if keep[index] then
            simplified[#simplified + 1] = path[index]
        end
    end
    simplified[#simplified + 1] = path[#path]

    -- Skip short route vertices and join the retained points into longer segments.
    local lengthFiltered = { simplified[1] }
    for index = 2, #simplified - 1 do
        local previous = lengthFiltered[#lengthFiltered]
        local deltaX = simplified[index].worldX - previous.worldX
        local deltaY = simplified[index].worldY - previous.worldY
        if sqrt(deltaX * deltaX + deltaY * deltaY) >= PATH_MIN_SEGMENT_LENGTH then
            lengthFiltered[#lengthFiltered + 1] = simplified[index]
        end
    end

    local finalPoint = simplified[#simplified]
    local previous = lengthFiltered[#lengthFiltered]
    local deltaX = finalPoint.worldX - previous.worldX
    local deltaY = finalPoint.worldY - previous.worldY
    if sqrt(deltaX * deltaX + deltaY * deltaY) >= PATH_MIN_SEGMENT_LENGTH or #lengthFiltered == 1 then
        lengthFiltered[#lengthFiltered + 1] = finalPoint
    elseif lengthFiltered[#lengthFiltered] ~= finalPoint then
        -- Too close to the last kept point: move that point onto the destination, so the route still ends there.
        lengthFiltered[#lengthFiltered] = finalPoint
    end
    return lengthFiltered
end

--- Display a route as an independent World Map overlay.
--- @param path LibNavMesh.PathHandle Path returned by FindPath.
--- @return LibNavMesh.PathDisplayHandle? handle Unique handle for this display, or nil on failure.
--- @return LibNavMesh.PathDisplayErrorCode? errorCode Stable failure code.
--- @return string? message Diagnostic failure message.
function LibNavMesh.ShowPath(path)
    local snapshot, errorCode, message = SnapshotPathForDisplay(path)
    if not snapshot then
        return nil, errorCode, message
    end

    local provider = GetPathOverlayProvider()
    if not provider then
        return nil, "UI_UNAVAILABLE", "the World Map canvas is unavailable"
    end
    local handle = {} --- @type LibNavMesh.PathDisplayHandle
    local overlay = tremove(unusedPathOverlays) or { pathSegmentTextures = {}, pathCapTextures = {} }
    overlay.path = path
    overlay.invalidPathWarning = nil
    pathOverlays[handle] = overlay
    provider:RefreshAllData()
    return handle
end

--- Refresh all displays of a path after editing its waypoints.
--- @param path LibNavMesh.PathHandle Path returned by FindPath.
--- @return boolean? success True on success; nil for invalid waypoints or an unknown handle.
--- @return "INVALID_ARGUMENT"? errorCode Stable failure code.
--- @return string? message Diagnostic failure message.
function LibNavMesh.RefreshPath(path)
    local snapshot, errorCode, message = SnapshotPathForDisplay(path)
    if not snapshot then
        return nil, errorCode, message
    end

    if pathOverlayProvider then
        for _, overlay in pairs(pathOverlays) do
            if overlay.path == path then
                pathOverlayProvider:RefreshAllData()
                break
            end
        end
    end
    return true
end

--- Remove one independently displayed World Map overlay.
--- @param handle LibNavMesh.PathDisplayHandle Handle returned by ShowPath.
--- @return boolean? success True on removal; nil for an unknown or already removed handle.
--- @return LibNavMesh.PathDisplayErrorCode? errorCode Stable failure code.
--- @return string? message Diagnostic failure message.
function LibNavMesh.HidePath(handle)
    local overlay = pathOverlays[handle]
    if not overlay then
        return nil, "INVALID_ARGUMENT", "path handle is unknown or already removed"
    end
    pathOverlays[handle] = nil

    if overlay.pathView then
        overlay.pathView:Hide()
    end
    overlay.path = nil
    overlay.invalidPathWarning = nil
    unusedPathOverlays[#unusedPathOverlays + 1] = overlay
    return true
end

--- Find and display a route between two exported world positions.
--- @param origin LibNavMesh.WorldPosition Route origin.
--- @param destination LibNavMesh.WorldPosition Route destination.
--- @return boolean? success True on success; nil when the request fails.
--- @return LibNavMesh.FindPathErrorCode|LibNavMesh.SetDestinationErrorCode? errorCode Stable failure code.
--- @return string? message Diagnostic failure message.
function LibNavMesh.SetPath(origin, destination)
    local path, errorCode, errorMessage = LibNavMesh.FindPath(origin, destination)
    if not path then
        return nil, errorCode, errorMessage
    end

    local handle, displayError, displayMessage = LibNavMesh.ShowPath(path)
    if not handle then
        return nil, displayError, displayMessage
    end
    LibNavMesh.ClearDestination()
    legacyPathHandle = handle
    return true
end

------------------------------------------------------------------------------------------------------------------------
-- Debugging and testing region
------------------------------------------------------------------------------------------------------------------------
if LibNavMesh.DEBUG then
    --- A user-built debug path made of UI-map waypoints, routed leg by leg with FindPath.
    --- @class LibNavMesh.DebugPath
    --- @field id integer Path index shown in listings.
    --- @field waypoints LibNavMesh.WorldPosition[] Waypoints in insertion order.
    --- @field closed boolean Whether further waypoints are rejected.
    --- @field mode "async"|"sync"|"sliced" Debug routing mode.
    --- @field display LibNavMesh.PathDisplayHandle? Overlay of the routed legs.
    --- @field route LibNavMesh.Waypoints? Last successfully displayed route.
    --- @field refreshToken integer? Identifies the latest routing request so stale results are dropped.

    local debugPaths = {}       --- @type table<integer, LibNavMesh.DebugPath> Debug paths by ID.
    local nextDebugPathID = 1   -- ID of the next debug path created.
    local currentDebugPath      --- @type LibNavMesh.DebugPath? Path that new waypoints are added to.

    --- Hide a debug path's overlay.
    --- @param debugPath LibNavMesh.DebugPath Path whose overlay is removed.
    local function HideDebugPath(debugPath)
        debugPath.refreshToken = (debugPath.refreshToken or 0) + 1 -- cancel in-flight routing
        debugPath.route = nil
        if debugPath.display then
            LibNavMesh.HidePath(debugPath.display)
            debugPath.display = nil
        end
    end

    --- Route every consecutive waypoint pair and redraw the path's overlay.
    --- @param debugPath LibNavMesh.DebugPath Path to route and display.
    local function RefreshDebugPath(debugPath)
        HideDebugPath(debugPath)
        debugPath.refreshToken = (debugPath.refreshToken or 0) + 1
        local token = debugPath.refreshToken
        local waypoints = {}
        for index, waypoint in ipairs(debugPath.waypoints) do
            waypoints[index] = waypoint
        end
        if #waypoints < 2 then
            return
        end

        local route = { { mapID = waypoints[1].mapID, worldX = waypoints[1].worldX, worldY = waypoints[1].worldY } }
        local routeLength = 0
        local mode = debugPath.mode
        local searchMilliseconds, yields = 0, 0
        local startedAt = DebugProfileStop()
        local function RouteLeg(leg)
            if token ~= debugPath.refreshToken then
                return -- superseded by a newer edit
            end

            if leg >= #waypoints then
                local handle, errorCode, message = LibNavMesh.ShowPath(CreatePathHandle(route))
                if not handle then
                    print(format("LibNavMesh path %d: overlay failed: %s: %s", debugPath.id, tostring(errorCode), tostring(message)))
                    return
                end
                debugPath.display = handle
                debugPath.route = route
                print(format("LibNavMesh path %d: routed %d legs, %d points, %.1f yd planar in %.0f ms. Open the World Map to view it.",
                    debugPath.id, #waypoints - 1, #route, routeLength, DebugProfileStop() - startedAt))
                if mode ~= "async" then
                    print(format("LibNavMesh path %d: %s search took %.0f ms without frame scheduling; %d coroutine yields.",
                        debugPath.id, mode, searchMilliseconds, yields))
                end
                return
            end

            local function FinishLeg(legPath, errorCode, message)
                if token ~= debugPath.refreshToken then
                    return
                end

                if not legPath then
                    print(format("LibNavMesh path %d: leg %d -> %d failed after %.0f ms: %s: %s", debugPath.id, leg, leg + 1,
                        DebugProfileStop() - startedAt, tostring(errorCode), tostring(message)))
                    return
                end

                local legWaypoints = assert(LibNavMesh.GetPathWaypoints(legPath))
                for index = 2, #legWaypoints do
                    local previous, waypoint = route[#route], legWaypoints[index]
                    local deltaX, deltaY = waypoint.worldX - previous.worldX, waypoint.worldY - previous.worldY
                    routeLength = routeLength + sqrt(deltaX * deltaX + deltaY * deltaY)
                    route[#route + 1] = waypoint
                end
                RouteLeg(leg + 1)
            end

            if mode == "async" then
                LibNavMesh.FindPathAsync(waypoints[leg], waypoints[leg + 1], nil, FinishLeg, function(expanded, distanceToGoal)
                    if token == debugPath.refreshToken then
                        print(format("LibNavMesh path %d: leg %d/%d: searched %d triangles; search point %.0f yd from goal (straight line); %.1f s elapsed...",
                            debugPath.id, leg, #waypoints - 1, expanded, distanceToGoal, (DebugProfileStop() - startedAt) / 1000))
                    end
                end)
            else
                local legPath, errorCode, message
                local legStartedAt = DebugProfileStop()
                if mode == "sync" then
                    legPath, errorCode, message = LibNavMesh.FindPath(waypoints[leg], waypoints[leg + 1])
                else
                    local thread = cocreate(function() return FindPathCore(waypoints[leg], waypoints[leg + 1], nil, true, true) end)
                    while true do
                        local ok, result, code, diagnostic = coresume(thread)
                        if not ok then
                            errorCode, message = "SEARCH_FAILED", tostring(result)
                            break
                        elseif costatus(thread) == "dead" then
                            legPath, errorCode, message = result, code, diagnostic
                            break
                        end
                        yields = yields + 1
                    end
                end
                searchMilliseconds = searchMilliseconds + DebugProfileStop() - legStartedAt
                FinishLeg(legPath, errorCode, message)
            end
        end
        print(format("LibNavMesh path %d: routing %d legs...", debugPath.id, #waypoints - 1))
        RouteLeg(1)
    end

    --- Parse a path ID argument, defaulting to the current path.
    --- @param argument string? Optional path ID text.
    --- @return LibNavMesh.DebugPath? debugPath Matching path, or nil after printing why none applies.
    local function ResolveDebugPath(argument)
        local debugPath = currentDebugPath
        if argument ~= nil then
            debugPath = debugPaths[tonumber(argument)]
        end
        if not debugPath then
            print("LibNavMesh path: no such path. Use /libnavmesh path new or /libnavmesh path list.")
        end
        return debugPath
    end

    --- Handle the "path" family of debug commands.
    --- @param arguments string[] Whitespace-separated arguments after "path".
    local function HandleDebugPathCommand(arguments)
        local action = lower(arguments[1] or "")
        if action == "new" then
            local debugPath = { id = nextDebugPathID, waypoints = {}, closed = false, mode = "async" }
            nextDebugPathID = nextDebugPathID + 1
            debugPaths[debugPath.id] = debugPath
            currentDebugPath = debugPath
            print(format("LibNavMesh path %d created and selected. Add waypoints with /libnavmesh path add [uiMapId] [x] [y].", debugPath.id))
        elseif action == "add" then
            local debugPath = currentDebugPath
            if not debugPath then
                print("LibNavMesh path: no path selected. Use /libnavmesh path new first.")
                return
            end

            if debugPath.closed then
                print(format("LibNavMesh path %d is closed. Use /libnavmesh path new to start another path.", debugPath.id))
                return
            end

            local uiMapID, x, y
            if #arguments == 1 or #arguments == 3 then
                -- Without a map ID, use the map the player is currently in.
                uiMapID = GetBestMapForUnit("player")
                if not uiMapID then
                    print("LibNavMesh path: the player's current map is unavailable.")
                    return
                end

                if #arguments == 1 then
                    local playerPosition = GetPlayerMapPosition(uiMapID, "player")
                    if not playerPosition then
                        print("LibNavMesh path: the player's map position is unavailable.")
                        return
                    end
                    x, y = playerPosition.x, playerPosition.y
                else
                    x, y = tonumber(arguments[2]), tonumber(arguments[3])
                end
            else
                uiMapID, x, y = tonumber(arguments[2]), tonumber(arguments[3]), tonumber(arguments[4])
            end
            if not uiMapID or not x or not y or #arguments == 2 or #arguments > 4 then
                print("Usage: /libnavmesh path add [uiMapId] [x] [y]  (uiMapId optional; x and y are map-local, 0-1 or 0-100)")
                return
            end

            -- Accept coordinates as fractions or as the percentages shown on the map.
            if x > 1 or y > 1 then
                x, y = x / 100, y / 100
            end
            if x < 0 or x > 1 or y < 0 or y > 1 then
                print("LibNavMesh path: x and y must be within the map (0-1 or 0-100).")
                return
            end

            local mapID, worldPosition = GetWorldPosFromMapPos(uiMapID, CreateVector2D(x, y))
            if not mapID or not worldPosition then
                print(format("LibNavMesh path: UI map %d has no world position for (%.4f, %.4f).", uiMapID, x, y))
                return
            end

            local waypoint = { mapID = mapID, worldX = worldPosition.x, worldY = worldPosition.y }
            if #debugPath.waypoints > 0 and debugPath.waypoints[1].mapID ~= mapID then
                print(format("LibNavMesh path: waypoint is on map %d but path %d is on map %d; cross-map paths are not supported.", mapID, debugPath.id, debugPath.waypoints[1].mapID))
                return
            end

            debugPath.waypoints[#debugPath.waypoints + 1] = waypoint
            print(format("LibNavMesh path %d: waypoint %d = map %d worldX=%.3f worldY=%.3f tile=adt_%d_%d",
                debugPath.id, #debugPath.waypoints, mapID, waypoint.worldX, waypoint.worldY,
                floor(WORLD_TILE_CENTER - waypoint.worldY / TILE_SIZE), floor(WORLD_TILE_CENTER - waypoint.worldX / TILE_SIZE)))
        elseif action == "mode" then
            local mode = lower(arguments[2] or "")
            if (mode ~= "async" and mode ~= "sync" and mode ~= "sliced") or #arguments ~= 2 then
                print("Usage: /libnavmesh path mode <async|sync|sliced>")
                return
            end
            local debugPath = ResolveDebugPath()
            if debugPath then
                debugPath.mode = mode
                print(format("LibNavMesh path %d: routing mode %s applies to the next routing.", debugPath.id, mode))
                if mode ~= "async" then
                    print("LibNavMesh path: this mode runs in one frame and may freeze the client or hit the script time limit.")
                end
            end
        elseif action == "remove" then
            local debugPath = currentDebugPath
            local index = tonumber(arguments[2])
            if not debugPath then
                print("LibNavMesh path: no path selected. Use /libnavmesh path new first.")
            elseif not index or index ~= floor(index) or index < 1 or index > #debugPath.waypoints then
                print(format("Usage: /libnavmesh path remove [index]  (path %d has %d waypoints)", debugPath.id, #debugPath.waypoints))
            else
                tremove(debugPath.waypoints, index)
                print(format("LibNavMesh path %d: removed waypoint %d; %d remaining.", debugPath.id, index, #debugPath.waypoints))
                HideDebugPath(debugPath)
            end
        elseif action == "close" then
            local debugPath = ResolveDebugPath(arguments[2])
            if debugPath then
                if #debugPath.waypoints < 2 then
                    print(format("LibNavMesh path %d: add at least two waypoints before closing.", debugPath.id))
                    return
                end
                debugPath.closed = true
                print(format("LibNavMesh path %d closed with %d waypoints.", debugPath.id, #debugPath.waypoints))
                RefreshDebugPath(debugPath)
            end
        elseif action == "select" then
            local debugPath = ResolveDebugPath(arguments[2])
            if debugPath then
                currentDebugPath = debugPath
                print(format("LibNavMesh path %d selected.", debugPath.id))
            end
        elseif action == "delete" then
            local debugPath = ResolveDebugPath(arguments[2])
            if debugPath then
                HideDebugPath(debugPath)
                debugPaths[debugPath.id] = nil
                if currentDebugPath == debugPath then
                    currentDebugPath = nil
                end
                print(format("LibNavMesh path %d deleted.", debugPath.id))
            end
        elseif action == "dump" then
            local debugPath = ResolveDebugPath(arguments[2])
            if debugPath then
                print(format("LibNavMesh path %d: %d input waypoints", debugPath.id, #debugPath.waypoints))
                for index, waypoint in ipairs(debugPath.waypoints) do
                    print(format("input %d: %d %.17g %.17g", index, waypoint.mapID, waypoint.worldX, waypoint.worldY))
                end
                if debugPath.route then
                    print(format("LibNavMesh path %d: %d route points", debugPath.id, #debugPath.route))
                    for index, point in ipairs(debugPath.route) do
                        print(format("route %d: %d %.17g %.17g", index, point.mapID, point.worldX, point.worldY))
                    end
                else
                    print(format("LibNavMesh path %d: route is unavailable or still routing.", debugPath.id))
                end
            end
        elseif action == "list" then
            local count = 0
            for id = 1, nextDebugPathID - 1 do
                local debugPath = debugPaths[id]
                if debugPath then
                    count = count + 1
                    print(format("LibNavMesh path %d%s: %s, %d waypoints%s", id, debugPath == currentDebugPath and " (selected)" or "",
                        debugPath.closed and "closed" or "open", #debugPath.waypoints, debugPath.display and ", displayed" or ""))
                    for index, waypoint in ipairs(debugPath.waypoints) do
                        print(format("  %d: map %d worldX=%.3f worldY=%.3f", index, waypoint.mapID, waypoint.worldX, waypoint.worldY))
                    end
                end
            end
            if count == 0 then
                print("LibNavMesh path: no paths.")
            end
        else
            print("Usage: /libnavmesh path new | mode <async|sync|sliced> | add [uiMapId] [x] [y] | remove [index] | close [id] | select [id] | delete [id] | dump [id] | list")
        end
    end

    --- Run in-game commands for testing coordinates and the path overlay.
    --- @param message string Command text passed by SlashCmdList.
    local function HandleLibNavMeshSlashCommand(message)
        if message == "path" or match(message, "^path%s") then
            local arguments = {}
            for token in gmatch(message, "%S+") do
                arguments[#arguments + 1] = token
            end
            tremove(arguments, 1)
            HandleDebugPathCommand(arguments)
        elseif message == "clear" then
            LibNavMesh.ClearDestination()
            for _, debugPath in pairs(debugPaths) do
                HideDebugPath(debugPath)
            end
            print("LibNavMesh: path overlay cleared.")
        else
            print("Usage: /libnavmesh path ... | clear")
        end
    end

    SLASH_LIBNAVMESH1 = "/libnavmesh"
    SlashCmdList.LIBNAVMESH = HandleLibNavMeshSlashCommand
end -- End of debugging and testing region

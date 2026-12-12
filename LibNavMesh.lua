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
--- @field RegisterTile fun(tile: LibNavMesh.CompiledHeightfieldTile): boolean?, LibNavMesh.RegisterTileErrorCode?, string? Register compiled tile data for navigation.
local LibNavMesh = LibStub:NewLibrary(MAJOR, MINOR)
if not LibNavMesh then
    return -- no upgrade needed
end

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

-- Constants

-- World and tile geometry
local WORLD_TILES_PER_AXIS = 64 -- Tiles per side of a map's tile grid.
local WORLD_TILE_CENTER = WORLD_TILES_PER_AXIS / 2 -- Tile coordinate of the world origin.
local TILE_SIZE = 533 + (1 / 3) -- Yards per side of a map tile.
local TILE_GRID_SIDE = 257 -- Lattice samples per side of a tile grid.
local TILE_GRID_LAST = TILE_GRID_SIDE - 1 -- Highest grid coordinate of a tile, and grid steps per tile side.
local TILE_GRID_STEP = TILE_SIZE / TILE_GRID_LAST -- Yards between neighboring grid samples.
local TILE_CELLS_PER_AXIS = 128 -- Fine cells per side of a tile; each cell spans two grid steps.
local TILE_LAST_CELL = TILE_CELLS_PER_AXIS - 1 -- Highest cell coordinate of a tile.

-- Compiled tile data layout
local TILE_TRIANGLE_SLOTS = 65536 -- Triangle IDs per tile: four triangle types for each cell.
local TILE_TRIANGLES_PER_TYPE = TILE_CELLS_PER_AXIS * TILE_CELLS_PER_AXIS -- Triangle IDs of each triangle type.
local TILE_HEIGHT_EVEN_ROW_SAMPLES = (TILE_GRID_SIDE + 1) / 2 -- Checkerboard samples on an even grid row.
local TILE_HEIGHT_ROW_PAIR_SAMPLES = TILE_GRID_SIDE -- Checkerboard samples on an even row and the following odd row.
local TILE_HEIGHT_SAMPLE_COUNT = TILE_HEIGHT_ROW_PAIR_SAMPLES * (TILE_GRID_LAST / 2) + TILE_HEIGHT_EVEN_ROW_SAMPLES -- Checkerboard height samples per tile.
local TILE_HEIGHT_BYTE_COUNT = TILE_HEIGHT_SAMPLE_COUNT * 2 -- Bytes of packed uint16 height samples per tile.
local TILE_HEIGHT_ABSENT = 65535 -- Encoded height of an absent sample.
local TILE_PRESENCE_BYTE_COUNT = TILE_TRIANGLE_SLOTS / 8 -- Bytes of a triangle presence bitmask.
local FULL_TILE_PRESENCE_MASK = rep("\255", TILE_PRESENCE_BYTE_COUNT) -- Presence bitmask of a tile whose every triangle is present.

-- Tile registration validation
local TILE_GRID_STEP_TOLERANCE = 0.000001 -- Yards a registered tile's grid step may differ from TILE_GRID_STEP.
local TILE_MAX_GRID_ERROR = 0.01 -- Largest accepted compiler grid error of a registered tile.

-- Adaptive quadtree levels
local ADAPTIVE_LEVEL_MAP_BYTE_COUNT = TILE_CELLS_PER_AXIS * TILE_CELLS_PER_AXIS / 2 -- Bytes of an adaptive level map, two 4-bit cell levels per byte.
local ADAPTIVE_LEVEL_SIZES = { [0] = 1, 2, 4, 8, 16, 32, 64, 128 } -- Leaf side length in cells for each adaptive level.
-- Levels of the even and odd cells packed in one level map byte, and each cell coordinate aligned down to each level's leaf origin.
local ADAPTIVE_LEVEL_LOW, ADAPTIVE_LEVEL_HIGH = {}, {}
local ADAPTIVE_LEVEL_ALIGNED = {}
for packed = 0, 255 do
    ADAPTIVE_LEVEL_LOW[packed] = packed % 16
    ADAPTIVE_LEVEL_HIGH[packed] = floor(packed / 16)
end
for level = 0, 7 do
    local aligned, size = {}, ADAPTIVE_LEVEL_SIZES[level]
    for cell = 0, TILE_LAST_CELL do
        aligned[cell] = cell - cell % size
    end
    ADAPTIVE_LEVEL_ALIGNED[level] = aligned
end

-- Terrain sampling and walkability
local TILE_ENDPOINT_GRID_TOLERANCE = 0.0001 -- Grid units a route endpoint may lie outside its tile grid.
local PARALLEL_EPSILON = 0.000000000001 -- Below this, a denominator or slope difference counts as zero.
local TRIANGLE_WEIGHT_EPSILON = 0.0000001 -- Include edge points despite floating-point rounding.
local MAX_UPHILL_GRADIENT_SQUARED = tan(rad(50)) ^ 2 -- Squared gradient of the steepest walkable uphill slope, 50 degrees.

-- Leaf triangle geometry
-- Vertices of each triangle type as {x, z}, in units of half its leaf side.
local FIND_PATH_PATTERNS = {
    { { 1, 1 }, { 2, 0 }, { 2, 2 } },
    { { 0, 2 }, { 1, 1 }, { 2, 2 } },
    { { 0, 0 }, { 0, 2 }, { 1, 1 } },
    { { 0, 0 }, { 1, 1 }, { 2, 0 } },
}
local FIND_PATH_GRADIENT_DELTAS = {} -- Edge vectors from the first vertex of each triangle type, for computing its gradient.
for triangleType = 1, 4 do
    local pattern = FIND_PATH_PATTERNS[triangleType]
    local a, b, c = pattern[1], pattern[2], pattern[3]
    FIND_PATH_GRADIENT_DELTAS[triangleType] = { b[1] - a[1], b[2] - a[2], c[1] - a[1], c[2] - a[2] }
end
-- Checkerboard sample offsets relative to the leaf's even-row, even-column origin.
local FIND_PATH_HEIGHT_OFFSETS = {}
for level = 0, 7 do
    local size = ADAPTIVE_LEVEL_SIZES[level]
    local offsets = {}
    for triangleType = 1, 4 do
        local vertices = {}
        for index = 1, 3 do
            local vertex = FIND_PATH_PATTERNS[triangleType][index]
            local x, z = vertex[1] * size, vertex[2] * size
            vertices[index] = floor(z / 2) * TILE_HEIGHT_ROW_PAIR_SAMPLES + floor(x / 2) + (z % 2 == 0 and 0 or TILE_HEIGHT_EVEN_ROW_SAMPLES)
        end
        offsets[triangleType] = vertices
    end
    FIND_PATH_HEIGHT_OFFSETS[level] = offsets
end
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

--- Route optimization criteria for FindPath.
--- @enum LibNavMesh.PathCost
LibNavMesh.PathCost = {
    PLANAR_DISTANCE = "PLANAR_DISTANCE",
}

--- Debugging flag for development and troubleshooting. Set to true to enable debug output.
LibNavMesh.DEBUG = false

--- Compiled terrain heightfield and triangle presence data emitted by navmesh_compile.
--- @class LibNavMesh.CompiledHeightfieldTile
--- @field schemaVersion integer Compiled tile schema version.
--- @field sourceProduct string Source client product.
--- @field sourceBuild string Source client build.
--- @field mapID integer Exported map coordinate-space ID.
--- @field tileY integer Export filename's first tile coordinate.
--- @field tileX integer Export filename's second tile coordinate.
--- @field gridSide integer Number of grid positions per axis.
--- @field triangleSlots integer Number of canonical triangle slots.
--- @field triangleCount integer Number of source triangles present in the tile.
--- @field originX number Exported terrain X coordinate at grid origin.
--- @field originZ number Exported terrain Z coordinate at grid origin.
--- @field gridStep number Horizontal distance between adjacent grid coordinates.
--- @field heightMinimum number Minimum exported terrain height.
--- @field heightScale number Height quantization scale.
--- @field maxGridError number Maximum source-coordinate error when snapped to the grid.
--- @field heightSamples string Little-endian uint16 heights; TILE_HEIGHT_ABSENT denotes an absent sample.
--- @field trianglePresenceMask string? LSB-first bitset of present canonical triangles; omitted when all triangles are present.
--- @field adaptiveLevelMap string? Two precomputed quadtree cell levels per byte, or nil for fine traversal.
--- @field clusterGraph string? Packed cluster entrances and intra-cluster costs for hierarchical search.

--- Stable registration errors returned for generated tile data.
--- @alias LibNavMesh.RegisterTileErrorCode
---| "INVALID_ARGUMENT"
---| "DUPLICATE_TILE"

--- Registered tiles indexed by map ID, then tile key.
--- @type table<integer, table<string, LibNavMesh.CompiledHeightfieldTile>>
local compiledTiles = {}
--- Registered tiles indexed by map ID, then tile index (tileY * 64 + tileX).
--- @type table<integer, table<integer, LibNavMesh.CompiledHeightfieldTile>>
local compiledTilesByIndex = {}
local adaptiveLevelMaps = setmetatable({}, { __mode = "k" }) --- @type table<LibNavMesh.CompiledHeightfieldTile, string> Adaptive level map of each tile.
local mapTileCounts = {} --- @type table<integer, integer> Registered tiles per map ID.
local mapClusterGraphCounts = {} --- @type table<integer, integer> Registered tiles with a cluster graph per map ID.
local hierarchicalMaps = {} --- @type table<integer, boolean> Maps whose every registered tile has a cluster graph.
local findPathCentroidCache = {} --- @type table<LibNavMesh.CompiledHeightfieldTile, table<integer, number[]>> Leaf centroids by tile and triangle ID.
local findPathGradientCache = {} --- @type table<LibNavMesh.CompiledHeightfieldTile, table<integer, number[]>> Leaf gradients by tile and triangle ID.

--- Check whether a value is a finite number.
--- @param value any Number value to check.
--- @return boolean isFinite True when the value is finite.
local function IsFiniteNumber(value)
    return type(value) == "number" and value == value and value ~= huge and value ~= -huge
end

--- Get the zero-based checkerboard height-sample index for a grid vertex.
--- @param gridX integer Exported X grid coordinate.
--- @param gridZ integer Exported Z grid coordinate.
--- @return integer? sampleIndex Zero-based sample index, or nil if the vertex is invalid.
local function GetHeightSampleIndex(gridX, gridZ)
    if gridX < 0 or gridX >= TILE_GRID_SIDE or gridZ < 0 or gridZ >= TILE_GRID_SIDE or (gridX + gridZ) % 2 ~= 0 then
        return nil
    end

        if gridZ % 2 == 0 then
        return floor(gridZ / 2) * TILE_HEIGHT_ROW_PAIR_SAMPLES + floor(gridX / 2)
    end
    return floor(gridZ / 2) * TILE_HEIGHT_ROW_PAIR_SAMPLES + TILE_HEIGHT_EVEN_ROW_SAMPLES + floor((gridX - 1) / 2)
end

--- Decode a height sample by its zero-based index.
--- @param tile LibNavMesh.CompiledHeightfieldTile Compiled tile containing the sample.
--- @param sampleIndex integer Zero-based sample index.
--- @return number? height Decoded exported height, or nil if the sample is absent.
local function GetHeightSampleByIndex(tile, sampleIndex)
    local byteIndex = sampleIndex * 2 + 1
    local lowByte, highByte = byte(tile.heightSamples, byteIndex, byteIndex + 1)
    if lowByte == nil or highByte == nil then
        return nil
    end

    local encodedHeight = lowByte + highByte * 256
    if encodedHeight == TILE_HEIGHT_ABSENT then
        return nil
    end
    return tile.heightMinimum + encodedHeight * tile.heightScale
end

--- Decode one height sample at an integer grid vertex.
--- @param tile LibNavMesh.CompiledHeightfieldTile Compiled tile containing the sample.
--- @param gridX integer Exported X grid coordinate.
--- @param gridZ integer Exported Z grid coordinate.
--- @return number? height Decoded exported height, or nil if the sample is absent.
local function GetHeightSample(tile, gridX, gridZ)
    local sampleIndex = GetHeightSampleIndex(gridX, gridZ)
    if sampleIndex == nil then
        return nil
    end

    return GetHeightSampleByIndex(tile, sampleIndex)
end

--- Return the adaptive level and aligned leaf origin for a fine cell.
--- @param tile LibNavMesh.CompiledHeightfieldTile Compiled tile.
--- @param cellX integer Fine cell X.
--- @param cellZ integer Fine cell Z.
--- @return integer level Quadtree level; zero means an original-resolution cell.
--- @return integer leafX Aligned fine-cell X origin.
--- @return integer leafZ Aligned fine-cell Z origin.
--- @return integer size Leaf size in fine cells per axis.
local function GetAdaptiveCell(tile, cellX, cellZ)
    local levelMap = adaptiveLevelMaps[tile]
    if not levelMap then
        return 0, cellX, cellZ, 1
    end

    local cellIndex = cellZ * TILE_CELLS_PER_AXIS + cellX
    local packed = byte(levelMap, floor(cellIndex / 2) + 1)
    local level = cellX % 2 == 0 and ADAPTIVE_LEVEL_LOW[packed] or ADAPTIVE_LEVEL_HIGH[packed]
    local size = ADAPTIVE_LEVEL_SIZES[level]
    local aligned = ADAPTIVE_LEVEL_ALIGNED[level]
    return level, aligned[cellX], aligned[cellZ], size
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
--- @param tile LibNavMesh.CompiledHeightfieldTile Tile data emitted by navmesh_compile.
--- @return boolean? success True on success; nil when validation fails.
--- @return LibNavMesh.RegisterTileErrorCode? errorCode Stable failure code, or nil on success.
--- @return string? message Diagnostic for a failure, or nil on success.
function LibNavMesh.RegisterTile(tile)
    local invalidTile = type(tile) ~= "table"
        or tile.schemaVersion ~= 1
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
        or tile.gridSide ~= TILE_GRID_SIDE
        or tile.triangleSlots ~= TILE_TRIANGLE_SLOTS
        or not IsFiniteNumber(tile.triangleCount)
        or tile.triangleCount < 1
        or tile.triangleCount > TILE_TRIANGLE_SLOTS
        or tile.triangleCount ~= floor(tile.triangleCount)
        or not IsFiniteNumber(tile.originX)
        or not IsFiniteNumber(tile.originZ)
        or not IsFiniteNumber(tile.gridStep)
        or abs(tile.gridStep - TILE_GRID_STEP) > TILE_GRID_STEP_TOLERANCE
        or not IsFiniteNumber(tile.heightMinimum)
        or not IsFiniteNumber(tile.heightScale)
        or tile.heightScale < 0
        or not IsFiniteNumber(tile.maxGridError)
        or tile.maxGridError > TILE_MAX_GRID_ERROR
        or type(tile.heightSamples) ~= "string"
        or #tile.heightSamples ~= TILE_HEIGHT_BYTE_COUNT
        or (tile.triangleCount == TILE_TRIANGLE_SLOTS
            and tile.trianglePresenceMask ~= nil
            and tile.trianglePresenceMask ~= FULL_TILE_PRESENCE_MASK)
        or (tile.triangleCount < TILE_TRIANGLE_SLOTS
            and (type(tile.trianglePresenceMask) ~= "string"
                or #tile.trianglePresenceMask ~= TILE_PRESENCE_BYTE_COUNT))
        or (tile.adaptiveLevelMap ~= nil
            and (type(tile.adaptiveLevelMap) ~= "string" or #tile.adaptiveLevelMap ~= ADAPTIVE_LEVEL_MAP_BYTE_COUNT))
        or (tile.clusterGraph ~= nil
            and (type(tile.clusterGraph) ~= "string" or #tile.clusterGraph < CLUSTER_GRAPH_HEADER_BYTES or tile.adaptiveLevelMap == nil))
    if invalidTile then
        return nil, "INVALID_ARGUMENT", "tile metadata or packed data does not match schema version 1"
    end

    local mapTiles = compiledTiles[tile.mapID]
    if not mapTiles then
        mapTiles = {}
        compiledTiles[tile.mapID] = mapTiles
    end

    local tileKey = tile.tileY .. "_" .. tile.tileX
    local existing = mapTiles[tileKey]
    if existing then
        local identical = existing.schemaVersion == tile.schemaVersion
            and existing.sourceProduct == tile.sourceProduct
            and existing.sourceBuild == tile.sourceBuild
            and existing.gridSide == tile.gridSide
            and existing.triangleSlots == tile.triangleSlots
            and existing.triangleCount == tile.triangleCount
            and existing.originX == tile.originX
            and existing.originZ == tile.originZ
            and existing.gridStep == tile.gridStep
            and existing.heightMinimum == tile.heightMinimum
            and existing.heightScale == tile.heightScale
            and existing.maxGridError == tile.maxGridError
            and existing.heightSamples == tile.heightSamples
            and existing.adaptiveLevelMap == tile.adaptiveLevelMap
            and existing.clusterGraph == tile.clusterGraph
            and (existing.trianglePresenceMask == tile.trianglePresenceMask
                or tile.triangleCount == TILE_TRIANGLE_SLOTS)
        if identical then
            return true
        end
        return nil, "DUPLICATE_TILE", "tile is already registered for this map ID"
    end

    mapTiles[tileKey] = tile
    local tilesByIndex = compiledTilesByIndex[tile.mapID]
    if not tilesByIndex then
        tilesByIndex = {}
        compiledTilesByIndex[tile.mapID] = tilesByIndex
    end
    tilesByIndex[tile.tileY * WORLD_TILES_PER_AXIS + tile.tileX] = tile
    if tile.adaptiveLevelMap then
        adaptiveLevelMaps[tile] = tile.adaptiveLevelMap
    end
    mapTileCounts[tile.mapID] = (mapTileCounts[tile.mapID] or 0) + 1
    if tile.clusterGraph then
        mapClusterGraphCounts[tile.mapID] = (mapClusterGraphCounts[tile.mapID] or 0) + 1
    end
    -- A cluster graph is only usable when it was compiled together with every neighboring tile.
    hierarchicalMaps[tile.mapID] = mapClusterGraphCounts[tile.mapID] == mapTileCounts[tile.mapID]
    return true
end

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

--- Stable error codes returned by pathfinding calls.
--- @alias LibNavMesh.FindPathErrorCode
---| "INVALID_ARGUMENT"
---| "NO_COVERAGE"
---| "NO_PATH"
---| "SEARCH_FAILED"

--- Test whether an aligned leaf triangle contains source terrain.
--- @param tile LibNavMesh.CompiledHeightfieldTile Compiled tile.
--- @param triangleID integer Canonical triangle ID.
--- @param level integer Adaptive leaf level.
--- @return boolean present Whether the triangle exists.
local function FindPathLeafIsPresent(tile, triangleID, level)
    if level > 0 or tile.trianglePresenceMask == nil then
        return true
    end
    local maskByte = byte(tile.trianglePresenceMask, floor(triangleID / 8) + 1)
    return maskByte ~= nil and floor(maskByte / (2 ^ (triangleID % 8))) % 2 == 1
end

--- Test whether a triangle slot contains source terrain.
--- @param tile LibNavMesh.CompiledHeightfieldTile Compiled tile.
--- @param triangleID integer Canonical triangle ID.
--- @return boolean present Whether the triangle exists.
local function FindPathTriangleIsPresent(tile, triangleID)
    local triangleType = floor(triangleID / TILE_TRIANGLES_PER_TYPE)
    local localTriangleID = triangleID - triangleType * TILE_TRIANGLES_PER_TYPE
    local cellZ = floor(localTriangleID / TILE_CELLS_PER_AXIS)
    local cellX = localTriangleID - cellZ * TILE_CELLS_PER_AXIS
    local level, leafX, leafZ, size = GetAdaptiveCell(tile, cellX, cellZ)
    if cellX ~= leafX or cellZ ~= leafZ then
        return false
    end
    return FindPathLeafIsPresent(tile, triangleID, level)
end

--- Return the terrain height gradient in exported X and Z for a present triangle.
--- @param tile LibNavMesh.CompiledHeightfieldTile Compiled tile.
--- @param triangleID integer Canonical triangle ID.
--- @return number? gradientX Height change per exported X unit, or nil if a height is missing.
--- @return number? gradientZ Height change per exported Z unit.
local function GetFindPathTriangleGradient(tile, triangleID)
    local tileCache = findPathGradientCache[tile]
    local gradient = tileCache and tileCache[triangleID]
    if gradient then
        return gradient[1], gradient[2]
    end

    local triangleType = floor(triangleID / TILE_TRIANGLES_PER_TYPE)
    local localTriangleID = triangleID - triangleType * TILE_TRIANGLES_PER_TYPE
    local cellZ = floor(localTriangleID / TILE_CELLS_PER_AXIS)
    local cellX = localTriangleID - cellZ * TILE_CELLS_PER_AXIS
    local level, leafX, leafZ, size = GetAdaptiveCell(tile, cellX, cellZ)
    if cellX ~= leafX or cellZ ~= leafZ then
        return nil
    end
    local deltas = FIND_PATH_GRADIENT_DELTAS[triangleType + 1]
    local sampleBase = cellZ * TILE_HEIGHT_ROW_PAIR_SAMPLES + cellX
    local offsets = FIND_PATH_HEIGHT_OFFSETS[level][triangleType + 1]
    local heightA = GetHeightSampleByIndex(tile, sampleBase + offsets[1])
    local heightB = GetHeightSampleByIndex(tile, sampleBase + offsets[2])
    local heightC = GetHeightSampleByIndex(tile, sampleBase + offsets[3])
    if heightA == nil or heightB == nil or heightC == nil then
        return nil
    end

    local ax = deltas[1] * tile.gridStep * size
    local az = deltas[2] * tile.gridStep * size
    local bx = deltas[3] * tile.gridStep * size
    local bz = deltas[4] * tile.gridStep * size
    local determinant = ax * bz - bx * az
    local gradientX = ((heightB - heightA) * bz - (heightC - heightA) * az) / determinant
    local gradientZ = (ax * (heightC - heightA) - bx * (heightB - heightA)) / determinant
    if not tileCache then
        tileCache = {}
        findPathGradientCache[tile] = tileCache
    end
    tileCache[triangleID] = { gradientX, gradientZ }
    return gradientX, gradientZ
end

--- Check walking direction on one triangle; steep downhill and level travel remain allowed.
--- @param tile LibNavMesh.CompiledHeightfieldTile Compiled tile.
--- @param triangleID integer Present canonical triangle ID.
--- @param deltaWorldX number Travel along WoW's vertical-on-map axis.
--- @param deltaWorldY number Travel along WoW's horizontal-on-map axis.
--- @return boolean? allowed Nil if the triangle has a missing height.
local function IsFindPathDirectionAllowed(tile, triangleID, deltaWorldX, deltaWorldY)
    local gradientX, gradientZ = GetFindPathTriangleGradient(tile, triangleID)
    if gradientX == nil or gradientZ == nil then
        return nil
    end
    local steep = gradientX * gradientX + gradientZ * gradientZ > MAX_UPHILL_GRADIENT_SQUARED
    local uphill = gradientX * deltaWorldY + gradientZ * deltaWorldX > 0
    return not (steep and uphill)
end

--- Return world planar coordinates for the centroid of a canonical triangle.
--- @param tile LibNavMesh.CompiledHeightfieldTile Compiled tile.
--- @param triangleID integer Canonical triangle ID.
--- @return number worldX Vertical-on-map world coordinate.
--- @return number worldY Horizontal-on-map world coordinate.
local function GetFindPathTriangleCentroid(tile, triangleID)
    local centroidCache = findPathCentroidCache[tile]
    local centroid = centroidCache and centroidCache[triangleID]
    if centroid then
        return centroid[1], centroid[2]
    end

    local triangleType = floor(triangleID / TILE_TRIANGLES_PER_TYPE)
    local localTriangleID = triangleID - triangleType * TILE_TRIANGLES_PER_TYPE
    local cellZ = floor(localTriangleID / TILE_CELLS_PER_AXIS)
    local cellX = localTriangleID - cellZ * TILE_CELLS_PER_AXIS
    local _, leafX, leafZ, size = GetAdaptiveCell(tile, cellX, cellZ)
    local gridX = leafX * 2 + FIND_PATH_CENTROID_X_SUM[triangleType + 1] / 3 * size
    local gridZ = leafZ * 2 + FIND_PATH_CENTROID_Z_SUM[triangleType + 1] / 3 * size

    local worldX = tile.originZ + gridZ * tile.gridStep
    local worldY = tile.originX + gridX * tile.gridStep
    if not centroidCache then
        centroidCache = {}
        findPathCentroidCache[tile] = centroidCache
    end
    centroidCache[triangleID] = { worldX, worldY }
    return worldX, worldY
end

--- Find a present triangle containing an endpoint.
--- @param tile LibNavMesh.CompiledHeightfieldTile Compiled tile.
--- @param worldPosition LibNavMesh.WorldPosition Endpoint to locate.
--- @return integer? triangleID Present triangle containing the endpoint.
local function FindContainingTerrainTriangle(tile, worldPosition)
    local gridX = (worldPosition.worldY - tile.originX) / tile.gridStep
    local gridZ = (worldPosition.worldX - tile.originZ) / tile.gridStep
    local tolerance = TILE_ENDPOINT_GRID_TOLERANCE
    if gridX < -tolerance or gridX > TILE_GRID_LAST + tolerance or gridZ < -tolerance or gridZ > TILE_GRID_LAST + tolerance then
        return nil
    end

    -- At shared boundaries, choose the containing triangle with the nearest centroid.
    local selectedTriangleID
    local selectedDistance = huge
    local cellX = min(floor(gridX / 2), TILE_CELLS_PER_AXIS - 1)
    local cellZ = min(floor(gridZ / 2), TILE_CELLS_PER_AXIS - 1)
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
                            local pattern = FIND_PATH_PATTERNS[triangleType + 1]
                            local x = (gridX - leafX * 2) / size
                            local z = (gridZ - leafZ * 2) / size
                            if GetTriangleWeights(x, z, pattern[1], pattern[2], pattern[3]) ~= nil and FindPathTriangleIsPresent(tile, triangleID) then
                                local centroidWorldX, centroidWorldY = GetFindPathTriangleCentroid(tile, triangleID)
                                local deltaWorldX = worldPosition.worldX - centroidWorldX
                                local deltaWorldY = worldPosition.worldY - centroidWorldY
                                local distance = deltaWorldX * deltaWorldX + deltaWorldY * deltaWorldY
                                if distance < selectedDistance then
                                    selectedDistance = distance
                                    selectedTriangleID = triangleID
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

--- @class LibNavMesh.FindPathHeap
--- @field [integer] integer Node keys in heap order.
--- @field scores number[] Estimated total cost at insertion, in heap order.

--- Push an A* state onto a binary min-heap.
--- @param heap LibNavMesh.FindPathHeap Heap of scored node keys.
--- @param node integer Node key to insert.
--- @param score number Estimated total cost.
local function PushFindPathHeap(heap, node, score)
    local scores = heap.scores
    local index = #heap + 1

    while index > 1 do
        local parent = floor(index / 2)
        if scores[parent] <= score then
            break
        end
        heap[index] = heap[parent]
        scores[index] = scores[parent]
        index = parent
    end
    heap[index] = node
    scores[index] = score
end

--- Pop the lowest estimated-score node from an A* heap.
--- @param heap LibNavMesh.FindPathHeap Heap of scored node keys.
--- @return integer? node Lowest-score node, or nil when empty.
local function PopFindPathHeap(heap)
    local size = #heap
    if size == 0 then
        return nil
    end
    local scores = heap.scores
    local result = heap[1]
    local last = heap[size]
    local lastScore = scores[size]
    heap[size] = nil
    scores[size] = nil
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
    return result
end

--- Read a little-endian unsigned 16-bit integer.
--- @param data string Packed bytes.
--- @param offset integer Zero-based byte offset.
--- @return integer value Decoded value.
local function ReadUInt16(data, offset)
    local low, high = byte(data, offset + 1, offset + 2)
    return low + high * 256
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

--- Read a little-endian unsigned 32-bit integer.
--- @param data string Packed bytes.
--- @param offset integer Zero-based byte offset.
--- @return integer value Decoded value.
local function ReadUInt32(data, offset)
    local byte1, byte2, byte3, byte4 = byte(data, offset + 1, offset + 4)
    return byte1 + byte2 * 256 + byte3 * 65536 + byte4 * 16777216
end

--- A route endpoint inside a leaf, used as a pseudo-node by portal searches.
--- @class LibNavMesh.SearchEndpoint
--- @field worldX number Position on the vertical-on-map axis.
--- @field worldY number Position on the horizontal-on-map axis.
--- @field leafKey integer Leaf containing the endpoint.

--- A leaf triangle as seen by one query, with its portals once they are enumerated.
--- @class LibNavMesh.SearchLeaf
--- @field cluster integer Global cluster index of the leaf.
--- @field steep boolean Whether uphill movement across the leaf is blocked.
--- @field gradientX number Height change per exported X unit.
--- @field gradientZ number Height change per exported Z unit.
--- @field portalKeys integer[]? Portals on the leaf's sides.
--- @field portalSides integer[]? Leaf side (1 to 3) holding each portal.

--- Per-query state shared by the portal searches of one route.
--- @class LibNavMesh.SearchContext
--- @field tiles table<integer, LibNavMesh.CompiledHeightfieldTile> Map tiles by tile index (tileY * 64 + tileX).
--- @field leaves table<integer, LibNavMesh.SearchLeaf|false> Leaves by leaf key, or false for a leaf without heights.
--- @field portalX table<integer, number> Portal midpoint on the vertical-on-map axis.
--- @field portalY table<integer, number> Portal midpoint on the horizontal-on-map axis.
--- @field portalLeafA table<integer, integer> Leaf key of the portal's owner, whose whole side is the shared edge.
--- @field portalSideA table<integer, integer> Owner side holding the portal.
--- @field portalLeafB table<integer, integer> Leaf key of the other leaf.
--- @field portalSideB table<integer, integer> Side of the other leaf holding the portal.
--- @field entrances table<integer, table> Cluster entrance midpoint and clusters by portal key, derived from the key alone.
--- @field endpoints table<integer, LibNavMesh.SearchEndpoint> Route origin and destination by pseudo-node key.
--- @field destination LibNavMesh.WorldPosition Route destination, for progress reports.
--- @field expanded integer Nodes expanded so far by every search of the query.
--- @field sliced boolean Whether to yield periodically.
--- @field reportProgress boolean? Whether yields carry progress data.

--- Return the leaf data for a leaf key, creating it on first use.
--- @param context LibNavMesh.SearchContext Query state.
--- @param leafKey integer Tile index * TILE_TRIANGLE_SLOTS + canonical triangle ID.
--- @return LibNavMesh.SearchLeaf|false leaf Leaf data, or false when the leaf has a missing height.
local function GetSearchLeaf(context, leafKey)
    local leaf = context.leaves[leafKey]
    if leaf ~= nil then
        return leaf
    end

    local triangleID = leafKey % TILE_TRIANGLE_SLOTS
    local tileIndex = (leafKey - triangleID) / TILE_TRIANGLE_SLOTS
    local gradientX, gradientZ = GetFindPathTriangleGradient(context.tiles[tileIndex], triangleID)
    if gradientX == nil or gradientZ == nil then
        context.leaves[leafKey] = false
        return false
    end
    local localTriangleID = triangleID % TILE_TRIANGLES_PER_TYPE
    local leafZ = floor(localTriangleID / TILE_CELLS_PER_AXIS)
    local leafX = localTriangleID - leafZ * TILE_CELLS_PER_AXIS
    leaf = {
        cluster = tileIndex * CLUSTERS_PER_TILE + floor(leafZ / CLUSTER_CELLS) * CLUSTERS_PER_AXIS + floor(leafX / CLUSTER_CELLS),
        steep = gradientX * gradientX + gradientZ * gradientZ > MAX_UPHILL_GRADIENT_SQUARED,
        gradientX = gradientX,
        gradientZ = gradientZ,
    }
    context.leaves[leafKey] = leaf
    return leaf
end

--- Record one portal of a leaf, registering the portal with the query on first sight.
--- The owner is the smaller leaf, or the one with the lower key when sizes match; the portal is the owner's whole side.
--- @param context LibNavMesh.SearchContext Query state.
--- @param leaf LibNavMesh.SearchLeaf Leaf whose portal list is being built.
--- @param leafKey integer Key of that leaf.
--- @param side integer Side of that leaf holding the portal.
--- @param size integer Leaf size in fine cells.
--- @param neighborKey integer Key of the leaf across the side.
--- @param neighborSide integer Side of the neighbor facing back.
--- @param neighborSize integer Neighbor size in fine cells.
--- @param tile LibNavMesh.CompiledHeightfieldTile Tile of the leaf.
--- @param leafX integer Leaf origin cell X.
--- @param leafZ integer Leaf origin cell Z.
--- @param neighborTile LibNavMesh.CompiledHeightfieldTile Tile of the neighbor.
--- @param neighborX integer Neighbor origin cell X.
--- @param neighborZ integer Neighbor origin cell Z.
--- @param entry integer[] Neighbor table entry of the leaf's side.
--- @param neighborEntry integer[] Neighbor table entry of the neighbor's side.
local function AddSearchPortal(context, leaf, leafKey, side, size, neighborKey, neighborSide, neighborSize,
                               tile, leafX, leafZ, neighborTile, neighborX, neighborZ, entry, neighborEntry)
    local ownerIsLeaf = size < neighborSize or (size == neighborSize and leafKey < neighborKey)
    local portalKey = ownerIsLeaf and leafKey * PORTAL_SIDE_SLOTS + side or neighborKey * PORTAL_SIDE_SLOTS + neighborSide
    if not context.portalX[portalKey] then
        if ownerIsLeaf then
            context.portalX[portalKey] = tile.originZ + (leafZ * 4 + entry[5] * size) * tile.gridStep / 2
            context.portalY[portalKey] = tile.originX + (leafX * 4 + entry[4] * size) * tile.gridStep / 2
            context.portalLeafA[portalKey], context.portalSideA[portalKey] = leafKey, side
            context.portalLeafB[portalKey], context.portalSideB[portalKey] = neighborKey, neighborSide
        else
            context.portalX[portalKey] = neighborTile.originZ + (neighborZ * 4 + neighborEntry[5] * neighborSize) * neighborTile.gridStep / 2
            context.portalY[portalKey] = neighborTile.originX + (neighborX * 4 + neighborEntry[4] * neighborSize) * neighborTile.gridStep / 2
            context.portalLeafA[portalKey], context.portalSideA[portalKey] = neighborKey, neighborSide
            context.portalLeafB[portalKey], context.portalSideB[portalKey] = leafKey, side
        end
    end
    local count = #leaf.portalKeys + 1
    leaf.portalKeys[count] = portalKey
    leaf.portalSides[count] = side
end

--- Enumerate the portals on every side of a leaf, across tile seams and resolution changes.
--- @param context LibNavMesh.SearchContext Query state.
--- @param leafKey integer Leaf to enumerate.
--- @param leaf LibNavMesh.SearchLeaf Its leaf data; receives portalKeys and portalSides.
local function CollectSearchPortals(context, leafKey, leaf)
    leaf.portalKeys, leaf.portalSides = {}, {}
    local tiles = context.tiles
    local triangleID = leafKey % TILE_TRIANGLE_SLOTS
    local tileIndex = (leafKey - triangleID) / TILE_TRIANGLE_SLOTS
    local tile = tiles[tileIndex]
    local tileBase = leafKey - triangleID
    local triangleType = floor(triangleID / TILE_TRIANGLES_PER_TYPE)
    local localTriangleID = triangleID - triangleType * TILE_TRIANGLES_PER_TYPE
    local leafZ = floor(localTriangleID / TILE_CELLS_PER_AXIS)
    local leafX = localTriangleID - leafZ * TILE_CELLS_PER_AXIS
    local level, _, _, size = GetAdaptiveCell(tile, leafX, leafZ)
    local entries = FIND_PATH_NEIGHBORS[triangleType + 1]

    for side = 1, 3 do
        local entry = entries[side]
        local neighborType, deltaX, deltaZ = entry[1], entry[2], entry[3]
        if deltaX == 0 and deltaZ == 0 then
            local neighborID = neighborType * TILE_TRIANGLES_PER_TYPE + leafZ * TILE_CELLS_PER_AXIS + leafX
            if FindPathLeafIsPresent(tile, neighborID, level) and GetSearchLeaf(context, tileBase + neighborID) then
                local neighborSide = FIND_PATH_FACING_SIDE[neighborType + 1][triangleType + 1]
                AddSearchPortal(context, leaf, leafKey, side, size, tileBase + neighborID, neighborSide, size,
                    tile, leafX, leafZ, tile, leafX, leafZ, entry, FIND_PATH_NEIGHBORS[neighborType + 1][neighborSide])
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
                local neighborTile, neighborTileIndex = tile, tileIndex --- @type LibNavMesh.CompiledHeightfieldTile?, integer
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
                    local neighborLevel, neighborX, neighborZ, neighborSize = GetAdaptiveCell(neighborTile, fineX, fineZ)
                    local neighborID = neighborType * TILE_TRIANGLES_PER_TYPE + neighborZ * TILE_CELLS_PER_AXIS + neighborX
                    local neighborKey = neighborTileIndex * TILE_TRIANGLE_SLOTS + neighborID
                    nextSegment = min(last, (horizontal and neighborZ or neighborX) + neighborSize)
                    -- A fine cell inside a merged leaf resolves to the leaf, whose own level-map entry decides its presence.
                    local present
                    if fineX == neighborX and fineZ == neighborZ then
                        present = FindPathLeafIsPresent(neighborTile, neighborID, neighborLevel)
                    else
                        present = FindPathTriangleIsPresent(neighborTile, neighborID)
                    end
                    if neighborID ~= previousNeighborID and present and GetSearchLeaf(context, neighborKey) then
                        AddSearchPortal(context, leaf, leafKey, side, size, neighborKey, neighborSide, neighborSize,
                            tile, leafX, leafZ, neighborTile, neighborX, neighborZ, entry, neighborEntry)
                    end
                    previousNeighborID = neighborID
                end
                segment = nextSegment
            end
        end
    end
end

--- Make sure a portal known only by its key is registered with the query.
--- @param context LibNavMesh.SearchContext Query state.
--- @param portalKey integer Portal key: owner leaf key * 4 + owner side.
--- @return boolean known Whether the portal exists in the loaded terrain.
local function EnsureSearchPortal(context, portalKey)
    if context.portalX[portalKey] then
        return true
    end
    local side = portalKey % PORTAL_SIDE_SLOTS
    local ownerKey = (portalKey - side) / PORTAL_SIDE_SLOTS
    local triangleID = ownerKey % TILE_TRIANGLE_SLOTS
    if not context.tiles[(ownerKey - triangleID) / TILE_TRIANGLE_SLOTS] then
        return false
    end
    local owner = GetSearchLeaf(context, ownerKey)
    if owner and not owner.portalKeys then
        CollectSearchPortals(context, ownerKey, owner)
    end
    return context.portalX[portalKey] ~= nil
end

--- Return the midpoint and both clusters of a portal from its key alone, without enumerating leaves.
--- @param context LibNavMesh.SearchContext Query state.
--- @param portalKey integer Portal key: owner leaf key * 4 + owner side.
--- @return number? worldX Midpoint on the vertical-on-map axis, or nil if the owner's tile is not loaded.
--- @return number? worldY Midpoint on the horizontal-on-map axis.
--- @return integer? clusterA Cluster of the owner leaf.
--- @return integer? clusterB Cluster of the leaf across the owner's side, or nil if its tile is not loaded.
local function GetEntranceInfo(context, portalKey)
    local entrance = context.entrances[portalKey]
    if entrance then
        return entrance[1], entrance[2], entrance[3], entrance[4]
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
    local triangleType = floor(triangleID / TILE_TRIANGLES_PER_TYPE)
    local localTriangleID = triangleID - triangleType * TILE_TRIANGLES_PER_TYPE
    local leafZ = floor(localTriangleID / TILE_CELLS_PER_AXIS)
    local leafX = localTriangleID - leafZ * TILE_CELLS_PER_AXIS
    local _, _, _, size = GetAdaptiveCell(tile, leafX, leafZ)
    local entry = FIND_PATH_NEIGHBORS[triangleType + 1][side]
    local worldX = tile.originZ + (leafZ * 4 + entry[5] * size) * tile.gridStep / 2
    local worldY = tile.originX + (leafX * 4 + entry[4] * size) * tile.gridStep / 2
    local clusterA = tileIndex * CLUSTERS_PER_TILE + floor(leafZ / CLUSTER_CELLS) * CLUSTERS_PER_AXIS + floor(leafX / CLUSTER_CELLS)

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
            clusterB = neighborTileIndex * CLUSTERS_PER_TILE + floor(neighborZ / CLUSTER_CELLS) * CLUSTERS_PER_AXIS
                + floor(neighborX / CLUSTER_CELLS)
        else
            clusterB = nil
        end
    end
    context.entrances[portalKey] = { worldX, worldY, clusterA, clusterB }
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
--- @return table<integer, number> distance Cost of every reached node.
--- @return table<integer, integer> parent Previous node of every reached node.
local function SearchPortalGraph(context, cluster, reverse, source, target)
    local portalX, portalY = context.portalX, context.portalY
    local portalLeafA, portalSideA = context.portalLeafA, context.portalSideA
    local portalLeafB, portalSideB = context.portalLeafB, context.portalSideB
    local endpoints = context.endpoints
    local targetEndpoint = target and endpoints[target]
    local targetX, targetY
    if target then
        targetX = targetEndpoint and targetEndpoint.worldX or portalX[target]
        targetY = targetEndpoint and targetEndpoint.worldY or portalY[target]
    end

    local distance, parent, closed = { [source] = 0 }, {}, {}
    local heap = { scores = {} } --- @type LibNavMesh.FindPathHeap
    PushFindPathHeap(heap, source, 0)

    -- Reused per expanded node: the current node, its position and cost.
    local current, currentX, currentY, currentCost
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
            PushFindPathHeap(heap, node, score)
        end
    end

    -- Expand the node through one of its leaves; enteredSide is the leaf side holding the node, or 0 for an endpoint.
    local function ExpandThroughLeaf(leafKey, enteredSide)
        local leaf = GetSearchLeaf(context, leafKey)
        if not leaf or (cluster and leaf.cluster ~= cluster) then
            return
        end
        if not leaf.portalKeys then
            CollectSearchPortals(context, leafKey, leaf)
        end

        local steep, gradientX, gradientZ = leaf.steep, leaf.gradientX, leaf.gradientZ
        local keys, sides = leaf.portalKeys --[[@as integer[] ]], leaf.portalSides --[[@as integer[] ]]
        for index = 1, #keys do
            local node = keys[index]
            if sides[index] ~= enteredSide and not closed[node] then
                local nodeX, nodeY = portalX[node], portalY[node]
                local deltaX, deltaY = nodeX - currentX, nodeY - currentY
                local uphill = gradientX * deltaY + gradientZ * deltaX
                if not steep or (reverse and uphill >= 0 or not reverse and uphill <= 0) then
                    Relax(node, nodeX, nodeY, sqrt(deltaX * deltaX + deltaY * deltaY))
                end
            end
        end
        if targetEndpoint and targetEndpoint.leafKey == leafKey and not closed[target] then
            local deltaX, deltaY = targetX - currentX, targetY - currentY
            local uphill = gradientX * deltaY + gradientZ * deltaX
            if not steep or (reverse and uphill >= 0 or not reverse and uphill <= 0) then
                Relax(target, targetX, targetY, sqrt(deltaX * deltaX + deltaY * deltaY))
            end
        end
    end

    while true do
        current = PopFindPathHeap(heap)
        if current == nil or current == target then
            break
        end
        if not closed[current] then
            closed[current] = true
            currentCost = distance[current]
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
                ExpandThroughLeaf(portalLeafA[current], portalSideA[current])
                ExpandThroughLeaf(portalLeafB[current], portalSideB[current])
            end
        end
    end
    return distance, parent
end

--- Decoded entrances of one cluster of a compiled tile.
--- @class LibNavMesh.ClusterBlock
--- @field keys integer[] Entrance portal keys.
--- @field indexOf table<integer, integer> Entrance index by portal key.
--- @field rows integer[] Zero-based byte offset of each entrance's edge list.
--- @field reaches integer[] Mask of the hubs each entrance can walk to.
--- @field reachedBy integer[] Mask of the hubs that can walk to each entrance.
--- @field inHub boolean[] Whether each entrance belongs to a hub.

-- Decoded cluster graph blocks by tile and local cluster index.
local clusterBlockCache = setmetatable({}, { __mode = "k" }) --- @type table<LibNavMesh.CompiledHeightfieldTile, table<integer, LibNavMesh.ClusterBlock>>

--- Return the decoded entrance list of a cluster, or nil if its tile has no cluster graph.
--- @param tiles table<integer, LibNavMesh.CompiledHeightfieldTile> Map tiles by tile index.
--- @param cluster integer Global cluster index.
--- @return LibNavMesh.ClusterBlock? block Decoded entrances.
--- @return string? data Packed cluster graph of the tile.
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
        local offset = ReadUInt32(data, localCluster * 4)
        local count = ReadUInt16(data, offset)
        offset = offset + 2
        block = { keys = {}, indexOf = {}, rows = {}, reaches = {}, reachedBy = {}, inHub = {} }
        for index = 1, count do
            local key = ReadUInt32(data, offset)
            block.keys[index], block.indexOf[key] = key, index
            offset = offset + 4
        end
        for index = 1, count do
            local reaches, reachedBy = ReadUInt16(data, offset), ReadUInt16(data, offset + 2)
            -- An entrance that reaches a hub and is reached from it belongs to that hub.
            block.reaches[index], block.reachedBy[index] = reaches, reachedBy
            block.inHub[index] = HubMasksIntersect(reaches, reachedBy)
            offset = offset + 4
        end
        for index = 1, count do
            block.rows[index] = offset
            offset = offset + 2 + ReadUInt16(data, offset) * 4
        end
        tileBlocks[localCluster] = block
    end
    return block, data
end

--- Find the sequence of cluster entrances from the origin to the destination over the precomputed cluster graph.
--- @param context LibNavMesh.SearchContext Query state.
--- @param originCluster integer Cluster containing the origin.
--- @param destinationCluster integer Cluster containing the destination.
--- @param fromOrigin table<integer, number> Costs from the origin to nodes of its cluster.
--- @param toDestination table<integer, number> Costs from nodes of the destination's cluster to the destination.
--- @param avoidHubs boolean Whether to skip hub entrances, which no route can use when no hub links the endpoints.
--- @return integer[]? hops Nodes from the origin to the destination, or nil if the cluster graph has no route.
--- @return integer[]? hopClusters Cluster in which each hop is walked, indexed by the hop's end.
local function SearchClusterGraph(context, originCluster, destinationCluster, fromOrigin, toDestination, avoidHubs)
    local tiles, destination = context.tiles, context.destination
    local distance, parent, parentCluster, closed = { [FIND_PATH_ORIGIN] = 0 }, {}, {}, {}
    local heap = { scores = {} } --- @type LibNavMesh.FindPathHeap
    PushFindPathHeap(heap, FIND_PATH_ORIGIN, 0)

    local current
    local function Relax(node, cost, cluster)
        local known = distance[node]
        if closed[node] or (known and cost >= known) then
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
        PushFindPathHeap(heap, node, cost + sqrt(deltaX * deltaX + deltaY * deltaY))
    end

    while true do
        current = PopFindPathHeap(heap)
        if current == nil or current == FIND_PATH_DESTINATION then
            break
        end
        if not closed[current] then
            closed[current] = true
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

            local currentCost = distance[current]
            if current == FIND_PATH_ORIGIN then
                local block = GetClusterBlock(tiles, originCluster)
                if block then
                    for index = 1, #block.keys do
                        local cost = fromOrigin[block.keys[index]]
                        if cost and not (avoidHubs and block.inHub[index]) then
                            Relax(block.keys[index], cost, originCluster)
                        end
                    end
                end
                if originCluster == destinationCluster then
                    -- A route that stays in the cluster passes some portal reached from both endpoints.
                    for node, cost in pairs(fromOrigin) do
                        local remaining = toDestination[node]
                        if remaining then
                            Relax(FIND_PATH_DESTINATION, cost + remaining, originCluster)
                        end
                    end
                end
            else
                local _, _, clusterA, clusterB = GetEntranceInfo(context, current)
                for which = 1, 2 do
                    local cluster = which == 1 and clusterA or clusterB
                    local block, data = nil, nil
                    if cluster and (which == 1 or cluster ~= clusterA) then
                        block, data = GetClusterBlock(tiles, cluster)
                    end
                    local index = block and data and block.indexOf[current]
                    if block and data and index then
                        local offset = block.rows[index]
                        local keys, inHub = block.keys, block.inHub
                        for edgeOffset = offset + 2, offset + ReadUInt16(data, offset) * 4 - 2, 4 do
                            local targetLow, targetHigh, costLow, costHigh = byte(data, edgeOffset + 1, edgeOffset + 4)
                            local target = targetLow + targetHigh * 256 + 1
                            if not (avoidHubs and inHub[target]) then
                                Relax(keys[target], currentCost + (costLow + costHigh * 256) * CLUSTER_COST_SCALE, cluster)
                            end
                        end
                    end
                    if cluster == destinationCluster and toDestination[current] then
                        Relax(FIND_PATH_DESTINATION, currentCost + toDestination[current], cluster)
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

--- Test whether walking a straight segment stays on present terrain and never climbs a steep triangle.
--- The walk visits each leaf the segment crosses and splits it at the leaf's diagonals, so the cost follows the mesh resolution.
--- @param mapTiles table<string, LibNavMesh.CompiledHeightfieldTile> Compiled tiles of the map.
--- @param startX number Segment start on the vertical-on-map axis.
--- @param startY number Segment start on the horizontal-on-map axis.
--- @param endX number Segment end on the vertical-on-map axis.
--- @param endY number Segment end on the horizontal-on-map axis.
--- @return boolean walkable Whether the whole segment is allowed.
local function IsSegmentInteriorWalkable(mapTiles, startX, startY, endX, endY)
    local deltaX, deltaY = endX - startX, endY - startY
    local length = sqrt(deltaX * deltaX + deltaY * deltaY)
    if length < PATH_SMOOTH_PROBE_STEP then
        return true
    end

    local probeStep = PATH_SMOOTH_PROBE_STEP / length
    local crossingTolerance = PATH_SMOOTH_CROSSING_TOLERANCE / length
    local tile --- @type LibNavMesh.CompiledHeightfieldTile?
    local progress = 0
    -- A segment ending on a leaf boundary must not be checked against the leaf beyond it, which rounding can leave a vanishing piece of.
    while progress < 1 - crossingTolerance do
        local probe = min(1, progress + probeStep)
        local worldX, worldY = startX + probe * deltaX, startY + probe * deltaY
        local gridX, gridZ
        if tile then
            gridX, gridZ = (worldY - tile.originX) / tile.gridStep, (worldX - tile.originZ) / tile.gridStep
        end
        if not tile or gridX < 0 or gridX >= TILE_GRID_LAST or gridZ < 0 or gridZ >= TILE_GRID_LAST then
            tile = mapTiles[floor(WORLD_TILE_CENTER - worldY / TILE_SIZE) .. "_" .. floor(WORLD_TILE_CENTER - worldX / TILE_SIZE)]
            if not tile then
                return (1 - progress) * length < PATH_SMOOTH_EDGE_TOLERANCE
            end
            gridX, gridZ = (worldY - tile.originX) / tile.gridStep, (worldX - tile.originZ) / tile.gridStep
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
            local neighbor = (neighborY ~= tile.tileY or neighborX ~= tile.tileX) and mapTiles[neighborY .. "_" .. neighborX]
            if neighbor then
                tile = neighbor
                gridX, gridZ = (worldY - tile.originX) / tile.gridStep, (worldX - tile.originZ) / tile.gridStep
            end

            -- Neighboring tile grids leave a hair-wide gap at seams, which only touches the seam: resume where the segment enters this grid.
            local gridDeltaX, gridDeltaZ = deltaY / tile.gridStep, deltaX / tile.gridStep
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
            if enter > progress and (min(enter, 1) - progress) * length <= PATH_SMOOTH_SEAM_TOLERANCE * tile.gridStep then
                if enter >= 1 - crossingTolerance then
                    return true
                end
                progress = enter
                probe = min(1, progress + probeStep)
                worldX, worldY = startX + probe * deltaX, startY + probe * deltaY
                gridX, gridZ = (worldY - tile.originX) / tile.gridStep, (worldX - tile.originZ) / tile.gridStep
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
        end

        local _, leafX, leafZ, size = GetAdaptiveCell(tile, min(floor(gridX / 2), TILE_LAST_CELL), min(floor(gridZ / 2), TILE_LAST_CELL))
        local gridDeltaX, gridDeltaZ = deltaY / tile.gridStep, deltaX / tile.gridStep
        local leafGridX, leafGridZ = leafX * 2, leafZ * 2
        local exit = 1 - probe
        if gridDeltaX > 0 then
            exit = min(exit, (leafGridX + size * 2 - gridX) / gridDeltaX)
        elseif gridDeltaX < 0 then
            exit = min(exit, (leafGridX - gridX) / gridDeltaX)
        end
        if gridDeltaZ > 0 then
            exit = min(exit, (leafGridZ + size * 2 - gridZ) / gridDeltaZ)
        elseif gridDeltaZ < 0 then
            exit = min(exit, (leafGridZ - gridZ) / gridDeltaZ)
        end
        local leafEnd = probe + max(exit, probeStep)

        -- Leaf-local offsets from the center; both diagonals of the leaf split it into its four triangles.
        local offsetX, offsetZ = (gridX - leafGridX) / size - 1, (gridZ - leafGridZ) / size - 1
        local slopeX, slopeZ = gridDeltaX / size, gridDeltaZ / size
        -- A crossing at either end of the piece only touches a diagonal, such as a segment ending on the portal between two triangles;
        -- rounding would otherwise leave a vanishing piece on the diagonal that is checked against the triangle beyond it.
        local bounds = { progress, nil, nil, min(leafEnd, 1) }
        local first, last = progress + crossingTolerance, bounds[4] - crossingTolerance
        local count = 1
        if abs(slopeX - slopeZ) > PARALLEL_EPSILON then
            local crossing = probe + (offsetZ - offsetX) / (slopeX - slopeZ)
            if crossing > first and crossing < last then
                count = count + 1
                bounds[count] = crossing
            end
        end
        if abs(slopeX + slopeZ) > PARALLEL_EPSILON then
            local crossing = probe - (offsetX + offsetZ) / (slopeX + slopeZ)
            if crossing > first and crossing < last then
                count = count + 1
                bounds[count] = crossing
                if count == 3 and bounds[2] > bounds[3] then
                    bounds[2], bounds[3] = bounds[3], bounds[2]
                end
            end
        end
        bounds[count + 1] = bounds[4]

        for index = 1, count do
            local middle = (bounds[index] + bounds[index + 1]) / 2 - probe
            local x, z = offsetX + middle * slopeX, offsetZ + middle * slopeZ
            local absX, absZ = abs(x), abs(z)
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
                    local triangleID = triangleType * TILE_TRIANGLES_PER_TYPE + leafZ * TILE_CELLS_PER_AXIS + leafX
                    if not FindPathTriangleIsPresent(tile, triangleID) or not IsFindPathDirectionAllowed(tile, triangleID, deltaX, deltaY) then
                        return false
                    end
                end
            end
        end
        progress = bounds[count + 1]
    end
    return true
end

--- Test whether a straight segment is walkable, treating a segment that lies on a leaf boundary as touching both sides.
--- A segment along a cell line borders the leaves on both sides of it, so it is also checked slightly to each side.
--- @param mapTiles table<string, LibNavMesh.CompiledHeightfieldTile> Compiled tiles of the map.
--- @param startX number Segment start on the vertical-on-map axis.
--- @param startY number Segment start on the horizontal-on-map axis.
--- @param endX number Segment end on the vertical-on-map axis.
--- @param endY number Segment end on the horizontal-on-map axis.
--- @return boolean walkable Whether the whole segment is allowed.
local function IsSegmentWalkable(mapTiles, startX, startY, endX, endY)
    if not IsSegmentInteriorWalkable(mapTiles, startX, startY, endX, endY) then
        return false
    end

    local tile = mapTiles[floor(WORLD_TILE_CENTER - startY / TILE_SIZE) .. "_" .. floor(WORLD_TILE_CENTER - startX / TILE_SIZE)]
    if not tile then
        return true
    end
    local offset = PATH_BOUNDARY_OFFSET
    if abs(endX - startX) <= PATH_BOUNDARY_TOLERANCE then
        local half = (startX - tile.originZ) / tile.gridStep / 2
        if abs(half - floor(half + 0.5)) * 2 * tile.gridStep <= PATH_BOUNDARY_TOLERANCE then
            return IsSegmentInteriorWalkable(mapTiles, startX + offset, startY, endX + offset, endY)
                and IsSegmentInteriorWalkable(mapTiles, startX - offset, startY, endX - offset, endY)
        end
    elseif abs(endY - startY) <= PATH_BOUNDARY_TOLERANCE then
        local half = (startY - tile.originX) / tile.gridStep / 2
        if abs(half - floor(half + 0.5)) * 2 * tile.gridStep <= PATH_BOUNDARY_TOLERANCE then
            return IsSegmentInteriorWalkable(mapTiles, startX, startY + offset, endX, endY + offset)
                and IsSegmentInteriorWalkable(mapTiles, startX, startY - offset, endX, endY - offset)
        end
    end
    return true
end

--- Drop waypoints that a straight, walkable segment makes unnecessary.
--- @param path LibNavMesh.Waypoints Route waypoints.
--- @param mapTiles table<string, LibNavMesh.CompiledHeightfieldTile> Compiled tiles of the map.
--- @param context LibNavMesh.SearchContext Query state, for yielding.
--- @param exhaustive boolean? Whether to try every later waypoint, since reachability is not monotonic along a route.
--- @return LibNavMesh.Waypoints smoothed Route with redundant waypoints removed.
local function SmoothPass(path, mapTiles, context, exhaustive)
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
        return IsSegmentWalkable(mapTiles, a.worldX, a.worldY, b.worldX, b.worldY)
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
--- @param mapTiles table<string, LibNavMesh.CompiledHeightfieldTile> Compiled tiles of the map.
--- @param context LibNavMesh.SearchContext Query state, for yielding.
--- @return LibNavMesh.Waypoints smoothed Route with redundant waypoints removed.
local function SmoothPath(path, mapTiles, context)
    return SmoothPass(SmoothPass(path, mapTiles, context), mapTiles, context, true)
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

    local originTriangleID = FindContainingTerrainTriangle(tile, origin)
    local destinationTriangleID = FindContainingTerrainTriangle(destinationTile, destination)
    if not originTriangleID or not destinationTriangleID then
        return nil, "NO_PATH", "one or both endpoints are not on present terrain"
    end

    local tiles = compiledTilesByIndex[origin.mapID]
    local originLeafKey = (tile.tileY * WORLD_TILES_PER_AXIS + tile.tileX) * TILE_TRIANGLE_SLOTS + originTriangleID
    local destinationLeafKey = (destinationTile.tileY * WORLD_TILES_PER_AXIS + destinationTile.tileX) * TILE_TRIANGLE_SLOTS + destinationTriangleID
    --- @type LibNavMesh.SearchContext
    local context = {
        tiles = tiles,
        leaves = {},
        portalX = {},
        portalY = {},
        portalLeafA = {},
        portalSideA = {},
        portalLeafB = {},
        portalSideB = {},
        entrances = {},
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
        return nil, "NO_PATH", "terrain triangle has a missing height sample"
    end

    -- Cheaply reject a destination that no neighboring leaf may walk into, such as a steep peak.
    if originLeafKey ~= destinationLeafKey then
        CollectSearchPortals(context, destinationLeafKey, destinationLeaf)
        local enterable = false
        local keys = destinationLeaf.portalKeys --[[@as integer[] ]]
        for index = 1, #keys do
            local portalKey = keys[index]
            local deltaX = destination.worldX - context.portalX[portalKey]
            local deltaY = destination.worldY - context.portalY[portalKey]
            local uphill = destinationLeaf.gradientX * deltaY + destinationLeaf.gradientZ * deltaX
            if not destinationLeaf.steep or uphill <= 0 then
                enterable = true
                break
            end
        end
        if not enterable then
            return nil, "NO_PATH", "no permitted walking transition enters the destination triangle"
        end
    end

    local nodes --- @type integer[]?
    if originLeafKey == destinationLeafKey then
        nodes = { FIND_PATH_ORIGIN, FIND_PATH_DESTINATION }
    elseif hierarchicalMaps[origin.mapID] then
        local originCluster, destinationCluster = originLeaf.cluster, destinationLeaf.cluster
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
                        originReaches = UnionHubMasks(originReaches, originBlock.reaches[index])
                    end
                end
            end
            local destinationBlock = GetClusterBlock(tiles, destinationCluster)
            if destinationBlock then
                for index = 1, #destinationBlock.keys do
                    if toDestination[destinationBlock.keys[index]] then
                        destinationReachedBy = UnionHubMasks(destinationReachedBy, destinationBlock.reachedBy[index])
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
            if IsSegmentWalkable(mapTiles, fromX, fromY, toX, toY) then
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
    path = SmoothPath(path, mapTiles, context)

    -- Never return a route that leaves present terrain or climbs a steep triangle.
    for index = 2, #path do
        local from, to = path[index - 1], path[index]
        if not IsSegmentWalkable(mapTiles, from.worldX, from.worldY, to.worldX, to.worldY) then
            return nil, "NO_PATH", "the found route failed walkability verification"
        end
    end
    return CreatePathHandle(path), nil
end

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
    local debugPathHandle --- @type LibNavMesh.PathDisplayHandle? Route shown by the debug route command.

    --- Clear the debug-only route.
    local function ClearDebugOverlay()
        if debugPathHandle then
            LibNavMesh.HidePath(debugPathHandle)
            debugPathHandle = nil
        end
    end

    --- Display a debug route without affecting other consumers.
    --- @param path LibNavMesh.PathHandle Route to display.
    --- @return boolean? success True on success.
    --- @return LibNavMesh.SetDestinationErrorCode? errorCode Stable failure code.
    --- @return string? message Diagnostic failure message.
    local function SetDebugPath(path)
        local handle, errorCode, message = LibNavMesh.ShowPath(path)
        if not handle then
            return nil, errorCode, message
        end
        ClearDebugOverlay()
        debugPathHandle = handle
        return true
    end

    --- Interpolated height and presence at a point on a compiled terrain triangle.
    --- @class LibNavMesh.CompiledTerrainSample
    --- @field triangleID integer Zero-based canonical triangle ID.
    --- @field gridX number Fractional grid coordinate in exported X.
    --- @field gridZ number Fractional grid coordinate in exported Z.
    --- @field height number? Interpolated exported height, or nil if a corner sample is absent.
    --- @field surfaceSlopeDegrees number? Unsigned steepest angle of the triangle surface.
    --- @field present boolean Whether the triangle exists in the source terrain.

    --- Canonical triangle corner coordinates within a two-by-two grid cell.
    --- @type integer[][][]
    local TRIANGLE_PATTERNS = {
        { { 1, 1 }, { 2, 0 }, { 2, 2 } },
        { { 0, 2 }, { 1, 1 }, { 2, 2 } },
        { { 0, 0 }, { 0, 2 }, { 1, 1 } },
        { { 0, 0 }, { 1, 1 }, { 2, 0 } },
    }

    --- Query the registered terrain triangle beneath an exported world position.
    --- @param worldPosition LibNavMesh.WorldPosition Planar exported position.
    --- @return LibNavMesh.CompiledTerrainSample? sample Interpolated terrain sample, or nil on failure.
    --- @return string? errorMessage Why the position could not be sampled.
    local function QueryCompiledTerrain(worldPosition)
        local tileY = floor(WORLD_TILE_CENTER - worldPosition.worldY / TILE_SIZE)
        local tileX = floor(WORLD_TILE_CENTER - worldPosition.worldX / TILE_SIZE)
        local mapTiles = compiledTiles[worldPosition.mapID]
        local tile = mapTiles and mapTiles[tileY .. "_" .. tileX]
        if not tile then
            return nil, format("compiled tile_%d_%d is not loaded for map ID %d", tileY, tileX, worldPosition.mapID)
        end

        local gridX = (worldPosition.worldY - tile.originX) / tile.gridStep
        local gridZ = (worldPosition.worldX - tile.originZ) / tile.gridStep
        local gridTolerance = TILE_ENDPOINT_GRID_TOLERANCE
        local outsideGrid = gridX < -gridTolerance or gridX > TILE_GRID_LAST + gridTolerance
            or gridZ < -gridTolerance or gridZ > TILE_GRID_LAST + gridTolerance
        if outsideGrid then
            return nil, "position falls outside the compiled tile grid"
        end
        gridX = max(0, min(TILE_GRID_LAST, gridX))
        gridZ = max(0, min(TILE_GRID_LAST, gridZ))

        local cellX = min(floor(gridX / 2), TILE_CELLS_PER_AXIS - 1)
        local cellZ = min(floor(gridZ / 2), TILE_CELLS_PER_AXIS - 1)
        local localX = gridX - cellX * 2
        local localZ = gridZ - cellZ * 2
        local selectedSample --- @type LibNavMesh.CompiledTerrainSample?
        local selectedScore = -1
        for triangleType, pattern in ipairs(TRIANGLE_PATTERNS) do
            local a = pattern[1]
            local b = pattern[2]
            local c = pattern[3]
            local weightA, weightB, weightC = GetTriangleWeights(localX, localZ, a, b, c)
            if weightA ~= nil then
                local triangleID = (triangleType - 1) * TILE_TRIANGLES_PER_TYPE + cellZ * TILE_CELLS_PER_AXIS + cellX
                local present = FindPathTriangleIsPresent(tile, triangleID)
                local heightA = GetHeightSample(tile, cellX * 2 + a[1], cellZ * 2 + a[2])
                local heightB = GetHeightSample(tile, cellX * 2 + b[1], cellZ * 2 + b[2])
                local heightC = GetHeightSample(tile, cellX * 2 + c[1], cellZ * 2 + c[2])
                local height
                local surfaceSlopeDegrees
                if heightA ~= nil and heightB ~= nil and heightC ~= nil then
                    height = weightA * heightA + weightB * heightB + weightC * heightC
                    local deltaAX = (b[1] - a[1]) * tile.gridStep
                    local deltaAZ = (b[2] - a[2]) * tile.gridStep
                    local deltaBX = (c[1] - a[1]) * tile.gridStep
                    local deltaBZ = (c[2] - a[2]) * tile.gridStep
                    local deltaAH = heightB - heightA
                    local deltaBH = heightC - heightA
                    local determinant = deltaAX * deltaBZ - deltaBX * deltaAZ
                    local gradientX = (deltaAH * deltaBZ - deltaBH * deltaAZ) / determinant
                    local gradientZ = (deltaAX * deltaBH - deltaBX * deltaAH) / determinant
                    surfaceSlopeDegrees = deg(atan(sqrt(gradientX * gradientX + gradientZ * gradientZ)))
                end

                -- Prefer present triangles, then those with complete height samples at shared boundaries.
                local score = (present and 2 or 0) + (height ~= nil and 1 or 0)
                if score > selectedScore then
                    selectedScore = score
                    selectedSample = {
                        triangleID = triangleID,
                        gridX = gridX,
                        gridZ = gridZ,
                        height = height,
                        surfaceSlopeDegrees = surfaceSlopeDegrees,
                        present = present,
                    }
                end
            end
        end

        if not selectedSample then
            return nil, "position did not map to a canonical terrain triangle"
        end
        return selectedSample
    end

    --- Print the player's map and world coordinates and their expected ADT tile.
    --- @return LibNavMesh.WorldPosition? worldPosition Current player position, or nil when unavailable.
    local function PrintPlayerPosition()
        local uiMapID = GetBestMapForUnit("player")
        local uiMapPosition = uiMapID and GetPlayerMapPosition(uiMapID, "player")
        local worldPosition = GetPlayerWorldPosition()
        if not uiMapID or not uiMapPosition or not worldPosition then
            print("LibNavMesh: the player's current map position is unavailable.")
            return nil
        end

        local viewerTileX = floor(WORLD_TILE_CENTER - worldPosition.worldY / TILE_SIZE)
        local viewerTileY = floor(WORLD_TILE_CENTER - worldPosition.worldX / TILE_SIZE)
        print(format("LibNavMesh: UIMapID=%d mapID=%d local x=%.6f y=%.6f", uiMapID, worldPosition.mapID, uiMapPosition.x, uiMapPosition.y))
        print(format("LibNavMesh: worldX=%.3f worldY=%.3f candidate tile=adt_%d_%d.obj", worldPosition.worldX, worldPosition.worldY, viewerTileX, viewerTileY))

        local mapTiles = compiledTiles[worldPosition.mapID]
        local compiledTile = mapTiles and mapTiles[viewerTileX .. "_" .. viewerTileY]
        if compiledTile then
            print(format("LibNavMesh: tile data loaded; terrain triangles=%d/%d", compiledTile.triangleCount, compiledTile.triangleSlots))
        else
            print("LibNavMesh: candidate tile data is not loaded.")
        end

        local roundTripPosition = GetUIMapPosition(worldPosition, uiMapID)
        if roundTripPosition then
            print(format("LibNavMesh: world-to-local round-trip delta x=%+.8f y=%+.8f", roundTripPosition.x - uiMapPosition.x, roundTripPosition.y - uiMapPosition.y))
        else
            print("LibNavMesh: world-to-local round trip is unavailable for this UI map.")
        end

        return worldPosition
    end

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
        if message == "sample" then
            local worldPosition = PrintPlayerPosition()
            if not worldPosition then
                return
            end

            local sample, errorMessage = QueryCompiledTerrain(worldPosition)
            if not sample then
                print("LibNavMesh: terrain sample failed: " .. tostring(errorMessage))
                return
            end

            local heightText = sample.height and format("%.3f", sample.height) or "unavailable"
            local slopeText = sample.surfaceSlopeDegrees and format("%.2f", sample.surfaceSlopeDegrees) or "unavailable"
            print(format(
                "LibNavMesh: sample grid=(%.3f,%.3f) triangle=%d height=%s surface-slope=%s degrees present=%s",
                sample.gridX,
                sample.gridZ,
                sample.triangleID,
                heightText,
                slopeText,
                sample.present and "yes" or "no"
            ))
        elseif message == "route" or match(message, "^route%s") then
            local argument = lower(match(message, "^route%s*(.-)%s*$"))
            if argument ~= "" then
                print("Usage: /libnavmesh route")
                return
            end
            local cost = LibNavMesh.PathCost.PLANAR_DISTANCE

            local origin = {
                mapID = 0,
                worldX = -9117.619,
                worldY = -443.988,
            }
            local destination = {
                mapID = 0,
                worldX = -9249.615,
                worldY = -505.066,
            }
            local startedAt = DebugProfileStop()
            local path, errorCode, errorMessage = LibNavMesh.FindPath(origin, destination, cost)
            local findElapsedMilliseconds = DebugProfileStop() - startedAt
            if not path then
                print(format("LibNavMesh route failed after %.3f ms: %s: %s", findElapsedMilliseconds, tostring(errorCode), tostring(errorMessage)))
                return
            end

            local waypoints = assert(LibNavMesh.GetPathWaypoints(path))
            local displayPath = SimplifyPathForOverlay(waypoints)
            local overlayStartedAt = DebugProfileStop()
            local success, overlayErrorCode, overlayErrorMessage = SetDebugPath(path)
            local overlayElapsedMilliseconds = DebugProfileStop() - overlayStartedAt
            if not success then
                print(format("LibNavMesh overlay failed after %.3f ms: %s: %s", overlayElapsedMilliseconds, tostring(overlayErrorCode), tostring(overlayErrorMessage)))
                return
            end
            print(format("LibNavMesh route: origin=(%.3f, %.3f) destination=(%.3f, %.3f)", origin.worldX, origin.worldY, destination.worldX, destination.worldY))
            print(format("LibNavMesh route: cost=%s; FindPath=%.3f ms; full waypoints=%d; route segments=%d", cost, findElapsedMilliseconds, #waypoints, max(0, #waypoints - 1)))
            print(format("LibNavMesh route: displayed waypoints=%d; displayed segments=%d; overlay=%.3f ms", #displayPath, max(0, #displayPath - 1), overlayElapsedMilliseconds))

            local uiMapID = GetBestMapForUnit("player")
            if uiMapID then
                local startLocal = GetUIMapPosition(origin, uiMapID)
                local endLocal = GetUIMapPosition(destination, uiMapID)
                if startLocal and endLocal then
                    print(format("LibNavMesh route: UIMapID=%d local origin=(%.6f, %.6f) destination=(%.6f, %.6f)", uiMapID, startLocal.x, startLocal.y, endLocal.x, endLocal.y))
                else
                    print("LibNavMesh route: world-to-local conversion unavailable for the player's current UI map.")
                end
            end
            print("LibNavMesh route: fixture route set. Open the World Map to view it.")
        elseif message == "path" or match(message, "^path%s") then
            local arguments = {}
            for token in gmatch(message, "%S+") do
                arguments[#arguments + 1] = token
            end
            tremove(arguments, 1)
            HandleDebugPathCommand(arguments)
        elseif message == "clear" then
            ClearDebugOverlay()
            LibNavMesh.ClearDestination()
            for _, debugPath in pairs(debugPaths) do
                HideDebugPath(debugPath)
            end
            print("LibNavMesh: path overlay cleared.")
        else
            print("Usage: /libnavmesh sample | route | path ... | clear")
        end
    end

    SLASH_LIBNAVMESH1 = "/libnavmesh"
    SlashCmdList.LIBNAVMESH = HandleLibNavMeshSlashCommand
end -- End of debugging and testing region

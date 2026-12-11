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
local byte = string.byte
local char = string.char
local concat = table.concat
local coroutineCreate = coroutine.create
local coroutineResume = coroutine.resume
local coroutineStatus = coroutine.status
local error = error
local floor = math.floor
local format = string.format
local huge = math.huge
local ipairs = ipairs
local max = math.max
local min = math.min
local pairs = pairs
local print = print
local rad = math.rad
local rep = string.rep
local sort = table.sort
local sqrt = math.sqrt
local sub = string.sub
local tan = math.tan
local tonumber = tonumber
local tostring = tostring
local type = type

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
local TILE_GRID_SIDE = 257
local TILE_TRIANGLE_SLOTS = 65536
local TILE_CELLS_PER_AXIS = 128
local TILE_LAST_CELL = TILE_CELLS_PER_AXIS - 1
local TILE_TRIANGLES_PER_TYPE = TILE_CELLS_PER_AXIS * TILE_CELLS_PER_AXIS
local TILE_HEIGHT_SAMPLE_COUNT = 33025
local TILE_HEIGHT_BYTE_COUNT = TILE_HEIGHT_SAMPLE_COUNT * 2
local TILE_PRESENCE_BYTE_COUNT = TILE_TRIANGLE_SLOTS / 8
local ADAPTIVE_LEVEL_MAP_BYTE_COUNT = TILE_CELLS_PER_AXIS * TILE_CELLS_PER_AXIS / 2
local ADAPTIVE_LEVEL_SIZES = { [0] = 1, 2, 4, 8, 16, 32, 64, 128 }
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
local FULL_TILE_PRESENCE_MASK = string.rep("\255", TILE_PRESENCE_BYTE_COUNT)
local TILE_SIZE = 533 + (1 / 3)
local TILE_GRID_STEP = TILE_SIZE / 256
local TILE_GRID_STEP_TOLERANCE = 0.000001
local TRIANGLE_WEIGHT_EPSILON = 0.0000001 -- Include edge points despite floating-point rounding.
local MAX_UPHILL_GRADIENT_SQUARED = tan(rad(50)) ^ 2
local PATH_RELAX_MAX_PASSES = 400
local PATH_RELAX_TOLERANCE = 0.01 -- Stop straightening once no waypoint moves farther than this many yards.
local PATH_PORTAL_INSET = 0.5 -- Keep waypoints this far inside a shared edge so segments never run along a triangle boundary.
local PATH_SMOOTH_PROBE_STEP = 0.0001 -- Yards past a leaf boundary used to identify the next leaf.
local PATH_SMOOTH_TIE_TOLERANCE = 0.000001 -- Treat a segment this close to a triangle diagonal as lying on both triangles.
local PATH_SMOOTH_COST_TOLERANCE = 0.000001 -- Yards of rounding slack when comparing a shortcut with the route it replaces.
local PATH_SMOOTH_ASCENT_WINDOW = 64 -- Waypoints a least-ascent shortcut may skip.
local PATH_SMOOTH_MAX_REFINEMENTS = 4 -- Extra exhaustive smoothing passes over an already smoothed route.
local PATH_SMOOTH_SEAM_TOLERANCE = 0.01 -- Grid units a probe may overshoot a tile edge and still count as inside it.
local PATH_SMOOTH_YIELD_INTERVAL = 500 -- Segment tests between yields of a sliced search.
local TEXTURE_DIR = "Interface\\AddOns\\" .. addonName .. (addonName == MAJOR and "\\textures\\" or "\\Libs\\LibNavMesh\\textures\\")
local PATH_LINE_TEXTURE = TEXTURE_DIR .. "path-line.png"
local PATH_CAP_TEXTURE = TEXTURE_DIR .. "path-cap.png"
local PATH_WIDTH = 3
local PATH_QUAD_SCALE = 16 / 12
local PATH_MIN_SEGMENT_LENGTH = 4
local ASYNC_FRAME_BUDGET_MS = 8
local ASYNC_PROGRESS_INTERVAL_MS = 1000
local FIND_PATH_PATTERNS = {
    { { 1, 1 }, { 2, 0 }, { 2, 2 } },
    { { 0, 2 }, { 1, 1 }, { 2, 2 } },
    { { 0, 0 }, { 0, 2 }, { 1, 1 } },
    { { 0, 0 }, { 1, 1 }, { 2, 0 } },
}
local FIND_PATH_GRADIENT_DELTAS = {}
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
            vertices[index] = floor(z / 2) * 257 + floor(x / 2) + (z % 2 == 0 and 0 or 129)
        end
        offsets[triangleType] = vertices
    end
    FIND_PATH_HEIGHT_OFFSETS[level] = offsets
end
local FIND_PATH_CENTROID_X_SUM = { 5, 3, 1, 3 }
local FIND_PATH_CENTROID_Z_SUM = { 3, 5, 3, 1 }
-- Neighbor type, cell X/Z offset, and twice the shared-edge midpoint in cell coordinates.
local FIND_PATH_NEIGHBORS = {
    { { 1, 0, 0, 3, 3 }, { 3, 0, 0, 3, 1 }, { 2, 1, 0, 4, 2 } },
    { { 0, 0, 0, 3, 3 }, { 2, 0, 0, 1, 3 }, { 3, 0, 1, 2, 4 } },
    { { 0, -1, 0, 0, 2 }, { 1, 0, 0, 1, 3 }, { 3, 0, 0, 1, 1 } },
    { { 1, 0, -1, 2, 0 }, { 0, 0, 0, 3, 1 }, { 2, 0, 0, 1, 1 } },
}
-- Leave a rounding margin; larger origins use the straight-line heuristic instead.
local FIND_PATH_HEURISTIC_STEP = TILE_GRID_STEP - TILE_GRID_STEP_TOLERANCE - 0.0000001
local FIND_PATH_HEURISTIC_MAX_ORIGIN = 2 ^ 20
local FIND_PATH_HEURISTIC_INNER = sqrt(10) / 3 * FIND_PATH_HEURISTIC_STEP
local FIND_PATH_HEURISTIC_X = { 1, 0, -1, 0 }
local FIND_PATH_HEURISTIC_Z = { 0, 1, 0, -1 }
local FIND_PATH_HEURISTIC_DIAGONAL = { 1, 1, 0, 0 }
local FIND_PATH_HEURISTIC_OTHER_DIAGONAL = { 1, 0, 0, 1 }
local FIND_PATH_PREVIOUS_NODE = 1
local FIND_PATH_PREVIOUS_WORLD_X = 2
local FIND_PATH_PREVIOUS_WORLD_Y = 3
local FIND_PATH_PREVIOUS_HALF_X = 4
local FIND_PATH_PREVIOUS_HALF_Y = 5
local FIND_PATH_PREVIOUS_CENTER_X = 6
local FIND_PATH_PREVIOUS_CENTER_Y = 7

--- Route optimization criteria for FindPath; LEAST_ASCENT adds uphill gain to planar distance.
--- @enum LibNavMesh.PathCost
LibNavMesh.PathCost = {
    PLANAR_DISTANCE = "PLANAR_DISTANCE",
    LEAST_ASCENT = "LEAST_ASCENT",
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
--- @field heightSamples string Little-endian uint16 heights; 65535 denotes an absent sample.
--- @field trianglePresenceMask string? LSB-first bitset of present canonical triangles; omitted when all triangles are present.
--- @field adaptiveLevelMap string? Two precomputed quadtree cell levels per byte, or nil for fine traversal.

--- Stable registration errors returned for generated tile data.
--- @alias LibNavMesh.RegisterTileErrorCode
---| "INVALID_ARGUMENT"
---| "DUPLICATE_TILE"

--- Registered tiles indexed by map ID, then tile key.
--- @type table<integer, table<string, LibNavMesh.CompiledHeightfieldTile>>
local compiledTiles = {}
local adaptiveLevelMaps = setmetatable({}, { __mode = "k" }) --- @type table<LibNavMesh.CompiledHeightfieldTile, string>
local adaptiveMaps = {} --- @type table<integer, boolean>
local findPathTopologyDisabled = {} --- @type table<integer, boolean>
local findPathCentroidCache = {} --- @type table<LibNavMesh.CompiledHeightfieldTile, table<integer, number[]>>
local findPathGradientCache = {} --- @type table<LibNavMesh.CompiledHeightfieldTile, table<integer, number[]>>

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

    -- Each pair of checkerboard rows contains 129 even-row samples and 128 odd-row samples.
    if gridZ % 2 == 0 then
        return floor(gridZ / 2) * 257 + floor(gridX / 2)
    end
    return floor(gridZ / 2) * 257 + 129 + floor((gridX - 1) / 2)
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
    if encodedHeight == 65535 then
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
    if abs(denominator) < 0.000000000001 then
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
        or tile.tileY >= 64
        or tile.tileY ~= floor(tile.tileY)
        or not IsFiniteNumber(tile.tileX)
        or tile.tileX < 0
        or tile.tileX >= 64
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
        or tile.maxGridError > 0.01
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
            and (existing.trianglePresenceMask == tile.trianglePresenceMask
                or tile.triangleCount == TILE_TRIANGLE_SLOTS)
        if identical then
            return true
        end
        return nil, "DUPLICATE_TILE", "tile is already registered for this map ID"
    end

    mapTiles[tileKey] = tile
    if tile.adaptiveLevelMap then
        adaptiveLevelMaps[tile] = tile.adaptiveLevelMap
        adaptiveMaps[tile.mapID] = true
        findPathTopologyDisabled[tile.mapID] = true
    end
    if abs(tile.originX) > FIND_PATH_HEURISTIC_MAX_ORIGIN or abs(tile.originZ) > FIND_PATH_HEURISTIC_MAX_ORIGIN then
        findPathTopologyDisabled[tile.mapID] = true
    end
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

local pathOverlays = {}       --- @type table<LibNavMesh.PathDisplayHandle, LibNavMesh.PathOverlay>
local unusedPathOverlays = {} --- @type LibNavMesh.PathOverlay[]
local legacyPathHandle        --- @type LibNavMesh.PathDisplayHandle?
local pathOverlayProvider     --- @type LibNavMesh.PathOverlayProviderMixin?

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

local SimplifyPathForOverlay --- @type fun(path: LibNavMesh.Waypoints): LibNavMesh.Waypoints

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
    if not IsFiniteNumber(highlightLevel) or highlightLevel < 0 or highlightLevel > 10000 then
        return nil
    end

    if artTop ~= nil and (not IsFiniteNumber(artTop) or artTop >= 10000) then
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
        local range = table.remove(pending)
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
    local minimumDistanceSquared = (halfWidth * 0.001) ^ 2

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
        local cut = bend > 0.001 and min(2 * halfWidth / bend, inLength / 2, outLength / 2) or 0
        if cut >= halfWidth / 2 and cut * (1 + dot) >= halfWidth * bend then
            local startX, startY = corner.x - inX * cut, corner.y - inY * cut
            local endX, endY = corner.x + outX * cut, corner.y + outY * cut
            for step = 0, 4 do
                local t = step / 4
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
    texture:SetVertexColor(1, 0.2, 0.1, 1)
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

    points = SimplifyCanvasPath(points, halfWidth * 0.175)
    points = DistinctCanvasPoints(points)

    if #points < 2 then
        return segmentCount, capCount
    end

    points = RoundCanvasPath(points, halfWidth)
    points = SimplifyCanvasPath(points, halfWidth * 0.125)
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
        if ax * bx + ay * by < -0.95 * lengths then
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
                    if not previous or dx * dx + dy * dy > 0.00000001 then
                        if #points >= 2 then
                            local before = points[#points - 1]
                            local prevX, prevY = previous.x - before.x, previous.y - before.y
                            local dot = prevX * dx + prevY * dy
                            local lengths = sqrt((prevX * prevX + prevY * prevY) * (dx * dx + dy * dy))
                            if dot < -0.95 * lengths then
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
            local needsRedraw = not provider.drawnScale or (scale ~= provider.drawnScale and (settled or abs(scale / provider.drawnScale - 1) > 0.25))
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
    local sampleBase = cellZ * 257 + cellX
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
    if gridX < -0.0001 or gridX > 256.0001 or gridZ < -0.0001 or gridZ > 256.0001 then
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

--- Find a present triangle adjacent within the tile and its shared edge midpoint.
--- @param tile LibNavMesh.CompiledHeightfieldTile Compiled tile.
--- @param cellX integer Cell X coordinate of the current triangle.
--- @param cellZ integer Cell Z coordinate of the current triangle.
--- @param offsets integer[] Fixed neighbor type, cell offsets, and doubled edge midpoint.
--- @return integer? triangleID Adjacent triangle ID, or nil if absent.
--- @return number? worldX Shared edge midpoint on WoW's vertical-on-map axis.
--- @return number? worldY Shared edge midpoint on WoW's horizontal-on-map axis.
local function GetFindPathNeighbor(tile, cellX, cellZ, offsets)
    local nearbyCellX, nearbyCellZ = cellX + offsets[2], cellZ + offsets[3]
    if nearbyCellX < 0 or nearbyCellX >= TILE_CELLS_PER_AXIS or nearbyCellZ < 0 or nearbyCellZ >= TILE_CELLS_PER_AXIS then
        return nil
    end

    local nearbyTriangleID = offsets[1] * TILE_TRIANGLES_PER_TYPE + nearbyCellZ * TILE_CELLS_PER_AXIS + nearbyCellX
    if not FindPathTriangleIsPresent(tile, nearbyTriangleID) then
        return nil
    end
    return nearbyTriangleID, tile.originZ + (cellZ * 4 + offsets[5]) * tile.gridStep / 2,
        tile.originX + (cellX * 4 + offsets[4]) * tile.gridStep / 2
end

--- @class LibNavMesh.FindPathHeap
--- @field [integer] integer Triangle IDs in heap order.
--- @field scores number[] Estimated total cost at insertion, in heap order.

--- Push an A* state onto a binary min-heap.
--- @param heap LibNavMesh.FindPathHeap Heap of scored triangle IDs.
--- @param triangleID integer Triangle ID to insert.
--- @param score number Estimated total cost.
local function PushFindPathHeap(heap, triangleID, score)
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
    heap[index] = triangleID
    scores[index] = score
end

--- Pop the lowest estimated-score triangle from an A* heap.
--- @param heap LibNavMesh.FindPathHeap Heap of scored triangle IDs.
--- @return integer? triangleID Lowest-score triangle, or nil when empty.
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

--- Find the present triangle across a tile boundary that shares an edge with a boundary triangle.
--- @param mapTiles table<string, LibNavMesh.CompiledHeightfieldTile> Registered tiles of the map.
--- @param tile LibNavMesh.CompiledHeightfieldTile Tile containing the triangle.
--- @param triangleType integer Type of the current triangle.
--- @param cellX integer Cell X coordinate of the current triangle.
--- @param cellZ integer Cell Z coordinate of the current triangle.
--- @return LibNavMesh.CompiledHeightfieldTile? neighborTile Neighboring tile, or nil if no present neighbor exists.
--- @return integer? neighborTriangleID Adjacent triangle ID.
--- @return number? worldX Shared edge midpoint on WoW's vertical-on-map axis.
--- @return number? worldY Shared edge midpoint on WoW's horizontal-on-map axis.
local function GetCrossTileNeighbor(mapTiles, tile, triangleType, cellX, cellZ)
    -- Increasing grid X is increasing worldY and decreasing tileY; increasing grid Z is increasing worldX and decreasing tileX.
    local neighborTileY, neighborTileX, neighborType, neighborCellX, neighborCellZ
    local edgeGridX, edgeGridZ
    if triangleType == 0 and cellX == TILE_LAST_CELL then
        neighborTileY, neighborTileX, neighborType, neighborCellX, neighborCellZ = tile.tileY - 1, tile.tileX, 2, 0, cellZ
        edgeGridX, edgeGridZ = TILE_GRID_SIDE - 1, cellZ * 2 + 1
    elseif triangleType == 2 and cellX == 0 then
        neighborTileY, neighborTileX, neighborType, neighborCellX, neighborCellZ = tile.tileY + 1, tile.tileX, 0, TILE_LAST_CELL, cellZ
        edgeGridX, edgeGridZ = 0, cellZ * 2 + 1
    elseif triangleType == 1 and cellZ == TILE_LAST_CELL then
        neighborTileY, neighborTileX, neighborType, neighborCellX, neighborCellZ = tile.tileY, tile.tileX - 1, 3, cellX, 0
        edgeGridX, edgeGridZ = cellX * 2 + 1, TILE_GRID_SIDE - 1
    elseif triangleType == 3 and cellZ == 0 then
        neighborTileY, neighborTileX, neighborType, neighborCellX, neighborCellZ = tile.tileY, tile.tileX + 1, 1, cellX, TILE_LAST_CELL
        edgeGridX, edgeGridZ = cellX * 2 + 1, 0
    else
        return nil
    end

    local neighborTile = mapTiles[neighborTileY .. "_" .. neighborTileX]
    if not neighborTile then
        return nil
    end

    local neighborTriangleID = neighborType * TILE_TRIANGLES_PER_TYPE + neighborCellZ * TILE_CELLS_PER_AXIS + neighborCellX
    -- A fine neighbor cell can lie inside a merged leaf, whose canonical triangle carries the presence information.
    local _, leafX, leafZ = GetAdaptiveCell(neighborTile, neighborCellX, neighborCellZ)
    if not FindPathTriangleIsPresent(neighborTile, neighborType * TILE_TRIANGLES_PER_TYPE + leafZ * TILE_CELLS_PER_AXIS + leafX) then
        return nil
    end
    return neighborTile, neighborTriangleID, tile.originZ + edgeGridZ * tile.gridStep, tile.originX + edgeGridX * tile.gridStep
end

--- Visit every adjacent adaptive triangle and the midpoint of its shared edge.
--- @param mapTiles table<string, LibNavMesh.CompiledHeightfieldTile> Registered tiles of the map.
--- @param tile LibNavMesh.CompiledHeightfieldTile Current tile.
--- @param triangleID integer Current canonical triangle ID.
--- @param callback fun(neighborTile: LibNavMesh.CompiledHeightfieldTile, neighborID: integer, edgeWorldX: number, edgeWorldY: number, halfWorldX: number, halfWorldY: number) Half extents of the shared edge along each world axis.
local function VisitAdaptiveNeighbors(mapTiles, tile, triangleID, callback)
    local triangleType = floor(triangleID / TILE_TRIANGLES_PER_TYPE)
    local localTriangleID = triangleID - triangleType * TILE_TRIANGLES_PER_TYPE
    local cellZ = floor(localTriangleID / TILE_CELLS_PER_AXIS)
    local cellX = localTriangleID - cellZ * TILE_CELLS_PER_AXIS
    local level, leafX, leafZ, size = GetAdaptiveCell(tile, cellX, cellZ)
    local entries = FIND_PATH_NEIGHBORS[triangleType + 1]

    for index = 1, 3 do
        local entry = entries[index]
        local neighborType, deltaX, deltaZ = entry[1], entry[2], entry[3]
        if deltaX == 0 and deltaZ == 0 then
            local neighborID = neighborType * TILE_TRIANGLES_PER_TYPE + leafZ * TILE_CELLS_PER_AXIS + leafX
            if (cellX == leafX and cellZ == leafZ and FindPathLeafIsPresent(tile, neighborID, level))
                or ((cellX ~= leafX or cellZ ~= leafZ) and FindPathTriangleIsPresent(tile, neighborID)) then
                callback(tile, neighborID,
                    tile.originZ + (leafZ * 4 + entry[5] * size) * tile.gridStep / 2,
                    tile.originX + (leafX * 4 + entry[4] * size) * tile.gridStep / 2, 0, 0)
            end
        else
            local horizontal = deltaX ~= 0
            local first = horizontal and leafZ or leafX
            local last = first + size
            local previousNeighborID
            local segment = first
            while segment < last do
                local nextSegment = segment + 1
                local fineX = horizontal and (leafX + (deltaX > 0 and size or -1)) or segment
                local fineZ = horizontal and segment or (leafZ + (deltaZ > 0 and size or -1))
                local neighborTile, fineNeighborID
                if fineX >= 0 and fineX < TILE_CELLS_PER_AXIS and fineZ >= 0 and fineZ < TILE_CELLS_PER_AXIS then
                    fineNeighborID = neighborType * TILE_TRIANGLES_PER_TYPE + fineZ * TILE_CELLS_PER_AXIS + fineX
                    neighborTile = tile
                else
                    local currentX = horizontal and (deltaX > 0 and leafX + size - 1 or leafX) or segment
                    local currentZ = horizontal and segment or (deltaZ > 0 and leafZ + size - 1 or leafZ)
                    neighborTile, fineNeighborID = GetCrossTileNeighbor(mapTiles, tile, triangleType, currentX, currentZ)
                end

                if neighborTile and fineNeighborID then
                    local fineNeighborType = floor(fineNeighborID / TILE_TRIANGLES_PER_TYPE)
                    local fineLocalID = fineNeighborID - fineNeighborType * TILE_TRIANGLES_PER_TYPE
                    local fineCellZ = floor(fineLocalID / TILE_CELLS_PER_AXIS)
                    local fineCellX = fineLocalID - fineCellZ * TILE_CELLS_PER_AXIS
                    local neighborLevel, neighborX, neighborZ, neighborSize = GetAdaptiveCell(neighborTile, fineCellX, fineCellZ)
                    local neighborID = fineNeighborType * TILE_TRIANGLES_PER_TYPE + neighborZ * TILE_CELLS_PER_AXIS + neighborX
                    nextSegment = min(last, (horizontal and neighborZ or neighborX) + neighborSize)
                    if neighborID ~= previousNeighborID and
                        ((fineCellX == neighborX and fineCellZ == neighborZ and FindPathLeafIsPresent(neighborTile, neighborID, neighborLevel))
                        or ((fineCellX ~= neighborX or fineCellZ ~= neighborZ) and FindPathTriangleIsPresent(neighborTile, neighborID))) then
                        local overlapStart = max(first, horizontal and neighborZ or neighborX)
                        local overlapEnd = min(last, (horizontal and neighborZ or neighborX) + neighborSize)
                        local edgeX, edgeY
                        local halfExtent = (overlapEnd - overlapStart) * tile.gridStep
                        if horizontal then
                            local edgeCellX = deltaX > 0 and leafX + size or leafX
                            edgeX = tile.originZ + (overlapStart + overlapEnd) * tile.gridStep
                            edgeY = tile.originX + edgeCellX * 2 * tile.gridStep
                        else
                            local edgeCellZ = deltaZ > 0 and leafZ + size or leafZ
                            edgeX = tile.originZ + edgeCellZ * 2 * tile.gridStep
                            edgeY = tile.originX + (overlapStart + overlapEnd) * tile.gridStep
                        end
                        callback(neighborTile, neighborID, edgeX, edgeY, horizontal and halfExtent or 0, horizontal and 0 or halfExtent)
                    end
                    previousNeighborID = neighborID
                end
                segment = nextSegment
            end
        end
    end
end

--- Destination information for the topology-based search lower bound.
--- @class LibNavMesh.FindPathHeuristicGoal
--- @field tileY integer Destination tile Y index.
--- @field tileX integer Destination tile X index.
--- @field cellX integer Destination cell X index.
--- @field cellZ integer Destination cell Z index.
--- @field triangleType integer Destination triangle type.
--- @field centroidOffset number Distance from the destination to its triangle centroid.

--- Lower-bound the remaining planar route length using fixed triangle and cell transitions.
--- @param tile LibNavMesh.CompiledHeightfieldTile Current tile.
--- @param triangleID integer Current triangle ID.
--- @param goal LibNavMesh.FindPathHeuristicGoal Destination triangle information.
--- @return number distance Lower bound, possibly negative near the destination.
local function GetFindPathTopologyHeuristic(tile, triangleID, goal)
    local triangleType = floor(triangleID / TILE_TRIANGLES_PER_TYPE)
    local localTriangleID = triangleID - triangleType * TILE_TRIANGLES_PER_TYPE
    local cellZ = floor(localTriangleID / TILE_CELLS_PER_AXIS)
    local cellX = localTriangleID - cellZ * TILE_CELLS_PER_AXIS
    local tileDeltaX, tileDeltaZ = tile.tileY - goal.tileY, tile.tileX - goal.tileX
    local deltaX = tileDeltaX * TILE_CELLS_PER_AXIS + goal.cellX - cellX
    local deltaZ = tileDeltaZ * TILE_CELLS_PER_AXIS + goal.cellZ - cellZ

    -- Across tile borders, only the current centroid-to-edge segment is guaranteed to have the usual length.
    local outerX = FIND_PATH_HEURISTIC_STEP * (2 * deltaX - tileDeltaX) / 3
    local outerZ = FIND_PATH_HEURISTIC_STEP * (2 * deltaZ - tileDeltaZ) / 3
    local inner = FIND_PATH_HEURISTIC_INNER
    local typeIndex, goalTypeIndex = triangleType + 1, goal.triangleType + 1
    -- Each axis or diagonal potential changes by no more than the cost of any centroid-to-centroid transition.
    local axisX = abs(outerX + inner * (2 * deltaX + FIND_PATH_HEURISTIC_X[goalTypeIndex] - FIND_PATH_HEURISTIC_X[typeIndex]))
    local axisZ = abs(outerZ + inner * (2 * deltaZ + FIND_PATH_HEURISTIC_Z[goalTypeIndex] - FIND_PATH_HEURISTIC_Z[typeIndex]))
    local diagonal = abs(outerX + outerZ + inner * (deltaX + deltaZ + FIND_PATH_HEURISTIC_DIAGONAL[goalTypeIndex] - FIND_PATH_HEURISTIC_DIAGONAL[typeIndex]))
    local otherDiagonal = abs(outerX - outerZ
        + inner * (deltaX - deltaZ + FIND_PATH_HEURISTIC_OTHER_DIAGONAL[goalTypeIndex] - FIND_PATH_HEURISTIC_OTHER_DIAGONAL[typeIndex]))

    -- The bounds target the goal centroid; the actual endpoint can be closer.
    return max(axisX, axisZ, diagonal, otherDiagonal) - goal.centroidOffset
end

--- Check whether a different triangle can enter the destination using the forward walking rules.
--- @param mapTiles table<string, LibNavMesh.CompiledHeightfieldTile> Registered tiles of the map.
--- @param destinationTile LibNavMesh.CompiledHeightfieldTile Destination tile.
--- @param destinationTriangleID integer Destination triangle ID.
--- @param originTile LibNavMesh.CompiledHeightfieldTile Origin tile.
--- @param originTriangleID integer Origin triangle ID.
--- @param origin LibNavMesh.WorldPosition Route origin.
--- @param destination LibNavMesh.WorldPosition Route destination.
--- @return boolean possible True if an incoming transition is permitted or cannot be evaluated.
local function HasFindPathIncoming(mapTiles, destinationTile, destinationTriangleID, originTile, originTriangleID, origin, destination)
    if adaptiveMaps[destinationTile.mapID] then
        local possible = false
        VisitAdaptiveNeighbors(mapTiles, destinationTile, destinationTriangleID, function(neighborTile, neighborTriangleID, edgeWorldX, edgeWorldY)
            if possible then
                return
            end
            local neighborWorldX, neighborWorldY
            if neighborTile == originTile and neighborTriangleID == originTriangleID then
                neighborWorldX, neighborWorldY = origin.worldX, origin.worldY
            else
                neighborWorldX, neighborWorldY = GetFindPathTriangleCentroid(neighborTile, neighborTriangleID)
            end
            local neighborAllowed = IsFindPathDirectionAllowed(neighborTile, neighborTriangleID, edgeWorldX - neighborWorldX, edgeWorldY - neighborWorldY)
            local destinationAllowed = IsFindPathDirectionAllowed(destinationTile, destinationTriangleID, destination.worldX - edgeWorldX, destination.worldY - edgeWorldY)
            if neighborAllowed == nil or destinationAllowed == nil or (neighborAllowed and destinationAllowed) then
                possible = true
            end
        end)
        return possible
    end

    local triangleType = floor(destinationTriangleID / TILE_TRIANGLES_PER_TYPE)
    local localTriangleID = destinationTriangleID - triangleType * TILE_TRIANGLES_PER_TYPE
    local cellZ = floor(localTriangleID / TILE_CELLS_PER_AXIS)
    local cellX = localTriangleID - cellZ * TILE_CELLS_PER_AXIS
    for index = 1, 4 do
        local neighborTile, neighborTriangleID, edgeWorldX, edgeWorldY
        if index <= 3 then
            neighborTile = destinationTile
            neighborTriangleID, edgeWorldX, edgeWorldY = GetFindPathNeighbor(destinationTile, cellX, cellZ, FIND_PATH_NEIGHBORS[triangleType + 1][index])
        else
            neighborTile, neighborTriangleID, edgeWorldX, edgeWorldY = GetCrossTileNeighbor(mapTiles, destinationTile, triangleType, cellX, cellZ)
            if neighborTile and neighborTriangleID then
                -- The forward search uses the midpoint in the neighboring tile, which can differ at an imperfect seam.
                local neighborType = floor(neighborTriangleID / TILE_TRIANGLES_PER_TYPE)
                local neighborLocalID = neighborTriangleID - neighborType * TILE_TRIANGLES_PER_TYPE
                local neighborCellZ = floor(neighborLocalID / TILE_CELLS_PER_AXIS)
                local neighborCellX = neighborLocalID - neighborCellZ * TILE_CELLS_PER_AXIS
                local backTile, backTriangleID
                backTile, backTriangleID, edgeWorldX, edgeWorldY = GetCrossTileNeighbor(mapTiles, neighborTile, neighborType, neighborCellX, neighborCellZ)
                if backTile ~= destinationTile or backTriangleID ~= destinationTriangleID then
                    return true
                end
            end
        end

        if neighborTile and neighborTriangleID then
            local neighborWorldX, neighborWorldY
            if neighborTile == originTile and neighborTriangleID == originTriangleID then
                neighborWorldX, neighborWorldY = origin.worldX, origin.worldY
            else
                neighborWorldX, neighborWorldY = GetFindPathTriangleCentroid(neighborTile, neighborTriangleID)
            end
            local neighborAllowed = IsFindPathDirectionAllowed(neighborTile, neighborTriangleID, edgeWorldX - neighborWorldX, edgeWorldY - neighborWorldY)
            local destinationAllowed = IsFindPathDirectionAllowed(destinationTile, destinationTriangleID, destination.worldX - edgeWorldX, destination.worldY - edgeWorldY)
            if neighborAllowed == nil or destinationAllowed == nil or (neighborAllowed and destinationAllowed) then
                return true
            end
        end
    end
    return false
end

--- Axis-aligned shared edge on which a route waypoint may slide.
--- @class LibNavMesh.PathPortal
--- @field centerX number Edge center on the vertical-on-map axis.
--- @field centerY number Edge center on the horizontal-on-map axis.
--- @field halfX number Half extent along worldX.
--- @field halfY number Half extent along worldY.

--- Slide portal waypoints along their edges toward the straight line between their neighbors.
--- @param path LibNavMesh.Waypoints Route waypoints, modified in place.
--- @param portals table<integer, LibNavMesh.PathPortal> Movable waypoints by path index.
local function StraightenPortals(path, portals)
    local indices = {}
    for index in pairs(portals) do
        indices[#indices + 1] = index
    end
    sort(indices)

    for pass = 1, PATH_RELAX_MAX_PASSES do
        local moved = 0
        for step = 1, #indices do
            -- Alternate sweep direction so corrections propagate both ways.
            local index = indices[pass % 2 == 1 and step or #indices - step + 1]
            local portal, point = portals[index], path[index]
            local before, after = path[index - 1], path[index + 1]
            local worldX, worldY
            if portal.halfX > 0 then
                local reach = portal.halfX - min(PATH_PORTAL_INSET, portal.halfX / 2)
                local span = after.worldY - before.worldY
                local fraction = abs(span) > 0.000001 and max(0, min(1, (portal.centerY - before.worldY) / span)) or 0.5
                worldX = max(portal.centerX - reach, min(portal.centerX + reach, before.worldX + fraction * (after.worldX - before.worldX)))
                worldY = portal.centerY
            else
                local reach = portal.halfY - min(PATH_PORTAL_INSET, portal.halfY / 2)
                local span = after.worldX - before.worldX
                local fraction = abs(span) > 0.000001 and max(0, min(1, (portal.centerX - before.worldX) / span)) or 0.5
                worldX = portal.centerX
                worldY = max(portal.centerY - reach, min(portal.centerY + reach, before.worldY + fraction * (after.worldY - before.worldY)))
            end
            moved = max(moved, abs(worldX - point.worldX), abs(worldY - point.worldY))
            point.worldX, point.worldY = worldX, worldY
        end
        if moved < PATH_RELAX_TOLERANCE then
            break
        end
    end
end

--- Choose the point on an axis-aligned edge that minimizes the route length from a start point to the goal.
--- @param startX number Start on the vertical-on-map axis.
--- @param startY number Start on the horizontal-on-map axis.
--- @param goalX number Goal on the vertical-on-map axis.
--- @param goalY number Goal on the horizontal-on-map axis.
--- @param centerX number Edge center on the vertical-on-map axis.
--- @param centerY number Edge center on the horizontal-on-map axis.
--- @param halfX number Half extent along worldX.
--- @param halfY number Half extent along worldY.
--- @return number worldX Crossing point on the vertical-on-map axis.
--- @return number worldY Crossing point on the horizontal-on-map axis.
local function GetPortalCrossing(startX, startY, goalX, goalY, centerX, centerY, halfX, halfY)
    -- Reflect the goal across the edge line when both points are on the same side, then intersect the straight line.
    if halfX > 0 then
        local reach = halfX - min(PATH_PORTAL_INSET, halfX / 2)
        local startSide, goalSide = startY - centerY, goalY - centerY
        if startSide * goalSide > 0 then
            goalSide = -goalSide
        end
        local span = goalSide - startSide
        local fraction = abs(span) > 0.000001 and max(0, min(1, -startSide / span)) or 0.5
        return max(centerX - reach, min(centerX + reach, startX + fraction * (goalX - startX))), centerY
    end
    local reach = halfY - min(PATH_PORTAL_INSET, halfY / 2)
    local startSide, goalSide = startX - centerX, goalX - centerX
    if startSide * goalSide > 0 then
        goalSide = -goalSide
    end
    local span = goalSide - startSide
    local fraction = abs(span) > 0.000001 and max(0, min(1, -startSide / span)) or 0.5
    return centerX, max(centerY - reach, min(centerY + reach, startY + fraction * (goalY - startY)))
end

--- Test whether walking a straight segment stays on present terrain and never climbs a steep triangle.
--- The walk visits each leaf the segment crosses and splits it at the leaf's diagonals, so the cost follows the mesh resolution.
--- @param mapTiles table<string, LibNavMesh.CompiledHeightfieldTile> Compiled tiles of the map.
--- @param startX number Segment start on the vertical-on-map axis.
--- @param startY number Segment start on the horizontal-on-map axis.
--- @param endX number Segment end on the vertical-on-map axis.
--- @param endY number Segment end on the horizontal-on-map axis.
--- @return boolean walkable Whether the whole segment is allowed.
--- @return number ascent Uphill gain along the segment, summed per triangle like the search cost.
local function IsSegmentWalkable(mapTiles, startX, startY, endX, endY)
    local deltaX, deltaY = endX - startX, endY - startY
    local length = sqrt(deltaX * deltaX + deltaY * deltaY)
    if length < PATH_SMOOTH_PROBE_STEP then
        return true, 0
    end

    local ascent = 0
    local probeStep = PATH_SMOOTH_PROBE_STEP / length
    local tile --- @type LibNavMesh.CompiledHeightfieldTile?
    local progress = 0
    while progress < 1 do
        local probe = min(1, progress + probeStep)
        local worldX, worldY = startX + probe * deltaX, startY + probe * deltaY
        local gridX, gridZ
        if tile then
            gridX, gridZ = (worldY - tile.originX) / tile.gridStep, (worldX - tile.originZ) / tile.gridStep
        end
        if not tile or gridX < 0 or gridX >= TILE_GRID_SIDE - 1 or gridZ < 0 or gridZ >= TILE_GRID_SIDE - 1 then
            tile = mapTiles[floor(32 - worldY / TILE_SIZE) .. "_" .. floor(32 - worldX / TILE_SIZE)]
            if not tile then
                return (1 - progress) * length < 0.01, ascent
            end
            gridX, gridZ = (worldY - tile.originX) / tile.gridStep, (worldX - tile.originZ) / tile.gridStep
            -- Seam points can fall a hair outside the tile that owns them, so clamp tiny overshoots.
            if gridX < 0 and gridX > -PATH_SMOOTH_SEAM_TOLERANCE then
                gridX = 0
            elseif gridX >= TILE_GRID_SIDE - 1 and gridX < TILE_GRID_SIDE - 1 + PATH_SMOOTH_SEAM_TOLERANCE then
                gridX = TILE_GRID_SIDE - 1 - PATH_SMOOTH_TIE_TOLERANCE
            end
            if gridZ < 0 and gridZ > -PATH_SMOOTH_SEAM_TOLERANCE then
                gridZ = 0
            elseif gridZ >= TILE_GRID_SIDE - 1 and gridZ < TILE_GRID_SIDE - 1 + PATH_SMOOTH_SEAM_TOLERANCE then
                gridZ = TILE_GRID_SIDE - 1 - PATH_SMOOTH_TIE_TOLERANCE
            end
            if gridX < 0 or gridX >= TILE_GRID_SIDE - 1 or gridZ < 0 or gridZ >= TILE_GRID_SIDE - 1 then
                return false, 0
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
        local bounds = { progress, nil, nil, min(leafEnd, 1) }
        local count = 1
        if abs(slopeX - slopeZ) > 0.000000000001 then
            local crossing = probe + (offsetZ - offsetX) / (slopeX - slopeZ)
            if crossing > progress and crossing < bounds[4] then
                count = count + 1
                bounds[count] = crossing
            end
        end
        if abs(slopeX + slopeZ) > 0.000000000001 then
            local crossing = probe - (offsetX + offsetZ) / (slopeX + slopeZ)
            if crossing > progress and crossing < bounds[4] then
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
            local counted = false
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
                    if not FindPathTriangleIsPresent(tile, triangleID) then
                        return false, 0
                    end
                    local allowed = IsFindPathDirectionAllowed(tile, triangleID, deltaX, deltaY)
                    if not allowed then
                        return false, 0
                    end
                    if not counted then
                        counted = true
                        local gradientX, gradientZ = GetFindPathTriangleGradient(tile, triangleID)
                        ascent = ascent + max(0, gradientX * deltaY + gradientZ * deltaX) * (bounds[index + 1] - bounds[index])
                    end
                end
            end
        end
        progress = bounds[count + 1]
    end
    return true, ascent
end

--- Drop waypoints that a straight, walkable segment makes unnecessary.
--- @param path LibNavMesh.Waypoints Route waypoints.
--- @param mapTiles table<string, LibNavMesh.CompiledHeightfieldTile> Compiled tiles of the map.
--- @param leastAscent boolean Whether a shortcut must also not add to the route's length plus ascent.
--- @param sliced boolean Whether to yield periodically.
--- @param reportProgress boolean? Whether yields carry progress data.
--- @param exhaustive boolean? Whether to try every later waypoint, since reachability is not monotonic along a route.
--- @return LibNavMesh.Waypoints smoothed Route with redundant waypoints removed.
local function SmoothPass(path, mapTiles, leastAscent, sliced, reportProgress, exhaustive)
    local count = #path
    local goal = path[count]
    local tests = 0
    local function GetSegmentCost(from, to)
        local a, b = path[from], path[to]
        local walkable, ascent = IsSegmentWalkable(mapTiles, a.worldX, a.worldY, b.worldX, b.worldY)
        return walkable, sqrt((b.worldX - a.worldX) ^ 2 + (b.worldY - a.worldY) ^ 2) + ascent
    end

    -- Original cost up to each waypoint, so ascent-weighted shortcuts can be compared with the route they replace.
    local routeCost = { 0 }
    if leastAscent then
        for index = 2, count do
            local _, cost = GetSegmentCost(index - 1, index)
            routeCost[index] = routeCost[index - 1] + cost
        end
    end

    local function IsWalkable(from, to)
        tests = tests + 1
        if sliced and tests % PATH_SMOOTH_YIELD_INTERVAL == 0 then
            if reportProgress then
                coroutine.yield(tests, sqrt((goal.worldX - path[from].worldX) ^ 2 + (goal.worldY - path[from].worldY) ^ 2))
            else
                coroutine.yield()
            end
        end
        local walkable, cost = GetSegmentCost(from, to)
        return walkable and (not leastAscent or cost <= routeCost[to] - routeCost[from] + PATH_SMOOTH_COST_TOLERANCE)
    end

    local smoothed = { path[1] }
    local index = 1
    while index < count do
        local reachable = index + 1
        if leastAscent or exhaustive then
            -- Reachability and ascent-weighted costs are not monotonic along the route, so look back from the farthest waypoint in a window.
            for candidate = min(count, index + (exhaustive and count or PATH_SMOOTH_ASCENT_WINDOW)), index + 2, -1 do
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
--- The first pass is fast but can stop at a blocked probe; repeat passes try every later waypoint until the route stops shrinking.
--- @param path LibNavMesh.Waypoints Route waypoints.
--- @param mapTiles table<string, LibNavMesh.CompiledHeightfieldTile> Compiled tiles of the map.
--- @param leastAscent boolean Whether a shortcut must also not add to the route's length plus ascent.
--- @param sliced boolean Whether to yield periodically.
--- @param reportProgress boolean? Whether yields carry progress data.
--- @return LibNavMesh.Waypoints smoothed Route with redundant waypoints removed.
local function SmoothPath(path, mapTiles, leastAscent, sliced, reportProgress)
    path = SmoothPass(path, mapTiles, leastAscent, sliced, reportProgress)
    for _ = 1, PATH_SMOOTH_MAX_REFINEMENTS do
        local refined = SmoothPass(path, mapTiles, leastAscent, sliced, reportProgress, true)
        if #refined >= #path then
            break
        end
        path = refined
    end
    return path
end

--- @class LibNavMesh.FindPathPrevious
--- @field [1] integer Previous node.
--- @field [2] number Portal world X.
--- @field [3] number Portal world Y.
--- @field [4] number? Portal half extent along world X.
--- @field [5] number? Portal half extent along world Y.
--- @field [6] number Portal center world X.
--- @field [7] number Portal center world Y.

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

    if cost ~= nil and cost ~= LibNavMesh.PathCost.PLANAR_DISTANCE and cost ~= LibNavMesh.PathCost.LEAST_ASCENT then
        return nil, "INVALID_ARGUMENT", "cost must be a LibNavMesh.PathCost value"
    end

    local leastAscent = cost == LibNavMesh.PathCost.LEAST_ASCENT
    if origin.mapID ~= destination.mapID then
        return nil, "NO_COVERAGE", "cross-map pathfinding is not implemented"
    end

    local tileY = floor(32 - origin.worldY / TILE_SIZE)
    local tileX = floor(32 - origin.worldX / TILE_SIZE)
    local mapTiles = compiledTiles[origin.mapID]
    local tile = mapTiles and mapTiles[tileY .. "_" .. tileX]
    if not tile then
        return nil, "NO_COVERAGE", "compiled terrain for the origin tile is not loaded"
    end

    local destinationTileY = floor(32 - destination.worldY / TILE_SIZE)
    local destinationTileX = floor(32 - destination.worldX / TILE_SIZE)
    local destinationTile = mapTiles[destinationTileY .. "_" .. destinationTileX]
    if not destinationTile then
        return nil, "NO_COVERAGE", "compiled terrain for the destination tile is not loaded"
    end

    local originTriangleID = FindContainingTerrainTriangle(tile, origin)
    local destinationTriangleID = FindContainingTerrainTriangle(destinationTile, destination)
    if not originTriangleID or not destinationTriangleID then
        return nil, "NO_PATH", "one or both endpoints are not on present terrain"
    end

    -- Search nodes are global to the map: (tileY * 64 + tileX) * TILE_TRIANGLE_SLOTS + triangleID.
    local tilesByIndex = {} --- @type table<integer, LibNavMesh.CompiledHeightfieldTile>
    local function GetNodeKey(nodeTile, triangleID)
        local tileIndex = nodeTile.tileY * 64 + nodeTile.tileX
        tilesByIndex[tileIndex] = nodeTile
        return tileIndex * TILE_TRIANGLE_SLOTS + triangleID
    end

    local function DecodeNode(node)
        local triangleID = node % TILE_TRIANGLE_SLOTS
        return tilesByIndex[(node - triangleID) / TILE_TRIANGLE_SLOTS], triangleID
    end

    local originNode = GetNodeKey(tile, originTriangleID)
    local destinationNode = GetNodeKey(destinationTile, destinationTriangleID)

    if originNode == destinationNode then
        local allowed = IsFindPathDirectionAllowed(tile, originTriangleID, destination.worldX - origin.worldX, destination.worldY - origin.worldY)
        if allowed == nil then
            return nil, "NO_PATH", "terrain triangle has a missing height sample"
        end

        if not allowed then
            return nil, "NO_PATH", "the route begins with a blocked uphill movement"
        end
        return CreatePathHandle({
            { mapID = origin.mapID, worldX = origin.worldX, worldY = origin.worldY },
            { mapID = destination.mapID, worldX = destination.worldX, worldY = destination.worldY },
        }), nil
    end

    if not HasFindPathIncoming(mapTiles, destinationTile, destinationTriangleID, tile, originTriangleID, origin, destination) then
        return nil, "NO_PATH", "no permitted walking transition enters the destination triangle"
    end

    local goalType = floor(destinationTriangleID / TILE_TRIANGLES_PER_TYPE)
    local goalLocalID = destinationTriangleID - goalType * TILE_TRIANGLES_PER_TYPE
    local goalCellZ = floor(goalLocalID / TILE_CELLS_PER_AXIS)
    local goalWorldX, goalWorldY = GetFindPathTriangleCentroid(destinationTile, destinationTriangleID)
    local goalOffsetX, goalOffsetY = goalWorldX - destination.worldX, goalWorldY - destination.worldY
    local heuristicGoal = {
        tileY = destinationTile.tileY,
        tileX = destinationTile.tileX,
        cellX = goalLocalID - goalCellZ * TILE_CELLS_PER_AXIS,
        cellZ = goalCellZ,
        triangleType = goalType,
        centroidOffset = sqrt(goalOffsetX * goalOffsetX + goalOffsetY * goalOffsetY),
    } --- @type LibNavMesh.FindPathHeuristicGoal

    local gScore = {}
    local cameFrom = {} --- @type table<integer, LibNavMesh.FindPathPrevious>
    local closed = {}
    local heap = { scores = {} } --- @type LibNavMesh.FindPathHeap
    gScore[originNode] = 0
    local initialScore = sqrt((destination.worldX - origin.worldX) ^ 2 + (destination.worldY - origin.worldY) ^ 2)
    PushFindPathHeap(heap, originNode, initialScore)

    local goalNode
    local expanded = 0
    -- Reuse one visitor per query; these values are reset for each expanded triangle.
    local current, currentTile, currentTriangleID, currentTileNodeBase
    local currentWorldX, currentWorldY, currentGradientX, currentGradientZ, currentSteep, adaptive, neighborError
    local function VisitNeighbor(neighborTile, neighborTriangleID, edgeWorldX, edgeWorldY, halfWorldX, halfWorldY)
        if neighborError then
            return
        end
        local neighborID = neighborTile == currentTile and currentTileNodeBase + neighborTriangleID or GetNodeKey(neighborTile, neighborTriangleID)
        if closed[neighborID] then
            return
        end

        local neighborGradientX, neighborGradientZ = GetFindPathTriangleGradient(neighborTile, neighborTriangleID)
        if neighborGradientX == nil or neighborGradientZ == nil then
            neighborError = "terrain triangle has a missing height sample"
            return
        end
        local neighborSteep = neighborGradientX * neighborGradientX + neighborGradientZ * neighborGradientZ > MAX_UPHILL_GRADIENT_SQUARED

        if currentGradientX == nil then
            currentGradientX, currentGradientZ = GetFindPathTriangleGradient(currentTile, currentTriangleID)
            if currentGradientX == nil or currentGradientZ == nil then
                neighborError = "terrain triangle has a missing height sample"
                return
            end
            currentSteep = currentGradientX * currentGradientX + currentGradientZ * currentGradientZ > MAX_UPHILL_GRADIENT_SQUARED
        end

        -- Only portals between two unrestricted triangles may move; steep ones stay at the edge midpoint so the goal does not pull them off course.
        local centerWorldX, centerWorldY = edgeWorldX, edgeWorldY
        if adaptive and not currentSteep and not neighborSteep and (halfWorldX > 0 or halfWorldY > 0) then
            edgeWorldX, edgeWorldY = GetPortalCrossing(currentWorldX, currentWorldY, destination.worldX, destination.worldY,
                edgeWorldX, edgeWorldY, halfWorldX, halfWorldY)
        end

        local neighborWorldX, neighborWorldY
        if neighborID == destinationNode then
            neighborWorldX, neighborWorldY = destination.worldX, destination.worldY
        elseif adaptive and not neighborSteep then
            neighborWorldX, neighborWorldY = edgeWorldX, edgeWorldY
        else
            neighborWorldX, neighborWorldY = GetFindPathTriangleCentroid(neighborTile, neighborTriangleID)
        end

        local firstX, firstY = edgeWorldX - currentWorldX, edgeWorldY - currentWorldY
        local secondX, secondY = neighborWorldX - edgeWorldX, neighborWorldY - edgeWorldY

        local currentUphill = currentGradientX * firstY + currentGradientZ * firstX
        local neighborUphill = neighborGradientX * secondY + neighborGradientZ * secondX
        if not (currentSteep and currentUphill > 0) and not (neighborSteep and neighborUphill > 0) then
            local stepCost = sqrt(firstX ^ 2 + firstY ^ 2) + sqrt(secondX ^ 2 + secondY ^ 2)
            if leastAscent then
                -- Add uphill gain on each triangle, mapping world X/Y to exported Z/X.
                stepCost = stepCost + max(0, currentUphill) + max(0, neighborUphill)
            end

            local tentative = gScore[current] + stepCost
            if not gScore[neighborID] or tentative < gScore[neighborID] then
                local previous = cameFrom[neighborID]
                if previous then
                    previous[FIND_PATH_PREVIOUS_NODE] = current
                    previous[FIND_PATH_PREVIOUS_WORLD_X], previous[FIND_PATH_PREVIOUS_WORLD_Y] = edgeWorldX, edgeWorldY
                    previous[FIND_PATH_PREVIOUS_HALF_X], previous[FIND_PATH_PREVIOUS_HALF_Y] = halfWorldX, halfWorldY
                    previous[FIND_PATH_PREVIOUS_CENTER_X], previous[FIND_PATH_PREVIOUS_CENTER_Y] = centerWorldX, centerWorldY
                else
                    cameFrom[neighborID] = { current, edgeWorldX, edgeWorldY, halfWorldX, halfWorldY, centerWorldX, centerWorldY }
                end
                gScore[neighborID] = tentative
                local neighborToGoalX = destination.worldX - neighborWorldX
                local neighborToGoalY = destination.worldY - neighborWorldY
                local heuristic = sqrt(neighborToGoalX * neighborToGoalX + neighborToGoalY * neighborToGoalY)
                -- Very large tile origins can lose the grid precision required by the topology bound.
                if neighborID ~= destinationNode and not findPathTopologyDisabled[origin.mapID] then
                    heuristic = max(heuristic, GetFindPathTopologyHeuristic(neighborTile, neighborTriangleID, heuristicGoal))
                end
                PushFindPathHeap(heap, neighborID, tentative + heuristic)
            end
        end
    end

    while #heap > 0 do
        current = PopFindPathHeap(heap)
        if not current then
            break
        end

        if current == destinationNode then
            goalNode = current
            break
        end

        if not closed[current] then
            closed[current] = true
            expanded = expanded + 1
            currentTile, currentTriangleID = DecodeNode(current)
            currentTileNodeBase = current - currentTriangleID
            if current == originNode then
                currentWorldX, currentWorldY = origin.worldX, origin.worldY
            elseif sliced and expanded % 300 == 0 then
                currentWorldX, currentWorldY = GetFindPathTriangleCentroid(currentTile, currentTriangleID)
            else
                currentWorldX, currentWorldY = nil, nil
            end

            if sliced and expanded % 300 == 0 then
                if reportProgress then
                    local deltaX, deltaY = destination.worldX - currentWorldX, destination.worldY - currentWorldY
                    coroutine.yield(expanded, sqrt(deltaX * deltaX + deltaY * deltaY))
                else
                    coroutine.yield()
                end
            end

            currentGradientX, currentGradientZ, currentSteep, neighborError = nil, nil, nil, nil
            adaptive = adaptiveMaps[origin.mapID]
            -- Adaptive leaves without a steepness limit are priced from their entry point, since the centroid can be hundreds of yards off the route.
            if adaptive and current ~= originNode then
                local gradientX, gradientZ = GetFindPathTriangleGradient(currentTile, currentTriangleID)
                if gradientX ~= nil and gradientZ ~= nil and gradientX * gradientX + gradientZ * gradientZ <= MAX_UPHILL_GRADIENT_SQUARED then
                    currentGradientX, currentGradientZ, currentSteep = gradientX, gradientZ, false
                    currentWorldX, currentWorldY = cameFrom[current][FIND_PATH_PREVIOUS_WORLD_X], cameFrom[current][FIND_PATH_PREVIOUS_WORLD_Y]
                end
            end
            if currentWorldX == nil then
                currentWorldX, currentWorldY = GetFindPathTriangleCentroid(currentTile, currentTriangleID)
            end
            if adaptive then
                VisitAdaptiveNeighbors(mapTiles, currentTile, currentTriangleID, VisitNeighbor)
            else
                local triangleType = floor(currentTriangleID / TILE_TRIANGLES_PER_TYPE)
                local localTriangleID = currentTriangleID - triangleType * TILE_TRIANGLES_PER_TYPE
                local cellZ = floor(localTriangleID / TILE_CELLS_PER_AXIS)
                local cellX = localTriangleID - cellZ * TILE_CELLS_PER_AXIS
                for index = 1, 4 do
                    local neighborTile, neighborTriangleID, edgeWorldX, edgeWorldY
                    if index <= 3 then
                        neighborTile = currentTile
                        neighborTriangleID, edgeWorldX, edgeWorldY = GetFindPathNeighbor(currentTile, cellX, cellZ, FIND_PATH_NEIGHBORS[triangleType + 1][index])
                    else
                        neighborTile, neighborTriangleID, edgeWorldX, edgeWorldY = GetCrossTileNeighbor(mapTiles, currentTile, triangleType, cellX, cellZ)
                    end
                    if neighborTile and neighborTriangleID then
                        VisitNeighbor(neighborTile, neighborTriangleID, edgeWorldX, edgeWorldY)
                    end
                end
            end
            if neighborError then
                return nil, "NO_PATH", neighborError
            end
        end
    end

    if not goalNode then
        return nil, "NO_PATH", "no permitted walking route connects the terrain triangles"
    end

    local hops = {}
    local current = goalNode
    while current ~= originNode do
        hops[#hops + 1] = current
        current = cameFrom[current][FIND_PATH_PREVIOUS_NODE]
    end

    -- Triangles without a steepness limit allow any direction, so their centroids are skipped and their shared edges can slide.
    local straighten = adaptiveMaps[origin.mapID]
    local function IsFreeTriangle(node)
        local gradientX, gradientZ = GetFindPathTriangleGradient(DecodeNode(node))
        return gradientX ~= nil and gradientZ ~= nil and gradientX * gradientX + gradientZ * gradientZ <= MAX_UPHILL_GRADIENT_SQUARED
    end

    local path = {
        { mapID = origin.mapID, worldX = origin.worldX, worldY = origin.worldY },
    }
    local portals = {} --- @type table<integer, LibNavMesh.PathPortal>
    for index = #hops, 1, -1 do
        local node = hops[index]
        local previous = cameFrom[node]
        local point = { mapID = origin.mapID, worldX = previous[FIND_PATH_PREVIOUS_WORLD_X], worldY = previous[FIND_PATH_PREVIOUS_WORLD_Y] }
        path[#path + 1] = point
        if straighten and (previous[FIND_PATH_PREVIOUS_HALF_X] ~= 0 or previous[FIND_PATH_PREVIOUS_HALF_Y] ~= 0)
            and IsFreeTriangle(previous[FIND_PATH_PREVIOUS_NODE]) and IsFreeTriangle(node) then
            portals[#path] = {
                halfX = previous[FIND_PATH_PREVIOUS_HALF_X],
                halfY = previous[FIND_PATH_PREVIOUS_HALF_Y],
                centerX = previous[FIND_PATH_PREVIOUS_CENTER_X],
                centerY = previous[FIND_PATH_PREVIOUS_CENTER_Y],
            }
        end

        if node ~= goalNode then
            -- Entering and leaving through the same edge line would run the route along a triangle boundary, so step just inside the triangle.
            local following = cameFrom[hops[index - 1]]
            local alongX = previous[FIND_PATH_PREVIOUS_HALF_Y] ~= 0 and following[FIND_PATH_PREVIOUS_HALF_Y] ~= 0
                and previous[FIND_PATH_PREVIOUS_CENTER_X] == following[FIND_PATH_PREVIOUS_CENTER_X]
            local alongY = previous[FIND_PATH_PREVIOUS_HALF_X] ~= 0 and following[FIND_PATH_PREVIOUS_HALF_X] ~= 0
                and previous[FIND_PATH_PREVIOUS_CENTER_Y] == following[FIND_PATH_PREVIOUS_CENTER_Y]
            if (alongX or alongY) and straighten and IsFreeTriangle(node) then
                local centroidX, centroidY = GetFindPathTriangleCentroid(DecodeNode(node))
                local worldX = (previous[FIND_PATH_PREVIOUS_WORLD_X] + following[FIND_PATH_PREVIOUS_WORLD_X]) / 2
                local worldY = (previous[FIND_PATH_PREVIOUS_WORLD_Y] + following[FIND_PATH_PREVIOUS_WORLD_Y]) / 2
                if alongX then
                    worldX = worldX + (centroidX > previous[FIND_PATH_PREVIOUS_CENTER_X] and PATH_PORTAL_INSET or -PATH_PORTAL_INSET)
                else
                    worldY = worldY + (centroidY > previous[FIND_PATH_PREVIOUS_CENTER_Y] and PATH_PORTAL_INSET or -PATH_PORTAL_INSET)
                end
                path[#path + 1] = { mapID = origin.mapID, worldX = worldX, worldY = worldY }
            elseif not (straighten and IsFreeTriangle(node)) then
                local worldX, worldY = GetFindPathTriangleCentroid(DecodeNode(node))
                path[#path + 1] = { mapID = origin.mapID, worldX = worldX, worldY = worldY }
            end
        end
    end
    path[#path + 1] = { mapID = destination.mapID, worldX = destination.worldX, worldY = destination.worldY }

    if straighten then
        StraightenPortals(path, portals)
    end
    path = SmoothPath(path, mapTiles, leastAscent, sliced, reportProgress)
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
local asyncSearches = {} --- @type LibNavMesh.AsyncSearch[]
local asyncDriver --- @type Frame?

--- Resume queued searches until the per-frame time budget is spent.
local function RunAsyncSearches()
    local startedAt = DebugProfileStop()
    while asyncSearches[1] and DebugProfileStop() - startedAt < ASYNC_FRAME_BUDGET_MS do
        local search = asyncSearches[1]
        local results = { coroutine.resume(search.thread) }
        if coroutine.status(search.thread) == "dead" then
            table.remove(asyncSearches, 1)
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
        thread = coroutine.create(function() return FindPathCore(origin, destination, cost, true, progressCallback ~= nil) end),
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
    if lengthSquared <= 0.000001 then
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

        if furthestIndex and maximumDistance > 2.5 then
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
    local overlay = table.remove(unusedPathOverlays) or { pathSegmentTextures = {}, pathCapTextures = {} }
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
    local debugPathHandle --- @type LibNavMesh.PathDisplayHandle?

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
        local tileY = floor(32 - worldPosition.worldY / TILE_SIZE)
        local tileX = floor(32 - worldPosition.worldX / TILE_SIZE)
        local mapTiles = compiledTiles[worldPosition.mapID]
        local tile = mapTiles and mapTiles[tileY .. "_" .. tileX]
        if not tile then
            return nil, string.format("compiled tile_%d_%d is not loaded for map ID %d", tileY, tileX, worldPosition.mapID)
        end

        local gridX = (worldPosition.worldY - tile.originX) / tile.gridStep
        local gridZ = (worldPosition.worldX - tile.originZ) / tile.gridStep
        local gridTolerance = 0.0001
        local outsideGrid = gridX < -gridTolerance or gridX > TILE_GRID_SIDE - 1 + gridTolerance
            or gridZ < -gridTolerance or gridZ > TILE_GRID_SIDE - 1 + gridTolerance
        if outsideGrid then
            return nil, "position falls outside the compiled tile grid"
        end
        gridX = max(0, min(TILE_GRID_SIDE - 1, gridX))
        gridZ = max(0, min(TILE_GRID_SIDE - 1, gridZ))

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

        local viewerTileX = floor(32 - worldPosition.worldY / TILE_SIZE)
        local viewerTileY = floor(32 - worldPosition.worldX / TILE_SIZE)
        print(string.format("LibNavMesh: UIMapID=%d mapID=%d local x=%.6f y=%.6f", uiMapID, worldPosition.mapID, uiMapPosition.x, uiMapPosition.y))
        print(string.format("LibNavMesh: worldX=%.3f worldY=%.3f candidate tile=adt_%d_%d.obj", worldPosition.worldX, worldPosition.worldY, viewerTileX, viewerTileY))

        local mapTiles = compiledTiles[worldPosition.mapID]
        local compiledTile = mapTiles and mapTiles[viewerTileX .. "_" .. viewerTileY]
        if compiledTile then
            print(string.format("LibNavMesh: tile data loaded; terrain triangles=%d/%d", compiledTile.triangleCount, compiledTile.triangleSlots))
        else
            print("LibNavMesh: candidate tile data is not loaded.")
        end

        local roundTripPosition = GetUIMapPosition(worldPosition, uiMapID)
        if roundTripPosition then
            print(string.format("LibNavMesh: world-to-local round-trip delta x=%+.8f y=%+.8f", roundTripPosition.x - uiMapPosition.x, roundTripPosition.y - uiMapPosition.y))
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

    local debugPaths = {}       --- @type table<integer, LibNavMesh.DebugPath>
    local nextDebugPathID = 1
    local currentDebugPath      --- @type LibNavMesh.DebugPath?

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
                    print(string.format("LibNavMesh path %d: overlay failed: %s: %s", debugPath.id, tostring(errorCode), tostring(message)))
                    return
                end
                debugPath.display = handle
                debugPath.route = route
                print(string.format("LibNavMesh path %d: routed %d legs, %d points, %.1f yd planar in %.0f ms. Open the World Map to view it.",
                    debugPath.id, #waypoints - 1, #route, routeLength, DebugProfileStop() - startedAt))
                if mode ~= "async" then
                    print(string.format("LibNavMesh path %d: %s search took %.0f ms without frame scheduling; %d coroutine yields.",
                        debugPath.id, mode, searchMilliseconds, yields))
                end
                return
            end

            local function FinishLeg(legPath, errorCode, message)
                if token ~= debugPath.refreshToken then
                    return
                end

                if not legPath then
                    print(string.format("LibNavMesh path %d: leg %d -> %d failed: %s: %s", debugPath.id, leg, leg + 1, tostring(errorCode), tostring(message)))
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
                        print(string.format("LibNavMesh path %d: leg %d/%d: searched %d triangles; search point %.0f yd from goal (straight line); %.1f s elapsed...",
                            debugPath.id, leg, #waypoints - 1, expanded, distanceToGoal, (DebugProfileStop() - startedAt) / 1000))
                    end
                end)
            else
                local legPath, errorCode, message
                local legStartedAt = DebugProfileStop()
                if mode == "sync" then
                    legPath, errorCode, message = LibNavMesh.FindPath(waypoints[leg], waypoints[leg + 1])
                else
                    local thread = coroutineCreate(function() return FindPathCore(waypoints[leg], waypoints[leg + 1], nil, true, true) end)
                    while true do
                        local ok, result, code, diagnostic = coroutineResume(thread)
                        if not ok then
                            errorCode, message = "SEARCH_FAILED", tostring(result)
                            break
                        elseif coroutineStatus(thread) == "dead" then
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
        print(string.format("LibNavMesh path %d: routing %d legs...", debugPath.id, #waypoints - 1))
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
        local action = (arguments[1] or ""):lower()
        if action == "new" then
            local debugPath = { id = nextDebugPathID, waypoints = {}, closed = false, mode = "async" }
            nextDebugPathID = nextDebugPathID + 1
            debugPaths[debugPath.id] = debugPath
            currentDebugPath = debugPath
            print(string.format("LibNavMesh path %d created and selected. Add waypoints with /libnavmesh path add [uiMapId] [x] [y].", debugPath.id))
        elseif action == "add" then
            local debugPath = currentDebugPath
            if not debugPath then
                print("LibNavMesh path: no path selected. Use /libnavmesh path new first.")
                return
            end

            if debugPath.closed then
                print(string.format("LibNavMesh path %d is closed. Use /libnavmesh path new to start another path.", debugPath.id))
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
                print(string.format("LibNavMesh path: UI map %d has no world position for (%.4f, %.4f).", uiMapID, x, y))
                return
            end

            local waypoint = { mapID = mapID, worldX = worldPosition.x, worldY = worldPosition.y }
            if #debugPath.waypoints > 0 and debugPath.waypoints[1].mapID ~= mapID then
                print(string.format("LibNavMesh path: waypoint is on map %d but path %d is on map %d; cross-map paths are not supported.", mapID, debugPath.id, debugPath.waypoints[1].mapID))
                return
            end

            debugPath.waypoints[#debugPath.waypoints + 1] = waypoint
            print(string.format("LibNavMesh path %d: waypoint %d = map %d worldX=%.3f worldY=%.3f tile=adt_%d_%d",
                debugPath.id, #debugPath.waypoints, mapID, waypoint.worldX, waypoint.worldY,
                floor(32 - waypoint.worldY / TILE_SIZE), floor(32 - waypoint.worldX / TILE_SIZE)))
        elseif action == "mode" then
            local mode = (arguments[2] or ""):lower()
            if (mode ~= "async" and mode ~= "sync" and mode ~= "sliced") or #arguments ~= 2 then
                print("Usage: /libnavmesh path mode <async|sync|sliced>")
                return
            end
            local debugPath = ResolveDebugPath()
            if debugPath then
                debugPath.mode = mode
                print(string.format("LibNavMesh path %d: routing mode %s applies to the next routing.", debugPath.id, mode))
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
                print(string.format("Usage: /libnavmesh path remove [index]  (path %d has %d waypoints)", debugPath.id, #debugPath.waypoints))
            else
                table.remove(debugPath.waypoints, index)
                print(string.format("LibNavMesh path %d: removed waypoint %d; %d remaining.", debugPath.id, index, #debugPath.waypoints))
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
                print(string.format("LibNavMesh path %d closed with %d waypoints.", debugPath.id, #debugPath.waypoints))
                RefreshDebugPath(debugPath)
            end
        elseif action == "select" then
            local debugPath = ResolveDebugPath(arguments[2])
            if debugPath then
                currentDebugPath = debugPath
                print(string.format("LibNavMesh path %d selected.", debugPath.id))
            end
        elseif action == "delete" then
            local debugPath = ResolveDebugPath(arguments[2])
            if debugPath then
                HideDebugPath(debugPath)
                debugPaths[debugPath.id] = nil
                if currentDebugPath == debugPath then
                    currentDebugPath = nil
                end
                print(string.format("LibNavMesh path %d deleted.", debugPath.id))
            end
        elseif action == "dump" then
            local debugPath = ResolveDebugPath(arguments[2])
            if debugPath then
                print(string.format("LibNavMesh path %d: %d input waypoints", debugPath.id, #debugPath.waypoints))
                for index, waypoint in ipairs(debugPath.waypoints) do
                    print(string.format("input %d: %d %.17g %.17g", index, waypoint.mapID, waypoint.worldX, waypoint.worldY))
                end
                if debugPath.route then
                    print(string.format("LibNavMesh path %d: %d route points", debugPath.id, #debugPath.route))
                    for index, point in ipairs(debugPath.route) do
                        print(string.format("route %d: %d %.17g %.17g", index, point.mapID, point.worldX, point.worldY))
                    end
                else
                    print(string.format("LibNavMesh path %d: route is unavailable or still routing.", debugPath.id))
                end
            end
        elseif action == "list" then
            local count = 0
            for id = 1, nextDebugPathID - 1 do
                local debugPath = debugPaths[id]
                if debugPath then
                    count = count + 1
                    print(string.format("LibNavMesh path %d%s: %s, %d waypoints%s", id, debugPath == currentDebugPath and " (selected)" or "",
                        debugPath.closed and "closed" or "open", #debugPath.waypoints, debugPath.display and ", displayed" or ""))
                    for index, waypoint in ipairs(debugPath.waypoints) do
                        print(string.format("  %d: map %d worldX=%.3f worldY=%.3f", index, waypoint.mapID, waypoint.worldX, waypoint.worldY))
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

            local heightText = sample.height and string.format("%.3f", sample.height) or "unavailable"
            local slopeText = sample.surfaceSlopeDegrees and string.format("%.2f", sample.surfaceSlopeDegrees) or "unavailable"
            print(string.format(
                "LibNavMesh: sample grid=(%.3f,%.3f) triangle=%d height=%s surface-slope=%s degrees present=%s",
                sample.gridX,
                sample.gridZ,
                sample.triangleID,
                heightText,
                slopeText,
                sample.present and "yes" or "no"
            ))
        elseif message == "route" or message:match("^route%s") then
            local argument = message:match("^route%s*(.-)%s*$"):lower()
            local cost
            if argument == "" or argument == "planar" then
                cost = LibNavMesh.PathCost.PLANAR_DISTANCE
            elseif argument == "ascent" then
                cost = LibNavMesh.PathCost.LEAST_ASCENT
            else
                print("Usage: /libnavmesh route [planar | ascent]")
                return
            end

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
                print(string.format("LibNavMesh route failed after %.3f ms: %s: %s", findElapsedMilliseconds, tostring(errorCode), tostring(errorMessage)))
                return
            end

            local waypoints = assert(LibNavMesh.GetPathWaypoints(path))
            local displayPath = SimplifyPathForOverlay(waypoints)
            local overlayStartedAt = DebugProfileStop()
            local success, overlayErrorCode, overlayErrorMessage = SetDebugPath(path)
            local overlayElapsedMilliseconds = DebugProfileStop() - overlayStartedAt
            if not success then
                print(string.format("LibNavMesh overlay failed after %.3f ms: %s: %s", overlayElapsedMilliseconds, tostring(overlayErrorCode), tostring(overlayErrorMessage)))
                return
            end
            print(string.format("LibNavMesh route: origin=(%.3f, %.3f) destination=(%.3f, %.3f)", origin.worldX, origin.worldY, destination.worldX, destination.worldY))
            print(string.format("LibNavMesh route: cost=%s; FindPath=%.3f ms; full waypoints=%d; route segments=%d", cost, findElapsedMilliseconds, #waypoints, max(0, #waypoints - 1)))
            print(string.format("LibNavMesh route: displayed waypoints=%d; displayed segments=%d; overlay=%.3f ms", #displayPath, max(0, #displayPath - 1), overlayElapsedMilliseconds))

            local uiMapID = GetBestMapForUnit("player")
            if uiMapID then
                local startLocal = GetUIMapPosition(origin, uiMapID)
                local endLocal = GetUIMapPosition(destination, uiMapID)
                if startLocal and endLocal then
                    print(string.format("LibNavMesh route: UIMapID=%d local origin=(%.6f, %.6f) destination=(%.6f, %.6f)", uiMapID, startLocal.x, startLocal.y, endLocal.x, endLocal.y))
                else
                    print("LibNavMesh route: world-to-local conversion unavailable for the player's current UI map.")
                end
            end
            print("LibNavMesh route: fixture route set. Open the World Map to view it.")
        elseif message == "path" or message:match("^path%s") then
            local arguments = {}
            for token in message:gmatch("%S+") do
                arguments[#arguments + 1] = token
            end
            table.remove(arguments, 1)
            HandleDebugPathCommand(arguments)
        elseif message == "clear" then
            ClearDebugOverlay()
            LibNavMesh.ClearDestination()
            for _, debugPath in pairs(debugPaths) do
                HideDebugPath(debugPath)
            end
            print("LibNavMesh: path overlay cleared.")
        else
            print("Usage: /libnavmesh sample | route [planar | ascent] | path ... | clear")
        end
    end

    SLASH_LIBNAVMESH1 = "/libnavmesh"
    SlashCmdList.LIBNAVMESH = HandleLibNavMeshSlashCommand
end -- End of debugging and testing region

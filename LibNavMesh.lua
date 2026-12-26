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
if not LibNavMesh then return end -- no upgrade needed

------------------------------------------------------------------------------------------------------------------------
-- Aliases
------------------------------------------------------------------------------------------------------------------------

-- Lua local aliases
local abs = math.abs
local assert = assert
local byte = string.byte
local cocreate = coroutine.create
local coresume = coroutine.resume
local costatus = coroutine.status
local coyield = coroutine.yield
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
local pcall = pcall
local print = print
local setmetatable = setmetatable
local sort = table.sort
local sqrt = math.sqrt
local sub = string.sub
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
local GetUnitSpeed = _G.GetUnitSpeed
local IsSwimming = _G.IsSwimming
local NewTicker = C_Timer and C_Timer.NewTicker
local UnitPosition = _G.UnitPosition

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

-- Compiled tile data layout (see docs/NAVMESH_COMPILER.md)
--- How generated tile files encode their packed byte fields; one table, as Lua allows a file only 200 local variables.
local TILE_ENCODING = {
    NAME = "zlib-base64", -- Must match the compiler's kByteEncoding.
    ZLIB = 1, -- Enum.CompressionMethod.Zlib.
    FIELDS = {
        "cellMap", "fineTriangles", "clusterGraph", "clusterPaths", "groupExtras", "groundMasks", "layerCells", "layerPieces", "layerMasks", "layerLinks", "linkGaps",
        "slides", "landmarkTimes", "walkTimes",
    },
    DecodeBase64 = C_EncodingUtil and C_EncodingUtil.DecodeBase64,
    DecompressString = C_EncodingUtil and C_EncodingUtil.DecompressString,
}
local TILE_SCHEMA_VERSION = 1 -- Generated data schema this runtime reads; must match the compiler's kSchemaVersion.
local TILE_TRIANGLE_SLOTS = 65536 -- Triangle IDs per tile: four triangle types for each cell.
local TILE_TRIANGLES_PER_TYPE = TILE_CELLS_PER_AXIS * TILE_CELLS_PER_AXIS -- Triangle IDs of each triangle type.
local TILE_GROUPS_PER_AXIS = TILE_CELLS_PER_AXIS / 2 -- Aligned 2-by-2 cell groups per side of a tile; the cell map has one uint16 per group.
local CELL_MAP_BYTE_COUNT = TILE_GROUPS_PER_AXIS * TILE_GROUPS_PER_AXIS * 2 -- Bytes of a cell map.
local CELL_MAP_EMPTY = 0 -- Cell map value of a fine group whose triangles are all absent.
local CELL_MAP_FINE_BASE = 24 -- Cell map values from this up index a fine record; the values below are merged leaves.
local FINE_RECORD_BYTES = 4 -- Bytes of a fine record: one per cell, cellZ % 2 * 2 + cellX % 2, with 2 bits per triangle, type 0 lowest.
local TRIANGLE_CODE_STEPS = { [0] = 1, 4, 16, 64 } -- Value of one unit of each triangle type's code in its cell's byte.
local TRIANGLE_ABSENT = 0 -- Fine triangle code: no terrain, a missing height, or steep ground, which a player only slides down.
local TRIANGLE_WALKABLE = 1 -- Fine triangle code: present and not steep. Codes 2 and 3 are water (see SURFACE).

-- Walkable surfaces: water classes, ground masks and layers (see docs/NAVMESH_COMPILER.md#surface-fields). One table, since the main chunk is
-- near Lua 5.1's limit of 200 locals; functions on the search's hot path copy the fields they read into locals.
local SURFACE = {
    DEEP_WATER = 3, -- Triangle code of deep water, where the player fatigues; 2 is other water the player swims in.
    CELL_MAP_CLASS_STEP = 8, -- Cell map values of merged leaves are level + this * (triangle code - 1), for ground and both kinds of water.
    CLUSTER_MODE_STEP = 4096, -- The entrance count of a cluster holds its edge mode from this bit up.
    CLUSTER_TIERED_FLAG = 32768, -- Added to the entrance count of a cluster whose entrances have an edge count per fall tier.
    SAMPLES_PER_CELL = 16, -- Raster samples per cell side.
    LAST_SAMPLE = 15, -- Highest sample coordinate within a cell.
    WALK_LINK_RADIUS = 1, -- Samples around a hop's end sample, along each axis, that a leaf walk may link straight to the end.
    SAMPLES_PER_GRID_STEP = 8, -- Raster samples per grid step.
    SAMPLES_PER_TILE = 2048, -- Raster samples per tile side.
    STEP = TILE_SIZE / 2048, -- Yards per raster sample.
    GROUP_EXTRA_BYTES = 16, -- Bytes per extended record in groupExtras: four ground mask numbers, then four layer cell numbers.
    GROUND_MASK_BYTES = 33, -- Bytes of a ground mask: a sample mask, then the open sides of the cell's triangles.
    SAMPLE_MASK_BYTES = 32, -- Bytes of a sample mask: bit sampleX % 8 of byte sampleZ * 2 + floor(sampleX / 8).
    LAYER_CELL_BYTES = 10, -- Bytes of a layer cell: cell, first piece, piece count, first link (uint24) and link count.
    LAYER_PIECE_BYTES = 2, -- Bytes of a layer piece: its mask number in bits 0-13 and its movement class in bits 14-15, as uint16.
    PIECE_CLASS_STEP = 64, -- Value of the movement class's lowest bit in a piece's high byte.
    LINK_GAP_BYTES = 6, -- Bytes of a link gap: cell, sample, source node, and side + target node * 8 as uint16.
    GROUND_LOOK_BACK = 1.5, -- Samples before the blocked part of a segment from which its walk looks for where the ground ends.
    GROUND_LOOK_AHEAD = 40, -- Most samples that search goes on over ground.
    LAYER_LINK_BYTES = 4, -- Bytes of a link: source node, direction + target node * 8 as uint16, and the source-side sample.
    NODE_BASE = 4, -- A cell's nodes are its ground triangles 0 to 3, then its layer pieces from this number up.
    PIECE_LEAF_BASE = 268435456, -- 2^28: leaf keys of layer pieces, above every triangle leaf key; must match navmesh_compile.
    PIECE_LEAF_NODE_SLOTS = 256, -- Piece leaf key stride per cell: (tile index * cells per tile + cell) * slots + node.
    LINK_PORTAL_BASE = 1073741824, -- 2^30: portal keys of links, above every triangle portal key; must match navmesh_compile.
    LINK_PORTAL_TILE_SLOTS = 262144, -- 2^18: link portal keys per tile, one per link record.
    LINK_PORTAL_SIDE = 4, -- Side under which a leaf lists its link portals; no triangle side has it.
    LINK_ENTERED_SIDE = 5, -- Side through which a leaf is entered from a link or a slide, so that none of its portals is skipped.
    MASK_BIT_VALUES = { [0] = 1, 2, 4, 8, 16, 32, 64, 128, 256, 512, 1024, 2048, 4096, 8192, 16384, 32768, 65536 }, -- Value of each bit of a mask row, and of the one past it.
    -- Cell offset of each link direction (1 +X, 2 +Z, 3 -X, 4 -Z), and the reverse of each direction; 0 stays in the cell.
    LINK_DELTA_X = { 1, 0, -1, 0 },
    LINK_DELTA_Z = { 0, 1, 0, -1 },
    LINK_REVERSE = { [0] = 0, 3, 4, 1, 2 },
    -- Positions along a cell side from its middle outward, short of the corners, where an open side's crossing is sought.
    EDGE_ORDER = { 7, 8, 6, 9, 5, 10, 4, 11, 3, 12, 2, 13, 1, 14 },
    -- The triangle type of each sample of a cell, by sampleZ * 16 + sampleX: the lowest type containing its center, so that a
    -- sample on a diagonal belongs to the lower of its two triangles, as navmesh_compile assigns them.
    SAMPLE_TRIANGLE = {},
    SAMPLE_TRIANGLE_STEP = {}, -- TRIANGLE_CODE_STEPS of each sample's triangle type, by sampleZ * 16 + sampleX.
    -- Convex parts of a cell that triangles of one code make up: 1 to 4 the two on one side of a diagonal, 5 to 8 a single one. Each is
    -- bounded by signs in pairs, signX * x + signZ * z >= 0 from the cell's center.
    SHAPE_BOUNDS = { { 1, 1 }, { 1, -1 }, { -1, 1 }, { -1, -1 }, { 1, 1, 1, -1 }, { 1, 1, -1, 1 }, { -1, 1, -1, -1 }, { 1, -1, -1, -1 } },
    SHAPE_FIRSTS = {}, -- First sample that a shape touches in each row of its cell, by shape and row; shape 0 is the whole cell.
    SHAPE_LASTS = {}, -- Last sample, likewise.
    SHAPE_SLOTS = 9, -- Shapes, with 0.
    HEADING_SIDES = { [0] = { 3, 4, 1, 2 }, { 3, 2, 1, 4 }, { 1, 4, 3, 2 }, { 1, 2, 3, 4 } }, -- Sides (1 +X, 2 +Z, 3 -X, 4 -Z), those ahead first, by 2 toward +X and 1 toward +Z.
    DIAGONAL = sqrt(0.5), -- Share of a diagonal step along each axis.
    BLOCKED_PLACES = 4, -- Blocked places a query remembers; more reject few further segments and take longer to look through.
    -- Cluster paths: the compiler's straightened path of every edge (see docs/NAVMESH_COMPILER.md#cluster-paths).
    PATH_UNITS_PER_SAMPLE = 64, -- A stored path position is in these fractions of a raster sample from its cluster's corner.
    PATH_FLAG = 32768, -- Bit 15 of a path header (surfaces follow), of a point's X (a slide's mouth) or of its Z (surfaces follow).
    PATH_MISSING = 16384, -- Bit 14 of a path header: the compiler stored no path for the edge.
    PATH_PIECE_SLOTS = 64, -- A stored surface is 1 + its cell in the cluster * this + its piece number; 0 is the ground.
}
for sampleZ = 0, SURFACE.LAST_SAMPLE do
    for sampleX = 0, SURFACE.LAST_SAMPLE do
        local x, z = sampleX + 0.5 - SURFACE.SAMPLES_PER_CELL / 2, sampleZ + 0.5 - SURFACE.SAMPLES_PER_CELL / 2
        local absX, absZ = abs(x), abs(z)
        local triangleType = 3
        if x >= absZ then
            triangleType = 0
        elseif z >= absX then
            triangleType = 1
        elseif -x >= absZ then
            triangleType = 2
        end
        SURFACE.SAMPLE_TRIANGLE[sampleZ * SURFACE.SAMPLES_PER_CELL + sampleX] = triangleType
        SURFACE.SAMPLE_TRIANGLE_STEP[sampleZ * SURFACE.SAMPLES_PER_CELL + sampleX] = TRIANGLE_CODE_STEPS[triangleType]
    end
end
for shape = 0, SURFACE.SHAPE_SLOTS - 1 do
    local bounds = SURFACE.SHAPE_BOUNDS[shape] or { 0, 0 }
    local firsts, lasts = {}, {}
    for sampleZ = 0, SURFACE.LAST_SAMPLE do
        firsts[sampleZ], lasts[sampleZ] = SURFACE.SAMPLES_PER_CELL, -1
        for sampleX = 0, SURFACE.LAST_SAMPLE do
            local x, z = sampleX + 0.5 - SURFACE.SAMPLES_PER_CELL / 2, sampleZ + 0.5 - SURFACE.SAMPLES_PER_CELL / 2
            if bounds[1] * x + bounds[2] * z >= 0 and (bounds[3] or 0) * x + (bounds[4] or 0) * z >= 0 then
                firsts[sampleZ], lasts[sampleZ] = min(firsts[sampleZ], sampleX), sampleX
            end
        end
    end
    SURFACE.SHAPE_FIRSTS[shape], SURFACE.SHAPE_LASTS[shape] = firsts, lasts
end

-- Slides: one-way moves down steep ground, from a mouth to a landing (see docs/NAVMESH_COMPILER.md#slides).
local SLIDE = {
    HEADER_BYTES = 32, -- Bytes of the slides field's header: a uint16 index of the first slide of each cluster.
    BYTES = 6, -- Bytes of a slide.
    DROP_SCALE = 32, -- Units of a stored drop per yard.
    CLUSTER_SAMPLES = 512, -- Raster samples per cluster side.
    PORTAL_BASE = 2147483648, -- 2^31: portal keys of slides, above every link portal key; must match navmesh_compile.
    TILE_SLOTS = 262144, -- 2^18: slide portal keys per tile.
    CLUSTER_SLOTS = 16384, -- 2^14: slide portal keys per cluster.
    FALL_TIERS = { [0] = 13, 30, 65, 82 }, -- Fall limits the cluster graph is built for, in yards; must match navmesh_compile.
    LAST_TIER = 3, -- Highest index in FALL_TIERS.
    DEFAULT_MAX_FALL = 13, -- Default fall limit in yards: shorter falls do no damage.
}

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

-- A merged water leaf's cell map value gives its size and alignment directly, as a merged ground leaf's level does.
for value = SURFACE.CELL_MAP_CLASS_STEP, CELL_MAP_FINE_BASE - 1 do
    local level = value % SURFACE.CELL_MAP_CLASS_STEP
    ADAPTIVE_LEVEL_SIZES[value], ADAPTIVE_LEVEL_ALIGNED[value] = ADAPTIVE_LEVEL_SIZES[level], ADAPTIVE_LEVEL_ALIGNED[level]
end

-- Travel speeds and costs (see docs/PLAYER_MOVEMENT.md)
local TRAVEL = {
    GROUND_SPEED = 7, -- Yards per second on the ground when the client gives no usable speed.
    SWIM_SPEED = 4.7222218513489, -- Yards per second swimming when the client gives no usable speed.
    SWIM_PENALTY = 1.01, -- Cost of swimming as a multiple of its real time, so that the dry route wins a near tie; reported times leave it out.
    DEEP_WATER_PENALTY = 4, -- Default cost of swimming in deep water, where the player fatigues, as a multiple of swimming elsewhere.
    COST_TOLERANCE = 0.000001, -- Relative difference below which two costs count as equal.
}

-- Landmarks: entrances with known travel times from and to every other, which bound the time a cluster search still needs (see
-- docs/NAVMESH_COMPILER.md#landmark-times).
local LANDMARK = {
    HEADER_BYTES = 68, -- Bytes before the first time: uint16 landmark count, uint16 milliseconds per time unit and a uint32 offset per cluster.
    ENTRANCE_BYTES = 4, -- Bytes of an entrance's times per landmark: uint16 time from it, then to it.
    NO_WAY = 65535, -- Stored time where there is no way.
    PACES = { 1 / 7, 1.01 / 4.7222218513489, 4 * 1.01 / 4.7222218513489 }, -- Seconds per yard of the stored times, by triangle code; must match navmesh_compile.
    MAX_BOUNDS = 6, -- Bounds a search keeps, the best at the origin; each costs a byte call per entrance reached, and more hardly save expansions.
}

-- Flights between the flight points of a map (see docs/NAVMESH_COMPILER.md#travel-links).
local FLIGHT = {
    POINT_FIELDS = 4, -- Values per flight point: TaxiNodes ID, worldX, worldY and floor.
    FIELDS = 3, -- Values per flight: the IDs of its two flight points and its length in yards.
    LANDMARK_BYTES = 8, -- Bytes per flight point and landmark: four uint16 times.
    WALK_BYTES = 2, -- Bytes per ordered pair of flight points: a uint16 time.
    SPEED = 30, -- Yards per second of a flight along its stored length, timed in game.
}

-- Boats, zeppelins and skyboats, which run in loops over their stops (see docs/WORLD_FEATURES.md#transport-links).
local TRANSPORT = {
    STOP_FIELDS = 8, -- Values per stop: TaxiPath ID, number in the loop, stops of the loop, worldX, worldY, floor, yards to the next stop, seconds stopped.
    SPEED = 30, -- Yards per second along the stored length, timed in game.
    RAMP_SECONDS = 30, -- Seconds each ride takes longer than at that speed, to speed up and slow down; timed in game.
    -- Who may use the transports in service, by TaxiPath ID; no client table tells either.
    FACTIONS = {
        [241] = "Neutral", -- Ratchet, Booty Bay
        [285] = "Horde", -- Orgrimmar, Grom'gol
        [292] = "Alliance", -- Menethil Harbor, Theramore
        [293] = "Alliance", -- Rut'theran Village, Auberdine
        [301] = "Horde", -- Undercity, Grom'gol
        [302] = "Horde", -- Orgrimmar, Undercity
        [303] = "Alliance", -- Feathermoon Stronghold, Forgotten Coast
        [11167] = "Alliance", -- Menethil Harbor, Southshore, Auberdine
        [11391] = "Neutral", -- Steamwheedle Port, Powderfuse Port
        [11398] = "Alliance", -- Dalaran, Zephras Isle
        [11457] = "Horde", -- Skywatcher Plateau, Zephras Isle
        [11616] = "Alliance", -- Auberdine, Stormwind
    },
    -- Factions by argument of the debug commands; "All" takes both factions' transports, for tests.
    DEBUG_FACTIONS = { alliance = "Alliance", horde = "Horde", all = "All", none = "none" },
}

-- Terrain sampling and walkability
local TILE_ENDPOINT_GRID_TOLERANCE = 0.000001 -- Grid units a route endpoint may lie outside its tile grid; covers rounding at seams.
local PARALLEL_EPSILON = 0.000000000001 -- Below this, a denominator or slope difference counts as zero.
local TRIANGLE_WEIGHT_EPSILON = 0.0000001 -- Include edge points despite floating-point rounding.
local ENDPOINT_SNAP_RADIUS = 40 -- Default yards searched for a walkable surface around an endpoint that is on none, such as one inside a placed object.
local ENDPOINT_SNAP_INSET = 0.01 -- Yards a snapped endpoint is moved from the edge of the nearest triangle or sample toward its center.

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
local CLUSTER_COST_SCALE = 1 / 8 -- Yards per unit of a stored intra-cluster length.
local CLUSTER_EDGE_BYTES = { [0] = 3, 3, 3, 5, 7 } -- Bytes of an edge by edge mode: all walked, all swum, all deep, walked and swum, any mix with deep.
local CLUSTER_HUB_BITS = 16 -- Reachability hubs recorded per cluster entrance.
local CLUSTER_MASK_BYTES = 16 -- Bytes of an entrance's hub masks: two uint16 per fall tier.

-- Segment walkability and path smoothing
local PATH_SMOOTH_PROBE_STEP = 0.0001 -- Yards past a leaf boundary used to identify the next leaf.
local PATH_SMOOTH_TIE_TOLERANCE = 0.000001 -- Treat a segment this close to a triangle diagonal as lying on both triangles.
local PATH_SMOOTH_DIAGONAL_BAND = 2 * PATH_SMOOTH_TIE_TOLERANCE -- Farther than this from a diagonal, a point is in one triangle only.
local PATH_SMOOTH_CROSSING_TOLERANCE = 0.000001 -- Yards within which a segment ending on a diagonal or leaf boundary only touches it.
local PATH_SMOOTH_EDGE_TOLERANCE = 0.000001 -- Yards a segment may extend past loaded terrain and still count as walkable; covers rounding.
local PATH_SMOOTH_SEAM_TOLERANCE = 0.000001 -- Grid units a probe may overshoot a tile edge and still count as inside it; covers rounding.
local PATH_BOUNDARY_TOLERANCE = 0.000001 -- Yards within which a segment is treated as lying on a leaf boundary line; covers rounding.
local PATH_BOUNDARY_OFFSET = 0.005 -- Yards to each side at which a segment on a leaf boundary is also checked; must exceed PATH_BOUNDARY_TOLERANCE.
local PATH_SMOOTH_YIELD_INTERVAL = 125 -- Segment tests between yields of a sliced search.
local PATH_SMOOTH_LOOK_AHEAD = 16 -- Most waypoints the second smoothing pass looks ahead.
local PATH_PULL = { -- Moving the corners of a route to where it is shortest.
    NEAR_STEP = 0.1, -- Yards of the first move tried for a corner pulled before, which is mostly near its place; each that works doubles the next.
    TOLERANCE = 0.05, -- Yards within which a corner's place is settled.
    LEAST_GAIN = 0.0001, -- Seconds a move must save.
    SPLIT_GAIN = 0.05, -- Seconds splitting a corner in two must save, as it adds a waypoint.
    SPLIT_TOLERANCE = 0.5, -- Yards within which the two corners of a split are placed; most splits are not kept, and the next pass pulls those that are tight.
    MAX_PASSES = 12, -- Most times the corners of a route are gone through.
    INSET = PATH_BOUNDARY_OFFSET, -- Yards a funnel's corners keep from the ends of an opening, as the segment test looks that far beside a boundary line.
    MOVE_PAST = 1.5, -- Insets past the end of its opening that a corner is moved when nothing holds it.
    CLEAR_SHARE = 0.38, -- Sine of 22.5 degrees: a corner facing an axis by less is clear of what holds it without an inset along it.
    CUT_SHARE = 0.75, -- Share of a leg up to which a loose corner is first cut; each try that is blocked halves it.
    CUT_PASSES = 2, -- Times the loose corners of a run are gone through.
    MAX_ROUNDS = 200, -- Most times the corners of a run are moved and pulled straight again.
}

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

-- Route overlay drawing settings.
local PATH_OVERLAY = {
    COLOR = { 1, 0.2, 0.1, 1 }, -- Route line color as red, green, blue, alpha.
    TRAVEL_LINK_COLOR = { 0.2, 0.8, 1, 1 }, -- Line color of a travel link.
    COARSE_SIMPLIFY_RATIO = 0.175, -- Half-widths of deviation removed before rounding corners.
    FINE_SIMPLIFY_RATIO = 0.125, -- Half-widths of deviation removed after rounding corners.
    ROUND_MIN_DISTANCE_RATIO = 0.001, -- Half-widths below which a rounded point repeats the previous one.
    ROUND_MIN_BEND = 0.001, -- Direction change below which a corner is not rounded.
    ROUND_STEPS = 4, -- Segments of a rounded corner.
    REVERSAL_COSINE = -0.95, -- Turn cosine below which a route line is split instead of joined.
    MIN_CANVAS_DISTANCE_SQUARED = 0.00000001, -- Squared canvas distance below which a point repeats the previous one.
    REDRAW_SCALE_CHANGE = 0.25, -- Relative zoom change that redraws the route before zooming settles.
    MAX_FRAME_LEVEL = 10000, -- Highest map frame level accepted as valid.
}

------------------------------------------------------------------------------------------------------------------------
-- Types and state
------------------------------------------------------------------------------------------------------------------------

--- Options of one path query. A speed left out is the player's current one when the search starts; others have fixed defaults.
--- @class LibNavMesh.PathOptions
--- @field groundSpeed number? Yards per second on the ground.
--- @field swimSpeed number? Yards per second in water the player swims in.
--- @field deepWaterPenalty number? Cost of deep water, where the player fatigues, as a multiple of swimming elsewhere; at least 1, default 4.
--- @field snapRadius number? Yards an endpoint on no walkable surface may move to reach one; default 40, and 0 fails such a query instead.
--- @field maxFallHeight number? Yards; a route slides down steep ground only where each single fall is shorter. At least 13, the default.
--- @field flightPoints table<integer, boolean>? Flight points the route may fly between, by TaxiNodes ID; without any, it uses no flights.
--- @field faction "Alliance"|"Horde"? Faction of the player: the route may use its boats, zeppelins and skyboats and the neutral ones; when nil, it uses none.

--- Debugging flag for development and troubleshooting. Set to true to enable debug output.
LibNavMesh.DEBUG = false

--- Product and build the registered tiles were compiled from; every tile must share them.
--- @class LibNavMesh.DataSource
--- @field sourceProduct string Source client product.
--- @field sourceBuild string Source client build.

--- Compiled terrain tile emitted by navmesh_compile; see docs/NAVMESH_COMPILER.md for the byte layouts.
--- @class LibNavMesh.CompiledTile
--- @field schemaVersion integer Generated data schema version.
--- @field sourceProduct string Source client product.
--- @field sourceBuild string Source client build.
--- @field mapID integer Exported map coordinate-space ID.
--- @field tileY integer Export filename's first tile coordinate.
--- @field tileX integer Export filename's second tile coordinate.
--- @field originX number Exported terrain X coordinate at grid origin.
--- @field originZ number Exported terrain Z coordinate at grid origin.
--- @field encoding string? Encoding of the packed byte fields, "zlib-base64" in generated files; nil when they hold their bytes directly.
--- @field cellMap string One little-endian uint16 per 2-by-2 cell group: a merged leaf's level and class, or the group's fine record.
--- @field fineTriangles string Fine records of 16 triangle codes of 2 bits.
--- @field clusterGraph string? Packed cluster entrances and intra-cluster lengths for hierarchical search.
--- @field clusterPaths string? The straightened path of every edge of the cluster graph, in its order.
--- @field groupExtras string? Per extended record: four uint16 ground mask numbers, then four uint16 layer cell numbers.
--- @field groundMasks string? Ground masks of 33 bytes: walkable samples at terrain level, then the open sides of the triangles.
--- @field layerCells string? Layer cells of 10 bytes: cell, first piece, piece count, first link and link count.
--- @field layerPieces string? Layer pieces of 2 bytes, the mask number, bottom up within a cell.
--- @field layerMasks string? Partial layer piece masks of 32 bytes.
--- @field layerLinks string? Links of 4 bytes between a cell's nodes and those of the same or a neighboring cell.
--- @field linkGaps string? Sample pairs of 6 bytes where two linked nodes are a step too high apart, by cell.
--- @field slides string? Ways down steep ground: the first slide of each cluster, then slides of 6 bytes.
--- @field landmarkTimes string? Travel times of every cluster entrance from and to the map's landmarks, in the cluster graph's order.

--- Stable registration errors returned for generated data.
--- @alias LibNavMesh.RegisterTileErrorCode
---| "INVALID_ARGUMENT"
---| "DUPLICATE_TILE"
---| "DATA_SOURCE_CONFLICT"
---| "UNSUPPORTED_CLIENT"

--- Travel links of a map emitted by navmesh_compile; see docs/NAVMESH_COMPILER.md#travel-links.
--- @class LibNavMesh.CompiledTravelLinks
--- @field schemaVersion integer Generated data schema version.
--- @field sourceProduct string Source client product.
--- @field sourceBuild string Source client build.
--- @field mapID integer Exported map coordinate-space ID.
--- @field encoding string? Encoding of the packed byte fields, as in LibNavMesh.CompiledTile.
--- @field flightPoints number[] Per flight point, by ascending ID: TaxiNodes ID, worldX, worldY, and the leaf key of its layer piece or 0 on the ground.
--- @field flights integer[] Per flight: the IDs of the flight points it leaves and reaches, and its length in yards.
--- @field transportStops number[] Per stop of a transport on the map: see TRANSPORT.STOP_FIELDS.
--- @field timeUnit integer Milliseconds per unit of the times.
--- @field landmarkTimes string Per flight point, then per stop, and landmark of the map: four times that bound the walks to and from it.
--- @field walkTimes string Per flight point, then per stop, the least walking time to every one of them.

--- Stable registration errors returned for generated travel links.
--- @alias LibNavMesh.RegisterTravelLinksErrorCode
---| "INVALID_ARGUMENT"
---| "DUPLICATE_TRAVEL_LINKS"
---| "DATA_SOURCE_CONFLICT"
---| "UNSUPPORTED_CLIENT"

local dataSource --- @type LibNavMesh.DataSource? Source of the first registered tile or travel links.
--- Registered tiles indexed by map ID, then tile key.
--- @type table<integer, table<string, LibNavMesh.CompiledTile>>
local compiledTiles = {}
--- Registered tiles indexed by map ID, then tile index (tileY * 64 + tileX).
--- @type table<integer, table<integer, LibNavMesh.CompiledTile>>
local compiledTilesByIndex = {}
local mapTileCounts = {} --- @type table<integer, integer> Registered tiles per map ID.
local mapClusterGraphCounts = {} --- @type table<integer, integer> Registered tiles with a cluster graph per map ID.
local hierarchicalMaps = {} --- @type table<integer, boolean> Maps whose every registered tile has a cluster graph.

--- Landmarks of a map, by the first registered tile with landmark times.
--- @class LibNavMesh.MapLandmarks
--- @field header string Landmark count and time unit as stored; tiles compiled together share them.
--- @field count integer Landmarks of the map.
--- @field unit number Seconds per unit of a stored time.
--- @field tiles integer Registered tiles with this header; the times are used only when it counts every tile of the map.
local mapLandmarks = {} --- @type table<integer, LibNavMesh.MapLandmarks> Landmarks by map ID.
local mapTravelLinks = {} --- @type table<integer, LibNavMesh.CompiledTravelLinks> Registered travel links by map ID.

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
    return level % SURFACE.CELL_MAP_CLASS_STEP, aligned[cellX], aligned[cellZ], ADAPTIVE_LEVEL_SIZES[level]
end

--- Return the code of a leaf triangle: the ground or water code of a merged leaf, the stored code of a fine one.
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
        local codes = byte(tile.fineTriangles, (value - CELL_MAP_FINE_BASE) * FINE_RECORD_BYTES + oddZ * 2 + oddX + 1)
        local step = TRIANGLE_CODE_STEPS[triangleType]
        return (codes % (step * 4) - codes % step) / step
    elseif value == CELL_MAP_EMPTY then
        return TRIANGLE_ABSENT
    end
    -- A merged leaf is named by its origin cell only.
    local size = ADAPTIVE_LEVEL_SIZES[value]
    if cellX % size ~= 0 or cellZ % size ~= 0 then
        return nil
    end
    return TRIANGLE_WALKABLE + (value - value % SURFACE.CELL_MAP_CLASS_STEP) / SURFACE.CELL_MAP_CLASS_STEP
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

--- Replace the encoded byte fields of a tile or of a map's travel links with the bytes they hold.
--- @param data LibNavMesh.CompiledTile|LibNavMesh.CompiledTravelLinks Generated data with an encoding, which is cleared on success.
--- @return boolean? success True on success; nil on failure, which leaves the data unchanged.
--- @return LibNavMesh.RegisterTileErrorCode? errorCode Stable failure code, or nil on success.
--- @return string? message Diagnostic for a failure, or nil on success.
function TILE_ENCODING.DecodeFields(data)
    if data.encoding ~= TILE_ENCODING.NAME then
        return nil, "INVALID_ARGUMENT", "generated data has the unknown encoding " .. tostring(data.encoding)
    end
    local DecodeBase64, DecompressString = TILE_ENCODING.DecodeBase64, TILE_ENCODING.DecompressString
    if not DecodeBase64 or not DecompressString then
        return nil, "UNSUPPORTED_CLIENT", "this client lacks C_EncodingUtil, which the generated data needs"
    end

    local decoded = {}
    for _, field in ipairs(TILE_ENCODING.FIELDS) do
        local value = data[field]
        if value ~= nil then
            local success, bytes = pcall(DecodeBase64, value)
            if success and bytes then
                success, bytes = pcall(DecompressString, bytes, TILE_ENCODING.ZLIB)
            end
            if not success or type(bytes) ~= "string" then
                return nil, "INVALID_ARGUMENT", "the generated field " .. field .. " cannot be decoded"
            end
            decoded[field] = bytes
        end
    end
    for field, bytes in pairs(decoded) do
        data[field] = bytes
    end
    data.encoding = nil
    return true
end

--- Register one generated terrain tile, accepting identical repeated registrations.
--- Every tile must come from the same source product and build as the first one registered, so embedded copies of
--- different data versions cannot mix. A tile with an encoding is decoded in place.
--- @param tile LibNavMesh.CompiledTile Tile data emitted by navmesh_compile.
--- @return boolean? success True on success; nil when validation fails.
--- @return LibNavMesh.RegisterTileErrorCode? errorCode Stable failure code, or nil on success.
--- @return string? message Diagnostic for a failure, or nil on success.
function LibNavMesh.RegisterTile(tile)
    if type(tile) == "table" and tile.schemaVersion ~= TILE_SCHEMA_VERSION then
        return nil, "INVALID_ARGUMENT", "generated data has schema version " .. tostring(tile.schemaVersion)
            .. "; this library reads version " .. TILE_SCHEMA_VERSION
    end
    if type(tile) == "table" and tile.encoding ~= nil then
        local decoded, errorCode, message = TILE_ENCODING.DecodeFields(tile)
        if not decoded then
            return nil, errorCode, message
        end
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
        or (tile.clusterPaths ~= nil and (type(tile.clusterPaths) ~= "string" or #tile.clusterPaths < CLUSTER_GRAPH_HEADER_BYTES or not tile.clusterGraph))
        or (tile.slides ~= nil and (type(tile.slides) ~= "string" or #tile.slides < SLIDE.HEADER_BYTES
            or (#tile.slides - SLIDE.HEADER_BYTES) % SLIDE.BYTES ~= 0))
        or (tile.landmarkTimes ~= nil and (type(tile.landmarkTimes) ~= "string" or #tile.landmarkTimes < LANDMARK.HEADER_BYTES or not tile.clusterGraph))
    -- The surface fields come together or not at all; their records have fixed sizes.
    local surfaceFields = {
        groupExtras = SURFACE.GROUP_EXTRA_BYTES,
        groundMasks = SURFACE.GROUND_MASK_BYTES,
        layerCells = SURFACE.LAYER_CELL_BYTES,
        layerPieces = SURFACE.LAYER_PIECE_BYTES,
        layerMasks = SURFACE.SAMPLE_MASK_BYTES,
        layerLinks = SURFACE.LAYER_LINK_BYTES,
        linkGaps = SURFACE.LINK_GAP_BYTES,
    }
    for field, recordBytes in pairs(surfaceFields) do
        local value = not invalidTile and tile[field]
        if value ~= nil and value ~= false and (type(value) ~= "string" or #value % recordBytes ~= 0 or not tile.groupExtras) then
            invalidTile = true
        end
    end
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
            and existing.clusterPaths == tile.clusterPaths
            and existing.groupExtras == tile.groupExtras
            and existing.groundMasks == tile.groundMasks
            and existing.layerCells == tile.layerCells
            and existing.layerPieces == tile.layerPieces
            and existing.layerMasks == tile.layerMasks
            and existing.layerLinks == tile.layerLinks
            and existing.linkGaps == tile.linkGaps
            and existing.slides == tile.slides
            and existing.landmarkTimes == tile.landmarkTimes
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
    if tile.landmarkTimes then
        local header = sub(tile.landmarkTimes, 1, 4)
        local landmarks = mapLandmarks[tile.mapID]
        if not landmarks then
            local countLow, countHigh, unitLow, unitHigh = byte(header, 1, 4)
            landmarks = { header = header, count = countLow + countHigh * 256, unit = (unitLow + unitHigh * 256) / 1000, tiles = 0 }
            mapLandmarks[tile.mapID] = landmarks
        end
        if landmarks.header == header then
            landmarks.tiles = landmarks.tiles + 1
        end
    end
    return true
end

--- Check whether a value is a list of finite numbers with a whole number of records.
--- @param list any Value to check.
--- @param fieldCount integer Numbers per record.
--- @return boolean isRecordList
local function IsRecordList(list, fieldCount)
    if type(list) ~= "table" or #list % fieldCount ~= 0 then
        return false
    end
    for index = 1, #list do
        if not IsFiniteNumber(list[index]) then
            return false
        end
    end
    return true
end

--- Check whether two lists hold the same values.
--- @param left number[]
--- @param right number[]
--- @return boolean isSame
local function IsSameList(left, right)
    if #left ~= #right then
        return false
    end
    for index = 1, #left do
        if left[index] ~= right[index] then
            return false
        end
    end
    return true
end

--- Register the generated travel links of one map, accepting identical repeated registrations.
--- They must come from the same source product and build as the tiles. Flights with an encoding are decoded in place.
--- @param travelLinks LibNavMesh.CompiledTravelLinks Travel links emitted by navmesh_compile.
--- @return boolean? success True on success; nil when validation fails.
--- @return LibNavMesh.RegisterTravelLinksErrorCode? errorCode Stable failure code, or nil on success.
--- @return string? message Diagnostic for a failure, or nil on success.
function LibNavMesh.RegisterTravelLinks(travelLinks)
    if type(travelLinks) == "table" and travelLinks.schemaVersion ~= TILE_SCHEMA_VERSION then
        return nil, "INVALID_ARGUMENT", "generated data has schema version " .. tostring(travelLinks.schemaVersion)
            .. "; this library reads version " .. TILE_SCHEMA_VERSION
    end
    if type(travelLinks) == "table" and travelLinks.encoding ~= nil then
        local decoded, errorCode, message = TILE_ENCODING.DecodeFields(travelLinks)
        if not decoded then
            return nil, errorCode --[[@as LibNavMesh.RegisterTravelLinksErrorCode]], message
        end
    end
    -- Packed contents are trusted like the rest of the generated data; only their shapes are checked.
    local invalid = type(travelLinks) ~= "table"
        or type(travelLinks.sourceProduct) ~= "string"
        or type(travelLinks.sourceBuild) ~= "string"
        or not IsFiniteNumber(travelLinks.mapID)
        or travelLinks.mapID < 0
        or travelLinks.mapID ~= floor(travelLinks.mapID)
        or not IsRecordList(travelLinks.flightPoints, FLIGHT.POINT_FIELDS)
        or not IsRecordList(travelLinks.flights, FLIGHT.FIELDS)
        or not IsRecordList(travelLinks.transportStops, TRANSPORT.STOP_FIELDS)
        or not IsFiniteNumber(travelLinks.timeUnit)
        or travelLinks.timeUnit <= 0
        or type(travelLinks.landmarkTimes) ~= "string"
        or type(travelLinks.walkTimes) ~= "string"
    if not invalid then
        local pointCount = #travelLinks.flightPoints / FLIGHT.POINT_FIELDS + #travelLinks.transportStops / TRANSPORT.STOP_FIELDS
        invalid = pointCount == 0 or #travelLinks.landmarkTimes % (pointCount * FLIGHT.LANDMARK_BYTES) ~= 0 or #travelLinks.walkTimes ~= pointCount * pointCount * FLIGHT.WALK_BYTES
    end
    if invalid then
        return nil, "INVALID_ARGUMENT", "travel link data does not match schema version " .. TILE_SCHEMA_VERSION
    end
    if dataSource and (travelLinks.sourceProduct ~= dataSource.sourceProduct or travelLinks.sourceBuild ~= dataSource.sourceBuild) then
        return nil, "DATA_SOURCE_CONFLICT", "travel links from " .. travelLinks.sourceProduct .. " " .. travelLinks.sourceBuild .. " conflict with registered data from "
            .. dataSource.sourceProduct .. " " .. dataSource.sourceBuild
    end

    local existing = mapTravelLinks[travelLinks.mapID]
    if existing then
        if existing.timeUnit == travelLinks.timeUnit
            and existing.landmarkTimes == travelLinks.landmarkTimes
            and existing.walkTimes == travelLinks.walkTimes
            and IsSameList(existing.flightPoints, travelLinks.flightPoints)
            and IsSameList(existing.flights, travelLinks.flights)
            and IsSameList(existing.transportStops, travelLinks.transportStops)
        then
            return true
        end
        return nil, "DUPLICATE_TRAVEL_LINKS", "travel links are already registered for this map ID"
    end
    if not dataSource then
        dataSource = { sourceProduct = travelLinks.sourceProduct, sourceBuild = travelLinks.sourceBuild }
    end
    mapTravelLinks[travelLinks.mapID] = travelLinks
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

--- A stretch of a path that the player crosses by other means than moving, from the waypoint that holds it to the next one.
--- @class LibNavMesh.TravelLink
--- @field type "flight"|"transport" Means of travel.
--- @field from integer Flight: TaxiNodes ID of the flight point to board at. Transport: number of the stop to board at, in the order of its loop.
--- @field to integer Flight: TaxiNodes ID of the flight point to fly to, possibly over others in between. Transport: number of the stop to leave at.
--- @field transport integer? TaxiPath ID of the transport.

--- A position on a path.
--- @class LibNavMesh.Waypoint : LibNavMesh.WorldPosition
--- @field travelLink LibNavMesh.TravelLink? How to get from here to the next waypoint, when not on foot.

--- Ordered positions from a path origin to its destination.
--- @alias LibNavMesh.Waypoints LibNavMesh.Waypoint[]

--- Opaque handle identifying a calculated path.
--- @class LibNavMesh.PathHandle

--- A calculated path behind its handle.
--- @class LibNavMesh.PathRecord
--- @field waypoints LibNavMesh.Waypoints Ordered route points, which the caller may edit.
--- @field seconds number Travel time of the path as found.
--- @field deepWaterSeconds number Longest single stretch of deep water of the path as found.

--- Maps each path handle to its record without keeping the handle alive.
local pathRecords = setmetatable({}, { __mode = "k" }) --- @type table<LibNavMesh.PathHandle, LibNavMesh.PathRecord>

--- Create a handle for a route's waypoint list.
--- @param waypoints LibNavMesh.Waypoints Ordered route points.
--- @param seconds number Travel time.
--- @param deepWaterSeconds number Longest single stretch of deep water.
--- @return LibNavMesh.PathHandle handle Opaque route handle.
local function CreatePathHandle(waypoints, seconds, deepWaterSeconds)
    local handle = {} --- @type LibNavMesh.PathHandle
    pathRecords[handle] = { waypoints = waypoints, seconds = seconds, deepWaterSeconds = deepWaterSeconds }
    return handle
end

--- Return how long a calculated path takes to travel at the speeds it was searched with, and its longest single stretch of
--- deep water. Deep water counts at the plain swim speed here: its penalty only steers the search. Fatigue kills after about
--- a minute in deep water, so a caller may warn about a long stretch. Editing the waypoints does not update either time.
--- @param path LibNavMesh.PathHandle Path returned by FindPath.
--- @return number? seconds Travel time, or nil for an invalid handle.
--- @return number|"INVALID_ARGUMENT" deepWaterSeconds Longest stretch of deep water, zero without any; or the failure code.
--- @return string? message Diagnostic failure message.
function LibNavMesh.GetPathTime(path)
    local record = pathRecords[path]
    if not record then
        return nil, "INVALID_ARGUMENT", "path handle is unknown"
    end
    return record.seconds, record.deepWaterSeconds
end

--- Return the actual mutable waypoint list for a calculated path.
--- @param path LibNavMesh.PathHandle Path returned by FindPath.
--- @return LibNavMesh.Waypoints? waypoints The path's waypoint list, or nil for an invalid handle.
--- @return "INVALID_ARGUMENT"? errorCode Stable failure code.
--- @return string? message Diagnostic failure message.
function LibNavMesh.GetPathWaypoints(path)
    local record = pathRecords[path]
    if not record then
        return nil, "INVALID_ARGUMENT", "path handle is unknown"
    end
    return record.waypoints
end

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
    local record = pathRecords[path]
    if not record then
        return nil, "INVALID_ARGUMENT", "path handle is unknown"
    end
    local waypoints = record.waypoints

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
        -- Only a travel link leads to another map.
        if not IsValidWorldPosition(point) or (index > 1 and point.mapID ~= snapshot[index - 1].mapID and not snapshot[index - 1].travelLink) then
            return nil, "INVALID_ARGUMENT", "path must contain valid positions, on one map between travel links"
        end
        snapshot[index] = { mapID = point.mapID, worldX = point.worldX, worldY = point.worldY, travelLink = point.travelLink }
    end
    return snapshot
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
--- @param color number[] Red, green, blue and alpha.
--- @return Texture texture The texture at the requested index.
local function GetPathTexture(view, textures, index, asset, color)
    local texture = textures[index]
    if not texture then
        texture = view:CreateTexture(nil, "OVERLAY")
        texture:SetTexture(asset, "CLAMP", "CLAMP", "LINEAR")
        texture:SetSnapToPixelGrid(false)
        texture:SetTexelSnappingBias(0)
        textures[index] = texture
    end
    texture:SetVertexColor(unpack(color))
    texture:Show()
    return texture
end

--- Draw one continuous run of canvas points with shared mitered joins.
--- @param provider LibNavMesh.PathOverlay Overlay state.
--- @param points LibNavMesh.CanvasPoint[] Canvas-local path points.
--- @param halfWidth number Half the width including the antialiasing fringe.
--- @param segmentCount integer Number of segment textures already used.
--- @param capCount integer Number of cap textures already used.
--- @param color number[] Line color as red, green, blue and alpha.
--- @return integer segmentCount Updated segment count.
--- @return integer capCount Updated cap count.
local function DrawPathRun(provider, points, halfWidth, segmentCount, capCount, color)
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
            segmentCount, capCount = DrawPathRun(provider, first, halfWidth, segmentCount, capCount, color)
            return DrawPathRun(provider, second, halfWidth, segmentCount, capCount, color)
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
        local texture = GetPathTexture(provider.pathView, provider.pathSegmentTextures, segmentCount, PATH_LINE_TEXTURE, color)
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
        local texture = GetPathTexture(provider.pathView, provider.pathCapTextures, capCount, PATH_CAP_TEXTURE, color)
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
            for index, pathPoint in ipairs(waypoints) do
                local position = GetOverlayPosition(pathPoint, uiMapID, openMap)

                -- A travel link is a straight line of its own between two runs, drawn only where the map shows both its ends.
                if index > 1 and waypoints[index - 1].travelLink then
                    local boarding = points[#points]
                    segmentCount, capCount = DrawPathRun(overlay, points, halfWidth, segmentCount, capCount, PATH_OVERLAY.COLOR)
                    points = {}
                    if boarding and position then
                        local arrival = { x = canvasWidth * position.x, y = canvasHeight * position.y }
                        segmentCount, capCount = DrawPathRun(overlay, { boarding, arrival }, halfWidth, segmentCount, capCount, PATH_OVERLAY.TRAVEL_LINK_COLOR)
                    end
                end

                if not position then
                    segmentCount, capCount = DrawPathRun(overlay, points, halfWidth, segmentCount, capCount, PATH_OVERLAY.COLOR)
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
                                segmentCount, capCount = DrawPathRun(overlay, points, halfWidth, segmentCount, capCount, PATH_OVERLAY.COLOR)
                                points = { previous }
                            end
                        end
                        points[#points + 1] = point
                    end
                end
            end
            segmentCount, capCount = DrawPathRun(overlay, points, halfWidth, segmentCount, capCount, PATH_OVERLAY.COLOR)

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

------------------------------------------------------------------------------------------------------------------------
-- Walkable surfaces
------------------------------------------------------------------------------------------------------------------------

-- Ground masks, layer pieces and links, read from the tiles where the search needs them. The functions live in one table,
-- since the main chunk is near Lua 5.1's limit of 200 locals; none of them runs per node of a search.
local Surface = {}

--- Return a fine cell's ground mask and layer cell.
--- @param tile LibNavMesh.CompiledTile Compiled tile.
--- @param cellX integer Fine cell X.
--- @param cellZ integer Fine cell Z.
--- @return integer maskNumber 1-based record in groundMasks, or 0 when every sample of the cell's present triangles is walkable.
--- @return integer layerNumber 1-based record in layerCells, or 0 when the cell has no layer piece or link.
function Surface.GetCellSurface(tile, cellX, cellZ)
    local groupExtras = tile.groupExtras
    if not groupExtras then
        return 0, 0
    end
    local oddX, oddZ = cellX % 2, cellZ % 2
    local offset = (cellZ - oddZ) * TILE_GROUPS_PER_AXIS + cellX - oddX
    local low, high = byte(tile.cellMap, offset + 1, offset + 2)
    local record = low + high * 256 - CELL_MAP_FINE_BASE
    if record < 0 or record * SURFACE.GROUP_EXTRA_BYTES >= #groupExtras then
        return 0, 0
    end
    offset = record * SURFACE.GROUP_EXTRA_BYTES + (oddZ * 2 + oddX) * 2
    local maskLow, maskHigh = byte(groupExtras, offset + 1, offset + 2)
    local layerLow, layerHigh = byte(groupExtras, offset + 9, offset + 10)
    return maskLow + maskHigh * 256, layerLow + layerHigh * 256
end

--- Test one sample of a sample mask.
--- @param data string Packed masks.
--- @param offset integer Zero-based byte offset of the mask.
--- @param sample integer Sample of the cell, sampleZ * 16 + sampleX.
--- @return boolean set Whether the mask holds the sample.
function Surface.MaskHas(data, offset, sample)
    local sampleX = sample % SURFACE.SAMPLES_PER_CELL
    local value = byte(data, offset + (sample - sampleX) / 8 + (sampleX - sampleX % 8) / 8 + 1)
    local bit = SURFACE.MASK_BIT_VALUES[sampleX % 8]
    return value % (bit + bit) >= bit
end

--- Read a layer cell record.
--- @param tile LibNavMesh.CompiledTile Compiled tile.
--- @param layerNumber integer 1-based record in layerCells.
--- @return integer firstPiece Zero-based index of the cell's first piece in layerPieces.
--- @return integer pieceCount Pieces of the cell.
--- @return integer firstLink Zero-based index of the cell's first link in layerLinks.
--- @return integer linkCount Links of the cell.
--- @return integer cell The cell, cellZ * 128 + cellX.
function Surface.ReadLayerCell(tile, layerNumber)
    local offset = (layerNumber - 1) * SURFACE.LAYER_CELL_BYTES
    local cellLow, cellHigh, pieceLow, pieceHigh, pieceCount, link1, link2, link3, countLow, countHigh = byte(tile.layerCells, offset + 1, offset + 10)
    return pieceLow + pieceHigh * 256, pieceCount, link1 + link2 * 256 + link3 * 65536, countLow + countHigh * 256, cellLow + cellHigh * 256
end

--- Read a link record.
--- @param tile LibNavMesh.CompiledTile Compiled tile.
--- @param linkIndex integer Zero-based index in layerLinks.
--- @return integer source Source node in the link's cell.
--- @return integer direction 0 within the cell, else 1 +X, 2 +Z, 3 -X or 4 -Z.
--- @return integer target Target node in the target cell.
--- @return integer sample Source-side sample where the link crosses.
function Surface.ReadLink(tile, linkIndex)
    local source, low, high, sample = byte(tile.layerLinks, linkIndex * SURFACE.LAYER_LINK_BYTES + 1, linkIndex * SURFACE.LAYER_LINK_BYTES + 4)
    local packed = low + high * 256
    local direction = packed % 8
    return source, direction, (packed - direction) / 8, sample
end

--- Return a layer piece's mask and how a player moves on it.
--- @param tile LibNavMesh.CompiledTile Compiled tile.
--- @param pieceIndex integer Zero-based index in layerPieces.
--- @return integer? maskOffset Zero-based byte offset of its mask in layerMasks, or nil when it holds every sample of its cell.
--- @return integer code Triangle code of its movement: walked, or water the player swims in.
function Surface.GetPiece(tile, pieceIndex)
    local maskLow, maskHigh = byte(tile.layerPieces, pieceIndex * SURFACE.LAYER_PIECE_BYTES + 1, pieceIndex * SURFACE.LAYER_PIECE_BYTES + 2)
    local classBits = maskHigh % SURFACE.PIECE_CLASS_STEP
    local maskNumber = maskLow + classBits * 256
    return maskNumber > 0 and (maskNumber - 1) * SURFACE.SAMPLE_MASK_BYTES or nil, TRIANGLE_WALKABLE + (maskHigh - classBits) / SURFACE.PIECE_CLASS_STEP
end

--- Test whether a layer piece holds a sample of its cell.
--- @param tile LibNavMesh.CompiledTile Compiled tile.
--- @param pieceIndex integer Zero-based index in layerPieces.
--- @param sample integer Sample of the cell.
--- @return boolean holds Whether the piece has a floor at the sample.
function Surface.PieceHas(tile, pieceIndex, sample)
    local maskOffset = Surface.GetPiece(tile, pieceIndex)
    return not maskOffset or Surface.MaskHas(tile.layerMasks, maskOffset, sample)
end

--- Return the leaf key of a cell's node: a ground triangle (0 to 3) or a layer piece (4 and up).
--- @param tileIndex integer Tile index, tileY * 64 + tileX.
--- @param cellX integer Fine cell X.
--- @param cellZ integer Fine cell Z.
--- @param node integer Node in the cell.
--- @return integer leafKey Leaf key.
function Surface.GetNodeLeafKey(tileIndex, cellX, cellZ, node)
    local cell = cellZ * TILE_CELLS_PER_AXIS + cellX
    if node < SURFACE.NODE_BASE then
        return tileIndex * TILE_TRIANGLE_SLOTS + node * TILE_TRIANGLES_PER_TYPE + cell
    end
    return SURFACE.PIECE_LEAF_BASE + (tileIndex * TILE_TRIANGLES_PER_TYPE + cell) * SURFACE.PIECE_LEAF_NODE_SLOTS + node
end

--- Split a leaf key into its tile, origin cell and node.
--- @param leafKey integer Triangle or layer piece leaf key.
--- @return integer tileIndex Tile index.
--- @return integer cellX Origin cell X.
--- @return integer cellZ Origin cell Z.
--- @return integer node Triangle type, or the layer piece's node.
function Surface.DecodeLeafKey(leafKey)
    local cell, node, tileIndex
    if leafKey >= SURFACE.PIECE_LEAF_BASE then
        local rest = leafKey - SURFACE.PIECE_LEAF_BASE
        node = rest % SURFACE.PIECE_LEAF_NODE_SLOTS
        local tileCell = (rest - node) / SURFACE.PIECE_LEAF_NODE_SLOTS
        cell = tileCell % TILE_TRIANGLES_PER_TYPE
        tileIndex = (tileCell - cell) / TILE_TRIANGLES_PER_TYPE
    else
        local triangleID = leafKey % TILE_TRIANGLE_SLOTS
        tileIndex = (leafKey - triangleID) / TILE_TRIANGLE_SLOTS
        cell = triangleID % TILE_TRIANGLES_PER_TYPE
        node = (triangleID - cell) / TILE_TRIANGLES_PER_TYPE
    end
    local cellX = cell % TILE_CELLS_PER_AXIS
    return tileIndex, cellX, (cell - cellX) / TILE_CELLS_PER_AXIS, node
end

--- Return the global cluster index of a leaf, by its origin cell.
--- @param leafKey integer Triangle or layer piece leaf key.
--- @return integer cluster Global cluster index.
function Surface.GetLeafCluster(leafKey)
    local tileIndex, cellX, cellZ = Surface.DecodeLeafKey(leafKey)
    return tileIndex * CLUSTERS_PER_TILE + (cellZ - cellZ % CLUSTER_CELLS) / CLUSTER_CELLS * CLUSTERS_PER_AXIS
        + (cellX - cellX % CLUSTER_CELLS) / CLUSTER_CELLS
end

--- Return the cell a link points to, crossing into the neighboring tile at a tile edge.
--- @param tiles table<integer, LibNavMesh.CompiledTile> Map tiles by tile index.
--- @param tile LibNavMesh.CompiledTile Tile of the link's cell.
--- @param tileIndex integer Its tile index.
--- @param cellX integer The link's cell X.
--- @param cellZ integer The link's cell Z.
--- @param direction integer Link direction.
--- @return LibNavMesh.CompiledTile? targetTile Tile of the target cell, or nil when it is not registered.
--- @return integer targetTileIndex Its tile index.
--- @return integer targetCellX Target cell X.
--- @return integer targetCellZ Target cell Z.
function Surface.GetLinkTarget(tiles, tile, tileIndex, cellX, cellZ, direction)
    if direction == 0 then
        return tile, tileIndex, cellX, cellZ
    end
    local deltaX, deltaZ = SURFACE.LINK_DELTA_X[direction], SURFACE.LINK_DELTA_Z[direction]
    cellX, cellZ = cellX + deltaX, cellZ + deltaZ
    if cellX < 0 or cellX > TILE_LAST_CELL or cellZ < 0 or cellZ > TILE_LAST_CELL then
        -- Increasing grid X is decreasing tileY; increasing grid Z is decreasing tileX.
        local tileY, tileX = tile.tileY - deltaX, tile.tileX - deltaZ
        if tileY < 0 or tileY >= WORLD_TILES_PER_AXIS or tileX < 0 or tileX >= WORLD_TILES_PER_AXIS then
            return nil, 0, 0, 0
        end
        tileIndex = tileY * WORLD_TILES_PER_AXIS + tileX
        tile = tiles[tileIndex]
        cellX, cellZ = cellX % TILE_CELLS_PER_AXIS, cellZ % TILE_CELLS_PER_AXIS
    end
    return tile, tileIndex, cellX, cellZ
end

--- Find a cell's link record from one node to another.
--- @param tile LibNavMesh.CompiledTile Compiled tile.
--- @param cellX integer Fine cell X.
--- @param cellZ integer Fine cell Z.
--- @param source integer Source node.
--- @param direction integer Link direction.
--- @param target integer Target node.
--- @return integer? linkIndex Zero-based index in layerLinks, or nil when the cell holds no such link.
function Surface.FindLink(tile, cellX, cellZ, source, direction, target)
    local _, layerNumber = Surface.GetCellSurface(tile, cellX, cellZ)
    if layerNumber == 0 then
        return nil
    end
    local _, _, firstLink, linkCount = Surface.ReadLayerCell(tile, layerNumber)
    local packed = direction + target * 8
    local layerLinks = tile.layerLinks --[[@as string]]
    for linkIndex = firstLink, firstLink + linkCount - 1 do
        local offset = linkIndex * SURFACE.LAYER_LINK_BYTES
        local linkSource, low, high = byte(layerLinks, offset + 1, offset + 3)
        if linkSource == source and low + high * 256 == packed then
            return linkIndex
        end
    end
    return nil
end

--- Return where a link crosses: between the centers of its two samples, as navmesh_compile places its portal.
--- @param tile LibNavMesh.CompiledTile Tile of the link's cell.
--- @param cellX integer The link's cell X.
--- @param cellZ integer The link's cell Z.
--- @param linkIndex integer Zero-based index in layerLinks.
--- @return number worldX Crossing on the vertical-on-map axis.
--- @return number worldY Crossing on the horizontal-on-map axis.
--- @return integer sample The link's sample in its cell.
--- @return integer otherSample The other sample, in the target cell.
function Surface.GetLinkCrossing(tile, cellX, cellZ, linkIndex)
    local source, direction, target, sample = Surface.ReadLink(tile, linkIndex)
    local localX = sample % SURFACE.SAMPLES_PER_CELL
    local localZ = (sample - localX) / SURFACE.SAMPLES_PER_CELL
    local sampleX = cellX * SURFACE.SAMPLES_PER_CELL + localX + 0.5
    local sampleZ = cellZ * SURFACE.SAMPLES_PER_CELL + localZ + 0.5
    local otherSample = sample
    if direction > 0 then
        local deltaX, deltaZ = SURFACE.LINK_DELTA_X[direction], SURFACE.LINK_DELTA_Z[direction]
        sampleX, sampleZ = sampleX + deltaX * 0.5, sampleZ + deltaZ * 0.5
        otherSample = (localZ + deltaZ) % SURFACE.SAMPLES_PER_CELL * SURFACE.SAMPLES_PER_CELL + (localX + deltaX) % SURFACE.SAMPLES_PER_CELL
    else
        -- Within a cell, the other sample is the one the target's record names.
        local other = Surface.FindLink(tile, cellX, cellZ, target, 0, source)
        if other then
            local _, _, _, reverseSample = Surface.ReadLink(tile, other)
            local otherX = reverseSample % SURFACE.SAMPLES_PER_CELL
            sampleX = sampleX + (otherX - localX) * 0.5
            sampleZ = sampleZ + ((reverseSample - otherX) / SURFACE.SAMPLES_PER_CELL - localZ) * 0.5
            otherSample = reverseSample
        end
    end
    return tile.originZ + sampleZ * SURFACE.STEP, tile.originX + sampleX * SURFACE.STEP, sample, otherSample
end

--- Register a link's portal with the query, given the record held by one of its nodes, and return its key.
--- The portal is named by its owner's record: the piece's, or the lower-keyed piece's when both nodes are pieces.
--- @param context LibNavMesh.SearchContext Query state.
--- @param tile LibNavMesh.CompiledTile Tile of the record's cell.
--- @param tileIndex integer Its tile index.
--- @param cellX integer The record's cell X.
--- @param cellZ integer The record's cell Z.
--- @param linkIndex integer Zero-based index of the record in layerLinks.
--- @param sourceLeafKey integer Leaf of the record's source node.
--- @return integer? portalKey Link portal key, or nil when the target cell is not registered.
function Surface.RegisterLinkPortal(context, tile, tileIndex, cellX, cellZ, linkIndex, sourceLeafKey)
    local source, direction, target = Surface.ReadLink(tile, linkIndex)
    local targetTile, targetTileIndex, targetCellX, targetCellZ = Surface.GetLinkTarget(context.tiles, tile, tileIndex, cellX, cellZ, direction)
    if not targetTile then
        return nil
    end
    local targetLeafKey = Surface.GetNodeLeafKey(targetTileIndex, targetCellX, targetCellZ, target)
    local ownerTile, ownerTileIndex, ownerCellX, ownerCellZ, ownerIndex = tile, tileIndex, cellX, cellZ, linkIndex
    local ownerLeafKey, otherLeafKey = sourceLeafKey, targetLeafKey
    if source < SURFACE.NODE_BASE or (target >= SURFACE.NODE_BASE and targetLeafKey < sourceLeafKey) then
        local reverseIndex = Surface.FindLink(targetTile, targetCellX, targetCellZ, target, SURFACE.LINK_REVERSE[direction], source)
        if not reverseIndex then
            return nil
        end
        ownerTile, ownerTileIndex, ownerCellX, ownerCellZ, ownerIndex = targetTile, targetTileIndex, targetCellX, targetCellZ, reverseIndex
        ownerLeafKey, otherLeafKey = targetLeafKey, sourceLeafKey
    end
    local portalKey = SURFACE.LINK_PORTAL_BASE + ownerTileIndex * SURFACE.LINK_PORTAL_TILE_SLOTS + ownerIndex
    if not context.portalB[portalKey] then
        local worldX, worldY, sample, otherSample = Surface.GetLinkCrossing(ownerTile, ownerCellX, ownerCellZ, ownerIndex)
        context.portalX[portalKey], context.portalY[portalKey] = worldX, worldY
        context.crossings[portalKey] = { worldX, worldY, sample, otherSample }
        context.portalA[portalKey] = ownerLeafKey
        context.portalB[portalKey] = otherLeafKey * PORTAL_SIDE_SLOTS
    end
    return portalKey
end

--- Register a link portal known only by its key, as a cluster graph names it.
--- @param context LibNavMesh.SearchContext Query state.
--- @param portalKey integer Link portal key.
--- @return boolean known Whether the portal exists in the loaded tiles.
function Surface.ResolveLinkPortal(context, portalKey)
    if context.portalB[portalKey] then
        return true
    end
    local rest = portalKey - SURFACE.LINK_PORTAL_BASE
    local linkIndex = rest % SURFACE.LINK_PORTAL_TILE_SLOTS
    local tileIndex = (rest - linkIndex) / SURFACE.LINK_PORTAL_TILE_SLOTS
    local tile = context.tiles[tileIndex]
    local layerCells = tile and tile.layerCells
    if not layerCells then
        return false
    end

    -- Links are stored by layer cell, so the record's cell is the last layer cell whose first link is not past it.
    local low, high = 1, #layerCells / SURFACE.LAYER_CELL_BYTES
    while low < high do
        local span = high - low
        local middle = high - (span - span % 2) / 2
        local _, _, firstLink = Surface.ReadLayerCell(tile, middle)
        if firstLink <= linkIndex then
            low = middle
        else
            high = middle - 1
        end
    end
    local _, _, _, _, cell = Surface.ReadLayerCell(tile, low)
    local cellX = cell % TILE_CELLS_PER_AXIS
    local cellZ = (cell - cellX) / TILE_CELLS_PER_AXIS
    local source = Surface.ReadLink(tile, linkIndex)
    Surface.RegisterLinkPortal(context, tile, tileIndex, cellX, cellZ, linkIndex, Surface.GetNodeLeafKey(tileIndex, cellX, cellZ, source))
    return context.portalB[portalKey] ~= nil
end

--- Return the samples of a masked triangle's largest walkable piece, the one the compiler opens sides for.
--- Pieces are numbered from their first sample in sample order, and the first of the largest is taken, as navmesh_compile does.
--- @param context LibNavMesh.SearchContext Query state, whose majorPieces cache the result.
--- @param leafKey integer Fine triangle leaf.
--- @return table<integer, boolean>? piece Samples of the piece, or nil when the triangle's cell has no ground mask.
function Surface.GetMajorPiece(context, leafKey)
    local cached = context.majorPieces[leafKey]
    if cached ~= nil then
        return cached or nil
    end
    local tileIndex, cellX, cellZ, triangleType = Surface.DecodeLeafKey(leafKey)
    local tile = context.tiles[tileIndex]
    local maskNumber = tile and Surface.GetCellSurface(tile, cellX, cellZ) or 0
    if maskNumber == 0 then
        context.majorPieces[leafKey] = false
        return nil
    end

    local data, offset = tile.groundMasks --[[@as string]], (maskNumber - 1) * SURFACE.GROUND_MASK_BYTES
    local side, sampleTriangle = SURFACE.SAMPLES_PER_CELL, SURFACE.SAMPLE_TRIANGLE
    local pieceOf, stack = {}, {}
    local best, bestSize = nil, 0
    for start = 0, side * side - 1 do
        if sampleTriangle[start] == triangleType and not pieceOf[start] and Surface.MaskHas(data, offset, start) then
            pieceOf[start] = start
            stack[1] = start
            local top, size = 1, 0
            while top > 0 do
                local sample = stack[top]
                top = top - 1
                size = size + 1
                local sampleX = sample % side
                local sampleZ = (sample - sampleX) / side
                for direction = 1, 4 do
                    local x, z = sampleX + SURFACE.LINK_DELTA_X[direction], sampleZ + SURFACE.LINK_DELTA_Z[direction]
                    local next = z * side + x
                    if x >= 0 and x < side and z >= 0 and z < side and sampleTriangle[next] == triangleType and not pieceOf[next]
                        and Surface.MaskHas(data, offset, next) then
                        pieceOf[next] = start
                        top = top + 1
                        stack[top] = next
                    end
                end
            end
            if size > bestSize then
                best, bestSize = start, size
            end
        end
    end
    local piece = {}
    for sample, root in pairs(pieceOf) do
        if root == best then
            piece[sample] = true
        end
    end
    context.majorPieces[leafKey] = piece
    return piece
end

--- Return the sample at position k along one side of a cell.
--- @param side integer Cell side: 0 +X, 1 +Z, 2 -X, 3 -Z.
--- @param k integer Position along the side, 0 to 15.
--- @return integer sample Sample of the cell.
function Surface.GetEdgeSample(side, k)
    local last = SURFACE.LAST_SAMPLE
    if side == 0 then
        return k * SURFACE.SAMPLES_PER_CELL + last
    elseif side == 1 then
        return last * SURFACE.SAMPLES_PER_CELL + k
    elseif side == 2 then
        return k * SURFACE.SAMPLES_PER_CELL
    end
    return k
end

--- Return where a route crosses a triangle side: its midpoint, or on a side of a masked cell, the boundary between the two
--- facing samples nearest the midpoint that lie in both triangles' largest pieces, the pieces the compiler opened the side for.
--- @param context LibNavMesh.SearchContext Query state.
--- @param portalKey integer Registered triangle portal key.
--- @return number worldX Crossing on the vertical-on-map axis.
--- @return number worldY Crossing on the horizontal-on-map axis.
--- @return integer? ownerSample Sample of the owner's cell next to the crossing, when the crossing is not the midpoint.
--- @return integer? otherSample Sample of the other leaf's cell next to the crossing.
function Surface.GetPortalCrossing(context, portalKey)
    local cached = context.crossings[portalKey]
    if cached then
        return cached[1], cached[2], cached[3], cached[4]
    end
    local worldX, worldY = context.portalX[portalKey], context.portalY[portalKey]
    local side = portalKey % PORTAL_SIDE_SLOTS
    local ownerKey = (portalKey - side) / PORTAL_SIDE_SLOTS
    local other = context.portalB[portalKey]
    local otherKey = (other - other % PORTAL_SIDE_SLOTS) / PORTAL_SIDE_SLOTS
    local tileIndex, cellX, cellZ, ownerType = Surface.DecodeLeafKey(ownerKey)
    local otherTileIndex, otherCellX, otherCellZ, otherType = Surface.DecodeLeafKey(otherKey)
    local tile, otherTile = context.tiles[tileIndex], context.tiles[otherTileIndex]
    local _, _, _, size = GetAdaptiveCell(tile, cellX, cellZ)
    local _, _, _, otherSize = GetAdaptiveCell(otherTile, otherCellX, otherCellZ)
    local ownerPiece = size == 1 and Surface.GetMajorPiece(context, ownerKey) or nil
    local otherPiece = otherSize == 1 and Surface.GetMajorPiece(context, otherKey) or nil
    local ownerSample, otherSample
    if ownerPiece or otherPiece then
        local cellSide = SURFACE.SAMPLES_PER_CELL
        local entry = FIND_PATH_NEIGHBORS[ownerType + 1][side]
        if entry[2] ~= 0 or entry[3] ~= 0 then
            -- The owner is the smaller leaf, so a masked side is a fine cell's: cross at the first open position from its middle.
            for _, k in ipairs(SURFACE.EDGE_ORDER) do
                local sample = Surface.GetEdgeSample(ownerType, k)
                local facing = Surface.GetEdgeSample((ownerType + 2) % 4, k)
                if (not ownerPiece or ownerPiece[sample]) and (not otherPiece or otherPiece[facing]) then
                    ownerSample, otherSample = sample, facing
                    break
                end
            end
            if ownerSample then
                local localX = ownerSample % cellSide
                local localZ = (ownerSample - localX) / cellSide
                local sampleX = cellX * cellSide + localX + 0.5 + entry[2] * 0.5
                local sampleZ = cellZ * cellSide + localZ + 0.5 + entry[3] * 0.5
                worldX, worldY = tile.originZ + sampleZ * SURFACE.STEP, tile.originX + sampleX * SURFACE.STEP
            end
        elseif ownerPiece and otherPiece then
            -- Within a cell, take the neighboring samples of the two triangles nearest the midpoint of their shared half-diagonal.
            local middleX = (worldY - tile.originX) / SURFACE.STEP - cellX * cellSide
            local middleZ = (worldX - tile.originZ) / SURFACE.STEP - cellZ * cellSide
            local bestDistance = huge
            for sample = 0, cellSide * cellSide - 1 do
                if ownerPiece[sample] then
                    local sampleX = sample % cellSide
                    local sampleZ = (sample - sampleX) / cellSide
                    for direction = 1, 4 do
                        local x, z = sampleX + SURFACE.LINK_DELTA_X[direction], sampleZ + SURFACE.LINK_DELTA_Z[direction]
                        local facing = z * cellSide + x
                        if x >= 0 and x < cellSide and z >= 0 and z < cellSide and otherPiece[facing] then
                            local deltaX, deltaZ = (sampleX + x) / 2 + 0.5 - middleX, (sampleZ + z) / 2 + 0.5 - middleZ
                            local distance = deltaX * deltaX + deltaZ * deltaZ
                            if distance < bestDistance then
                                bestDistance, ownerSample, otherSample = distance, sample, facing
                            end
                        end
                    end
                end
            end
            if ownerSample then
                local ownerX, otherX = ownerSample % cellSide, otherSample % cellSide
                local sampleX = cellX * cellSide + (ownerX + otherX) / 2 + 0.5
                local sampleZ = cellZ * cellSide + ((ownerSample - ownerX) + (otherSample - otherX)) / cellSide / 2 + 0.5
                worldX, worldY = tile.originZ + sampleZ * SURFACE.STEP, tile.originX + sampleX * SURFACE.STEP
            end
        end
    end
    context.crossings[portalKey] = { worldX, worldY, ownerSample, otherSample }
    return worldX, worldY, ownerSample, otherSample
end

--- Return the samples of its cell that a fine leaf holds.
--- @param context LibNavMesh.SearchContext Query state.
--- @param leafKey integer Fine triangle or layer piece leaf.
--- @return table<integer, boolean>? held Whether the leaf holds each sample, or nil for a coarse or unloaded leaf.
function Surface.GetLeafSamples(context, leafKey)
    local tileIndex, cellX, cellZ, node = Surface.DecodeLeafKey(leafKey)
    local tile = context.tiles[tileIndex]
    local side = SURFACE.SAMPLES_PER_CELL
    local held = {}
    if not tile then
        return nil
    elseif leafKey >= SURFACE.PIECE_LEAF_BASE then
        local _, layerNumber = Surface.GetCellSurface(tile, cellX, cellZ)
        local firstPiece = Surface.ReadLayerCell(tile, layerNumber)
        for sample = 0, side * side - 1 do
            held[sample] = Surface.PieceHas(tile, firstPiece + node - SURFACE.NODE_BASE, sample)
        end
    else
        local _, _, _, size = GetAdaptiveCell(tile, cellX, cellZ)
        if size ~= 1 then
            return nil
        end
        local maskNumber = Surface.GetCellSurface(tile, cellX, cellZ)
        for sample = 0, side * side - 1 do
            held[sample] = SURFACE.SAMPLE_TRIANGLE[sample] == node
                and (maskNumber == 0 or Surface.MaskHas(tile.groundMasks, (maskNumber - 1) * SURFACE.GROUND_MASK_BYTES, sample))
        end
    end
    return held
end

--- Return the sample a fine leaf holds nearest to a point.
--- @param context LibNavMesh.SearchContext Query state.
--- @param leafKey integer Fine triangle or layer piece leaf.
--- @param worldX number Point on the vertical-on-map axis.
--- @param worldY number Point on the horizontal-on-map axis.
--- @return integer? sample Nearest held sample of the leaf's cell, or nil when the leaf holds none.
function Surface.GetNearestLeafSample(context, leafKey, worldX, worldY)
    local held = Surface.GetLeafSamples(context, leafKey)
    if not held then
        return nil
    end
    local tileIndex, cellX, cellZ = Surface.DecodeLeafKey(leafKey)
    local tile = context.tiles[tileIndex]
    local side = SURFACE.SAMPLES_PER_CELL
    local pointX = (worldY - tile.originX) / SURFACE.STEP - cellX * side
    local pointZ = (worldX - tile.originZ) / SURFACE.STEP - cellZ * side
    local best, bestDistance = nil, huge
    for sample = 0, side * side - 1 do
        if held[sample] then
            local sampleX = sample % side
            local deltaX, deltaZ = sampleX + 0.5 - pointX, (sample - sampleX) / side + 0.5 - pointZ
            local distance = deltaX * deltaX + deltaZ * deltaZ
            if distance < bestDistance then
                best, bestDistance = sample, distance
            end
        end
    end
    return best
end

--- Return the center of a sample of a leaf's cell.
--- @param context LibNavMesh.SearchContext Query state.
--- @param leafKey integer Fine triangle or layer piece leaf.
--- @param sample integer Sample of the leaf's cell.
--- @return number worldX Center on the vertical-on-map axis.
--- @return number worldY Center on the horizontal-on-map axis.
function Surface.GetSampleCenter(context, leafKey, sample)
    local tileIndex, cellX, cellZ = Surface.DecodeLeafKey(leafKey)
    local tile = context.tiles[tileIndex]
    local side = SURFACE.SAMPLES_PER_CELL
    local sampleX = sample % side
    return tile.originZ + (cellZ * side + (sample - sampleX) / side + 0.5) * SURFACE.STEP, tile.originX + (cellX * side + sampleX + 0.5) * SURFACE.STEP
end

--- Find a walk over the samples one fine leaf holds, from any of some start samples to any of some end samples, moving between
--- neighboring samples, diagonally only past two held samples.
--- @param context LibNavMesh.SearchContext Query state.
--- @param leafKey integer Fine triangle or layer piece leaf.
--- @param starts table<integer, boolean> Samples of the leaf's cell the walk may start from.
--- @param ends table<integer, boolean> Samples of the leaf's cell the walk may end at.
--- @param banned table<integer, boolean> Steps not to take, by sample * 256 + next sample.
--- @return integer[]? samples Samples from a start to an end, or nil when none connects them.
function Surface.SearchLeafSamples(context, leafKey, starts, ends, banned)
    local held = Surface.GetLeafSamples(context, leafKey)
    if not held then
        return nil
    end
    local side = SURFACE.SAMPLES_PER_CELL

    local parent, queue, head, reached = {}, {}, 1, nil
    for sample in pairs(starts) do
        if held[sample] then
            parent[sample] = false
            queue[#queue + 1] = sample
        end
    end
    sort(queue)
    while queue[head] and not reached do
        local sample = queue[head]
        head = head + 1
        if ends[sample] then
            reached = sample
        else
            local sampleX = sample % side
            local sampleZ = (sample - sampleX) / side
            for deltaZ = -1, 1 do
                for deltaX = -1, 1 do
                    local x, z = sampleX + deltaX, sampleZ + deltaZ
                    local next = z * side + x
                    local inside = (deltaX ~= 0 or deltaZ ~= 0) and x >= 0 and x < side and z >= 0 and z < side
                    if inside and held[next] and parent[next] == nil
                        and (deltaX == 0 or deltaZ == 0 or (held[sampleZ * side + x] and held[z * side + sampleX]))
                        and not banned[sample * 256 + next] then
                        parent[next] = sample
                        queue[#queue + 1] = next
                    end
                end
            end
        end
    end
    if not reached then
        return nil
    end
    local reversed, sample = {}, reached
    while sample do
        reversed[#reversed + 1] = sample
        sample = parent[sample]
    end
    local samples = {}
    for index = #reversed, 1, -1 do
        samples[#samples + 1] = reversed[index]
    end
    return samples
end

--- Walk a hop across one fine leaf that a straight segment cannot: from its start point to a sample center it reaches
--- straight, over neighboring samples, and straight from a last sample center to its end point. Every segment of the walk passes
--- Surface.IsRouteSegmentWalkable, so what it returns is walkable as verification checks it.
--- @param context LibNavMesh.SearchContext Query state.
--- @param leafKey integer Fine triangle or layer piece leaf the hop crosses.
--- @param from LibNavMesh.RoutePoint Hop start; its outSurface is the leaf's surface.
--- @param to LibNavMesh.RoutePoint Hop end.
--- @param startSample integer? Sample of the leaf next to the start, when known.
--- @param endSample integer? Sample of the leaf next to the end, when known.
--- @return LibNavMesh.RoutePoint[]? points Points strictly between the start and the end, or nil when no walk exists.
function Surface.WalkLeaf(context, leafKey, from, to, startSample, endSample)
    local held = Surface.GetLeafSamples(context, leafKey)
    startSample = startSample or Surface.GetNearestLeafSample(context, leafKey, from.worldX, from.worldY)
    endSample = endSample or Surface.GetNearestLeafSample(context, leafKey, to.worldX, to.worldY)
    if not held or not startSample or not endSample then
        return nil
    end
    local side, last, radius = SURFACE.SAMPLES_PER_CELL, SURFACE.LAST_SAMPLE, SURFACE.WALK_LINK_RADIUS
    local surface = from.outSurface
    local points = {} --- @type table<integer, LibNavMesh.RoutePoint>
    local function GetPoint(sample)
        local point = points[sample]
        if not point then
            local worldX, worldY = Surface.GetSampleCenter(context, leafKey, sample)
            point = { worldX = worldX, worldY = worldY, inSurface = surface, outSurface = surface }
            points[sample] = point
        end
        return point
    end

    -- The samples near each end that it reaches in a straight, walkable segment.
    local function CollectLinked(center, isStart)
        local linked = {}
        local centerX = center % side
        local centerZ = (center - centerX) / side
        for z = centerZ - radius, centerZ + radius do
            for x = centerX - radius, centerX + radius do
                local sample = z * side + x
                if x >= 0 and x <= last and z >= 0 and z <= last and held[sample] then
                    if isStart and Surface.IsRouteSegmentWalkable(context, from, GetPoint(sample))
                        or not isStart and Surface.IsRouteSegmentWalkable(context, GetPoint(sample), to) then
                        linked[sample] = true
                    end
                end
            end
        end
        return linked
    end
    local starts, ends = CollectLinked(startSample, true), CollectLinked(endSample, false)

    -- A step between sample centers that fails the segment check is banned, and the walk sought again.
    local banned = {}
    while true do
        local samples = Surface.SearchLeafSamples(context, leafKey, starts, ends, banned)
        if not samples then
            return nil
        end
        local failed = false
        for index = 2, #samples do
            local previous, sample = samples[index - 1], samples[index]
            if not Surface.IsRouteSegmentWalkable(context, GetPoint(previous), GetPoint(sample)) then
                banned[previous * 256 + sample] = true
                failed = true
                break
            end
        end
        if not failed then
            local walk = {}
            for index = 1, #samples do
                walk[index] = GetPoint(samples[index])
            end
            return walk
        end
    end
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
    -- An endpoint that rounding puts just outside this grid lies on its nearest edge.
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
                            if code and code ~= TRIANGLE_ABSENT then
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

--- Locate an endpoint's leaf: the ground triangle or layer piece under it, or the nearest one within the snap radius.
--- Where floors overlap, an endpoint stands on the ground, or without walkable ground on the lowest layer piece, and the caller may
--- try the other pieces. Placed objects block the ground under them, and nobody can stand on steep ground, so an endpoint inside a
--- building, against a tree or on a cliff may lie on no floor: it then moves to the nearest walkable ground or layer piece.
--- @param context LibNavMesh.SearchContext Query state, for its tiles and caches.
--- @param tile LibNavMesh.CompiledTile Compiled tile containing the endpoint.
--- @param worldPosition LibNavMesh.WorldPosition Endpoint to locate.
--- @param snapRadius number Yards within which an endpoint off every floor moves to the nearest one.
--- @return LibNavMesh.CompiledTile? tile Tile of the located leaf, or nil when no floor is in range.
--- @return integer? leafKey Located leaf.
--- @return number? worldX Endpoint worldX, moved onto the leaf when it was snapped.
--- @return number? worldY Endpoint worldY, moved onto the leaf when it was snapped.
--- @return integer[]? otherFloors Other layer pieces under the endpoint, bottom up, or nil when there are none.
local function LocateEndpoint(context, tile, worldPosition, snapRadius)
    local mapTiles = context.mapTiles
    local worldX, worldY = worldPosition.worldX, worldPosition.worldY
    local tileIndex = tile.tileY * WORLD_TILES_PER_AXIS + tile.tileX
    local side = SURFACE.SAMPLES_PER_CELL

    -- The endpoint's cell and sample, clamped into the tile grid as FindContainingTerrainTriangle clamps it.
    local gridX = max(0, min(TILE_GRID_LAST, (worldY - tile.originX) / TILE_GRID_STEP))
    local gridZ = max(0, min(TILE_GRID_LAST, (worldX - tile.originZ) / TILE_GRID_STEP))
    local cellX, cellZ = min(floor(gridX / 2), TILE_LAST_CELL), min(floor(gridZ / 2), TILE_LAST_CELL)
    local sampleX = min(floor((gridX - cellX * 2) * SURFACE.SAMPLES_PER_GRID_STEP), SURFACE.LAST_SAMPLE)
    local sampleZ = min(floor((gridZ - cellZ * 2) * SURFACE.SAMPLES_PER_GRID_STEP), SURFACE.LAST_SAMPLE)
    local sample = sampleZ * side + sampleX
    local maskNumber, layerNumber = Surface.GetCellSurface(tile, cellX, cellZ)

    -- The ground: the containing triangle, or in a masked cell the sample's own triangle, when the sample lies in that
    -- triangle's largest walkable piece, the one the search reaches.
    local groundKey
    local triangleID = FindContainingTerrainTriangle(tile, worldPosition)
    if maskNumber > 0 then
        local leafKey = Surface.GetNodeLeafKey(tileIndex, cellX, cellZ, SURFACE.SAMPLE_TRIANGLE[sample])
        local piece = GetLeafCode(tile, leafKey % TILE_TRIANGLE_SLOTS) ~= TRIANGLE_ABSENT and Surface.GetMajorPiece(context, leafKey)
        if piece and piece[sample] then
            groundKey = leafKey
            if triangleID ~= leafKey % TILE_TRIANGLE_SLOTS then
                -- Near a diagonal the point can lie in the other triangle; the sample's center lies in its own.
                worldX = tile.originZ + (cellZ * side + sampleZ + 0.5) * SURFACE.STEP
                worldY = tile.originX + (cellX * side + sampleX + 0.5) * SURFACE.STEP
            end
        end
    elseif triangleID then
        groundKey = tileIndex * TILE_TRIANGLE_SLOTS + triangleID
    end

    -- The layer pieces holding the sample, bottom up.
    local pieceKey, otherFloors
    if layerNumber > 0 then
        local firstPiece, pieceCount = Surface.ReadLayerCell(tile, layerNumber)
        for piece = 0, pieceCount - 1 do
            if Surface.PieceHas(tile, firstPiece + piece, sample) then
                local floorKey = Surface.GetNodeLeafKey(tileIndex, cellX, cellZ, SURFACE.NODE_BASE + piece)
                if groundKey or pieceKey then
                    otherFloors = otherFloors or {}
                    otherFloors[#otherFloors + 1] = floorKey
                else
                    pieceKey = floorKey
                end
            end
        end
    end
    if groundKey then
        return tile, groundKey, worldX, worldY, otherFloors
    elseif pieceKey then
        return tile, pieceKey, worldX, worldY, otherFloors
    end

    if snapRadius == 0 then
        return nil
    end
    worldX, worldY = worldPosition.worldX, worldPosition.worldY

    -- Search square rings of cells outward; a ring is at least its index minus one cell sides from the endpoint.
    local cellSide = TILE_GRID_STEP * 2
    cellX = floor((worldY - tile.originX) / cellSide)
    cellZ = floor((worldX - tile.originZ) / cellSide)
    local bestTile, bestKey, bestX, bestY, bestCenterX, bestCenterY
    local bestDistance = snapRadius * snapRadius

    --- Keep a leaf's nearest point if it is the nearest so far, with a center toward which to move it off the edge.
    local function Consider(candidateTile, leafKey, x, y, centerX, centerY)
        local distance = (x - worldX) ^ 2 + (y - worldY) ^ 2
        -- The ground wins a tie with a layer piece.
        local winsTie = distance == bestDistance and (not bestKey or bestKey >= SURFACE.PIECE_LEAF_BASE and leafKey < SURFACE.PIECE_LEAF_BASE)
        if distance < bestDistance or winsTie then
            bestTile, bestKey, bestDistance, bestX, bestY, bestCenterX, bestCenterY = candidateTile, leafKey, distance, x, y, centerX, centerY
        end
    end

    --- Consider the nearest point of a sample's square, given by its place in the tile.
    local function ConsiderSample(candidateTile, leafKey, tileSampleX, tileSampleZ)
        local lowX, lowY = candidateTile.originZ + tileSampleZ * SURFACE.STEP, candidateTile.originX + tileSampleX * SURFACE.STEP
        Consider(candidateTile, leafKey, max(lowX, min(lowX + SURFACE.STEP, worldX)), max(lowY, min(lowY + SURFACE.STEP, worldY)),
            lowX + SURFACE.STEP / 2, lowY + SURFACE.STEP / 2)
    end

    for radius = 0, floor(snapRadius / cellSide) + 1 do
        if bestKey and bestDistance <= ((radius - 1) * cellSide) ^ 2 then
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
                        local nearbyTileIndex = nearbyTile.tileY * WORLD_TILES_PER_AXIS + nearbyTile.tileX
                        local _, leafX, leafZ, size = GetAdaptiveCell(nearbyTile, nearbyCellX, nearbyCellZ)
                        local nearbyMask, nearbyLayer = Surface.GetCellSurface(nearbyTile, nearbyCellX, nearbyCellZ)
                        local gridX = (worldY - nearbyTile.originX) / TILE_GRID_STEP
                        local gridZ = (worldX - nearbyTile.originZ) / TILE_GRID_STEP
                        for triangleType = 0, 3 do
                            local nearbyTriangleID = triangleType * TILE_TRIANGLES_PER_TYPE + leafZ * TILE_CELLS_PER_AXIS + leafX
                            local code = GetLeafCode(nearbyTile, nearbyTriangleID)
                            if code and code ~= TRIANGLE_ABSENT then
                                local leafKey = nearbyTileIndex * TILE_TRIANGLE_SLOTS + nearbyTriangleID
                                if nearbyMask > 0 then
                                    -- A masked triangle is reached at the samples of its largest piece.
                                    local piece = Surface.GetMajorPiece(context, leafKey) or {}
                                    for pieceSample = 0, side * side - 1 do
                                        if piece[pieceSample] then
                                            local pieceX = pieceSample % side
                                            ConsiderSample(nearbyTile, leafKey, leafX * side + pieceX, leafZ * side + (pieceSample - pieceX) / side)
                                        end
                                    end
                                else
                                    local pattern = FIND_PATH_PATTERNS[triangleType + 1]
                                    local a, b, c = pattern[1], pattern[2], pattern[3]
                                    local originX, originZ = leafX * 2, leafZ * 2
                                    local nearX, nearZ = GetNearestTrianglePoint(gridX, gridZ, originX + a[1] * size, originZ + a[2] * size,
                                        originX + b[1] * size, originZ + b[2] * size, originX + c[1] * size, originZ + c[2] * size)
                                    Consider(nearbyTile, leafKey, nearbyTile.originZ + nearZ * TILE_GRID_STEP, nearbyTile.originX + nearX * TILE_GRID_STEP,
                                        nearbyTile.originZ + (originZ + FIND_PATH_CENTROID_Z_SUM[triangleType + 1] / 3 * size) * TILE_GRID_STEP,
                                        nearbyTile.originX + (originX + FIND_PATH_CENTROID_X_SUM[triangleType + 1] / 3 * size) * TILE_GRID_STEP)
                                end
                            end
                        end

                        if nearbyLayer > 0 then
                            local firstPiece, pieceCount = Surface.ReadLayerCell(nearbyTile, nearbyLayer)
                            for piece = 0, pieceCount - 1 do
                                local leafKey = Surface.GetNodeLeafKey(nearbyTileIndex, nearbyCellX, nearbyCellZ, SURFACE.NODE_BASE + piece)
                                for pieceSample = 0, side * side - 1 do
                                    if Surface.PieceHas(nearbyTile, firstPiece + piece, pieceSample) then
                                        local pieceX = pieceSample % side
                                        ConsiderSample(nearbyTile, leafKey, nearbyCellX * side + pieceX, nearbyCellZ * side + (pieceSample - pieceX) / side)
                                    end
                                end
                            end
                        end
                    end
                end
            end
        end
    end
    if not bestKey then
        return nil
    end --- @cast bestTile -nil

    -- Move a point on a leaf's edge inside it, so the search and verification see it there.
    local towardX, towardY = bestCenterX - bestX, bestCenterY - bestY
    local length = sqrt(towardX * towardX + towardY * towardY)
    if length > 0 then
        local step = min(ENDPOINT_SNAP_INSET, length / 2) / length
        bestX, bestY = bestX + towardX * step, bestY + towardY * step
    end
    -- Locate the moved point as any other, which finds the other floors there too.
    return LocateEndpoint(context, bestTile, { mapID = worldPosition.mapID, worldX = bestX, worldY = bestY }, 0)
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
--- @field [2] number Cost of crossing the leaf, in seconds per yard.
--- @field [3] integer|false Index of the leaf's first portal in the query's portal list, or false until its portals are enumerated.
--- @field [4] integer Number of portals on the leaf's sides.

--- Per-query state shared by the portal searches of one route.
--- @class LibNavMesh.SearchContext
--- @field mapTiles table<string, LibNavMesh.CompiledTile> Map tiles by tile key ("tileY_tileX").
--- @field tiles table<integer, LibNavMesh.CompiledTile> Map tiles by tile index (tileY * 64 + tileX).
--- @field leaves table<integer, LibNavMesh.SearchLeaf|false> Leaves by leaf key, or false for an absent triangle or a key that names no leaf.
--- @field portalX table<integer, number> Portal midpoint on the vertical-on-map axis, set when a portal or entrance is first seen; not proof of registration.
--- @field portalY table<integer, number> Portal midpoint on the horizontal-on-map axis.
--- @field portalA table<integer, integer> Owner leaf key of each registered link portal, by portal key.
--- @field portalB table<integer, integer> Other leaf key * PORTAL_SIDE_SLOTS + its side, set only for registered portals, so test this, not portalX, for registration; the owner and its side are the portal key.
--- @field majorPieces table<integer, table<integer, boolean>|false> Samples of each masked triangle's largest piece, or false when unmasked, by leaf key.
--- @field blockedAt number? Fraction of the last ground segment tested that its test got to when it failed.
--- @field blockedPlaces LibNavMesh.BlockedPlace[]? Last places that blocked a segment on the ground, each reused once it is the oldest.
--- @field blockedPlaceLast integer? Index of the newest of them.
--- @field pullTests integer? Tests made while pulling the route tight, each of a corner place, a line or a leg.
--- @field funnel LibNavMesh.Funnel Scratch of pulling the route tight with a funnel.
--- @field segmentEnds table<LibNavMesh.RoutePoint, LibNavMesh.RoutePoint>? End of the last walkable segment tested from each route point.
--- @field segmentCosts table<LibNavMesh.RoutePoint, number>? Cost of that segment, in seconds.
--- @field groundRuns number[]? Scratch of the mixed segment walk: start and end of each run on the ground, as fractions of the segment.
--- @field pieceStarts number[]? Scratch of the mixed segment walk: where each piece walked on starts, as a fraction of the segment, and its code.
--- @field pullCorners LibNavMesh.RoutePoint[]? Scratch of pulling a corner: the corners tried at a place, reused from one place to the next.
--- @field splitBefores LibNavMesh.RoutePoint[]? Scratch of splitting a corner: the first corners tried, reused likewise.
--- @field splitAfters LibNavMesh.RoutePoint[]? Scratch of splitting a corner: the second corners tried, reused likewise.
--- @field crossings table<integer, table> Where a route crosses each portal and the samples on its two sides, by portal key.
--- @field portalList integer[] Portal keys of every enumerated leaf, each leaf's portals contiguous.
--- @field portalListSide integer[] Leaf side (1 to 3) holding each portal of portalList.
--- @field portalListCount integer Number of entries in portalList.
--- @field entranceClusterA table<integer, integer> Cluster of the entrance portal's owner leaf, by portal key; set with the midpoint.
--- @field entranceClusterB table<integer, integer|false> Cluster of the leaf across the entrance portal, or false off the map, by portal key.
--- @field maxFallHeight number Yards below which a fall is allowed.
--- @field fallTier integer Index in SLIDE.FALL_TIERS of the highest limit not above maxFallHeight, the one cluster graph edges are taken for.
--- @field slideClusters table<integer, boolean> Clusters whose slides are registered. A registered slide is in portalA, the leaf it starts on, and in portalX, portalY and portalB, where it lands.
--- @field slideX table<integer, number> Mouth of each registered slide on the vertical-on-map axis, by portal key.
--- @field slideY table<integer, number> Mouth of each registered slide on the horizontal-on-map axis, by portal key.
--- @field slideCost table<integer, number> Cost of each registered slide from mouth to landing, in seconds, by portal key.
--- @field slidesFrom table<integer, integer[]> Registered slides by the leaf they start on.
--- @field slidesTo table<integer, integer[]> Registered slides by the leaf they land on.
--- @field endpoints table<integer, LibNavMesh.SearchEndpoint> Route origin and destination by pseudo-node key.
--- @field destination LibNavMesh.WorldPosition Route destination, for progress reports.
--- @field paces number[] Cost of movement in seconds per yard, by triangle code: 1 ground, 2 swum water, 3 deep water with its penalty.
--- @field fastestPace number Lowest of the paces, which no route beats.
--- @field travel LibNavMesh.RouteTravel? Set while the finished route is measured: segment walks then add their lengths to it.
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

    -- A layer piece is walkable by its slope, at the pace of its movement class; its key comes only from a link or an endpoint.
    if leafKey >= SURFACE.PIECE_LEAF_BASE then
        local tileIndex, cellX, cellZ, node = Surface.DecodeLeafKey(leafKey)
        local pieceTile = context.tiles[tileIndex]
        local code = TRIANGLE_WALKABLE
        if pieceTile then
            local _, layerNumber = Surface.GetCellSurface(pieceTile, cellX, cellZ)
            if layerNumber > 0 then
                _, code = Surface.GetPiece(pieceTile, Surface.ReadLayerCell(pieceTile, layerNumber) + node - SURFACE.NODE_BASE)
            end
        end
        leaf = { Surface.GetLeafCluster(leafKey), context.paces[code], false, 0 }
        context.leaves[leafKey] = leaf
        return leaf
    end

    local triangleID = leafKey % TILE_TRIANGLE_SLOTS
    local tileIndex = (leafKey - triangleID) / TILE_TRIANGLE_SLOTS
    local tile = context.tiles[tileIndex]
    local code = GetLeafCode(tile, triangleID)
    local pace = code and context.paces[code]
    if not pace then
        context.leaves[leafKey] = false
        return false
    end
    local localTriangleID = triangleID % TILE_TRIANGLES_PER_TYPE
    local leafX = localTriangleID % TILE_CELLS_PER_AXIS
    local leafZ = (localTriangleID - leafX) / TILE_CELLS_PER_AXIS
    local clusterX, clusterZ = leafX % CLUSTER_CELLS, leafZ % CLUSTER_CELLS
    leaf = {
        tileIndex * CLUSTERS_PER_TILE + (leafZ - clusterZ) / CLUSTER_CELLS * CLUSTERS_PER_AXIS + (leafX - clusterX) / CLUSTER_CELLS,
        pace,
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
--- Call at most once per leaf and query, when leaf[3] is false: a second call would append duplicates to the shared portal list.
--- This runs for every leaf a query reaches, so it inlines GetAdaptiveCell, the cache hit of GetSearchLeaf and the portal registration.
--- @param context LibNavMesh.SearchContext Query state.
--- @param leafKey integer Leaf to enumerate.
--- @param leaf LibNavMesh.SearchLeaf Its leaf data; receives the position and number of its portals in the query's portal list.
local function CollectSearchPortals(context, leafKey, leaf)
    if leafKey >= SURFACE.PIECE_LEAF_BASE then
        Surface.CollectPiecePortals(context, leafKey, leaf)
        return
    end
    local leaves, portalX, portalY, portalB = context.leaves, context.portalX, context.portalY, context.portalB
    local portalList, portalListSide = context.portalList, context.portalListSide
    local bitValues = SURFACE.MASK_BIT_VALUES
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

    -- The slides of every cluster the leaf covers.
    local slideClusters = context.slideClusters
    if size > CLUSTER_CELLS or not slideClusters[leaf[1]] then
        for clusterZ = 0, size - 1, CLUSTER_CELLS do
            for clusterX = 0, size - 1, CLUSTER_CELLS do
                Surface.LoadSlides(context, leaf[1] + clusterZ / CLUSTER_CELLS * CLUSTERS_PER_AXIS + clusterX / CLUSTER_CELLS)
            end
        end
    end

    -- A fine leaf of an extended group may have a ground mask, whose last byte holds its open sides, and layer links.
    local open, layerNumber = nil, 0
    local groupExtras = tile.groupExtras
    local record = level - CELL_MAP_FINE_BASE
    if groupExtras and record >= 0 and record * SURFACE.GROUP_EXTRA_BYTES < #groupExtras then
        local extraOffset = record * SURFACE.GROUP_EXTRA_BYTES + (leafZ % 2 * 2 + leafX % 2) * 2
        local maskLow, maskHigh = byte(groupExtras, extraOffset + 1, extraOffset + 2)
        local layerLow, layerHigh = byte(groupExtras, extraOffset + 9, extraOffset + 10)
        if maskLow + maskHigh > 0 then
            open = byte(tile.groundMasks, (maskLow + maskHigh * 256) * SURFACE.GROUND_MASK_BYTES)
        end
        layerNumber = layerLow + layerHigh * 256
    end

    -- A neighbor leaf comes from the query's leaf cache; on a miss, GetSearchLeaf decides whether it exists and caches the answer.
    -- A masked cell opens a side only where the two triangles' largest walkable pieces touch, as its open bits say.
    for side = 1, 3 do
        local entry = entries[side]
        local neighborType, deltaX, deltaZ = entry[1], entry[2], entry[3]
        if deltaX == 0 and deltaZ == 0 then
            local neighborKey = tileBase + (neighborType * TILE_TRIANGLES_PER_TYPE + leafZ * TILE_CELLS_PER_AXIS + leafX)
            local neighborLeaf = leaves[neighborKey]
            if neighborLeaf == nil then
                neighborLeaf = GetSearchLeaf(context, neighborKey)
            end
            if open then
                local bit = bitValues[neighborType == (triangleType + 1) % 4 and 4 + triangleType or 4 + neighborType]
                if open % (bit + bit) < bit then
                    neighborLeaf = false
                end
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
            if open then
                local bit = bitValues[triangleType]
                if open % (bit + bit) < bit then
                    segment = last
                end
            end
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
                        -- From a leaf without a mask, a masked fine neighbor's open bit decides; two masked cells' bits agree.
                        local neighborExtras = neighborTile.groupExtras
                        local neighborRecord = level - CELL_MAP_FINE_BASE
                        if neighborLeaf and not open and neighborExtras and neighborRecord >= 0
                            and neighborRecord * SURFACE.GROUP_EXTRA_BYTES < #neighborExtras then
                            local extraOffset = neighborRecord * SURFACE.GROUP_EXTRA_BYTES + (neighborZ % 2 * 2 + neighborX % 2) * 2
                            local maskLow, maskHigh = byte(neighborExtras, extraOffset + 1, extraOffset + 2)
                            if maskLow + maskHigh > 0 then
                                local neighborOpen = byte(neighborTile.groundMasks, (maskLow + maskHigh * 256) * SURFACE.GROUND_MASK_BYTES)
                                local bit = bitValues[neighborType]
                                if neighborOpen % (bit + bit) < bit then
                                    neighborLeaf = false
                                end
                            end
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

    -- The triangle's links to layer pieces, in its own cell or a neighboring one.
    if layerNumber > 0 then
        local _, _, firstLink, linkCount = Surface.ReadLayerCell(tile, layerNumber)
        local layerLinks = tile.layerLinks --[[@as string]]
        for linkIndex = firstLink, firstLink + linkCount - 1 do
            if byte(layerLinks, linkIndex * SURFACE.LAYER_LINK_BYTES + 1) == triangleType then
                local portalKey = Surface.RegisterLinkPortal(context, tile, tileIndex, leafX, leafZ, linkIndex, leafKey)
                if portalKey then
                    index = index + 1
                    portalList[index] = portalKey
                    portalListSide[index] = SURFACE.LINK_PORTAL_SIDE
                end
            end
        end
    end
    context.portalListCount = index
    leaf[3], leaf[4] = firstIndex, index - firstIndex + 1
end

--- Enumerate the link portals of a layer piece; see CollectSearchPortals.
--- @param context LibNavMesh.SearchContext Query state.
--- @param leafKey integer Layer piece leaf.
--- @param leaf LibNavMesh.SearchLeaf Its leaf data; receives the position and number of its portals in the query's portal list.
function Surface.CollectPiecePortals(context, leafKey, leaf)
    local portalList, portalListSide = context.portalList, context.portalListSide
    local firstIndex = context.portalListCount + 1
    local index = firstIndex - 1
    local tileIndex, cellX, cellZ, node = Surface.DecodeLeafKey(leafKey)
    local tile = context.tiles[tileIndex]
    local _, layerNumber = Surface.GetCellSurface(tile, cellX, cellZ)
    if layerNumber > 0 then
        local _, _, firstLink, linkCount = Surface.ReadLayerCell(tile, layerNumber)
        local layerLinks = tile.layerLinks --[[@as string]]
        for linkIndex = firstLink, firstLink + linkCount - 1 do
            if byte(layerLinks, linkIndex * SURFACE.LAYER_LINK_BYTES + 1) == node then
                local portalKey = Surface.RegisterLinkPortal(context, tile, tileIndex, cellX, cellZ, linkIndex, leafKey)
                if portalKey then
                    index = index + 1
                    portalList[index] = portalKey
                    portalListSide[index] = SURFACE.LINK_PORTAL_SIDE
                end
            end
        end
    end
    context.portalListCount = index
    leaf[3], leaf[4] = firstIndex, index - firstIndex + 1
end

--- Make sure a portal known only by its key is registered with the query.
--- @param context LibNavMesh.SearchContext Query state.
--- @param portalKey integer Portal key: owner leaf key * 4 + owner side.
--- @return boolean known Whether the portal exists in the loaded terrain.
local function EnsureSearchPortal(context, portalKey)
    if context.portalB[portalKey] then
        return true
    end
    if portalKey >= SLIDE.PORTAL_BASE then
        return Surface.RegisterSlide(context, portalKey)
    elseif portalKey >= SURFACE.LINK_PORTAL_BASE then
        return Surface.ResolveLinkPortal(context, portalKey)
    end
    local side = portalKey % PORTAL_SIDE_SLOTS
    local ownerKey = (portalKey - side) / PORTAL_SIDE_SLOTS
    local triangleID = ownerKey % TILE_TRIANGLE_SLOTS
    if not context.tiles[(ownerKey - triangleID) / TILE_TRIANGLE_SLOTS] then
        return false
    end
    local owner = GetSearchLeaf(context, ownerKey)
    if owner and not owner[3] then
        CollectSearchPortals(context, ownerKey, owner)
    end
    return context.portalB[portalKey] ~= nil
end

--- Return the midpoint and both clusters of a triangle portal from its key alone, without enumerating leaves.
--- @param tiles table<integer, LibNavMesh.CompiledTile> Map tiles by tile index.
--- @param portalKey integer Triangle portal key: owner leaf key * 4 + owner side.
--- @return number? worldX Midpoint on the vertical-on-map axis, or nil if the owner's tile is not loaded.
--- @return number? worldY Midpoint on the horizontal-on-map axis.
--- @return integer? clusterA Cluster of the owner leaf.
--- @return integer? clusterB Cluster of the leaf across the owner's side, or nil if its tile is not loaded.
local function DecodeEntrance(tiles, portalKey)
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
    return worldX, worldY, clusterA, clusterB
end

--- Return the midpoint and both clusters of a portal, cached for the query. For a slide, that is its landing.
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

    -- A link or a slide is registered whole from its record; its clusters are those of its two leaves.
    if portalKey >= SURFACE.LINK_PORTAL_BASE then
        if not EnsureSearchPortal(context, portalKey) then
            return nil
        end
        local clusterA = Surface.GetLeafCluster(context.portalA[portalKey])
        local clusterB = Surface.GetLeafCluster(context.portalB[portalKey] / PORTAL_SIDE_SLOTS)
        context.entranceClusterA[portalKey], context.entranceClusterB[portalKey] = clusterA, clusterB
        return context.portalX[portalKey], context.portalY[portalKey], clusterA, clusterB
    end

    local worldX, worldY, clusterA, clusterB = DecodeEntrance(context.tiles, portalKey)
    if not worldX then
        return nil
    end
    -- The same expression as the portal search's, so a portal registered either way has one midpoint.
    context.portalX[portalKey], context.portalY[portalKey] = worldX, worldY
    context.entranceClusterA[portalKey], context.entranceClusterB[portalKey] = clusterA, clusterB or false
    return worldX, worldY, clusterA, clusterB
end

--- Search the portal graph, optionally restricted to one cluster.
--- A forward search follows walking direction from the source; a reverse search finds what can walk to the source.
--- Moving inside a leaf between two portals, or between a portal and an endpoint, is one straight segment. Two portals on the same
--- leaf side are never joined, since that segment would run along the boundary.
--- A slide leads one way, from its mouth to its landing. Its cost is that of its landing in both directions of search: what it takes to
--- land from the source, or to reach the source after landing.
--- @param context LibNavMesh.SearchContext Query state.
--- @param cluster integer? Cluster the search may not leave, or nil for the whole map.
--- @param reverse boolean Whether to search incoming moves.
--- @param source integer Source node: a portal key or an endpoint pseudo-node key.
--- @param target integer? Node at which to stop, or nil to search the whole cluster.
--- @return table<integer, number> distance Cost in seconds of every reached node, negated once the node is expanded; a search without a target expands every node it reaches.
--- @return table<integer, integer> parent Previous node of every reached node.
local function SearchPortalGraph(context, cluster, reverse, source, target)
    local portalX, portalY = context.portalX, context.portalY
    local portalA, portalB, portalList, portalListSide = context.portalA, context.portalB, context.portalList, context.portalListSide
    local linkPortalBase, slidePortalBase, linkEnteredSide = SURFACE.LINK_PORTAL_BASE, SLIDE.PORTAL_BASE, SURFACE.LINK_ENTERED_SIDE
    local slideX, slideY, slideCost = context.slideX, context.slideY, context.slideCost
    local leafSlides = reverse and context.slidesTo or context.slidesFrom
    local endpoints, fastestPace = context.endpoints, context.fastestPace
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
                score = cost + sqrt(deltaX * deltaX + deltaY * deltaY) * fastestPace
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
        local first = leaf[3]
        if not first then
            CollectSearchPortals(context, leafKey, leaf)
            first = leaf[3] --[[@as integer]]
        end

        local pace = leaf[2]
        for index = first, first + leaf[4] - 1 do
            local node = portalList[index]
            local known = distance[node]
            if portalListSide[index] ~= enteredSide and not (known and known < 0) then
                local nodeX, nodeY = portalX[node], portalY[node]
                local deltaX, deltaY = nodeX - currentX, nodeY - currentY
                local cost = currentCost + sqrt(deltaX * deltaX + deltaY * deltaY) * pace
                if not known or cost < known then
                    distance[node], parent[node] = cost, current
                    local score = cost
                    if targetX then
                        local remainingX, remainingY = targetX - nodeX, targetY - nodeY
                        score = cost + sqrt(remainingX * remainingX + remainingY * remainingY) * fastestPace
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

        -- Forward, walk to the mouth of a slide that starts here and slide; in reverse, walk from the landing of one that ends here.
        local slides = leafSlides[leafKey]
        if slides then
            for index = 1, #slides do
                local node = slides[index]
                local nodeX, nodeY = portalX[node], portalY[node]
                local deltaX, deltaY, slide = nodeX - currentX, nodeY - currentY, 0
                if not reverse then
                    deltaX, deltaY, slide = slideX[node] - currentX, slideY[node] - currentY, slideCost[node]
                end
                Relax(node, nodeX, nodeY, sqrt(deltaX * deltaX + deltaY * deltaY) * pace + slide)
            end
        end
        if targetEndpoint and targetEndpoint.leafKey == leafKey then --- @cast target -nil
            local deltaX, deltaY = targetX - currentX, targetY - currentY
            Relax(target, targetX, targetY, sqrt(deltaX * deltaX + deltaY * deltaY) * pace)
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
            elseif current >= slidePortalBase then
                if reverse then
                    currentX, currentY, currentCost = slideX[current], slideY[current], cost + slideCost[current]
                    ExpandThroughLeaf(portalA[current], linkEnteredSide)
                else
                    ExpandThroughLeaf(portalB[current] / PORTAL_SIDE_SLOTS, linkEnteredSide)
                end
            elseif current >= linkPortalBase then
                -- A link joins its two leaves at a point; entering either through it skips none of its portals.
                ExpandThroughLeaf(portalA[current], linkEnteredSide)
                ExpandThroughLeaf(portalB[current] / PORTAL_SIDE_SLOTS, linkEnteredSide)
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
--- @field rows integer[] Zero-based byte offset of each entrance's edge counts, which its edges follow.
--- @field countBytes integer Bytes of an entrance's edge counts: one uint16, or one per fall tier, each counting the edges up to it.
--- @field maskOffset integer Zero-based byte offset of the entrances' hub mask pairs.
--- @field mode integer Edge mode: 0 all walked, 1 all swum, 2 all deep, 3 walked and swum, 4 any mix with deep water.
--- @field inHub table<integer, boolean[]> Whether each entrance belongs to a hub, by fall tier, decoded on first use.
--- @field entranceX (number|boolean)[] Each entrance's midpoint on the vertical-on-map axis, decoded on first use: true until then,
--- false for a link, a slide or a portal whose tiles are not both loaded, which each query decodes itself.
--- @field entranceY number[] Each decoded entrance's midpoint on the horizontal-on-map axis.
--- @field clusterA integer[] Cluster of each decoded entrance's owner leaf.
--- @field clusterB integer[] Cluster of the leaf across each decoded entrance's owner side.
--- @field times string? Packed landmark times of the tile.
--- @field timesOffset integer Zero-based byte offset of the first entrance's landmark times.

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
        -- The graph starts with a uint32 offset per cluster; a block holds its entrance count and edge mode (uint16), the entrance keys
        -- (uint32 each), the hub mask pairs (two uint16 per fall tier), then each entrance's edge counts (uint16) and edges in tier order.
        local byte1, byte2, byte3, byte4 = byte(data, localCluster * 4 + 1, localCluster * 4 + 4)
        local offset = byte1 + byte2 * 256 + byte3 * 65536 + byte4 * 16777216
        local low, high = byte(data, offset + 1, offset + 2)
        local packed = low + high * 256
        local countBytes = 2
        if packed >= SURFACE.CLUSTER_TIERED_FLAG then
            packed, countBytes = packed - SURFACE.CLUSTER_TIERED_FLAG, 2 * (SLIDE.LAST_TIER + 1)
        end
        local count = packed % SURFACE.CLUSTER_MODE_STEP
        local mode = (packed - count) / SURFACE.CLUSTER_MODE_STEP
        local edgeBytes = CLUSTER_EDGE_BYTES[mode]
        offset = offset + 2
        local keys, indexOf, rows = {}, {}, {}
        -- Placeholders fill the entrance arrays densely, so they stay in the tables' array parts.
        local entranceX, entranceY, clusterA, clusterB = {}, {}, {}, {}
        for index = 1, count do
            byte1, byte2, byte3, byte4 = byte(data, offset + 1, offset + 4)
            local key = byte1 + byte2 * 256 + byte3 * 65536 + byte4 * 16777216
            keys[index], indexOf[key] = key, index
            entranceX[index], entranceY[index], clusterA[index], clusterB[index] = true, 0, 0, 0
            offset = offset + 4
        end
        local maskOffset = offset
        offset = offset + count * CLUSTER_MASK_BYTES
        for index = 1, count do
            rows[index] = offset
            offset = offset + countBytes
            low, high = byte(data, offset - 1, offset) -- The last count holds every edge.
            offset = offset + (low + high * 256) * edgeBytes
        end
        local times, timesOffset = tile.landmarkTimes, 0
        if times then
            byte1, byte2, byte3, byte4 = byte(times, localCluster * 4 + 5, localCluster * 4 + 8)
            timesOffset = byte1 + byte2 * 256 + byte3 * 65536 + byte4 * 16777216
        end
        block = {
            data = data, keys = keys, indexOf = indexOf, rows = rows, countBytes = countBytes, maskOffset = maskOffset, mode = mode, inHub = {},
            entranceX = entranceX, entranceY = entranceY, clusterA = clusterA, clusterB = clusterB,
            times = times, timesOffset = timesOffset,
        }
        tileBlocks[localCluster] = block
    end
    return block
end

--- Decode one entrance of a cluster block into its arrays, or mark it for each query to decode.
--- @param tiles table<integer, LibNavMesh.CompiledTile> Map tiles by tile index.
--- @param block LibNavMesh.ClusterBlock Decoded cluster block.
--- @param index integer Entrance index in the block.
--- @return number? worldX Midpoint on the vertical-on-map axis, or nil when each query must decode it.
--- @return number? worldY Midpoint on the horizontal-on-map axis.
local function DecodeBlockEntrance(tiles, block, index)
    local portalKey = block.keys[index]
    if portalKey < SURFACE.LINK_PORTAL_BASE then
        -- Cached only once both tiles are loaded: tiles are never unregistered, so the result cannot change after that.
        local worldX, worldY, clusterA, clusterB = DecodeEntrance(tiles, portalKey)
        if worldX and clusterB then
            block.entranceX[index], block.entranceY[index], block.clusterA[index], block.clusterB[index] = worldX, worldY, clusterA, clusterB
            return worldX, worldY
        end
    end
    block.entranceX[index] = false
    return nil
end

--- Return the hub masks of one entrance of a cluster block.
--- @param block LibNavMesh.ClusterBlock Decoded cluster block.
--- @param index integer Entrance index in the block.
--- @param fallTier integer Fall tier of the query.
--- @return integer reaches Mask of the hubs the entrance can walk to.
--- @return integer reachedBy Mask of the hubs that can walk to the entrance.
local function GetClusterBlockHubMasks(block, index, fallTier)
    local offset = block.maskOffset + (index - 1) * CLUSTER_MASK_BYTES + fallTier * 4
    return ReadUInt16(block.data, offset), ReadUInt16(block.data, offset + 2)
end

--- Return whether each entrance of a cluster block belongs to a hub, decoding the flags on first use.
--- @param block LibNavMesh.ClusterBlock Decoded cluster block.
--- @param fallTier integer Fall tier of the query.
--- @return boolean[] inHub Hub membership by entrance index.
local function GetClusterBlockInHub(block, fallTier)
    local inHub = block.inHub[fallTier]
    if not inHub then
        inHub = {}
        for index = 1, #block.keys do
            -- An entrance that reaches a hub and is reached from it belongs to that hub.
            inHub[index] = HubMasksIntersect(GetClusterBlockHubMasks(block, index, fallTier))
        end
        block.inHub[fallTier] = inHub
    end
    return inHub
end

--- Return the ground leaf holding a raster sample counted from a tile's corner, possibly on a neighboring tile.
--- @param tiles table<integer, LibNavMesh.CompiledTile> Map tiles by tile index.
--- @param tileIndex integer Tile the sample is counted from.
--- @param sampleX integer Sample X, from the tile's corner.
--- @param sampleZ integer Sample Z, from the tile's corner.
--- @return integer? leafKey Triangle leaf, or nil when the sample's tile is not registered.
--- @return number worldX Sample center on the vertical-on-map axis, by the sample's own tile.
--- @return number worldY Sample center on the horizontal-on-map axis.
function Surface.GetSampleLeaf(tiles, tileIndex, sampleX, sampleZ)
    -- Increasing grid X is decreasing tileY; increasing grid Z is decreasing tileX.
    local localX, localZ = sampleX % SURFACE.SAMPLES_PER_TILE, sampleZ % SURFACE.SAMPLES_PER_TILE
    tileIndex = tileIndex - (sampleX - localX) / SURFACE.SAMPLES_PER_TILE * WORLD_TILES_PER_AXIS - (sampleZ - localZ) / SURFACE.SAMPLES_PER_TILE
    local tile = tiles[tileIndex]
    if not tile then
        return nil, 0, 0
    end
    local side = SURFACE.SAMPLES_PER_CELL
    local _, leafX, leafZ, size = GetAdaptiveCell(tile, (localX - localX % side) / side, (localZ - localZ % side) / side)

    -- As in SURFACE.SAMPLE_TRIANGLE, a sample on a diagonal belongs to the lower type.
    local x, z = localX + 0.5 - (leafX + size / 2) * side, localZ + 0.5 - (leafZ + size / 2) * side
    local absX, absZ = x < 0 and -x or x, z < 0 and -z or z
    local triangleType = x >= absZ and 0 or z >= absX and 1 or -x >= absZ and 2 or 3
    return tileIndex * TILE_TRIANGLE_SLOTS + triangleType * TILE_TRIANGLES_PER_TYPE + leafZ * TILE_CELLS_PER_AXIS + leafX,
        tile.originZ + (localZ + 0.5) * SURFACE.STEP, tile.originX + (localX + 0.5) * SURFACE.STEP
end

--- Return the samples of a slide's ends, counted from the corner of its tile.
--- @param tiles table<integer, LibNavMesh.CompiledTile> Map tiles by tile index.
--- @param portalKey integer Slide portal key.
--- @return integer? tileIndex Tile the slide starts on, or nil when no registered tile holds it.
--- @return integer mouthX Sample X it starts from.
--- @return integer mouthZ Sample Z it starts from.
--- @return integer landingX Sample X it lands on, possibly past the tile's edge.
--- @return integer landingZ Sample Z it lands on.
--- @return number drop Yards it falls.
function Surface.ReadSlide(tiles, portalKey)
    local rest = portalKey - SLIDE.PORTAL_BASE
    local tileRest = rest % SLIDE.TILE_SLOTS
    local tileIndex = (rest - tileRest) / SLIDE.TILE_SLOTS
    local index = tileRest % SLIDE.CLUSTER_SLOTS
    local localCluster = (tileRest - index) / SLIDE.CLUSTER_SLOTS
    local data = tiles[tileIndex] and tiles[tileIndex].slides
    if not data then
        return nil, 0, 0, 0, 0, 0
    end

    -- Two uint24: the mouth within its cluster and the drop's low 6 bits, then the landing's offset + 256 and the drop's high 6 bits.
    local offset = SLIDE.HEADER_BYTES + (ReadUInt16(data, localCluster * 2) + index) * SLIDE.BYTES
    local byte1, byte2, byte3, byte4, byte5, byte6 = byte(data, offset + 1, offset + 6)
    local mouth, landing = byte1 + byte2 * 256 + byte3 * 65536, byte4 + byte5 * 256 + byte6 * 65536
    local samples = SLIDE.CLUSTER_SAMPLES
    local mouthX, offsetX = mouth % samples, landing % samples
    mouth, landing = (mouth - mouthX) / samples, (landing - offsetX) / samples
    local mouthZ, offsetZ = mouth % samples, landing % samples
    local drop = ((mouth - mouthZ) / samples + (landing - offsetZ) / samples * 64) / SLIDE.DROP_SCALE
    local clusterX = localCluster % CLUSTERS_PER_AXIS
    mouthX, mouthZ = mouthX + clusterX * samples, mouthZ + (localCluster - clusterX) / CLUSTERS_PER_AXIS * samples
    return tileIndex, mouthX, mouthZ, mouthX + offsetX - 256, mouthZ + offsetZ - 256, drop
end

--- Register a slide with the query, if its fall is allowed.
--- @param context LibNavMesh.SearchContext Query state.
--- @param portalKey integer Slide portal key.
--- @return boolean known Whether the slide can be taken.
function Surface.RegisterSlide(context, portalKey)
    if context.portalB[portalKey] then
        return true
    end
    local tiles = context.tiles
    local tileIndex, mouthX, mouthZ, landingX, landingZ, drop = Surface.ReadSlide(tiles, portalKey)
    if not tileIndex or drop >= context.maxFallHeight then
        return false
    end
    local leafA, startX, startY = Surface.GetSampleLeaf(tiles, tileIndex, mouthX, mouthZ)
    local leafB, endX, endY = Surface.GetSampleLeaf(tiles, tileIndex, landingX, landingZ)
    if not leafA or not leafB then
        return false
    end
    local deltaX, deltaY = endX - startX, endY - startY
    context.slideX[portalKey], context.slideY[portalKey] = startX, startY
    context.portalX[portalKey], context.portalY[portalKey] = endX, endY
    context.slideCost[portalKey] = sqrt(deltaX * deltaX + deltaY * deltaY) * context.paces[TRIANGLE_WALKABLE]
    context.portalA[portalKey], context.portalB[portalKey] = leafA, leafB * PORTAL_SIDE_SLOTS
    local slidesFrom, slidesTo = context.slidesFrom, context.slidesTo
    local from, to = slidesFrom[leafA], slidesTo[leafB]
    if from then
        from[#from + 1] = portalKey
    else
        slidesFrom[leafA] = { portalKey }
    end
    if to then
        to[#to + 1] = portalKey
    else
        slidesTo[leafB] = { portalKey }
    end
    return true
end

--- Register every allowed slide that starts in a cluster, once per query.
--- @param context LibNavMesh.SearchContext Query state.
--- @param cluster integer Global cluster index.
function Surface.LoadSlides(context, cluster)
    if context.slideClusters[cluster] then
        return
    end
    context.slideClusters[cluster] = true
    local localCluster = cluster % CLUSTERS_PER_TILE
    local tileIndex = (cluster - localCluster) / CLUSTERS_PER_TILE
    local tile = context.tiles[tileIndex]
    local data = tile and tile.slides
    if not data then
        return
    end
    local first = ReadUInt16(data, localCluster * 2)
    local last = localCluster < CLUSTERS_PER_TILE - 1 and ReadUInt16(data, localCluster * 2 + 2) or (#data - SLIDE.HEADER_BYTES) / SLIDE.BYTES
    local firstKey = SLIDE.PORTAL_BASE + tileIndex * SLIDE.TILE_SLOTS + localCluster * SLIDE.CLUSTER_SLOTS
    for portalKey = firstKey, firstKey + last - first - 1 do
        Surface.RegisterSlide(context, portalKey)
    end
end

--- Register every allowed slide that starts or lands in a cluster, for a reverse search. A slide from another cluster is an entrance.
--- @param context LibNavMesh.SearchContext Query state.
--- @param cluster integer Global cluster index.
function Surface.LoadIncomingSlides(context, cluster)
    Surface.LoadSlides(context, cluster)
    local block = GetClusterBlock(context.tiles, cluster)
    for index = 1, block and #block.keys or 0 do --- @cast block -nil
        if block.keys[index] >= SLIDE.PORTAL_BASE then
            Surface.RegisterSlide(context, block.keys[index])
        end
    end
end

--- Return what stored times are multiplied by so that they bound those at a query's paces: the least ratio of any movement class.
--- @param paces number[] Paces of the query by triangle code.
--- @return number scale
function Surface.GetStoredTimeScale(paces)
    local storedPaces = LANDMARK.PACES
    return min(paces[1] / storedPaces[1], paces[2] / storedPaces[2], paces[3] / storedPaces[3])
end

--- Choose the landmark bounds of a cluster search: those that promise the most at the origin's entrances.
--- Each bounds the time from an entrance to the destination by constant + stored time * scale. The way from a landmark to the destination is
--- no longer than through the entrance, and the way from the entrance to a landmark no longer than through the destination.
--- @param context LibNavMesh.SearchContext Query state.
--- @param originCluster integer Cluster containing the origin.
--- @param destinationCluster integer Cluster containing the destination.
--- @param fromOrigin table<integer, number> Negated costs from the origin to nodes of its cluster.
--- @param toDestination table<integer, number> Negated costs from nodes of the destination's cluster to the destination.
--- @return integer count Bounds chosen, best first; 0 when the map has no usable landmark times.
--- @return integer entranceBytes Bytes of one entrance's times.
--- @return integer[] offsets Byte offset of each bound's time within an entrance's times.
--- @return number[] constants Constant of each bound, in seconds.
--- @return number[] scales Seconds per unit of each bound's time, negative for a time from a landmark.
function Surface.ChooseLandmarkBounds(context, originCluster, destinationCluster, fromOrigin, toDestination)
    local offsets, constants, scales, ranks = {}, {}, {}, {}
    local tiles, mapID = context.tiles, context.destination.mapID
    local landmarks = mapLandmarks[mapID]
    local originBlock, destinationBlock = GetClusterBlock(tiles, originCluster), GetClusterBlock(tiles, destinationCluster)
    -- A tile without times would leave a gap in the bounds, and the search never reopens an entrance it closed too early.
    if not landmarks or landmarks.tiles ~= mapTileCounts[mapID] or not originBlock or not destinationBlock then
        return 0, 0, offsets, constants, scales
    end

    -- No route is faster than its stored time by more than the most any movement class is.
    local unit = Surface.GetStoredTimeScale(context.paces) * landmarks.unit
    local landmarkBytes, noWay = LANDMARK.ENTRANCE_BYTES, LANDMARK.NO_WAY
    local entranceBytes = landmarks.count * landmarkBytes
    local originKeys, originTimes = originBlock.keys, originBlock.times --[[@as string]]
    local destinationKeys, destinationTimes = destinationBlock.keys, destinationBlock.times --[[@as string]]
    local count = 0
    for landmarkOffset = 0, entranceBytes - landmarkBytes, landmarkBytes do
        -- Both times of an entrance come from one byte call: the searches are mostly short, and their share of this setup is large.
        local fromConstant, toConstant = huge, huge
        local place = destinationBlock.timesOffset + landmarkOffset
        for index = 1, #destinationKeys do
            local rest = toDestination[destinationKeys[index]]
            if rest then
                local fromLow, fromHigh, toLow, toHigh = byte(destinationTimes, place + 1, place + 4)
                local fromTime, toTime = fromLow + fromHigh * 256, toLow + toHigh * 256
                if fromTime < noWay then
                    fromConstant = min(fromConstant, fromTime * unit - rest)
                end
                -- An entrance that cannot reach the landmark leaves the way there without a bound.
                toConstant = min(toConstant, toTime < noWay and -rest - toTime * unit or -huge)
            end
            place = place + entranceBytes
        end

        fromConstant, toConstant = fromConstant - unit, toConstant - unit -- Both times are rounded to the nearest unit.
        local fromRank, toRank = huge, huge
        place = originBlock.timesOffset + landmarkOffset
        for index = 1, #originKeys do
            if fromOrigin[originKeys[index]] then
                local fromLow, fromHigh, toLow, toHigh = byte(originTimes, place + 1, place + 4)
                local fromTime, toTime = fromLow + fromHigh * 256, toLow + toHigh * 256
                if fromTime < noWay then
                    fromRank = min(fromRank, fromConstant - fromTime * unit)
                end
                if toTime < noWay then
                    toRank = min(toRank, toConstant + toTime * unit)
                end
            end
            place = place + entranceBytes
        end

        for direction = 0, 1 do
            local rank = direction == 0 and fromRank or toRank
            if rank > -huge and rank < huge then
                local slot = count + 1
                while slot > 1 and ranks[slot - 1] < rank do
                    slot = slot - 1
                end
                if slot <= LANDMARK.MAX_BOUNDS then
                    tinsert(ranks, slot, rank)
                    tinsert(offsets, slot, landmarkOffset + direction * 2)
                    tinsert(constants, slot, direction == 0 and fromConstant or toConstant)
                    tinsert(scales, slot, direction == 0 and -unit or unit)
                    count = min(count + 1, LANDMARK.MAX_BOUNDS)
                end
            end
        end
    end
    return count, entranceBytes, offsets, constants, scales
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
--- @return table<integer, number>? distance Cost from the origin to each hop, negated except the destination's.
local function SearchClusterGraph(context, originCluster, destinationCluster, fromOrigin, toDestination, avoidHubs)
    local tiles, destination = context.tiles, context.destination
    local destinationX, destinationY = destination.worldX, destination.worldY
    local portalX, portalY = context.portalX, context.portalY
    local entranceClusterA, entranceClusterB = context.entranceClusterA, context.entranceClusterB
    local fallTier = context.fallTier
    -- Seconds per stored unit of an edge's first length, by edge mode, and of the swum and deep lengths after it in a mixed cluster.
    local fastestPace, paces = context.fastestPace, context.paces
    local groundScale, swimScale, deepScale = paces[1] * CLUSTER_COST_SCALE, paces[2] * CLUSTER_COST_SCALE, paces[3] * CLUSTER_COST_SCALE
    local edgeScales = { [0] = groundScale, swimScale, deepScale, groundScale, groundScale }
    -- An expanded node's cost is stored negated, which marks it closed, as in SearchPortalGraph.
    local distance, parent, parentCluster = { [FIND_PATH_ORIGIN] = 0 }, {}, {}
    local blocks = {} --- @type table<integer, LibNavMesh.ClusterBlock|false> Blocks by cluster, or false without a cluster graph.
    local heap, scores = {}, {} --- @type integer[], number[]
    local heapSize = PushFindPathHeap(heap, scores, 0, FIND_PATH_ORIGIN, 0)
    local boundCount, entranceBytes, boundOffsets, boundConstants, boundScales =
        Surface.ChooseLandmarkBounds(context, originCluster, destinationCluster, fromOrigin, toDestination)
    local noWay = LANDMARK.NO_WAY -- A function local for the edge loop.
    local bounds = {} --- @type table<integer, number> Least time from each entrance reached to the destination, in seconds.

    --- Return the midpoint of an entrance of a block: from the block, decoding it there on first use, or else from the query's cache.
    --- @param block LibNavMesh.ClusterBlock Block the entrance was reached in.
    --- @param index integer Entrance index in the block.
    --- @param node integer Entrance portal key.
    --- @return number? worldX Midpoint on the vertical-on-map axis, or nil if the owner's tile is not loaded.
    --- @return number? worldY Midpoint on the horizontal-on-map axis.
    local function ResolveEntrance(block, index, node)
        local nodeX = block.entranceX[index]
        if nodeX == true then
            local worldX, worldY = DecodeBlockEntrance(tiles, block, index)
            if worldX then
                return worldX, worldY
            end
        elseif nodeX then
            return nodeX --[[@as number]], block.entranceY[index]
        end
        local worldX, worldY = GetEntranceInfo(context, node)
        return worldX, worldY
    end

    local current
    -- Relax one node, an entrance of a block or the destination; the edge loop below inlines this for intra-cluster edges.
    -- The cluster's block must stay in blocks: an expansion finds the node's clusters through it.
    local function Relax(node, cost, cluster, block, index)
        local known = distance[node]
        if known and cost >= known then
            return
        end
        local nodeX, nodeY = destinationX, destinationY --- @type number?, number?
        if block then
            nodeX, nodeY = ResolveEntrance(block, index, node)
            if not nodeX then
                return
            end --- @cast nodeY -nil
        end
        distance[node], parent[node], parentCluster[node] = cost, current, cluster
        local deltaX, deltaY = destinationX - nodeX, destinationY - nodeY
        local bound = sqrt(deltaX * deltaX + deltaY * deltaY) * fastestPace
        if block then
            for number = 1, boundCount do
                local time = ReadUInt16(block.times, block.timesOffset + (index - 1) * entranceBytes + boundOffsets[number])
                if time < noWay then
                    bound = max(bound, boundConstants[number] + time * boundScales[number])
                end
            end
            bounds[node] = bound
        end
        heapSize = PushFindPathHeap(heap, scores, heapSize, node, cost + bound)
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
                blocks[originCluster] = block or false
                if block then
                    local inHub = avoidHubs and GetClusterBlockInHub(block, fallTier)
                    for index = 1, #block.keys do
                        local cost = fromOrigin[block.keys[index]]
                        if cost and not (inHub and inHub[index]) then
                            Relax(block.keys[index], -cost, originCluster, block, index)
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
                -- Every expanded entrance was relaxed in its parent cluster's block, which decoded its clusters, or else the query's cache did.
                -- An entrance borders two clusters: follow its edges in each, skipping a cluster that is missing or repeated.
                local ownBlock = blocks[parentCluster[current]] --[[@as LibNavMesh.ClusterBlock]]
                local ownIndex = ownBlock.indexOf[current]
                local clusterA, clusterB --- @type integer?, integer|false|nil
                if ownBlock.entranceX[ownIndex] then
                    clusterA, clusterB = ownBlock.clusterA[ownIndex], ownBlock.clusterB[ownIndex]
                else
                    clusterA, clusterB = entranceClusterA[current], entranceClusterB[current]
                end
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
                        local data, keys, entranceX, entranceY = block.data, block.keys, block.entranceX, block.entranceY
                        local inHub = avoidHubs and GetClusterBlockInHub(block, fallTier)
                        local offset = block.rows[index]
                        local countBytes = block.countBytes
                        local countOffset = countBytes > 2 and offset + fallTier * 2 or offset
                        local countLow, countHigh = byte(data, countOffset + 1, countOffset + 2)
                        local edgeBytes, edgeScale = CLUSTER_EDGE_BYTES[block.mode], edgeScales[block.mode]
                        local times, timesOffset = block.times --[[@as string]], block.timesOffset
                        offset = offset + countBytes
                        for edgeOffset = offset, offset + (countLow + countHigh * 256) * edgeBytes - 1, edgeBytes do
                            -- The low 9 bits are the target index and the high 15 bits the first length; several edges may share a target.
                            local low, middle, high = byte(data, edgeOffset + 1, edgeOffset + 3)
                            local middleBit = middle % 2
                            local target = low + middleBit * 256 + 1
                            local node = keys[target]
                            local known = distance[node]
                            if not (known and known < 0) and not (inHub and inHub[target]) then
                                local cost = currentCost + ((middle - middleBit) / 2 + high * 128) * edgeScale
                                if edgeBytes > 3 then
                                    local swimLow, swimHigh, deepLow, deepHigh = byte(data, edgeOffset + 4, edgeOffset + edgeBytes)
                                    cost = cost + (swimLow + swimHigh * 256) * swimScale
                                    if deepLow then
                                        cost = cost + (deepLow + deepHigh * 256) * deepScale
                                    end
                                end
                                if not known or cost < known then
                                    -- Read from the block: decoding a midpoint per query cost a call and four table writes per entrance.
                                    local nodeX, nodeY = entranceX[target], nil --- @type number|boolean|nil, number?
                                    if nodeX == true or nodeX == false then
                                        nodeX, nodeY = ResolveEntrance(block, target, node)
                                    else
                                        nodeY = entranceY[target]
                                    end
                                    if nodeX then
                                        distance[node], parent[node], parentCluster[node] = cost, current, cluster
                                        -- Kept per entrance: reading the landmark times again would cost a byte call per bound.
                                        local bound = known and bounds[node]
                                        if not bound then
                                            local deltaX, deltaY = destinationX - nodeX, destinationY - nodeY
                                            bound = sqrt(deltaX * deltaX + deltaY * deltaY) * fastestPace
                                            local entranceTimes = timesOffset + (target - 1) * entranceBytes
                                            for number = 1, boundCount do
                                                local place = entranceTimes + boundOffsets[number]
                                                local timeLow, timeHigh = byte(times, place + 1, place + 2)
                                                local time = timeLow + timeHigh * 256
                                                if time < noWay then
                                                    local landmarkBound = boundConstants[number] + time * boundScales[number]
                                                    if landmarkBound > bound then
                                                        bound = landmarkBound
                                                    end
                                                end
                                            end
                                            bounds[node] = bound
                                        end
                                        local score = cost + bound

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
    -- The hop portal searches read their ends' midpoints from the query, which only the entrances decoded per query are in.
    local hops = {}
    local node = FIND_PATH_DESTINATION
    while node do
        hops[#hops + 1] = node
        if node ~= FIND_PATH_DESTINATION and node ~= FIND_PATH_ORIGIN and not portalX[node] then
            local block = blocks[parentCluster[node]] --[[@as LibNavMesh.ClusterBlock]]
            local index = block.indexOf[node]
            portalX[node], portalY[node] = block.entranceX[index], block.entranceY[index]
        end
        node = parent[node]
    end
    -- Reverse into origin-to-destination order.
    local count = #hops
    for index = 1, floor(count / 2) do
        hops[index], hops[count - index + 1] = hops[count - index + 1], hops[index]
    end
    return hops, parentCluster, distance
end

--- The compiler's straightened path between two entrances of a cluster.
--- @class LibNavMesh.HopPath
--- @field startOut integer Surface the path leaves its first entrance on: 0 for the ground, else the layer piece's leaf key.
--- @field endIn integer Surface it reaches its last entrance on; for a slide, the surface of the slide's mouth.
--- @field points LibNavMesh.RoutePoint[] Its points between the two entrances.

--- Decode a surface of a stored path.
--- @param word integer Stored surface: 0 for the ground, else 1 + the piece's cell in the cluster * SURFACE.PATH_PIECE_SLOTS + its piece number.
--- @param tileIndex integer Tile of the cluster.
--- @param cellX integer First cell X of the cluster.
--- @param cellZ integer First cell Z of the cluster.
--- @return integer surface 0 for the ground, else the layer piece's leaf key.
function Surface.DecodePathSurface(word, tileIndex, cellX, cellZ)
    if word == 0 then
        return 0
    end
    local piece = (word - 1) % SURFACE.PATH_PIECE_SLOTS
    local cell = (word - 1 - piece) / SURFACE.PATH_PIECE_SLOTS
    local offsetX = cell % CLUSTER_CELLS
    return Surface.GetNodeLeafKey(tileIndex, cellX + offsetX, cellZ + (cell - offsetX) / CLUSTER_CELLS, SURFACE.NODE_BASE + piece)
end

--- Return the path the compiler stored for a hop of a cluster route between two entrances: that of the edge the cluster search took.
--- @param context LibNavMesh.SearchContext Query state.
--- @param cluster integer Cluster the hop is walked in.
--- @param from integer Entrance the hop starts at.
--- @param to integer Entrance it ends at.
--- @param fromCost number Cost of the route up to the first entrance, as the cluster search found it.
--- @param toCost number Cost of the route up to the second.
--- @return LibNavMesh.HopPath? path The path, or nil when the tile stores none for the edge.
function Surface.GetHopPath(context, cluster, from, to, fromCost, toCost)
    local tiles = context.tiles
    local localCluster = cluster % CLUSTERS_PER_TILE
    local tileIndex = (cluster - localCluster) / CLUSTERS_PER_TILE
    local tile = tiles[tileIndex]
    local paths = tile and tile.clusterPaths
    local block = paths and GetClusterBlock(tiles, cluster)
    local index, targetIndex = block and block.indexOf[from], block and block.indexOf[to]
    if not index or not targetIndex then
        return nil
    end
    --- @cast block -nil
    --- @cast paths -nil

    -- Find the edge by its target and cost, which the cluster search added with this same expression.
    local data, paces = block.data, context.paces
    local groundScale, swimScale, deepScale = paces[1] * CLUSTER_COST_SCALE, paces[2] * CLUSTER_COST_SCALE, paces[3] * CLUSTER_COST_SCALE
    local mode = block.mode
    local edgeBytes, edgeScale = CLUSTER_EDGE_BYTES[mode], mode == 1 and swimScale or mode == 2 and deepScale or groundScale
    local offset = block.rows[index]
    local countOffset = block.countBytes > 2 and offset + context.fallTier * 2 or offset
    local count = ReadUInt16(data, countOffset)
    offset = offset + block.countBytes
    local edge ---@type integer?
    for number = 0, count - 1 do
        local edgeOffset = offset + number * edgeBytes
        local low, middle, high = byte(data, edgeOffset + 1, edgeOffset + 3)
        local middleBit = middle % 2
        if low + middleBit * 256 + 1 == targetIndex then
            local cost = fromCost + ((middle - middleBit) / 2 + high * 128) * edgeScale
            if edgeBytes > 3 then
                local swimLow, swimHigh, deepLow, deepHigh = byte(data, edgeOffset + 4, edgeOffset + edgeBytes)
                cost = cost + (swimLow + swimHigh * 256) * swimScale
                if deepLow then
                    cost = cost + (deepLow + deepHigh * 256) * deepScale
                end
            end
            if cost == toCost then
                edge = number
                break
            end
        end
    end
    if not edge then
        return nil
    end

    -- Skip the paths of the entrance's edges before it; each is a header, two surfaces when flagged, then its points.
    local byte1, byte2, byte3, byte4 = byte(paths, localCluster * 4 + 1, localCluster * 4 + 4)
    offset = byte1 + byte2 * 256 + byte3 * 65536 + byte4 * 16777216 + (index - 1) * 4
    byte1, byte2, byte3, byte4 = byte(paths, offset + 1, offset + 4)
    offset = byte1 + byte2 * 256 + byte3 * 65536 + byte4 * 16777216
    local flag, missing = SURFACE.PATH_FLAG, SURFACE.PATH_MISSING
    for _ = 1, edge do
        local header = ReadUInt16(paths, offset)
        offset = offset + 2
        if header < missing or header >= flag then
            if header >= flag then
                header, offset = header - flag, offset + 4
            end
            for _ = 1, header do
                offset = offset + (ReadUInt16(paths, offset + 2) >= flag and 8 or 4)
            end
        end
    end
    local header = ReadUInt16(paths, offset)
    offset = offset + 2
    if header >= missing and header < flag then
        return nil
    end

    local clusterX = localCluster % CLUSTERS_PER_AXIS
    local cellX, cellZ = clusterX * CLUSTER_CELLS, (localCluster - clusterX) / CLUSTERS_PER_AXIS * CLUSTER_CELLS
    local DecodePathSurface = Surface.DecodePathSurface -- A function local; points can carry two surfaces each.
    local startOut, endIn = 0, 0
    if header >= flag then
        header = header - flag
        startOut = DecodePathSurface(ReadUInt16(paths, offset), tileIndex, cellX, cellZ)
        endIn = DecodePathSurface(ReadUInt16(paths, offset + 2), tileIndex, cellX, cellZ)
        offset = offset + 4
    end
    local samples = SURFACE.SAMPLES_PER_CELL
    local unitsPerSample, step = SURFACE.PATH_UNITS_PER_SAMPLE, SURFACE.STEP -- Function locals for the per-point reads.
    local points = {} --- @type LibNavMesh.RoutePoint[]
    local mouth ---@type LibNavMesh.RoutePoint?
    for number = 1, header do
        local x, z = ReadUInt16(paths, offset), ReadUInt16(paths, offset + 2)
        offset = offset + 4
        local isMouth = x >= flag
        if isMouth then
            x = x - flag
        end
        local inSurface, outSurface = 0, 0
        if z >= flag then
            z = z - flag
            inSurface = DecodePathSurface(ReadUInt16(paths, offset), tileIndex, cellX, cellZ)
            outSurface = DecodePathSurface(ReadUInt16(paths, offset + 2), tileIndex, cellX, cellZ)
            offset = offset + 4
        end
        -- The same expression as a sample's center, so a position on the sample grid comes out the same.
        local point = {
            worldX = tile.originZ + (cellZ * samples + z / unitsPerSample) * step,
            worldY = tile.originX + (cellX * samples + x / unitsPerSample) * step,
            inSurface = inSurface,
            outSurface = outSurface,
        }
        -- A link crossed inside the path lies on both its surfaces; a slide's two ends do not.
        if inSurface ~= outSurface and not isMouth and not mouth then
            point.otherInSurface, point.otherOutSurface = outSurface, inSurface
        end
        if mouth then
            mouth.slideTo = point
        end
        mouth = isMouth and point or nil
        points[number] = point
    end
    return { startOut = startOut, endIn = endIn, points = points }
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

--- A convex place that blocks every segment through it: nothing there can be walked on, and its cells have no layer pieces.
--- @class LibNavMesh.BlockedPlace
--- @field lowX number Lower bound on the vertical-on-map axis.
--- @field highX number Upper bound on that axis.
--- @field lowY number Lower bound on the horizontal-on-map axis.
--- @field highY number Upper bound on that axis.
--- @field shape integer Part of its cell the place is also bounded to, an index in SURFACE.SHAPE_BOUNDS, or 0.
--- @field centerX number Center of the shape's cell on the vertical-on-map axis.
--- @field centerY number Center on the horizontal-on-map axis.

--- Remember a blocked place, in place of the oldest one.
--- @param context LibNavMesh.SearchContext Query state.
--- @param tile LibNavMesh.CompiledTile Tile of the place.
--- @param x0 integer Lower bound along grid X, in samples from the tile's corner.
--- @param x1 integer Upper bound along grid X.
--- @param z0 integer Lower bound along grid Z.
--- @param z1 integer Upper bound along grid Z.
--- @param shape integer Part of its cell the place is also bounded to, an index in SURFACE.SHAPE_BOUNDS, or 0.
function Surface.RememberBlocked(context, tile, x0, x1, z0, z1, shape)
    local places = context.blockedPlaces
    if not places then
        places = {}
        context.blockedPlaces = places
    end
    local index = (context.blockedPlaceLast or 0) % SURFACE.BLOCKED_PLACES + 1
    context.blockedPlaceLast = index
    local step, originX, originZ = SURFACE.STEP, tile.originX, tile.originZ
    local lowX, highX, lowY, highY = originZ + z0 * step, originZ + z1 * step, originX + x0 * step, originX + x1 * step
    local centerX, centerY = (lowX + highX) / 2, (lowY + highY) / 2 -- Used only with a shape, whose bounds are its whole cell.
    local place = places[index]
    if place then
        place.lowX, place.highX, place.lowY, place.highY, place.shape, place.centerX, place.centerY = lowX, highX, lowY, highY, shape, centerX, centerY
    else
        places[index] = { lowX = lowX, highX = highX, lowY = lowY, highY = highY, shape = shape, centerX = centerX, centerY = centerY }
    end
end

--- Remember the triangle that blocked a segment, or its whole cell where no triangle can be walked on. A cell with layer pieces is
--- left out, as a segment may pass it on one of them.
--- @param context LibNavMesh.SearchContext Query state.
--- @param tile LibNavMesh.CompiledTile Tile of the cell.
--- @param cellX integer Fine cell X.
--- @param cellZ integer Fine cell Z.
--- @param triangle integer? Type of the triangle, or nil for the whole cell.
function Surface.RememberBlockedCell(context, tile, cellX, cellZ, triangle)
    local _, layerNumber = Surface.GetCellSurface(tile, cellX, cellZ)
    if layerNumber == 0 then
        local side = SURFACE.SAMPLES_PER_CELL
        Surface.RememberBlocked(context, tile, cellX * side, (cellX + 1) * side, cellZ * side, (cellZ + 1) * side, triangle and 5 + triangle or 0)
    end
end

--- Remember the blocked samples around the first one that blocked a segment in a masked cell, grown to a rectangle: along the row, then
--- by whole rows. A cell with layer pieces is left out, likewise.
--- @param context LibNavMesh.SearchContext Query state.
--- @param tile LibNavMesh.CompiledTile Tile of the cell.
--- @param cellX integer Fine cell X.
--- @param cellZ integer Fine cell Z.
--- @param maskOffset integer Zero-based byte offset of the cell's ground mask.
--- @param sampleZ integer Row of the mask that blocked the segment.
--- @param sampleX integer First sample the segment passes in that row; one from here on is blocked.
function Surface.RememberBlockedSamples(context, tile, cellX, cellZ, maskOffset, sampleZ, sampleX)
    local _, layerNumber = Surface.GetCellSurface(tile, cellX, cellZ)
    if layerNumber > 0 then
        return
    end
    local masks, bitValues, lastSample = tile.groundMasks --[[@as string]], SURFACE.MASK_BIT_VALUES, SURFACE.LAST_SAMPLE
    local low, high = byte(masks, maskOffset + sampleZ * 2 + 1, maskOffset + sampleZ * 2 + 2)
    local row = low + high * 256
    while row % bitValues[sampleX + 1] >= bitValues[sampleX] do
        sampleX = sampleX + 1
    end

    local x0, x1, z0, z1 = sampleX, sampleX, sampleZ, sampleZ
    while x1 < lastSample and row % bitValues[x1 + 2] < bitValues[x1 + 1] do
        x1 = x1 + 1
    end
    while x0 > 0 and row % bitValues[x0] < bitValues[x0 - 1] do
        x0 = x0 - 1
    end

    -- A row is blocked from x0 to x1 when its bits up to x1 are worth less than x0's.
    local above, least = bitValues[x1 + 1], bitValues[x0]
    while z1 < lastSample do
        low, high = byte(masks, maskOffset + z1 * 2 + 3, maskOffset + z1 * 2 + 4)
        if (low + high * 256) % above >= least then
            break
        end
        z1 = z1 + 1
    end
    while z0 > 0 do
        low, high = byte(masks, maskOffset + z0 * 2 - 1, maskOffset + z0 * 2)
        if (low + high * 256) % above >= least then
            break
        end
        z0 = z0 - 1
    end

    local left, top = cellX * SURFACE.SAMPLES_PER_CELL, cellZ * SURFACE.SAMPLES_PER_CELL
    Surface.RememberBlocked(context, tile, left + x0, left + x1 + 1, top + z0, top + z1 + 1, 0)
end

--- Whether a segment passes through a place that blocked an earlier one, so it need not be walked to know that it is blocked.
--- @param context LibNavMesh.SearchContext Query state.
--- @param startX number Segment start on the vertical-on-map axis.
--- @param startY number Segment start on the horizontal-on-map axis.
--- @param endX number Segment end on the vertical-on-map axis.
--- @param endY number Segment end on the horizontal-on-map axis.
--- @return boolean blocked Whether it does; false says nothing about the segment.
function Surface.IsKnownBlocked(context, startX, startY, endX, endY)
    local places = context.blockedPlaces
    if not places then
        return false
    end
    local deltaX, deltaY = endX - startX, endY - startY
    for index = 1, #places do
        local place = places[index]
        local lowX, highX, lowY, highY = place.lowX, place.highX, place.lowY, place.highY
        -- Most places lie wholly to one side of the segment's ends, so that is tested first.
        if (startX < highX or endX < highX) and (startX > lowX or endX > lowX) and (startY < highY or endY < highY) and (startY > lowY or endY > lowY) then
            local shape, centerX, centerY = place.shape, place.centerX, place.centerY
            local from, to = Surface.ClipToRegion(startX, startY, deltaX, deltaY, 0, 1, lowX, highX, lowY, highY, shape, centerX, centerY)
            -- The walk may step over a piece as short as its probe step or pass along a bound, so only a clear crossing counts.
            local clear = PATH_SMOOTH_PROBE_STEP
            local stretch = to - from
            if stretch > 0 and stretch * stretch * (deltaX * deltaX + deltaY * deltaY) > 4 * clear * clear then
                local middle = (from + to) / 2
                local worldX, worldY = startX + middle * deltaX, startY + middle * deltaY
                local inside = worldX > lowX + clear and worldX < highX - clear and worldY > lowY + clear and worldY < highY - clear
                if inside and shape > 0 then
                    local bounds = SURFACE.SHAPE_BOUNDS[shape]
                    for bound = 1, #bounds, 2 do
                        if bounds[bound] * (worldY - centerY) + bounds[bound + 1] * (worldX - centerX) <= clear / SURFACE.DIAGONAL then
                            inside = false
                        end
                    end
                end
                if inside then
                    return true
                end
            end
        end
    end
    return false
end

--- Test whether walking a straight segment stays on present terrain that is not steep.
--- The walk visits each leaf the segment crosses and splits it at the leaf's diagonals, so the cost follows the mesh resolution.
--- @param context LibNavMesh.SearchContext Query state, whose leaves cache the triangles checked.
--- @param startX number Segment start on the vertical-on-map axis.
--- @param startY number Segment start on the horizontal-on-map axis.
--- @param endX number Segment end on the vertical-on-map axis.
--- @param endY number Segment end on the horizontal-on-map axis.
--- @return boolean walkable Whether the whole segment is allowed.
--- @return number? cost Cost of walking it, in seconds, when it is allowed.
local function IsSegmentInteriorWalkable(context, startX, startY, endX, endY)
    local tiles, paces = context.tiles, context.paces
    local groupExtraBytes, groundMaskBytes, samplesPerGridStep = SURFACE.GROUP_EXTRA_BYTES, SURFACE.GROUND_MASK_BYTES, SURFACE.SAMPLES_PER_GRID_STEP
    local classStep, lastSample, bitValues = SURFACE.CELL_MAP_CLASS_STEP, SURFACE.LAST_SAMPLE, SURFACE.MASK_BIT_VALUES
    local deltaX, deltaY = endX - startX, endY - startY
    local length = sqrt(deltaX * deltaX + deltaY * deltaY)
    if length < PATH_SMOOTH_PROBE_STEP then
        return true, 0
    end
    local travel = context.travel
    local AddTravel = travel and Surface.AddTravel -- A function local for the per-cell call, read only when travel is recorded.
    local cost = 0 -- Sum of each piece's fraction of the segment * its pace.

    local probeStep = PATH_SMOOTH_PROBE_STEP / length
    local crossingTolerance = PATH_SMOOTH_CROSSING_TOLERANCE / length
    local tile --- @type LibNavMesh.CompiledTile?
    local cellMap, fineTriangles, groupExtras, extrasLength, groundMasks -- Fields of the current tile.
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
                context.blockedAt = progress
                return (1 - progress) * length < PATH_SMOOTH_EDGE_TOLERANCE, cost * length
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

            -- Rounding can leave a gap between neighboring tile grids, which only touches the seam: resume where the segment enters this grid.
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
                    return true, cost * length
                end
                progress = enter
                probe = min(1, progress + probeStep)
                worldX, worldY = startX + probe * deltaX, startY + probe * deltaY
                gridX, gridZ = (worldY - tile.originX) / TILE_GRID_STEP, (worldX - tile.originZ) / TILE_GRID_STEP
            end

            -- Rounding can put a seam point just outside the tile that owns it.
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
                context.blockedAt = progress
                return false
            end
            cellMap, fineTriangles, groupExtras, groundMasks = tile.cellMap, tile.fineTriangles, tile.groupExtras, tile.groundMasks
            extrasLength = groupExtras and #groupExtras or 0
        end

        -- The leaf containing the probe, as GetAdaptiveCell finds it; gridX and gridZ are below TILE_GRID_LAST here.
        local leafX, leafZ = (gridX - gridX % 2) / 2, (gridZ - gridZ % 2) / 2
        local size = 1
        local offset = (leafZ - leafZ % 2) * TILE_GROUPS_PER_AXIS + leafX - leafX % 2
        local low, high = byte(cellMap, offset + 1, offset + 2)
        local level = low + high * 256
        local record = level - CELL_MAP_FINE_BASE
        -- Codes of the leaf's four triangles, read as GetLeafCode does: a merged leaf has one code throughout.
        local code0, code1, code2, code3
        if record >= 0 then
            local codes = byte(fineTriangles, record * FINE_RECORD_BYTES + leafZ % 2 * 2 + leafX % 2 + 1)
            local low2, low4, low6 = codes % 4, codes % 16, codes % 64
            code0, code1, code2, code3 = low2, (low4 - low2) / 4, (low6 - low4) / 16, (codes - low6) / 64
        elseif level == CELL_MAP_EMPTY then
            context.blockedAt = progress
            -- An empty group of two by two cells.
            local groupX, groupZ, groupSide = leafX - leafX % 2, leafZ - leafZ % 2, SURFACE.SAMPLES_PER_CELL
            Surface.RememberBlocked(context, tile, groupX * groupSide, (groupX + 2) * groupSide, groupZ * groupSide, (groupZ + 2) * groupSide, 0)
            return false
        else
            size = ADAPTIVE_LEVEL_SIZES[level]
            local aligned = ADAPTIVE_LEVEL_ALIGNED[level]
            leafX, leafZ = aligned[leafX], aligned[leafZ]
            code0 = TRIANGLE_WALKABLE + (level - level % classStep) / classStep
            code1, code2, code3 = code0, code0, code0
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

        local pieceStart = progress
        for index = 1, count do
            local pieceStop = index == count and pieceEnd or index == 1 and crossingA or crossingB
            local middle = (pieceStart + pieceStop) / 2 - probe
            local fraction = pieceStop - pieceStart
            pieceStart = pieceStop
            local x, z = offsetX + middle * slopeX, offsetZ + middle * slopeZ
            -- Triangle types 0 to 3 lie toward +x, +z, -x and -z of the leaf center; a piece on a diagonal is checked against both
            -- triangles and walked at the pace of the last one, so only a piece near a diagonal tests more than one.
            local absX, absZ = x < 0 and -x or x, z < 0 and -z or z
            local code, pace
            local difference = absX - absZ
            if difference > PATH_SMOOTH_DIAGONAL_BAND then
                code = x > 0 and code0 or code2
                pace = paces[code]
            elseif difference < -PATH_SMOOTH_DIAGONAL_BAND then
                code = z > 0 and code1 or code3
                pace = paces[code]
            else
                local tieX, tieZ = absX - PATH_SMOOTH_TIE_TOLERANCE, absZ - PATH_SMOOTH_TIE_TOLERANCE
                pace = 0
                if x >= tieZ then
                    code, pace = code0, paces[code0]
                end
                if pace and z >= tieX then
                    code, pace = code1, paces[code1]
                end
                if pace and -x >= tieZ then
                    code, pace = code2, paces[code2]
                end
                if pace and -z >= tieX then
                    code, pace = code3, paces[code3]
                end
            end
            if not pace then
                context.blockedAt = progress
                if record >= 0 then
                    if not (paces[code0] or paces[code1] or paces[code2] or paces[code3]) then
                        Surface.RememberBlockedCell(context, tile, leafX, leafZ)
                    elseif difference > PATH_SMOOTH_DIAGONAL_BAND then
                        Surface.RememberBlockedCell(context, tile, leafX, leafZ, x > 0 and 0 or 2)
                    elseif difference < -PATH_SMOOTH_DIAGONAL_BAND then
                        Surface.RememberBlockedCell(context, tile, leafX, leafZ, z > 0 and 1 or 3)
                    end
                end
                return false
            end
            cost = cost + fraction * pace
            if travel then --- @cast AddTravel -nil
                AddTravel(travel, code, fraction * length)
            end
        end

        -- In a masked cell, every raster sample the piece passes through must be walkable; this inlines a walk of the cell's samples.
        if record >= 0 and record * groupExtraBytes < extrasLength then
            local extraOffset = record * groupExtraBytes + (leafZ % 2 * 2 + leafX % 2) * 2
            local maskLow, maskHigh = byte(groupExtras --[[@as string]], extraOffset + 1, extraOffset + 2)
            local from, to = progress + crossingTolerance - probe, pieceEnd - crossingTolerance - probe
            if maskLow + maskHigh > 0 and to > from then
                local maskOffset = (maskLow + maskHigh * 256 - 1) * groundMaskBytes
                local positionX, positionZ = (gridX - leafGridX) * samplesPerGridStep, (gridZ - leafGridZ) * samplesPerGridStep
                local runSlopeX, runSlopeZ = gridDeltaX * samplesPerGridStep, gridDeltaZ * samplesPerGridStep
                local x, z = positionX + from * runSlopeX, positionZ + from * runSlopeZ
                local sampleX, sampleZ = x - x % 1, z - z % 1
                sampleX = sampleX < 0 and 0 or sampleX > lastSample and lastSample or sampleX
                sampleZ = sampleZ < 0 and 0 or sampleZ > lastSample and lastSample or sampleZ
                -- Parameters of the next sample lines crossed, and the parameter between two lines.
                local nextX, stepX, spanX = huge, 0, 0
                if runSlopeX > 0 then
                    nextX, stepX, spanX = from + (sampleX + 1 - x) / runSlopeX, 1, 1 / runSlopeX
                elseif runSlopeX < 0 then
                    nextX, stepX, spanX = from + (sampleX - x) / runSlopeX, -1, -1 / runSlopeX
                end
                local nextZ, stepZ, spanZ = huge, 0, 0
                if runSlopeZ > 0 then
                    nextZ, stepZ, spanZ = from + (sampleZ + 1 - z) / runSlopeZ, 1, 1 / runSlopeZ
                elseif runSlopeZ < 0 then
                    nextZ, stepZ, spanZ = from + (sampleZ - z) / runSlopeZ, -1, -1 / runSlopeZ
                end
                -- Each row's samples are tested together, since a read and a test per sample cost several times as much.
                while true do
                    local rowLow, rowHigh = byte(groundMasks --[[@as string]], maskOffset + sampleZ * 2 + 1, maskOffset + sampleZ * 2 + 2)
                    local left, right, isLast = sampleX, sampleX, nextZ >= to
                    local rowEnd = isLast and to or nextZ
                    if nextX <= rowEnd and nextX < to then
                        local steps = (rowEnd - nextX) / spanX
                        steps = steps - steps % 1 + 1
                        sampleX, nextX = sampleX + steps * stepX, nextX + steps * spanX
                        if sampleX < 0 then
                            sampleX, isLast = 0, true
                        elseif sampleX > lastSample then
                            sampleX, isLast = lastSample, true
                        end
                        if stepX > 0 then
                            right = sampleX
                        else
                            left = sampleX
                        end
                    end

                    -- Bits left to right are all set when the bits up to right are worth at least theirs.
                    local above = bitValues[right + 1]
                    if (rowLow + rowHigh * 256) % above < above - bitValues[left] then
                        context.blockedAt = progress
                        Surface.RememberBlockedSamples(context, tile, leafX, leafZ, maskOffset, sampleZ, left)
                        return false
                    end
                    sampleZ, nextZ = sampleZ + stepZ, nextZ + spanZ
                    if isLast or sampleZ < 0 or sampleZ > lastSample then
                        break
                    end
                end
            end
        end
        progress = pieceEnd
    end
    return true, cost * length
end

--- Test whether a straight segment is walkable, treating a segment that lies on a leaf boundary as touching both sides.
--- A segment along a cell line borders the leaves on both sides of it, so it is also checked slightly to each side.
--- @param context LibNavMesh.SearchContext Query state, whose leaves cache the triangles checked.
--- @param startX number Segment start on the vertical-on-map axis.
--- @param startY number Segment start on the horizontal-on-map axis.
--- @param endX number Segment end on the vertical-on-map axis.
--- @param endY number Segment end on the horizontal-on-map axis.
--- @param knownCost number? Cost of the segment when IsSegmentInteriorWalkable already allowed it, so only its sides are checked.
--- @return boolean walkable Whether the whole segment is allowed.
--- @return number? cost Cost of walking it, in seconds, when it is allowed.
local function IsSegmentWalkable(context, startX, startY, endX, endY, knownCost)
    local walkable, cost = true, knownCost
    if not cost then
        walkable, cost = IsSegmentInteriorWalkable(context, startX, startY, endX, endY)
        if not walkable then
            return false
        end
    end

    local tile = GetTileAtWorldPosition(context.tiles, startX, startY)
    if not tile then
        return true, cost
    end
    local offset, travel = PATH_BOUNDARY_OFFSET, context.travel
    if abs(endX - startX) <= PATH_BOUNDARY_TOLERANCE then
        local half = (startX - tile.originZ) / TILE_GRID_STEP / 2
        if abs(half - floor(half + 0.5)) * 2 * TILE_GRID_STEP <= PATH_BOUNDARY_TOLERANCE then
            context.travel = nil -- The segment itself is measured; its two sides are only checked.
            walkable = IsSegmentInteriorWalkable(context, startX + offset, startY, endX + offset, endY)
                and IsSegmentInteriorWalkable(context, startX - offset, startY, endX - offset, endY)
            context.travel = travel
        end
    elseif abs(endY - startY) <= PATH_BOUNDARY_TOLERANCE then
        local half = (startY - tile.originX) / TILE_GRID_STEP / 2
        if abs(half - floor(half + 0.5)) * 2 * TILE_GRID_STEP <= PATH_BOUNDARY_TOLERANCE then
            context.travel = nil
            walkable = IsSegmentInteriorWalkable(context, startX, startY + offset, endX, endY + offset)
                and IsSegmentInteriorWalkable(context, startX, startY - offset, endX, endY - offset)
            context.travel = travel
        end
    end
    if not walkable then
        context.blockedAt = nil -- Only a line beside the segment is blocked.
    end
    return walkable, cost
end

--- Whether the ground holds a sample: its triangle is present and not steep, and its cell's mask, if it has one, holds the sample.
--- @param tile LibNavMesh.CompiledTile Compiled tile.
--- @param cellX integer Fine cell X.
--- @param cellZ integer Fine cell Z.
--- @param sample integer Sample of the cell.
--- @return boolean holds Whether a player can stand on the ground there.
function Surface.GroundHas(tile, cellX, cellZ, sample)
    -- A fine ID inside a merged leaf names no leaf, but merged leaves are walkable throughout.
    if GetLeafCode(tile, SURFACE.SAMPLE_TRIANGLE[sample] * TILE_TRIANGLES_PER_TYPE + cellZ * TILE_CELLS_PER_AXIS + cellX) == TRIANGLE_ABSENT then
        return false
    end
    local maskNumber = Surface.GetCellSurface(tile, cellX, cellZ)
    return maskNumber == 0 or Surface.MaskHas(tile.groundMasks, (maskNumber - 1) * SURFACE.GROUND_MASK_BYTES, sample)
end

--- Whether two linked nodes do not touch at a sample, although both hold floor on its two sides: the step there is too high.
--- @param tile LibNavMesh.CompiledTile Tile of the link's cell.
--- @param cell integer The link's cell, cellZ * 128 + cellX.
--- @param sample integer Sample of the cell.
--- @param side integer Direction of the neighboring sample: 1 +X, 2 +Z, 3 -X or 4 -Z.
--- @param source integer Source node.
--- @param target integer Target node, in the neighboring sample's cell.
--- @return boolean gap Whether the nodes are apart there.
function Surface.IsLinkGap(tile, cell, sample, side, source, target)
    local gaps = tile.linkGaps
    if not gaps then
        return false
    end
    local size = SURFACE.LINK_GAP_BYTES
    local low, high = 0, #gaps / size -- The first record of the cell lies in this range.
    while low < high do
        local middle = (low + high - (low + high) % 2) / 2
        local cellLow, cellHigh = byte(gaps, middle * size + 1, middle * size + 2)
        if cellLow + cellHigh * 256 < cell then
            low = middle + 1
        else
            high = middle
        end
    end
    local packed = side + target * 8
    for offset = low * size, #gaps - size, size do
        local cellLow, cellHigh, gapSample, gapSource, packedLow, packedHigh = byte(gaps, offset + 1, offset + size)
        if cellLow + cellHigh * 256 ~= cell then
            return false
        elseif gapSample == sample and gapSource == source and packedLow + packedHigh * 256 == packed then
            return true
        end
    end
    return false
end

--- Find the surface a player steps onto from one sample to the next, where that is another surface than the one they are on.
--- Two linked nodes touch wherever they hold neighboring samples, other than at the tile's link gaps.
--- @param tile LibNavMesh.CompiledTile Tile of the sample left.
--- @param cellX integer Its cell X.
--- @param cellZ integer Its cell Z.
--- @param node integer Node left: a ground triangle or a layer piece.
--- @param sample integer Sample left.
--- @param side integer Direction of the step: 1 +X, 2 +Z, 3 -X or 4 -Z.
--- @param leavesCell boolean Whether the step leaves the cell.
--- @param nextTile LibNavMesh.CompiledTile Tile of the sample entered.
--- @param nextCellX integer Its cell X.
--- @param nextCellZ integer Its cell Z.
--- @param nextSample integer Sample entered.
--- @return integer? target Node entered, or nil when the surfaces do not touch there.
function Surface.FindContact(tile, cellX, cellZ, node, sample, side, leavesCell, nextTile, nextCellX, nextCellZ, nextSample)
    local _, layerNumber = Surface.GetCellSurface(tile, cellX, cellZ)
    if layerNumber == 0 then
        return nil
    end
    local _, _, firstLink, linkCount = Surface.ReadLayerCell(tile, layerNumber)
    local layerLinks = tile.layerLinks --[[@as string]]
    local direction = leavesCell and side or 0
    for offset = firstLink * SURFACE.LAYER_LINK_BYTES, (firstLink + linkCount - 1) * SURFACE.LAYER_LINK_BYTES, SURFACE.LAYER_LINK_BYTES do
        local source, low, high = byte(layerLinks, offset + 1, offset + 3)
        local packed = low + high * 256
        if source == node and packed % 8 == direction then
            local target = (packed - direction) / 8
            local held
            if target < SURFACE.NODE_BASE then
                held = SURFACE.SAMPLE_TRIANGLE[nextSample] == target and Surface.GroundHas(nextTile, nextCellX, nextCellZ, nextSample)
            else
                local _, nextLayerNumber = Surface.GetCellSurface(nextTile, nextCellX, nextCellZ)
                held = nextLayerNumber > 0 and Surface.PieceHas(nextTile, Surface.ReadLayerCell(nextTile, nextLayerNumber) + target - SURFACE.NODE_BASE, nextSample)
            end
            if held and not Surface.IsLinkGap(tile, cellZ * TILE_CELLS_PER_AXIS + cellX, sample, side, source, target) then
                return target
            end
        end
    end
    return nil
end

--- Locate a sample counted from a tile's corner, also beyond the tile's edges.
--- @param tiles table<integer, LibNavMesh.CompiledTile> Tiles by index.
--- @param baseTileY integer The tile's Y on the world grid.
--- @param baseTileX integer The tile's X on the world grid.
--- @param sampleX integer Sample X from the tile's corner.
--- @param sampleZ integer Sample Z from the tile's corner.
--- @return LibNavMesh.CompiledTile? tile Tile holding the sample, or nil off the loaded tiles.
--- @return integer tileIndex Index of that tile.
--- @return integer cellX Cell X in that tile.
--- @return integer cellZ Cell Z in that tile.
--- @return integer sample Sample of that cell.
function Surface.LocateSample(tiles, baseTileY, baseTileX, sampleX, sampleZ)
    local tileSamples, cellSide = SURFACE.SAMPLES_PER_TILE, SURFACE.SAMPLES_PER_CELL
    local wrappedX, wrappedZ = sampleX % tileSamples, sampleZ % tileSamples
    local tileY = baseTileY - (sampleX - wrappedX) / tileSamples
    local tileX = baseTileX - (sampleZ - wrappedZ) / tileSamples
    local localX, localZ = wrappedX % cellSide, wrappedZ % cellSide
    local tileIndex = tileY * WORLD_TILES_PER_AXIS + tileX
    local onGrid = tileY >= 0 and tileY < WORLD_TILES_PER_AXIS and tileX >= 0 and tileX < WORLD_TILES_PER_AXIS
    return onGrid and tiles[tileIndex] or nil, tileIndex, (wrappedX - localX) / cellSide, (wrappedZ - localZ) / cellSide, localZ * cellSide + localX
end

--- Whether the cell at a position has layer pieces.
--- @param tiles table<integer, LibNavMesh.CompiledTile> Tiles by index.
--- @param baseTileY integer Y on the world grid of the tile the position is counted from.
--- @param baseTileX integer X on the world grid of that tile.
--- @param x number Position along X, in samples from the tile's corner.
--- @param z number Position along Z, in samples from the tile's corner.
--- @return boolean hasLayers Whether it has any.
function Surface.HasLayers(tiles, baseTileY, baseTileX, x, z)
    local tile, _, cellX, cellZ = Surface.LocateSample(tiles, baseTileY, baseTileX, x - x % 1, z - z % 1)
    if not tile then
        return false
    end
    local _, layerNumber = Surface.GetCellSurface(tile, cellX, cellZ)
    return layerNumber > 0
end

--- Find the sample at a fraction of a segment, and where the segment next crosses to another one on each axis.
--- @param progress number Fraction of the segment.
--- @param originX number Segment start along X, in samples.
--- @param originZ number Segment start along Z, in samples.
--- @param slopeX number Samples along X over the whole segment.
--- @param slopeZ number Samples along Z over the whole segment.
--- @return integer sampleX Sample X.
--- @return integer sampleZ Sample Z.
--- @return number nextX Fraction of the next crossing along X.
--- @return number nextZ Fraction of the next crossing along Z.
function Surface.SeekSample(progress, originX, originZ, slopeX, slopeZ)
    local x, z = originX + progress * slopeX, originZ + progress * slopeZ
    local sampleX, sampleZ = x - x % 1, z - z % 1
    local nextX = slopeX ~= 0 and progress + (sampleX + (slopeX > 0 and 1 or 0) - x) / slopeX or huge
    local nextZ = slopeZ ~= 0 and progress + (sampleZ + (slopeZ > 0 and 1 or 0) - z) / slopeZ or huge
    return sampleX, sampleZ, nextX, nextZ
end

--- Find the piece a layer node stands for, where it holds a sample.
--- @param tile LibNavMesh.CompiledTile Tile of the cell.
--- @param cellX integer Cell X.
--- @param cellZ integer Cell Z.
--- @param node integer Layer node of the cell.
--- @param sample integer Sample of the cell.
--- @return integer? pieceIndex Index among the tile's pieces, or nil when the cell has no such piece or it does not hold the sample.
function Surface.FindPiece(tile, cellX, cellZ, node, sample)
    local _, layerNumber = Surface.GetCellSurface(tile, cellX, cellZ)
    if layerNumber == 0 then
        return nil
    end
    local firstPiece, pieceCount = Surface.ReadLayerCell(tile, layerNumber)
    local pieceIndex = firstPiece + node - SURFACE.NODE_BASE
    return node - SURFACE.NODE_BASE < pieceCount and Surface.PieceHas(tile, pieceIndex, sample) and pieceIndex or nil
end

--- Test whether a straight segment can be walked over the ground and layer pieces, stepping from one surface to another wherever
--- linked ones touch. It stays on the ground as long as the ground allows, so a segment on the ground alone is for IsSegmentWalkable.
--- @param context LibNavMesh.SearchContext Query state.
--- @param startX number Segment start on the vertical-on-map axis.
--- @param startY number Segment start on the horizontal-on-map axis.
--- @param endX number Segment end on the vertical-on-map axis.
--- @param endY number Segment end on the horizontal-on-map axis.
--- @param startSurface integer Surface the segment starts on: 0 for the ground, else a layer piece's leaf key.
--- @param endSurface integer Surface it must end on.
--- @param otherEndSurface integer? Another surface it may end on, when the end joins two.
--- @param blockedAt number? Where the ground is known to block the segment, as a fraction of it, for a segment starting on the ground.
--- @return boolean walkable Whether the whole segment is allowed.
--- @return number? cost Cost of walking it, in seconds, when it is allowed.
function Surface.IsMixedSegmentWalkable(context, startX, startY, endX, endY, startSurface, endSurface, otherEndSurface, blockedAt)
    local tiles = context.tiles
    local deltaX, deltaY = endX - startX, endY - startY
    local length = sqrt(deltaX * deltaX + deltaY * deltaY)
    if length < PATH_SMOOTH_PROBE_STEP then
        return startSurface == endSurface or startSurface == otherEndSurface, 0
    end
    local tile, tileIndex, cellX, cellZ
    local node = nil --- @type integer? Layer piece walked on, or nil on the ground.
    if startSurface == 0 then
        tile = GetTileAtWorldPosition(tiles, startX, startY)
    else
        tileIndex, cellX, cellZ, node = Surface.DecodeLeafKey(startSurface)
        tile = tiles[tileIndex]
    end
    if not tile then
        return false
    end

    -- Samples counted from the start tile's corner, continued across its edges; neighboring tiles' rasters line up with it to
    -- within their origins' offsets from the tile grid, a few thousandths of a sample.
    local baseTileY, baseTileX = tile.tileY, tile.tileX
    local slopeX, slopeZ = deltaY / SURFACE.STEP, deltaX / SURFACE.STEP
    local originX, originZ = (startY - tile.originX) / SURFACE.STEP, (startX - tile.originZ) / SURFACE.STEP
    -- Rounding can put a link crossing on a tile seam inside the neighboring tile's raster, so the ends are skipped by the boundary tolerance.
    local first, last = PATH_BOUNDARY_TOLERANCE / length, 1 - PATH_BOUNDARY_TOLERANCE / length
    if first > last then
        first, last = 0.5, 0.5
    end
    local sampleX, sampleZ, sample
    local nextX, stepX, spanX = huge, slopeX > 0 and 1 or -1, slopeX > 0 and 1 / slopeX or slopeX < 0 and -1 / slopeX or 0
    local nextZ, stepZ, spanZ = huge, slopeZ > 0 and 1 or -1, slopeZ > 0 and 1 / slopeZ or slopeZ < 0 and -1 / slopeZ or 0

    local pieceIndex = nil --- @type integer? Piece walked on, as an index among its tile's pieces.
    local pieceCode --- @type integer Triangle code of the piece's movement.
    local travel = context.travel
    local runs, runCount = context.groundRuns, 0 -- Start and end of each run on the ground, as fractions of the segment.
    local pieceStarts, pieceStartCount = context.pieceStarts, 0 -- Where each piece walked on starts, as a fraction of the segment, and its code.

    if not runs then
        runs, pieceStarts = {}, {}
        context.groundRuns, context.pieceStarts = runs, pieceStarts
    end --- @cast pieceStarts -nil

    -- Function locals for what the walk reads per sample, cell or piece, saving a table read each; the main chunk has no locals to spare.
    local LocateSample, FindContact, FindPiece, GetPiece = Surface.LocateSample, Surface.FindContact, Surface.FindPiece, Surface.GetPiece
    local lookAhead, sampleTriangle, nodeBase = SURFACE.GROUND_LOOK_AHEAD, SURFACE.SAMPLE_TRIANGLE, SURFACE.NODE_BASE

    -- State of the cell walked through, read when the walk enters it rather than at every sample.
    local cellSide, lastSample, sampleSteps, bitValues = SURFACE.SAMPLES_PER_CELL, SURFACE.LAST_SAMPLE, SURFACE.SAMPLE_TRIANGLE_STEP, SURFACE.MASK_BIT_VALUES
    local extraBytes, groundMaskBytes = SURFACE.GROUP_EXTRA_BYTES, SURFACE.GROUND_MASK_BYTES
    local sideX, sideZ = stepX > 0 and 1 or 3, stepZ > 0 and 2 or 4
    local localX, localZ -- The sample's coordinates within its cell.
    local codes = nil --- @type integer? Ground triangle codes of the cell as a fine record byte, 255 merged or 0 empty; nil until read.
    local groundMask, groundMasks = false, nil --- @type integer|false, string? Byte offset of the cell's ground mask, or false without one, and the tile's masks.
    local pieceMask, layerMasks = false, nil --- @type integer|false|nil, string? Byte offset of the walked piece's mask, or false when it fills its cell, and the tile's masks.

    local groundStart = not node and 0 or nil --- @type number?
    local lastRunCost = nil --- @type number? Cost of the last run on the ground, when it was walked to the segment's end.
    if node then
        local pieceCellX, pieceCellZ, pieceTile = cellX, cellZ, tileIndex
        sampleX, sampleZ, nextX, nextZ = Surface.SeekSample(first, originX, originZ, slopeX, slopeZ)
        tile, tileIndex, cellX, cellZ, sample = LocateSample(tiles, baseTileY, baseTileX, sampleX, sampleZ)
        if not tile or cellX ~= pieceCellX or cellZ ~= pieceCellZ or tileIndex ~= pieceTile then
            return false
        end
        pieceIndex = FindPiece(tile, cellX, cellZ, node, sample)
        if not pieceIndex then
            return false
        end
        localX = sample % cellSide
        localZ = (sample - localX) / cellSide
        pieceMask, pieceCode = GetPiece(tile, pieceIndex)
        pieceMask, layerMasks = pieceMask or false, tile.layerMasks
        pieceStarts[1], pieceStarts[2], pieceStartCount = 0, pieceCode, 2
    end
    while true do
        if groundStart then
            -- Follow the ground to where it ends, then sample by sample from a little before, to see whether a piece goes on there.
            local reached, reachedCost = false, nil
            if blockedAt then
                context.blockedAt, blockedAt = blockedAt, nil
            else
                context.travel = nil
                reached, reachedCost = IsSegmentInteriorWalkable(context, startX + groundStart * deltaX, startY + groundStart * deltaY, endX, endY)
                context.travel = travel
            end
            if reached then
                runs[runCount + 1], runs[runCount + 2], runCount = groundStart, 1, runCount + 2
                lastRunCost = reachedCost
                break
            end
            -- Only a cell with layers has links, so the ground must end in one or right after one.
            local blocked = groundStart + context.blockedAt * (1 - groundStart)
            local from = blocked - SURFACE.GROUND_LOOK_BACK * SURFACE.STEP / length
            if not Surface.HasLayers(tiles, baseTileY, baseTileX, originX + from * slopeX, originZ + from * slopeZ)
                and not Surface.HasLayers(tiles, baseTileY, baseTileX, originX + blocked * slopeX + (slopeX * SURFACE.STEP / length) / 2,
                    originZ + blocked * slopeZ + (slopeZ * SURFACE.STEP / length) / 2) then
                return false
            end
            local earliest = groundStart > first and groundStart + PATH_SMOOTH_PROBE_STEP / length or first
            sampleX, sampleZ, nextX, nextZ = Surface.SeekSample(from > earliest and from or earliest, originX, originZ, slopeX, slopeZ)
            tile, tileIndex, cellX, cellZ, sample = LocateSample(tiles, baseTileY, baseTileX, sampleX, sampleZ)
            if not tile or not Surface.GroundHas(tile, cellX, cellZ, sample) then
                return false
            end
            localX = sample % cellSide
            localZ = (sample - localX) / cellSide
            codes = nil
        end

        -- Step sample by sample; only a step out of the cell locates the next sample from scratch.
        local steps, switched = 0, false
        while nextX < last or nextZ < last do
            local progress, side, leavesCell
            local fromTile, fromCellX, fromCellZ, fromSample = tile, cellX, cellZ, sample
            if nextX <= nextZ then
                progress, sampleX, nextX, localX = nextX, sampleX + stepX, nextX + spanX, localX + stepX
                side, leavesCell = sideX, localX < 0 or localX > lastSample
            else
                progress, sampleZ, nextZ, localZ = nextZ, sampleZ + stepZ, nextZ + spanZ, localZ + stepZ
                side, leavesCell = sideZ, localZ < 0 or localZ > lastSample
            end
            if leavesCell then
                tile, tileIndex, cellX, cellZ, sample = LocateSample(tiles, baseTileY, baseTileX, sampleX, sampleZ)
                if not tile then
                    return false
                end
                localX = sample % cellSide
                localZ = (sample - localX) / cellSide
                codes = nil
            else
                sample = localZ * cellSide + localX
            end
            if groundStart then
                steps = steps + 1
                -- Whether the ground holds the sample, as Surface.GroundHas tells, from the cell's state.
                if not codes then
                    local oddX, oddZ = cellX % 2, cellZ % 2
                    local offset = (cellZ - oddZ) * TILE_GROUPS_PER_AXIS + cellX - oddX
                    local low, high = byte(tile.cellMap, offset + 1, offset + 2)
                    local value = low + high * 256
                    groundMask = false
                    if value >= CELL_MAP_FINE_BASE then
                        local record = value - CELL_MAP_FINE_BASE
                        codes = byte(tile.fineTriangles, record * FINE_RECORD_BYTES + oddZ * 2 + oddX + 1)
                        local groupExtras = tile.groupExtras
                        if groupExtras and record * extraBytes < #groupExtras then
                            offset = record * extraBytes + (oddZ * 2 + oddX) * 2
                            local maskLow, maskHigh = byte(groupExtras, offset + 1, offset + 2)
                            if maskLow + maskHigh > 0 then
                                groundMask, groundMasks = (maskLow + maskHigh * 256 - 1) * groundMaskBytes, tile.groundMasks
                            end
                        end
                    else
                        codes = value == CELL_MAP_EMPTY and 0 or 255
                    end
                end
                local step = sampleSteps[sample]
                local holds = codes % (step * 4) >= step
                if holds and groundMask then
                    local bit = bitValues[localX % 8]
                    local value = byte(groundMasks --[[@as string]], groundMask + localZ * 2 + (localX - localX % 8) / 8 + 1)
                    holds = value % (bit + bit) >= bit
                end
                if not holds then
                    node = FindContact(fromTile, fromCellX, fromCellZ, sampleTriangle[fromSample], fromSample, side, leavesCell,
                        tile, cellX, cellZ, sample)
                    pieceIndex = node and FindPiece(tile, cellX, cellZ, node, sample)
                    if not pieceIndex then
                        return false
                    end
                    pieceMask, pieceCode = GetPiece(tile, pieceIndex)
                    pieceMask, layerMasks = pieceMask or false, tile.layerMasks
                    pieceStarts[pieceStartCount + 1], pieceStarts[pieceStartCount + 2], pieceStartCount = progress, pieceCode, pieceStartCount + 2
                    runs[runCount + 1], runs[runCount + 2], runCount = groundStart, progress, runCount + 2
                    groundStart = nil
                elseif steps > lookAhead then
                    return false
                end
            else
                -- Whether the piece walked on still holds the sample, as Surface.PieceHas tells.
                local holds = not leavesCell
                if holds and pieceMask then
                    local bit = bitValues[localX % 8]
                    local value = byte(layerMasks --[[@as string]], pieceMask + localZ * 2 + (localX - localX % 8) / 8 + 1)
                    holds = value % (bit + bit) >= bit
                end
                if not holds then
                    local target = FindContact(fromTile, fromCellX, fromCellZ, node --[[@as integer]], fromSample, side, leavesCell, tile, cellX, cellZ, sample)
                    if not target then
                        return false
                    elseif target < nodeBase then
                        node = nil
                        groundStart, switched = progress, true
                        break
                    end
                    node = target
                    pieceIndex = FindPiece(tile, cellX, cellZ, node, sample)
                    if not pieceIndex then
                        return false
                    end
                    pieceMask, pieceCode = GetPiece(tile, pieceIndex)
                    pieceMask, layerMasks = pieceMask or false, tile.layerMasks
                    pieceStarts[pieceStartCount + 1], pieceStarts[pieceStartCount + 2], pieceStartCount = progress, pieceCode, pieceStartCount + 2
                end
            end
        end
        if not switched then
            if groundStart then
                return false -- The ground is blocked, but not at a sample.
            end
            break
        end
    end

    local surface = node and Surface.GetNodeLeafKey(tileIndex, cellX, cellZ, node) or 0
    if surface ~= endSurface and surface ~= otherEndSurface then
        return false
    end
    -- Each run on the ground is checked as any segment on it; between them, each piece is costed by its movement class.
    local cost, reached, nextStart, code = 0, 0, 1, TRIANGLE_WALKABLE
    local paces = context.paces
    runs[runCount + 1], runs[runCount + 2] = 1, 1
    for index = 1, runCount + 1, 2 do
        local from, to = runs[index], runs[index + 1]
        while from > reached do
            while nextStart < pieceStartCount and pieceStarts[nextStart] <= reached do
                code, nextStart = pieceStarts[nextStart + 1], nextStart + 2
            end
            local stop = nextStart < pieceStartCount and pieceStarts[nextStart] < from and pieceStarts[nextStart] or from
            cost = cost + (stop - reached) * length * paces[code]
            if travel then
                Surface.AddTravel(travel, code, (stop - reached) * length)
            end
            reached = stop
        end
        reached = to
        -- The run that reached the end was walked to get there; walking it again is only needed to measure it.
        local knownCost = not travel and index == runCount - 1 and lastRunCost or nil
        local walkable, runCost = IsSegmentWalkable(context, startX + from * deltaX, startY + from * deltaY, startX + to * deltaX, startY + to * deltaY, knownCost)
        if not walkable then
            return false
        end
        cost = cost + runCost
    end
    return true, cost
end

--- Lengths of a finished route by movement class, as the segment walks add them.
--- @class LibNavMesh.RouteTravel
--- @field walked number Yards walked.
--- @field swum number Yards swum, deep water included.
--- @field deep number Yards of deep water since the last piece of another class.
--- @field longestDeep number Yards of the longest stretch of deep water.

--- Add a piece of a route to its measured lengths.
--- @param travel LibNavMesh.RouteTravel Lengths so far.
--- @param code integer Triangle code of the piece.
--- @param yards number Length of the piece.
function Surface.AddTravel(travel, code, yards)
    if code == SURFACE.DEEP_WATER then
        travel.deep = travel.deep + yards
        if travel.deep > travel.longestDeep then
            travel.longestDeep = travel.deep
        end
    else
        travel.deep = 0
    end

    if code == TRIANGLE_WALKABLE then
        travel.walked = travel.walked + yards
    else
        travel.swum = travel.swum + yards
    end
end

--- Return the paces of a query: its speeds where given, else the player's current speeds, else the base speeds.
--- @param options LibNavMesh.PathOptions? Options given by the caller.
--- @return number[]? paces Cost in seconds per yard by triangle code, with the penalties on water; nil when a given value is invalid.
--- @return number? swimPace Seconds per yard swum, without the penalties.
function Surface.GetPaces(options)
    local _, runSpeed, swimSpeed
    if GetUnitSpeed then
        _, runSpeed, _, swimSpeed = GetUnitSpeed("player")
    end
    local ground = IsFiniteNumber(runSpeed) and runSpeed > 0 and runSpeed or TRAVEL.GROUND_SPEED
    local swim = IsFiniteNumber(swimSpeed) and swimSpeed > 0 and swimSpeed or TRAVEL.SWIM_SPEED
    local penalty = TRAVEL.DEEP_WATER_PENALTY

    if options then
        ground, swim, penalty = options.groundSpeed or ground, options.swimSpeed or swim, options.deepWaterPenalty or penalty
        if not IsFiniteNumber(ground) or ground <= 0 or not IsFiniteNumber(swim) or swim <= 0 or not IsFiniteNumber(penalty) or penalty < 1 then
            return nil
        end
    end
    local swimPace = TRAVEL.SWIM_PENALTY / swim
    return { 1 / ground, swimPace, penalty * swimPace }, 1 / swim
end

--- Return the fall limit of a query and the fall tier of the cluster graph edges it may take.
--- @param options LibNavMesh.PathOptions? Options given by the caller.
--- @return number? maxFallHeight Yards below which a fall is allowed, or nil when the given value is invalid.
--- @return integer fallTier Index in SLIDE.FALL_TIERS of the highest limit not above it.
function Surface.GetFallLimit(options)
    local maxFallHeight = options and options.maxFallHeight or SLIDE.DEFAULT_MAX_FALL
    if not IsFiniteNumber(maxFallHeight) or maxFallHeight < SLIDE.FALL_TIERS[0] then
        return nil, 0
    end
    local fallTier = 0
    while fallTier < SLIDE.LAST_TIER and maxFallHeight >= SLIDE.FALL_TIERS[fallTier + 1] do
        fallTier = fallTier + 1
    end
    return maxFallHeight, fallTier
end

--- A route point while the route is assembled, with the surfaces walked into and out of it.
--- @class LibNavMesh.RoutePoint
--- @field worldX number Position on the vertical-on-map axis.
--- @field worldY number Position on the horizontal-on-map axis.
--- @field inSurface integer Surface walked into the point: 0 for the ground, else the layer piece's leaf key.
--- @field outSurface integer Surface walked out of the point.
--- @field otherInSurface integer? At a link, the surface that is not inSurface; a segment may reach the point on either.
--- @field otherOutSurface integer? At a link, the surface that is not outSurface; a segment may leave the point on either.
--- @field slideTo LibNavMesh.RoutePoint? At the mouth of a slide, the point it lands on.

--- Test whether a straight segment between two route points can be walked, on the ground, on layer pieces or from one to another.
--- The segment of a slide, from its mouth to its landing, is allowed too.
--- @param context LibNavMesh.SearchContext Query state.
--- @param from LibNavMesh.RoutePoint Segment start.
--- @param to LibNavMesh.RoutePoint Segment end.
--- @return boolean walkable Whether the whole segment is allowed.
--- @return number? cost Cost of walking it, in seconds, when it is allowed.
function Surface.IsRouteSegmentWalkable(context, from, to)
    if from.slideTo == to then
        local deltaX, deltaY = to.worldX - from.worldX, to.worldY - from.worldY
        local length = sqrt(deltaX * deltaX + deltaY * deltaY)
        if context.travel then
            Surface.AddTravel(context.travel, TRIANGLE_WALKABLE, length)
        end
        return true, length * context.paces[TRIANGLE_WALKABLE]
    end
    -- A segment walkable once is walkable again at the same cost; a measuring walk must walk it all the same.
    local travel = context.travel
    if not travel then
        local segmentEnds = context.segmentEnds
        if not segmentEnds then
            segmentEnds = {}
            context.segmentEnds, context.segmentCosts = segmentEnds, {}
        end
        if segmentEnds[from] == to then
            return true, context.segmentCosts[from]
        end
    end
    local fromX, fromY, toX, toY = from.worldX, from.worldY, to.worldX, to.worldY
    -- Neighboring segments are often blocked by the same thing, so half of the blocked ones are rejected here without a walk.
    if not travel and Surface.IsKnownBlocked(context, fromX, fromY, toX, toY) then
        return false
    end
    local startSurface, endSurface = from.outSurface, to.inSurface
    local otherStart, otherEnd = from.otherOutSurface, to.otherInSurface
    -- A test that fails may have measured part of the segment, so the lengths measured before it are put back.
    local walked, swum, deep, longestDeep
    if travel then
        walked, swum, deep, longestDeep = travel.walked, travel.swum, travel.deep, travel.longestDeep
    end
    local walkable, cost = false, nil
    local blockedAt ---@type number?
    if (startSurface == 0 or otherStart == 0) and (endSurface == 0 or otherEnd == 0) then
        walkable, cost = IsSegmentWalkable(context, fromX, fromY, toX, toY)
        blockedAt = not walkable and context.blockedAt or nil
    end
    -- A link point lies on both its surfaces, and the route may touch it without crossing, so the one it was reached on does not bind.
    if not walkable then
        if travel then
            travel.walked, travel.swum, travel.deep, travel.longestDeep = walked, swum, deep, longestDeep
        end
        walkable, cost = Surface.IsMixedSegmentWalkable(context, fromX, fromY, toX, toY, startSurface, endSurface, otherEnd, startSurface == 0 and blockedAt or nil)
        if not walkable and otherStart then
            if travel then
                travel.walked, travel.swum, travel.deep, travel.longestDeep = walked, swum, deep, longestDeep
            end
            walkable, cost = Surface.IsMixedSegmentWalkable(context, fromX, fromY, toX, toY, otherStart, endSurface, otherEnd, otherStart == 0 and blockedAt or nil)
        end
    end
    if walkable and not travel then
        context.segmentEnds[from], context.segmentCosts[from] = to, cost
    end
    return walkable, cost
end

--- Return where a route passes a search node, and whether it lies on the ground. For a slide, that is its landing.
--- @param context LibNavMesh.SearchContext Query state.
--- @param node integer Registered portal key or endpoint pseudo-node key.
--- @return number worldX Position on the vertical-on-map axis.
--- @return number worldY Position on the horizontal-on-map axis.
--- @return boolean ground Whether the ground holds the position on both sides.
function Surface.GetNodePoint(context, node)
    local endpoint = context.endpoints[node]
    if endpoint then
        return endpoint.worldX, endpoint.worldY, endpoint.leafKey < SURFACE.PIECE_LEAF_BASE
    elseif node >= SURFACE.LINK_PORTAL_BASE then
        return context.portalX[node], context.portalY[node], node >= SLIDE.PORTAL_BASE
    end
    local worldX, worldY = Surface.GetPortalCrossing(context, node)
    return worldX, worldY, true
end

--- Return the two leaves a search node joins, with the samples next to its crossing. For a slide, those are its ends.
--- @param context LibNavMesh.SearchContext Query state.
--- @param node integer Registered portal key or endpoint pseudo-node key.
--- @return integer leafA First leaf.
--- @return integer? sampleA Sample of the first leaf's cell at the crossing, when known.
--- @return integer? leafB Second leaf, or nil for an endpoint.
--- @return integer? sampleB Sample of the second leaf's cell at the crossing, when known.
function Surface.GetNodeLeaves(context, node)
    local endpoint = context.endpoints[node]
    if endpoint then
        return endpoint.leafKey, nil, nil, nil
    elseif node >= SLIDE.PORTAL_BASE then
        local _, mouthX, mouthZ, landingX, landingZ = Surface.ReadSlide(context.tiles, node)
        local side = SURFACE.SAMPLES_PER_CELL
        return context.portalA[node], mouthZ % side * side + mouthX % side, context.portalB[node] / PORTAL_SIDE_SLOTS, landingZ % side * side + landingX % side
    end
    local _, _, sampleA, sampleB = Surface.GetPortalCrossing(context, node)
    local other = context.portalB[node]
    local leafB = (other - other % PORTAL_SIDE_SLOTS) / PORTAL_SIDE_SLOTS
    if node >= SURFACE.LINK_PORTAL_BASE then
        return context.portalA[node], sampleA, leafB, sampleB
    end
    local side = node % PORTAL_SIDE_SLOTS
    return (node - side) / PORTAL_SIDE_SLOTS, sampleA, leafB, sampleB
end

--- Return the other surface a route point at a search node lies on: at a link or a slide that joins a layer piece, the one of the
--- node's two surfaces that is not the given one, as Surface.BuildRoute sets it.
--- @param context LibNavMesh.SearchContext Query state.
--- @param node integer Registered portal key.
--- @param surface integer Surface the route reaches or leaves the point on.
--- @return integer? other The other surface, or nil where the node lies on the ground alone.
function Surface.GetNodeOtherSurface(context, node, surface)
    local leafA, _, leafB = Surface.GetNodeLeaves(context, node)
    local pieceBase = SURFACE.PIECE_LEAF_BASE
    if not leafB or (leafA < pieceBase and leafB < pieceBase) then
        return nil
    end
    local surfaceA = leafA >= pieceBase and leafA or 0
    return surface == surfaceA and (leafB >= pieceBase and leafB or 0) or surfaceA
end

--- Turn the hops of a cluster route into search nodes. A hop between two entrances follows the path the compiler stored for it; one
--- from the origin or to the destination follows the tree of that endpoint's flood. Either walks straight on the ground instead when
--- that is allowed and no slower, and a hop without a path is searched inside its cluster.
--- @param context LibNavMesh.SearchContext Query state.
--- @param hops integer[] Nodes of the cluster route, from the origin to the destination.
--- @param hopClusters integer[] Cluster in which each hop is walked, indexed by the hop's end.
--- @param hopCosts table<integer, number> Cost from the origin to each hop, negated except the destination's.
--- @param originParent table<integer, integer> Previous node of every node the origin's flood reached.
--- @param destinationParent table<integer, integer> Next node toward the destination of every node its flood reached.
--- @return integer[]? nodes Search nodes from the origin to the destination, or nil when a hop cannot be walked inside its cluster.
--- @return table<integer, boolean> directHops Hops walked straight on the ground, by the index of their first node.
--- @return table<integer, LibNavMesh.HopPath> hopPaths Stored paths of hops, by the index of their first node.
function Surface.ExpandHops(context, hops, hopClusters, hopCosts, originParent, destinationParent)
    local nodes, directHops, hopPaths = { FIND_PATH_ORIGIN }, {}, {} --- @type integer[], table<integer, boolean>, table<integer, LibNavMesh.HopPath>
    for index = 2, #hops do
        local from, to = hops[index - 1], hops[index]
        local expansion = Surface.ExpandHop(context, from, to, hopClusters[to], hopCosts, originParent, destinationParent)
        if not expansion then
            return nil, directHops, hopPaths
        end
        if expansion == true then
            directHops[#nodes] = true
            nodes[#nodes + 1] = to
        elseif expansion.points then
            hopPaths[#nodes] = expansion --[[@as LibNavMesh.HopPath]]
            nodes[#nodes + 1] = to
        else
            for segmentIndex = 1, #expansion do
                nodes[#nodes + 1] = expansion[segmentIndex]
            end
        end
    end
    return nodes, directHops, hopPaths
end

--- Expand one hop of a cluster route, as Surface.ExpandHops describes.
--- @param context LibNavMesh.SearchContext Query state.
--- @param from integer First node of the hop.
--- @param to integer Last node of the hop.
--- @param cluster integer Cluster the hop is walked in.
--- @param hopCosts table<integer, number> Cost from the origin to each hop, negated except the destination's.
--- @param originParent table<integer, integer> Previous node of every node the origin's flood reached.
--- @param destinationParent table<integer, integer> Next node toward the destination of every node its flood reached.
--- @return (LibNavMesh.HopPath|integer[]|true)? expansion Its stored path, the nodes after its first, true for a straight hop, or nil
--- when it cannot be walked inside its cluster.
function Surface.ExpandHop(context, from, to, cluster, hopCosts, originParent, destinationParent)
    local endpoints, paces = context.endpoints, context.paces
    if not endpoints[from] then
        EnsureSearchPortal(context, from)
    end
    if not endpoints[to] then
        EnsureSearchPortal(context, to)
    end
    -- Stored positions are rounded, and the entrances' surfaces are chosen here, so the whole path is tested now, between the entrances'
    -- points with the surfaces Surface.BuildRoute gives them, and assembly takes it as it is.
    local path = not endpoints[from] and not endpoints[to] and Surface.GetHopPath(context, cluster, from, to, -hopCosts[from], -hopCosts[to]) --- @type LibNavMesh.HopPath|false|nil
    if path then
        local fromX, fromY = Surface.GetNodePoint(context, from)
        local last = { worldX = fromX, worldY = fromY, inSurface = 0, outSurface = path.startOut } --- @type LibNavMesh.RoutePoint
        last.otherOutSurface = Surface.GetNodeOtherSurface(context, from, path.startOut)
        local finish ---@type LibNavMesh.RoutePoint
        if to >= SLIDE.PORTAL_BASE then
            finish = { worldX = context.slideX[to], worldY = context.slideY[to], inSurface = 0, outSurface = 0 }
        else
            local toX, toY = Surface.GetNodePoint(context, to)
            finish = { worldX = toX, worldY = toY, inSurface = path.endIn, outSurface = 0 }
            finish.otherInSurface = Surface.GetNodeOtherSurface(context, to, path.endIn)
        end
        local points = path.points
        for index = 1, #points + 1 do
            local point = points[index] or finish
            if not Surface.IsRouteSegmentWalkable(context, last, point) then
                path = nil
                break
            end
            last = point
        end
        if path then
            return path
        end
    end

    local fromX, fromY, fromGround = Surface.GetNodePoint(context, from)
    local toX, toY, toGround = Surface.GetNodePoint(context, to)
    if fromGround and toGround and to < SLIDE.PORTAL_BASE then
        local walkable, segmentCost = IsSegmentWalkable(context, fromX, fromY, toX, toY)
        if walkable then
            local deltaX, deltaY = toX - fromX, toY - fromY
            if segmentCost <= sqrt(deltaX * deltaX + deltaY * deltaY) * context.fastestPace * (1 + TRAVEL.COST_TOLERANCE)
                or segmentCost <= abs(hopCosts[to]) - abs(hopCosts[from]) + CLUSTER_COST_SCALE * paces[3] then
                return true
            end
        end
    end

    local segment, node = {}, to
    if from == FIND_PATH_ORIGIN and to ~= FIND_PATH_DESTINATION then
        while node ~= from do
            segment[#segment + 1] = node
            node = originParent[node]
        end
    elseif to == FIND_PATH_DESTINATION and from ~= FIND_PATH_ORIGIN then
        -- The destination's flood runs backward, so its tree already leads toward the destination.
        local forward = {} --- @type integer[]
        node = destinationParent[from]
        while node do
            forward[#forward + 1] = node
            node = destinationParent[node]
        end
        return forward
    else
        local _, parent = SearchPortalGraph(context, cluster, false, from, to)
        if not parent[to] then
            return nil
        end
        while node ~= from do
            segment[#segment + 1] = node
            node = parent[node]
        end
    end
    -- Reverse into walking order.
    local count = #segment
    for index = 1, floor(count / 2) do
        segment[index], segment[count - index + 1] = segment[count - index + 1], segment[index]
    end
    return segment
end

--- Turn the search nodes of a route into route points, each with the surfaces on its two sides, and walk a hop that a straight
--- segment cannot over the samples of its leaf. A slide becomes two points, its mouth and its landing. A hop with a stored path
--- follows its points, which Surface.ExpandHop has tested.
--- @param context LibNavMesh.SearchContext Query state.
--- @param nodes integer[] Search nodes from the origin to the destination.
--- @param directHops table<integer, boolean> Hops walked straight on the ground, by the index of their first node.
--- @param hopPaths table<integer, LibNavMesh.HopPath> Stored paths of hops between two entrances, by the index of their first node.
--- @return LibNavMesh.RoutePoint[] route Route points.
function Surface.BuildRoute(context, nodes, directHops, hopPaths)
    local count = #nodes
    local points, leaves, samples = {}, {}, {}
    local mouths = {} --- @type table<integer, LibNavMesh.RoutePoint> Mouths of the slides, by node index; points holds their landings.
    for index = 1, count do
        local worldX, worldY = Surface.GetNodePoint(context, nodes[index])
        local leafA, sampleA, leafB, sampleB = Surface.GetNodeLeaves(context, nodes[index])
        points[index] = { worldX = worldX, worldY = worldY, inSurface = 0, outSurface = 0 }
        leaves[index] = { leafA, leafB }
        samples[index] = { [leafA] = sampleA }
        if leafB then
            samples[index][leafB] = sampleB
        end
        if nodes[index] >= SLIDE.PORTAL_BASE then
            mouths[index] = { worldX = context.slideX[nodes[index]], worldY = context.slideY[nodes[index]], inSurface = 0, outSurface = 0, slideTo = points[index] }
        end
    end

    -- A hop crosses the leaf its two nodes share; when both share two, the one the route did not just cross. A slide is left from the
    -- leaf it lands on and reached on the one it starts on.
    local hopLeaves = {} --- @type table<integer, integer|false>
    local previous
    for index = 1, count - 1 do
        local hopLeaf = false
        local path = hopPaths[index]
        if not directHops[index] and not path then
            local here, there = leaves[index], leaves[index + 1]
            for side = mouths[index] and 2 or 1, 2 do
                local leaf = here[side]
                if leaf and (leaf == there[1] or (leaf == there[2] and not mouths[index + 1])) and (not hopLeaf or hopLeaf == previous) then
                    hopLeaf = leaf
                end
            end
        end
        hopLeaves[index] = hopLeaf
        previous = hopLeaf
        local surface = hopLeaf and hopLeaf >= SURFACE.PIECE_LEAF_BASE and hopLeaf or 0
        points[index].outSurface = path and path.startOut or surface
        points[index + 1].inSurface = path and path.endIn or surface
    end
    points[1].inSurface = points[1].outSurface
    points[count].outSurface = points[count].inSurface
    for index = 2, count - 1 do
        local leafA, leafB = leaves[index][1], leaves[index][2]
        if leafB and (leafA >= SURFACE.PIECE_LEAF_BASE or leafB >= SURFACE.PIECE_LEAF_BASE) then
            local point = points[index]
            local surfaceA, surfaceB = leafA >= SURFACE.PIECE_LEAF_BASE and leafA or 0, leafB >= SURFACE.PIECE_LEAF_BASE and leafB or 0
            point.otherInSurface = point.inSurface == surfaceA and surfaceB or surfaceA
            point.otherOutSurface = point.outSurface == surfaceA and surfaceB or surfaceA
        end
    end

    local route = { points[1] }
    for index = 1, count - 1 do
        local from, to = points[index], mouths[index + 1] or points[index + 1]
        local hopLeaf, path = hopLeaves[index], hopPaths[index]
        if path then
            local pathPoints = path.points
            for pathIndex = 1, #pathPoints do
                route[#route + 1] = pathPoints[pathIndex]
            end
        elseif hopLeaf and not Surface.IsRouteSegmentWalkable(context, from, to) then
            local walk = Surface.WalkLeaf(context, hopLeaf, from, to, samples[index][hopLeaf], samples[index + 1][hopLeaf])
            if walk then
                for walkIndex = 1, #walk do
                    route[#route + 1] = walk[walkIndex]
                end
            end
        end
        route[#route + 1] = to
        if to.slideTo then
            route[#route + 1] = to.slideTo
        end
    end
    return route
end

--- Drop waypoints that a straight, walkable segment makes unnecessary, unless the segment is slower, such as one through water.
--- @param path LibNavMesh.RoutePoint[] Route points.
--- @param context LibNavMesh.SearchContext Query state, for walkability tests and yielding.
--- @param exhaustive boolean? Whether to try every waypoint up to the look-ahead, since reachability is not monotonic along a route.
--- @return LibNavMesh.RoutePoint[] smoothed Route with redundant points removed.
local function SmoothPass(path, context, exhaustive)
    local count = #path
    local goal = path[count]
    local tests = 0
    local costTolerance, fastestPace = 1 + TRAVEL.COST_TOLERANCE, context.fastestPace
    local costs, costCount = { 0 }, 1 -- Cost of the path up to each waypoint, as far as a test has needed it.

    -- Return the cost of following the path between two of its waypoints.
    local function GetPathCost(from, to)
        while costCount < to do
            local _, cost = Surface.IsRouteSegmentWalkable(context, path[costCount], path[costCount + 1])
            costCount = costCount + 1
            costs[costCount] = costs[costCount - 1] + (cost or 0)
        end
        return costs[to] - costs[from]
    end

    -- Return whether a straight segment can replace the path between two of its waypoints.
    local function IsWalkable(from, to)
        tests = tests + 1
        if context.sliced and tests % PATH_SMOOTH_YIELD_INTERVAL == 0 then
            if context.reportProgress then
                coyield(context.expanded, sqrt((goal.worldX - path[from].worldX) ^ 2 + (goal.worldY - path[from].worldY) ^ 2))
            else
                coyield()
            end
        end
        local walkable, cost = Surface.IsRouteSegmentWalkable(context, path[from], path[to])
        if not walkable then
            return false
        end
        -- Nothing beats a straight line at the fastest pace, so only a slower segment is compared with the path it would replace.
        local deltaX, deltaY = path[to].worldX - path[from].worldX, path[to].worldY - path[from].worldY
        return cost <= sqrt(deltaX * deltaX + deltaY * deltaY) * fastestPace * costTolerance or cost <= GetPathCost(from, to) * costTolerance
    end

    local smoothed = { path[1] }
    local index = 1
    while index < count do
        local reachable = index + 1
        if exhaustive then
            -- Reachability is not monotonic along the route, so look back from a farther waypoint.
            for candidate = min(count, index + PATH_SMOOTH_LOOK_AHEAD), index + 2, -1 do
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

--- Let a sliced search yield now and then while it tests segments of its route.
--- @param context LibNavMesh.SearchContext Query state.
--- @param worldX number Place worked on, on the vertical-on-map axis.
--- @param worldY number Place worked on, on the horizontal-on-map axis.
function Surface.YieldWhilePulling(context, worldX, worldY)
    context.pullTests = (context.pullTests or 0) + 1
    if context.sliced and context.pullTests % PATH_SMOOTH_YIELD_INTERVAL == 0 then
        if context.reportProgress then
            local destination = context.destination
            coyield(context.expanded, sqrt((destination.worldX - worldX) ^ 2 + (destination.worldY - worldY) ^ 2))
        else
            coyield()
        end
    end
end

--- Whether two waypoints are as good as in the same place.
--- @param a LibNavMesh.RoutePoint? A waypoint, if any.
--- @param b LibNavMesh.RoutePoint Another.
--- @return boolean near Whether they are.
function Surface.IsNear(a, b)
    if not a or a == b then
        return a ~= nil
    end
    local deltaX, deltaY = a.worldX - b.worldX, a.worldY - b.worldY
    return deltaX * deltaX + deltaY * deltaY < PATH_PULL.TOLERANCE * PATH_PULL.TOLERANCE
end

--- List the corners a route could have at a position, one on each surface that holds it. The route points already in the list are
--- reused, so a caller that keeps a corner passes a new list.
--- @param context LibNavMesh.SearchContext Query state.
--- @param worldX number Position on the vertical-on-map axis.
--- @param worldY number Position on the horizontal-on-map axis.
--- @param corners LibNavMesh.RoutePoint[] List to fill from its start; entries past the count are left over from before.
--- @return integer count Number of corners; none where nothing can be walked on.
function Surface.ListCorners(context, worldX, worldY, corners)
    local baseTile = GetTileAtWorldPosition(context.tiles, worldX, worldY)
    if not baseTile then
        return 0
    end
    local x, z = (worldY - baseTile.originX) / SURFACE.STEP, (worldX - baseTile.originZ) / SURFACE.STEP
    local tile, tileIndex, cellX, cellZ, sample = Surface.LocateSample(context.tiles, baseTile.tileY, baseTile.tileX, x - x % 1, z - z % 1)
    if not tile then
        return 0
    end
    local count = 0
    if Surface.GroundHas(tile, cellX, cellZ, sample) then
        count = 1
        local corner = corners[1]
        if corner then
            corner.worldX, corner.worldY, corner.inSurface, corner.outSurface = worldX, worldY, 0, 0
        else
            corners[1] = { worldX = worldX, worldY = worldY, inSurface = 0, outSurface = 0 }
        end
    end
    local _, layerNumber = Surface.GetCellSurface(tile, cellX, cellZ)
    if layerNumber > 0 then
        local firstPiece, pieceCount = Surface.ReadLayerCell(tile, layerNumber)
        for piece = 0, pieceCount - 1 do
            if Surface.PieceHas(tile, firstPiece + piece, sample) then
                local surface = Surface.GetNodeLeafKey(tileIndex, cellX, cellZ, SURFACE.NODE_BASE + piece)
                count = count + 1
                local corner = corners[count]
                if corner then
                    corner.worldX, corner.worldY, corner.inSurface, corner.outSurface = worldX, worldY, surface, surface
                else
                    corners[count] = { worldX = worldX, worldY = worldY, inSurface = surface, outSurface = surface }
                end
            end
        end
    end
    return count
end

--- Find the fastest corner at a position between two waypoints.
--- @param context LibNavMesh.SearchContext Query state.
--- @param from LibNavMesh.RoutePoint Waypoint before the corner.
--- @param to LibNavMesh.RoutePoint Waypoint after the corner.
--- @param worldX number Position on the vertical-on-map axis.
--- @param worldY number Position on the horizontal-on-map axis.
--- @param limit number Cost the two legs together must stay under, in seconds.
--- @return LibNavMesh.RoutePoint? corner The corner, or nil when no surface there allows both legs under the limit.
--- @return number cost Cost of the two legs, or the limit.
function Surface.TryCorner(context, from, to, worldX, worldY, limit)
    local corner, best = nil, limit
    local corners = {} -- New, as the corner returned joins the route.
    for index = 1, Surface.ListCorners(context, worldX, worldY, corners) do
        local walkable, cost = Surface.IsRouteSegmentWalkable(context, from, corners[index])
        if walkable and cost < best then
            local onward, onwardCost = Surface.IsRouteSegmentWalkable(context, corners[index], to)
            if onward and cost + onwardCost < best then
                corner, best = corners[index], cost + onwardCost
            end
        end
    end
    return corner, best
end

--- Pull a corner of a route along one of its legs, as far as both legs stay walkable and get faster.
--- @param context LibNavMesh.SearchContext Query state.
--- @param from LibNavMesh.RoutePoint Waypoint before the corner.
--- @param corner LibNavMesh.RoutePoint The corner.
--- @param to LibNavMesh.RoutePoint Waypoint after the corner.
--- @param forward boolean Whether it is pulled along the leg after it, not the one before it.
--- @param cost number Cost of the two legs, in seconds.
--- @param near boolean Whether the corner was pulled before, so its place is likely near.
--- @param exact boolean? Whether to check both legs at every place tried, not only the one that is not part of a leg walked before.
--- @return LibNavMesh.RoutePoint corner The corner in its new place, or the same one.
--- @return number cost Cost of its two legs.
function Surface.PullCorner(context, from, corner, to, forward, cost, near, exact)
    local startX, startY = corner.worldX, corner.worldY
    local toward, anchor = forward and to or from, forward and from or to
    local deltaX, deltaY = toward.worldX - startX, toward.worldY - startY
    local length = sqrt(deltaX * deltaX + deltaY * deltaY)
    local pulled, pulledCost = corner, cost
    local low, high = 0, length -- Yards along the leg: the farthest place that works, and one that does not.
    local step = near and PATH_PULL.NEAR_STEP or huge
    -- What matters is how far the corner is off sideways from its other leg, so a gentle turn needs less precision along this one.
    local otherX, otherY = anchor.worldX - startX, anchor.worldY - startY
    local sine = (deltaX * otherY - deltaY * otherX) / (length * sqrt(otherX * otherX + otherY * otherY))
    local tolerance = PATH_PULL.TOLERANCE / (sine < 0 and -sine or sine)
    local corners = context.pullCorners or {} -- Reused across places tried, as probes allocated most of what pulling tight did.
    context.pullCorners = corners
    while high - low > tolerance do
        local distance = low + step
        if distance >= high then
            distance = (low + high) / 2
        end
        local worldX, worldY = startX + deltaX * distance / length, startY + deltaY * distance / length
        Surface.YieldWhilePulling(context, corner.worldX, corner.worldY)
        local works = false
        if exact then
            local moved, movedCost = Surface.TryCorner(context, from, to, worldX, worldY, pulledCost)
            if moved then
                pulled, pulledCost, works = moved, movedCost, true
            end
        else
            -- What blocks the new line is mostly near the corner, so walk it from there. A reused corner moves, so the segment cache
            -- must forget it.
            for index = 1, Surface.ListCorners(context, worldX, worldY, corners) do
                if not works then
                    works = Surface.IsRouteSegmentWalkable(context, corners[index], anchor)
                    context.segmentEnds[corners[index]] = nil
                end
            end
        end
        if works then
            low, step = distance, step * 2
        else
            high, step = distance, huge
        end
    end
    if exact or low == 0 then
        return pulled, pulledCost
    end
    local moved, movedCost = Surface.TryCorner(context, from, to, startX + deltaX * low / length, startY + deltaY * low / length, cost)
    if moved then
        return moved, movedCost
    end
    return Surface.PullCorner(context, from, corner, to, forward, cost, near, true)
end

--- Cut a corner of a route: two corners as far along its legs as a straight walk between them allows. One corner cannot follow an
--- obstacle that has several.
--- @param context LibNavMesh.SearchContext Query state.
--- @param from LibNavMesh.RoutePoint Waypoint before the corner.
--- @param corner LibNavMesh.RoutePoint The corner.
--- @param to LibNavMesh.RoutePoint Waypoint after the corner.
--- @param cost number Cost of its two legs, in seconds.
--- @return LibNavMesh.RoutePoint? first First new corner, or nil when a cut saves too little.
--- @return LibNavMesh.RoutePoint? second Second new corner.
function Surface.SplitCorner(context, from, corner, to, cost)
    local x, y = corner.worldX, corner.worldY
    local inX, inY, outX, outY = from.worldX - x, from.worldY - y, to.worldX - x, to.worldY - y
    local inLength, outLength = sqrt(inX * inX + inY * inY), sqrt(outX * outX + outY * outY)
    -- The corners tried are reused across places, as most cuts are not kept; the best is copied out when found.
    local befores, afters = context.splitBefores or {}, context.splitAfters or {}
    context.splitBefores, context.splitAfters = befores, afters
    local firstX, firstY, firstSurface, secondX, secondY, secondSurface, costCut
    local low, high = 0, inLength < outLength and inLength or outLength
    while high - low > PATH_PULL.SPLIT_TOLERANCE do
        local distance = (low + high) / 2
        Surface.YieldWhilePulling(context, corner.worldX, corner.worldY)
        local beforeCount = Surface.ListCorners(context, x + inX * distance / inLength, y + inY * distance / inLength, befores)
        local afterCount = Surface.ListCorners(context, x + outX * distance / outLength, y + outY * distance / outLength, afters)
        local works = false
        for beforeIndex = 1, beforeCount do
            local before = befores[beforeIndex]
            for afterIndex = 1, afterCount do
                if not works then
                    local after = afters[afterIndex]
                    local walkable, cutCost = Surface.IsRouteSegmentWalkable(context, before, after)
                    context.segmentEnds[before] = nil -- The reused corner moves, so the segment cache must forget it.
                    if walkable then
                        firstX, firstY, firstSurface, secondX, secondY, secondSurface = before.worldX, before.worldY, before.outSurface, after.worldX,
                            after.worldY, after.inSurface
                        costCut, works = cutCost, true
                    end
                end
            end
        end
        if works then
            low = distance
        else
            high = distance
        end
    end
    if not firstX then
        return nil
    end
    local first = { worldX = firstX, worldY = firstY, inSurface = firstSurface, outSurface = firstSurface }
    local second = { worldX = secondX, worldY = secondY, inSurface = secondSurface, outSurface = secondSurface }
    local walkableIn, costIn = Surface.IsRouteSegmentWalkable(context, from, first)
    local walkableOut, costOut = Surface.IsRouteSegmentWalkable(context, second, to)
    if walkableIn and walkableOut and costIn + costCut + costOut < cost - PATH_PULL.SPLIT_GAIN then
        context.segmentEnds[first], context.segmentCosts[first] = second, costCut -- The cut was tested walkable, so the next pass need not test it again.
        return first, second
    end
    return nil
end

--- Move each corner of a route that is not settled to where the route is fastest, by trial: along one leg to the last place seen from the
--- far end of the other, then along the other leg, which leaves it at the edge of what it goes around. A corner the route no longer needs
--- is dropped, and one that still stands off is split in two.
--- @param route LibNavMesh.RoutePoint[] Route points, changed in place.
--- @param context LibNavMesh.SearchContext Query state.
--- @param settledFrom table<LibNavMesh.RoutePoint, LibNavMesh.RoutePoint> Neighbor before each corner that it was last settled with, if any.
--- @param settledTo table<LibNavMesh.RoutePoint, LibNavMesh.RoutePoint> Neighbor after it.
--- @return LibNavMesh.RoutePoint[] route The same table.
function Surface.PullCorners(route, context, settledFrom, settledTo)
    for pass = 1, PATH_PULL.MAX_PASSES do
        local changed = false
        local index = 2
        while index < #route do
            local from, corner, to = route[index - 1], route[index], route[index + 1]
            local advance = true
            if not corner.slideTo and from.slideTo ~= corner
                and not (Surface.IsNear(settledFrom[corner], from) and Surface.IsNear(settledTo[corner], to)) then
                local _, costIn = Surface.IsRouteSegmentWalkable(context, from, corner)
                local _, costOut = Surface.IsRouteSegmentWalkable(context, corner, to)
                if costIn and costOut then
                    local before = costIn + costOut
                    local direct, directCost = Surface.IsRouteSegmentWalkable(context, from, to)
                    if direct and directCost <= before * (1 + TRAVEL.COST_TOLERANCE) then
                        tremove(route, index)
                        changed, advance = true, false
                    else
                        local spanX, spanY = to.worldX - from.worldX, to.worldY - from.worldY
                        local least = sqrt(spanX * spanX + spanY * spanY) * context.fastestPace -- No corner can beat a straight line at the fastest pace.
                        local moved, cost = corner, before
                        if cost - least > PATH_PULL.LEAST_GAIN then
                            moved, cost = Surface.PullCorner(context, from, moved, to, true, cost, pass > 1)
                            moved, cost = Surface.PullCorner(context, from, moved, to, false, cost, pass > 1)
                        end
                        if before - cost > PATH_PULL.LEAST_GAIN then
                            corner, changed = moved, true
                            route[index] = moved
                        end
                        local first, second
                        if cost - least > PATH_PULL.SPLIT_GAIN then
                            first, second = Surface.SplitCorner(context, from, corner, to, cost)
                        end
                        if first then
                            route[index] = first
                            tinsert(route, index + 1, second)
                            changed = true
                        end
                        settledFrom[corner], settledTo[corner] = from, to
                    end
                end
            end
            if advance then
                index = index + 1
            end
        end
        if not changed then
            break
        end
    end
    return route
end

--- Scratch of pulling a route tight with a funnel, reused through a query.
--- @class LibNavMesh.Funnel
--- @field leftX number[] Left end of each opening on the vertical-on-map axis. Left is a quarter turn from the way ahead, from grid X (worldY) to grid Z (worldX).
--- @field leftY number[] Left end of each opening on the horizontal-on-map axis.
--- @field rightX number[] Right end of each opening, likewise.
--- @field rightY number[]
--- @field pointX number[] Points of the legs walked, where they are not a route's own.
--- @field pointY number[]
--- @field bendOpenings integer[] Opening at which each bend of the last funnel lies.
--- @field bendLefts boolean[] Whether each bend lies at its opening's left end.
--- @field corners LibNavMesh.FunnelCorner[] Corners of the last funnel.
--- @field regions table<integer, integer> Free regions of masked cells found, packed, or -1 where blocked.
--- @field rows table<integer, integer> Mask rows of the cell being read.

--- A corner of a run being straightened.
--- @class LibNavMesh.FunnelCorner
--- @field worldX number Position on the vertical-on-map axis.
--- @field worldY number Position on the horizontal-on-map axis.
--- @field holdX number The end of the opening that holds the corner; the corner keeps clear of it by PATH_PULL.INSET.
--- @field holdY number
--- @field left boolean Whether that is the opening's left end.
--- @field settled boolean Whether moving it further would save too little.
--- @field held boolean Whether moving it past what holds it was blocked, with the neighbors it has.
--- @field shot boolean Whether lines past it were tried, with the neighbors it has.
--- @field before LibNavMesh.RoutePoint|LibNavMesh.FunnelCorner|false Neighbors it was last looked at with.
--- @field after LibNavMesh.RoutePoint|LibNavMesh.FunnelCorner|false
--- @field moveX number|false Where to move it in this round, if anywhere.
--- @field moveY number|false

--- Find the tile of a position and the position in samples from its corner, kept inside the tile where rounding puts it on the edge.
--- @param context LibNavMesh.SearchContext Query state.
--- @param worldX number Position on the vertical-on-map axis.
--- @param worldY number Position on the horizontal-on-map axis.
--- @return LibNavMesh.CompiledTile? tile Its tile, or nil off the loaded tiles.
--- @return number x Samples along grid X.
--- @return number z Samples along grid Z.
function Surface.GetTileSample(context, worldX, worldY)
    local tile = GetTileAtWorldPosition(context.tiles, worldX, worldY)
    if not tile then
        return nil, 0, 0
    end
    local side = SURFACE.SAMPLES_PER_TILE
    local x, z = (worldY - tile.originX) / SURFACE.STEP, (worldX - tile.originZ) / SURFACE.STEP
    x = x < 0 and 0 or x >= side and side - PATH_SMOOTH_PROBE_STEP or x
    z = z < 0 and 0 or z >= side and side - PATH_SMOOTH_PROBE_STEP or z
    return tile, x, z
end

--- Find a convex region of ground around a position that a player crosses at one pace: a merged leaf, a fine cell or a part of one.
--- @param context LibNavMesh.SearchContext Query state, whose funnel caches the regions of masked cells.
--- @param tile LibNavMesh.CompiledTile Tile of the position.
--- @param x number Position along grid X, in samples from the tile's corner.
--- @param z number Position along grid Z, in samples from the tile's corner.
--- @param code integer? Triangle code the region must have, or nil for the one at the position.
--- @param headX number Way ahead along grid X, toward which the region is grown first.
--- @param headZ number Way ahead along grid Z.
--- @return integer? x0 Lower bound along grid X, in samples from the tile's corner; nil where the position is blocked or has another code.
--- @return integer x1 Upper bound along grid X.
--- @return integer z0 Lower bound along grid Z.
--- @return integer z1 Upper bound along grid Z.
--- @return integer code Triangle code of the region.
--- @return integer shape Part of its cell the region is also bounded to, an index in SURFACE.SHAPE_BOUNDS, or 0.
function Surface.GetFreeRegion(context, tile, x, z, code, headX, headZ)
    local cellSide = SURFACE.SAMPLES_PER_CELL
    local cellX, cellZ = (x - x % cellSide) / cellSide, (z - z % cellSide) / cellSide
    local oddX, oddZ = cellX % 2, cellZ % 2
    local offset = (cellZ - oddZ) * TILE_GROUPS_PER_AXIS + cellX - oddX
    local low, high = byte(tile.cellMap, offset + 1, offset + 2)
    local value = low + high * 256
    if value == CELL_MAP_EMPTY then
        return nil, 0, 0, 0, 0, 0
    elseif value < CELL_MAP_FINE_BASE then
        local leafCode = TRIANGLE_WALKABLE + (value - value % SURFACE.CELL_MAP_CLASS_STEP) / SURFACE.CELL_MAP_CLASS_STEP
        if code and leafCode ~= code then
            return nil, 0, 0, 0, 0, 0
        end
        local aligned, size = ADAPTIVE_LEVEL_ALIGNED[value], ADAPTIVE_LEVEL_SIZES[value] * cellSide
        local x0, z0 = aligned[cellX] * cellSide, aligned[cellZ] * cellSide
        return x0, x0 + size, z0, z0 + size, leafCode, 0
    end

    -- In a cell whose triangles differ, the region is bounded by a diagonal, or by both to the position's own triangle.
    local record = value - CELL_MAP_FINE_BASE
    local codes = byte(tile.fineTriangles, record * FINE_RECORD_BYTES + oddZ * 2 + oddX + 1)
    local low2, low4, low6 = codes % 4, codes % 16, codes % 64
    local code0, code1, code2, code3 = low2, (low4 - low2) / 4, (low6 - low4) / 16, (codes - low6) / 64
    local left, top = cellX * cellSide, cellZ * cellSide
    local localX, localZ = x - left, z - top
    local shape = 0
    if not code or code0 ~= code or code1 ~= code or code2 ~= code or code3 ~= code then
        local offsetX, offsetZ = localX - cellSide / 2, localZ - cellSide / 2
        local absX, absZ = offsetX < 0 and -offsetX or offsetX, offsetZ < 0 and -offsetZ or offsetZ
        local triangleType = absX > absZ and (offsetX > 0 and 0 or 2) or (offsetZ > 0 and 1 or 3)
        local here = triangleType == 0 and code0 or triangleType == 1 and code1 or triangleType == 2 and code2 or code3
        if here == TRIANGLE_ABSENT or (code and here ~= code) then
            return nil, 0, 0, 0, 0, 0
        end
        code = here
        local free0, free1, free2, free3 = code0 == code, code1 == code, code2 == code, code3 == code
        if free0 and free1 and free2 and free3 then
            shape = 0
        elseif triangleType == 0 then
            shape = free1 and (headZ > 0 or not free3) and 1 or free3 and 2 or 5
        elseif triangleType == 1 then
            shape = free0 and (headX > 0 or not free2) and 1 or free2 and 3 or 6
        elseif triangleType == 2 then
            shape = free1 and (headZ > 0 or not free3) and 3 or free3 and 4 or 7
        else
            shape = free0 and (headX > 0 or not free2) and 2 or free2 and 4 or 8
        end
    end

    local groupExtras = tile.groupExtras
    local maskNumber = 0
    offset = record * SURFACE.GROUP_EXTRA_BYTES
    if groupExtras and offset < #groupExtras then
        offset = offset + (oddZ * 2 + oddX) * 2
        low, high = byte(groupExtras, offset + 1, offset + 2)
        maskNumber = low + high * 256
    end
    if maskNumber == 0 then
        return left, left + cellSide, top, top + cellSide, code, shape
    end

    -- In a masked cell, the region is a rectangle of free samples, kept packed as its first and last sample along each axis.
    local sampleX, sampleZ = localX - localX % 1, localZ - localZ % 1
    local heading = (headX > 0 and 2 or 0) + (headZ > 0 and 1 or 0)
    local regions, rows = context.funnel.regions, context.funnel.rows
    local cell = (tile.tileY * WORLD_TILES_PER_AXIS + tile.tileX) * TILE_TRIANGLES_PER_TYPE + cellZ * TILE_CELLS_PER_AXIS + cellX
    local key = ((cell * cellSide * cellSide + sampleZ * cellSide + sampleX) * SURFACE.SHAPE_SLOTS + shape) * 4 + heading
    local packed = regions[key]
    if packed == -1 then
        return nil, 0, 0, 0, 0, 0
    elseif packed then
        local x0 = packed % cellSide
        packed = (packed - x0) / cellSide
        local x1 = packed % cellSide
        packed = (packed - x1) / cellSide
        local z0 = packed % cellSide
        return left + x0, left + x1 + 1, top + z0, top + (packed - z0) / cellSide + 1, code, shape
    end
    local masks, base = tile.groundMasks --[[@as string]], (maskNumber - 1) * SURFACE.GROUND_MASK_BYTES + 1
    local bitValues, lastSample = SURFACE.MASK_BIT_VALUES, SURFACE.LAST_SAMPLE
    low, high = byte(masks, base + sampleZ * 2, base + sampleZ * 2 + 1)
    local row = low + high * 256
    if row % bitValues[sampleX + 1] < bitValues[sampleX] then
        regions[key] = -1
        return nil, 0, 0, 0, 0, 0
    end

    -- Grow it from the position's sample by a row or column on each side in turn, the sides ahead first. Samples outside the shape
    -- need not be free, as the region ends at the shape's bounds.
    rows[sampleZ] = row
    local firsts, lasts = SURFACE.SHAPE_FIRSTS[shape], SURFACE.SHAPE_LASTS[shape]
    local x0, x1, z0, z1 = sampleX, sampleX, sampleZ, sampleZ
    local sides = SURFACE.HEADING_SIDES[heading]
    local openEast, openSouth, openWest, openNorth = true, true, true, true -- Sides 1 +X, 2 +Z, 3 -X and 4 -Z.
    while openEast or openSouth or openWest or openNorth do
        for turn = 1, 4 do
            local side = sides[turn]
            if side == 1 and openEast or side == 3 and openWest then
                local column = side == 1 and x1 + 1 or x0 - 1
                local free = column >= 0 and column <= lastSample
                if free then
                    local bit = bitValues[column]
                    for sampleRow = z0, z1 do
                        if rows[sampleRow] % (bit + bit) < bit and column >= firsts[sampleRow] and column <= lasts[sampleRow] then
                            free = false
                            break
                        end
                    end
                end
                if side == 1 then
                    openEast, x1 = free, free and column or x1
                else
                    openWest, x0 = free, free and column or x0
                end
            elseif side == 2 and openSouth or side == 4 and openNorth then
                local sampleRow = side == 2 and z1 + 1 or z0 - 1
                local free = sampleRow >= 0 and sampleRow <= lastSample
                if free then
                    low, high = byte(masks, base + sampleRow * 2, base + sampleRow * 2 + 1)
                    row = low + high * 256
                    rows[sampleRow] = row
                    local from, to = firsts[sampleRow], lasts[sampleRow]
                    from, to = from > x0 and from or x0, to < x1 and to or x1
                    if from <= to then
                        local above = bitValues[to + 1]
                        free = row % above >= above - bitValues[from]
                    end
                end
                if side == 2 then
                    openSouth, z1 = free, free and sampleRow or z1
                else
                    openNorth, z0 = free, free and sampleRow or z0
                end
            end
        end
    end
    regions[key] = ((z1 * cellSide + z0) * cellSide + x1) * cellSide + x0
    return left + x0, left + x1 + 1, top + z0, top + z1 + 1, code, shape
end

--- Narrow a stretch of a line to a region.
--- @param worldX number A point of the line on the vertical-on-map axis.
--- @param worldY number The point on the horizontal-on-map axis.
--- @param alongX number Direction of the line on the vertical-on-map axis.
--- @param alongY number Direction of the line on the horizontal-on-map axis.
--- @param from number Start of the stretch, in directions from the point.
--- @param to number End of the stretch.
--- @param lowX number Lower bound of the region on the vertical-on-map axis.
--- @param highX number Upper bound on that axis.
--- @param lowY number Lower bound on the horizontal-on-map axis.
--- @param highY number Upper bound on that axis.
--- @param shape integer Shape of the region, or 0.
--- @param centerX number Center of the shape's cell on the vertical-on-map axis.
--- @param centerY number Center on the horizontal-on-map axis.
--- @return number from Start of the stretch inside the region.
--- @return number to End of it, before its start when none of it is inside.
function Surface.ClipToRegion(worldX, worldY, alongX, alongY, from, to, lowX, highX, lowY, highY, shape, centerX, centerY)
    if alongY ~= 0 then
        local low, high = (lowY - worldY) / alongY, (highY - worldY) / alongY
        if low > high then
            low, high = high, low
        end
        from, to = low > from and low or from, high < to and high or to
    end
    if alongX ~= 0 then
        local low, high = (lowX - worldX) / alongX, (highX - worldX) / alongX
        if low > high then
            low, high = high, low
        end
        from, to = low > from and low or from, high < to and high or to
    end
    if shape > 0 then
        local bounds = SURFACE.SHAPE_BOUNDS[shape]
        for index = 1, #bounds, 2 do
            local rate = bounds[index] * alongY + bounds[index + 1] * alongX
            if rate > PARALLEL_EPSILON or rate < -PARALLEL_EPSILON then
                local at = -(bounds[index] * (worldY - centerY) + bounds[index + 1] * (worldX - centerX)) / rate
                if rate > 0 then
                    from = at > from and at or from
                else
                    to = at < to and at or to
                end
            end
        end
    end
    return from, to
end

--- Walk straight legs over the ground at one pace, and record the opening between each two free regions they cross.
--- @param context LibNavMesh.SearchContext Query state, whose funnel takes the openings.
--- @param xs number[] Points on the vertical-on-map axis.
--- @param ys number[] Points on the horizontal-on-map axis.
--- @param first integer Index of the first point.
--- @param last integer Index of the last point.
--- @param code integer? Triangle code of the ground, or nil for the one at the start.
--- @return integer? count Number of openings, or nil when a leg is blocked or leaves ground of that code.
--- @return integer? codeOrLeg Triangle code, or the index of the point where that leg starts.
--- @return number? share How far along that leg it happens, as a fraction, when it is not at its start.
function Surface.WalkRegions(context, xs, ys, first, last, code)
    local step, probe, cellSide, shapeBounds = SURFACE.STEP, PATH_SMOOTH_PROBE_STEP, SURFACE.SAMPLES_PER_CELL, SURFACE.SHAPE_BOUNDS
    local GetTileSample, GetFreeRegion = Surface.GetTileSample, Surface.GetFreeRegion
    local funnel = context.funnel
    local leftX, leftY, rightX, rightY = funnel.leftX, funnel.leftY, funnel.rightX, funnel.rightY
    local count = 0
    local lowX, highX, lowY, highY, shape, centerX, centerY -- The region walked in.
    for leg = first, last - 1 do
        local fromX, fromY = xs[leg], ys[leg]
        local wayX, wayY = xs[leg + 1] - fromX, ys[leg + 1] - fromY
        local length = sqrt(wayX * wayX + wayY * wayY)
        if length > probe then
            Surface.YieldWhilePulling(context, fromX, fromY)
            wayX, wayY = wayX / length, wayY / length
            local at = 0
            if not lowX then
                local tile, x, z = GetTileSample(context, fromX + wayX * probe, fromY + wayY * probe)
                if not tile then
                    return nil, leg
                end
                local x0, x1, z0, z1, regionCode, regionShape = GetFreeRegion(context, tile, x, z, code, wayY, wayX)
                if not x0 then
                    return nil, leg
                end
                code, shape = regionCode, regionShape
                lowX, highX, lowY, highY = tile.originZ + z0 * step, tile.originZ + z1 * step, tile.originX + x0 * step, tile.originX + x1 * step
                centerX, centerY = tile.originZ + (z - z % cellSide + cellSide / 2) * step, tile.originX + (x - x % cellSide + cellSide / 2) * step
            end
            while true do
                -- Where the leg leaves the region, and through which side: 1 to 4 as links name them, or 4 + the index of a bound of its shape.
                local exit, side = huge, 0
                if wayY > 0 then
                    exit, side = (highY - fromY) / wayY, 1
                elseif wayY < 0 then
                    exit, side = (lowY - fromY) / wayY, 3
                end
                if wayX ~= 0 then
                    local other = ((wayX > 0 and highX or lowX) - fromX) / wayX
                    if other < exit then
                        exit, side = other, wayX > 0 and 2 or 4
                    end
                end
                if shape > 0 then
                    local bounds = shapeBounds[shape]
                    for index = 1, #bounds, 2 do
                        local rate = bounds[index] * wayY + bounds[index + 1] * wayX
                        if rate < -PARALLEL_EPSILON then
                            local other = -(bounds[index] * (fromY - centerY) + bounds[index + 1] * (fromX - centerX)) / rate
                            if other < exit then
                                exit, side = other, 4 + index
                            end
                        end
                    end
                end
                if exit < at then
                    exit = at
                end
                if exit >= length - probe then
                    break
                end

                at = exit + probe
                local tile, x, z = GetTileSample(context, fromX + wayX * at, fromY + wayY * at)
                if not tile then
                    return nil, leg
                end
                local x0, x1, z0, z1, _, nextShape = GetFreeRegion(context, tile, x, z, code, wayY, wayX)
                if not x0 then
                    return nil, leg, at / length
                end
                local originX, originZ = tile.originX, tile.originZ
                local nextLowX, nextHighX, nextLowY, nextHighY = originZ + z0 * step, originZ + z1 * step, originX + x0 * step, originX + x1 * step
                local nextCenterX, nextCenterY = originZ + (z - z % cellSide + cellSide / 2) * step, originX + (x - x % cellSide + cellSide / 2) * step
                count = count + 1
                if shape == 0 and nextShape == 0 then
                    -- Two rectangles, as most are: the opening is the part of the side crossed that both have.
                    if side == 1 or side == 3 then
                        local line = side == 1 and highY or lowY
                        local from, to = nextLowX > lowX and nextLowX or lowX, nextHighX < highX and nextHighX or highX
                        if from > to then
                            from = to
                        end
                        if side == 1 then
                            from, to = to, from
                        end
                        leftX[count], leftY[count], rightX[count], rightY[count] = from, line, to, line
                    else
                        local line = side == 2 and highX or lowX
                        local from, to = nextLowY > lowY and nextLowY or lowY, nextHighY < highY and nextHighY or highY
                        if from > to then
                            from = to
                        end
                        if side == 4 then
                            from, to = to, from
                        end
                        leftX[count], leftY[count], rightX[count], rightY[count] = line, from, line, to
                    end
                else
                    -- The line crossed, directed to the left of the way out.
                    local lineX, lineY = fromX + wayX * exit, fromY + wayY * exit
                    local alongX, alongY = 0, 0
                    if side == 1 then
                        lineY, alongX = highY, 1
                    elseif side == 2 then
                        lineX, alongY = highX, -1
                    elseif side == 3 then
                        lineY, alongX = lowY, -1
                    elseif side == 4 then
                        lineX, alongY = lowX, 1
                    else
                        local bounds = shapeBounds[shape]
                        alongX, alongY = -bounds[side - 4] * SURFACE.DIAGONAL, bounds[side - 3] * SURFACE.DIAGONAL
                    end
                    local from, to = Surface.ClipToRegion(lineX, lineY, alongX, alongY, -huge, huge, lowX, highX, lowY, highY, shape, centerX, centerY)
                    from, to = Surface.ClipToRegion(lineX, lineY, alongX, alongY, from, to, nextLowX, nextHighX, nextLowY, nextHighY, nextShape,
                        nextCenterX, nextCenterY)
                    if from > to then
                        from, to = 0, 0 -- The regions only touch, where the leg crosses.
                    end
                    leftX[count], leftY[count], rightX[count], rightY[count] = lineX + alongX * to, lineY + alongY * to, lineX + alongX * from, lineY + alongY * from
                end
                lowX, highX, lowY, highY, shape, centerX, centerY = nextLowX, nextHighX, nextLowY, nextHighY, nextShape, nextCenterX, nextCenterY
            end
        end
    end
    return count, code
end

--- Return an opening narrowed at both ends, so that a corner there keeps clear of what bounds it.
--- @param funnel LibNavMesh.Funnel Openings.
--- @param index integer Opening.
--- @return number leftX Left end on the vertical-on-map axis.
--- @return number leftY Left end on the horizontal-on-map axis.
--- @return number rightX Right end on the vertical-on-map axis.
--- @return number rightY Right end on the horizontal-on-map axis.
function Surface.GetOpening(funnel, index)
    local leftX, leftY, rightX, rightY = funnel.leftX[index], funnel.leftY[index], funnel.rightX[index], funnel.rightY[index]
    local deltaX, deltaY = rightX - leftX, rightY - leftY
    local width = sqrt(deltaX * deltaX + deltaY * deltaY)
    local inset = PATH_PULL.INSET
    if width <= 2 * inset then
        local middleX, middleY = (leftX + rightX) / 2, (leftY + rightY) / 2
        return middleX, middleY, middleX, middleY
    end
    deltaX, deltaY = deltaX / width * inset, deltaY / width * inset
    return leftX + deltaX, leftY + deltaY, rightX - deltaX, rightY - deltaY
end

--- Find the shortest way through the openings recorded, by the simple funnel algorithm: one pass without any segment test.
--- @param funnel LibNavMesh.Funnel Openings, which also takes the corners.
--- @param count integer Number of openings.
--- @param start LibNavMesh.RoutePoint|LibNavMesh.FunnelCorner Where the way starts.
--- @param goal LibNavMesh.RoutePoint|LibNavMesh.FunnelCorner Where it ends.
--- @return integer cornerCount Number of corners between the two.
function Surface.PullFunnel(funnel, count, start, goal)
    local GetOpening = Surface.GetOpening
    local bendOpenings, bendLefts, corners = funnel.bendOpenings, funnel.bendLefts, funnel.corners
    -- The end is one more opening, without any width.
    funnel.leftX[count + 1], funnel.leftY[count + 1] = goal.worldX, goal.worldY
    funnel.rightX[count + 1], funnel.rightY[count + 1] = goal.worldX, goal.worldY
    local bends = 0
    local apexX, apexY = start.worldX, start.worldY
    local leftX, leftY, rightX, rightY, leftIndex, rightIndex = apexX, apexY, apexX, apexY, 0, 0
    local index = 1
    while index <= count + 1 do
        local nextLeftX, nextLeftY, nextRightX, nextRightY = GetOpening(funnel, index)
        local restart = nil --- @type integer?
        if (rightY - apexY) * (nextRightX - apexX) - (rightX - apexX) * (nextRightY - apexY) >= 0 then
            if (apexX == rightX and apexY == rightY) or (leftY - apexY) * (nextRightX - apexX) - (leftX - apexX) * (nextRightY - apexY) < 0 then
                rightX, rightY, rightIndex = nextRightX, nextRightY, index
            else
                -- The right side crossed the left one, so the way bends at the left.
                bends = bends + 1
                bendOpenings[bends], bendLefts[bends] = leftIndex, true
                apexX, apexY, restart = leftX, leftY, leftIndex
            end
        end
        if not restart and (leftY - apexY) * (nextLeftX - apexX) - (leftX - apexX) * (nextLeftY - apexY) <= 0 then
            if (apexX == leftX and apexY == leftY) or (rightY - apexY) * (nextLeftX - apexX) - (rightX - apexX) * (nextLeftY - apexY) > 0 then
                leftX, leftY, leftIndex = nextLeftX, nextLeftY, index
            else
                bends = bends + 1
                bendOpenings[bends], bendLefts[bends] = rightIndex, false
                apexX, apexY, restart = rightX, rightY, rightIndex
            end
        end
        if restart then
            leftX, leftY, rightX, rightY, leftIndex, rightIndex = apexX, apexY, apexX, apexY, restart, restart
            index = restart
        end
        index = index + 1
    end

    -- Openings that meet at a point each bend the way there; one corner clear of it along all of them replaces those.
    local cornerCount = 0
    local previous = nil --- @type LibNavMesh.FunnelCorner?
    local near = PATH_PULL.INSET * PATH_PULL.INSET / 4
    for bend = 1, bends do
        local opening, left = bendOpenings[bend], bendLefts[bend]
        if opening > count then
            break
        end
        local worldX, worldY, otherX, otherY = GetOpening(funnel, opening)
        local holdX, holdY = funnel.leftX[opening], funnel.leftY[opening]
        if not left then
            worldX, worldY, holdX, holdY = otherX, otherY, funnel.rightX[opening], funnel.rightY[opening]
        end
        if previous and (previous.holdX - holdX) * (previous.holdX - holdX) + (previous.holdY - holdY) * (previous.holdY - holdY) < near then
            local clearX, clearY = previous.worldX - previous.holdX, previous.worldY - previous.holdY
            if abs(clearX) < abs(worldX - holdX) then
                previous.worldX = previous.holdX + worldX - holdX
            end
            if abs(clearY) < abs(worldY - holdY) then
                previous.worldY = previous.holdY + worldY - holdY
            end
        elseif not previous or previous.worldX ~= worldX or previous.worldY ~= worldY then
            -- Every field is set here, so that the table is allocated once at its full size.
            previous = { worldX = worldX, worldY = worldY, holdX = holdX, holdY = holdY, left = left, settled = false, held = false, shot = false,
                before = false, after = false, moveX = false, moveY = false }
            cornerCount = cornerCount + 1
            corners[cornerCount] = previous
        end
    end
    return cornerCount
end

--- Return what cutting a corner saves: going straight from one neighbor to a place on the corner's other leg.
--- @param fromX number The neighbor on the vertical-on-map axis.
--- @param fromY number The neighbor on the horizontal-on-map axis.
--- @param cornerX number The corner on the vertical-on-map axis.
--- @param cornerY number The corner on the horizontal-on-map axis.
--- @param worldX number The place on the vertical-on-map axis.
--- @param worldY number The place on the horizontal-on-map axis.
--- @return number yards Yards saved.
function Surface.GetCutSaving(fromX, fromY, cornerX, cornerY, worldX, worldY)
    local inX, inY, outX, outY, acrossX, acrossY = cornerX - fromX, cornerY - fromY, worldX - cornerX, worldY - cornerY, worldX - fromX, worldY - fromY
    return sqrt(inX * inX + inY * inY) + sqrt(outX * outX + outY * outY) - sqrt(acrossX * acrossX + acrossY * acrossY)
end

--- Cut the loose corners of a run before it is pulled tight. From them a line still passes an obstacle on the side that the tight run
--- would go around, as a funnel never leaves the side it starts on.
--- @param context LibNavMesh.SearchContext Query state.
--- @param xs number[] Points on the vertical-on-map axis, changed in place.
--- @param ys number[] Points on the horizontal-on-map axis, likewise.
--- @param first integer Index of the first point.
--- @param last integer Index of the last point.
--- @param least number Yards a cut must save.
function Surface.CutLooseCorners(context, xs, ys, first, last, least)
    local moved = {} --- @type table<integer, boolean>
    for pass = 1, PATH_PULL.CUT_PASSES do
        for index = first + 1, last - 1 do
            -- A later pass looks again only where a corner or a neighbor moved.
            if pass == 1 or moved[index - 1] or moved[index] or moved[index + 1] then
                for side = -1, 1, 2 do
                    local fromX, fromY, toX, toY = xs[index + side], ys[index + side], xs[index - side], ys[index - side]
                    local cornerX, cornerY = xs[index], ys[index]
                    local share = PATH_PULL.CUT_SHARE
                    while true do
                        local worldX, worldY = cornerX + (toX - cornerX) * share, cornerY + (toY - cornerY) * share
                        if Surface.GetCutSaving(fromX, fromY, cornerX, cornerY, worldX, worldY) < least then
                            break
                        end
                        Surface.YieldWhilePulling(context, cornerX, cornerY)
                        if IsSegmentWalkable(context, fromX, fromY, worldX, worldY) then
                            xs[index], ys[index], moved[index] = worldX, worldY, true
                            break
                        end
                        share = share / 2
                    end
                end
            end
        end
    end
end

--- Look past what holds each corner of a tight run, for a line from one neighbor to a place on the corner's other leg.
--- @param context LibNavMesh.SearchContext Query state.
--- @param line (LibNavMesh.RoutePoint|LibNavMesh.FunnelCorner)[] The run, with its corners between its ends.
--- @param least number Yards a cut must save.
--- @return boolean loose Whether a corner is to be moved to such a place.
function Surface.ShootPastCorners(context, line, least)
    local loose, moved = false, false
    for index = 2, #line - 1 do
        local corner = line[index]
        if moved then
            moved = false -- The leg before it is about to change.
        elseif not corner.shot then
            corner.shot = true
            local cornerX, cornerY = corner.worldX, corner.worldY
            for side = -1, 1, 2 do
                local from, to = line[index + side], line[index - side]
                local share = side < 0 and 1 or 0.5 -- The whole leg is the same line both ways.
                while not moved do
                    local worldX, worldY = cornerX + (to.worldX - cornerX) * share, cornerY + (to.worldY - cornerY) * share
                    if Surface.GetCutSaving(from.worldX, from.worldY, cornerX, cornerY, worldX, worldY) < least then
                        break
                    end
                    Surface.YieldWhilePulling(context, cornerX, cornerY)
                    if IsSegmentWalkable(context, from.worldX, from.worldY, worldX, worldY) then
                        corner.moveX, corner.moveY = worldX, worldY
                        loose, moved = true, true
                    end
                    share = share / 2
                end
            end
        end
    end
    return loose
end

--- Find the corners of a run that nothing holds, and where to move them: just past the end of their opening.
--- @param context LibNavMesh.SearchContext Query state.
--- @param line (LibNavMesh.RoutePoint|LibNavMesh.FunnelCorner)[] The run, with its corners between its ends.
--- @param code integer Triangle code of its ground.
--- @return boolean loose Whether there are any.
function Surface.FindLooseCorners(context, line, code)
    local inset, past = PATH_PULL.INSET, PATH_PULL.INSET * PATH_PULL.MOVE_PAST
    local loose = false
    for index = 2, #line - 1 do
        local corner, before, after = line[index], line[index - 1], line[index + 1]
        if corner.before ~= before or corner.after ~= after then
            corner.before, corner.after, corner.held, corner.shot = before, after, false, false
            local turn = (corner.worldY - before.worldY) * (after.worldX - corner.worldX) - (corner.worldX - before.worldX) * (after.worldY - corner.worldY)
            if (corner.left and turn < 0) or (not corner.left and turn > 0) then
                -- The run now bends away from what held it.
                corner.moveX, corner.moveY, loose = corner.worldX, corner.worldY, true
            elseif not corner.settled then
                local holdX, holdY = corner.holdX, corner.holdY
                local inX, inY, outX, outY = before.worldX - holdX, before.worldY - holdY, after.worldX - holdX, after.worldY - holdY
                local inLength, outLength = sqrt(inX * inX + inY * inY), sqrt(outX * outX + outY * outY)
                if inLength > inset * 4 and outLength > inset * 4 then
                    inX, inY, outX, outY = inX / inLength, inY / inLength, outX / outLength, outY / outLength
                    local insideX, insideY = inX + outX, inY + outY
                    local length = sqrt(insideX * insideX + insideY * insideY)
                    if length > PARALLEL_EPSILON then
                        insideX, insideY = insideX / length * past, insideY / length * past
                        -- It is held when the inside of the bend is blocked at the opening's end: halfway between its legs, or beside either.
                        local free = true
                        for probe = 1, 3 do
                            local probeX = probe == 1 and insideX or (probe == 2 and inX or outX) * inset
                            local probeY = probe == 1 and insideY or (probe == 2 and inY or outY) * inset
                            local tile, x, z = Surface.GetTileSample(context, holdX + probeX, holdY + probeY)
                            if not tile or not Surface.GetFreeRegion(context, tile, x, z, code, insideY, insideX) then
                                free = false
                                break
                            end
                        end
                        if free then
                            corner.moveX, corner.moveY, loose = holdX + insideX, holdY + insideY, true
                        end
                    end
                end
            end
        end
    end
    return loose
end

--- Move a group of loose corners and pull the legs through them straight, between the points around the group.
--- @param context LibNavMesh.SearchContext Query state, whose funnel takes the new corners.
--- @param line (LibNavMesh.RoutePoint|LibNavMesh.FunnelCorner)[] The run, with its corners between its ends.
--- @param first integer Index of the point before the group.
--- @param last integer Index of the point after it.
--- @param code integer Triangle code of its ground.
--- @return integer? count Number of corners that replace the group, or nil when that saves nothing.
--- @return number saved Yards saved.
function Surface.PullGroup(context, line, first, last, code)
    local funnel = context.funnel
    local xs, ys = funnel.pointX, funnel.pointY
    local start, goal = line[first], line[last]
    local length = 0
    xs[first], ys[first], xs[last], ys[last] = start.worldX, start.worldY, goal.worldX, goal.worldY
    for index = first + 1, last do
        local point, previous = line[index], line[index - 1]
        if index < last then
            xs[index], ys[index] = point.moveX, point.moveY
        end
        local deltaX, deltaY = point.worldX - previous.worldX, point.worldY - previous.worldY
        length = length + sqrt(deltaX * deltaX + deltaY * deltaY)
    end

    local openings, leg, share = Surface.WalkRegions(context, xs, ys, first, last, code)
    while not openings do --- @cast leg integer
        -- Something holds a corner after all: put back the one nearer to where the leg is blocked, else the one at its other end.
        local near = share and share > 0.5 and leg + 1 or leg
        local undone = false
        for index = near, 2 * leg + 1 - near, near == leg and 1 or -1 do
            local point = line[index]
            if not undone and index > first and index < last and (xs[index] ~= point.worldX or ys[index] ~= point.worldY) then
                xs[index], ys[index], point.held, undone = point.worldX, point.worldY, true, true
            end
        end
        if not undone then
            return nil, 0
        end
        openings, leg, share = Surface.WalkRegions(context, xs, ys, first, last, code)
    end

    local count = Surface.PullFunnel(funnel, openings, start, goal)
    local pulledLength, previous = 0, start
    for index = 1, count + 1 do
        local point = index > count and goal or funnel.corners[index]
        local deltaX, deltaY = point.worldX - previous.worldX, point.worldY - previous.worldY
        pulledLength = pulledLength + sqrt(deltaX * deltaX + deltaY * deltaY)
        previous = point
    end
    if pulledLength >= length then
        return nil, 0
    end
    return count, length - pulledLength
end

--- Straighten a run of legs that stays on the ground at one pace. A funnel finds the shortest way through the openings its legs cross.
--- That way may bend at the end of an opening with free ground beyond, so such corners are moved past it and the legs around them pulled
--- straight again, until something holds every corner.
--- @param context LibNavMesh.SearchContext Query state.
--- @param route LibNavMesh.RoutePoint[] Route points.
--- @param xs number[] The route's points on the vertical-on-map axis.
--- @param ys number[] The route's points on the horizontal-on-map axis.
--- @param first integer Index of the run's first point.
--- @param last integer Index of its last point.
--- @param code integer Triangle code of its ground.
--- @return (LibNavMesh.RoutePoint|LibNavMesh.FunnelCorner)[]? line The run's ends with the corners between them, or nil when it cannot be walked.
function Surface.StraightenRun(context, route, xs, ys, first, last, code)
    local pace, funnel = context.paces[code], context.funnel
    local leastCut, leastMove = PATH_PULL.SPLIT_GAIN / pace, PATH_PULL.LEAST_GAIN / pace
    local cutX, cutY = funnel.pointX, funnel.pointY
    for index = first, last do
        cutX[index], cutY[index] = xs[index], ys[index]
    end
    Surface.CutLooseCorners(context, cutX, cutY, first, last, leastCut)
    local openings = Surface.WalkRegions(context, cutX, cutY, first, last, code)
        or Surface.WalkRegions(context, xs, ys, first, last, code) -- A cut may cross ground of another pace.
    if not openings then
        return nil
    end
    local line = { route[first] } --- @type (LibNavMesh.RoutePoint|LibNavMesh.FunnelCorner)[]
    for index = 1, Surface.PullFunnel(funnel, openings, route[first], route[last]) do
        line[index + 1] = funnel.corners[index]
    end
    line[#line + 1] = route[last]

    for _ = 2, PATH_PULL.MAX_ROUNDS do
        if not Surface.FindLooseCorners(context, line, code) and not Surface.ShootPastCorners(context, line, leastCut) then
            break
        end
        local pulled = { line[1] }
        local index = 2
        while index <= #line do
            if not line[index].moveX then
                pulled[#pulled + 1] = line[index]
                index = index + 1
            else
                local groupStart = index - 1
                while line[index].moveX do
                    index = index + 1
                end
                local count, saved = Surface.PullGroup(context, line, groupStart, index, code)
                if count then
                    for corner = 1, count do
                        pulled[#pulled + 1] = funnel.corners[corner]
                        funnel.corners[corner].settled = saved < leastMove
                    end
                else
                    for kept = groupStart + 1, index - 1 do
                        local corner = line[kept]
                        corner.settled, corner.moveX, corner.moveY = true, false, false
                        pulled[#pulled + 1] = corner
                    end
                end
            end
        end
        line = pulled
    end
    return line
end

--- Turn a straightened run into route points, each clear of what holds it along both axes, and drop or merge those that save less than
--- an added waypoint must.
--- @param context LibNavMesh.SearchContext Query state.
--- @param line (LibNavMesh.RoutePoint|LibNavMesh.FunnelCorner)[] The run's ends with the corners between them.
--- @param least number Yards a corner must save.
--- @return LibNavMesh.RoutePoint[] points Points of the run, with its ends.
function Surface.TidyRun(context, line, least)
    local inset, share = PATH_PULL.INSET, PATH_PULL.CLEAR_SHARE
    local points = { line[1] }
    for index = 2, #line - 1 do
        local corner, before, after = line[index], line[index - 1], line[index + 1]
        local worldX, worldY = corner.worldX, corner.worldY
        local inX, inY, outX, outY = worldX - before.worldX, worldY - before.worldY, worldX - after.worldX, worldY - after.worldY
        local inLength, outLength = sqrt(inX * inX + inY * inY), sqrt(outX * outX + outY * outY)
        if inLength > 0 and outLength > 0 then
            -- Out of the bend, away from what holds the corner.
            local awayX, awayY = inX / inLength + outX / outLength, inY / inLength + outY / outLength
            local length = sqrt(awayX * awayX + awayY * awayY)
            if length > PARALLEL_EPSILON then
                awayX, awayY = awayX / length, awayY / length
                worldX = corner.holdX + (awayX > share and inset or awayX < -share and -inset or 0)
                worldY = corner.holdY + (awayY > share and inset or awayY < -share and -inset or 0)
            end
        end
        points[index] = { worldX = worldX, worldY = worldY, inSurface = 0, outSurface = 0 }
    end
    points[#line] = line[#line]

    local added = {} --- @type table<LibNavMesh.RoutePoint, number> Yards that merging into a point added so far.
    local index = 2
    while index < #points do
        local before, corner, after, beyond = points[index - 1], points[index], points[index + 1], points[index + 2]
        local spanX, spanY = after.worldX - before.worldX, after.worldY - before.worldY
        local span = sqrt(spanX * spanX + spanY * spanY)
        local off = span > 0 and ((corner.worldY - before.worldY) * spanX - (corner.worldX - before.worldX) * spanY) / span or 0
        Surface.YieldWhilePulling(context, corner.worldX, corner.worldY)
        if off < 2 * inset and off > -2 * inset and IsSegmentWalkable(context, before.worldX, before.worldY, after.worldX, after.worldY) then
            tremove(points, index)
            index = index > 2 and index - 1 or index
        else
            local merged = nil --- @type LibNavMesh.RoutePoint?
            if beyond then
                -- Where the leg before the two corners and the leg after them meet, when both corners turn the same way.
                local inX, inY = corner.worldX - before.worldX, corner.worldY - before.worldY
                local outX, outY = after.worldX - beyond.worldX, after.worldY - beyond.worldY
                local betweenX, betweenY = after.worldX - corner.worldX, after.worldY - corner.worldY
                local cross = inY * outX - inX * outY
                if cross > PARALLEL_EPSILON or cross < -PARALLEL_EPSILON then
                    local past = (betweenY * outX - betweenX * outY) / cross -- In lengths of the leg before.
                    if past > 0 and (betweenY * inX - betweenX * inY) / cross > 0 then
                        local worldX, worldY = corner.worldX + inX * past, corner.worldY + inY * past
                        local extra = Surface.GetCutSaving(corner.worldX, corner.worldY, worldX, worldY, after.worldX, after.worldY)
                            + (added[corner] or 0) + (added[after] or 0)
                        -- Both legs only grow, so only what they grow by is tested.
                        if extra < least and IsSegmentWalkable(context, corner.worldX, corner.worldY, worldX, worldY)
                            and IsSegmentWalkable(context, worldX, worldY, after.worldX, after.worldY) then
                            merged = { worldX = worldX, worldY = worldY, inSurface = 0, outSurface = 0 }
                            added[merged] = extra
                        end
                    end
                end
            end
            if merged then
                points[index] = merged
                tremove(points, index + 1)
            else
                index = index + 1
            end
        end
    end
    return points
end

--- Whether points can replace a run: every leg passes the segment test, and they are not slower.
--- @param context LibNavMesh.SearchContext Query state.
--- @param points LibNavMesh.RoutePoint[] Points of the run, with its ends.
--- @param limit number Cost of the run now, in seconds.
--- @return boolean better Whether they can.
function Surface.IsRunBetter(context, points, limit)
    local total = 0
    for index = 1, #points - 1 do
        Surface.YieldWhilePulling(context, points[index].worldX, points[index].worldY)
        local walkable, cost = Surface.IsRouteSegmentWalkable(context, points[index], points[index + 1])
        if not walkable then
            return false
        end
        total = total + cost
    end
    return total <= limit
end

--- Pull a route tight. Smoothing can only keep or drop the points the search passed, which lie in the middle of portals, so its corners
--- stand off what they go around. Runs of legs on the ground at one pace are straightened with a funnel, which costs far fewer segment
--- tests than moving each corner by trial; Surface.PullCorners does that for the corners left, at layer pieces, slides and water.
--- @param route LibNavMesh.RoutePoint[] Route points.
--- @param context LibNavMesh.SearchContext Query state.
--- @return LibNavMesh.RoutePoint[] tight Route points.
function Surface.PullTight(route, context)
    local xs, ys = {}, {}
    for index = 1, #route do
        xs[index], ys[index] = route[index].worldX, route[index].worldY
    end
    local codes = {} --- @type table<integer, integer|false> Triangle code of each leg that stays on ground of one code, by its first point.
    for index = 1, #route - 1 do
        local from, to = route[index], route[index + 1]
        local onGround = from.slideTo ~= to and (from.outSurface == 0 or from.otherOutSurface == 0) and (to.inSurface == 0 or to.otherInSurface == 0)
        local openings, code
        if onGround then
            openings, code = Surface.WalkRegions(context, xs, ys, index, index + 1)
        end
        codes[index] = openings and code or false
    end

    local tight = { route[1] }
    local settledFrom, settledTo = {}, {}
    local first = 1
    while first < #route do
        local code, last = codes[first], first + 1
        while code and codes[last] == code and not route[last].slideTo do
            last = last + 1
        end
        local points = nil --- @type LibNavMesh.RoutePoint[]?
        if code and last - first > 1 then
            local line = Surface.StraightenRun(context, route, xs, ys, first, last, code)
            if line then
                local cost = 0
                for index = first, last - 1 do
                    local _, legCost = Surface.IsRouteSegmentWalkable(context, route[index], route[index + 1])
                    cost = cost + (legCost or 0)
                end
                points = Surface.TidyRun(context, line, PATH_PULL.SPLIT_GAIN / context.paces[code])
                if not Surface.IsRunBetter(context, points, cost) then
                    -- Take the corners as the funnel left them.
                    points = { line[1] }
                    for index = 2, #line - 1 do
                        points[index] = { worldX = line[index].worldX, worldY = line[index].worldY, inSurface = 0, outSurface = 0 }
                    end
                    points[#line] = line[#line]
                    if not Surface.IsRunBetter(context, points, cost) then
                        points = nil
                    end
                end
            end
        end
        if points then
            for index = 2, #points do
                local point = points[index]
                tight[#tight + 1] = point
                if index < #points then
                    settledFrom[point], settledTo[point] = points[index - 1], points[index + 1]
                end
            end
        else
            for index = first + 1, last do
                tight[#tight + 1] = route[index]
            end
        end
        first = last
    end
    return Surface.PullCorners(tight, context, settledFrom, settledTo)
end

--- Drop waypoints that a straight, walkable segment makes unnecessary, then move those left to where the route is shortest.
--- The first pass is fast but can stop at a blocked probe; a second pass tries each of the next few waypoints.
--- @param path LibNavMesh.RoutePoint[] Route points.
--- @param context LibNavMesh.SearchContext Query state, for walkability tests and yielding.
--- @return LibNavMesh.RoutePoint[] smoothed Route with redundant points removed.
local function SmoothPath(path, context)
    local route = Surface.PullTight(SmoothPass(SmoothPass(path, context), context, true), context)
    return route
end

--- Search again from or to the other floors under the endpoints, after the floors located first had no route.
--- A map position does not say which floor it means, and the ground under a ramp or bridge may be out of reach when the floor
--- above it is not.
--- @param search function FindPathCore.
--- @param origin LibNavMesh.WorldPosition Route origin as requested.
--- @param destination LibNavMesh.WorldPosition Route destination as requested.
--- @param originFloors integer[]? Other floors of the origin, in the order to try them; index 0 holds a floor the caller set.
--- @param destinationFloors integer[]? Other floors of the destination, likewise.
--- @param sliced boolean Whether to yield during the search.
--- @param reportProgress? boolean Whether to include progress data in yields.
--- @param options LibNavMesh.PathOptions Options of the query, with every field set.
--- @param message string Failure message of the first search, returned when no floor has a route.
--- @param trip LibNavMesh.TravelSearch? Travel link search the walk belongs to.
--- @return (LibNavMesh.PathHandle|LibNavMesh.Walk)? path What the search returns on success.
--- @return LibNavMesh.FindPathErrorCode? errorCode Stable failure code.
--- @return string? message Diagnostic failure message.
function Surface.SearchOtherFloors(search, origin, destination, originFloors, destinationFloors, sliced, reportProgress, options, message, trip)
    -- Index 0 is the floor located first, which the search locates again, unless the caller set one.
    for originIndex = 0, originFloors and #originFloors or 0 do
        for destinationIndex = 0, destinationFloors and #destinationFloors or 0 do
            if originIndex > 0 or destinationIndex > 0 then
                local path = search(origin, destination, options, sliced, reportProgress, originFloors and originFloors[originIndex] or 0,
                    destinationFloors and destinationFloors[destinationIndex] or 0, trip)
                if path then
                    return path, nil
                end
            end
        end
    end
    return nil, "NO_PATH", message
end

--- Create the state of a query.
--- @param destination LibNavMesh.WorldPosition Route destination, on a map with tiles.
--- @param paces number[] Cost in seconds per yard by triangle code.
--- @param maxFallHeight number Yards below which a fall is allowed.
--- @param fallTier integer Fall tier of the cluster graph edges the query may take.
--- @param sliced boolean Whether to yield during the search.
--- @param reportProgress? boolean Whether to include progress data in yields.
--- @return LibNavMesh.SearchContext context
function Surface.CreateContext(destination, paces, maxFallHeight, fallTier, sliced, reportProgress)
    return {
        mapTiles = compiledTiles[destination.mapID],
        tiles = compiledTilesByIndex[destination.mapID],
        leaves = {},
        portalX = {},
        portalY = {},
        portalA = {},
        portalB = {},
        portalList = {},
        portalListSide = {},
        portalListCount = 0,
        entranceClusterA = {},
        entranceClusterB = {},
        majorPieces = {},
        crossings = {},
        maxFallHeight = maxFallHeight,
        fallTier = fallTier,
        slideClusters = {},
        slideX = {},
        slideY = {},
        slideCost = {},
        slidesFrom = {},
        slidesTo = {},
        endpoints = {},
        destination = destination,
        paces = paces,
        fastestPace = min(paces[1], paces[2]),
        funnel = { leftX = {}, leftY = {}, rightX = {}, rightY = {}, pointX = {}, pointY = {}, bendOpenings = {}, bendLefts = {}, corners = {}, regions = {}, rows = {} },
        expanded = 0,
        sliced = sliced,
        reportProgress = reportProgress,
    }
end

--- What a travel link search knows of a position that its walks start or end at.
--- @class LibNavMesh.TravelPlace
--- @field tile LibNavMesh.CompiledTile? Tile of the leaf under the position, or nil when no floor is in range.
--- @field leafKey integer? Leaf under the position.
--- @field worldX number? The position, moved onto the leaf when it was snapped.
--- @field worldY number?
--- @field otherFloors integer[]? Other layer pieces under the position.
--- @field floods table<boolean, table<integer, table[]>> Costs and parents of the floods from the position, or to it under true, by the leaf they start in.

--- Locate a position as LocateEndpoint does, once per travel link search.
--- @param trip LibNavMesh.TravelSearch Search the position belongs to.
--- @param tile LibNavMesh.CompiledTile Tile containing the position.
--- @param position LibNavMesh.WorldPosition Position to locate, always the same table for the same place.
--- @param snapRadius number Yards within which it may move to a floor.
--- @return LibNavMesh.CompiledTile? tile
--- @return integer? leafKey
--- @return number? worldX
--- @return number? worldY
--- @return integer[]? otherFloors
function Surface.LocatePlace(trip, tile, position, snapRadius)
    local place = trip.places[position]
    if not place then
        local placeTile, leafKey, worldX, worldY, otherFloors = LocateEndpoint(trip.maps[position.mapID].context, tile, position, snapRadius)
        place = { tile = placeTile, leafKey = leafKey, worldX = worldX, worldY = worldY, otherFloors = otherFloors, floods = { [false] = {}, [true] = {} } }
        trip.places[position] = place
    end
    return place.tile, place.leafKey, place.worldX, place.worldY, place.otherFloors
end

--- Flood the cluster of an endpoint, once per position and leaf in a travel link search.
--- @param context LibNavMesh.SearchContext Query state, with the endpoint set.
--- @param trip LibNavMesh.TravelSearch? Travel link search the walk belongs to.
--- @param position LibNavMesh.WorldPosition Endpoint as requested.
--- @param leafKey integer Leaf of the endpoint.
--- @param cluster integer Cluster of the leaf.
--- @param reverse boolean Whether the endpoint is the destination.
--- @return table<integer, number> costs Negated cost of every node reached.
--- @return table<integer, integer> parents Previous node of every node reached.
function Surface.FloodEndpoint(context, trip, position, leafKey, cluster, reverse)
    local place = trip and trip.places[position]
    local flood = place and place.floods[reverse][leafKey]
    if flood then
        return flood[1], flood[2]
    end
    if reverse then
        Surface.LoadIncomingSlides(context, cluster)
    end
    local costs, parents = SearchPortalGraph(context, cluster, reverse, reverse and FIND_PATH_DESTINATION or FIND_PATH_ORIGIN)
    if place then
        place.floods[reverse][leafKey] = { costs, parents }
    end
    return costs, parents
end

--- Return the hubs that an endpoint reaches, or that reach it, through the entrances of its cluster.
--- @param context LibNavMesh.SearchContext Query state.
--- @param cluster integer Cluster of the endpoint.
--- @param costs table<integer, number> Costs of the endpoint's flood.
--- @param reverse boolean Whether the flood ran to the endpoint, and the hubs that reach it are wanted.
--- @return integer hubs Hub mask.
--- @return boolean connected Whether the flood reached any entrance.
function Surface.GetEndpointHubs(context, cluster, costs, reverse)
    local hubs, connected = 0, false
    local block = GetClusterBlock(context.tiles, cluster)
    for index = 1, block and #block.keys or 0 do --- @cast block -nil
        if costs[block.keys[index]] then
            local reaches, reachedBy = GetClusterBlockHubMasks(block, index, context.fallTier)
            hubs, connected = UnionHubMasks(hubs, reverse and reachedBy or reaches), true
        end
    end
    return hubs, connected
end

--- Return the distinct hub mask pairs of a cluster's entrances, each as the reached mask then the reaching mask.
--- @param block LibNavMesh.ClusterBlock Decoded cluster block.
--- @param fallTier integer Fall tier of the query.
--- @param costs table<integer, number>? Costs of a flood; only the entrances it reached count.
--- @return integer[] pairs
function Surface.ListHubMaskPairs(block, fallTier, costs)
    local pairsFound, seen = {}, {}
    for index = 1, #block.keys do
        if not costs or costs[block.keys[index]] then
            local reaches, reachedBy = GetClusterBlockHubMasks(block, index, fallTier)
            local key = reaches * 65536 + reachedBy
            if not seen[key] then
                seen[key] = true
                pairsFound[#pairsFound + 1], pairsFound[#pairsFound + 2] = reaches, reachedBy
            end
        end
    end
    return pairsFound
end

--- Return whether the hubs prove that no walk leads from one endpoint to another in a different cluster. Such a walk leaves by an
--- entrance around its origin and arrives by one around its destination. The first then reaches every hub that the second reaches, and
--- every hub that reaches the first reaches the second. Where one endpoint is flooded, by an earlier walk, only the entrances its flood
--- reached count, and every entrance around the other one does. That one then needs no flood, the largest cost of a walk that fails.
--- @param context LibNavMesh.SearchContext Query state.
--- @param originCluster integer Cluster of the origin.
--- @param destinationCluster integer Cluster of the destination.
--- @param originFlood table[]? Costs and parents of the flood from the origin, if any.
--- @param destinationFlood table[]? Costs and parents of the flood to the destination, if any.
--- @return boolean ruledOut
function Surface.IsWalkRuledOut(context, originCluster, destinationCluster, originFlood, destinationFlood)
    if originCluster == destinationCluster then
        return false
    end
    local originBlock, destinationBlock = GetClusterBlock(context.tiles, originCluster), GetClusterBlock(context.tiles, destinationCluster)
    if not originBlock or not destinationBlock then
        return false
    end
    local leaving = Surface.ListHubMaskPairs(originBlock, context.fallTier, originFlood and originFlood[1])
    local arriving = Surface.ListHubMaskPairs(destinationBlock, context.fallTier, destinationFlood and destinationFlood[1])
    for from = 1, #leaving, 2 do
        for to = 1, #arriving, 2 do
            if UnionHubMasks(leaving[from], arriving[to]) == leaving[from] and UnionHubMasks(leaving[from + 1], arriving[to + 1]) == arriving[to + 1] then
                return false
            end
        end
    end
    return true
end

--- A walk of a travel link search.
--- @class LibNavMesh.Walk
--- @field cost number Cost in seconds, by the cluster search.
--- @field Refine (fun(): LibNavMesh.PathHandle?, LibNavMesh.FindPathErrorCode?, string?)? Turn the walk into a path, or fail as FindPathCore does; nil when it has one already.
--- @field path LibNavMesh.PathHandle? The walk's path, once refined.

--- Find a terrain route across the compiled tiles of one map.
--- @param origin LibNavMesh.WorldPosition Route origin.
--- @param destination LibNavMesh.WorldPosition Route destination.
--- @param options LibNavMesh.PathOptions? Speeds and other options of the query.
--- @param sliced boolean Whether to yield during the search.
--- @param reportProgress? boolean Whether to include progress data in yields.
--- @param originFloor? integer Layer piece the origin stands on, or 0 for the floor located first; when nil, every floor there is tried.
--- @param destinationFloor? integer Layer piece the destination stands on, likewise.
--- @param trip? LibNavMesh.TravelSearch Travel link search the walk belongs to; the search then returns the walk with its cost, not yet refined.
--- @return (LibNavMesh.PathHandle|LibNavMesh.Walk)? path Opaque path handle on success, or the walk of a travel link search.
--- @return LibNavMesh.FindPathErrorCode? errorCode Stable failure code.
--- @return string? message Diagnostic failure message.
local function FindPathCore(origin, destination, options, sliced, reportProgress, originFloor, destinationFloor, trip)
    if not IsValidWorldPosition(origin) or not IsValidWorldPosition(destination) then
        return nil, "INVALID_ARGUMENT", "origin and destination must include integer mapID and finite worldX/worldY coordinates"
    end

    if options ~= nil and type(options) ~= "table" then
        return nil, "INVALID_ARGUMENT", "options must be a table"
    end

    local snapRadius = options and options.snapRadius or ENDPOINT_SNAP_RADIUS
    if not IsFiniteNumber(snapRadius) or snapRadius < 0 then
        return nil, "INVALID_ARGUMENT", "snapRadius must be zero or a positive number"
    end

    -- Speeds are read once, when the query starts; a retry from other floors gets the same ones.
    local paces, swimPace = Surface.GetPaces(options)
    if not paces or not swimPace then
        return nil, "INVALID_ARGUMENT", "groundSpeed and swimSpeed must be positive numbers, and deepWaterPenalty at least 1"
    end

    local maxFallHeight, fallTier = Surface.GetFallLimit(options)
    if not maxFallHeight then
        return nil, "INVALID_ARGUMENT", "maxFallHeight must be a number of at least 13"
    end

    if origin.mapID ~= destination.mapID then
        return nil, "NO_COVERAGE", "origin and destination are on different maps, and no transport allowed joins them"
    end

    local tileY = floor(WORLD_TILE_CENTER - origin.worldY / TILE_SIZE)
    local tileX = floor(WORLD_TILE_CENTER - origin.worldX / TILE_SIZE)
    local mapTiles = compiledTiles[origin.mapID]
    local tile = mapTiles and mapTiles[tileY .. "_" .. tileX] --- @type LibNavMesh.CompiledTile?
    if not tile then
        return nil, "NO_COVERAGE", "compiled terrain for the origin tile is not loaded"
    end

    local destinationTileY = floor(WORLD_TILE_CENTER - destination.worldY / TILE_SIZE)
    local destinationTileX = floor(WORLD_TILE_CENTER - destination.worldX / TILE_SIZE)
    local destinationTile = mapTiles[destinationTileY .. "_" .. destinationTileX] --- @type LibNavMesh.CompiledTile?
    if not destinationTile then
        return nil, "NO_COVERAGE", "compiled terrain for the destination tile is not loaded"
    end

    -- The walks of a travel link search share their context, and so the leaves and portals it has seen.
    local context = trip and trip.maps[origin.mapID].context or Surface.CreateContext(destination, paces, maxFallHeight, fallTier, sliced, reportProgress)
    local tiles = context.tiles

    -- An endpoint off every floor moves to the nearest one; the route then starts or ends there.
    local requestedOrigin, requestedDestination = origin, destination
    local originLeafKey, destinationLeafKey, originX, originY, destinationX, destinationY, originFloors, destinationFloors
    if originFloor and originFloor > 0 then
        originLeafKey, originX, originY = originFloor, origin.worldX, origin.worldY
        if trip then
            local _, _, placeX, placeY = Surface.LocatePlace(trip, tile, origin, snapRadius) -- Its floods are kept with the place, which may have moved.
            originX, originY = placeX, placeY
        end
    elseif trip then
        tile, originLeafKey, originX, originY, originFloors = Surface.LocatePlace(trip, tile, origin, snapRadius)
    else
        tile, originLeafKey, originX, originY, originFloors = LocateEndpoint(context, tile, origin, snapRadius)
    end
    if not tile then
        return nil, "NO_PATH", format("no walkable surface within %g yd of the origin", snapRadius)
    end --- @cast originLeafKey -nil
    if destinationFloor and destinationFloor > 0 then
        destinationLeafKey, destinationX, destinationY = destinationFloor, destination.worldX, destination.worldY
        if trip then
            local _, _, placeX, placeY = Surface.LocatePlace(trip, destinationTile, destination, snapRadius)
            destinationX, destinationY = placeX, placeY
        end
    elseif trip then
        destinationTile, destinationLeafKey, destinationX, destinationY, destinationFloors = Surface.LocatePlace(trip, destinationTile, destination, snapRadius)
    else
        destinationTile, destinationLeafKey, destinationX, destinationY, destinationFloors = LocateEndpoint(context, destinationTile, destination, snapRadius)
    end
    if not destinationTile then
        return nil, "NO_PATH", format("no walkable surface within %g yd of the destination", snapRadius)
    end --- @cast destinationLeafKey -nil
    if originX ~= origin.worldX or originY ~= origin.worldY then
        origin = { mapID = origin.mapID, worldX = originX, worldY = originY }
    end
    if destinationX ~= destination.worldX or destinationY ~= destination.worldY then
        destination = { mapID = destination.mapID, worldX = destinationX, worldY = destinationY }
    end
    if not trip then
        requestedOrigin, requestedDestination = origin, destination -- A retry on other floors starts from the moved endpoints, which lie on them.
    end
    context.destination = destination
    local originEndpoint = { worldX = origin.worldX, worldY = origin.worldY, leafKey = originLeafKey } --- @type LibNavMesh.SearchEndpoint
    local destinationEndpoint = { worldX = destination.worldX, worldY = destination.worldY, leafKey = destinationLeafKey } --- @type LibNavMesh.SearchEndpoint
    context.endpoints[FIND_PATH_ORIGIN], context.endpoints[FIND_PATH_DESTINATION] = originEndpoint, destinationEndpoint
    -- An endpoint whose floor is set is tried on no other; a retry sets both.
    if originFloor then
        originFloors = destinationFloor == nil and { [0] = originFloor } or nil
    end
    if destinationFloor then
        destinationFloors = originFloor == nil and { [0] = destinationFloor } or nil
    end
    local hasOtherFloors = (originFloors and originFloors[1] or destinationFloors and destinationFloors[1]) ~= nil
    if hasOtherFloors then
        options = {
            groundSpeed = 1 / paces[1], swimSpeed = 1 / swimPace, deepWaterPenalty = paces[3] / paces[2], snapRadius = snapRadius, maxFallHeight = maxFallHeight,
        }
    end
    local originLeaf = GetSearchLeaf(context, originLeafKey)
    local destinationLeaf = GetSearchLeaf(context, destinationLeafKey)
    if not originLeaf or not destinationLeaf then
        return nil, "NO_PATH", "an endpoint triangle is absent or does not name a leaf"
    end

    -- Inside one leaf, walk straight, or around a piece's gaps; a route may still leave a leaf of a slower class and return to it.
    local direct = originLeafKey == destinationLeafKey

    local nodes --- @type integer[]?
    local cost ---@type number?
    local hops, hopClusters, hopCosts, originParent, destinationParent
    local directHops = {} --- @type table<integer, boolean> Hops walked straight on the ground, by the index of their first node.
    local hopPaths ---@type table<integer, LibNavMesh.HopPath>?
    if direct and originLeaf[2] <= context.fastestPace then
        nodes = { FIND_PATH_ORIGIN, FIND_PATH_DESTINATION }
        local deltaX, deltaY = destination.worldX - origin.worldX, destination.worldY - origin.worldY
        cost = sqrt(deltaX * deltaX + deltaY * deltaY) * originLeaf[2]
    elseif hierarchicalMaps[origin.mapID] then
        local originCluster, destinationCluster = originLeaf[1], destinationLeaf[1]
        if trip and Surface.IsWalkRuledOut(context, originCluster, destinationCluster, trip.places[requestedOrigin].floods[false][originLeafKey],
            trip.places[requestedDestination].floods[true][destinationLeafKey]) then
            if hasOtherFloors then --- @cast options -nil
                return Surface.SearchOtherFloors(FindPathCore, requestedOrigin, requestedDestination, originFloors, destinationFloors, sliced, reportProgress, options,
                    "no permitted walking route connects the terrain triangles", trip)
            end
            return nil, "NO_PATH", "no permitted walking route connects the terrain triangles"
        end
        local fromOrigin, toDestination
        fromOrigin, originParent = Surface.FloodEndpoint(context, trip, requestedOrigin, originLeafKey, originCluster, false)
        toDestination, destinationParent = Surface.FloodEndpoint(context, trip, requestedDestination, destinationLeafKey, destinationCluster, true)
        toDestination[FIND_PATH_ORIGIN] = nil -- Another walk may have set it in a flood they share.
        if direct then
            -- Straight across a leaf of a slower class, such as a lake, competes with the ways around it.
            local deltaX, deltaY = destination.worldX - origin.worldX, destination.worldY - origin.worldY
            toDestination[FIND_PATH_ORIGIN] = -sqrt(deltaX * deltaX + deltaY * deltaY) * originLeaf[2]
        end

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
            local originReaches = Surface.GetEndpointHubs(context, originCluster, fromOrigin, false)
            local destinationReachedBy, enterable = Surface.GetEndpointHubs(context, destinationCluster, toDestination, true)
            if not enterable then
                -- Nothing leads to the destination from outside its cluster, such as to a ledge, or from the origin inside it.
                if hasOtherFloors then --- @cast options -nil
                    return Surface.SearchOtherFloors(FindPathCore, requestedOrigin, requestedDestination, originFloors, destinationFloors, sliced, reportProgress, options,
                        "no permitted walking route enters the destination's surroundings", trip)
                end
                return nil, "NO_PATH", "no permitted walking route enters the destination's surroundings"
            end
            linked = HubMasksIntersect(originReaches, destinationReachedBy)
        end

        -- Without a linking hub, any route avoids every hub, which bounds the search that proves there is none.
        hops, hopClusters, hopCosts = SearchClusterGraph(context, originCluster, destinationCluster, fromOrigin, toDestination, not linked)
        if not hops or not hopClusters or not hopCosts then
            if hasOtherFloors then --- @cast options -nil
                return Surface.SearchOtherFloors(FindPathCore, requestedOrigin, requestedDestination, originFloors, destinationFloors, sliced, reportProgress, options,
                    "no permitted walking route connects the terrain triangles", trip)
            end
            return nil, "NO_PATH", "no permitted walking route connects the terrain triangles"
        end
        cost = hopCosts[FIND_PATH_DESTINATION]
    end

    --- Turn the nodes or cluster hops found into a path.
    --- @return LibNavMesh.PathHandle? path
    --- @return LibNavMesh.FindPathErrorCode? errorCode
    --- @return string? message
    local function Refine()
        if hops then --- @cast hopClusters -nil
            nodes, directHops, hopPaths = Surface.ExpandHops(context, hops, hopClusters, hopCosts, originParent, destinationParent)
        end
        if not nodes then
            -- No cluster graph, or a hop could not be walked inside its cluster: search the whole map's portal graph.
            local _, parent = SearchPortalGraph(context, nil, false, FIND_PATH_ORIGIN, FIND_PATH_DESTINATION)
            if not parent[FIND_PATH_DESTINATION] then
                if hasOtherFloors then --- @cast options -nil
                    local path, errorCode, message = Surface.SearchOtherFloors(FindPathCore, origin, destination, originFloors, destinationFloors,
                        sliced, reportProgress, options, "no permitted walking route connects the terrain triangles")
                    return path --[[@as LibNavMesh.PathHandle?]], errorCode, message
                end
                return nil, "NO_PATH", "no permitted walking route connects the terrain triangles"
            end
            local reversed, node = {}, FIND_PATH_DESTINATION
            while node do
                reversed[#reversed + 1] = node
                node = parent[node]
            end
            nodes = {}
            directHops, hopPaths = {}, {}
            for index = #reversed, 1, -1 do
                nodes[#nodes + 1] = reversed[index]
            end
        end

        local route = SmoothPath(Surface.BuildRoute(context, nodes, directHops, hopPaths or {}), context)

        -- Never return a route that leaves the walkable surfaces, other than down its slides.
        local path = {} --- @type LibNavMesh.Waypoints
        local travel = { walked = 0, swum = 0, deep = 0, longestDeep = 0 } --- @type LibNavMesh.RouteTravel
        context.travel = travel
        for index = 1, #route do
            local point = route[index]
            if index > 1 and not Surface.IsRouteSegmentWalkable(context, route[index - 1], point) then
                return nil, "NO_PATH", "the found route failed walkability verification"
            end
            path[index] = { mapID = origin.mapID, worldX = point.worldX, worldY = point.worldY }
        end
        return CreatePathHandle(path, travel.walked * paces[1] + travel.swum * swimPace, travel.longestDeep * swimPace), nil
    end
    if not trip then
        return Refine()
    end

    -- Without a cluster graph only the finished path tells the cost, without the penalties on water.
    if not cost then
        local path, errorCode, message = Refine()
        if not path then
            return nil, errorCode, message
        end
        cost = LibNavMesh.GetPathTime(path)
        return { cost = cost, path = path }
    end
    return {
        cost = cost,
        Refine = function()
            -- Another walk may have been searched since.
            context.endpoints[FIND_PATH_ORIGIN], context.endpoints[FIND_PATH_DESTINATION] = originEndpoint, destinationEndpoint
            context.destination, context.travel = destination, nil
            return Refine()
        end,
    }
end

--- One end of a walk for its lower bound: what the time between a landmark and the end adds to the bounds.
--- @class LibNavMesh.WalkEnd
--- @field worldX number Position on the vertical-on-map axis.
--- @field worldY number Position on the horizontal-on-map axis.
--- @field cluster integer|false Cluster of the position's leaf, or false when its tile is not loaded.
--- @field fromTimes table<integer, number> Share of the bound by the times from each landmark, in seconds; none where it gives no bound.
--- @field toTimes table<integer, number> Share of the bound by the times to each landmark.

--- What a travel link search needs of one map.
--- @class LibNavMesh.TravelMap
--- @field context LibNavMesh.SearchContext State shared by every walk on the map.
--- @field travelLinks LibNavMesh.CompiledTravelLinks? Flights and transport stops of the map; nil when it has none.
--- @field pointCount integer Flight points and stops generated for the map.
--- @field timeScale number Seconds per unit of their times, at the query's paces.

--- Travel links between two nodes, as the route that uses them shows them.
--- @class LibNavMesh.TravelRide
--- @field target integer Node it leads to.
--- @field seconds number Travel time, with the average wait for a transport.
--- @field transport integer? TaxiPath ID of a transport; nil for a flight.

--- State of a search over walks and travel links. Its nodes are the usable flight points and stops from 1 to count, then the origin and the destination.
--- @class LibNavMesh.TravelSearch
--- @field maps table<integer, LibNavMesh.TravelMap> State of each map a walk may be on, by map ID.
--- @field places table<LibNavMesh.WorldPosition, LibNavMesh.TravelPlace> Ends of the walks searched, by position.
--- @field count integer Flight points and stops that may be used.
--- @field positions LibNavMesh.WorldPosition[] Position of each node.
--- @field floors table<integer, integer> Floor of each flight point or stop: its layer piece, or 0 for the ground.
--- @field clusters table<integer, integer|false> Cluster of each node, or false when its tile is not loaded.
--- @field ids integer[] TaxiNodes ID of each flight point, or number of each stop in its loop.
--- @field stored integer[] Index of each flight point or stop in the generated times of its map, from 0.
--- @field links table<integer, LibNavMesh.TravelRide[]> Flights and transports by the node they leave.
--- @field costs table<integer, number> Seconds of each walk, by from * (count + 3) + to: a lower bound until the walk is searched, huge when there is none.
--- @field walks table<integer, LibNavMesh.Walk> Walks searched, by the same key.
--- @field fastestPace number Seconds per yard at the query's fastest pace.
--- @field options LibNavMesh.PathOptions Options of the query, with every speed set.

--- Return an end of a walk at the origin or the destination, with the times to and from landmarks its entrances give it.
--- @param trip LibNavMesh.TravelSearch Search state, with the endpoint located.
--- @param position LibNavMesh.WorldPosition Origin or destination as requested.
--- @param reverse boolean Whether it is the destination.
--- @return LibNavMesh.WalkEnd walkEnd
function Surface.GetEndpointWalkEnd(trip, position, reverse)
    local context, place = trip.maps[position.mapID].context, trip.places[position]
    local cluster = Surface.GetLeafCluster(place.leafKey)
    local fromTimes, toTimes = {}, {}
    local walkEnd = { worldX = place.worldX, worldY = place.worldY, cluster = cluster, fromTimes = fromTimes, toTimes = toTimes } --- @type LibNavMesh.WalkEnd
    local landmarks, block = mapLandmarks[position.mapID], GetClusterBlock(context.tiles, cluster)
    -- A walk may use another floor under the endpoint, whose entrances are not known here.
    if place.otherFloors or not landmarks or landmarks.tiles ~= mapTileCounts[position.mapID] or not block then
        return walkEnd
    end

    context.endpoints[reverse and FIND_PATH_DESTINATION or FIND_PATH_ORIGIN] = { worldX = place.worldX, worldY = place.worldY, leafKey = place.leafKey }
    context.destination = position
    local costs = Surface.FloodEndpoint(context, trip, position, place.leafKey, cluster, reverse)
    local unit = Surface.GetStoredTimeScale(context.paces) * landmarks.unit
    local noWay, entranceBytes = LANDMARK.NO_WAY, landmarks.count * LANDMARK.ENTRANCE_BYTES
    local times = block.times --[[@as string]]
    for landmark = 1, landmarks.count do
        local fromBest, toBest = huge, huge
        local offset = block.timesOffset + (landmark - 1) * LANDMARK.ENTRANCE_BYTES
        for index = 1, #block.keys do
            local cost = costs[block.keys[index]]
            if cost then
                local fromTime, toTime = ReadUInt16(times, offset), ReadUInt16(times, offset + 2)
                if reverse then
                    fromBest = min(fromBest, fromTime < noWay and fromTime * unit - cost or huge)
                    toBest = min(toBest, toTime < noWay and -cost - toTime * unit or -huge)
                else
                    fromBest = min(fromBest, fromTime < noWay and -cost - fromTime * unit or -huge)
                    toBest = min(toBest, toTime < noWay and toTime * unit - cost or huge)
                end
            end
            offset = offset + entranceBytes
        end
        -- The times are rounded to the nearest unit, so each end gives up half of one.
        fromTimes[landmark] = fromBest > -huge and fromBest < huge and fromBest - unit / 2 or nil
        toTimes[landmark] = toBest > -huge and toBest < huge and toBest - unit / 2 or nil
    end
    return walkEnd
end

--- Return the ends of the walks to and from a flight point or stop, with its stored times to and from landmarks.
--- @param trip LibNavMesh.TravelSearch Search state.
--- @param node integer Node of the flight point or stop.
--- @return LibNavMesh.WalkEnd arriving End of the walks to it.
--- @return LibNavMesh.WalkEnd leaving End of the walks from it.
function Surface.GetStopWalkEnds(trip, node)
    local position, floorKey = trip.positions[node], trip.floors[node]
    local map = trip.maps[position.mapID]
    local cluster = false --- @type integer|false
    if floorKey > 0 then
        cluster = Surface.GetLeafCluster(floorKey)
    else
        local tileY = floor(WORLD_TILE_CENTER - position.worldY / TILE_SIZE)
        local tileX = floor(WORLD_TILE_CENTER - position.worldX / TILE_SIZE)
        local tileIndex = tileY * WORLD_TILES_PER_AXIS + tileX
        local tile = map.context.tiles[tileIndex]
        if tile then
            local cellX = max(0, min(TILE_LAST_CELL, floor((position.worldY - tile.originX) / (2 * TILE_GRID_STEP))))
            local cellZ = max(0, min(TILE_LAST_CELL, floor((position.worldX - tile.originZ) / (2 * TILE_GRID_STEP))))
            local _, leafX, leafZ = GetAdaptiveCell(tile, cellX, cellZ)
            cluster = Surface.GetLeafCluster(Surface.GetNodeLeafKey(tileIndex, leafX, leafZ, 0))
        end
    end

    local arriving = { worldX = position.worldX, worldY = position.worldY, cluster = cluster, fromTimes = {}, toTimes = {} } --- @type LibNavMesh.WalkEnd
    local leaving = { worldX = position.worldX, worldY = position.worldY, cluster = cluster, fromTimes = {}, toTimes = {} } --- @type LibNavMesh.WalkEnd
    local landmarks = mapLandmarks[position.mapID]
    local landmarkCount = #map.travelLinks.landmarkTimes / map.pointCount / FLIGHT.LANDMARK_BYTES
    if landmarks and landmarks.count == landmarkCount then
        local times, noWay, timeScale = map.travelLinks.landmarkTimes, LANDMARK.NO_WAY, map.timeScale
        local offset = trip.stored[node] * landmarkCount * FLIGHT.LANDMARK_BYTES
        for landmark = 1, landmarkCount do
            local toPoint, aroundToLandmark = ReadUInt16(times, offset), ReadUInt16(times, offset + 2)
            local landmarkToAround, toLandmark = ReadUInt16(times, offset + 4), ReadUInt16(times, offset + 6)
            arriving.fromTimes[landmark] = toPoint < noWay and toPoint * timeScale or nil
            arriving.toTimes[landmark] = aroundToLandmark < noWay and -aroundToLandmark * timeScale or nil
            leaving.fromTimes[landmark] = landmarkToAround < noWay and -landmarkToAround * timeScale or nil
            leaving.toTimes[landmark] = toLandmark < noWay and toLandmark * timeScale or nil
            offset = offset + FLIGHT.LANDMARK_BYTES
        end
    end
    return arriving, leaving
end

--- Return the least time a walk can take: the straight line's, or what a landmark tells of a walk that leaves its cluster.
--- @param trip LibNavMesh.TravelSearch Search state.
--- @param from LibNavMesh.WalkEnd Start of the walk.
--- @param to LibNavMesh.WalkEnd End of the walk.
--- @return number seconds
function Surface.GetWalkBound(trip, from, to)
    local deltaX, deltaY = to.worldX - from.worldX, to.worldY - from.worldY
    local bound = sqrt(deltaX * deltaX + deltaY * deltaY) * trip.fastestPace
    if from.cluster ~= to.cluster then
        for landmark, time in pairs(from.fromTimes) do
            bound = max(bound, time + (to.fromTimes[landmark] or -huge))
        end
        for landmark, time in pairs(from.toTimes) do
            bound = max(bound, time + (to.toTimes[landmark] or -huge))
        end
    end
    return bound
end

--- Add the flights between the flight points a query may use to its travel links.
--- @param mapID integer Map of the flights.
--- @param travelLinks LibNavMesh.CompiledTravelLinks Travel links of the map.
--- @param known table<integer, boolean> Flight points that may be used, by TaxiNodes ID.
--- @param AddNode fun(id: integer, position: LibNavMesh.WorldPosition, floorKey: integer, stored: integer): integer Add a node and return it.
--- @param links table<integer, LibNavMesh.TravelRide[]> Travel links by the node they leave.
function Surface.AddFlights(mapID, travelLinks, known, AddNode, links)
    local list, points = travelLinks.flights, travelLinks.flightPoints
    local used, nodes = {}, {} --- @type table<integer, boolean>, table<integer, integer>
    for index = 1, #list, FLIGHT.FIELDS do
        local from, to = list[index], list[index + 1]
        if known[from] and known[to] then
            used[from], used[to] = true, true
        end
    end
    for index = 1, #points, FLIGHT.POINT_FIELDS do
        local id = points[index]
        if used[id] then
            nodes[id] = AddNode(id, { mapID = mapID, worldX = points[index + 1], worldY = points[index + 2] }, points[index + 3], (index - 1) / FLIGHT.POINT_FIELDS)
        end
    end
    for index = 1, #list, FLIGHT.FIELDS do
        local from, to = nodes[list[index]], nodes[list[index + 1]]
        if from and to then
            local rides = links[from]
            rides[#rides + 1] = { target = to, seconds = list[index + 2] / FLIGHT.SPEED }
        end
    end
end

--- Add the transports a faction may use to the travel links of a query: a ride from each stop to every other of the loop, so that a player
--- who stays aboard past a stop waits only once.
--- @param faction "Alliance"|"Horde"|"All" Faction of the player, or "All" for every transport in a debug query.
--- @param AddNode fun(id: integer, position: LibNavMesh.WorldPosition, floorKey: integer, stored: integer): integer Add a node and return it.
--- @param links table<integer, LibNavMesh.TravelRide[]> Travel links by the node they leave.
function Surface.AddTransports(faction, AddNode, links)
    local loops = {} --- @type table<integer, { count: integer, found: integer, [integer]: { mapID: integer, travelLinks: LibNavMesh.CompiledTravelLinks, index: integer } }>
    for mapID, travelLinks in pairs(mapTravelLinks) do
        local stops = travelLinks.transportStops
        for index = 1, compiledTiles[mapID] and #stops or 0, TRANSPORT.STOP_FIELDS do
            local path = stops[index]
            local user = TRANSPORT.FACTIONS[path]
            if user and (user == faction or user == "Neutral" or faction == "All") then
                local loop = loops[path] or { count = stops[index + 2], found = 0 }
                loops[path] = loop
                loop.found, loop[stops[index + 1]] = loop.found + 1, { mapID = mapID, travelLinks = travelLinks, index = index }
            end
        end
    end

    for path, loop in pairs(loops) do
        -- Without the data of all its maps, the time of the loop is not known.
        if loop.found == loop.count then
            local nodes, wait = {}, 0
            for number = 1, loop.count do
                local stops, index = loop[number].travelLinks.transportStops, loop[number].index
                nodes[number] = AddNode(number, { mapID = loop[number].mapID, worldX = stops[index + 3], worldY = stops[index + 4] }, stops[index + 5],
                    #loop[number].travelLinks.flightPoints / FLIGHT.POINT_FIELDS + (index - 1) / TRANSPORT.STOP_FIELDS)
                wait = wait + (stops[index + 6] / TRANSPORT.SPEED + TRANSPORT.RAMP_SECONDS + stops[index + 7]) / 2
            end
            for number = 1, loop.count do
                local rides, seconds, current = links[nodes[number]], wait, number
                for _ = 2, loop.count do
                    local stops, index = loop[current].travelLinks.transportStops, loop[current].index
                    seconds = seconds + stops[index + 6] / TRANSPORT.SPEED + TRANSPORT.RAMP_SECONDS + (current ~= number and stops[index + 7] or 0)
                    current = current % loop.count + 1
                    rides[#rides + 1] = { target = nodes[current], seconds = seconds, transport = path }
                end
            end
        end
    end
end

--- Start a search over walks and the travel links a query may use.
--- @param origin LibNavMesh.WorldPosition Route origin.
--- @param destination LibNavMesh.WorldPosition Route destination.
--- @param options LibNavMesh.PathOptions Options of the query, with flight points or a faction.
--- @param sliced boolean Whether to yield during the search.
--- @param reportProgress? boolean Whether to include progress data in yields.
--- @return LibNavMesh.TravelSearch? trip Nil when no travel link can be used or the query is not valid, which the walking search then reports.
--- @return LibNavMesh.FindPathErrorCode? errorCode Failure code when an endpoint has no place to walk from or to.
--- @return string? message Diagnostic failure message.
function Surface.StartTravelSearch(origin, destination, options, sliced, reportProgress)
    local valid = IsValidWorldPosition(origin) and IsValidWorldPosition(destination)
    local originTiles, destinationTiles = valid and compiledTiles[origin.mapID], valid and compiledTiles[destination.mapID]
    local originTile = originTiles and originTiles[floor(WORLD_TILE_CENTER - origin.worldY / TILE_SIZE) .. "_" .. floor(WORLD_TILE_CENTER - origin.worldX / TILE_SIZE)]
    local destinationTile = destinationTiles
        and destinationTiles[floor(WORLD_TILE_CENTER - destination.worldY / TILE_SIZE) .. "_" .. floor(WORLD_TILE_CENTER - destination.worldX / TILE_SIZE)]
    local snapRadius = options.snapRadius or ENDPOINT_SNAP_RADIUS
    local paces, swimPace = Surface.GetPaces(options)
    local maxFallHeight, fallTier = Surface.GetFallLimit(options)
    if not valid or not IsFiniteNumber(snapRadius) or snapRadius < 0 or not paces or not maxFallHeight then
        return nil
    elseif not originTile or not destinationTile then
        return nil, "NO_COVERAGE", "compiled terrain for the " .. (originTile and "destination" or "origin") .. " tile is not loaded"
    end

    local positions, floors, ids, stored, links, count = {}, {}, {}, {}, {}, 0
    local function AddNode(id, position, floorKey, storedIndex)
        count = count + 1
        ids[count], positions[count], floors[count], stored[count], links[count] = id, position, floorKey, storedIndex, {}
        return count
    end
    if options.faction then
        Surface.AddTransports(options.faction, AddNode, links)
    end
    local known = options.flightPoints
    if known then
        -- Without a transport, no flight of another map can be reached.
        local hasTransports = count > 0
        for mapID, travelLinks in pairs(mapTravelLinks) do
            if compiledTiles[mapID] and (hasTransports or (mapID == origin.mapID and mapID == destination.mapID)) then
                Surface.AddFlights(mapID, travelLinks, known, AddNode, links)
            end
        end
    end
    if count == 0 then
        return nil
    end

    local originNode, destinationNode, stride = count + 1, count + 2, count + 3
    positions[originNode], positions[destinationNode] = origin, destination
    local maps = {} --- @type table<integer, LibNavMesh.TravelMap>
    for node = 1, destinationNode do
        local mapID = positions[node].mapID
        if not maps[mapID] then
            local travelLinks = mapTravelLinks[mapID]
            maps[mapID] = {
                context = Surface.CreateContext(positions[node], paces, maxFallHeight, fallTier, sliced, reportProgress),
                travelLinks = travelLinks,
                pointCount = travelLinks and sqrt(#travelLinks.walkTimes / FLIGHT.WALK_BYTES) or 0,
                timeScale = travelLinks and Surface.GetStoredTimeScale(paces) * travelLinks.timeUnit / 1000 or 0,
            }
        end
    end

    local costs = {} --- @type table<integer, number>
    --- @type LibNavMesh.TravelSearch
    local trip = {
        maps = maps,
        places = {},
        count = count,
        positions = positions,
        floors = floors,
        clusters = {},
        ids = ids,
        stored = stored,
        links = links,
        costs = costs,
        walks = {},
        fastestPace = min(paces[1], paces[2]),
        -- Speeds are read once, so that every walk gets the same ones.
        options = {
            groundSpeed = 1 / paces[1], swimSpeed = 1 / swimPace, deepWaterPenalty = paces[3] / paces[2], snapRadius = snapRadius, maxFallHeight = maxFallHeight,
        },
    }
    for which = 1, 2 do
        if not Surface.LocatePlace(trip, which == 1 and originTile or destinationTile, which == 1 and origin or destination, snapRadius) then
            return nil, "NO_PATH", format("no walkable surface within %g yd of the %s", snapRadius, which == 1 and "origin" or "destination")
        end
    end

    local leaving, arriving = Surface.GetEndpointWalkEnd(trip, origin, false), Surface.GetEndpointWalkEnd(trip, destination, true)
    trip.clusters[originNode], trip.clusters[destinationNode] = leaving.cluster, arriving.cluster
    -- No walk leads to another map.
    costs[originNode * stride + destinationNode] = origin.mapID == destination.mapID and Surface.GetWalkBound(trip, leaving, arriving) or huge
    for node = 1, count do
        local stopArriving, stopLeaving = Surface.GetStopWalkEnds(trip, node)
        local mapID = positions[node].mapID
        trip.clusters[node] = stopArriving.cluster
        costs[originNode * stride + node] = mapID == origin.mapID and Surface.GetWalkBound(trip, leaving, stopArriving) or huge
        costs[node * stride + destinationNode] = mapID == destination.mapID and Surface.GetWalkBound(trip, stopLeaving, arriving) or huge
    end
    return trip
end

--- Find the fastest route of a travel link search by the costs known so far.
--- A walk leads to a travel link or to the destination, never to another walk: two walks are no faster than the one between their ends, and
--- by the rounding of costs could seem so. A flight point or stop walked to is therefore told apart from one arrived at.
--- @param trip LibNavMesh.TravelSearch Search state.
--- @return integer[]? route Nodes from the origin to the destination, or nil when there is no route.
--- @return table<integer, LibNavMesh.TravelRide> ridden The travel link that reaches each node of the route, by its place; none for a walk.
function Surface.SolveTravelSearch(trip)
    local count, costs, links, positions = trip.count, trip.costs, trip.links, trip.positions
    local originNode, destinationNode, stride = count + 1, count + 2, count + 3
    -- States are the nodes, reached on foot, then the flight points and stops again, arrived at by a travel link.
    local landed = destinationNode
    local times, parents, closed = { [originNode] = 0 }, {}, {} --- @type table<integer, number>, table<integer, integer>, table<integer, boolean>
    local rides = {} --- @type table<integer, LibNavMesh.TravelRide> Travel link that reaches each state.
    while true do
        local state, time = nil, huge --- @type integer?, number
        for candidate = 1, landed + count do
            local candidateTime = times[candidate]
            if candidateTime and candidateTime < time and not closed[candidate] then
                state, time = candidate, candidateTime
            end
        end
        if not state then
            return nil, {}
        elseif state == destinationNode then
            break
        end
        closed[state] = true
        local node = state > landed and state - landed or state

        local leaving = links[node]
        for index = 1, leaving and #leaving or 0 do
            local ride = leaving[index]
            local target, total = landed + ride.target, time + ride.seconds
            if total < (times[target] or huge) then
                times[target], parents[target], rides[target] = total, state, ride
            end
        end
        if state >= originNode then
            for target = 1, destinationNode do
                if target ~= node and target ~= originNode then
                    local key = node * stride + target
                    local cost = costs[key]
                    if not cost then
                        cost = huge
                        if positions[node].mapID == positions[target].mapID then
                            local map = trip.maps[positions[node].mapID]
                            local units = ReadUInt16(map.travelLinks.walkTimes, (trip.stored[node] * map.pointCount + trip.stored[target]) * FLIGHT.WALK_BYTES)
                            cost = units < LANDMARK.NO_WAY and units * map.timeScale or huge
                        end
                        costs[key] = cost
                    end
                    if time + cost < (times[target] or huge) then
                        times[target], parents[target] = time + cost, state
                    end
                end
            end
        end
    end

    local states = {} --- @type integer[]
    local state = destinationNode --- @type integer?
    while state do
        tinsert(states, 1, state)
        state = parents[state]
    end
    local route, ridden = {}, {}
    for index = 1, #states do
        state = states[index]
        route[index], ridden[index] = state > landed and state - landed or state, rides[state]
    end
    return route, ridden
end

--- Return whether the hubs prove that no walk joins two nodes of a travel link search, by what is known of them so far.
--- @param trip LibNavMesh.TravelSearch Search state.
--- @param from integer Node the walk leaves.
--- @param to integer Node it leads to.
--- @return boolean ruledOut
function Surface.IsNodeWalkRuledOut(trip, from, to)
    if not hierarchicalMaps[trip.positions[to].mapID] then
        return false
    end

    local floods = {} --- @type table<integer, table[]>
    for which = 1, 2 do
        local node = which == 1 and from or to
        local place, floorKey = trip.places[trip.positions[node]], trip.floors[node]
        -- A walk may use any floor under the origin or the destination, so the flood of one of several proves nothing.
        if place and (floorKey or not place.otherFloors) then
            floods[which] = place.floods[which == 2][floorKey and floorKey > 0 and floorKey or place.leafKey]
        end
    end
    local originCluster, destinationCluster = trip.clusters[from], trip.clusters[to]
    local context = trip.maps[trip.positions[to].mapID].context
    return originCluster and destinationCluster and Surface.IsWalkRuledOut(context, originCluster, destinationCluster, floods[1], floods[2]) or false
end

--- Rule out the other walks from the origin or to the destination, once one of them is ruled out.
--- An endpoint cut off from one flight point or stop is often cut off from most, and ruling out one walk per solving of the graph made
--- the solving the largest cost of a query without a route.
--- @param trip LibNavMesh.TravelSearch Search state.
--- @param from integer Node the walk just ruled out leaves.
--- @param to integer Node it leads to.
function Surface.RuleOutEndpointWalks(trip, from, to)
    local count, costs, walks = trip.count, trip.costs, trip.walks
    local originNode, destinationNode, stride = count + 1, count + 2, count + 3
    for node = 1, count do
        local departure, arrival = originNode * stride + node, node * stride + destinationNode
        if from == originNode and costs[departure] < huge and not walks[departure] and Surface.IsNodeWalkRuledOut(trip, originNode, node) then
            costs[departure] = huge
        end
        if to == destinationNode and costs[arrival] < huge and not walks[arrival] and Surface.IsNodeWalkRuledOut(trip, node, destinationNode) then
            costs[arrival] = huge
        end
    end
end

--- Join the walks and travel links of a route into one path. Flights taken one after another become one travel link, as the game flies them.
--- @param trip LibNavMesh.TravelSearch Search state, with every walk of the route refined.
--- @param route integer[] Nodes from the origin to the destination.
--- @param ridden table<integer, LibNavMesh.TravelRide> The travel link that reaches each node, by its place in the route.
--- @return LibNavMesh.PathHandle path
function Surface.JoinTravelRoute(trip, route, ridden)
    local waypoints, seconds, deepWaterSeconds = {}, 0, 0 --- @type LibNavMesh.Waypoints, number, number
    for index = 2, #route do
        local from, to, ride = route[index - 1], route[index], ridden[index]
        if ride then
            local boarding = waypoints[#waypoints]
            if boarding.travelLink then
                boarding.travelLink.to = trip.ids[to]
            else
                boarding.travelLink = { type = ride.transport and "transport" or "flight", from = trip.ids[from], to = trip.ids[to], transport = ride.transport }
            end
            seconds = seconds + ride.seconds
        else
            local record = pathRecords[trip.walks[from * (trip.count + 3) + to].path]
            for point = 1, #record.waypoints do
                waypoints[#waypoints + 1] = record.waypoints[point]
            end
            seconds, deepWaterSeconds = seconds + record.seconds, max(deepWaterSeconds, record.deepWaterSeconds)
        end
    end
    return CreatePathHandle(waypoints, seconds, deepWaterSeconds)
end

--- Find a route on foot, or with the flights and transports the caller allows.
--- With these, the fastest route is sought in a small graph of travel links and walks. A walk starts with a lower bound, and is searched only
--- once a fastest route uses it, until one has none left to search.
--- @param search function FindPathCore.
--- @param origin LibNavMesh.WorldPosition Route origin.
--- @param destination LibNavMesh.WorldPosition Route destination.
--- @param options LibNavMesh.PathOptions? Options of the query.
--- @param sliced boolean Whether to yield during the search.
--- @param reportProgress? boolean Whether to include progress data in yields.
--- @return LibNavMesh.PathHandle? path Opaque path handle on success.
--- @return LibNavMesh.FindPathErrorCode? errorCode Stable failure code.
--- @return string? message Diagnostic failure message.
function Surface.FindRoute(search, origin, destination, options, sliced, reportProgress)
    local trip, errorCode, message ---@type LibNavMesh.TravelSearch?, LibNavMesh.FindPathErrorCode?, string?
    if type(options) == "table" and (options.flightPoints ~= nil or options.faction ~= nil) then
        if options.flightPoints ~= nil and type(options.flightPoints) ~= "table" then
            return nil, "INVALID_ARGUMENT", "flightPoints must be a table with TaxiNodes IDs as keys"
        elseif options.faction ~= nil and options.faction ~= "Alliance" and options.faction ~= "Horde"
            and not (LibNavMesh.DEBUG and options.faction == "All") then
            return nil, "INVALID_ARGUMENT", "faction must be \"Alliance\" or \"Horde\""
        end
        trip, errorCode, message = Surface.StartTravelSearch(origin, destination, options, sliced, reportProgress)
        if errorCode then
            return nil, errorCode, message
        end
    end
    if not trip then
        return search(origin, destination, options, sliced, reportProgress)
    end

    local costs, walks, positions, floors, stride = trip.costs, trip.walks, trip.positions, trip.floors, trip.count + 3
    while true do
        local route, ridden = Surface.SolveTravelSearch(trip)
        if not route then
            return nil, "NO_PATH", "no permitted route connects the endpoints, on foot or by travel links"
        end

        -- Rule walks out before any is searched: one that does not exist would waste the searches of the others.
        local settled = true
        for index = 2, #route do
            local from, to = route[index - 1], route[index]
            local key = from * stride + to
            if not ridden[index] and not walks[key] and Surface.IsNodeWalkRuledOut(trip, from, to) then
                costs[key], settled = huge, false
                Surface.RuleOutEndpointWalks(trip, from, to)
            end
        end

        -- Search the first walk that is still a bound; once there is none, refine the walks, any of which may still fail.
        for refining = 0, 1 do
            for index = 2, settled and #route or 0 do
                local from, to = route[index - 1], route[index]
                local key = from * stride + to
                if not ridden[index] and refining == 0 and not walks[key] then
                    local walk = search(positions[from], positions[to], trip.options, sliced, reportProgress, floors[from], floors[to], trip)
                    walks[key], costs[key] = walk, walk and walk.cost or huge
                    settled = false
                    break
                elseif not ridden[index] and refining == 1 and not walks[key].path then
                    walks[key].path = walks[key].Refine()
                    if not walks[key].path then
                        walks[key], costs[key] = nil, huge
                        settled = false
                        break
                    end
                end
            end
        end
        if settled then
            return Surface.JoinTravelRoute(trip, route, ridden)
        end
    end
end

------------------------------------------------------------------------------------------------------------------------
-- Public path API
------------------------------------------------------------------------------------------------------------------------

--- Find a route across the compiled tiles of a map, or of several that transports join, in a single call.
--- Long routes can exceed the client's script time limit; prefer FindPathAsync for them.
--- @param origin LibNavMesh.WorldPosition Route origin.
--- @param destination LibNavMesh.WorldPosition Route destination.
--- @param options LibNavMesh.PathOptions? Speeds and other options of the query.
--- @return LibNavMesh.PathHandle? path Opaque path handle on success.
--- @return LibNavMesh.FindPathErrorCode? errorCode Stable failure code.
--- @return string? message Diagnostic failure message.
function LibNavMesh.FindPath(origin, destination, options)
    return Surface.FindRoute(FindPathCore, origin, destination, options, false, false)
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
        -- A yield carries the expanded count and the straight-line distance to the goal; the end carries the search's results.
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
--- @param callback fun(path: LibNavMesh.PathHandle?, errorCode: LibNavMesh.FindPathErrorCode?, message: string?) Called once when the search finishes.
--- @param progressCallback? fun(expanded: integer, distanceToGoal: number) Called at most once per second with search count and straight-line distance.
--- @param options? LibNavMesh.PathOptions Speeds and other options of the query.
function LibNavMesh.FindPathAsync(origin, destination, callback, progressCallback, options)
    asyncSearches[#asyncSearches + 1] = {
        thread = cocreate(function() return Surface.FindRoute(FindPathCore, origin, destination, options, true, progressCallback ~= nil) end),
        callback = callback,
        progressCallback = progressCallback,
        nextProgressAt = progressCallback and DebugProfileStop() + ASYNC_PROGRESS_INTERVAL_MS or 0,
    }
    asyncDriver = asyncDriver or CreateFrame("Frame")
    asyncDriver:SetScript("OnUpdate", RunAsyncSearches)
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

------------------------------------------------------------------------------------------------------------------------
-- Debugging and testing region
------------------------------------------------------------------------------------------------------------------------
if LibNavMesh.DEBUG then
    --- A user-built debug path made of UI-map waypoints, routed leg by leg with FindPath.
    --- @class LibNavMesh.DebugPath
    --- @field id integer Path index shown in listings.
    --- @field waypoints LibNavMesh.WorldPosition[] Waypoints in insertion order.
    --- @field closed boolean Whether further waypoints are rejected.
    --- @field mode "async"|"sync" Debug routing mode.
    --- @field options LibNavMesh.PathOptions? Options of its searches, with the flight points it may use and the faction.
    --- @field display LibNavMesh.PathDisplayHandle? Overlay of the routed legs.
    --- @field route LibNavMesh.Waypoints? Last successfully displayed route.
    --- @field refreshToken integer? Identifies the latest routing request so stale results are dropped.

    local debugPaths = {}       --- @type table<integer, LibNavMesh.DebugPath> Debug paths by ID.
    local nextDebugPathID = 1   -- ID of the next debug path created.
    local currentDebugPath      --- @type LibNavMesh.DebugPath? Path that new waypoints are added to.

    -- Displayed debug paths on the minimap. The block keeps its locals out of the main chunk's count, which is at Lua 5.1's limit of 200.
    do
        local cos = math.cos
        local sin = math.sin
        local GetCVar = _G.GetCVar
        local GetPlayerFacing = _G.GetPlayerFacing
        local GetViewRadius = C_Minimap and C_Minimap.GetViewRadius
        local LINE_THICKNESS = 2 -- Width of the route lines, in UI units.
        local lines = {} --- @type Line[] Reusable route lines.

        --- Draw the part of every displayed debug path around the player on the minimap.
        --- @param view Frame Frame covering the minimap.
        local function DrawMinimap(view)
            local lineCount = 0
            local playerX, playerY, _, playerMapID = UnitPosition("player")
            local radius = GetViewRadius()
            local facing = GetCVar("rotateMinimap") == "1" and GetPlayerFacing() or 0
            if playerX and radius and radius > 0 then
                local scale = view:GetWidth() / 2 / radius
                local cosFacing, sinFacing = cos(facing) * scale, sin(facing) * scale
                for _, debugPath in pairs(debugPaths) do
                    local route = debugPath.route or {}
                    for index = 2, #route do
                        local start, finish = route[index - 1], route[index]
                        if start.mapID == playerMapID and finish.mapID == playerMapID then
                            -- Clip the segment to the circle of the minimap's view, in yards north and west of the player.
                            local north, west = start.worldX - playerX, start.worldY - playerY
                            local deltaNorth, deltaWest = finish.worldX - start.worldX, finish.worldY - start.worldY
                            local lengthSquared = deltaNorth * deltaNorth + deltaWest * deltaWest
                            local half = north * deltaNorth + west * deltaWest
                            local discriminant = half * half - lengthSquared * (north * north + west * west - radius * radius)
                            if lengthSquared > 0 and discriminant > 0 then
                                local root = sqrt(discriminant)
                                local first, last = max(0, (-half - root) / lengthSquared), min(1, (-half + root) / lengthSquared)
                                if first < last then
                                    lineCount = lineCount + 1
                                    local line = lines[lineCount]
                                    if not line then
                                        line = view:CreateLine(nil, "OVERLAY")
                                        line:SetThickness(LINE_THICKNESS)
                                        lines[lineCount] = line
                                    end
                                    line:SetColorTexture(unpack(start.travelLink and PATH_OVERLAY.TRAVEL_LINK_COLOR or PATH_OVERLAY.COLOR))
                                    local startNorth, startWest = north + deltaNorth * first, west + deltaWest * first
                                    local endNorth, endWest = north + deltaNorth * last, west + deltaWest * last
                                    line:SetStartPoint("CENTER", view, startNorth * sinFacing - startWest * cosFacing, startNorth * cosFacing + startWest * sinFacing)
                                    line:SetEndPoint("CENTER", view, endNorth * sinFacing - endWest * cosFacing, endNorth * cosFacing + endWest * sinFacing)
                                    line:Show()
                                end
                            end
                        end
                    end
                end
            end

            for index = lineCount + 1, #lines do
                lines[index]:Hide()
            end
        end

        local minimap = _G["Minimap"] --- @type Frame?
        if minimap and GetViewRadius then
            local view = CreateFrame("Frame", nil, minimap)
            view:SetAllPoints(minimap)
            view:SetScript("OnUpdate", DrawMinimap)
        end
    end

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
        local routeLength, routeSeconds, deepWaterSeconds = 0, 0, 0
        local mode = debugPath.mode
        local searchMilliseconds = 0
        local startedAt = DebugProfileStop()
        local function RouteLeg(leg)
            if token ~= debugPath.refreshToken then
                return -- superseded by a newer edit
            end

            if leg >= #waypoints then
                local handle, errorCode, message = LibNavMesh.ShowPath(CreatePathHandle(route, routeSeconds, deepWaterSeconds))
                if not handle then
                    print(format("LibNavMesh path %d: overlay failed: %s: %s", debugPath.id, tostring(errorCode), tostring(message)))
                    return
                end
                debugPath.display = handle
                debugPath.route = route
                print(format("LibNavMesh path %d: routed %d legs, %d points, %.1f yd planar, %.1f s of travel; found in %.0f ms. Open the World Map to view it.",
                    debugPath.id, #waypoints - 1, #route, routeLength, routeSeconds, DebugProfileStop() - startedAt))
                for _, waypoint in ipairs(route) do
                    if waypoint.travelLink then
                        local link = waypoint.travelLink --[[@as LibNavMesh.TravelLink]]
                        if link.type == "flight" then
                            print(format("LibNavMesh path %d: flies from flight point %d to %d.", debugPath.id, link.from, link.to))
                        else
                            print(format("LibNavMesh path %d: takes transport %d from stop %d to %d, boarding on map %d at %.1f, %.1f.", debugPath.id, link.transport, link.from,
                                link.to, waypoint.mapID, waypoint.worldX, waypoint.worldY))
                        end
                    end
                end
                if deepWaterSeconds > 0 then
                    print(format("LibNavMesh path %d: swims through deep water for up to %.1f s at a time; fatigue kills after about a minute.",
                        debugPath.id, deepWaterSeconds))
                end
                if mode == "sync" then
                    print(format("LibNavMesh path %d: sync search took %.0f ms without frame scheduling.", debugPath.id, searchMilliseconds))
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
                local legSeconds, legDeepWaterSeconds = LibNavMesh.GetPathTime(legPath)
                routeSeconds = routeSeconds + legSeconds
                deepWaterSeconds = max(deepWaterSeconds, legDeepWaterSeconds --[[@as number]])
                for index = 2, #legWaypoints do
                    local previous, waypoint = route[#route], legWaypoints[index]
                    local deltaX, deltaY = waypoint.worldX - previous.worldX, waypoint.worldY - previous.worldY
                    routeLength = routeLength + (waypoint.mapID == previous.mapID and sqrt(deltaX * deltaX + deltaY * deltaY) or 0)
                    route[#route + 1] = waypoint
                end
                RouteLeg(leg + 1)
            end

            if mode == "async" then
                LibNavMesh.FindPathAsync(waypoints[leg], waypoints[leg + 1], FinishLeg, function(expanded, distanceToGoal)
                    if token == debugPath.refreshToken then
                        print(format("LibNavMesh path %d: leg %d/%d: searched %d triangles; search point %.0f yd from goal (straight line); %.1f s elapsed...",
                            debugPath.id, leg, #waypoints - 1, expanded, distanceToGoal, (DebugProfileStop() - startedAt) / 1000))
                    end
                end, debugPath.options)
            else
                local legStartedAt = DebugProfileStop()
                local legPath, errorCode, message = LibNavMesh.FindPath(waypoints[leg], waypoints[leg + 1], debugPath.options)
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

    --- Parse the flight points of a command.
    --- @param arguments string[] Arguments of the command.
    --- @param first integer Index of the first one that names flight points: "all", "none" or TaxiNodes IDs.
    --- @return table<integer, boolean>? flightPoints Nil when the arguments are not valid.
    --- @return integer count Flight points named.
    local function ParseFlightPoints(arguments, first)
        local flightPoints, count = {}, 0
        local keyword = lower(arguments[first] or "")
        if keyword == "" or ((keyword == "all" or keyword == "none") and arguments[first + 1]) then
            return nil, 0
        elseif keyword == "all" then
            for _, travelLinks in pairs(mapTravelLinks) do
                for index = 1, #travelLinks.flightPoints, FLIGHT.POINT_FIELDS do
                    flightPoints[travelLinks.flightPoints[index]], count = true, count + 1
                end
            end
        elseif keyword ~= "none" then
            for index = first, #arguments do
                local id = tonumber(arguments[index])
                if not id then
                    return nil, 0
                end
                flightPoints[id], count = true, count + 1
            end
        end
        return flightPoints, count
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
            print(format("LibNavMesh path %d created and selected. Add waypoints with /libnavmesh path add [uiMapId] [x] [y] or add world [mapID] <worldX> <worldY>.", debugPath.id))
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

            local mapID, worldX, worldY
            if lower(arguments[2] or "") == "world" then
                worldX, worldY = tonumber(arguments[#arguments - 1]), tonumber(arguments[#arguments])
                if #arguments == 4 then
                    -- Without a map ID, use the world map the player is on.
                    local _, _, _, playerMapID = UnitPosition("player")
                    mapID = playerMapID
                elseif #arguments == 5 then
                    mapID = tonumber(arguments[3])
                end
                if not mapID or not worldX or not worldY then
                    print("Usage: /libnavmesh path add world [mapID] <worldX> <worldY>  (mapID is the world map's, such as 0 or 1, not a uiMapId)")
                    return
                end
            else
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
                    print("Usage: /libnavmesh path add [uiMapId] [x] [y]  (uiMapId optional; x and y are map-local, 0-1 or 0-100), or add world [mapID] <worldX> <worldY>")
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

                local worldPosition
                mapID, worldPosition = GetWorldPosFromMapPos(uiMapID, CreateVector2D(x, y))
                if not mapID or not worldPosition then
                    print(format("LibNavMesh path: UI map %d has no world position for (%.4f, %.4f).", uiMapID, x, y))
                    return
                end
                worldX, worldY = worldPosition.x, worldPosition.y
            end

            debugPath.waypoints[#debugPath.waypoints + 1] = { mapID = mapID, worldX = worldX, worldY = worldY }
            print(format("LibNavMesh path %d: waypoint %d = map %d worldX=%.3f worldY=%.3f tile=adt_%d_%d",
                debugPath.id, #debugPath.waypoints, mapID, worldX, worldY,
                floor(WORLD_TILE_CENTER - worldY / TILE_SIZE), floor(WORLD_TILE_CENTER - worldX / TILE_SIZE)))
        elseif action == "mode" then
            local mode = lower(arguments[2] or "")
            if (mode ~= "async" and mode ~= "sync") or #arguments ~= 2 then
                print("Usage: /libnavmesh path mode <async|sync>")
                return
            end
            local debugPath = ResolveDebugPath()
            if debugPath then
                debugPath.mode = mode
                print(format("LibNavMesh path %d: routing mode %s applies to the next routing.", debugPath.id, mode))
                if mode == "sync" then
                    print("LibNavMesh path: this mode runs in one frame and may freeze the client or hit the script time limit.")
                end
            end
        elseif action == "flights" then
            local flightPoints, count = ParseFlightPoints(arguments, 2)
            if not flightPoints then
                print("Usage: /libnavmesh path flights <all|none|nodeID ...>  (TaxiNodes IDs the path may fly between; all takes both factions')")
                return
            end
            local debugPath = ResolveDebugPath()
            if debugPath then
                debugPath.options = { flightPoints = count > 0 and flightPoints or nil, faction = debugPath.options and debugPath.options.faction }
                print(format("LibNavMesh path %d: %d flight points apply to the next routing.", debugPath.id, count))
            end
        elseif action == "faction" then
            local faction = TRANSPORT.DEBUG_FACTIONS[lower(arguments[2] or "")]
            if not faction or #arguments ~= 2 then
                print("Usage: /libnavmesh path faction <alliance|horde|all|none>  (all takes both factions' transports)")
                return
            end
            local debugPath = ResolveDebugPath()
            if debugPath then
                debugPath.options = { flightPoints = debugPath.options and debugPath.options.flightPoints, faction = faction ~= "none" and faction or nil }
                print(format("LibNavMesh path %d: transports for %s apply to the next routing.", debugPath.id, faction))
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
            print("Usage: /libnavmesh path new | mode <async|sync> | flights <all|none|nodeID ...> | faction <alliance|horde|all|none> | add [uiMapId] [x] [y] | add world [mapID] <worldX> <worldY> | remove [index]"
                .. " | close [id] | select [id] | delete [id] | dump [id] | list")
        end
    end

    -- Search time measurement (see docs/PATH_SEARCH_OPTIMIZATION.md#measuring)
    local BENCHMARK = {
        RUNS = 12, -- Timed calls per route.
        INTERVAL = 0, -- Seconds between calls; 0 runs one per frame, so each call gets its own script time limit.
        -- Fixed speeds, so that a mount or a buff changes neither the route nor the work.
        GROUND_SPEED = TRAVEL.GROUND_SPEED,
        SWIM_SPEED = TRAVEL.SWIM_SPEED,
        -- Routes by ID: map ID, then worldX and worldY of the origin and the destination, then the destination's map ID when it is another.
        -- The first three are those of tools/benchmarks/measure.lua.
        ROUTES = {
            { name = "stormwind-blackrock", 0, -9143.166, 376.158, -7802.323, -1133.700 },
            { name = "stratholme-thandol", 0, 3278.867, -3379.094, -2238.133, -2454.267 },
            { name = "plaguelands-stranglethorn", 0, 3278.867, -3379.094, -14244.513, 325.602 },
            { name = "goldshire-westfall", 0, -9460, 60, -10500, 1040 }, -- Walking stays the fastest with every flight point.
            { name = "no-route", 0, -1753.6027, 1370.6037, -7128.0925, 608.6588 }, -- Without a route even with every flight point.
            { name = "stormwind-diremaul", 0, -8878.693, 667.679, -4349.733, 1334.217, 1, faction = "Alliance" }, -- Between maps, always with transports.
            { name = "undercity-gromgol", 0, 1885.400, 236.227, -12389.697, 153.305, faction = "Horde" }, -- A zeppelin within one map, always with transports.
        },
    }
    local benchmarkTicker --- @type FunctionContainer? Ticker of the running benchmark.

    --- Stop the running benchmark, if any.
    local function StopBenchmark()
        if benchmarkTicker then
            benchmarkTicker:Cancel()
            benchmarkTicker = nil
        end
    end

    --- Time synchronous searches of benchmark routes, one route after another, and print the median and the slowest of each.
    --- @param routeIDs integer[] Routes in the order to run them.
    --- @param flightPoints table<integer, boolean> Flight points the routes may fly between.
    --- @param flightPointCount integer
    --- @param faction string? Faction whose transports the routes may take; a route with a faction of its own keeps it, except for "All".
    local function RunBenchmark(routeIDs, flightPoints, flightPointCount, faction)
        StopBenchmark()
        print(format("LibNavMesh benchmark: %d routes, %d calls each, %d flight points, transports for %s. /libnavmesh benchmark stop cancels.",
            #routeIDs, BENCHMARK.RUNS, flightPointCount, faction or "none"))
        local position, times, benchmarkStartedAt = 1, {}, DebugProfileStop()
        benchmarkTicker = NewTicker(BENCHMARK.INTERVAL, function()
            local routeID = routeIDs[position]
            local route = BENCHMARK.ROUTES[routeID]
            local origin = { mapID = route[1], worldX = route[2], worldY = route[3] }
            local destination = { mapID = route[6] or route[1], worldX = route[4], worldY = route[5] }
            local options = {
                groundSpeed = BENCHMARK.GROUND_SPEED,
                swimSpeed = BENCHMARK.SWIM_SPEED,
                flightPoints = flightPoints,
                faction = faction ~= "All" and route.faction or faction,
            }
            local startedAt = DebugProfileStop()
            local path, errorCode = LibNavMesh.FindPath(origin, destination, options)
            times[#times + 1] = DebugProfileStop() - startedAt
            if #times < BENCHMARK.RUNS then
                return
            end

            sort(times)
            local middle = BENCHMARK.RUNS / 2
            local outcome = tostring(errorCode)
            if path then
                local waypoints, links = assert(LibNavMesh.GetPathWaypoints(path)), { flight = 0, transport = 0 }
                for _, waypoint in ipairs(waypoints) do
                    local link = waypoint.travelLink
                    if link then
                        links[link.type] = links[link.type] + 1
                    end
                end
                outcome = format("%d points, %d flights, %d transports, %.1f s of travel", #waypoints, links.flight, links.transport, (LibNavMesh.GetPathTime(path)))
            end
            print(format("LibNavMesh benchmark %d %s: median %.1f ms, slowest %.1f ms; %s", routeID, route.name,
                (times[middle] + times[middle + 1]) / 2, times[BENCHMARK.RUNS], outcome))
            position, times = position + 1, {}
            if position > #routeIDs then
                StopBenchmark()
                print(format("LibNavMesh benchmark: done in %.0f ms.", DebugProfileStop() - benchmarkStartedAt))
            end
        end)
    end

    --- Handle the "benchmark" debug command.
    --- @param arguments string[] Whitespace-separated arguments after "benchmark".
    local function HandleBenchmarkCommand(arguments)
        local which = lower(arguments[1] or "")
        if which == "stop" and #arguments == 1 then
            StopBenchmark()
            print("LibNavMesh benchmark: stopped.")
            return
        end

        local routeIDs = {}
        for routeID in ipairs(BENCHMARK.ROUTES) do
            if which == "all" or tonumber(which) == routeID then
                routeIDs[#routeIDs + 1] = routeID
            end
        end
        local faction --- @type string?
        if #arguments > 2 and lower(arguments[#arguments - 1]) == "faction" then
            faction = TRANSPORT.DEBUG_FACTIONS[lower(tremove(arguments))]
            tremove(arguments)
            if not faction then
                routeIDs = {}
            end
        end
        local flightPoints, count = {}, 0 --- @type table<integer, boolean>?, integer
        if arguments[2] then
            flightPoints, count = nil, 0
            if lower(arguments[2]) == "flights" then
                flightPoints, count = ParseFlightPoints(arguments, 3)
            end
        end
        if #routeIDs == 0 or not flightPoints then
            print("Usage: /libnavmesh benchmark <route|all> [flights <all|none|nodeID ...>] [faction <alliance|horde|all|none>] | stop")
            for routeID, route in ipairs(BENCHMARK.ROUTES) do
                print(format("  route %d: %s", routeID, route.name))
            end
            return
        end
        RunBenchmark(routeIDs, flightPoints, count, faction ~= "none" and faction or nil)
    end

    -- Movement measurement (see docs/PLAYER_MOVEMENT.md#swimming)
    local MEASURE_WINDOW_MS = 2000 -- Milliseconds of one kind of movement per printed speed sample.
    local MEASURE_MIN_DISTANCE = 0.5 -- Yards a window must cover for its speed to be printed.

    --- Per-frame recorder of the player's position, speed and swimming state, for measuring movement in game.
    --- @class LibNavMesh.MovementRecorder
    --- @field frame Frame Frame whose OnUpdate samples the player and whose events report mirror timers.
    --- @field active boolean Whether the recorder is sampling.
    --- @field swimming boolean? Swimming state of the previous sample.
    --- @field lastZ number? Height of the previous sample.
    --- @field windowStart number? Profile time in milliseconds at which the current window began.
    --- @field windowX number? World X at the start of the window.
    --- @field windowY number? World Y at the start of the window.
    --- @field windowZ number? Height at the start of the window.
    --- @field windowSpeed number? GetUnitSpeed value throughout the window.
    local movementRecorder --- @type LibNavMesh.MovementRecorder?

    --- Record one frame of the player's movement and print swimming transitions and window speeds.
    local function SampleMovement()
        local recorder = movementRecorder --- @cast recorder -nil
        local worldX, worldY, worldZ = UnitPosition("player")
        if not worldX then
            return
        end

        local now = DebugProfileStop()
        local swimming = IsSwimming() and true or false
        local speed = GetUnitSpeed("player")
        if recorder.swimming ~= nil and swimming ~= recorder.swimming then
            print(format("LibNavMesh measure: %s at worldX=%.3f worldY=%.3f z=%.3f; previous z=%.3f", swimming and "swimming starts" or "swimming ends",
                worldX, worldY, worldZ, recorder.lastZ))
        end

        -- Restart the window whenever the state or speed changes, so that each printed rate covers one kind of movement.
        if not recorder.windowStart or swimming ~= recorder.swimming or speed ~= recorder.windowSpeed then
            recorder.windowStart, recorder.windowX, recorder.windowY, recorder.windowZ, recorder.windowSpeed = now, worldX, worldY, worldZ, speed
        elseif now - recorder.windowStart >= MEASURE_WINDOW_MS then
            local elapsed = now - recorder.windowStart
            local deltaX, deltaY, deltaZ = worldX - recorder.windowX, worldY - recorder.windowY, worldZ - recorder.windowZ
            local planar = sqrt(deltaX * deltaX + deltaY * deltaY)
            if planar >= MEASURE_MIN_DISTANCE then
                print(format("LibNavMesh measure: %s %.3f yd/s planar, %.3f yd/s 3D over %.0f ms (GetUnitSpeed %.3f); z %.3f -> %.3f at worldX=%.1f worldY=%.1f",
                    swimming and "swim" or "ground", planar * 1000 / elapsed, sqrt(planar * planar + deltaZ * deltaZ) * 1000 / elapsed, elapsed, speed,
                    recorder.windowZ, worldZ, worldX, worldY))
            end
            recorder.windowStart, recorder.windowX, recorder.windowY, recorder.windowZ = now, worldX, worldY, worldZ
        end
        recorder.swimming, recorder.lastZ = swimming, worldZ
    end

    --- Print a mirror timer (breath or fatigue) starting or stopping, with the player's position.
    --- @param event string MIRROR_TIMER_START or MIRROR_TIMER_STOP.
    --- @param timerName string Timer name, such as BREATH or EXHAUSTION.
    local function ReportMirrorTimer(_, event, timerName)
        local worldX, worldY, worldZ = UnitPosition("player")
        print(format("LibNavMesh measure: %s %s at worldX=%.3f worldY=%.3f z=%.3f", tostring(timerName), event == "MIRROR_TIMER_START" and "starts" or "stops",
            worldX or 0, worldY or 0, worldZ or 0))
    end

    --- Start or stop the movement recorder.
    local function ToggleMovementRecorder()
        if not movementRecorder then
            movementRecorder = { frame = CreateFrame("Frame"), active = false }
            movementRecorder.frame:SetScript("OnEvent", ReportMirrorTimer)
        end

        local recorder = movementRecorder
        recorder.active = not recorder.active
        recorder.swimming, recorder.lastZ, recorder.windowStart = nil, nil, nil
        if recorder.active then
            recorder.frame:RegisterEvent("MIRROR_TIMER_START" --[[@as FrameEvent]])
            recorder.frame:RegisterEvent("MIRROR_TIMER_STOP" --[[@as FrameEvent]])
            recorder.frame:SetScript("OnUpdate", SampleMovement)
            print("LibNavMesh measure: recording. Move in straight lines; /libnavmesh measure again stops.")
        else
            recorder.frame:UnregisterAllEvents()
            recorder.frame:SetScript("OnUpdate", nil)
            print("LibNavMesh measure: stopped.")
        end
    end

    --- Run in-game commands for testing coordinates and the path overlay.
    --- @param message string Command text passed by SlashCmdList.
    local function HandleLibNavMeshSlashCommand(message)
        if message == "measure" then
            ToggleMovementRecorder()
        elseif message == "path" or match(message, "^path%s") or message == "benchmark" or match(message, "^benchmark%s") then
            local arguments = {}
            for token in gmatch(message, "%S+") do
                arguments[#arguments + 1] = token
            end
            local command = tremove(arguments, 1)
            if command == "path" then
                HandleDebugPathCommand(arguments)
            else
                HandleBenchmarkCommand(arguments)
            end
        elseif message == "clear" then
            for _, debugPath in pairs(debugPaths) do
                HideDebugPath(debugPath)
            end
            print("LibNavMesh: path overlay cleared.")
        else
            print("Usage: /libnavmesh path ... | benchmark ... | measure | clear")
        end
    end

    SLASH_LIBNAVMESH1 = "/libnavmesh"
    SlashCmdList.LIBNAVMESH = HandleLibNavMeshSlashCommand
end -- End of debugging and testing region

-- Shared setup for the desktop test suites and benchmarks: WoW API stubs, library loading, internals access and tile builders.
-- Load it relative to the calling script, for example: dofile(arg[0]:match("^(.-)[^/\\]*$") .. "support.lua")

local support = {}

-- Repository root, derived from this file's own path so callers may run from any working directory.
local source = debug.getinfo(1, "S").source
local root = source:match("^@(.-)[/\\]?tests[/\\]support%.lua$")
support.ROOT = (root == nil or root == "") and "." or root

support.TILE_SIZE = 533 + 1 / 3 -- Yards per side of a map tile.
support.GRID_STEP = support.TILE_SIZE / 256 -- Yards between neighboring grid samples.
support.SCHEMA_VERSION = 1 -- Generated data schema of test tiles.
support.SOURCE_PRODUCT = "test" -- Source product of test tiles.
support.SOURCE_BUILD = "test" -- Source build of test tiles.

local STEEP_DIRECTION_HALF_SIDE = 8184 -- Steep direction steps per half side of the unit square, as in navmesh_compile.
local MAX_GRADIENT_SQUARED = math.tan(math.rad(50)) ^ 2 -- Squared gradient above which a triangle is steep.
-- Runtime triangle vertex patterns, in units of half the leaf side.
local PATTERNS = {
    { { 1, 1 }, { 2, 0 }, { 2, 2 } },
    { { 0, 2 }, { 1, 1 }, { 2, 2 } },
    { { 0, 0 }, { 0, 2 }, { 1, 1 } },
    { { 0, 0 }, { 1, 1 }, { 2, 0 } },
}

--- Return a named upvalue of a function and its index, failing if the function has none by that name.
--- @param fn function Function whose upvalues are searched.
--- @param wanted string Upvalue name.
--- @return any value Upvalue value.
--- @return integer index Upvalue index, for debug.setupvalue.
function support.upvalue(fn, wanted)
    for index = 1, math.huge do
        local name, value = debug.getupvalue(fn, index)
        if not name then
            break
        end
        if name == wanted then
            return value, index
        end
    end
    error("missing upvalue: " .. wanted, 2)
end

--- Load LibNavMesh with stubbed LibStub, C_Map and SlashCmdList; define any other WoW API stubs before calling this.
--- @param options { path: string?, debug: boolean? }? Library source path (default: the repository's LibNavMesh.lua) and
--- whether to force LibNavMesh.DEBUG on.
--- @return table library The loaded library table.
function support.loadLibrary(options)
    options = options or {}
    local library = {}
    -- Generated tile files call LibStub("LibNavMesh"), so the stub is callable too.
    LibStub = setmetatable({ NewLibrary = function() return library end }, { __call = function() return library end })
    C_Map = C_Map or {}
    SlashCmdList = SlashCmdList or {}

    local path = options.path or (support.ROOT .. "/LibNavMesh.lua")
    local file = assert(io.open(path, "r"))
    local text = file:read("*a")
    file:close()
    if options.debug then
        local replacements
        text, replacements = text:gsub("LibNavMesh%.DEBUG = %a+", "LibNavMesh.DEBUG = true", 1)
        assert(replacements == 1, "LibNavMesh.DEBUG assignment not found")
    end
    assert(loadstring(text, "@" .. path))("LibNavMesh")
    return library
end

--- Load one map's generated tiles, in the order of its tiles.xml.
--- @param mapDirectory string Generated map directory holding tiles.xml.
--- @return integer count Tiles loaded.
function support.loadMapData(mapDirectory)
    local count = 0
    for line in io.lines(mapDirectory .. "\\tiles.xml") do
        local filename = line:match('file="(tile_%d+_%d+%.lua)"')
        if filename then
            assert(loadfile(mapDirectory .. "\\" .. filename))()
            count = count + 1
        end
    end
    return count
end

--- Encode a steep triangle's uphill direction as navmesh_compile does.
--- @param gradientX number Height change per exported X unit.
--- @param gradientZ number Height change per exported Z unit.
--- @return integer code Steep triangle code.
function support.encodeSteepDirection(gradientX, gradientZ)
    local absX, absZ = math.abs(gradientX), math.abs(gradientZ)
    local scale = math.max(absX, absZ)
    local x, z = gradientX / scale, gradientZ / scale
    local side, u
    if absX >= absZ then
        side, u = gradientX > 0 and 0 or 2, gradientX > 0 and z or -z
    else
        side, u = gradientZ > 0 and 1 or 3, gradientZ > 0 and -x or x
    end
    local step = math.floor((u + 1) * STEEP_DIRECTION_HALF_SIDE + 0.5)
    if step >= STEEP_DIRECTION_HALF_SIDE * 2 then
        step, side = step - STEEP_DIRECTION_HALF_SIDE * 2, (side + 1) % 4
    end
    return 64 + side * STEEP_DIRECTION_HALF_SIDE * 2 + step
end

--- Build a tile from heights as navmesh_compile does, with every triangle present on flat ground by default.
--- Heights are quantized to multiples of options.scale, as the compiler quantizes them before classifying slopes.
--- @param options table? Tile fields (mapID, tileY, tileX, originX, originZ) and terrain: heightAt(gridX, gridZ), scale,
--- present (list of present triangle IDs; default all), missingSamples (list of {gridX, gridZ} without a height),
--- levels (merged leaf level by cell index cellZ * 128 + cellX; such cells must be walkable), and water (triangle code of
--- water, 2 or 3, by cell index; such cells must not be steep, and a merged leaf takes its cells' code).
--- @return table tile Tile data accepted by LibNavMesh.RegisterTile.
function support.buildTile(options)
    options = options or {}
    local scale = options.scale or 0.0001
    local heightAt = options.heightAt
    local levels, water = options.levels or {}, options.water or {}
    local missing = {}
    for _, sample in ipairs(options.missingSamples or {}) do
        missing[sample[2] * 257 + sample[1]] = true
    end
    local present
    if options.present then
        present = {}
        for _, triangleID in ipairs(options.present) do
            present[triangleID] = true
        end
    end
    local heights = {}
    local function height(gridX, gridZ)
        local key = gridZ * 257 + gridX
        if missing[key] then
            return nil
        end
        local value = heights[key]
        if not value then
            value = math.floor((heightAt and heightAt(gridX, gridZ) or 0) / scale + 0.5) * scale
            heights[key] = value
        end
        return value
    end
    local function code(cellX, cellZ, triangleType)
        if present and not present[triangleType * 16384 + cellZ * 128 + cellX] then
            return 0
        end
        local pattern = PATTERNS[triangleType + 1]
        local a, b, c = pattern[1], pattern[2], pattern[3]
        local heightA = height(cellX * 2 + a[1], cellZ * 2 + a[2])
        local heightB = height(cellX * 2 + b[1], cellZ * 2 + b[2])
        local heightC = height(cellX * 2 + c[1], cellZ * 2 + c[2])
        if not heightA or not heightB or not heightC then
            return 0
        end
        if water[cellZ * 128 + cellX] then
            return water[cellZ * 128 + cellX]
        end
        if not heightAt then
            return 1
        end
        local step = support.GRID_STEP
        local ax, az = (b[1] - a[1]) * step * 1, (b[2] - a[2]) * step * 1
        local bx, bz = (c[1] - a[1]) * step * 1, (c[2] - a[2]) * step * 1
        local determinant = ax * bz - bx * az
        local gradientX = ((heightB - heightA) * bz - (heightC - heightA) * az) / determinant
        local gradientZ = (ax * (heightC - heightA) - bx * (heightB - heightA)) / determinant
        if gradientX * gradientX + gradientZ * gradientZ > MAX_GRADIENT_SQUARED then
            return support.encodeSteepDirection(gradientX, gradientZ)
        end
        return 1
    end

    local cellMap, records, recordCount = {}, {}, 0
    for groupZ = 0, 63 do
        for groupX = 0, 63 do
            local cellX, cellZ = groupX * 2, groupZ * 2
            local value = levels[cellZ * 128 + cellX] or 0
            if value > 0 then
                value = value + 8 * ((water[cellZ * 128 + cellX] or 1) - 1)
            end
            if value == 0 then
                local record, any = {}, false
                for quadrant = 0, 3 do
                    for triangleType = 0, 3 do
                        local triangleCode = code(cellX + quadrant % 2, cellZ + math.floor(quadrant / 2), triangleType)
                        any = any or triangleCode ~= 0
                        record[#record + 1] = string.char(triangleCode % 256, math.floor(triangleCode / 256))
                    end
                end
                if any then
                    value = 24 + recordCount
                    recordCount = recordCount + 1
                    records[recordCount] = table.concat(record)
                end
            end
            cellMap[#cellMap + 1] = string.char(value % 256, math.floor(value / 256))
        end
    end
    return {
        schemaVersion = options.schemaVersion or support.SCHEMA_VERSION,
        sourceProduct = options.sourceProduct or support.SOURCE_PRODUCT,
        sourceBuild = options.sourceBuild or support.SOURCE_BUILD,
        mapID = options.mapID or 0,
        tileY = options.tileY or 31,
        tileX = options.tileX or 31,
        originX = options.originX or 0,
        originZ = options.originZ or 0,
        cellMap = table.concat(cellMap),
        fineTriangles = table.concat(records),
    }
end

--- Build a flat tile with every triangle present, then apply buildTile options.
--- @param options table? Options for support.buildTile.
--- @return table tile Tile data accepted by LibNavMesh.RegisterTile.
function support.flatTile(options)
    return support.buildTile(options)
end

return support

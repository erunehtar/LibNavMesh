-- Shared setup for the desktop test suites and benchmarks: WoW API stubs, library loading, internals access and tile builders.
-- Load it relative to the calling script, for example: dofile(arg[0]:match("^(.-)[^/\\]*$") .. "support.lua")

local support = {}

-- Repository root, derived from this file's own path so callers may run from any working directory.
local source = debug.getinfo(1, "S").source
local root = source:match("^@(.-)[/\\]?tests[/\\]support%.lua$")
support.ROOT = (root == nil or root == "") and "." or root

support.TILE_SIZE = 533 + 1 / 3 -- Yards per side of a map tile.
support.GRID_STEP = support.TILE_SIZE / 256 -- Yards between neighboring grid samples.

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
--- @param options { path: string?, debug: boolean? }? Library source path (default: the repository's LibNavMesh.lua) and whether to force LibNavMesh.DEBUG on.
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

--- Build a flat tile at height zero with every triangle present, then apply field overrides.
--- @param fields table? Fields that replace the defaults.
--- @return table tile Tile data accepted by LibNavMesh.RegisterTile.
function support.flatTile(fields)
    local tile = {
        schemaVersion = 1,
        sourceProduct = "test",
        sourceBuild = "test",
        mapID = 0,
        tileY = 31,
        tileX = 31,
        gridSide = 257,
        triangleSlots = 65536,
        triangleCount = 65536,
        originX = 0,
        originZ = 0,
        gridStep = support.GRID_STEP,
        heightMinimum = 0,
        heightScale = 0,
        maxGridError = 0,
        heightSamples = string.rep("\0\0", 33025),
    }
    for key, value in pairs(fields or {}) do
        tile[key] = value
    end
    return tile
end

return support

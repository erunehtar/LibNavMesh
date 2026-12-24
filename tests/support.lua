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

local WINDOWS = package.config:sub(1, 1) == "\\"
local SUCCESS_MARK = "PROCESS_SUCCEEDED" -- Printed by the shell after a process that exits with code 0.
local DEFAULT_WORKERS = 8 -- Worker processes where NUMBER_OF_PROCESSORS is not set.

local MAX_GRADIENT_SQUARED = math.tan(math.rad(50)) ^ 2 -- Squared gradient from which a triangle is steep.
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

--- List one map's generated tiles, in the order of its tiles.xml.
--- @param mapDirectory string Generated map directory holding tiles.xml.
--- @return { path: string, tileY: integer, tileX: integer }[] tiles
function support.listMapTiles(mapDirectory)
    local tiles = {}
    for line in io.lines(mapDirectory .. "/tiles.xml") do
        local filename, tileY, tileX = line:match('file="(tile_(%d+)_(%d+)%.lua)"')
        if filename then
            tiles[#tiles + 1] = { path = mapDirectory .. "/" .. filename, tileY = tonumber(tileY), tileX = tonumber(tileX) }
        end
    end
    return tiles
end

--- List one map's generated tiles from the largest file to the smallest, so that work shared by tile starts with the slowest.
--- @param mapDirectory string Generated map directory holding tiles.xml.
--- @return { path: string, tileY: integer, tileX: integer, size: integer }[] tiles
function support.listMapTilesBySize(mapDirectory)
    local tiles = support.listMapTiles(mapDirectory)
    for _, tile in ipairs(tiles) do
        local file = assert(io.open(tile.path, "rb"))
        tile.size = file:seek("end")
        file:close()
    end
    table.sort(tiles, function(left, right)
        if left.size ~= right.size then
            return left.size > right.size
        end
        return left.path < right.path
    end)
    return tiles
end

--- Load one map's generated tiles, in the order of its tiles.xml, and its travel links when it has any.
--- @param mapDirectory string Generated map directory holding tiles.xml.
--- @return integer count Tiles loaded.
function support.loadMapData(mapDirectory)
    local tiles = support.listMapTiles(mapDirectory)
    for _, tile in ipairs(tiles) do
        assert(loadfile(tile.path))()
    end
    local travelLinks = loadfile(mapDirectory .. "/travel_links.lua")
    if travelLinks then
        travelLinks()
    end
    return #tiles
end

--- Register one map's generated tiles with a loaded library as they are first looked up, for a process that needs few of them.
--- Until every tile is loaded the library cannot tell whether all have a cluster graph, so do not run path queries on it.
--- @param library table Library returned by support.loadLibrary.
--- @param mapID integer Map ID of the tiles.
--- @param mapDirectory string Generated map directory holding tiles.xml.
--- @return table<integer, table> tiles The library's tiles of the map by tile index, tileY * 64 + tileX.
function support.loadMapDataOnDemand(library, mapID, mapDirectory)
    local pending = {}
    for _, tile in ipairs(support.listMapTiles(mapDirectory)) do
        pending[tile.tileY * 64 + tile.tileX] = tile.path
    end
    local tiles = setmetatable({}, {
        __index = function(loaded, tileIndex)
            local path = pending[tileIndex]
            if not path then
                return nil
            end
            pending[tileIndex] = nil
            assert(loadfile(path))()
            return assert(rawget(loaded, tileIndex), path .. " is not a tile of the map ID")
        end,
    })
    support.upvalue(library.RegisterTile, "compiledTilesByIndex")[mapID] = tiles
    return tiles
end

--- Quote one command-line argument for the platform shell.
--- @param value string Argument text.
--- @return string quoted Shell-quoted argument.
local function Quote(value)
    if WINDOWS then
        return '"' .. value .. '"'
    end
    return "'" .. value:gsub("'", "'\\''") .. "'"
end

--- Start a Lua script in its own process, with its error output joined to its output.
--- @param arguments string[] Script path and its arguments.
--- @return file* process Pass it to support.finishProcess.
function support.startProcess(arguments)
    local parts = { Quote(arg[-1]) }
    for _, argument in ipairs(arguments) do
        parts[#parts + 1] = Quote(argument)
    end
    -- Lua 5.1 does not return a piped process's exit code, so the shell prints a mark after a success.
    local command = table.concat(parts, " ") .. " 2>&1 && echo " .. SUCCESS_MARK
    -- cmd.exe strips the first and last quote of a command that starts with one, so wrap the whole command once more.
    return assert(io.popen(WINDOWS and '"' .. command .. '"' or command))
end

--- Wait for a process to end.
--- @param process file* Process from support.startProcess.
--- @return boolean succeeded Whether it exited with code 0.
--- @return string output What it printed.
function support.finishProcess(process)
    local output = process:read("*a")
    process:close()
    local kept, marks = output:gsub(SUCCESS_MARK .. "%s*$", "")
    return marks == 1, kept
end

--- A worker process's place among the workers sharing a list of items.
--- @class LibNavMesh.TestWorker
--- @field claims string Path prefix of the files that claim items.
--- @field index integer This worker, from 1.
--- @field count integer Workers in all.

--- Return this process's place when support.runWorkers started it, and remove it from the script's arguments.
--- @return LibNavMesh.TestWorker? worker Nil in a process the user started.
function support.takeWorker()
    if arg[1] ~= "--worker" then
        return nil
    end
    local worker = { claims = arg[2], index = tonumber(arg[3]), count = tonumber(arg[4]) }
    for index = 1, #arg do
        arg[index] = arg[index + 4]
    end
    return worker
end

--- Run the calling script again as one worker process per logical processor, each with the script's own arguments, and wait for
--- all of them. A worker goes through support.claimItems and returns its results with support.finishWorker; any failure raises
--- an error.
--- @param itemCount integer Items the workers share.
--- @return string[] outputs What each worker printed.
function support.runWorkers(itemCount)
    local count = math.max(1, math.min(tonumber(os.getenv("NUMBER_OF_PROCESSORS")) or DEFAULT_WORKERS, itemCount))
    local claims = os.tmpname()
    local processes, outputs, failures = {}, {}, {}
    for index = 1, count do
        processes[index] = support.startProcess({ arg[0], "--worker", claims, tostring(index), tostring(count), unpack(arg) })
    end
    for index, process in ipairs(processes) do
        local succeeded, output = support.finishProcess(process)
        outputs[index] = output
        if not succeeded then
            failures[#failures + 1] = output
        end
    end
    os.remove(claims)
    for item = 1, itemCount do
        os.remove(claims .. "." .. item)
    end
    assert(#failures == 0, #failures .. " of " .. count .. " workers failed:\n" .. table.concat(failures, "\n"))
    return outputs
end

--- End a worker process, handing its results to support.runWorkers. The workers are read one after another, so one that printed
--- as it went would fill its pipe and wait until every worker before it has ended.
--- @param lines string[] Lines to print.
function support.finishWorker(lines)
    io.write(table.concat(lines, "\n"), "\n")
    os.exit(0)
end

--- Iterate over the items this worker takes: its own share of the list in order, then what other workers have not reached of
--- theirs, from the end. Every item goes to exactly one worker, so a list ordered from the slowest item keeps all of them busy.
--- @param worker LibNavMesh.TestWorker Place from support.takeWorker.
--- @param itemCount integer Items the workers share.
--- @return fun(): integer? nextItem Returns the next item, from 1 to itemCount.
function support.claimItems(worker, itemCount)
    -- Creating a file exclusively is atomic; on Windows two processes can both succeed in removing or renaming the same one.
    local function Claim(item)
        local file = io.open(worker.claims .. "." .. item, "wx")
        if file then
            file:close()
        end
        return file ~= nil
    end
    return coroutine.wrap(function()
        for item = worker.index, itemCount, worker.count do
            if not Claim(item) then
                break -- Another worker took it from the end, and so everything after it.
            end
            coroutine.yield(item)
        end
        for offset = 1, worker.count - 1 do
            local other = (worker.index + offset - 1) % worker.count + 1
            local last = other + math.floor((itemCount - other) / worker.count) * worker.count
            for item = last, other, -worker.count do
                if not Claim(item) then
                    break
                end
                coroutine.yield(item)
            end
        end
    end)
end

--- Pack slides into a tile's slides field, as navmesh_compile does.
--- @param slides { mouthX: integer, mouthZ: integer, landingX: integer, landingZ: integer, drop: number }[] Slides by their raster
--- samples, counted from the tile's corner (16 per cell), with drops in yards.
--- @return string data Slides field.
function support.packSlides(slides)
    local clusters = {}
    for cluster = 0, 15 do
        clusters[cluster] = {}
    end
    local function Pack(x, z, dropBits)
        local value = x + z * 512 + dropBits * 262144
        return string.char(value % 256, math.floor(value / 256) % 256, math.floor(value / 65536))
    end
    for _, slide in ipairs(slides) do
        local drop = math.ceil(slide.drop * 32)
        local records = clusters[math.floor(slide.mouthZ / 512) * 4 + math.floor(slide.mouthX / 512)]
        records[#records + 1] = Pack(slide.mouthX % 512, slide.mouthZ % 512, drop % 64)
            .. Pack(slide.landingX - slide.mouthX + 256, slide.landingZ - slide.mouthZ + 256, math.floor(drop / 64))
    end
    local header, records, count = {}, {}, 0
    for cluster = 0, 15 do
        header[cluster + 1] = string.char(count % 256, math.floor(count / 256))
        records[cluster + 1] = table.concat(clusters[cluster])
        count = count + #clusters[cluster]
    end
    return table.concat(header) .. table.concat(records)
end

--- Build a tile from heights as navmesh_compile does, with every triangle present on flat ground by default.
--- Heights are quantized to multiples of options.scale, as the compiler quantizes them before classifying slopes.
--- @param options table? Tile fields (mapID, tileY, tileX, originX, originZ) and terrain: heightAt(gridX, gridZ), scale,
--- present (list of present triangle IDs; default all), missingSamples (list of {gridX, gridZ} without a height),
--- levels (merged leaf level by cell index cellZ * 128 + cellX; such cells must be walkable), and water (triangle code of
--- water, 2 or 3, by cell index; such cells must not be steep, and a merged leaf takes its cells' code), and slides (see
--- support.packSlides). Steep triangles are coded absent.
--- @return table tile Tile data accepted by LibNavMesh.RegisterTile.
function support.buildTile(options)
    options = options or {}
    local scale = options.scale or 0.0001
    local heightAt = options.heightAt
    local levels, water = options.levels or {}, options.water or {}
    local flat = not heightAt and not options.missingSamples -- Every sample has the same height.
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
        elseif flat then
            return water[cellZ * 128 + cellX] or 1
        end
        local pattern = PATTERNS[triangleType + 1]
        local a, b, c = pattern[1], pattern[2], pattern[3]
        local gridX, gridZ = cellX * 2, cellZ * 2
        local key = gridZ * 257 + gridX
        local heightA = heights[key + a[2] * 257 + a[1]] or height(gridX + a[1], gridZ + a[2])
        local heightB = heights[key + b[2] * 257 + b[1]] or height(gridX + b[1], gridZ + b[2])
        local heightC = heights[key + c[2] * 257 + c[1]] or height(gridX + c[1], gridZ + c[2])
        if not heightA or not heightB or not heightC then
            return 0
        end
        if water[cellZ * 128 + cellX] then
            return water[cellZ * 128 + cellX]
        end
        if heightA == heightB and heightB == heightC then
            return 1
        end
        local step = support.GRID_STEP
        local ax, az = (b[1] - a[1]) * step * 1, (b[2] - a[2]) * step * 1
        local bx, bz = (c[1] - a[1]) * step * 1, (c[2] - a[2]) * step * 1
        local determinant = ax * bz - bx * az
        local gradientX = ((heightB - heightA) * bz - (heightC - heightA) * az) / determinant
        local gradientZ = (ax * (heightC - heightA) - bx * (heightB - heightA)) / determinant
        if gradientX * gradientX + gradientZ * gradientZ >= MAX_GRADIENT_SQUARED then
            return 0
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
                    local codes = 0 -- The cell's byte, with 2 bits per triangle.
                    for triangleType = 0, 3 do
                        codes = codes + code(cellX + quadrant % 2, cellZ + math.floor(quadrant / 2), triangleType) * 4 ^ triangleType
                    end
                    any = any or codes ~= 0
                    record[quadrant + 1] = string.char(codes)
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
        slides = options.slides and support.packSlides(options.slides),
    }
end

--- Build a flat tile with every triangle present, then apply buildTile options.
--- @param options table? Options for support.buildTile.
--- @return table tile Tile data accepted by LibNavMesh.RegisterTile.
function support.flatTile(options)
    return support.buildTile(options)
end

return support

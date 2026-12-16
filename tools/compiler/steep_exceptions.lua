-- Find where the portal search's steep rule disagrees with route assembly, for one map's generated data.
-- The search moves across a steep triangle between two of its portals when the line between their midpoints does not climb;
-- route assembly then crosses at the portals' actual crossings and walks the triangle's ground mask. Where a crossing moves
-- or a mask leaves no downhill walk, the two disagree. This tool runs the runtime's own assembly code on every directed pair
-- of portals of every steep triangle where that can happen, and writes each pair whose walkability differs from the rule, for
-- navmesh_compile --steep-exceptions. Run on data compiled with the exceptions, it reports pairs the exceptions still miss.
-- The tiles are split among one process per logical processor.
-- Without an output file the tool checks finished data: it exits nonzero if any pair disagrees with the data.
-- usage: lua tools\compiler\steep_exceptions.lua <data-map-dir> <map-id> [output-file]
local assert = assert
local dofile = dofile
local exit = os.exit
local format = string.format
local ipairs = ipairs
local open = io.open
local print = print
local sort = table.sort
local tonumber = tonumber

local USAGE = "usage: steep_exceptions.lua <data-map-dir> <map-id> [output-file]"
local CELLS_PER_AXIS = 128 -- Fine cells per tile side.
local TRIANGLES_PER_TYPE = CELLS_PER_AXIS * CELLS_PER_AXIS -- Triangle IDs of one triangle type in a tile.
local TRIANGLE_SLOTS = 65536 -- Triangle IDs per tile.
local WORLD_TILES_PER_AXIS = 64 -- Tiles per side of a map.
local LINK_SLOT_BASE = 4 -- Slot of a triangle's first link record: side portals take slots 1 to 3.
-- Cell offsets of each triangle type's outer side.
local OUTER_DELTA_X = { [0] = 1, 0, -1, 0 }
local OUTER_DELTA_Z = { [0] = 0, 1, 0, -1 }

local support = dofile(arg[0]:match("^(.-)[^/\\]*$") .. "../../tests/support.lua")
local worker = support.takeWorker()

local dataDirectory = assert(arg[1], USAGE)
local mapID = assert(tonumber(arg[2]), USAGE)
local outputPath = arg[3]
local mapTiles = support.listMapTilesBySize(dataDirectory)
assert(#mapTiles > 0, "no tiles listed in the map's tiles.xml")

-- The process the user started only joins the workers' results, in the order of the tiles' indices.
if not worker then
    local totals, exceptionsByTile, finished = { 0, 0, 0, 0, 0 }, {}, 0
    for _, output in ipairs(support.runWorkers(#mapTiles)) do
        local tileExceptions
        for line in output:gmatch("[^\n]+") do
            local tileIndex, counts = line:match("^tile (%d+) (.+)$")
            if tileIndex then
                finished = finished + 1
                tileExceptions = {}
                exceptionsByTile[#exceptionsByTile + 1] = { tileIndex = tonumber(tileIndex), lines = tileExceptions }
                local position = 0
                for value in counts:gmatch("%d+") do
                    position = position + 1
                    totals[position] = totals[position] + value
                end
            else
                tileExceptions[#tileExceptions + 1] = line
            end
        end
    end
    assert(finished == #mapTiles, "the workers did not test every tile")
    print(format("%s: %d steep triangles in scope, %d portal pairs; the rule blocks %d walkable pairs and allows %d unwalkable ones; %d pairs disagree with the data",
        dataDirectory, totals[1], totals[2], totals[3], totals[4], totals[5]))
    if outputPath then
        sort(exceptionsByTile, function(left, right) return left.tileIndex < right.tileIndex end)
        local file = assert(open(outputPath, "w"))
        for _, tile in ipairs(exceptionsByTile) do
            for _, line in ipairs(tile.lines) do
                file:write(line, "\n")
            end
        end
        file:close()
    end
    exit(not outputPath and totals[5] > 0 and 1 or 0)
end

local library = support.loadLibrary()
local core = support.upvalue(library.FindPath, "FindPathCore")
local Surface = support.upvalue(core, "Surface")
local SURFACE = support.upvalue(Surface.GetLeafSamples, "SURFACE")
local GetSearchLeaf = support.upvalue(core, "GetSearchLeaf")
local CollectSearchPortals = support.upvalue(core, "CollectSearchPortals")
local GetAdaptiveCell = support.upvalue(Surface.GetLeafSamples, "GetAdaptiveCell")
local GetLeafCode = support.upvalue(Surface.GetLeafSamples, "GetLeafCode")
local TRIANGLE_STEEP_BASE = support.upvalue(Surface.GetLeafSamples, "TRIANGLE_STEEP_BASE")

-- The runtime derives a leaf's samples on every hop, and this tool tests all the hops of a leaf in a row, so keep the last
-- leaf's. The runtime only reads them.
do
    local GetLeafSamples = Surface.GetLeafSamples
    local lastContext, lastLeafKey, held, gradientX, gradientZ
    function Surface.GetLeafSamples(context, leafKey)
        if context ~= lastContext or leafKey ~= lastLeafKey then
            lastContext, lastLeafKey = context, leafKey
            held, gradientX, gradientZ = GetLeafSamples(context, leafKey)
        end
        return held, gradientX, gradientZ
    end
end

--- Return whether the data lists an exception to the steep rule for a move between two portals of a leaf.
--- @param context LibNavMesh.SearchContext Query state.
--- @param leafKey integer Leaf crossed.
--- @param fromSlot integer? Slot of the portal moved from.
--- @param toSlot integer? Slot of the portal moved to.
--- @return boolean? walkable The exception's walkability, or nil when none is listed.
local function GetSteepException(context, leafKey, fromSlot, toSlot)
    local leaf = context.leaves[leafKey]
    if not leaf or not leaf[7] or not fromSlot or not toSlot then
        return nil
    end
    local exceptions = leaf[8] or Surface.GetLeafExceptions(context, leafKey, leaf)
    return exceptions[1][fromSlot * SURFACE.STEEP_SLOT_KEY + toSlot]
end

local tiles = support.loadMapDataOnDemand(library, mapID, dataDirectory) -- The tiles tested and the neighbors their seams read.

--- Create an empty query context over the map, as FindPathCore does.
--- @return table context Search context.
local function NewContext()
    return {
        tiles = tiles,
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
        endpoints = {},
        paces = { 1, 1, 1 }, -- Speeds do not change what can be walked.
        fastestPace = 1,
        expanded = 0,
    }
end

--- Whether a fine cell, possibly across a tile seam, has a ground mask.
--- @param tile table Compiled tile of the cell's own tile.
--- @param cellX integer Cell X, possibly one past the tile's edge.
--- @param cellZ integer Cell Z, possibly one past the tile's edge.
--- @return boolean masked
local function IsCellMasked(tile, cellX, cellZ)
    local tileY, tileX = tile.tileY, tile.tileX
    -- Increasing cell X is decreasing tileY; increasing cell Z is decreasing tileX.
    if cellX < 0 then
        tileY, cellX = tileY + 1, CELLS_PER_AXIS - 1
    elseif cellX >= CELLS_PER_AXIS then
        tileY, cellX = tileY - 1, 0
    end
    if cellZ < 0 then
        tileX, cellZ = tileX + 1, CELLS_PER_AXIS - 1
    elseif cellZ >= CELLS_PER_AXIS then
        tileX, cellZ = tileX - 1, 0
    end
    local neighbor = tiles[tileY * WORLD_TILES_PER_AXIS + tileX]
    if not neighbor then
        return false
    end
    local _, _, _, size = GetAdaptiveCell(neighbor, cellX, cellZ)
    return size == 1 and Surface.GetCellSurface(neighbor, cellX, cellZ) > 0
end

local results = {} --- @type string[]
for item in support.claimItems(worker, #mapTiles) do
    local tileIndex = mapTiles[item].tileY * WORLD_TILES_PER_AXIS + mapTiles[item].tileX
    local tile = assert(tiles[tileIndex], "a tile did not load")
    local scoped, pairsTested, blocked, allowed, missed = 0, 0, 0, 0, 0
    local summary = #results + 1 -- Place of the tile's counts, followed by its exceptions.
    results[summary] = ""
    local context = NewContext()
    for cellZ = 0, CELLS_PER_AXIS - 1 do
        for cellX = 0, CELLS_PER_AXIS - 1 do
            local _, _, _, size = GetAdaptiveCell(tile, cellX, cellZ)
            local masked, layerNumber = 0, 0
            if size == 1 then
                masked, layerNumber = Surface.GetCellSurface(tile, cellX, cellZ)
            end
            for triangleType = 0, 3 do
                local triangleID = triangleType * TRIANGLES_PER_TYPE + cellZ * CELLS_PER_AXIS + cellX
                local code = size == 1 and GetLeafCode(tile, triangleID)
                -- A steep triangle's crossings move only beside a masked cell, and its walks differ only on its own mask or links.
                if code and code >= TRIANGLE_STEEP_BASE
                    and (masked > 0 or layerNumber > 0
                        or IsCellMasked(tile, cellX + OUTER_DELTA_X[triangleType], cellZ + OUTER_DELTA_Z[triangleType])) then
                    local leafKey = tileIndex * TRIANGLE_SLOTS + triangleID
                    local leaf = GetSearchLeaf(context, leafKey)
                    if leaf then
                        scoped = scoped + 1
                        if not leaf[5] then
                            CollectSearchPortals(context, leafKey, leaf)
                        end

                        -- Each portal's slot: its side, or for a link, LINK_SLOT_BASE plus its record's place among the cell's links.
                        local slotOf = {}
                        if layerNumber > 0 then
                            local _, _, firstLink, linkCount = Surface.ReadLayerCell(tile, layerNumber)
                            for linkIndex = firstLink, firstLink + linkCount - 1 do
                                if Surface.ReadLink(tile, linkIndex) == triangleType then
                                    local portalKey = Surface.RegisterLinkPortal(context, tile, tileIndex, cellX, cellZ, linkIndex, leafKey)
                                    if portalKey then
                                        slotOf[portalKey] = LINK_SLOT_BASE + linkIndex - firstLink
                                    end
                                end
                            end
                        end
                        local first, count = leaf[5], leaf[6]
                        for index = first, first + count - 1 do
                            local side = context.portalListSide[index]
                            if side ~= SURFACE.LINK_PORTAL_SIDE then
                                slotOf[context.portalList[index]] = side
                            end
                        end

                        local gradientX, gradientZ = leaf[3], leaf[4] -- Set, since the leaf is steep.
                        for fromIndex = first, first + count - 1 do
                            local fromKey = context.portalList[fromIndex]
                            local fromSide = context.portalListSide[fromIndex]
                            local enteredSide = fromSide == SURFACE.LINK_PORTAL_SIDE and SURFACE.LINK_ENTERED_SIDE or fromSide
                            for toIndex = first, first + count - 1 do
                                local toKey = context.portalList[toIndex]
                                if toKey ~= fromKey and context.portalListSide[toIndex] ~= enteredSide then
                                    pairsTested = pairsTested + 1
                                    local deltaX = context.portalX[toKey] - context.portalX[fromKey]
                                    local deltaY = context.portalY[toKey] - context.portalY[fromKey]
                                    local rule = gradientX * deltaY + gradientZ * deltaX <= 0

                                    local walkable = Surface.IsLeafHopWalkable(context, leafKey, fromKey, toKey)
                                    local effective = rule
                                    local exception = GetSteepException(context, leafKey, slotOf[fromKey], slotOf[toKey])
                                    if exception ~= nil then
                                        effective = exception
                                    end
                                    if walkable ~= rule then
                                        if walkable then
                                            allowed = allowed + 1
                                        else
                                            blocked = blocked + 1
                                        end
                                        results[#results + 1] = format("%d %d %d %d %d %d", tile.tileY, tile.tileX, triangleID,
                                            slotOf[fromKey], slotOf[toKey], walkable and 1 or 0)
                                    end
                                    if walkable ~= effective then
                                        missed = missed + 1
                                    end
                                end
                            end
                        end
                    end
                end
            end
        end
    end
    results[summary] = format("tile %d %d %d %d %d %d", tileIndex, scoped, pairsTested, allowed, blocked, missed)
end
support.finishWorker(results)

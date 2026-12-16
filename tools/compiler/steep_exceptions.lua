-- Find where the portal search's steep rule disagrees with route assembly, for one map's generated data.
-- The search moves across a steep triangle between two of its portals when the line between their midpoints does not climb;
-- route assembly then crosses at the portals' actual crossings and walks the triangle's ground mask. Where a crossing moves
-- or a mask leaves no downhill walk, the two disagree. This tool runs the runtime's own assembly code on every directed pair
-- of portals of every steep triangle where that can happen, and writes each pair whose walkability differs from the rule, for
-- navmesh_compile --steep-exceptions. Run on data compiled with the exceptions, it reports pairs the exceptions still miss.
-- With a share and a share count, it tests only every share-count-th tile, so that several processes can split a map; their
-- output files joined in any order are the whole map's exceptions.
-- usage: lua tools\compiler\steep_exceptions.lua <data-map-dir> <map-id> [output-file [share share-count]]
local assert = assert
local format = string.format
local open = io.open
local print = print
local sort = table.sort
local tonumber = tonumber

local dataDirectory = assert(arg[1], "usage: steep_exceptions.lua <data-map-dir> <map-id> [output-file [share share-count]]")
local mapID = assert(tonumber(arg[2]), "usage: steep_exceptions.lua <data-map-dir> <map-id> [output-file [share share-count]]")
local outputPath = arg[3]
local share = tonumber(arg[4] or 1) -- From 1 to shareCount.
local shareCount = tonumber(arg[5] or 1)
assert(share and shareCount and share >= 1 and share <= shareCount, "the share must be from 1 to the share count")

local CELLS_PER_AXIS = 128 -- Fine cells per tile side.
local TRIANGLES_PER_TYPE = CELLS_PER_AXIS * CELLS_PER_AXIS -- Triangle IDs of one triangle type in a tile.
local TRIANGLE_SLOTS = 65536 -- Triangle IDs per tile.
local LINK_SLOT_BASE = 4 -- Slot of a triangle's first link record: side portals take slots 1 to 3.
-- Cell offsets of each triangle type's outer side.
local OUTER_DELTA_X = { [0] = 1, 0, -1, 0 }
local OUTER_DELTA_Z = { [0] = 0, 1, 0, -1 }

local support = dofile(arg[0]:match("^(.-)[^/\\]*$") .. "../../tests/support.lua")
local library = support.loadLibrary()
local core = support.upvalue(library.FindPath, "FindPathCore")
local Surface = support.upvalue(core, "Surface")
local SURFACE = support.upvalue(Surface.GetLeafSamples, "SURFACE")
local GetSearchLeaf = support.upvalue(core, "GetSearchLeaf")
local CollectSearchPortals = support.upvalue(core, "CollectSearchPortals")
local GetAdaptiveCell = support.upvalue(Surface.GetLeafSamples, "GetAdaptiveCell")
local GetLeafCode = support.upvalue(Surface.GetLeafSamples, "GetLeafCode")
local TRIANGLE_STEEP_BASE = support.upvalue(Surface.GetLeafSamples, "TRIANGLE_STEEP_BASE")

support.loadMapData(dataDirectory)
local tiles = assert(support.upvalue(core, "compiledTilesByIndex")[mapID], "no tiles loaded for the map ID")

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
    local neighbor = tiles[tileY * 64 + tileX]
    if not neighbor then
        return false
    end
    local _, _, _, size = GetAdaptiveCell(neighbor, cellX, cellZ)
    return size == 1 and Surface.GetCellSurface(neighbor, cellX, cellZ) > 0
end

local scoped, pairsTested, blocked, allowed, missed = 0, 0, 0, 0, 0
local exceptions = {} --- @type string[]
local tileIndices = {}
for tileIndex in pairs(tiles) do
    tileIndices[#tileIndices + 1] = tileIndex
end
sort(tileIndices)

for position = share, #tileIndices, shareCount do
    local tileIndex = tileIndices[position]
    local tile = tiles[tileIndex]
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
                                    local exception = Surface.GetSteepException(context, leafKey, slotOf[fromKey], slotOf[toKey])
                                    if exception ~= nil then
                                        effective = exception
                                    end
                                    if walkable ~= rule then
                                        if walkable then
                                            allowed = allowed + 1
                                        else
                                            blocked = blocked + 1
                                        end
                                        exceptions[#exceptions + 1] = format("%d %d %d %d %d %d", tile.tileY, tile.tileX, triangleID,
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
end

print(format("%s: %d steep triangles in scope, %d portal pairs; the rule blocks %d walkable pairs and allows %d unwalkable ones; %d pairs disagree with the data",
    dataDirectory, scoped, pairsTested, allowed, blocked, missed))
if outputPath then
    local file = assert(open(outputPath, "w"))
    for _, line in ipairs(exceptions) do
        file:write(line, "\n")
    end
    file:close()
end

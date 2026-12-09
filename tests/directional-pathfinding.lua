local library = {}
LibStub = {
	NewLibrary = function()
		return library
	end,
}
C_Map = {}
SlashCmdList = {}
assert(loadfile("LibNavMesh.lua"))("LibNavMesh")

local gridStep = (533 + 1 / 3) / 256
local heightScale = 0.0001

local function makeTile(mapID, slopeDegrees, triangleIDs, missingSample, heightAt, scale)
	local gradient = math.tan(math.rad(slopeDegrees))
	local tileHeightScale = scale or heightScale
	local heights = {}
	for gridZ = 0, 256 do
		for gridX = gridZ % 2, 256, 2 do
			local height = heightAt and heightAt(gridX, gridZ) or gradient * math.min(gridX, 2) * gridStep
			local encoded = math.floor(height / tileHeightScale + 0.5)
			if missingSample and gridX == 0 and gridZ == 0 then
				encoded = 65535
			end
			heights[#heights + 1] = string.char(encoded % 256, math.floor(encoded / 256))
		end
	end
	local mask = {}
	for index = 1, 8192 do
		mask[index] = 0
	end
	for _, triangleID in ipairs(triangleIDs) do
		local index = math.floor(triangleID / 8) + 1
		mask[index] = mask[index] + 2 ^ (triangleID % 8)
	end
	for index = 1, #mask do
		mask[index] = string.char(mask[index])
	end
	return {
		schemaVersion = 1,
		sourceProduct = "test",
		sourceBuild = "test",
		mapID = mapID,
		tileY = 31,
		tileX = 31,
		gridSide = 257,
		triangleSlots = 65536,
		triangleCount = #triangleIDs,
		originX = 0,
		originZ = 0,
		gridStep = gridStep,
		heightMinimum = 0,
		heightScale = tileHeightScale,
		maxGridError = 0,
		heightSamples = table.concat(heights),
		trianglePresenceMask = table.concat(mask),
	}
end

local function point(mapID, gridX, gridZ)
	return { mapID = mapID, worldX = gridZ * gridStep, worldY = gridX * gridStep }
end

local function expectPath(origin, destination, expected)
	local path, errorCode, message = library.FindPath(origin, destination)
	assert((path ~= nil) == expected, tostring(errorCode) .. ": " .. tostring(message))
	if not expected then
		assert(errorCode == "NO_PATH")
	end
end

local allTriangles = { 0, 16384, 32768, 49152 }
local steep = makeTile(1, 51, allTriangles)
assert(library.RegisterTile(steep))
assert(library.RegisterTile(steep))
local left = point(1, 1 / 3, 1)
local right = point(1, 5 / 3, 1)
expectPath(left, right, false)
expectPath(right, left, true)
local downhill = assert(library.FindPath(point(1, 1.6, 1), point(1, 0.4, 1)))
local downhillWaypoints = assert(library.GetPathWaypoints(downhill))
for index = 2, #downhillWaypoints do
	assert(downhillWaypoints[index].worldY <= downhillWaypoints[index - 1].worldY)
end
expectPath(point(1, 1.4, 0.9), point(1, 1.6, 0.9), false)
expectPath(point(1, 1.6, 0.9), point(1, 1.4, 0.9), true)
expectPath(point(1, 1.6, 0.9), point(1, 1.6, 1.1), true)

assert(library.RegisterTile(makeTile(2, 49.99, allTriangles)))
expectPath(point(2, 1 / 3, 1), point(2, 5 / 3, 1), true)

local boundaryScale = math.tan(math.rad(50)) * gridStep / 10000
assert(library.RegisterTile(makeTile(8, 50, allTriangles, false, nil, boundaryScale)))
expectPath(point(8, 1 / 3, 1), point(8, 5 / 3, 1), true)

assert(library.RegisterTile(makeTile(7, 50.01, allTriangles)))
expectPath(point(7, 1 / 3, 1), point(7, 5 / 3, 1), false)
expectPath(point(7, 5 / 3, 1), point(7, 1 / 3, 1), true)

assert(library.RegisterTile(makeTile(3, 0, { 0, 32768 })))
expectPath(point(3, 1 / 3, 1), point(3, 5 / 3, 1), false)
expectPath(point(3, 1 / 3, 1), point(3, 1, 5 / 3), false)

assert(library.RegisterTile(makeTile(4, 0, { 32768 }, true)))
local path, code, message = library.FindPath(point(4, 0.3, 0.9), point(4, 0.4, 1))
assert(path == nil and code == "NO_PATH" and message:find("missing height", 1, true))

local function peak(gridX, gridZ)
	if gridX == 1 and gridZ == 1 then
		return 4
	end
	return 0
end
assert(library.RegisterTile(makeTile(6, 0, { 0, 16384 }, false, peak)))
expectPath(point(6, 1, 5 / 3), point(6, 5 / 3, 1), false)
expectPath(point(6, 5 / 3, 1), point(6, 1, 5 / 3), false)

local legacy = makeTile(5, 0, allTriangles)
legacy.trianglePresenceMask = nil
legacy.walkableMask = string.rep("\255", 8192)
assert(not library.RegisterTile(legacy))

local full = makeTile(9, 0, allTriangles)
full.triangleCount = 65536
full.trianglePresenceMask = nil
assert(library.RegisterTile(full))
expectPath(point(9, 1 / 3, 1), point(9, 5 / 3, 1), true)
local fullWithMask = makeTile(9, 0, allTriangles)
fullWithMask.triangleCount = 65536
fullWithMask.trianglePresenceMask = string.rep("\255", 8192)
assert(library.RegisterTile(fullWithMask))

local maskedFirst = makeTile(10, 0, allTriangles)
maskedFirst.triangleCount = 65536
maskedFirst.trianglePresenceMask = string.rep("\255", 8192)
assert(library.RegisterTile(maskedFirst))
local omittedSecond = makeTile(10, 0, allTriangles)
omittedSecond.triangleCount = 65536
omittedSecond.trianglePresenceMask = nil
assert(library.RegisterTile(omittedSecond))

local invalidFull = makeTile(11, 0, allTriangles)
invalidFull.triangleCount = 65536
assert(not library.RegisterTile(invalidFull))
local partialWithoutMask = makeTile(12, 0, allTriangles)
partialWithoutMask.trianglePresenceMask = nil
assert(not library.RegisterTile(partialWithoutMask))
print("directional pathfinding tests passed")

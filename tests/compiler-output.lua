local tile
LibStub = function()
    return {
        RegisterTile = function(value)
            tile = value
            return true
        end,
    }
end
assert(loadfile(assert(arg[1], "expected generated tile path")))()
assert(tile.schemaVersion == 1)
assert(tile.walkableMask == nil and tile.maxSlopeDegrees == nil and tile.walkableCount == nil)
local present = 0
if tile.triangleCount == 65536 then
    assert(tile.trianglePresenceMask == nil)
    present = 65536
else
    assert(type(tile.trianglePresenceMask) == "string" and #tile.trianglePresenceMask == 8192)
    for index = 1, #tile.trianglePresenceMask do
        local value = string.byte(tile.trianglePresenceMask, index)
        for bit = 0, 7 do
            present = present + math.floor(value / 2 ^ bit) % 2
        end
    end
end
assert(present == tile.triangleCount)
if arg[2] then
    assert(present == tonumber(arg[2]))
end
print("compiler presence-mask test passed: " .. present .. " triangles")

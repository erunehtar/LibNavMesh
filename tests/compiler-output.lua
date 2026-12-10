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
assert(type(tile.adaptiveLevelMap) == "string" and #tile.adaptiveLevelMap == 8192)
local patterns = {
    { { 1, 1 }, { 2, 0 }, { 2, 2 } },
    { { 0, 2 }, { 1, 1 }, { 2, 2 } },
    { { 0, 0 }, { 0, 2 }, { 1, 1 } },
    { { 0, 0 }, { 1, 1 }, { 2, 0 } },
}
local function height(x, z)
    local index = math.floor(z / 2) * 257 + (z % 2 == 0 and x / 2 or 129 + (x - 1) / 2)
    local low, high = string.byte(tile.heightSamples, index * 2 + 1, index * 2 + 2)
    local value = low + high * 256
    return value ~= 65535 and tile.heightMinimum + value * tile.heightScale or nil
end
local function level(x, z)
    local index = z * 128 + x
    local value = string.byte(tile.adaptiveLevelMap, math.floor(index / 2) + 1)
    return index % 2 == 0 and value % 16 or math.floor(value / 16)
end
local function isFlat(x, z, size)
    for kind, pattern in ipairs(patterns) do
        if size == 1 and tile.trianglePresenceMask then
            local id = (kind - 1) * 16384 + z * 128 + x
            if math.floor(string.byte(tile.trianglePresenceMask, math.floor(id / 8) + 1) / 2 ^ (id % 8)) % 2 == 0 then
                return false
            end
        end
        local a, b, c = pattern[1], pattern[2], pattern[3]
        local ha = height(x * 2 + a[1] * size, z * 2 + a[2] * size)
        local hb = height(x * 2 + b[1] * size, z * 2 + b[2] * size)
        local hc = height(x * 2 + c[1] * size, z * 2 + c[2] * size)
        if not ha or not hb or not hc then
            return false
        end
        local step = tile.gridStep * size
        local ax, az = (b[1] - a[1]) * step, (b[2] - a[2]) * step
        local bx, bz = (c[1] - a[1]) * step, (c[2] - a[2]) * step
        local determinant = ax * bz - bx * az
        local gx = ((hb - ha) * bz - (hc - ha) * az) / determinant
        local gz = (ax * (hc - ha) - bx * (hb - ha)) / determinant
        if gx * gx + gz * gz > math.tan(math.rad(50)) ^ 2 * (1 - 1e-9) then
            return false
        end
    end
    return true
end
local merged = 0
local function checkBlock(x, z, parentLevel)
    local current = level(x, z)
    assert(current <= parentLevel, "invalid adaptive partition")
    if current == parentLevel then
        local size = 2 ^ current
        for dz = 0, size - 1 do
            for dx = 0, size - 1 do
                assert(level(x + dx, z + dz) == current, "inconsistent adaptive leaf")
                if current > 0 then
                    assert(isFlat(x + dx, z + dz, 1), "merged cell contains a steep or missing triangle")
                end
            end
        end
        if current > 0 then
            assert(isFlat(x, z, size), "replacement triangles are steep or missing")
            merged = merged + 1
        end
        return
    end
    assert(parentLevel > 0, "invalid adaptive level")
    local half = 2 ^ (parentLevel - 1)
    for dz = 0, 1 do
        for dx = 0, 1 do
            checkBlock(x + dx * half, z + dz * half, parentLevel - 1)
        end
    end
end
checkBlock(0, 0, 7)
print("compiler tile test passed: " .. present .. " triangles, " .. merged .. " merged leaves")

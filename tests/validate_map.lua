-- Run validate_tile.lua on every generated tile of a map, split among one process per logical processor, and print the totals.
-- usage: lua tests\validate_map.lua <data-map-dir>
local assert = assert
local dofile = dofile
local exit = os.exit
local format = string.format
local ipairs = ipairs
local loadfile = loadfile
local pcall = pcall
local print = print
local tonumber = tonumber
local tostring = tostring

local directory = arg[0]:match("^(.-)[^/\\]*$")
local support = dofile(directory .. "support.lua")
local worker = support.takeWorker()
local mapDirectory = assert(arg[1], "usage: validate_map.lua <data-map-dir>")
local tiles = support.listMapTilesBySize(mapDirectory)

if worker then
    local validate = assert(loadfile(directory .. "validate_tile.lua"))
    local summary
    local lines = {}
    _G.print = function(text)
        summary = text
    end
    for item in support.claimItems(worker, #tiles) do
        local path = tiles[item].path
        local valid, message = pcall(validate, path)
        local line = valid and "valid\t" .. summary or "invalid\t" .. path .. ": " .. tostring(message)
        lines[#lines + 1] = line:gsub("\n", " ")
    end
    support.finishWorker(lines)
end

local totals, summary, valid, failures = {}, nil, 0, {}
for _, output in ipairs(support.runWorkers(#tiles)) do
    for result, text in output:gmatch("(%l+)\t([^\n]+)") do
        if result == "valid" then
            valid = valid + 1
            summary = text:gsub("^.-: ", "")
            local position = 0
            for number in summary:gmatch("%d+") do
                position = position + 1
                totals[position] = (totals[position] or 0) + tonumber(number)
            end
        else
            failures[#failures + 1] = text
        end
    end
end
assert(valid + #failures == #tiles, "the workers did not check every tile")
for _, failure in ipairs(failures) do
    print("invalid tile " .. failure)
end

-- The totals take the places of the numbers in a tile's own summary.
local position = 0
local text = summary and summary:gsub("%d+", function()
    position = position + 1
    return format("%.0f", totals[position])
end) or ""
print(format("%s: %d of %d tiles passed: %s", mapDirectory, valid, #tiles, text))
exit(#failures == 0 and 0 or 1)

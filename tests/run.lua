-- Run every desktop test suite, each in its own Lua 5.1 process, and fail if any of them fails.
-- usage: lua tests\run.lua [generated-tile.lua [expected-triangle-count]]
-- With a generated tile, also check it with tile_output.lua.
local directory = arg[0]:match("^(.-)[^/\\]*$")
local interpreter = arg[-1]
local windows = package.config:sub(1, 1) == "\\"

local suites = {
    { "pathfinding.lua" },
    { "adaptive_mesh.lua" },
    { "debug_commands.lua" },
}
if arg[1] then
    suites[#suites + 1] = { "tile_output.lua", arg[1], arg[2] }
end

--- Quote one command-line argument for the platform shell.
--- @param value string Argument text.
--- @return string quoted Shell-quoted argument.
local function Quote(value)
    if windows then
        return '"' .. value .. '"'
    end
    return "'" .. value:gsub("'", "'\\''") .. "'"
end

local failed = 0
for _, suite in ipairs(suites) do
    local parts = { Quote(interpreter), Quote(directory .. suite[1]) }
    for index = 2, #suite do
        parts[#parts + 1] = Quote(suite[index])
    end
    local command = table.concat(parts, " ")
    -- cmd.exe strips the first and last quote of a command that starts with one, so wrap the whole command once more.
    if windows then
        command = '"' .. command .. '"'
    end
    io.write(suite[1], ": ")
    io.flush()
    local status = os.execute(command)
    if status ~= 0 and status ~= true then
        failed = failed + 1
        print("FAILED")
    end
end

if failed > 0 then
    print(string.format("%d of %d suites failed", failed, #suites))
    os.exit(1)
end
print(string.format("all %d suites passed", #suites))

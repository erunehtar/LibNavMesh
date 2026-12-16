-- Run every desktop test suite, all at once and each in its own Lua 5.1 process, and fail if any of them fails.
-- usage: lua tests\run.lua [generated-tile.lua]
-- With a generated tile, also check it with validate_tile.lua.
local directory = arg[0]:match("^(.-)[^/\\]*$")
local support = dofile(directory .. "support.lua")

local suites = {
    { "pathfinding.lua" },
    { "adaptive_mesh.lua" },
    { "debug_commands.lua" },
}
if arg[1] then
    suites[#suites + 1] = { "validate_tile.lua", arg[1] }
end

local failed = 0
local processes = {}
for index, suite in ipairs(suites) do
    processes[index] = support.startProcess({ directory .. suite[1], suite[2] })
end
for index, suite in ipairs(suites) do
    local succeeded, output = support.finishProcess(processes[index])
    io.write(suite[1], ": ", output)
    if not succeeded then
        failed = failed + 1
        print("FAILED")
    end
end

if failed > 0 then
    print(string.format("%d of %d suites failed", failed, #suites))
    os.exit(1)
end
print(string.format("all %d suites passed", #suites))

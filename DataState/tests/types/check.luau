--!nocheck
--[[
    Type tests, run with Lune:

        lune run DataState/tests/types/check.luau        from the repository root
        lune run tests/types/check.luau                  from DataState/

    Needs luau-analyze from a Luau release (https://github.com/luau-lang/luau/releases)
    on PATH, or its path in LUAU_ANALYZE. Checks, in strict mode with the new solver:
      - src/Types.luau and Good.luau have no diagnostics at all;
      - Bad.luau and Repro.luau have type errors on exactly the lines marked
        "-- BAD" or "-- LIMIT";
      - DataState.luau (the stand-in for the package) exports the same types as
        src/init.luau.
]]

local fs = require("@lune/fs")
local process = require("@lune/process")

-- DataState's folder first: from the repository root, tests/types is DataStream's.
local DIR = if fs.isFile("DataState/tests/types/Good.luau") then "DataState/tests/types"
    elseif fs.isFile("tests/types/Repro.luau") then "tests/types"
    else nil
assert(DIR, "run from the repository root or from DataState/")

local ANALYZE = process.env.LUAU_ANALYZE or "luau-analyze"
local FILES = { "Good.luau", "Bad.luau", "Repro.luau" }

local failures = {}
local function fail(message)
    table.insert(failures, message)
end

local ok, result = pcall(process.spawn, ANALYZE, { "--mode=strict", "--solver=new", table.unpack(FILES) }, { cwd = DIR })
if not ok then
    print("Couldn't run " .. ANALYZE .. " (set LUAU_ANALYZE to its path): " .. tostring(result))
    process.exit(2)
end
local output = result.stdout .. "\n" .. result.stderr
if not result.ok and not string.find(output, "%.luau%(%d+,%d+%): ") then
    print("Couldn't run " .. ANALYZE .. ": " .. output)
    process.exit(2)
end

-- Diagnostic lines look like: ./Bad.luau(12,1): TypeError: ...
local errorLines = {} -- [file][line] = message
for line in string.gmatch(output, "[^\n]+") do
    local file, lineNumber, kind = string.match(line, "([%w_%.]+%.luau)%((%d+),%d+%): (%w+):")
    if file then
        errorLines[file] = errorLines[file] or {}
        errorLines[file][tonumber(lineNumber)] = errorLines[file][tonumber(lineNumber)] or line
        if file == "Types.luau" or file == "DataState.luau" then
            fail("unexpected diagnostic in the package types: " .. line)
        elseif file == "Good.luau" then
            fail("unexpected diagnostic in valid code: " .. line)
        elseif kind ~= "TypeError" then
            fail("unexpected " .. kind .. ": " .. line)
        end
    end
end

for _, file in { "Bad.luau", "Repro.luau" } do
    local marked = {}
    local lineNumber = 0
    for line in string.gmatch(fs.readFile(DIR .. "/" .. file) .. "\n", "([^\n]*)\n") do
        lineNumber += 1
        local isCode = not string.match(line, "^%s*%-%-")
        if isCode and (string.find(line, "%-%- BAD") or string.find(line, "%-%- LIMIT")) then
            marked[lineNumber] = line
        end
    end
    local found = errorLines[file] or {}
    for markedLine, text in marked do
        if not found[markedLine] then
            fail(string.format("%s:%d is marked but has no type error: %s", file, markedLine, text))
        end
    end
    for foundLine, text in found do
        if not marked[foundLine] then
            fail(string.format("%s:%d has an unexpected type error: %s", file, foundLine, text))
        end
    end
end

-- The stand-in must export what the real package exports.
local function exportedTypes(path)
    local names = {}
    for name in string.gmatch(fs.readFile(path), "export type ([%w_]+)") do
        table.insert(names, name)
    end
    table.sort(names)
    return table.concat(names, ", ")
end
local packageTypes = exportedTypes(DIR .. "/../../src/init.luau")
local standInTypes = exportedTypes(DIR .. "/DataState.luau")
if packageTypes ~= standInTypes then
    fail("tests/types/DataState.luau exports " .. standInTypes .. " but src/init.luau exports " .. packageTypes)
end

if #failures > 0 then
    for _, message in failures do
        print("FAIL  " .. message)
    end
    process.exit(1)
end
print("PASS  type tests (" .. table.concat(FILES, ", ") .. ")")
process.exit(0)

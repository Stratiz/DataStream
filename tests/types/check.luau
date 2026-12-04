--!nocheck
--[[
    Type tests, run with Lune from the repository root after forest install:

        lune run tests/types/check.luau

    Needs luau-analyze from a Luau release (https://github.com/luau-lang/luau/releases)
    on PATH, or its path in LUAU_ANALYZE. luau-analyze resolves string requires,
    not Roblox instance paths, and has no Roblox types, so this first writes
    _gen/Types.luau: src/Types.luau with its DataState require pointed at a copy
    of the installed package's types (_gen/DataStateTypes.luau) and a stand-in
    Player type. Then, in strict mode with the new solver:
      - _gen/Types.luau and Good.luau have no diagnostics at all;
      - Bad.luau has type errors on exactly the lines marked "-- BAD";
      - DataStream.luau (the stand-in for the package) exports the same types
        as src/init.luau.
]]

local fs = require("@lune/fs")
local process = require("@lune/process")

local DIR = "tests/types"
assert(fs.isFile(DIR .. "/Good.luau"), "run from the repository root")
assert(fs.isFile("src/Packages/DataState/Types.luau"), "DataState missing: run forest install first")

local ANALYZE = process.env.LUAU_ANALYZE or "luau-analyze"
local FILES = { "Good.luau", "Bad.luau" }

local failures = {}
local function fail(message)
    table.insert(failures, message)
end

-- The analyzable copy of src/Types.luau.
local DATASTATE_REQUIRE = 'require(script.Parent:WaitForChild("Packages"):WaitForChild("DataState"))'
local source = fs.readFile("src/Types.luau")
local start, finish = string.find(source, DATASTATE_REQUIRE, 1, true)
assert(start, "DataState require not found in src/Types.luau")
source = string.sub(source, 1, start - 1) .. 'require("./DataStateTypes")' .. string.sub(source, finish + 1)
source = string.gsub(source, "%-%-= Types =%-%-\n", "--= Types =--\n\ntype Player = { Name : string, UserId : number }\n", 1)
if not fs.isDir(DIR .. "/_gen") then
    fs.writeDir(DIR .. "/_gen")
end
fs.writeFile(DIR .. "/_gen/Types.luau", source)
-- Copied: a forest link is a symlink, and luau-analyze won't require through one.
fs.writeFile(DIR .. "/_gen/DataStateTypes.luau", fs.readFile("src/Packages/DataState/Types.luau"))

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
        if file ~= "Good.luau" and file ~= "Bad.luau" then
            fail("unexpected diagnostic in the package types: " .. line)
        elseif file == "Good.luau" then
            fail("unexpected diagnostic in valid code: " .. line)
        elseif kind ~= "TypeError" then
            fail("unexpected " .. kind .. ": " .. line)
        end
    end
end

local marked = {}
local lineNumber = 0
for line in string.gmatch(fs.readFile(DIR .. "/Bad.luau") .. "\n", "([^\n]*)\n") do
    lineNumber += 1
    if not string.match(line, "^%s*%-%-") and string.find(line, "%-%- BAD") then
        marked[lineNumber] = line
    end
end
local found = errorLines["Bad.luau"] or {}
for markedLine, text in marked do
    if not found[markedLine] then
        fail(string.format("Bad.luau:%d is marked but has no type error: %s", markedLine, text))
    end
end
for foundLine, text in found do
    if not marked[foundLine] then
        fail(string.format("Bad.luau:%d has an unexpected type error: %s", foundLine, text))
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
local packageTypes = exportedTypes("src/init.luau")
local standInTypes = exportedTypes(DIR .. "/DataStream.luau")
if packageTypes ~= standInTypes then
    fail("tests/types/DataStream.luau exports " .. standInTypes .. " but src/init.luau exports " .. packageTypes)
end

if #failures > 0 then
    for _, message in failures do
        print("FAIL  " .. message)
    end
    process.exit(1)
end
print("PASS  type tests (" .. table.concat(FILES, ", ") .. ")")
process.exit(0)

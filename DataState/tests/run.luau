--!nocheck
--[[
    DataState tests, run with Lune (pinned in the repository's aftman.toml):

        lune run DataState/tests/run.luau                 from the repository root
        lune run tests/run.luau                           from DataState/
        lune run tests/run.luau seeds=500                 more fuzzing (default 100)
        lune run tests/run.luau only=Insert               tests whose name contains the text
        lune run tests/run.luau seed=7 steps=50 trace     one fuzz seed, printing each step

    src/ is mounted as a ModuleScript tree with the same layout Roblox sees.
    Run forest install in DataState/ first: dependencies load from src/Packages.
]]

local fs = require("@lune/fs")
local luau = require("@lune/luau")
local process = require("@lune/process")
local task = require("@lune/task")

local OPTIONS = {}
for _, arg in process.args do
    local key, value = string.match(arg, "^(%w+)=(.*)$")
    if key then
        OPTIONS[key] = value
    else
        OPTIONS[arg] = true
    end
end

-- The repository root has DataStream's own src/, so look for a DataState file.
local ROOT = if fs.isFile("DataState/src/Listeners.luau") then "DataState"
    elseif fs.isFile("src/Listeners.luau") then "."
    else nil
assert(ROOT, "run from the repository root or from DataState/")

------------------------------------------------------------------ module tree

local ListenerErrors = {}

-- Listener threads are spawned through this, so an error in one is recorded
-- instead of ending the run (Roblox reports it and carries on).
local TestTask = setmetatable({
    spawn = function(callback, ...)
        if type(callback) ~= "function" then
            return task.spawn(callback, ...)
        end
        return task.spawn(function(...)
            local ok, err = pcall(callback, ...)
            if not ok then
                table.insert(ListenerErrors, err)
            end
        end, ...)
    end,
}, { __index = task })

local InstanceMethods = {}
local InstanceMeta = {
    __index = function(self, key)
        local method = InstanceMethods[key]
        if method then
            return method
        end
        local child = rawget(self, "_children")[key]
        if child then
            return child
        end
        error(string.format("%s is not a valid member of %s", tostring(key), rawget(self, "Name")), 2)
    end,
    __tostring = function(self)
        return rawget(self, "Name")
    end,
}

function InstanceMethods:WaitForChild(name)
    return rawget(self, "_children")[name] or error("WaitForChild would wait forever for " .. self.Name .. "." .. name)
end

function InstanceMethods:FindFirstChild(name)
    return rawget(self, "_children")[name]
end

local function NewInstance(name, parent, source, debugName)
    local instance = setmetatable({
        Name = name,
        Parent = parent,
        _children = {},
        _source = source,
        _debugName = debugName,
    }, InstanceMeta)
    if parent then
        rawget(parent, "_children")[name] = instance
    end
    return instance
end

local function IsCode(file)
    return string.match(file, "%.luau?$") ~= nil
end

-- A folder with init.luau / init.lua becomes a ModuleScript named after the
-- folder, other code files become child ModuleScripts, folders recurse.
local function Mount(directory, name, parent)
    local entries = fs.readDir(directory)
    local initFile = nil
    for _, entry in entries do
        if entry == "init.luau" or entry == "init.lua" then
            initFile = entry
        end
    end

    local instance = if initFile
        then NewInstance(name, parent, fs.readFile(directory .. "/" .. initFile), directory .. "/" .. initFile)
        else NewInstance(name, parent)

    for _, entry in entries do
        local path = directory .. "/" .. entry
        if entry == initFile then
            continue
        elseif fs.isDir(path) then
            Mount(path, entry, instance)
        elseif IsCode(entry) then
            NewInstance(string.gsub(entry, "%.luau?$", ""), instance, fs.readFile(path), path)
        end
    end
    return instance
end

local ModuleCache = {}

local function Require(module)
    local cached = ModuleCache[module]
    if cached then
        return cached.Value
    end
    local source = rawget(module, "_source")
    assert(source, "require expects a ModuleScript, got " .. tostring(module))

    local chunk = luau.load(source, {
        debugName = rawget(module, "_debugName"),
        environment = {
            script = module,
            require = Require,
            task = TestTask,
        },
    })
    local value = chunk()
    ModuleCache[module] = { Value = value }
    return value
end

assert(fs.isDir(ROOT .. "/src/Packages"), "dependencies missing: run forest install in DataState/ first")
local Package = Mount(ROOT .. "/src", "DataState", nil)

-- Types.luau only declares types (it returns {}), and the Luau inside Lune 0.8.9
-- predates type functions, so it's loaded as an empty module here.
-- tests/types/check.luau checks the real file with luau-analyze.
rawset(Package.Types, "_source", "return {}")

local DataState = Require(Package)
local Node = Require(Package.Node)

------------------------------------------------------------------ framework

local results = { passed = 0, failed = 0 }

local function test(name, fn)
    if OPTIONS.only and not string.find(name, OPTIONS.only, 1, true) then
        return
    end
    table.clear(ListenerErrors)
    local ok, err = xpcall(fn, debug.traceback)
    if ok and #ListenerErrors > 0 then
        ok, err = false, "listener errored: " .. tostring(ListenerErrors[1])
    end
    if ok then
        results.passed += 1
        print("PASS  " .. name)
    else
        results.failed += 1
        print("FAIL  " .. name .. "\n      " .. string.gsub(tostring(err), "\n", "\n      "))
    end
end

local function check(condition, message)
    if not condition then
        error(message or "check failed", 2)
    end
end

local function deepEqual(a, b)
    if a == b then
        return true
    end
    if type(a) ~= "table" or type(b) ~= "table" then
        return false
    end
    for key, value in a do
        if not deepEqual(value, b[key]) then
            return false
        end
    end
    for key in b do
        if a[key] == nil then
            return false
        end
    end
    return true
end

local function show(value, depth)
    depth = depth or 0
    if type(value) == "string" then
        return string.format("%q", value)
    elseif type(value) ~= "table" or depth > 3 then
        return tostring(value)
    end
    local keys = {}
    for key in value do
        table.insert(keys, key)
    end
    table.sort(keys, function(x, y)
        return tostring(x) < tostring(y)
    end)
    local parts = {}
    for _, key in keys do
        table.insert(parts, tostring(key) .. "=" .. show(value[key], depth + 1))
    end
    return "{" .. table.concat(parts, ", ") .. "}"
end

local function expectError(fn, pattern)
    local ok, err = pcall(fn)
    check(not ok, "expected an error matching '" .. pattern .. "'")
    check(string.find(tostring(err), pattern, 1, true) ~= nil,
        "expected an error containing '" .. pattern .. "', got: " .. tostring(err))
end

-- Records every event of the given kinds at a handle into log.
local function listen(log, node, label, events)
    local connections = {}
    for _, event in events or { "Changed", "ChildAdded", "ChildRemoved" } do
        table.insert(connections, node[event](node, function(a, b)
            table.insert(log, { Label = label, Event = event, A = a, B = b })
        end))
    end
    return connections
end

local function describeLog(log)
    local lines = {}
    for _, entry in log do
        table.insert(lines, string.format("%s %s(%s, %s)", entry.Label, entry.Event, show(entry.A), show(entry.B)))
    end
    return table.concat(lines, "\n        ")
end

local function newPart(name)
    local part = newproxy(true)
    getmetatable(part).__tostring = function()
        return name
    end
    return part
end

------------------------------------------------------------------ reads and writes

test("reads are frozen all the way down, the root included", function()
    local ui = DataState.new({ A = { B = { C = 1 } }, List = { { X = 1 } } })
    local root = ui:Get()
    check(table.isfrozen(root) and table.isfrozen(root.A) and table.isfrozen(root.A.B), "nested tables should be frozen")
    check(table.isfrozen(root.List[1]), "array elements should be frozen")
    check(rawequal(ui:Get(), ui:Get()), "reading the root should not copy it")
    check(not pcall(function()
        root.A.B.C = 2
    end), "modifying a read value should error")
end)

test("writes copy the caller's table and leave it unfrozen", function()
    local initial = { Settings = { Volume = 1 } }
    local ui = DataState.new(initial)
    check(not table.isfrozen(initial) and not table.isfrozen(initial.Settings), "initial should stay mutable")
    initial.Settings.Volume = 99
    check(ui.Settings.Volume:Get() == 1, "the state must not see later changes to initial")

    local value = { Level = 3 }
    ui.Stats = value
    value.Level = 4
    check(ui.Stats.Level:Get() == 3, "the state must not see later changes to a written table")
end)

test("a value read earlier never changes", function()
    local ui = DataState.new({ Round = { Number = 1, Teams = { Red = 0 } } })
    local before = ui:Get()
    local round = ui.Round:Get()
    ui.Round.Number = 2
    ui.Round.Teams.Red = 5
    check(before.Round.Number == 1 and round.Teams.Red == 0, "old reads changed")
    check(ui.Round.Number:Get() == 2 and ui.Round.Teams.Red:Get() == 5, "new values missing")
    check(rawequal(before, before) and not rawequal(before, ui:Get()), "root should be a new table after a write")
end)

test("writing a value read from a state stores it without copying", function()
    local ui = DataState.new({ Draft = { Name = "a", Tags = { "x" } }, Saved = {} })
    local draft = ui.Draft:Get()
    ui.Saved = draft
    check(rawequal(ui.Saved:Get(), draft), "read values should be shared, not copied")

    local other = DataState.new({})
    other.Copy = draft
    check(rawequal(other.Copy:Get(), draft), "sharing works across states too")
end)

test("Set, = and the root", function()
    local ui = DataState.new({ A = 1 })
    ui.A:Set(2)
    check(ui.A:Get() == 2)
    ui.B = { C = true }
    check(ui.B.C:Get() == true)
    ui:Set({ Z = 1 })
    check(deepEqual(ui:Get(), { Z = 1 }), "root write should replace everything")
    expectError(function()
        ui:Set(5)
    end, "the root must be a plain table")
    ui.Z = nil
    check(next(ui:Get()) == nil, "nil write should delete the key")
end)

test("writing under a missing parent errors and changes nothing", function()
    local log = {}
    local ui = DataState.new({ A = {} }, { Name = "UI" })
    listen(log, ui, "root")
    local before = ui:Get()
    expectError(function()
        ui.Missing.X = 1
    end, "can't write DataState(UI).Missing.X: DataState(UI).Missing is nil")
    expectError(function()
        ui.A.B.C = 1
    end, "can't write DataState(UI).A.B.C: DataState(UI).A.B is nil")
    check(rawequal(ui:Get(), before), "state changed")
    check(#log == 0, "events fired:\n        " .. describeLog(log))
end)

test("indexing through nil or a non-table errors", function()
    local ui = DataState.new({ Tab = "Shop", Count = 1 }, { Name = "UI" })
    expectError(function()
        return ui.Tab.Foo
    end, "DataState(UI).Tab: attempt to index a string value with 'Foo'")
    expectError(function()
        return ui.Nope.Foo
    end, "attempt to index a nil value")
    check(ui.Nope:Get() == nil, "reading a missing key should give nil")
    expectError(function()
        return ui[nil]
    end, "attempt to index with nil")
end)

test("arithmetic on number handles", function()
    local ui = DataState.new({ N = 10, S = "x", Other = 3 })
    ui.N += 5
    ui.N -= 1
    ui.N *= 2
    ui.N /= 4
    check(ui.N:Get() == 7, "expected 7, got " .. tostring(ui.N:Get()))
    check(20 - ui.N == 13, "handle on the right")
    check(ui.N + ui.Other == 10, "handle with handle")
    expectError(function()
        ui.S += 1
    end, "attempt to perform arithmetic (+) on a string value")
end)

test("Insert and Remove", function()
    local ui = DataState.new({ List = { "a", "b" } }, { Name = "UI" })
    ui.List:Insert("c")
    ui.List:Insert(1, "z")
    check(deepEqual(ui.List:Get(), { "z", "a", "b", "c" }), "got " .. show(ui.List:Get()))
    check(ui.List:Remove() == "c", "Remove() should return the last element")
    check(ui.List:Remove(1) == "z", "Remove(1) should return the first element")
    check(deepEqual(ui.List:Get(), { "a", "b" }), "got " .. show(ui.List:Get()))
    check(table.isfrozen(ui.List:Get()), "arrays stay frozen")

    expectError(function()
        ui.List:Insert(5, "x")
    end, "position must be a whole number from 1 to 3")
    expectError(function()
        ui.List:Insert(1.5, "x")
    end, "position must be a whole number")
    expectError(function()
        ui.List:Remove(3)
    end, "position must be a whole number from 1 to 2")
    expectError(function()
        ui.List:Insert(nil)
    end, "can't insert nil")
    expectError(function()
        ui.Missing:Insert(1)
    end, "can't insert into DataState(UI).Missing: it's nil")

    ui.List:Remove()
    ui.List:Remove()
    local log = {}
    listen(log, ui.List, "List")
    check(ui.List:Remove() == nil, "removing from an empty array returns nil")
    check(#log == 0, "removing from an empty array should do nothing")
end)

test("method names are never reserved", function()
    local ui = DataState.new({
        Get = { Value = 1 },
        Set = 5,
        Changed = { Insert = 2 },
        Destroy = { X = 1 },
        N = 3,
    })
    check(ui.Get.Value:Get() == 1, "data key Get")
    check(ui.Get:Get().Value == 1, "Get:Get()")
    check(ui:Get().Set == 5, "root read")
    ui.Set = 6
    check(ui.Set:Get() == 6, "assigning a data key named Set")
    check(ui.Changed.Insert:Get() == 2, "nested method-named keys")
    check(ui.Destroy.X:Get() == 1, "a data key named Destroy at the root")
    expectError(function()
        return ui.N.Get.Foo
    end, "attempt to index method 'Get'")
end)

test("methods must be called with ':'", function()
    local ui = DataState.new({ A = 1 })
    expectError(function()
        ui.A.Set(5)
    end, "call methods with ':'")
    expectError(function()
        ui.A.Get()
    end, "call methods with ':'")
    expectError(function()
        ui.A()
    end, "attempt to call a number value")
end)

test("handles can't be stored as values", function()
    local ui = DataState.new({ A = { X = 1 } })
    expectError(function()
        ui.B = ui.A
    end, "can't store a DataState handle")
    expectError(function()
        ui.B = { Nested = ui.A }
    end, "can't store a DataState handle")
    expectError(function()
        DataState.new({ ui.A })
    end, "can't store a DataState handle")
end)

test("handle equality and tostring", function()
    local ui = DataState.new({ A = { B = 1 } }, { Name = "UI" })
    check(ui.A.B == ui.A.B, "same path should compare equal")
    check(ui.A ~= ui.A.B, "different paths should differ")
    check(ui.A ~= DataState.new({ A = {} }).A, "different states should differ")
    check(tostring(ui.A.B) == "DataState(UI).A.B", "got " .. tostring(ui.A.B))
    check(tostring(DataState.new({ [1] = {} })[1]) == "DataState[1]")
end)

test("Instance-like keys", function()
    local part = newPart("Part")
    local ui = DataState.new({ Owners = {} })
    ui.Owners[part] = { Health = 100 }
    ui.Owners[part].Health -= 10
    check(ui.Owners[part].Health:Get() == 90)
    check(ui:Get().Owners[part].Health == 90)
end)

------------------------------------------------------------------ signals

test("Changed reports new and old values at every depth, root first", function()
    local log = {}
    local ui = DataState.new({ Round = { Teams = { Red = { Score = 0 } } } })
    listen(log, ui, "root", { "Changed" })
    listen(log, ui.Round.Teams.Red.Score, "score", { "Changed" })
    listen(log, ui.Round, "round", { "Changed" })
    local before = ui:Get()

    ui.Round.Teams.Red.Score = 5
    check(#log == 3, "expected 3 events:\n        " .. describeLog(log))
    check(log[1].Label == "root" and log[2].Label == "round" and log[3].Label == "score", "wrong order:\n        " .. describeLog(log))
    check(rawequal(log[1].A, ui:Get()) and rawequal(log[1].B, before), "root Changed should get the new and old roots")
    check(table.isfrozen(log[1].A), "root Changed should get a frozen root")
    check(log[3].A == 5 and log[3].B == 0, "score values")
end)

test("writing the current value does nothing", function()
    local log, changes = {}, {}
    local ui = DataState.new({ N = 1, T = { X = 1 } }, {
        OnWrite = function(change)
            table.insert(changes, change)
        end,
    })
    listen(log, ui, "root")
    listen(log, ui.N, "N")
    local before = ui:Get()

    ui.N = 1
    ui.N *= 1
    ui.N:Set(1)
    ui.T = ui.T:Get()
    ui:Set(ui:Get())
    check(#log == 0, "events fired:\n        " .. describeLog(log))
    check(#changes == 0, "OnWrite was called for a no-op write")
    check(rawequal(ui:Get(), before), "root was replaced by a no-op write")
end)

test("replacing a table only fires for values under it that changed", function()
    local log = {}
    local ui = DataState.new({ Settings = { Volume = 1, Theme = "Dark", Keys = { Jump = "Space" } } })
    listen(log, ui.Settings.Volume, "volume", { "Changed" })
    listen(log, ui.Settings.Theme, "theme", { "Changed" })
    listen(log, ui.Settings.Keys, "keys", { "Changed" })
    listen(log, ui.Settings.Keys.Jump, "jump", { "Changed" })

    ui.Settings = { Volume = 1, Theme = "Light", Keys = { Jump = "Space" } }
    local labels = {}
    for _, entry in log do
        labels[entry.Label] = true
    end
    check(labels.theme and labels.keys, "changed values should fire:\n        " .. describeLog(log))
    check(not labels.volume and not labels.jump, "unchanged values fired:\n        " .. describeLog(log))
end)

test("ChildAdded and ChildRemoved for key writes", function()
    local log = {}
    local ui = DataState.new({ Players = { A = 1 } })
    listen(log, ui.Players, "players", { "ChildAdded", "ChildRemoved" })
    ui.Players.B = 2
    ui.Players.B = 3
    ui.Players.A = nil
    check(#log == 2, "expected 2 events:\n        " .. describeLog(log))
    check(log[1].Event == "ChildAdded" and log[1].A == "B" and log[1].B == 2, "ChildAdded")
    check(log[2].Event == "ChildRemoved" and log[2].A == "A" and log[2].B == 1, "ChildRemoved")
end)

test("replacing a table reports keys that appeared or disappeared", function()
    local log = {}
    local ui = DataState.new({ Game = { Players = { A = 1, B = 2 } } })
    listen(log, ui.Game.Players, "players", { "Changed", "ChildAdded", "ChildRemoved" })

    ui.Game = { Players = { B = 5, C = 3 } }
    local added, removed, changedIndex, childIndex = {}, {}, nil, nil
    for index, entry in log do
        if entry.Event == "ChildAdded" then
            added[entry.A] = entry.B
            childIndex = childIndex or index
        elseif entry.Event == "ChildRemoved" then
            removed[entry.A] = entry.B
            childIndex = childIndex or index
        else
            changedIndex = index
        end
    end
    check(deepEqual(added, { C = 3 }) and deepEqual(removed, { A = 1 }), "got:\n        " .. describeLog(log))
    check(changedIndex and childIndex and changedIndex < childIndex, "Changed should come before child events")
end)

test("Insert and Remove fire Changed but no child events on the array", function()
    local log = {}
    local ui = DataState.new({ List = { "a" } })
    listen(log, ui.List, "list")
    ui.List:Insert("b")
    ui.List:Remove(1)
    check(#log == 2 and log[1].Event == "Changed" and log[2].Event == "Changed", "got:\n        " .. describeLog(log))
    check(deepEqual(log[1].A, { "a", "b" }) and deepEqual(log[1].B, { "a" }), "Insert Changed values")
end)

test("elements shifted by Insert fire Changed at their old index paths", function()
    local log = {}
    local ui = DataState.new({ List = { { Id = 1 }, { Id = 2 } } })
    listen(log, ui.List[1].Id, "first", { "Changed" })
    listen(log, ui.List[3], "third", { "Changed" })
    ui.List:Insert(1, { Id = 0 })
    check(#log == 2, "got:\n        " .. describeLog(log))
    check(log[1].A == 0 and log[1].B == 1 or log[2].A == 0 and log[2].B == 1, "List[1].Id should go 1 -> 0")
end)

test("listeners on paths that don't exist yet", function()
    local log = {}
    local ui = DataState.new({ Inventory = {} })
    listen(log, ui.Inventory.Sword, "sword")
    ui.Inventory.Sword = { Durability = 100 }
    check(#log >= 1 and log[1].Event == "Changed" and log[1].B == nil, "got:\n        " .. describeLog(log))
    local added = false
    for _, entry in log do
        added = added or (entry.Event == "ChildAdded" and entry.A == "Durability")
    end
    check(added, "a new table should report its keys to ChildAdded listeners:\n        " .. describeLog(log))
end)

test("disconnecting stops events and frees bookkeeping", function()
    local log = {}
    local part = newPart("Part")
    local ui = DataState.new({ Owners = { [part] = { Health = 1 } } })
    local connections = {}
    for _, connection in listen(log, ui.Owners[part].Health, "health") do
        table.insert(connections, connection)
    end
    for _, connection in listen(log, ui.Missing, "missing") do
        table.insert(connections, connection)
    end
    local state = Node:Inspect(ui)
    check(not state.Listeners:IsEmpty(), "listeners should be registered")

    for _, connection in connections do
        check(connection.Connected, "connection should start connected")
        connection:Disconnect()
        check(not connection.Connected, "Disconnect should clear Connected")
        connection:Disconnect()
    end
    ui.Owners[part].Health = 2
    check(#log == 0, "events after disconnect:\n        " .. describeLog(log))
    check(state.Listeners:IsEmpty(), "listener tree should be empty after every disconnect")
end)

test("a listener that errors doesn't stop the write or other listeners", function()
    local ui = DataState.new({ N = 0 })
    local ran = false
    ui.N:Changed(function()
        error("boom")
    end)
    ui.N:Changed(function()
        ran = true
    end)
    ui.N = 1
    check(ui.N:Get() == 1 and ran, "write or second listener didn't happen")
    check(#ListenerErrors == 1, "expected the error to be reported")
    table.clear(ListenerErrors)
end)

test("Destroy disconnects everything and blocks further use", function()
    local ui = DataState.new({ A = 1 }, { Name = "UI" })
    local connection = ui.A:Changed(function() end)
    ui:Destroy()
    check(not connection.Connected, "connections should be disconnected")
    expectError(function()
        return ui.A:Get()
    end, "DataState(UI) was destroyed")
    expectError(function()
        ui.A = 2
    end, "was destroyed")
    ui:Destroy()
end)

------------------------------------------------------------------ advanced

test("ReadOnly blocks handles, not the controller", function()
    local log = {}
    local ui, controller = DataState.new({ N = 1, List = {} }, { ReadOnly = true, Name = "UI" })
    listen(log, ui.N, "N", { "Changed" })
    for _, attempt in {
        function() ui.N = 2 end,
        function() ui.N:Set(2) end,
        function() ui.N += 1 end,
        function() ui.List:Insert(1) end,
        function() ui.List:Remove() end,
    } do
        expectError(attempt, "DataState(UI) is read-only")
    end
    check(ui.N:Get() == 1, "read-only state changed")

    controller:Set({ "N" }, 5)
    controller:Insert({ "List" }, "a")
    controller:Insert({ "List" }, 1, "b")
    check(controller:Remove({ "List" }) == "a", "controller Remove")
    check(ui.N:Get() == 5 and controller:Get({ "N" }) == 5, "controller writes should land")
    check(deepEqual(ui.List:Get(), { "b" }), "got " .. show(ui.List:Get()))
    check(#log == 1 and log[1].A == 5, "controller writes should fire listeners")
end)

test("controller writes take the table without copying it", function()
    local ui, controller = DataState.new({})
    local snapshot = { Players = { A = { Score = 1 } } }
    controller:Set({}, snapshot)
    check(rawequal(ui:Get(), snapshot), "root should be the adopted table")
    check(table.isfrozen(snapshot) and table.isfrozen(snapshot.Players.A), "adopted tables are frozen")
    expectError(function()
        controller:Set("Players", 1)
    end, "controller paths are arrays")
end)

test("OnWrite sees every change, before listeners, in applied order", function()
    local order = {}
    local ui
    ui = DataState.new({ Coins = 0, List = {} }, {
        OnWrite = function(change)
            table.insert(order, { "write", change })
        end,
    })
    ui.Coins:Changed(function(new)
        table.insert(order, { "listener", new })
        if new > 100 then
            ui.Coins = 100
        end
    end)

    ui.Coins = 150
    check(ui.Coins:Get() == 100, "clamp should hold")
    local writes = {}
    for _, entry in order do
        if entry[1] == "write" then
            table.insert(writes, entry[2].Value)
        end
    end
    check(deepEqual(writes, { 150, 100 }), "OnWrite should see 150 then 100, got " .. show(writes))
    check(order[1][1] == "write" and order[2][1] == "listener", "OnWrite should run before listeners")

    table.clear(order)
    ui.List:Insert("a")
    ui.List:Insert(1, "b")
    ui.List:Remove(2)
    local change = order[1][2]
    check(change.Op == "Insert" and change.Position == 1 and change.Value == "a" and deepEqual(change.Path, { "List" }), "Insert change")
    change = order[2][2]
    check(change.Op == "Insert" and change.Position == 1 and change.Value == "b", "positional Insert change")
    change = order[3][2]
    check(change.Op == "Remove" and change.Position == 2 and change.NewLength == 1, "Remove change: " .. show(change))
end)

test("RootMethods", function()
    local seen
    local stream = DataState.new({ Score = 1, AddTarget = { Data = true } }, {
        RootMethods = {
            AddTarget = function(self, player)
                seen = { self, player }
                return "ok"
            end,
        },
    })
    check(stream:AddTarget("p1") == "ok", "root method should return its result")
    check(seen[1] == stream and seen[2] == "p1", "root method gets the root handle and arguments")
    check(stream.AddTarget.Data:Get() == true, "a data key with the same name is still reachable")
    expectError(function()
        stream.Score:AddTarget("p")
    end, "attempt to index a number value with 'AddTarget'")
    expectError(function()
        DataState.new({}, { RootMethods = { Get = function() end } })
    end, "can't replace the built-in method 'Get'")
end)

test("OnDestroy runs once, after listeners are disconnected", function()
    local calls = 0
    local connection
    local ui, controller = DataState.new({ A = 1 }, {
        OnDestroy = function()
            calls += 1
            check(not connection.Connected, "listeners should be disconnected before OnDestroy")
        end,
    })
    connection = ui.A:Changed(function() end)
    ui:Destroy()
    ui:Destroy()
    controller:Destroy()
    check(calls == 1, "OnDestroy should run once, ran " .. calls)

    local _, other = DataState.new({}, {
        OnDestroy = function()
            calls += 1
        end,
    })
    other:Destroy()
    check(calls == 2, "controller:Destroy should run OnDestroy")
end)

test("options are validated", function()
    expectError(function()
        DataState.new({}, { Readonly = true })
    end, "unknown option 'Readonly'")
    expectError(function()
        DataState.new({}, { Name = 5 })
    end, "option 'Name' must be a string")
    expectError(function()
        DataState.new({}, { OnDestroy = 5 })
    end, "option 'OnDestroy' must be a function")
    expectError(function()
        DataState.new(5)
    end, "expects a plain table")
end)

------------------------------------------------------------------ batches

test("Batch: listeners fire once, from the values before it, and see all of it", function()
    local log = {}
    local ui = DataState.new({ Coins = 0, Gems = 0, Stats = { Level = 1 } })
    listen(log, ui, "root", { "Changed" })
    listen(log, ui.Coins, "coins", { "Changed" })
    local gemsSeen = nil
    ui.Coins:Changed(function()
        gemsSeen = ui.Gems:Get()
    end)

    ui:Batch(function()
        ui.Coins = 5
        ui.Gems = 3
        ui.Coins += 1
        ui.Stats.Level = 2
        check(#log == 0, "no listener should run inside the batch")
    end)

    check(#log == 2, "expected one root and one Coins Changed, got:\n        " .. describeLog(log))
    check(log[1].Label == "root" and log[1].B.Coins == 0 and log[1].A.Coins == 6 and log[1].A.Gems == 3, "root Changed values")
    check(log[2].Label == "coins" and log[2].A == 6 and log[2].B == 0, "Coins Changed should be 0 -> 6")
    check(gemsSeen == 3, "a listener should see the whole batch, Gems was " .. tostring(gemsSeen))
end)

test("Batch: OnWrite sees each change in order when it ends", function()
    local writes = {}
    local ui = DataState.new({ Coins = 0, List = {} }, {
        OnWrite = function(change)
            table.insert(writes, change)
        end,
    })
    ui:Batch(function()
        ui.Coins = 1
        ui.List:Insert("a")
        ui.Coins = 2
        check(#writes == 0, "OnWrite should wait for the batch to end")
    end)
    check(#writes == 3, "expected 3 changes, got " .. #writes)
    check(writes[1].Value == 1 and writes[2].Op == "Insert" and writes[3].Value == 2, "changes in order")
end)

test("Batch: reads inside are frozen snapshots and everything is frozen after", function()
    local ui = DataState.new({ Stats = { Level = 1, XP = 0 }, List = { { Id = 1 } } })
    local snapshot, removed
    ui:Batch(function()
        ui.Stats.Level = 2
        snapshot = ui.Stats:Get()
        check(table.isfrozen(snapshot) and snapshot.Level == 2, "a read inside a batch should be frozen")
        ui.Stats.Level = 3
        ui.List[1].Id = 2
        removed = ui.List:Remove(1)
    end)
    check(snapshot.Level == 2, "an earlier read must not change")
    check(ui.Stats.Level:Get() == 3, "the later write should land")
    check(table.isfrozen(removed) and removed.Id == 2, "Remove should return a frozen value")
    check(table.isfrozen(ui:Get()) and table.isfrozen(ui.Stats:Get()) and table.isfrozen(ui.List:Get()),
        "tables should be frozen after the batch")
end)

test("Batch: an error or a yield applies nothing", function()
    local log, writes = {}, 0
    local ui = DataState.new({ Coins = 0 }, {
        OnWrite = function()
            writes += 1
        end,
    })
    listen(log, ui.Coins, "coins")
    expectError(function()
        ui:Batch(function()
            ui.Coins = 5
            error("boom")
        end)
    end, "boom")
    expectError(function()
        ui:Batch(function()
            ui.Coins = 6
            task.wait()
        end)
    end, "can't yield")
    check(ui.Coins:Get() == 0 and #log == 0 and writes == 0, "nothing should be applied")
    ui.Coins = 1
    check(ui.Coins:Get() == 1 and #log == 1, "the state should work normally afterwards")
end)

test("Batch: nested batches join, Insert and Remove fire no child events", function()
    local log = {}
    local ui = DataState.new({ List = { "a" }, Map = {} })
    listen(log, ui.List, "list")
    listen(log, ui.Map, "map", { "ChildAdded" })
    ui:Batch(function()
        ui.List:Insert("b")
        ui:Batch(function()
            ui.List:Insert("c")
            ui.Map.X = 1
        end)
        check(#log == 0, "the inner batch should wait for the outer one")
        ui.List:Remove(1)
    end)
    check(#log == 2, "expected List Changed and Map ChildAdded, got:\n        " .. describeLog(log))
    local list = if log[1].Label == "list" then log[1] else log[2]
    local map = if log[1].Label == "map" then log[1] else log[2]
    check(list.Event == "Changed" and deepEqual(list.A, { "b", "c" }) and deepEqual(list.B, { "a" }), "List Changed values")
    check(map.Event == "ChildAdded" and map.A == "X", "Map ChildAdded")
end)

test("Batch: listeners writing back run after the batch, read-only needs the controller", function()
    local ui = DataState.new({ Coins = 0 })
    ui.Coins:Changed(function(new)
        if new > 100 then
            ui.Coins = 100
        end
    end)
    ui:Batch(function()
        ui.Coins = 150
    end)
    check(ui.Coins:Get() == 100, "the clamp should hold")

    local mirror, controller = DataState.new({ A = 1 }, { ReadOnly = true })
    expectError(function()
        mirror:Batch(function() end)
    end, "read-only")
    controller:Batch(function()
        controller:Set({ "A" }, 2)
        controller:Set({ "B" }, 3)
    end)
    check(mirror.A:Get() == 2 and mirror.B:Get() == 3, "controller batch")
end)

------------------------------------------------------------------ observers

test("Observe: now, on every change, cleanup before the next call and on disconnect", function()
    local log = {}
    local ui = DataState.new({ Coins = 1 })
    local connection = ui.Coins:Observe(function(value, old)
        table.insert(log, string.format("run %s %s", tostring(value), tostring(old)))
        return function()
            table.insert(log, "cleanup " .. tostring(value))
        end
    end)
    ui.Coins = 2
    ui:Batch(function()
        ui.Coins = 3
        ui.Coins = 4
    end)
    connection:Disconnect()
    ui.Coins = 5
    local expected = { "run 1 nil", "cleanup 1", "run 2 1", "cleanup 2", "run 4 2", "cleanup 4" }
    check(deepEqual(log, expected), "got " .. show(log))

    local seen = {}
    ui.Missing:Observe(function(value)
        table.insert(seen, value == nil and "nil" or value.X)
    end)
    ui.Missing = { X = 1 }
    check(deepEqual(seen, { "nil", 1 }), "a missing path observes nil, then the value: " .. show(seen))
end)

test("Each: per key now and as keys come and go, cleanup when they go", function()
    local log = {}
    local ui = DataState.new({ Inventory = { Sword = { Durability = 1 } } })
    local connection = ui.Inventory:Each(function(key, value)
        table.insert(log, "add " .. key)
        return function()
            table.insert(log, "remove " .. key)
        end
    end)
    ui.Inventory.Shield = { Durability = 5 }
    ui.Inventory.Shield.Durability = 4
    ui.Inventory.Sword = nil
    ui.Inventory = { Shield = { Durability = 4 }, Bow = { Durability = 9 } }
    connection:Disconnect()
    ui.Inventory.Axe = {}
    local expected = { "add Sword", "add Shield", "remove Sword", "add Bow" }
    for index, line in expected do
        check(log[index] == line, "step " .. index .. ": expected " .. line .. ", got " .. show(log))
    end
    check(#log == 6 and table.find(log, "remove Shield") and table.find(log, "remove Bow"),
        "disconnect should clean up the rest: " .. show(log))
end)

test("Each: arrays go by index through Insert, Remove, replace and removal", function()
    local live = {}
    local ui = DataState.new({ List = { "a", "b" } })
    ui.List:Each(function(index)
        live[index] = true
        return function()
            live[index] = nil
        end
    end)
    local function keys()
        local list = {}
        for index in live do
            table.insert(list, index)
        end
        table.sort(list)
        return table.concat(list, ",")
    end
    check(keys() == "1,2", "start: " .. keys())
    ui.List:Insert("c")
    check(keys() == "1,2,3", "after Insert: " .. keys())
    ui.List:Remove(1)
    check(keys() == "1,2", "after Remove: " .. keys())
    ui:Batch(function()
        ui.List:Insert(1, "z")
        ui.List:Insert("y")
    end)
    check(keys() == "1,2,3,4", "after a batch: " .. keys())
    ui.List = { "only" }
    check(keys() == "1", "after replace: " .. keys())
    ui.List = nil
    check(keys() == "", "after removal: " .. keys())
end)

------------------------------------------------------------------ leaves

local Counter = {}
Counter.__index = Counter
function Counter.new(count)
    return setmetatable({ Count = count or 0 }, Counter)
end
function Counter:Increment()
    self.Count += 1
end

test("leaves: objects are stored by reference, unfrozen and opaque", function()
    local counter = Counter.new()
    local ui = DataState.new({ Counter = counter, Items = { counter } })
    check(ui.Counter:Get() == counter, "the object itself should be stored")
    check(not table.isfrozen(counter), "a leaf should not be frozen")
    ui.Counter:Get():Increment()
    check(counter.Count == 1, "methods should work on the stored object")
    check(ui.Items[1]:Get() == counter, "leaves inside arrays are kept too")
    expectError(function()
        return ui.Counter.Count
    end, "attempt to index a leaf value with 'Count'")
    expectError(function()
        ui.Counter.Count = 5
    end, "DataState.Counter is a leaf")
    expectError(function()
        ui.Counter:Insert(1)
    end, "it's a leaf, not a table")

    local _, controller = DataState.new({}, { ReadOnly = true })
    local other = Counter.new()
    controller:Set({ "Other" }, other)
    check(not table.isfrozen(other), "the controller doesn't freeze leaves either")
    expectError(function()
        controller:Set({ "Other", "Count" }, 1)
    end, "is a leaf")

    -- objects as keys stay the same object
    local keyed = DataState.new({ ByObject = { [counter] = true } })
    check(keyed.ByObject:Get()[counter] == true, "a leaf key should be the same object")
end)

test("leaves: DataState:Leaf marks a plain table, by reference", function()
    local cache = { Hits = 0 }
    check(DataState:Leaf(cache) == cache, "Leaf returns the same table")
    local ui = DataState.new({ Cache = cache })
    check(ui.Cache:Get() == cache and not table.isfrozen(cache), "a marked table is stored as is")
    cache.Hits += 1
    check(ui.Cache:Get().Hits == 1, "mutations are the table's own")
    expectError(function()
        DataState:Leaf(5)
    end, "expects a table")
    expectError(function()
        DataState:Leaf(ui)
    end, "expects a table")
    expectError(function()
        DataState.new(DataState:Leaf({}))
    end, "plain table")
    expectError(function()
        ui:Set(Counter.new())
    end, "the root must be a plain table, got a leaf")
end)

test("leaves: Changed on replacement, no child events, Each sees no keys", function()
    local log = {}
    local first, second = Counter.new(1), Counter.new(2)
    local ui = DataState.new({ Slot = first })
    listen(log, ui.Slot, "slot")
    local keys = {}
    ui.Slot:Each(function(key)
        keys[key] = true
    end)
    check(next(keys) == nil, "Each sees no keys in a leaf")
    ui.Slot = first
    check(#log == 0, "setting the same object is a no-op")
    ui.Slot = second
    check(#log == 1 and log[1].Event == "Changed" and log[1].A == second and log[1].B == first,
        "replacing the object fires Changed once:\n        " .. describeLog(log))
    ui.Slot = { Plain = true }
    check(keys.Plain, "a plain table after a leaf has keys again")
end)

test("Touch: Changed at the node and its ancestors, no OnWrite, once per batch", function()
    local writes = 0
    local counter = Counter.new()
    local ui = DataState.new({ Game = { Counter = counter }, Other = 1 }, {
        OnWrite = function()
            writes += 1
        end,
    })
    local log = {}
    listen(log, ui, "root", { "Changed" })
    listen(log, ui.Game, "game", { "Changed" })
    listen(log, ui.Game.Counter, "counter", { "Changed" })
    listen(log, ui.Other, "other", { "Changed" })

    counter:Increment()
    ui.Game.Counter:Touch()
    check(#log == 3, "Touch fires the node and its ancestors:\n        " .. describeLog(log))
    check(log[1].Label == "root" and log[3].Label == "counter" and log[3].A == counter and log[3].B == counter,
        "root first, with the current value as new and old")
    check(writes == 0, "Touch doesn't call OnWrite")

    table.clear(log)
    ui:Batch(function()
        ui.Game.Counter:Touch()
        ui.Game.Counter:Touch()
        ui.Other = 2
    end)
    local counts = {}
    for _, entry in log do
        counts[entry.Label] = (counts[entry.Label] or 0) + 1
    end
    check(counts.root == 1 and counts.game == 1 and counts.counter == 1 and counts.other == 1,
        "each listener fires once per batch:\n        " .. describeLog(log))

    local _, controller = DataState.new({ A = Counter.new() }, { ReadOnly = true })
    controller:Touch({ "A" })
    local mirror = DataState.new({ A = 1 }, { ReadOnly = true })
    expectError(function()
        mirror.A:Touch()
    end, "read-only")
end)

test("AllowLeaves = false rejects leaves at the write, nested ones included", function()
    local ui = DataState.new({ List = {}, Plain = {} }, { Name = "Strict", AllowLeaves = false })
    expectError(function()
        ui.Plain = { Deep = { Counter.new() } }
    end, "DataState(Strict).Plain: can't store a leaf")
    expectError(function()
        ui.List:Insert(DataState:Leaf({}))
    end, "can't store a leaf")
    expectError(function()
        ui.Plain = { [Counter.new()] = true }
    end, "can't store a leaf")
    check(next(ui.Plain:Get()) == nil, "nothing should be written")
    expectError(function()
        DataState.new({ X = Counter.new() }, { AllowLeaves = false })
    end, "can't store a leaf")
    local _, controller = DataState.new({}, { AllowLeaves = false })
    expectError(function()
        controller:Set({ "X" }, Counter.new())
    end, "can't store a leaf")
end)

------------------------------------------------------------------ fuzzer

-- Applies random operations to a DataState and to a plain mutable model, and
-- checks after each one that the state equals the model and that listeners got
-- exactly the events the model's before and after call for.

local KEYS = { "a", "b", "c" }

-- Seeded xorshift32, so a failing seed replays exactly.
local function NewRandom(seed)
    local value = (seed * 2654435761) % 4294967296
    if value == 0 then
        value = 1
    end
    return {
        NextInteger = function(_, min, max)
            value = bit32.bxor(value, bit32.lshift(value, 13))
            value = bit32.bxor(value, bit32.rshift(value, 17))
            value = bit32.bxor(value, bit32.lshift(value, 5))
            return min + value % (max - min + 1)
        end,
    }
end

-- Leaves the fuzzer made: objects (a metatable) and DataState:Leaf tables.
local FuzzLeaves = setmetatable({}, { __mode = "k" })

local function isLeaf(value)
    return type(value) == "table" and (getmetatable(value) ~= nil or FuzzLeaves[value] == true)
end

-- A table the model looks into: not a leaf.
local function isData(value)
    return type(value) == "table" and not isLeaf(value)
end

local function modelGet(model, path, length)
    local current = model
    for index = 1, length or #path do
        if not isData(current) then
            return nil
        end
        current = current[path[index]]
    end
    return current
end

-- Leaves are kept by reference, as DataState keeps them.
local function copyDeep(value)
    if not isData(value) then
        return value
    end
    local copy = {}
    for key, child in value do
        copy[key] = copyDeep(child)
    end
    return copy
end

-- A proper sequence: keys exactly 1..n. Insert and Remove, like table.insert,
-- are undefined on tables with holes, where # can differ between two tables
-- holding the same keys.
local function isArray(value)
    if not isData(value) then
        return false
    end
    local length, count = #value, 0
    for key in value do
        if type(key) ~= "number" or key % 1 ~= 0 or key < 1 or key > length then
            return false
        end
        count += 1
    end
    return count == length
end

local function newLeaf(random)
    if random:NextInteger(1, 2) == 1 then
        return Counter.new(random:NextInteger(0, 3))
    end
    local marked = DataState:Leaf({ N = random:NextInteger(0, 3) })
    FuzzLeaves[marked] = true
    return marked
end

local function randomValue(random, depth)
    if random:NextInteger(1, 12) == 1 then
        return newLeaf(random)
    end
    local roll = random:NextInteger(1, 10)
    if roll <= 3 or depth >= 2 then
        return random:NextInteger(0, 3)
    elseif roll == 4 then
        return ({ "x", "y" })[random:NextInteger(1, 2)]
    elseif roll == 5 then
        return random:NextInteger(0, 1) == 1
    elseif roll <= 7 then
        local array = {}
        for index = 1, random:NextInteger(0, 3) do
            array[index] = randomValue(random, depth + 1)
        end
        return array
    else
        local dictionary = {}
        for _, key in KEYS do
            if random:NextInteger(1, 2) == 1 then
                dictionary[key] = randomValue(random, depth + 1)
            end
        end
        return dictionary
    end
end

-- Every path to a value in the model, plus some that lead nowhere.
local function collectPaths(model, random)
    local paths = { {} }
    local function walk(value, path)
        if not isData(value) then
            return
        end
        for key, child in value do
            local childPath = table.clone(path)
            table.insert(childPath, key)
            table.insert(paths, childPath)
            walk(child, childPath)
        end
    end
    walk(model, {})
    -- New keys under existing tables.
    local tables = {}
    for _, path in paths do
        if isData(modelGet(model, path)) then
            table.insert(tables, path)
        end
    end
    for _ = 1, 3 do
        local base = tables[random:NextInteger(1, #tables)]
        local extended = table.clone(base)
        table.insert(extended, KEYS[random:NextInteger(1, #KEYS)])
        table.insert(paths, extended)
    end
    return paths
end

local function handleAt(state, path)
    local node = state
    for _, key in path do
        node = node[key]
    end
    return node
end

local function isPrefix(prefix, path)
    if #prefix > #path then
        return false
    end
    for index, key in prefix do
        if path[index] ~= key then
            return false
        end
    end
    return true
end

local function pathText(path)
    local parts = {}
    for _, key in path do
        table.insert(parts, tostring(key))
    end
    return "/" .. table.concat(parts, "/")
end

local function sameValue(a, b)
    if type(a) == "table" or type(b) == "table" then
        return rawequal(a, b)
    end
    return a == b
end

local function runSeed(seed, steps)
    local random = NewRandom(seed)
    local model = randomValue(random, 0)
    if not isData(model) then
        model = {}
    end
    local state, controller = DataState.new(copyDeep(model))
    local events = {}
    local listeners = {}
    local history = {}

    local function addListener()
        local paths = collectPaths(model, random)
        local path = paths[random:NextInteger(1, #paths)]
        local listener = { Path = path }
        listener.Connections = {}
        for _, event in { "Changed", "ChildAdded", "ChildRemoved" } do
            table.insert(listener.Connections, handleAt(state, path)[event](handleAt(state, path), function(a, b)
                table.insert(events, { Listener = listener, Event = event, A = a, B = b, Order = #events + 1 })
            end))
        end
        if random:NextInteger(1, 3) == 1 then
            listener.Live = {}
            listener.Observed = { Value = nil }
            local node = handleAt(state, path)
            table.insert(listener.Connections, node:Each(function(key)
                listener.Live[key] = true
                return function()
                    listener.Live[key] = nil
                end
            end))
            table.insert(listener.Connections, node:Observe(function(value)
                listener.Observed.Value = value
            end))
        end
        table.insert(listeners, listener)
    end

    for _ = 1, 4 do
        addListener()
    end

    -- Picks one operation and applies it to the model and the state.
    local function randomOp(step)
        -- Pick and apply an operation to both.
        local paths = collectPaths(model, random)
        local roll = random:NextInteger(1, 11)
        local op
        local arrays = {}
        for _, path in paths do
            if isArray(modelGet(model, path)) then
                table.insert(arrays, path)
            end
        end

        if roll <= 2 and #arrays > 0 then
            local path = arrays[random:NextInteger(1, #arrays)]
            local array = modelGet(model, path)
            local value = randomValue(random, 1)
            if random:NextInteger(1, 2) == 1 then
                local position = random:NextInteger(1, #array + 1)
                op = { Kind = "Insert", Path = path, Position = position, Value = value }
                table.insert(array, position, copyDeep(value))
                if random:NextInteger(1, 3) == 1 then
                    controller:Insert(path, position, copyDeep(value))
                else
                    local node = handleAt(state, path)
                    node:Insert(position, copyDeep(value))
                end
            else
                local position = if #array > 0 then random:NextInteger(1, #array) else nil
                op = { Kind = "Remove", Path = path, Position = position }
                local expected = if position then table.remove(array, position) else nil
                local node = handleAt(state, path)
                local removed = node:Remove(position)
                check(deepEqual(removed, expected), string.format("seed %d step %d: Remove returned %s, expected %s",
                    seed, step, show(removed), show(expected)))
                if not position then
                    op.NoOp = true
                end
            end
        elseif roll == 11 then
            -- Touch: Changed at the path and its ancestors, nothing written.
            local path = paths[random:NextInteger(1, #paths)]
            op = { Kind = "Touch", Path = path }
            if random:NextInteger(1, 3) == 1 then
                controller:Touch(path)
            else
                handleAt(state, path):Touch()
            end
        elseif roll == 3 then
            -- A write with nowhere to go.
            local base = paths[random:NextInteger(1, #paths)]
            if not isData(modelGet(model, base)) then
                local path = table.clone(base)
                table.insert(path, "a")
                table.insert(path, "b")
                op = { Kind = "Fail", Path = path }
                local ok = pcall(function()
                    local node = handleAt(state, { table.unpack(path, 1, #path - 2) })
                    node.a.b = 1
                end)
                check(not ok, string.format("seed %d step %d: write under %s should fail", seed, step, pathText(base)))
            else
                op = { Kind = "NoOp" }
            end
        else
            local path = paths[random:NextInteger(1, #paths)]
            if #path == 0 then
                local value = randomValue(random, 0)
                if not isData(value) then
                    value = { a = value }
                end
                op = { Kind = "Set", Path = path, Value = value }
                local old = model
                model = copyDeep(value)
                op.OldRef = old
                state:Set(copyDeep(value))
            elseif isData(modelGet(model, path, #path - 1)) then
                local parent = modelGet(model, path, #path - 1)
                local key = path[#path]
                local old = parent[key]
                local value
                local useArithmetic = type(old) == "number" and random:NextInteger(1, 3) == 1
                if useArithmetic then
                    local delta = random:NextInteger(0, 2)
                    value = old + delta
                    local node = handleAt(state, { table.unpack(path, 1, #path - 1) })
                    node[key] += delta
                else
                    value = if random:NextInteger(1, 6) == 1 then nil else randomValue(random, #path)
                    -- The same leaf again: a no-op, like any value.
                    if isLeaf(old) and random:NextInteger(1, 3) == 1 then
                        value = old
                    end
                    local via = random:NextInteger(1, 3)
                    if via == 1 then
                        handleAt(state, { table.unpack(path, 1, #path - 1) })[key] = copyDeep(value)
                    elseif via == 2 then
                        handleAt(state, path):Set(copyDeep(value))
                    else
                        controller:Set(path, copyDeep(value))
                    end
                end
                parent[key] = copyDeep(value)
                op = { Kind = "Set", Path = path, Value = value, OldRef = old }
                if not isData(old) and not isData(value) and old == value then
                    op.NoOp = true
                end
            else
                op = { Kind = "NoOp" }
            end
        end
        return op
    end


    for step = 1, steps do
        -- Churn listeners.
        if random:NextInteger(1, 4) == 1 then
            addListener()
        end
        if #listeners > 0 and random:NextInteger(1, 5) == 1 then
            local listener = table.remove(listeners, random:NextInteger(1, #listeners))
            for _, connection in listener.Connections do
                connection:Disconnect()
            end
        end

        -- Snapshot what each listener's path holds before the operation.
        for _, listener in listeners do
            local value = modelGet(model, listener.Path)
            listener.BeforeRef, listener.BeforeCopy = value, copyDeep(value)
        end

        if OPTIONS.trace then
            print(string.format("step %d  model %s", step, show(model)))
        end

        -- One operation, or a batch of them through a handle or the controller.
        local ops = {}
        local reads = {}
        local batched = random:NextInteger(1, 4) == 1
        if batched then
            local count = random:NextInteger(2, 5)
            local viaController = random:NextInteger(1, 2) == 1
            local function body()
                for _ = 1, count do
                    table.insert(ops, randomOp(step))
                    -- A read inside the batch must be a snapshot that never changes.
                    if random:NextInteger(1, 3) == 1 then
                        local readPaths = collectPaths(model, random)
                        local path = readPaths[random:NextInteger(1, #readPaths)]
                        local ok, value = pcall(function()
                            return handleAt(state, path):Get()
                        end)
                        if ok then
                            table.insert(reads, { Path = path, Value = value, Copy = copyDeep(value) })
                        end
                    end
                end
            end
            if viaController then
                controller:Batch(body)
            else
                state:Batch(body)
            end
        else
            table.insert(ops, randomOp(step))
        end
        for _, op in ops do
            table.insert(history, op)
        end
        local op = ops[#ops]
        for _, read in reads do
            check(deepEqual(read.Value, read.Copy) and (not isData(read.Value) or table.isfrozen(read.Value)),
                string.format("seed %d step %d: a read inside a batch changed or isn't frozen", seed, step))
        end
        if OPTIONS.trace then
            for _, traced in ops do
                print(string.format("        %s%s %s pos=%s value=%s", if batched then "batch " else "", traced.Kind,
                    pathText(traced.Path or {}), tostring(traced.Position), show(traced.Value)))
            end
        end

        -- The state must equal the model.
        check(deepEqual(state:Get(), model), string.format("seed %d step %d (%s %s): state %s, model %s", seed, step,
            op.Kind, pathText(op.Path or {}), show(state:Get()), show(model)))

        -- Work out the events each listener should have received.
        local expected = {}
        local function expect(listener, event, a, b)
            table.insert(expected, { Listener = listener, Event = event, A = a, B = b })
        end
        local active = op.Kind == "Set" or op.Kind == "Insert" or op.Kind == "Remove"
        if batched then
            -- One dispatch from the values before the batch: a table changed if a
            -- write landed at or under it or it was replaced; anything else if its
            -- value differs. Arrays the batch ran Insert or Remove on get no child events.
            local changing, arrayOps, touched = {}, {}, {}
            for _, batchOp in ops do
                local kind = batchOp.Kind
                if kind == "Touch" then
                    table.insert(touched, batchOp.Path)
                end
                if (kind == "Set" or kind == "Insert" or kind == "Remove") and not batchOp.NoOp then
                    table.insert(changing, batchOp)
                    if kind ~= "Set" then
                        table.insert(arrayOps, batchOp.Path)
                    end
                end
            end
            for _, listener in listeners do
                local path = listener.Path
                local afterRef = modelGet(model, path)
                local wrote, replaced = false, false
                for _, batchOp in changing do
                    if isPrefix(path, batchOp.Path) then
                        wrote = true
                    elseif isPrefix(batchOp.Path, path) then
                        replaced = true
                    end
                end
                local changed
                if type(listener.BeforeRef) == "table" or type(afterRef) == "table" then
                    changed = wrote or (replaced and not sameValue(listener.BeforeRef, afterRef))
                else
                    changed = listener.BeforeRef ~= afterRef
                end
                local wasTouched = false
                for _, touchedPath in touched do
                    wasTouched = wasTouched or isPrefix(path, touchedPath)
                end
                if wasTouched and not changed then
                    expect(listener, "Changed", copyDeep(afterRef), listener.BeforeCopy)
                end
                if changed then
                    local afterCopy = copyDeep(afterRef)
                    expect(listener, "Changed", afterCopy, listener.BeforeCopy)
                    local skipped = false
                    for _, arrayPath in arrayOps do
                        skipped = skipped or (#arrayPath == #path and isPrefix(arrayPath, path))
                    end
                    if not skipped then
                        local oldTable = if isData(listener.BeforeCopy) then listener.BeforeCopy else {}
                        local newTable = if isData(afterCopy) then afterCopy else {}
                        for key, child in oldTable do
                            if newTable[key] == nil then
                                expect(listener, "ChildRemoved", key, child)
                            end
                        end
                        for key, child in newTable do
                            if oldTable[key] == nil then
                                expect(listener, "ChildAdded", key, child)
                            end
                        end
                    end
                end
            end
        elseif op.Kind == "Touch" then
            for _, listener in listeners do
                if isPrefix(listener.Path, op.Path) then
                    expect(listener, "Changed", copyDeep(modelGet(model, listener.Path)), listener.BeforeCopy)
                end
            end
        elseif active and not op.NoOp then
            local target = op.Path
            local isArrayOp = op.Kind ~= "Set"
            for _, listener in listeners do
                local path = listener.Path
                local afterRef = modelGet(model, path)
                local afterCopy = copyDeep(afterRef)
                local changed
                if isPrefix(path, target) then
                    changed = true
                elseif isPrefix(target, path) then
                    changed = not sameValue(listener.BeforeRef, afterRef)
                else
                    changed = false
                end

                if changed then
                    expect(listener, "Changed", afterCopy, listener.BeforeCopy)
                end

                -- The table holding the written key.
                if not isArrayOp and #target > 0 and #path == #target - 1 and isPrefix(path, target) then
                    local key = target[#target]
                    local oldChild = if isData(listener.BeforeCopy) then listener.BeforeCopy[key] else nil
                    local newChild = if isData(afterCopy) then afterCopy[key] else nil
                    if oldChild == nil and newChild ~= nil then
                        expect(listener, "ChildAdded", key, newChild)
                    elseif newChild == nil and oldChild ~= nil then
                        expect(listener, "ChildRemoved", key, oldChild)
                    end
                end

                -- Tables at or under the write: keys that appeared or went away.
                local diffs = changed and isPrefix(target, path) and not (isArrayOp and #path == #target)
                if diffs then
                    local oldTable = if isData(listener.BeforeCopy) then listener.BeforeCopy else {}
                    local newTable = if isData(afterCopy) then afterCopy else {}
                    for key, child in oldTable do
                        if newTable[key] == nil then
                            expect(listener, "ChildRemoved", key, child)
                        end
                    end
                    for key, child in newTable do
                        if oldTable[key] == nil then
                            expect(listener, "ChildAdded", key, child)
                        end
                    end
                end
            end
        end

        -- Compare as multisets.
        local unmatched = table.clone(events)
        local missing = {}
        for _, want in expected do
            local found = nil
            for index, got in unmatched do
                if got.Listener == want.Listener and got.Event == want.Event
                    and deepEqual(got.A, want.A) and deepEqual(got.B, want.B) then
                    found = index
                    break
                end
            end
            if found then
                table.remove(unmatched, found)
            else
                table.insert(missing, want)
            end
        end
        if #missing > 0 or #unmatched > 0 then
            local lines = {}
            for _, entry in missing do
                table.insert(lines, "missing  " .. pathText(entry.Listener.Path) .. " " .. entry.Event .. "(" .. show(entry.A) .. ", " .. show(entry.B) .. ")")
            end
            for _, entry in unmatched do
                table.insert(lines, "extra    " .. pathText(entry.Listener.Path) .. " " .. entry.Event .. "(" .. show(entry.A) .. ", " .. show(entry.B) .. ")")
            end
            error(string.format("seed %d step %d (%s%s %s): wrong events\n        %s", seed, step,
                if batched then "batch ending " else "", op.Kind, pathText(op.Path or {}), table.concat(lines, "\n        ")), 0)
        end

        -- Order: a value's Changed comes after its ancestors' Changed, and its
        -- child events come after its own Changed.
        for _, first in events do
            for _, second in events do
                if first.Order < second.Order and first.Listener ~= second.Listener
                    and first.Event == "Changed" and second.Event == "Changed"
                    and isPrefix(second.Listener.Path, first.Listener.Path)
                    and #second.Listener.Path < #first.Listener.Path then
                    error(string.format("seed %d step %d: %s Changed fired before its ancestor %s", seed, step,
                        pathText(first.Listener.Path), pathText(second.Listener.Path)), 0)
                end
            end
            if first.Event ~= "Changed" then
                for _, second in events do
                    if second.Listener == first.Listener and second.Event == "Changed" and second.Order > first.Order then
                        error(string.format("seed %d step %d: %s child event fired before its Changed", seed, step,
                            pathText(first.Listener.Path)), 0)
                    end
                end
            end
        end

        for _, listener in listeners do
            if listener.Live then
                local value = modelGet(model, listener.Path)
                local where = string.format("seed %d step %d: %s", seed, step, pathText(listener.Path))
                check(deepEqual(listener.Observed.Value, value), where .. " Observe holds " .. show(listener.Observed.Value)
                    .. ", model " .. show(value))
                local keys = if isData(value) then value else {}
                for key in keys do
                    check(listener.Live[key], where .. " Each is missing key " .. tostring(key))
                end
                for key in listener.Live do
                    check(keys[key] ~= nil, where .. " Each still has key " .. tostring(key))
                end
            end
        end

        table.clear(events)
    end

    -- Everything disconnected leaves nothing behind.
    for _, listener in listeners do
        for _, connection in listener.Connections do
            connection:Disconnect()
        end
    end
    local inner = Node:Inspect(state)
    check(inner.Listeners:IsEmpty(), string.format("seed %d: listener tree not empty after disconnecting", seed))
end

test("fuzz: state and events match a plain-table model", function()
    if OPTIONS.seed then
        runSeed(tonumber(OPTIONS.seed), tonumber(OPTIONS.steps) or 200)
        return
    end
    for seed = 1, tonumber(OPTIONS.seeds) or 100 do
        runSeed(seed, tonumber(OPTIONS.steps) or 200)
    end
end)

------------------------------------------------------------------ summary

print(string.format("\n%d passed, %d failed", results.passed, results.failed))
process.exit(if results.failed == 0 then 0 else 1)

--[[
    Node.luau
    Authors: Stratiz

    Description:
        Path handles. A handle holds only its parent and key, under private keys,
        so every data key reaches __index. node.Get is a path until it's called.
--]]

--= Root =--
local Node = {}

--= Dependencies =--

local Tree = require(script.Parent:WaitForChild("Tree"))
local Observers = require(script.Parent:WaitForChild("Observers"))

--= Constants =--

local METHODS = {
    Get = true,
    Set = true,
    Changed = true,
    ChildAdded = true,
    ChildRemoved = true,
    Observe = true,
    Each = true,
    Touch = true,
    Insert = true,
    Remove = true,
}

-- Only on the root handle.
local ROOT_METHODS = {
    Batch = true,
    Destroy = true,
}

-- Private handle keys. Tables, so no data key can collide with them.
local PARENT = {}
local KEY = {}
local STATE = {}

--= Variables =--

local HandleMeta = {}
-- A handle whose parent value isn't a table, so its key can only be a method.
local LockedMeta = {}

--= Internal Functions =--

local function IsHandle(value : any) : boolean
    return type(value) == "table" and (rawget(value, KEY) ~= nil or rawget(value, STATE) ~= nil)
end

local function Child(parent, key : any, locked : boolean)
    return setmetatable({ [PARENT] = parent, [KEY] = key }, if locked then LockedMeta else HandleMeta)
end

local function StateOf(handle)
    local state = rawget(handle, STATE)
    while state == nil do
        handle = rawget(handle, PARENT)
        state = rawget(handle, STATE)
    end
    return state
end

-- The state and a fresh path array for a handle.
local function Resolve(handle) : (any, { any })
    local depth = 0
    local node = handle
    while rawget(node, STATE) == nil do
        depth += 1
        node = rawget(node, PARENT)
    end
    local path = table.create(depth)
    node = handle
    for index = depth, 1, -1 do
        path[index] = rawget(node, KEY)
        node = rawget(node, PARENT)
    end
    return rawget(node, STATE), path
end

local function ValueOf(handle) : any
    local parent = rawget(handle, PARENT)
    if parent == nil then
        return rawget(handle, STATE).Root
    end
    local parentValue = ValueOf(parent)
    if Tree:IsData(parentValue) then
        return rawget(parentValue, rawget(handle, KEY))
    end
    return nil
end

local function Describe(handle) : string
    local state, path = Resolve(handle)
    return state:Describe(path)
end

local function SameHandle(a, b) : boolean
    while not rawequal(a, b) do
        local parentA, parentB = rawget(a, PARENT), rawget(b, PARENT)
        if parentA == nil or parentB == nil then
            return parentA == nil and parentB == nil and rawget(a, STATE) == rawget(b, STATE)
        end
        if not rawequal(rawget(a, KEY), rawget(b, KEY)) then
            return false
        end
        a, b = parentA, parentB
    end
    return true
end

local function IsMethodName(state, isRoot : boolean, key : any) : boolean
    if METHODS[key] then
        return true
    end
    return isRoot and (ROOT_METHODS[key] or state.RootMethods[key]) ~= nil
end

local function CheckKey(handle, key : any)
    if key == nil then
        error(Describe(handle) .. ": attempt to index with nil", 3)
    elseif key ~= key then
        error(Describe(handle) .. ": attempt to index with NaN", 3)
    end
end

local function CheckWritable(state)
    state:AssertAlive()
    if state.ReadOnly then
        error(state:Describe({}) .. " is read-only", 0)
    end
end

-- A state that takes no leaves passes itself and the write's path, for the error.
local function Ingest(value : any, state : any?, path : { any }?) : any
    if state and not state.AllowLeaves then
        return Tree:Ingest(value, IsHandle, state, path)
    end
    return Tree:Ingest(value, IsHandle)
end

local function Arithmetic(symbol : string, operate : (number, number) -> number)
    return function(left, right)
        local handleOnLeft = IsHandle(left)
        local handle = if handleOnLeft then left else right
        StateOf(handle):AssertAlive()
        local value = ValueOf(handle)
        if type(value) ~= "number" then
            error(string.format("%s: attempt to perform arithmetic (%s) on a %s value",
                Describe(handle), symbol, if value == nil then "nil" else typeof(value)), 2)
        end

        local other = if handleOnLeft then right else left
        if IsHandle(other) then
            other = ValueOf(other)
        end
        if handleOnLeft then
            return operate(value, other)
        end
        return operate(other, value)
    end
end

local function LockedError(handle)
    error(string.format("%s: attempt to index method '%s'", Describe(rawget(handle, PARENT)), tostring(rawget(handle, KEY))), 2)
end

HandleMeta.__metatable = "The metatable is locked"

HandleMeta.__index = function(handle, key)
    CheckKey(handle, key)
    local state = StateOf(handle)
    local isRoot = rawget(handle, PARENT) == nil

    -- Destroy stays callable on a destroyed state (it does nothing).
    if state.Destroyed and isRoot and key == "Destroy" then
        return Child(handle, key, true)
    end

    state:AssertAlive()
    local value = ValueOf(handle)
    -- Leaves are opaque, like numbers: only methods.
    local isTable = Tree:IsData(value)
    if not isTable and not IsMethodName(state, isRoot, key) then
        error(string.format("%s: attempt to index %s value with '%s'", Describe(handle),
            if value == nil then "a nil" elseif Tree:IsLeaf(value) then "a leaf" else "a " .. typeof(value), tostring(key)), 2)
    end
    return Child(handle, key, not isTable)
end

HandleMeta.__newindex = function(handle, key, value)
    CheckKey(handle, key)
    local state, path = Resolve(handle)
    CheckWritable(state)
    table.insert(path, key)
    state:Set(path, Ingest(value, state, path))
end

HandleMeta.__call = function(handle, self, ...)
    local target = rawget(handle, PARENT)
    if target == nil then
        error(Describe(handle) .. ": attempt to call a DataState handle", 2)
    end

    local method = rawget(handle, KEY)
    local state = StateOf(target)
    if not IsMethodName(state, rawget(target, PARENT) == nil, method) then
        state:AssertAlive()
        local value = ValueOf(handle)
        error(string.format("%s: attempt to call a %s value", Describe(handle),
            if value == nil then "nil" else typeof(value)), 2)
    end

    if not rawequal(self, target) and not (IsHandle(self) and SameHandle(self, target)) then
        error(string.format("%s: call methods with ':', e.g. node:%s(...)", Describe(target), tostring(method)), 2)
    end

    if method == "Get" then
        state:AssertAlive()
        return state:Release(ValueOf(target))
    elseif method == "Destroy" then
        state:Destroy()
        return
    elseif method == "Batch" then
        CheckWritable(state)
        local fn = ...
        if type(fn) ~= "function" then
            error(string.format("%s:Batch expects a function, got %s", state:Describe({}), typeof(fn)), 2)
        end
        state:Batch(fn)
        return
    end

    local _, path = Resolve(target)
    if method == "Set" then
        CheckWritable(state)
        state:Set(path, Ingest((...), state, path))
        return
    elseif method == "Insert" then
        CheckWritable(state)
        if select("#", ...) >= 2 then
            local position, value = ...
            state:Insert(path, position, Ingest(value, state, path))
        else
            state:Insert(path, nil, Ingest((...), state, path))
        end
        return
    elseif method == "Remove" then
        CheckWritable(state)
        return state:Remove(path, (...))
    elseif method == "Touch" then
        CheckWritable(state)
        state:Touch(path)
        return
    elseif method == "Changed" or method == "ChildAdded" or method == "ChildRemoved"
        or method == "Observe" or method == "Each" then
        local callback = ...
        if type(callback) ~= "function" then
            error(string.format("%s:%s expects a function, got %s", state:Describe(path), method, typeof(callback)), 2)
        end
        if method == "Observe" then
            state:AssertAlive()
            return Observers:Observe(state, path, callback)
        elseif method == "Each" then
            state:AssertAlive()
            return Observers:Each(state, path, callback)
        end
        return state:Connect(path, method, callback)
    end

    -- options.RootMethods
    state:AssertAlive()
    return state.RootMethods[method](self, ...)
end

HandleMeta.__eq = function(a, b)
    return IsHandle(a) and IsHandle(b) and SameHandle(a, b)
end

HandleMeta.__tostring = function(handle)
    return Describe(handle)
end

HandleMeta.__len = function(handle)
    error(Describe(handle) .. ": attempt to get the length of a handle; use #node:Get()", 2)
end

HandleMeta.__iter = function(handle)
    error(Describe(handle) .. ": attempt to iterate a handle; iterate node:Get()", 2)
end

HandleMeta.__add = Arithmetic("+", function(a, b) return a + b end)
HandleMeta.__sub = Arithmetic("-", function(a, b) return a - b end)
HandleMeta.__mul = Arithmetic("*", function(a, b) return a * b end)
HandleMeta.__div = Arithmetic("/", function(a, b) return a / b end)

for key, value in HandleMeta do
    LockedMeta[key] = value
end
LockedMeta.__index = LockedError
LockedMeta.__newindex = LockedError

--= API Functions =--

Node.METHODS = METHODS
Node.ROOT_METHODS = ROOT_METHODS

-- The root handle of a state.
function Node.new(state)
    return setmetatable({ [STATE] = state }, HandleMeta)
end

function Node:IsHandle(value : any) : boolean
    return IsHandle(value)
end

-- Deep copy with every table frozen. Errors on handles.
function Node:Ingest(value : any, state : any?, path : { any }?) : any
    return Ingest(value, state, path)
end

-- Freezes value in place, leaves excepted. Errors on handles, and on leaves
-- when state takes none.
function Node:Adopt(value : any, state : any?, path : { any }?) : any
    if state and not state.AllowLeaves then
        return Tree:Adopt(value, IsHandle, state, path)
    end
    return Tree:Adopt(value, IsHandle)
end

function Node:IsLeaf(value : any) : boolean
    return Tree:IsLeaf(value)
end

function Node:MarkLeaf(value : { [any] : any })
    Tree:MarkLeaf(value)
end

-- For tests: the state and path behind a handle.
function Node:Inspect(handle) : (any, { any })
    return Resolve(handle)
end

--= Return Module =--
return Node

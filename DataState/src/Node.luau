--[[
    Node.luau
    Authors: Stratiz

    Description:
        Path handles. A handle is an empty table, so every key reaches __index.
        Method names aren't reserved: node.Get is a path until it's called.
--]]

--= Root =--
local Node = {}

--= Dependencies =--

local Tree = require(script.Parent:WaitForChild("Tree"))

--= Constants =--

local METHODS = {
    Get = true,
    Set = true,
    Changed = true,
    ChildAdded = true,
    ChildRemoved = true,
    Insert = true,
    Remove = true,
}

-- Only on the root handle.
local ROOT_METHODS = {
    Destroy = true,
}

--= Variables =--

-- [handle] = { State, Path, Locked }. Locked: the value isn't a table, so a method name can only be the method.
local Info = setmetatable({}, { __mode = "k" })
local HandleMeta = {}

--= Internal Functions =--

local function IsHandle(value : any) : boolean
    return type(value) == "table" and Info[value] ~= nil
end

local function NewHandle(state, path : { any }, locked : boolean)
    local handle = setmetatable({}, HandleMeta)
    Info[handle] = {
        State = state,
        Path = path,
        Locked = locked,
    }
    return handle
end

local function SamePath(a : { any }, b : { any }) : boolean
    if #a ~= #b then
        return false
    end
    for index, key in a do
        if not rawequal(key, b[index]) then
            return false
        end
    end
    return true
end

local function IsMethodName(state, path : { any }, key : any) : boolean
    if METHODS[key] then
        return true
    end
    return #path == 0 and (ROOT_METHODS[key] or state.RootMethods[key]) ~= nil
end

local function CheckKey(state, path : { any }, key : any)
    if key == nil then
        error(state:Describe(path) .. ": attempt to index with nil", 3)
    elseif key ~= key then
        error(state:Describe(path) .. ": attempt to index with NaN", 3)
    end
end

local function CheckWritable(state)
    state:AssertAlive()
    if state.ReadOnly then
        error(state:Describe({}) .. " is read-only", 0)
    end
end

local function Ingest(value : any) : any
    return Tree:Ingest(value, IsHandle)
end

local function ValueOf(info) : any
    return info.State:Get(info.Path)
end

local function Arithmetic(symbol : string, operate : (number, number) -> number)
    return function(left, right)
        local handleOnLeft = IsHandle(left)
        local info = Info[if handleOnLeft then left else right]
        local value = ValueOf(info)
        if type(value) ~= "number" then
            error(string.format("%s: attempt to perform arithmetic (%s) on a %s value",
                info.State:Describe(info.Path), symbol, if value == nil then "nil" else typeof(value)), 2)
        end

        local other = if handleOnLeft then right else left
        if IsHandle(other) then
            other = ValueOf(Info[other])
        end
        if handleOnLeft then
            return operate(value, other)
        end
        return operate(other, value)
    end
end

HandleMeta.__metatable = "The metatable is locked"

HandleMeta.__index = function(handle, key)
    local info = Info[handle]
    local state, path = info.State, info.Path
    if info.Locked then
        error(string.format("%s: attempt to index method '%s'", state:Describe(path, #path - 1), tostring(path[#path])), 2)
    end
    CheckKey(state, path, key)

    -- Destroy stays callable on a destroyed state (it does nothing).
    if state.Destroyed and #path == 0 and key == "Destroy" then
        return NewHandle(state, { key }, true)
    end

    local value = state:Get(path)
    local isTable = type(value) == "table"
    if not isTable and not IsMethodName(state, path, key) then
        error(string.format("%s: attempt to index a %s value with '%s'", state:Describe(path),
            if value == nil then "nil" else typeof(value), tostring(key)), 2)
    end

    local childPath = table.clone(path)
    table.insert(childPath, key)
    return NewHandle(state, childPath, not isTable)
end

HandleMeta.__newindex = function(handle, key, value)
    local info = Info[handle]
    local state, path = info.State, info.Path
    if info.Locked then
        error(string.format("%s: attempt to index method '%s'", state:Describe(path, #path - 1), tostring(path[#path])), 2)
    end
    CheckKey(state, path, key)
    CheckWritable(state)

    local childPath = table.clone(path)
    table.insert(childPath, key)
    state:Set(childPath, Ingest(value))
end

HandleMeta.__call = function(handle, self, ...)
    local info = Info[handle]
    local state, path = info.State, info.Path
    local depth = #path
    if depth == 0 then
        error(state:Describe(path) .. ": attempt to call a DataState handle", 2)
    end

    local method = path[depth]
    local target = table.move(path, 1, depth - 1, 1, {})
    if not IsMethodName(state, target, method) then
        local value = state:Get(path)
        error(string.format("%s: attempt to call a %s value", state:Describe(path),
            if value == nil then "nil" else typeof(value)), 2)
    end

    local selfInfo = IsHandle(self) and Info[self]
    if not selfInfo or selfInfo.State ~= state or not SamePath(selfInfo.Path, target) then
        error(string.format("%s: call methods with ':', e.g. node:%s(...)", state:Describe(target), tostring(method)), 2)
    end

    if method == "Get" then
        return state:Get(target)
    elseif method == "Set" then
        CheckWritable(state)
        state:Set(target, Ingest((...)))
        return
    elseif method == "Insert" then
        CheckWritable(state)
        if select("#", ...) >= 2 then
            local position, value = ...
            state:Insert(target, position, Ingest(value))
        else
            state:Insert(target, nil, Ingest((...)))
        end
        return
    elseif method == "Remove" then
        CheckWritable(state)
        return state:Remove(target, (...))
    elseif method == "Changed" or method == "ChildAdded" or method == "ChildRemoved" then
        local callback = ...
        if type(callback) ~= "function" then
            error(string.format("%s:%s expects a function, got %s", state:Describe(target), method, typeof(callback)), 2)
        end
        return state:Connect(target, method, callback)
    elseif method == "Destroy" then
        state:Destroy()
        return
    end

    -- options.RootMethods
    state:AssertAlive()
    return state.RootMethods[method](self, ...)
end

HandleMeta.__eq = function(a, b)
    local infoA, infoB = Info[a], Info[b]
    return infoA ~= nil and infoB ~= nil and infoA.State == infoB.State and SamePath(infoA.Path, infoB.Path)
end

HandleMeta.__tostring = function(handle)
    local info = Info[handle]
    return info.State:Describe(info.Path)
end

HandleMeta.__len = function(handle)
    local info = Info[handle]
    error(info.State:Describe(info.Path) .. ": attempt to get the length of a handle; use #node:Get()", 2)
end

HandleMeta.__iter = function(handle)
    local info = Info[handle]
    error(info.State:Describe(info.Path) .. ": attempt to iterate a handle; iterate node:Get()", 2)
end

HandleMeta.__add = Arithmetic("+", function(a, b) return a + b end)
HandleMeta.__sub = Arithmetic("-", function(a, b) return a - b end)
HandleMeta.__mul = Arithmetic("*", function(a, b) return a * b end)
HandleMeta.__div = Arithmetic("/", function(a, b) return a / b end)

--= API Functions =--

Node.METHODS = METHODS
Node.ROOT_METHODS = ROOT_METHODS
-- The root handle of a state.
function Node.new(state)
    return NewHandle(state, {}, false)
end

function Node:IsHandle(value : any) : boolean
    return IsHandle(value)
end

-- Deep copy with every table frozen. Errors on handles.
function Node:Ingest(value : any) : any
    return Ingest(value)
end

-- Freezes value in place. Errors on handles.
function Node:Adopt(value : any) : any
    return Tree:Adopt(value, IsHandle)
end

-- For tests: the state and path behind a handle.
function Node:Inspect(handle) : (any, { any })
    local info = Info[handle]
    return info.State, table.clone(info.Path)
end

--= Return Module =--
return Node

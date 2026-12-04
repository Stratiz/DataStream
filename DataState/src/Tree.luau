--[[
    Tree.luau
    Authors: Stratiz

    Description:
        Copy-on-write helpers for frozen data trees. A write clones the tables
        along its path and shares everything else. Inside a batch, tables the
        batch already cloned (owned) are written in place and frozen at the end.
--]]

--= Root =--
local Tree = {}

--= Types =--

export type Path = { any }
type IsHandle = (value : any) -> boolean

--= Variables =--

-- Tables frozen all the way down, safe to share instead of copy.
local DeepFrozen : { [any] : boolean } = setmetatable({}, { __mode = "k" }) :: any

--= Internal Functions =--

local function MarkFrozen(target : { [any] : any })
    if not table.isfrozen(target) then
        table.freeze(target)
    end
    DeepFrozen[target] = true
end

local function RejectHandle(value : any, isHandle : IsHandle)
    if isHandle(value) then
        error("can't store a DataState handle as a value; store handle:Get() instead", 0)
    end
end

local function CopyAndFreeze(value : any, isHandle : IsHandle, seen : { [any] : any }) : any
    if type(value) ~= "table" then
        return value
    end
    if DeepFrozen[value] then
        return value
    end
    RejectHandle(value, isHandle)

    local existing = seen[value]
    if existing ~= nil then
        return existing
    end

    local copy = {}
    seen[value] = copy
    for key, child in next, value do
        copy[CopyAndFreeze(key, isHandle, seen)] = CopyAndFreeze(child, isHandle, seen)
    end

    local metatable = getmetatable(value)
    if type(metatable) == "table" then
        setmetatable(copy, metatable)
    end

    MarkFrozen(copy)
    return copy
end

-- owned tables are the batch's own clones: writable until frozen.
local function Own(target : { [any] : any }, owned : { [any] : boolean }) : { [any] : any }
    if owned[target] then
        return target
    end
    local copy = table.clone(target)
    owned[copy] = true
    return copy
end

local function FreezeInPlace(value : any, isHandle : IsHandle, seen : { [any] : boolean })
    if type(value) ~= "table" or DeepFrozen[value] or seen[value] then
        return
    end
    RejectHandle(value, isHandle)
    seen[value] = true

    for key, child in next, value do
        FreezeInPlace(key, isHandle, seen)
        FreezeInPlace(child, isHandle, seen)
    end
    MarkFrozen(value)
end

--= API Functions =--

-- Deep copy with every table frozen. Tables read from a state are shared as is.
function Tree:Ingest(value : any, isHandle : IsHandle) : any
    return CopyAndFreeze(value, isHandle, {})
end

-- Freezes value in place. The caller must not modify it afterwards.
function Tree:Adopt(value : any, isHandle : IsHandle) : any
    FreezeInPlace(value, isHandle, {})
    return value
end

-- Raw reads, so a stored table's metatable never affects paths.
function Tree:GetAt(root : any, path : Path, length : number?) : any
    local current = root
    for index = 1, length or #path do
        if type(current) ~= "table" then
            return nil
        end
        current = rawget(current, path[index])
    end
    return current
end

-- Returns (newRoot, oldValue), or (nil, nil, depth) when path[1..depth] isn't a
-- table. newRoot is root when nothing changed. value must already be frozen.
function Tree:SetAt(root : { [any] : any }, path : Path, value : any) : ({ [any] : any }?, any, number?)
    local length = #path
    local parents = table.create(length) :: { { [any] : any } }
    local current = root
    for index = 1, length - 1 do
        parents[index] = current
        local nextValue = rawget(current, path[index])
        if type(nextValue) ~= "table" then
            return nil, nil, index
        end
        current = nextValue
    end
    parents[length] = current

    local oldValue = rawget(current, path[length])
    if rawequal(oldValue, value) then
        return root, oldValue
    end

    local child = value
    for index = length, 1, -1 do
        local clone = table.clone(parents[index])
        rawset(clone, path[index], child)
        MarkFrozen(clone)
        child = clone
    end
    return child, oldValue
end

-- SetAt for a batch: tables on the path are cloned once, into owned, and
-- written in place after that. Same returns as SetAt.
function Tree:SetOwned(root : { [any] : any }, path : Path, value : any, owned : { [any] : boolean }) : ({ [any] : any }?, any, number?)
    local length = #path
    local current = root
    for index = 1, length - 1 do
        local nextValue = rawget(current, path[index])
        if type(nextValue) ~= "table" then
            return nil, nil, index
        end
        current = nextValue
    end

    local oldValue = rawget(current, path[length])
    if rawequal(oldValue, value) then
        return root, oldValue
    end

    -- An owned table's ancestors are owned too, so this stops copying early.
    local newRoot = Own(root, owned)
    current = newRoot
    for index = 1, length - 1 do
        local key = path[index]
        local child = rawget(current, key)
        if not owned[child] then
            child = Own(child, owned)
            rawset(current, key, child)
        end
        current = child
    end
    rawset(current, path[length], value)
    return newRoot, oldValue
end

-- A value read during a batch: freezes it if the batch owns it, with the owned
-- tables under it, so the reader's snapshot never changes. A later write copies again.
function Tree:Release(value : any, owned : { [any] : boolean })
    if type(value) ~= "table" or not owned[value] then
        return
    end
    owned[value] = nil
    for _, child in next, value do
        if type(child) == "table" and owned[child] then
            Tree:Release(child, owned)
        end
    end
    MarkFrozen(value)
end

-- Ends a batch: every owned table is frozen.
function Tree:SealAll(owned : { [any] : boolean })
    for target in owned do
        MarkFrozen(target)
    end
    table.clear(owned)
end

-- Freezes a freshly built table and marks it as frozen all the way down.
function Tree:Seal(target : { [any] : any }) : { [any] : any }
    MarkFrozen(target)
    return target
end

--= Return Module =--
return Tree

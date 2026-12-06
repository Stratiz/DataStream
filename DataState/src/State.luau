--[[
    State.luau
    Authors: Stratiz

    Description:
        One state: the frozen root every change replaces, the write hook and the
        listener tree. Each change is applied, then passed to OnWrite, then to
        listeners. In a batch, OnWrite and listeners run once the batch ends.
--]]

--= Root =--
local State = {}
State.__index = State

--= Dependencies =--

local Tree = require(script.Parent:WaitForChild("Tree"))
local Listeners = require(script.Parent:WaitForChild("Listeners"))

--= Types =--

export type Change = {
    Path : { any },
    Value : any,
    Op : "Set" | "Insert" | "Remove",
    Position : number?,
    NewLength : number?,
}

-- An open batch: the root it started from, the tables it cloned (writable
-- until it ends), its changes in order, and the paths it ran Insert or Remove on.
type Batch = {
    StartRoot : { [any] : any },
    Owned : { [any] : boolean },
    Changes : { Change },
    ArrayOps : { { any } },
    Touched : { { any } },
}

export type State = typeof(setmetatable(
    {} :: {
        Root : { [any] : any },
        OpenBatch : Batch?,
        Name : string?,
        ReadOnly : boolean,
        OnWrite : ((Change) -> ())?,
        OnDestroy : (() -> ())?,
        AllowLeaves : boolean,
        RootMethods : { [string] : (...any) -> ...any },
        Listeners : Listeners.Listeners,
        Destroyed : boolean,
    },
    State
))

--= Constants =--

local IDENTIFIER = "^[%a_][%w_]*$"
local ROOT_PATH = table.freeze({})

--= Internal Functions =--

local function DescribeKey(key : any) : string
    if type(key) == "string" and string.match(key, IDENTIFIER) then
        return "." .. key
    elseif type(key) == "string" then
        return string.format("[%q]", key)
    else
        return "[" .. tostring(key) .. "]"
    end
end

local function IsPosition(value : any) : boolean
    return type(value) == "number" and value % 1 == 0
end

-- Raw read: inside a batch this can be a table the batch is still writing.
local function Kind(value : any) : string
    if value == nil then
        return "nil"
    elseif Tree:IsLeaf(value) then
        return "a leaf"
    end
    return "a " .. typeof(value)
end

local function GetArray(self : State, path : { any }, verb : string) : { any }
    local array = self:Get(path)
    if not Tree:IsData(array) then
        error(string.format("can't %s %s: it's %s, not a table", verb, self:Describe(path), Kind(array)), 0)
    end
    return array
end

local function WithArray(self : State, path : { any }, newArray : { any }) : { [any] : any }
    if #path == 0 then
        return newArray
    end
    local batch = self.OpenBatch
    if batch then
        return (Tree:SetOwned(self.Root, path, newArray, batch.Owned)) :: { [any] : any }
    end
    return (Tree:SetAt(self.Root, path, newArray)) :: { [any] : any }
end

-- The array to change for an Insert or Remove: the batch's own copy when it has
-- one (changed in place), else a fresh clone.
local function EditableArray(self : State, array : { any }) : { any }
    local batch = self.OpenBatch
    if batch and batch.Owned[array] then
        return array
    end
    local copy = table.clone(array)
    if batch then
        batch.Owned[copy] = true
    end
    return copy
end

-- Freezes a fresh array outside a batch; a batch freezes its tables when it ends.
local function FinishArray(self : State, array : { any })
    if not self.OpenBatch then
        Tree:Seal(array)
    end
end

--= API Functions =--

function State.new(
    root : { [any] : any },
    name : string?,
    readOnly : boolean,
    onWrite : ((Change) -> ())?,
    rootMethods : { [string] : (...any) -> ...any },
    onDestroy : (() -> ())?,
    allowLeaves : boolean
) : State
    return setmetatable({
        Root = root,
        OpenBatch = nil,
        Name = name,
        ReadOnly = readOnly,
        OnWrite = onWrite,
        OnDestroy = onDestroy,
        AllowLeaves = allowLeaves,
        RootMethods = rootMethods,
        Listeners = Listeners.new(),
        Destroyed = false,
    }, State)
end

-- "DataState(Name).Toasts[1].Text" for errors and tostring. length cuts the path.
function State:Describe(path : { any }, length : number?) : string
    local parts = { if self.Name then "DataState(" .. self.Name .. ")" else "DataState" }
    for index = 1, length or #path do
        table.insert(parts, DescribeKey(path[index]))
    end
    return table.concat(parts)
end

function State:AssertAlive()
    if self.Destroyed then
        error(self:Describe({}) .. " was destroyed", 0)
    end
end

-- Raw read. Inside a batch, tables it returns may still change; Release them
-- before handing them to user code.
function State:Get(path : { any }) : any
    self:AssertAlive()
    if #path == 0 then
        return self.Root
    end
    return Tree:GetAt(self.Root, path)
end

-- Freezes a value read during a batch before user code sees it.
function State:Release(value : any) : any
    local batch = self.OpenBatch
    if batch then
        Tree:Release(value, batch.Owned)
    end
    return value
end

function State:Commit(oldRoot : { [any] : any }, newRoot : { [any] : any }, change : Change, isArrayOp : boolean)
    self.Root = newRoot
    local batch = self.OpenBatch
    if batch then
        table.insert(batch.Changes, change)
        if isArrayOp then
            table.insert(batch.ArrayOps, change.Path)
        end
        return
    end
    if self.OnWrite then
        self.OnWrite(change)
    end
    self.Listeners:Dispatch(oldRoot, newRoot, change.Path, isArrayOp)
end

-- Runs fn with writes grouped: each table is copied once however many writes
-- touch it, then OnWrite sees every change in order and listeners fire once,
-- from the values before the batch. If fn errors or yields, nothing is applied.
-- A batch inside a batch joins it.
function State:Batch(fn : () -> ())
    self:AssertAlive()
    if self.OpenBatch then
        fn()
        return
    end

    local batch : Batch = {
        StartRoot = self.Root,
        Owned = {},
        Changes = {},
        ArrayOps = {},
        Touched = {},
    }
    self.OpenBatch = batch
    local thread = coroutine.create(fn)
    local ok, err = coroutine.resume(thread)
    local yielded = coroutine.status(thread) ~= "dead"
    if yielded then
        task.cancel(thread)
    end
    self.OpenBatch = nil

    if yielded or not ok then
        self.Root = batch.StartRoot
        if yielded then
            error(self:Describe({}) .. ": a Batch function can't yield; nothing was applied", 0)
        end
        error(err, 0)
    end

    Tree:SealAll(batch.Owned)
    if self.Destroyed then
        return
    end
    if #batch.Changes > 0 then
        if self.OnWrite then
            for _, change in batch.Changes do
                self.OnWrite(change)
            end
        end
        self.Listeners:Dispatch(batch.StartRoot, self.Root, ROOT_PATH, false, batch.ArrayOps)
    end
    if #batch.Touched > 0 then
        local fired = {}
        for _, path in batch.Touched do
            self.Listeners:Touch(batch.StartRoot, self.Root, path, fired)
        end
    end
end

-- Fires Changed at path and its ancestors, with their current values as both
-- new and old: for leaves, whose insides DataState can't see. No OnWrite, since
-- no data changed. In a batch it fires once at the end, where the batch didn't.
function State:Touch(path : { any })
    self:AssertAlive()
    local batch = self.OpenBatch
    if batch then
        table.insert(batch.Touched, table.clone(path))
        return
    end
    self.Listeners:Touch(self.Root, self.Root, path, nil)
end

-- value must already be frozen. Writing the current value does nothing.
function State:Set(path : { any }, value : any) : any
    self:AssertAlive()
    local oldRoot = self.Root

    local newRoot, oldValue
    if #path == 0 then
        if not Tree:IsData(value) then
            error(string.format("can't write %s: the root must be a plain table, got %s", self:Describe(path), Kind(value)), 0)
        end
        newRoot, oldValue = value, oldRoot
    else
        local failedDepth
        local batch = self.OpenBatch
        if batch then
            newRoot, oldValue, failedDepth = Tree:SetOwned(oldRoot, path, value, batch.Owned)
        else
            newRoot, oldValue, failedDepth = Tree:SetAt(oldRoot, path, value)
        end
        if failedDepth then
            local blocker = Tree:GetAt(oldRoot, path, failedDepth)
            error(string.format("can't write %s: %s is %s", self:Describe(path), self:Describe(path, failedDepth),
                Kind(blocker)), 0)
        end
    end

    -- Not the roots: a batch writes its own root in place.
    if rawequal(oldValue, value) then
        return self:Release(oldValue)
    end

    self:Commit(oldRoot, newRoot :: { [any] : any }, {
        Path = table.clone(path),
        Value = value,
        Op = "Set",
    }, false)
    return self:Release(oldValue)
end

-- value must already be frozen. position defaults to the end.
function State:Insert(path : { any }, position : number?, value : any)
    self:AssertAlive()
    local array = GetArray(self, path, "insert into")
    if value == nil then
        error(string.format("can't insert nil into %s", self:Describe(path)), 0)
    end

    local length = #array
    local at = position or length + 1
    if not IsPosition(at) or at < 1 or at > length + 1 then
        error(string.format("can't insert into %s at %s: position must be a whole number from 1 to %d",
            self:Describe(path), tostring(position), length + 1), 0)
    end

    local newArray = EditableArray(self, array)
    table.insert(newArray, at, value)
    FinishArray(self, newArray)

    local oldRoot = self.Root
    self:Commit(oldRoot, WithArray(self, path, newArray), {
        Path = table.clone(path),
        Value = value,
        Op = "Insert",
        Position = at,
    }, true)
end

-- position defaults to the last element. An empty array without a position does nothing.
function State:Remove(path : { any }, position : number?) : any
    self:AssertAlive()
    local array = GetArray(self, path, "remove from")

    local length = #array
    if position == nil and length == 0 then
        return nil
    end
    local at = position or length
    if not IsPosition(at) or at < 1 or at > length then
        error(string.format("can't remove from %s at %s: position must be a whole number from 1 to %d",
            self:Describe(path), tostring(position), length), 0)
    end

    local newArray = EditableArray(self, array)
    local removed = table.remove(newArray, at)
    FinishArray(self, newArray)

    local oldRoot = self.Root
    self:Commit(oldRoot, WithArray(self, path, newArray), {
        Path = table.clone(path),
        Value = nil,
        Op = "Remove",
        Position = at,
        NewLength = #newArray,
    }, true)
    return self:Release(removed)
end

function State:Connect(path : { any }, event : Listeners.EventName, callback : (...any) -> ())
    self:AssertAlive()
    return self.Listeners:Connect(table.clone(path), event, callback)
end

function State:Destroy()
    if self.Destroyed then
        return
    end
    self.Destroyed = true
    self.Listeners:Destroy()
    if self.OnDestroy then
        self.OnDestroy()
    end
end

--= Return Module =--
return State

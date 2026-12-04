--[[
    State.luau
    Authors: Stratiz

    Description:
        One state: the frozen root every change replaces, the write hook and the
        listener tree. Each change is applied, then passed to OnWrite, then to listeners.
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

export type State = typeof(setmetatable(
    {} :: {
        Root : { [any] : any },
        Name : string?,
        ReadOnly : boolean,
        OnWrite : ((Change) -> ())?,
        RootMethods : { [string] : (...any) -> ...any },
        Listeners : Listeners.ListenerTree,
        Destroyed : boolean,
    },
    State
))

--= Constants =--

local IDENTIFIER = "^[%a_][%w_]*$"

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

local function GetArray(self : State, path : { any }, verb : string) : { any }
    local array = self:Get(path)
    if type(array) ~= "table" then
        error(string.format("can't %s %s: it's %s, not a table", verb, self:Describe(path),
            if array == nil then "nil" else "a " .. typeof(array)), 0)
    end
    return array
end

local function WithArray(self : State, path : { any }, newArray : { any }) : { [any] : any }
    if #path == 0 then
        return newArray
    end
    return (Tree.SetAt(self.Root, path, newArray)) :: { [any] : any }
end

--= API Functions =--

function State.new(
    root : { [any] : any },
    name : string?,
    readOnly : boolean,
    onWrite : ((Change) -> ())?,
    rootMethods : { [string] : (...any) -> ...any }
) : State
    return setmetatable({
        Root = root,
        Name = name,
        ReadOnly = readOnly,
        OnWrite = onWrite,
        RootMethods = rootMethods,
        Listeners = Listeners.new(),
        Destroyed = false,
    }, State)
end

-- "DataState(Name).Toasts[1].Text" for errors and tostring. length cuts the path.
function State.Describe(self : State, path : { any }, length : number?) : string
    local parts = { if self.Name then "DataState(" .. self.Name .. ")" else "DataState" }
    for index = 1, length or #path do
        table.insert(parts, DescribeKey(path[index]))
    end
    return table.concat(parts)
end

function State.AssertAlive(self : State)
    if self.Destroyed then
        error(self:Describe({}) .. " was destroyed", 0)
    end
end

function State.Get(self : State, path : { any }) : any
    self:AssertAlive()
    if #path == 0 then
        return self.Root
    end
    return Tree.GetAt(self.Root, path)
end

function State.Commit(self : State, oldRoot : { [any] : any }, newRoot : { [any] : any }, change : Change, isArrayOp : boolean)
    self.Root = newRoot
    if self.OnWrite then
        self.OnWrite(change)
    end
    Listeners.Dispatch(self.Listeners, oldRoot, newRoot, change.Path, isArrayOp)
end

-- value must already be frozen. Writing the current value does nothing.
function State.Set(self : State, path : { any }, value : any) : any
    self:AssertAlive()
    local oldRoot = self.Root

    local newRoot, oldValue
    if #path == 0 then
        if type(value) ~= "table" then
            error(string.format("can't write %s: the root must be a table, got %s", self:Describe(path), typeof(value)), 0)
        end
        newRoot, oldValue = value, oldRoot
    else
        local failedDepth
        newRoot, oldValue, failedDepth = Tree.SetAt(oldRoot, path, value)
        if failedDepth then
            local blocker = Tree.GetAt(oldRoot, path, failedDepth)
            error(string.format("can't write %s: %s is %s", self:Describe(path), self:Describe(path, failedDepth),
                if blocker == nil then "nil" else "a " .. typeof(blocker)), 0)
        end
    end

    if rawequal(newRoot, oldRoot) then
        return oldValue
    end

    self:Commit(oldRoot, newRoot :: { [any] : any }, {
        Path = table.clone(path),
        Value = value,
        Op = "Set",
    }, false)
    return oldValue
end

-- value must already be frozen. position defaults to the end.
function State.Insert(self : State, path : { any }, position : number?, value : any)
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

    local newArray = table.clone(array)
    table.insert(newArray, at, value)
    Tree.Seal(newArray)

    local oldRoot = self.Root
    self:Commit(oldRoot, WithArray(self, path, newArray), {
        Path = table.clone(path),
        Value = value,
        Op = "Insert",
        Position = at,
    }, true)
end

-- position defaults to the last element. An empty array without a position does nothing.
function State.Remove(self : State, path : { any }, position : number?) : any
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

    local newArray = table.clone(array)
    local removed = table.remove(newArray, at)
    Tree.Seal(newArray)

    local oldRoot = self.Root
    self:Commit(oldRoot, WithArray(self, path, newArray), {
        Path = table.clone(path),
        Value = nil,
        Op = "Remove",
        Position = at,
        NewLength = #newArray,
    }, true)
    return removed
end

function State.Connect(self : State, path : { any }, event : Listeners.EventName, callback : (...any) -> ())
    self:AssertAlive()
    return Listeners.Connect(self.Listeners, table.clone(path), event, callback)
end

function State.Destroy(self : State)
    if self.Destroyed then
        return
    end
    self.Destroyed = true
    Listeners.Destroy(self.Listeners)
end

--= Return Module =--
return State

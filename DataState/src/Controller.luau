--[[
    Controller.luau
    Authors: Stratiz

    Description:
        Privileged writes to one state. Ignores ReadOnly and freezes tables in
        place instead of copying them. Get is raw: inside a batch it can return
        tables the batch is still writing, so don't keep them.
--]]

--= Root =--
local Controller = {}
Controller.__index = Controller

--= Dependencies =--

local Node = require(script.Parent:WaitForChild("Node"))

--= Internal Functions =--

local function CheckPath(path : any) : { any }
    if type(path) ~= "table" or Node:IsHandle(path) then
        error("controller paths are arrays of keys, e.g. { \"Toasts\", 1 }", 3)
    end
    for index = 1, #path do
        if path[index] ~= path[index] then
            error("controller path has a NaN key", 3)
        end
    end
    return path
end

local function Adopt(value : any, state, path : { any }) : any
    return Node:Adopt(value, state, path)
end

--= API Functions =--

function Controller.new(state)
    return setmetatable({
        _state = state,
    }, Controller)
end

function Controller:Get(path : { any }) : any
    return self._state:Get(CheckPath(path))
end

function Controller:Set(path : { any }, value : any) : any
    return self._state:Set(CheckPath(path), Adopt(value, self._state, path))
end

-- controller:Insert(path, value) or controller:Insert(path, position, value)
function Controller:Insert(path : { any }, ... : any)
    CheckPath(path)
    if select("#", ...) >= 2 then
        local position, value = ...
        self._state:Insert(path, position, Adopt(value, self._state, path))
    else
        self._state:Insert(path, nil, Adopt((...), self._state, path))
    end
end

function Controller:Remove(path : { any }, position : number?) : any
    return self._state:Remove(CheckPath(path), position)
end

-- Fires Changed at path and its ancestors without a write (see State:Touch).
function Controller:Touch(path : { any })
    self._state:Touch(CheckPath(path))
end

-- Writes inside fn are applied together; see the README's Batch section.
function Controller:Batch(fn : () -> ())
    if type(fn) ~= "function" then
        error("controller:Batch expects a function, got " .. typeof(fn), 2)
    end
    self._state:Batch(fn)
end

function Controller:Destroy()
    self._state:Destroy()
end

--= Return Module =--
return Controller

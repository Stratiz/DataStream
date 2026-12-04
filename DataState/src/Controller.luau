--[[
    Controller.luau
    Authors: Stratiz

    Description:
        Privileged writes to one state. Ignores ReadOnly and freezes tables in
        place instead of copying them.
--]]

--= Root =--
local Controller = {}
Controller.__index = Controller

--= Dependencies =--

local Tree = require(script.Parent:WaitForChild("Tree"))
local Node = require(script.Parent:WaitForChild("Node"))

--= Internal Functions =--

local function CheckPath(path : any) : { any }
    if type(path) ~= "table" or Node.IsHandle(path) then
        error("controller paths are arrays of keys, e.g. { \"Toasts\", 1 }", 3)
    end
    for index = 1, #path do
        if path[index] ~= path[index] then
            error("controller path has a NaN key", 3)
        end
    end
    return path
end

local function Adopt(value : any) : any
    return Tree.Adopt(value, Node.IsHandle)
end

--= API Functions =--

function Controller.new(state)
    return setmetatable({
        _state = state,
    }, Controller)
end

function Controller.Get(self, path : { any }) : any
    return self._state:Get(CheckPath(path))
end

function Controller.Set(self, path : { any }, value : any) : any
    return self._state:Set(CheckPath(path), Adopt(value))
end

-- controller:Insert(path, value) or controller:Insert(path, position, value)
function Controller.Insert(self, path : { any }, ... : any)
    CheckPath(path)
    if select("#", ...) >= 2 then
        local position, value = ...
        self._state:Insert(path, position, Adopt(value))
    else
        self._state:Insert(path, nil, Adopt((...)))
    end
end

function Controller.Remove(self, path : { any }, position : number?) : any
    return self._state:Remove(CheckPath(path), position)
end

function Controller.Destroy(self)
    self._state:Destroy()
end

--= Return Module =--
return Controller

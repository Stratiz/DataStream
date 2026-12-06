--[[
    DataState.luau
    Authors: Stratiz

    Description:
        Immutable state trees with path handles and change signals.

    Usage:
        local ui = DataState.new({ MenuOpen = false, Toasts = {} })
        ui.MenuOpen = true
        ui.MenuOpen:Changed(function(new, old) end)

        local typed : DataState.State<UI> = DataState.new(initial)
--]]

--= Root =--
local DataState = {}

--= Dependencies =--

local Types = require(script:WaitForChild("Types"))
local State = require(script:WaitForChild("State"))
local Node = require(script:WaitForChild("Node"))
local Controller = require(script:WaitForChild("Controller"))

--= Types =--

export type State<T> = Types.State<T>
export type ReadOnlyState<T> = Types.ReadOnlyState<T>
export type Node<T> = Types.Node<T>
export type ReadOnlyNode<T> = Types.ReadOnlyNode<T>
export type Connection = Types.Connection
export type Controller = Types.Controller
export type Change = Types.Change
export type Options = Types.Options
export type Leaf<T> = Types.Leaf<T>

--= Constants =--

local OPTION_TYPES = {
    Name = "string",
    ReadOnly = "boolean",
    OnWrite = "function",
    OnDestroy = "function",
    RootMethods = "table",
    AllowLeaves = "boolean",
}

--= Internal Functions =--

local function CheckOptions(options : any) : Options
    if options == nil then
        return {}
    end
    if type(options) ~= "table" then
        error("DataState.new options must be a table, got " .. typeof(options), 3)
    end

    for key, value in options do
        local expected = OPTION_TYPES[key]
        if not expected then
            error(string.format("DataState.new: unknown option '%s'", tostring(key)), 3)
        end
        if type(value) ~= expected then
            error(string.format("DataState.new: option '%s' must be a %s, got %s", tostring(key), expected, typeof(value)), 3)
        end
    end

    if options.RootMethods then
        for name, method in options.RootMethods do
            if type(name) ~= "string" or type(method) ~= "function" then
                error("DataState.new: RootMethods maps method names to functions", 3)
            end
            if Node.METHODS[name] or Node.ROOT_METHODS[name] then
                error(string.format("DataState.new: RootMethods can't replace the built-in method '%s'", name), 3)
            end
        end
    end

    return options
end

--= API Functions =--

-- Returns the root handle and the state's controller.
local function new(initial : {}, options : Options?) : (State<any>, Controller)
    if type(initial) ~= "table" or Node:IsHandle(initial) or Node:IsLeaf(initial) then
        error("DataState.new expects a plain table as the initial value, got "
            .. (if Node:IsLeaf(initial) then "a leaf" else typeof(initial)), 2)
    end
    local checked = CheckOptions(options)

    local state = State.new({}, checked.Name, checked.ReadOnly == true, checked.OnWrite, checked.RootMethods or {},
        checked.OnDestroy, checked.AllowLeaves ~= false)
    state.Root = Node:Ingest(initial, state, {})

    return Node.new(state) :: any, Controller.new(state) :: any
end

-- Marks a plain table as a leaf: stored by reference, never copied, frozen or
-- looked into, like a number. Returns the same table. A table with a metatable
-- is a leaf already.
function DataState:Leaf<T>(value : T) : Types.Leaf<T>
    if type(value) ~= "table" or Node:IsHandle(value) then
        error("DataState:Leaf expects a table, got " .. typeof(value), 2)
    end
    Node:MarkLeaf(value :: any)
    return value :: any
end

DataState.new = new :: Types.New

--= Return Module =--
return DataState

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
local Tree = require(script:WaitForChild("Tree"))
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

--= Constants =--

local OPTION_TYPES = {
    Name = "string",
    ReadOnly = "boolean",
    OnWrite = "function",
    RootMethods = "table",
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
    if type(initial) ~= "table" or Node.IsHandle(initial) then
        error("DataState.new expects a table as the initial value, got " .. typeof(initial), 2)
    end
    local checked = CheckOptions(options)

    local root = Tree.Ingest(initial, Node.IsHandle)
    local state = State.new(root, checked.Name, checked.ReadOnly == true, checked.OnWrite, checked.RootMethods or {})

    return Node.Root(state) :: any, Controller.new(state) :: any
end

DataState.new = new :: Types.New

--= Return Module =--
return DataState

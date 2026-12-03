--!strict
--[[
    DataState
    Stratiz

    Description:
        Immutable state trees with path handles and change signals.

        local ui = DataState.new({ MenuOpen = false, Toasts = {} })
        ui.MenuOpen = true
        ui.MenuOpen:Changed(function(new, old) end)

        Typed: local ui: DataState.State<UI> = DataState.new(initial)

        See README.md for the full API.

--]]

--= Root =--
local DataState = {}

--= Dependencies =--

local Types = require(script:WaitForChild("Types"))
local Tree = require(script:WaitForChild("Tree"))
local State = require(script:WaitForChild("State"))
local Node = require(script:WaitForChild("Node"))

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

local function CheckPath(path: any): { any }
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

local function CheckOptions(options: any): Options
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

--= Controller =--

local Controller = {}
Controller.__index = Controller

function Controller.Get(self: any, path: { any }): any
	return self._state:Get(CheckPath(path))
end

function Controller.Set(self: any, path: { any }, value: any): any
	return self._state:Set(CheckPath(path), Tree.Adopt(value, Node.IsHandle))
end

function Controller.Insert(self: any, path: { any }, ...: any)
	CheckPath(path)
	if select("#", ...) >= 2 then
		local position, value = ...
		self._state:Insert(path, position, Tree.Adopt(value, Node.IsHandle))
	else
		self._state:Insert(path, nil, Tree.Adopt((...), Node.IsHandle))
	end
end

function Controller.Remove(self: any, path: { any }, position: number?): any
	return self._state:Remove(CheckPath(path), position)
end

function Controller.Destroy(self: any)
	self._state:Destroy()
end

--= API Functions =--

-- Creates a state from a copy of initial. Returns the root handle and the
-- state's controller (only needed for ReadOnly states and other advanced use).
local function new(initial: {}, options: Options?): (State<any>, Controller)
	if type(initial) ~= "table" or Node.IsHandle(initial) then
		error("DataState.new expects a table as the initial value, got " .. typeof(initial), 2)
	end
	local checked = CheckOptions(options)

	local root = Tree.Ingest(initial, Node.IsHandle)
	local state = State.new(root, checked.Name, checked.ReadOnly == true, checked.OnWrite, checked.RootMethods or {})

	local controller = setmetatable({ _state = state }, Controller)
	return Node.Root(state) :: any, controller :: any
end

DataState.new = new :: Types.New

--= Return Module =--
return DataState

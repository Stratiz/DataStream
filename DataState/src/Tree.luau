--!strict
--[[
    Tree.luau
    Stratiz

    Description:
        Helpers for frozen data trees. Every table a state holds is frozen all
        the way down and never modified: a write clones the tables along its
        path (copy-on-write) and shares everything else.

        DeepFrozen remembers which tables are known to be frozen all the way
        down, so a value read from a state can be stored again without copying.

--]]

--= Root =--
local Tree = {}

--= Types =--

export type Path = { any }
type IsHandle = (value: any) -> boolean

--= Variables =--

-- Weak keys: an entry disappears with its table.
local DeepFrozen: { [any]: boolean } = setmetatable({}, { __mode = "k" }) :: any

--= Internal Functions =--

local function MarkFrozen(target: { [any]: any })
	if not table.isfrozen(target) then
		table.freeze(target)
	end
	DeepFrozen[target] = true
end

local function RejectHandle(value: any, isHandle: IsHandle)
	if isHandle(value) then
		error("can't store a DataState handle as a value; store handle:Read() instead", 0)
	end
end

local function CopyAndFreeze(value: any, isHandle: IsHandle, seen: { [any]: any }): any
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

local function FreezeInPlace(value: any, isHandle: IsHandle, seen: { [any]: boolean })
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

-- Deep copy of value with every table frozen. Tables already known to be frozen
-- all the way down (read from a state) are shared, not copied. Cycle-safe.
function Tree.Ingest(value: any, isHandle: IsHandle): any
	return CopyAndFreeze(value, isHandle, {})
end

-- Freezes value and everything under it without copying. The caller hands the
-- table over and must not modify it afterwards.
function Tree.Adopt(value: any, isHandle: IsHandle): any
	FreezeInPlace(value, isHandle, {})
	return value
end

-- Value at path, or nil when anything along the way is missing or not a table.
-- Reads raw keys: a stored table's metatable never affects paths.
function Tree.GetAt(root: any, path: Path, length: number?): any
	local current = root
	for index = 1, length or #path do
		if type(current) ~= "table" then
			return nil
		end
		current = rawget(current, path[index])
	end
	return current
end

-- Copy-on-write write. Returns (newRoot, oldValue) on success; newRoot is root
-- itself when value is already there. Returns (nil, nil, depth) when the value
-- at path[1..depth] isn't a table, so the write has nowhere to go. path must
-- not be empty, and value must already be frozen if it's a table.
function Tree.SetAt(root: { [any]: any }, path: Path, value: any): ({ [any]: any }?, any, number?)
	local length = #path
	local parents = table.create(length) :: { { [any]: any } }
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

-- Freezes a freshly built table (e.g. an array clone) and records it.
function Tree.Seal(target: { [any]: any }): { [any]: any }
	MarkFrozen(target)
	return target
end

--= Return Module =--
return Tree

--!strict
--[[
    Listeners.luau
    Stratiz

    Description:
        Listener tree and change dispatch for one state.

        Listeners live in a tree that mirrors the paths being listened to. Each
        node holds up to one Signal per event (Changed, ChildAdded,
        ChildRemoved), created by the first listener and destroyed with the
        last; empty nodes are pruned so Instance keys aren't kept alive.

        Dispatch compares the roots from before and after a change. Because
        every write is copy-on-write, a value that kept its identity didn't
        change, and neither did anything under it, so whole subtrees are
        skipped with one comparison.

--]]

--= Root =--
local Listeners = {}

--= Dependencies =--

local Signal = require(script.Parent:WaitForChild("Packages"):WaitForChild("Signal"))

--= Types =--

export type EventName = "Changed" | "ChildAdded" | "ChildRemoved"

type Entry = {
	Signal: any,
	Connections: { [any]: boolean },
}

type ListenerNode = {
	Parent: ListenerNode?,
	Key: any,
	Children: { [any]: ListenerNode }?,
	Changed: Entry?,
	ChildAdded: Entry?,
	ChildRemoved: Entry?,
}

export type ListenerTree = {
	Root: ListenerNode,
}

--= Internal Functions =--

local function IsEmpty(node: ListenerNode): boolean
	return node.Children == nil and node.Changed == nil and node.ChildAdded == nil and node.ChildRemoved == nil
end

-- Unlinks node and any ancestors it leaves empty. The root is never unlinked.
local function Prune(node: ListenerNode)
	local current: ListenerNode? = node
	while current and current.Parent and IsEmpty(current) do
		local parent = current.Parent :: ListenerNode
		local children = parent.Children
		if children and children[current.Key] == current then
			children[current.Key] = nil
			if next(children) == nil then
				parent.Children = nil
			end
		end
		current = parent
	end
end

local function Fire(entry: Entry?, ...: any)
	if entry then
		entry.Signal:Fire(...)
	end
end

local function Child(value: any, key: any): any
	if type(value) == "table" then
		return rawget(value, key)
	end
	return nil
end

-- Reports keys that disappeared from or appeared in a listened table.
local function DiffChildren(node: ListenerNode, oldValue: any, newValue: any)
	local removedEntry, addedEntry = node.ChildRemoved, node.ChildAdded
	if not removedEntry and not addedEntry then
		return
	end

	local oldTable = if type(oldValue) == "table" then oldValue else nil
	local newTable = if type(newValue) == "table" then newValue else nil

	if removedEntry and oldTable then
		for key, child in next, oldTable do
			if newTable == nil or rawget(newTable, key) == nil then
				removedEntry.Signal:Fire(key, child)
			end
		end
	end
	if addedEntry and newTable then
		for key, child in next, newTable do
			if oldTable == nil or rawget(oldTable, key) == nil then
				addedEntry.Signal:Fire(key, child)
			end
		end
	end
end

-- Everything under a changed value: Changed and child events for each listened
-- value that differs, parents before children.
local function Descend(node: ListenerNode, oldValue: any, newValue: any)
	local children = node.Children
	if not children then
		return
	end

	-- Listeners run synchronously and may connect or disconnect mid-dispatch.
	for key, child in table.clone(children) do
		local oldChild, newChild = Child(oldValue, key), Child(newValue, key)
		if not rawequal(oldChild, newChild) then
			Fire(child.Changed, newChild, oldChild)
			DiffChildren(child, oldChild, newChild)
			Descend(child, oldChild, newChild)
		end
	end
end

local function DestroyNode(node: ListenerNode)
	for _, event in { "Changed", "ChildAdded", "ChildRemoved" } do
		local entry = (node :: any)[event] :: Entry?
		if entry then
			for connection in table.clone(entry.Connections) do
				connection:Disconnect()
			end
			entry.Signal:Destroy()
			;(node :: any)[event] = nil
		end
	end
	if node.Children then
		for _, child in table.clone(node.Children) do
			DestroyNode(child)
		end
		node.Children = nil
	end
end

--= API Functions =--

function Listeners.new(): ListenerTree
	return {
		Root = {
			Key = nil,
		},
	}
end

-- Connects callback to event at path. Returns a SignalConnection whose
-- Disconnect also cleans up the listener tree.
function Listeners.Connect(tree: ListenerTree, path: { any }, event: EventName, callback: (...any) -> ())
	local node = tree.Root
	for _, key in path do
		local children = node.Children
		if not children then
			children = {}
			node.Children = children
		end
		local child = (children :: { [any]: ListenerNode })[key]
		if not child then
			child = {
				Parent = node,
				Key = key,
			} :: ListenerNode
			;(children :: { [any]: ListenerNode })[key] = child
		end
		node = child :: ListenerNode
	end

	local entry = (node :: any)[event] :: Entry?
	if not entry then
		entry = {
			Signal = Signal.new(),
			Connections = {},
		}
		;(node :: any)[event] = entry
	end
	local activeEntry = entry :: Entry

	local inner = activeEntry.Signal:Connect(callback)
	local connection
	connection = Signal.connection(function()
		inner:Disconnect()
		activeEntry.Connections[connection] = nil
		if next(activeEntry.Connections) == nil and (node :: any)[event] == activeEntry then
			activeEntry.Signal:Destroy()
			;(node :: any)[event] = nil
			Prune(node)
		end
	end)
	activeEntry.Connections[connection] = true
	return connection
end

-- Fires listeners for one applied change. path is where the change happened
-- (the array, for Insert and Remove). isArrayOp skips child events on that
-- array: its members aren't children.
function Listeners.Dispatch(tree: ListenerTree, oldRoot: any, newRoot: any, path: { any }, isArrayOp: boolean)
	local node: ListenerNode = tree.Root
	local oldValue, newValue = oldRoot, newRoot
	local depth = #path

	-- The root, then each value down to the change.
	for index = 0, depth do
		if not rawequal(oldValue, newValue) then
			Fire(node.Changed, newValue, oldValue)
		end
		if index == depth then
			break
		end

		local key = path[index + 1]
		local oldChild, newChild = Child(oldValue, key), Child(newValue, key)

		-- Only the table holding the changed value can gain or lose a key.
		if index == depth - 1 then
			if oldChild == nil and newChild ~= nil then
				Fire(node.ChildAdded, key, newChild)
			elseif newChild == nil and oldChild ~= nil then
				Fire(node.ChildRemoved, key, oldChild)
			end
		end

		local children = node.Children
		local nextNode = children and children[key]
		if not nextNode then
			return
		end
		node, oldValue, newValue = nextNode, oldChild, newChild
	end

	if not isArrayOp then
		DiffChildren(node, oldValue, newValue)
	end
	Descend(node, oldValue, newValue)
end

-- Disconnects every listener in the tree.
function Listeners.Destroy(tree: ListenerTree)
	DestroyNode(tree.Root)
end

-- Whether the tree holds nothing (no listeners, no leftover nodes).
function Listeners.IsEmpty(tree: ListenerTree): boolean
	return IsEmpty(tree.Root)
end

--= Return Module =--
return Listeners

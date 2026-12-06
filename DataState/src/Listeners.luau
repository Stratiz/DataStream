--[[
    Listeners.luau
    Authors: Stratiz

    Description:
        Listener tree and change dispatch for one state. Writes are copy-on-write,
        so a value that kept its identity is unchanged along with everything under it.
--]]

--= Root =--
local Listeners = {}
Listeners.__index = Listeners

--= Dependencies =--

local Signal = require(script.Parent:WaitForChild("Packages"):WaitForChild("Signal"))
local Tree = require(script.Parent:WaitForChild("Tree"))

--= Types =--

-- Keys is internal, for Each: (new, old, key) when one key of the table was
-- written, or (new, old) when its keys may have changed in any way.
export type EventName = "Changed" | "ChildAdded" | "ChildRemoved" | "Keys"

type Entry = {
    Signal : any,
    Connections : { [any] : boolean },
}

type ListenerNode = {
    Parent : ListenerNode?,
    Key : any,
    Children : { [any] : ListenerNode }?,
    Changed : Entry?,
    ChildAdded : Entry?,
    ChildRemoved : Entry?,
    Keys : Entry?,
}

export type Listeners = typeof(setmetatable({} :: {
    _root : ListenerNode,
}, Listeners))

--= Internal Functions =--

local function IsEmpty(node : ListenerNode) : boolean
    return node.Children == nil and node.Changed == nil and node.ChildAdded == nil and node.ChildRemoved == nil
        and node.Keys == nil
end

-- Empty nodes are unlinked so Instance keys aren't kept alive.
local function Prune(node : ListenerNode)
    local current : ListenerNode? = node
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

local function Fire(entry : Entry?, ... : any)
    if entry then
        entry.Signal:Fire(...)
    end
end

-- Leaves are opaque: nothing under them is a path.
local function Child(value : any, key : any) : any
    if Tree:IsData(value) then
        return rawget(value, key)
    end
    return nil
end

-- skip holds the nodes of arrays a batch ran Insert or Remove on: no child events.
local function DiffChildren(node : ListenerNode, oldValue : any, newValue : any, skip : { [ListenerNode] : boolean }?)
    local removedEntry, addedEntry = node.ChildRemoved, node.ChildAdded
    if not removedEntry and not addedEntry then
        return
    end
    if skip and skip[node] then
        return
    end

    local oldTable = if Tree:IsData(oldValue) then oldValue else nil
    local newTable = if Tree:IsData(newValue) then newValue else nil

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

local function Descend(node : ListenerNode, oldValue : any, newValue : any, skip : { [ListenerNode] : boolean }?)
    local children = node.Children
    if not children then
        return
    end

    -- Listeners run synchronously and may connect or disconnect mid-dispatch.
    for key, child in table.clone(children) do
        local oldChild, newChild = Child(oldValue, key), Child(newValue, key)
        if not rawequal(oldChild, newChild) then
            Fire(child.Changed, newChild, oldChild)
            DiffChildren(child, oldChild, newChild, skip)
            Fire(child.Keys, newChild, oldChild)
            Descend(child, oldChild, newChild, skip)
        end
    end
end

-- The listener nodes at these paths, where they exist.
local function NodesAt(root : ListenerNode, paths : { { any } }) : { [ListenerNode] : boolean }?
    local found = nil
    for _, path in paths do
        local node : ListenerNode? = root
        for _, key in path do
            local children = (node :: ListenerNode).Children
            node = children and children[key]
            if not node then
                break
            end
        end
        if node then
            found = found or {}
            found[node] = true
        end
    end
    return found
end

local function DestroyNode(node : ListenerNode)
    for _, event in { "Changed", "ChildAdded", "ChildRemoved", "Keys" } do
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

function Listeners.new() : Listeners
    return setmetatable({
        _root = {
            Key = nil,
        },
    }, Listeners)
end

function Listeners:Connect(path : { any }, event : EventName, callback : (...any) -> ())
    local node = self._root
    for _, key in path do
        local children = node.Children
        if not children then
            children = {}
            node.Children = children
        end
        local child = (children :: { [any] : ListenerNode })[key]
        if not child then
            child = {
                Parent = node,
                Key = key,
            } :: ListenerNode
            ;(children :: { [any] : ListenerNode })[key] = child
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

-- For Insert and Remove, path is the array, which gets no child events. A
-- batch dispatches from the root, with the paths it ran Insert or Remove on.
function Listeners:Dispatch(oldRoot : any, newRoot : any, path : { any }, isArrayOp : boolean, arrayOpPaths : { { any } }?)
    local node : ListenerNode = self._root
    local skip = if arrayOpPaths and #arrayOpPaths > 0 then NodesAt(node, arrayOpPaths) else nil
    local oldValue, newValue = oldRoot, newRoot
    local depth = #path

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
            if (oldChild == nil) ~= (newChild == nil) then
                Fire(node.Keys, newValue, oldValue, key)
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
        DiffChildren(node, oldValue, newValue, skip)
    end
    if not rawequal(oldValue, newValue) then
        Fire(node.Keys, newValue, oldValue)
    end
    Descend(node, oldValue, newValue, skip)
end

-- Fires Changed along path, root first, at each listened node whose value kept
-- its identity from oldRoot to newRoot (a dispatch fired the others). fired
-- holds nodes already fired in this batch.
function Listeners:Touch(oldRoot : any, newRoot : any, path : { any }, fired : { [ListenerNode] : boolean }?)
    local node : ListenerNode = self._root
    local oldValue, newValue = oldRoot, newRoot
    for index = 0, #path do
        if node.Changed and rawequal(oldValue, newValue) and not (fired and fired[node]) then
            if fired then
                fired[node] = true
            end
            Fire(node.Changed, newValue, oldValue)
        end
        if index == #path then
            return
        end
        local key = path[index + 1]
        local children = node.Children
        local nextNode = children and children[key]
        if not nextNode then
            return
        end
        node, oldValue, newValue = nextNode, Child(oldValue, key), Child(newValue, key)
    end
end

function Listeners:Destroy()
    DestroyNode(self._root)
end

function Listeners:IsEmpty() : boolean
    return IsEmpty(self._root)
end

--= Return Module =--
return Listeners

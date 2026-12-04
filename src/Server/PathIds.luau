--[[
    PathIds.luau
    Authors: Stratiz

    Description:
        Per-stream path ids, so replication batches can send a number instead of
        a full path (see Wire). Mirrors what the stream's clients know:
        an id is defined the first time its path is sent and freed when the data
        there goes away (nil write, parent replaced without the key, array
        shrink), so keys that come and go (UserIds, item ids) don't fill it up.
        Ids are never reused within a stream.

        Only paths of string and number keys get ids. Paths through an Instance
        key are sent inline, since holding them here would pin destroyed instances.

--]]

--= Root =--
local PathIds = { }
PathIds.__index = PathIds

--= Dependencies =--

local Wire = require(script.Parent.Parent:WaitForChild("Shared"):WaitForChild("Wire"))

--= Constants =--

-- Safety rail, not a working limit: frees keep the live count near the number
-- of written paths still in live data. Past it, new paths are sent inline.
local MAX_LIVE_IDS = 65536

--= Types =--

type Node = {
    Id : number?,
    Children : {[any] : Node}?,
}

export type Dictionary = {
    Root : Node,
    NextId : number,
    LiveCount : number,
}

--= Internal Functions =--

local function IsInternable(pathTable : {any}) : boolean
    for _, fragment in pathTable do
        local fragmentType = type(fragment)
        if fragmentType ~= "string" and fragmentType ~= "number" then
            return false
        end
    end
    return true
end

local function FindNode(dictionary : Dictionary, pathTable : {any}) : Node?
    local node = dictionary.Root
    for _, fragment in pathTable do
        local children = node.Children
        local child = children and children[fragment]
        if not child then
            return nil
        end
        node = child
    end
    return node
end

local function CollectIds(dictionary : Dictionary, node : Node, frees : {number})
    if node.Id then
        table.insert(frees, node.Id)
        dictionary.LiveCount -= 1
    end
    if node.Children then
        for _, child in node.Children do
            CollectIds(dictionary, child, frees)
        end
    end
end

-- Drops every child of node whose key is gone from value, recursively.
-- Returns whether node is left empty (no id, no children).
local function PruneAgainst(dictionary : Dictionary, node : Node, value : any, frees : {number}) : boolean
    local children = node.Children
    if children then
        for key, child in children do
            -- rawget: compare against the keys that actually replicate.
            local childValue = if type(value) == "table" then rawget(value, key) else nil
            if childValue == nil then
                CollectIds(dictionary, child, frees)
                children[key] = nil
            elseif PruneAgainst(dictionary, child, childValue, frees) then
                children[key] = nil
            end
        end
        if next(children) == nil then
            node.Children = nil
        end
    end
    return node.Id == nil and node.Children == nil
end

--= API Functions =--

function PathIds.new() : Dictionary
    return setmetatable({
        Root = {},
        NextId = 0,
        LiveCount = 0,
    }, PathIds) :: any
end

-- Returns the id for a non-empty path if it has one, without assigning.
function PathIds:Lookup(pathTable : {any}) : number?
    local node = FindNode(self, pathTable)
    return node and node.Id
end

-- Returns (id, isNew) for a non-empty path, assigning an id on first use.
-- Returns nil when the path can't get one; the caller sends it inline.
function PathIds:Intern(pathTable : {any}) : (number?, boolean)
    local existing = FindNode(self, pathTable)
    if existing and existing.Id then
        return existing.Id, false
    end

    if self.LiveCount >= MAX_LIVE_IDS or not IsInternable(pathTable) then
        return nil, false
    end

    local node = self.Root
    for _, fragment in pathTable do
        local children = node.Children
        if not children then
            children = {}
            node.Children = children
        end

        local child = children[fragment]
        if not child then
            child = {}
            children[fragment] = child
        end
        node = child
    end

    self.NextId += 1
    self.LiveCount += 1
    node.Id = self.NextId
    return node.Id, true
end

-- Frees every id at or below pathTable whose data is gone now that value was
-- written there (all of them when value is nil). Returns the freed ids, or nil.
-- Cost is the number of interned paths under pathTable: one lookup for a leaf.
function PathIds:FreeStale(pathTable : {any}, value : any) : {number}?
    local chain = {self.Root}
    for depth, fragment in pathTable do
        local children = chain[depth].Children
        local child = children and children[fragment]
        if not child then
            -- Nothing at or below an uninterned path can have an id.
            return nil
        end
        chain[depth + 1] = child
    end

    local depth = #pathTable
    local target = chain[depth + 1]
    if value ~= nil and target.Children == nil then
        -- The common leaf write: nothing below it to free.
        return nil
    end

    local frees = {}
    local isTargetEmpty
    if value == nil then
        CollectIds(self, target, frees)
        isTargetEmpty = true
    else
        isTargetEmpty = PruneAgainst(self, target, value, frees)
    end

    -- Unlink the emptied target, then any ancestors it leaves empty. The root
    -- itself is never unlinked.
    if isTargetEmpty then
        for index = depth, 1, -1 do
            local parent = chain[index]
            parent.Children[pathTable[index]] = nil
            if next(parent.Children) == nil then
                parent.Children = nil
            end

            if index == 1 or parent.Id ~= nil or parent.Children ~= nil then
                break
            end
        end
    end

    return if #frees > 0 then frees else nil
end

-- Frees ids under the indexes past length, after an array at pathTable shrank.
-- Returns the freed ids, or nil.
function PathIds:FreeArrayTail(pathTable : {any}, length : number) : {number}?
    local node = FindNode(self, pathTable)
    local children = node and node.Children
    if not children then
        return nil
    end

    local frees = {}
    for key, child in children do
        if type(key) == "number" and key > length then
            CollectIds(self, child, frees)
            children[key] = nil
        end
    end
    if next(children) == nil then
        node.Children = nil
    end

    return if #frees > 0 then frees else nil
end

-- Drops every id at once (the stream root was removed). NextId keeps counting.
function PathIds:Reset()
    self.Root = {}
    self.LiveCount = 0
end

-- Flat {id, path, id, path, ...} list of every live id, for GetData snapshots.
function PathIds:HasIds() : boolean
    return self.Root.Children ~= nil
end

-- Writes the id tree for a snapshot (layout in Wire): per node in pre-order,
-- varint id (0 for none) and varint child count; child keys go to keys.
function PathIds:WriteTree(writer, keys : {any})
    local function write(node : Node)
        local children = node.Children
        local count = 0
        if children then
            for _ in children do
                count += 1
            end
        end
        Wire:WriteVarint(writer, node.Id or 0)
        Wire:WriteVarint(writer, count)
        if children then
            for key, child in children do
                table.insert(keys, key)
                write(child)
            end
        end
    end
    write(self.Root)
end

--= Return Module =--
return PathIds

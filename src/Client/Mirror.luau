--[[
    Mirror.luau
    Authors: Stratiz

    Description:
        One stream on the client: a read-only DataState state written through its
        controller, plus the stream's epoch, sequence and path ids.
--]]

--= Root =--
local Mirror = {}
Mirror.__index = Mirror

--= Dependencies =--

local DataState = require(script.Parent.Parent:WaitForChild("Packages"):WaitForChild("DataState"))
local Repairs = require(script.Parent:WaitForChild("Repairs"))

--= API Functions =--

function Mirror.new(name : string, isKeyed : boolean, key : any, refId : string?)
    local label = if not isKeyed then name else string.format("%s[%s]", name, tostring(key or refId))
    local handle, controller = DataState.new({}, { Name = label, ReadOnly = true })
    return setmetatable({
        Name = name,
        IsKeyed = isKeyed,
        Key = key,
        RefId = refId,
        Handle = handle,
        Controller = controller,
        Epoch = nil,
        LastSequence = nil,
        Paths = {},
        PendingRefs = {},
        Announced = false,
    }, Mirror)
end

function Mirror:IsMounted() : boolean
    return self.Epoch ~= nil
end

-- flatPaths is { id, path, id, path, ... }. Merged: ids are never reused.
function Mirror:MergePaths(flatPaths : { any }?)
    if not flatPaths then
        return
    end
    for index = 1, #flatPaths, 2 do
        self.Paths[flatPaths[index]] = table.freeze(flatPaths[index + 1])
    end
end

-- A snapshot: the first one, a re-sync, or a switch from another stream with
-- this name. A switch replaces the data in one write, so listeners fire once.
function Mirror:Mount(snapshot)
    Repairs:BeginUpdate()
    if self.Epoch == snapshot.Epoch then
        -- Re-sync: an update applied while waiting can be newer than the snapshot.
        self.LastSequence = math.max(self.LastSequence or 0, snapshot.Seq or 0)
    else
        Repairs:Clear(self)
        table.clear(self.Paths)
        self.LastSequence = snapshot.Seq or 0
    end
    self.Epoch = snapshot.Epoch
    self:MergePaths(snapshot.Paths)

    local data = Repairs:Apply(self, {}, snapshot.Data, snapshot.Repairs)
    self.Controller:Set({}, if type(data) == "table" then data else {})
    Repairs:PruneUnder(self, {})
end

-- No longer received. The handle stays valid and reads an empty table.
function Mirror:Unmount()
    Repairs:Clear(self)
    table.clear(self.Paths)
    self.Epoch = nil
    self.LastSequence = nil
    self.Controller:Set({}, {})
end

function Mirror:Destroy()
    Repairs:Clear(self)
    self.Epoch = nil
    self.Controller:Destroy()
end

--= Return Module =--
return Mirror

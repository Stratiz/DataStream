--[[
    Client.luau
    Authors: Stratiz

    Description:
        Client API: streams this player receives, by name (and key for keyed
        streams), as read-only DataState states.

    Usage:
        DataStreamClient.GameData.Round:Changed(function(new, old) end)
        DataStreamClient.PlayerData[Players.LocalPlayer].Coins:Get()
        DataStreamClient:WaitForStream("Health", model)
--]]

--= Root =--
local DataStreamClient = {}

--= Dependencies =--

local Signal = require(script.Parent:WaitForChild("Packages"):WaitForChild("Signal"))
local Remotes = require(script.Parent:WaitForChild("Shared"):WaitForChild("Remotes"))
local Wire = require(script.Parent:WaitForChild("Shared"):WaitForChild("Wire"))
local InstanceRefs = require(script.Parent:WaitForChild("Shared"):WaitForChild("InstanceRefs"))
local Mirror = require(script:WaitForChild("Mirror"))
local Apply = require(script:WaitForChild("Apply"))

--= Constants =--

local WAIT_WARN_SECONDS = 5

--= Variables =--

local GetDataFunction = Remotes:Get("Function", "GetData")
-- Unkeyed mirrors are kept for the session, so held handles survive resubscribes.
local Unkeyed = {}
-- [name] = { ByValue = { [key] = mirror }, ByRef = { [refId] = mirror } }
local Keyed = {}
local ByEpoch = {}
local KeyedLookups = {}
local DidFetch = false
local Cached = {}

--= Public Variables =--

-- (name, key) when a stream becomes available; key is nil for unkeyed streams.
DataStreamClient.StreamAdded = Signal.new()
DataStreamClient.StreamRemoved = Signal.new()

--= Internal Functions =--

local RawWarn = warn
local function warn(...)
    RawWarn("[DataStream]", ...)
end

local function NameOf(nameOrDefinition : any) : string
    if type(nameOrDefinition) == "table" and type(nameOrDefinition.Name) == "string" then
        return nameOrDefinition.Name
    elseif type(nameOrDefinition) == "string" then
        return nameOrDefinition
    end
    error("expected a stream name or definition, got " .. typeof(nameOrDefinition), 3)
end

-- The mirror for a snapshot's name and encoded key ({ refId, instance } for Instances).
local function MirrorFor(name : string, encodedKey : any)
    if encodedKey == nil then
        local mirror = Unkeyed[name]
        if not mirror then
            mirror = Mirror.new(name, false)
            Unkeyed[name] = mirror
        end
        return mirror
    end

    local keyed = Keyed[name]
    if not keyed then
        keyed = { ByValue = {}, ByRef = {} }
        Keyed[name] = keyed
    end
    if type(encodedKey) == "table" then
        local refId = encodedKey[1]
        local mirror = keyed.ByRef[refId]
        if not mirror then
            mirror = Mirror.new(name, true, encodedKey[2], refId)
            keyed.ByRef[refId] = mirror
        end
        return mirror
    end
    local mirror = keyed.ByValue[encodedKey]
    if not mirror then
        mirror = Mirror.new(name, true, encodedKey)
        keyed.ByValue[encodedKey] = mirror
    end
    return mirror
end

-- Fires StreamAdded once the key is something client code can hold: Instance
-- keys wait until the Instance replicates.
local function Announce(mirror)
    if mirror.RefId and not mirror.KeyListener then
        mirror.KeyListener = InstanceRefs:OnResolved(mirror.RefId, function(instance)
            mirror.Key = instance
            if mirror:IsMounted() and not mirror.Announced then
                mirror.Announced = true
                DataStreamClient.StreamAdded:Fire(mirror.Name, instance)
            end
        end)
    end
    if not mirror.Announced and (not mirror.RefId or mirror.Key ~= nil) then
        mirror.Announced = true
        DataStreamClient.StreamAdded:Fire(mirror.Name, mirror.Key)
    end
end

local function Subscribe(snapshot)
    local mirror = MirrorFor(snapshot.Name, snapshot.Key)
    if mirror.Epoch then
        ByEpoch[mirror.Epoch] = nil
    end
    mirror:Mount(snapshot)
    ByEpoch[mirror.Epoch] = mirror
    Announce(mirror)
end

local function Unsubscribe(epoch : number)
    local mirror = ByEpoch[epoch]
    if not mirror then
        return
    end
    ByEpoch[epoch] = nil

    local key = mirror.Key
    if mirror.IsKeyed then
        local keyed = Keyed[mirror.Name]
        if mirror.RefId then
            keyed.ByRef[mirror.RefId] = nil
        else
            keyed.ByValue[mirror.Key] = nil
        end
        if mirror.KeyListener then
            mirror.KeyListener()
            mirror.KeyListener = nil
        end
        mirror:Destroy()
    else
        mirror:Unmount()
    end

    if mirror.Announced then
        mirror.Announced = false
        DataStreamClient.StreamRemoved:Fire(mirror.Name, key)
    end
end

local function Resync(mirror)
    warn("Data may be out of sync, re-syncing with server...")
    local epoch = mirror.Epoch
    local snapshot = GetDataFunction:InvokeServer(epoch)
    if mirror.Epoch ~= epoch then
        -- Switched or removed while waiting; newer messages already handled it.
        return
    end
    if snapshot then
        mirror:Mount(snapshot)
    else
        Unsubscribe(epoch)
    end
end

-- A control table, or a batch: (header, items), the header led by the epoch.
local function Handle(first : any, items : { any }?)
    if type(first) == "table" then
        if first.Kind == "S" then
            Subscribe(first)
        elseif first.Kind == "U" then
            Unsubscribe(first.Epoch)
        end
        return
    end

    local epoch, cursor = Wire:ReadVarint(first, 0)
    local mirror = ByEpoch[epoch]
    if mirror and not Apply:Batch(mirror, first, cursor, items) then
        Resync(mirror)
    end
end

local function Find(name : string, key : any)
    if key == nil then
        return Unkeyed[name]
    end
    local keyed = Keyed[name]
    if not keyed then
        return nil
    end
    if typeof(key) == "Instance" then
        local refId = key:GetAttribute(InstanceRefs.ID_ATTRIBUTE)
        return refId and keyed.ByRef[refId]
    end
    return keyed.ByValue[key]
end

local function KeyedLookup(name : string)
    local lookup = KeyedLookups[name]
    if not lookup then
        lookup = setmetatable({}, {
            __index = function(_, key)
                local mirror = Find(name, key)
                return if mirror and mirror:IsMounted() then mirror.Handle else nil
            end,
            __newindex = function()
                error("client streams are read-only", 2)
            end,
        })
        KeyedLookups[name] = lookup
    end
    return lookup
end

--= API Functions =--

-- Yields until this player has the stream, warning if that takes long.
function DataStreamClient:WaitForStream(nameOrDefinition : any, key : any?)
    local name = NameOf(nameOrDefinition)
    local started, warned = os.clock(), false
    while true do
        local mirror = Find(name, key)
        if mirror and mirror:IsMounted() then
            return mirror.Handle
        end
        if not warned and os.clock() - started >= WAIT_WARN_SECONDS then
            warned = true
            warn(string.format("Infinite yield possible waiting for stream %s%s. Is this player a target?", name,
                if key == nil then "" else "[" .. tostring(key) .. "]"))
        end
        task.wait()
    end
end

--= Initializers =--

do
    Remotes:OnDataUpdateEventAdded(function(_, event : RemoteEvent)
        event.OnClientEvent:Connect(function(...)
            if not DidFetch then
                table.insert(Cached, table.pack(...))
            else
                Handle(...)
            end
        end)
    end)

    for _, snapshot in GetDataFunction:InvokeServer() or {} do
        Subscribe(snapshot)
    end
    DidFetch = true

    for _, args in Cached do
        Handle(table.unpack(args, 1, args.n))
    end
    Cached = {}
end

--= Return Module =--
return setmetatable(DataStreamClient, {
    __index = function(_, name)
        local mirror = Unkeyed[name]
        if mirror and mirror:IsMounted() then
            return mirror.Handle
        end
        if Keyed[name] then
            return KeyedLookup(name)
        end
        return nil
    end,
})

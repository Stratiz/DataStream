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
        DataStreamClient:ObserveStreams("Health", function(model, health) end)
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
local Snapshot = require(script:WaitForChild("Snapshot"))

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
-- [name] = { [observer] = true }, observer = { Callback, Connected, Live = { [mirror] = token } }
local Observers = {}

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

-- Decodes a snapshot from the server; nil, with a warning, if it's malformed.
local function Decode(name : string, packed : any)
    local ok, result = pcall(Snapshot.Decode, Snapshot, name, packed)
    if not ok then
        warn("Malformed snapshot for " .. name .. " |", result)
        return nil
    end
    return result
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

local function RunCleanup(cleanup : any)
    if type(cleanup) == "function" then
        task.spawn(cleanup)
    end
end

-- One call per observer and announced mirror. A token tells a call that yielded
-- whether its stream is still the one it was called for.
local function StartObserver(observer, mirror)
    if observer.Live[mirror] ~= nil or not observer.Connected then
        return
    end
    local token = {}
    observer.Live[mirror] = token
    task.spawn(function()
        local cleanup = observer.Callback(mirror.Key, mirror.Handle)
        if type(cleanup) == "function" then
            if observer.Connected and observer.Live[mirror] == token then
                token.Cleanup = cleanup
            else
                RunCleanup(cleanup)
            end
        end
    end)
end

local function StopObserver(observer, mirror)
    local token = observer.Live[mirror]
    if token == nil then
        return
    end
    observer.Live[mirror] = nil
    RunCleanup(token.Cleanup)
end

local function NotifyAdded(mirror)
    for observer in table.clone(Observers[mirror.Name] or {}) do
        StartObserver(observer, mirror)
    end
end

local function NotifyRemoved(mirror)
    for observer in table.clone(Observers[mirror.Name] or {}) do
        StopObserver(observer, mirror)
    end
end

-- Every mirror with this name.
local function MirrorsNamed(name : string) : { any }
    local list = {}
    if Unkeyed[name] then
        table.insert(list, Unkeyed[name])
    end
    local keyed = Keyed[name]
    if keyed then
        for _, mirror in keyed.ByValue do
            table.insert(list, mirror)
        end
        for _, mirror in keyed.ByRef do
            table.insert(list, mirror)
        end
    end
    return list
end

-- Fires StreamAdded once the key is something client code can hold: Instance
-- keys wait until the Instance replicates.
local function Announce(mirror)
    if mirror.RefId and not mirror.KeyListener then
        mirror.KeyListener = InstanceRefs:OnResolved(mirror.RefId, function(instance)
            if mirror:IsMounted() and mirror.Announced and instance ~= mirror.Key then
                -- Streamed out and back in as a new Instance: observers hold the
                -- key, so they get a cleanup and a call with the new one.
                NotifyRemoved(mirror)
                mirror.Key = instance
                NotifyAdded(mirror)
                return
            end
            mirror.Key = instance
            if mirror:IsMounted() and not mirror.Announced then
                mirror.Announced = true
                DataStreamClient.StreamAdded:Fire(mirror.Name, instance)
                NotifyAdded(mirror)
            end
        end)
    end
    if not mirror.Announced and (not mirror.RefId or mirror.Key ~= nil) then
        mirror.Announced = true
        DataStreamClient.StreamAdded:Fire(mirror.Name, mirror.Key)
        NotifyAdded(mirror)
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
    -- Before the handle goes, so cleanups can still read the last value.
    if mirror.Announced then
        NotifyRemoved(mirror)
    end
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
    local packed = GetDataFunction:InvokeServer(epoch)
    if mirror.Epoch ~= epoch then
        -- Switched or removed while waiting; newer messages already handled it.
        return
    end
    if packed then
        local snapshot = Decode(mirror.Name, packed)
        if snapshot then
            mirror:Mount(snapshot)
        end
    else
        Unsubscribe(epoch)
    end
end

-- On a stream's remote: a snapshot table, an epoch number to unsubscribe, or a
-- batch (header, items) with the header led by the epoch.
local function Handle(name : string, first : any, items : { any }?)
    if type(first) == "table" then
        local snapshot = Decode(name, first)
        if snapshot then
            Subscribe(snapshot)
        end
        return
    elseif type(first) == "number" then
        Unsubscribe(first)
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

-- callback(key, stream) runs now for every stream with this name this player
-- has, then for each one it gets later; key is nil for unkeyed streams. A
-- function it returns runs when that stream goes, or on Disconnect. Unlike
-- StreamAdded, it includes streams that arrived before you connected.
function DataStreamClient:ObserveStreams(nameOrDefinition : any, callback : (any, any) -> any)
    local name = NameOf(nameOrDefinition)
    if type(callback) ~= "function" then
        error("ObserveStreams expects a function, got " .. typeof(callback), 2)
    end

    local observer = { Callback = callback, Connected = true, Live = {} }
    local observers = Observers[name]
    if not observers then
        observers = {}
        Observers[name] = observers
    end
    observers[observer] = true

    for _, mirror in MirrorsNamed(name) do
        if mirror:IsMounted() and mirror.Announced then
            StartObserver(observer, mirror)
        end
    end

    return Signal.connection(function()
        observer.Connected = false
        observers[observer] = nil
        for mirror in table.clone(observer.Live) do
            StopObserver(observer, mirror)
        end
    end)
end

--= Initializers =--

do
    Remotes:OnDataUpdateEventAdded(function(name : string, event : RemoteEvent)
        event.OnClientEvent:Connect(function(...)
            if not DidFetch then
                table.insert(Cached, table.pack(name, ...))
            else
                Handle(name, ...)
            end
        end)
    end)

    -- { [name] = { snapshot, ... } }
    for name, group in GetDataFunction:InvokeServer() or {} do
        for _, packed in group do
            local snapshot = Decode(name, packed)
            if snapshot then
                Subscribe(snapshot)
            end
        end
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

--[[
    Server.luau
    Authors: Stratiz

    Description:
        Server API: MakeStream, lookup by name and key, WaitForStream, and the
        GetData remote clients fetch from.

    Usage:
        local gameData = DataStream:MakeStream("GameData", { Round = 1 }, { Default = true })
        local data = DataStream:MakeStream("PlayerData", template, { Key = player, Targets = { player } })
        DataStream.PlayerData[player].Coins += 1
--]]

--= Root =--
local DataStream = {}

--= Roblox Services =--

local Players = game:GetService("Players")

--= Dependencies =--

local Remotes = require(script.Parent:WaitForChild("Shared"):WaitForChild("Remotes"))
local Stream = require(script:WaitForChild("Stream"))
local Registry = require(script:WaitForChild("Registry"))
local Queue = require(script:WaitForChild("Queue"))

--= Constants =--

local WAIT_WARN_SECONDS = 5
local OPTIONS = {
    Targets = true,
    Default = true,
    Key = true,
}

--= Variables =--

local GetDataFunction = Remotes:Get("Function", "GetData")
-- Default streams, which target every player who joins.
local Defaults = {}
-- [name] = lookup table for a keyed name
local KeyedLookups = {}

--= Internal Functions =--

local function NameOf(nameOrDefinition : any) : string
    if type(nameOrDefinition) == "table" and type(nameOrDefinition.Name) == "string" then
        return nameOrDefinition.Name
    elseif type(nameOrDefinition) == "string" then
        return nameOrDefinition
    end
    error("expected a stream name or definition, got " .. typeof(nameOrDefinition), 3)
end

local function CheckKey(key : any)
    local kind = typeof(key)
    if kind == "table" or kind == "function" or kind == "thread" or kind == "userdata" then
        error("a stream key can't be a " .. kind, 3)
    end
    if key ~= key then
        error("a stream key can't be NaN", 3)
    end
end

local function CheckOptions(options : any)
    if options == nil then
        return {}
    end
    if type(options) ~= "table" then
        error("MakeStream options must be a table, got " .. typeof(options), 3)
    end
    for key in options do
        if not OPTIONS[key] then
            error(string.format("MakeStream: unknown option '%s'", tostring(key)), 3)
        end
    end
    if options.Default ~= nil and type(options.Default) ~= "boolean" then
        error("MakeStream: option 'Default' must be a boolean", 3)
    end
    if options.Targets ~= nil then
        if type(options.Targets) ~= "table" then
            error("MakeStream: option 'Targets' must be an array of players", 3)
        end
        for _, player in options.Targets do
            if typeof(player) ~= "Instance" or not player:IsA("Player") then
                error("MakeStream: option 'Targets' must be an array of players", 3)
            end
        end
    end
    if options.Key ~= nil then
        CheckKey(options.Key)
    end
    return options
end

local function KeyedLookup(name : string)
    local lookup = KeyedLookups[name]
    if not lookup then
        lookup = setmetatable({}, {
            __index = function(_, key)
                local stream = Registry:Find(name, key)
                return stream and stream:GetHandle()
            end,
            __newindex = function()
                error(string.format("can't assign to DataStream.%s; write to a stream's fields", name), 2)
            end,
            __tostring = function()
                return "DataStream." .. name
            end,
        })
        KeyedLookups[name] = lookup
    end
    return lookup
end

--= API Functions =--

function DataStream:MakeStream(nameOrDefinition : any, initial : { [any] : any }, options : { [string] : any }?)
    local name = NameOf(nameOrDefinition)
    if rawget(DataStream, name) ~= nil then
        error(string.format("can't name a stream '%s': DataStream has a member with that name", name), 2)
    end
    if type(initial) ~= "table" then
        error("MakeStream expects a table as the initial value, got " .. typeof(initial), 2)
    end
    local checked = CheckOptions(options)

    local keyed = Registry:IsKeyed(name)
    if keyed ~= nil and keyed ~= (checked.Key ~= nil) and #Registry:Named(name) > 0 then
        error(string.format("stream '%s' is %s elsewhere; a name is either keyed or unkeyed",
            name, if keyed then "keyed" else "unkeyed"), 2)
    end

    local targets = table.clone(checked.Targets or {})
    if checked.Default then
        local players = Players:GetPlayers()
        table.move(players, 1, #players, #targets + 1, targets)
        Stream:CheckTargetable(name, checked.Key)
    end
    for _, player in targets do
        Stream:CheckTargetable(name, checked.Key, player)
    end

    local stream = Stream.new(name, checked.Key, initial)
    Registry:Add(stream)
    if checked.Default then
        Defaults[stream] = true
    end
    for _, player in targets do
        stream:AddTarget(player)
    end

    return stream:GetHandle()
end

-- Yields until exactly one stream has this name and key, warning if that takes long.
function DataStream:WaitForStream(nameOrDefinition : any, key : any?)
    local name = NameOf(nameOrDefinition)
    local started, warned = os.clock(), false
    while true do
        local stream = Registry:Find(name, key)
        if stream then
            return stream:GetHandle()
        end
        if not warned and os.clock() - started >= WAIT_WARN_SECONDS then
            warned = true
            warn(string.format("Infinite yield possible waiting for stream %s%s", name,
                if key == nil then "" else "[" .. tostring(key) .. "]"))
        end
        task.wait()
    end
end

--= Initializers =--

do
    GetDataFunction.OnServerInvoke = function(player : Player, epoch : any)
        Queue:Enable(player)
        if epoch == nil then
            local snapshots = {}
            for _, stream in Registry:HeldBy(player) do
                table.insert(snapshots, Queue:Snapshot(stream))
            end
            return snapshots
        end

        -- A re-sync of one stream, only if the player still receives it.
        if type(epoch) ~= "number" then
            return nil
        end
        local stream = Registry:FindByEpoch(epoch)
        if stream and stream:HasTarget(player) then
            return Queue:Snapshot(stream)
        end
        return nil
    end

    Players.PlayerAdded:Connect(function(player)
        for stream in Defaults do
            if stream:IsDestroyed() then
                Defaults[stream] = nil
            else
                stream:AddTarget(player)
            end
        end
    end)

    Players.PlayerRemoving:Connect(function(player)
        for _, stream in Registry:HeldBy(player) do
            stream:DropTarget(player)
        end
        Registry:ForgetPlayer(player)
        Queue:Disable(player)
    end)
end

--= Return Module =--
return setmetatable(DataStream, {
    __index = function(_, name)
        local keyed = Registry:IsKeyed(name)
        if keyed == nil then
            error(string.format("no stream named '%s'. If it's made later, use DataStream:WaitForStream(\"%s\")",
                tostring(name), tostring(name)), 2)
        end
        if keyed then
            return KeyedLookup(name)
        end
        local stream = Registry:Find(name, nil)
        return stream and stream:GetHandle()
    end,
    __newindex = function(_, name)
        error(string.format("can't assign DataStream.%s; write to a stream's fields", tostring(name)), 2)
    end,
})

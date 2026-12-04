--[[
    PlayerData.luau
    Authors: Stratiz

    Description:
        Loads each player's profile with ProfileService and serves it as a
        DataStream stream keyed by the player, sent only to them. The stream is
        made once the profile loads, so clients wait for it with
        DataStreamClient:WaitForStream("PlayerData", Players.LocalPlayer).

    Usage:
        PlayerData[player].Currency.Coins:Get()
        PlayerData[player].Currency.Coins += 100
        PlayerData[player].Currency.Coins:Changed(function(new, old) end)
        PlayerData:OnDataReady(player, function(data) end)
        PlayerData:OnDataReleasing(player, function(data) end)
--]]

--= Root =--
local PlayerData = {}

--= Roblox Services =--

local Players = game:GetService("Players")

--= Dependencies =--

-- Fill these in.
local DataStream = require(DATA_STREAM).Server -- the DataStream package
local ProfileService = require(PROFILE_SERVICE) -- https://github.com/MadStudioRoblox/ProfileService
local Template = require(PROFILE_TEMPLATE) -- default data for a new profile

--= Constants =--

-- Or a definition from your shared definitions module, for typed streams.
local STREAM_NAME = "PlayerData"
local STORE_NAME = "PlayerData"

--= Variables =--

local ProfileStore = ProfileService.GetProfileStore(STORE_NAME, Template)
local Profiles = {}
local Streams = {}
local ReadyCallbacks = {}
local ReleasingCallbacks = {}

--= Internal Functions =--

local function OnPlayerAdded(player : Player)
    local profile = ProfileStore:LoadProfileAsync("Player_" .. player.UserId)
    if profile == nil then
        -- Another server may still hold the profile.
        player:Kick("Your data couldn't be loaded. Please rejoin.")
        return
    end
    profile:AddUserId(player.UserId)
    profile:Reconcile()
    profile:ListenToRelease(function()
        Profiles[player] = nil
        player:Kick("Your data was loaded on another server.")
    end)
    if player.Parent ~= Players then
        -- Left while loading.
        profile:Release()
        return
    end

    Profiles[player] = profile
    -- Keyed by the player, so DataStream destroys it after they leave.
    local stream = DataStream:MakeStream(STREAM_NAME, profile.Data, { Key = player, Targets = { player } })
    Streams[player] = stream
    -- Reads are frozen snapshots: keep the profile on the latest one for saves.
    stream:Changed(function(new)
        profile.Data = new
    end)

    for _, callback in ReadyCallbacks[player] or {} do
        task.spawn(callback, stream)
    end
    ReadyCallbacks[player] = nil
end

local function OnPlayerRemoving(player : Player)
    local profile, stream = Profiles[player], Streams[player]
    local releasing = ReleasingCallbacks[player] or {}
    Streams[player] = nil
    ReadyCallbacks[player] = nil
    ReleasingCallbacks[player] = nil
    if profile == nil then
        return
    end
    -- The stream is still readable here; DataStream destroys it right after.
    for _, callback in releasing do
        callback(stream)
    end
    profile.Data = stream:Get()
    profile:Release()
end

--= API Functions =--

function PlayerData:IsDataReady(player : Player) : boolean
    return Streams[player] ~= nil
end

-- Calls back with the player's stream once their profile has loaded.
function PlayerData:OnDataReady(player : Player, callback : (data : any) -> ())
    local stream = Streams[player]
    if stream then
        task.spawn(callback, stream)
        return
    end
    ReadyCallbacks[player] = ReadyCallbacks[player] or {}
    table.insert(ReadyCallbacks[player], callback)
end

-- Calls back as the player leaves, before their profile is saved and released.
function PlayerData:OnDataReleasing(player : Player, callback : (data : any) -> ())
    ReleasingCallbacks[player] = ReleasingCallbacks[player] or {}
    table.insert(ReleasingCallbacks[player], callback)
end

--= Initializers =--

do
    for _, player in Players:GetPlayers() do
        task.spawn(OnPlayerAdded, player)
    end
    Players.PlayerAdded:Connect(OnPlayerAdded)
    Players.PlayerRemoving:Connect(OnPlayerRemoving)
end

--= Return Module =--
return setmetatable(PlayerData, {
    __index = function(_, player)
        return Streams[player]
    end,
})

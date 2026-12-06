--!strict
-- Valid usage: luau-analyze must report no type errors here.
local DataStream = require("./DataStream")
local Server = DataStream.Server
local Client = DataStream.Client

type Player = { Name : string, UserId : number }
local player = (nil :: any) :: Player
local model = (nil :: any) :: { Name : string }

-- a shared definitions module
type PlayerData = {
    Coins : number,
    Stats : { Level : number, XP : number },
    Inventory : { { Id : number, Durability : number } },
    Settings : { Music : boolean },
}
type Health = { Value : number }
local Streams = {
    PlayerData = DataStream:Define("PlayerData") :: DataStream.Definition<PlayerData>,
    Health = DataStream:Define("Health") :: DataStream.Definition<Health>,
}

-- server: the initial value is checked, the stream is typed
local template : PlayerData = { Coins = 0, Stats = { Level = 1, XP = 0 }, Inventory = {}, Settings = { Music = true } }
local data = Server:MakeKeyedStream(Streams.PlayerData, player, template, { Targets = { player } })
local _coins : number = data.Coins:Get()
local _level : number = data.Stats.Level:Get()
local _music : boolean = data.Settings.Music:Get()
data.Coins += 10
data.Coins = 5
data.Stats.XP:Set(3)
data.Settings = { Music = false }
data.Inventory:Insert({ Id = 1, Durability = 100 })
data.Inventory:Insert(1, { Id = 2, Durability = 50 })
local _removed = data.Inventory:Remove(1)
local _durability : number = data.Inventory[1].Durability:Get()
data.Coins:Changed(function(new, old)
    local _n : number = new
    local _o : number = old
end)

-- bulk writes
data:Batch(function()
    data.Coins = 0
    data.Stats.Level:Set(1)
end)

-- stream methods
data:AddTarget(player)
data:RemoveTarget(player)
local _targets : { Player } = data:GetTargets()
local _has : boolean = data:HasTarget(player)
local _key = data:GetKey()

-- an inline initial table is checked against the definition too
local health = Server:MakeKeyedStream(Streams.Health, model, { Value = 100 }, { Default = true })
health.Value -= 10
local _hp : number = health.Value:Get()
health:Destroy()

local waited = Server:WaitForStream(Streams.PlayerData, player)
local _xp : number = waited.Stats.XP:Get()

-- plain names stay untyped
local loose = Server:MakeStream("Loose", { Anything = 1 })
loose.Whatever.Goes = true
loose:AddTarget(player)
local _byName = Server.GameData
local _byKey = Server.PlayerData[player]

-- client: typed and read-only
local mine = Client:WaitForStream(Streams.PlayerData, player)
local _mine : number = mine.Coins:Get()
local _item : number = mine.Inventory[1].Id:Get()
mine.Stats.Level:Changed(function(new)
    local _l : number = new
end)
mine.Inventory:ChildAdded(function(index, item)
    local _i : number = index
    local _id : number = item.Id
end)
mine.Coins:Observe(function(coins)
    local _c : number = coins
end)
mine.Inventory:Each(function(index, item)
    local _i : number = index
    local _d : number = item.Durability
    return function() end
end)
local remoteHealth = Client:WaitForStream(Streams.Health, model)
local _remoteHp : number = remoteHealth.Value:Get()
local untyped = Client:WaitForStream("Loose")
local _anything = untyped.Whatever:Get()
local _clientByName = Client.GameData

local _observing = Client:ObserveStreams(Streams.Health, function(model, stream)
    local _hp : number = stream.Value:Get()
    local _model = model
    return function() end
end)
Client:ObserveStreams("Loose", function(_, stream)
    local _anything = stream.Whatever:Get()
end)
_observing:Disconnect()

Client.StreamAdded:Connect(function(name, key)
    local _name : string = name
    local _k = key
end)
local _connection = Client.StreamRemoved:Once(function() end)

return nil

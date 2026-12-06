--!strict
-- Mistakes: luau-analyze must report a type error on every line marked
-- "-- BAD", and nowhere else.
local DataStream = require("./DataStream")
local Server = DataStream.Server
local Client = DataStream.Client

type Player = { Name : string, UserId : number }
local player = (nil :: any) :: Player

type PlayerData = { Coins : number, Stats : { Level : number }, Inventory : { { Id : number } } }
local PlayerDataStream = DataStream:Define("PlayerData") :: DataStream.Definition<PlayerData>

local data = Server:MakeStream(PlayerDataStream, { Coins = 0, Stats = { Level = 1 }, Inventory = {} })
local mine = Client:WaitForStream(PlayerDataStream, player)

Server:MakeStream(PlayerDataStream, { Coins = "0", Stats = { Level = 1 }, Inventory = {} }) -- BAD: wrong field type
Server:MakeStream(PlayerDataStream, { Coins = 0 }) -- BAD: missing fields
Server:MakeStream(5, {}) -- BAD: not a name or definition
Server:MakeStream("Loose", {}, { Targets = player }) -- BAD: Targets is an array
Server:MakeStream("Loose", {}, { Key = player }) -- BAD: keyed streams use MakeKeyedStream
data.Coins = "lots" -- BAD: wrong value type
local _s : string = data.Coins:Get() -- BAD: Get returns number
local _missing = data.Missing -- BAD: unknown field
local _wrong = data.Stats.Id -- BAD: Stats has Level
data:AddTarget("player") -- BAD: not a Player
local _flag : string = data:HasTarget(player) -- BAD: HasTarget returns boolean

mine.Coins = 1 -- BAD: client streams are read-only
mine.Coins:Set(1) -- BAD: no Set on the client
mine.Inventory:Insert({ Id = 1 }) -- BAD: no Insert on the client
mine:AddTarget(player) -- BAD: no target methods on the client
local _c : string = mine.Coins:Get() -- BAD: Get returns number
mine:Batch(function() end) -- BAD: client streams can't write
mine.Coins:Observe(function(coins) local _s : string = coins end) -- BAD: Coins is a number
data:Batch() -- BAD: Batch takes a function
Client:ObserveStreams(PlayerDataStream, function(_, stream) local _s : string = stream.Coins:Get() end) -- BAD: Coins is a number
Client:ObserveStreams(PlayerDataStream, function() return 5 end) -- BAD: return a cleanup function or nothing

return nil

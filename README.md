# DataStream

Real-time server to client state for Roblox. A stream is a [DataState](DataState/README.md) state the server writes and chosen players receive: no remotes to wire up, no loops. Instances work as values and as keys, even under StreamingEnabled.

```
forest install stratiz/datastream
```

```lua
-- Server
local DataStream = require(Packages.DataStream).Server

local gameData = DataStream:MakeStream("GameData", { Round = 1, Phase = "Lobby" }, { Default = true })
gameData.Round += 1

Players.PlayerAdded:Connect(function(player)
    local data = DataStream:MakeKeyedStream("PlayerData", player, { Coins = 0, Inventory = {} }, { Targets = { player } })
    data.Coins += 10
    data.Inventory:Insert("Sword")
end)
```

```lua
-- Client
local DataStreamClient = require(Packages.DataStream).Client

local gameData = DataStreamClient:WaitForStream("GameData")
gameData.Phase:Changed(function(new, old)
    print(old, "->", new)
end)

local mine = DataStreamClient:WaitForStream("PlayerData", Players.LocalPlayer)
print(mine.Coins:Get())
```

Streams use DataState's handles: `Get`, `Set` or `=`, `+=`, `Insert`, `Remove`, `Changed`, `ChildAdded`, `ChildRemoved`, `Observe`, `Each` and `Batch`. Everything you read is frozen. See the [DataState README](DataState/README.md).

## Streams

`DataStream:MakeStream(name, initial, options?)`
`DataStream:MakeKeyedStream(name, key, initial, options?)`

A keyed stream is looked up by name and key, like `DataStream.Health[npc]`. The key can be any value but a table or function, Instances included, and streams share a name with different keys.

| Option | |
|---|---|
| `Targets` | Players who receive the stream |
| `Default` | Also every player in the game and every player who joins |

| Stream method | |
|---|---|
| `stream:AddTarget(player)` | Start sending to a player |
| `stream:RemoveTarget(player)` | Stop sending to a player |
| `stream:GetTargets()` | The players it's sent to |
| `stream:HasTarget(player)` | |
| `stream:GetKey()` | |
| `stream:Batch(fn)` | Writes inside `fn` apply together: each table is copied once, and nothing applies if `fn` errors |
| `stream:Destroy()` | Removes it from every player |

Look streams up with `DataStream.GameData` and `DataStream.PlayerData[player]`, or `DataStream:WaitForStream(name, key?)` to wait for one. On the server, indexing an unknown name errors; on the client it's nil until the stream arrives.

- A name's first stream decides whether it's keyed, for the whole session. Making the other kind under that name errors, even after its streams are gone.
- A player holds at most one stream per name and key. Targeting a player who already holds one errors: remove them from it first.
- Several streams can share a name and key, like one per team. Looking those up by name errors, so keep their handles.
- A stream keyed by an Instance is destroyed with it. One keyed by a Player is destroyed after `PlayerRemoving`, so save code there can still read it.
- Players who leave are removed from every stream.
- Keys under ServerStorage or ServerScriptService never reach clients, so targeting their streams errors.
- Stream data is plain data. A leaf (a table with a metatable, like a class instance, or one marked with `DataState:Leaf`) errors at the write: remotes drop metatables and functions, and changes inside a leaf would never be seen. Keep objects in a local DataState.

### Switching streams

```lua
local red = DataStream:MakeStream("Team", { Name = "Red", Score = 0 })
local blue = DataStream:MakeStream("Team", { Name = "Blue", Score = 0 })
red:AddTarget(player)

-- later, together
red:RemoveTarget(player)
blue:AddTarget(player)
```

Changes made together (before DataStream's deferred send) reach the client as one update: its `Team` handle now reads Blue's data, `Changed` fires once per value that differs, and `StreamAdded` / `StreamRemoved` don't fire.

## Client

```lua
DataStreamClient.GameData                         -- nil until it arrives
DataStreamClient.PlayerData[Players.LocalPlayer]  -- keyed lookup
DataStreamClient.Health[model]                    -- by the client's own Instance
DataStreamClient:WaitForStream("Health", model)

-- every Health stream this player has now, and each one it gets later
DataStreamClient:ObserveStreams("Health", function(model, health)
    local connection = health.Value:Observe(function(value) end)
    return function()
        connection:Disconnect()
    end
end)

DataStreamClient.StreamAdded:Connect(function(name, key) end)
DataStreamClient.StreamRemoved:Connect(function(name, key) end)
```

- `ObserveStreams(name, fn)` calls `fn(key, stream)` for every stream with that name the player has, then for each new one. The function it returns runs when that stream goes, or on `Disconnect`. Key is nil for unkeyed streams. Use it rather than `StreamAdded`, which only covers streams announced after you connect: streams the player has on joining are announced while `DataStream` loads.
- A switch to another stream with the same name and key keeps the stream, so it gets no new call. A key Instance that streams out and back in gets a cleanup and a new call with the new Instance.

- Client streams are read-only.
- Each update from the server applies at once: listeners fire once per update and see all of it.
- `Observe` runs now and on change, `Each` runs per entry with cleanup when the entry goes:

```lua
mine.Coins:Observe(function(coins)
    label.Text = tostring(coins)
end)

mine.Inventory:Each(function(id, item)
    local frame = makeItemFrame(item)
    return function()
        frame:Destroy()
    end
end)
```

- An unkeyed handle lasts the session. Listeners carry over when the player is switched to another stream with that name; while they have none it reads an empty table.
- A stream keyed by an Instance is announced once the Instance replicates.

## Types

Define streams once in a module both sides require:

```lua
-- ReplicatedStorage/Streams.luau
local DataStream = require(Packages.DataStream)

export type PlayerData = { Coins : number, Inventory : { string } }

return {
    PlayerData = DataStream:Define("PlayerData") :: DataStream.Definition<PlayerData>,
}
```

```lua
local data = DataStream:MakeKeyedStream(Streams.PlayerData, player, template, { Targets = { player } })
data.Coins = "lots" -- type error

local mine = DataStreamClient:WaitForStream(Streams.PlayerData, Players.LocalPlayer)
mine.Coins:Get() -- number
```

Needs the new type solver. Plain names stay `any`. Also exported: `Stream<T>`, `ClientStream<T>`, `Options`, `Connection`.

## Instances

Values and keys can be Instances. If one hasn't replicated to a client yet, the client fills it in when it arrives, and again if it streams out and back in.

## Migrating from 2.x

| 2.x | 3.0 |
|---|---|
| `MakeGlobalStream(name, schema)` | `MakeStream(name, schema, { Default = true })` |
| `AddPlayerStreamTemplate(name, schema)` | `MakeKeyedStream(name, player, schema, { Targets = { player } })` per player |
| `MakeStreamForPlayer(name, player, data)` | Same as above |
| `RemoveStreamForPlayer(name, player)` | `DataStream[name][player]:Destroy()` |
| `WaitForSchema(name)` | `WaitForStream(name, key?)` |
| `:Read()` / `:Write(value)` | `:Get()` / `:Set(value)` |
| Client `DataStreamClient.Stored` | `DataStreamClient.Stored[Players.LocalPlayer]` |
| `ChildAdded(fn(key))` | `ChildAdded(fn(key, value))`, and `ChildRemoved(fn(key, oldValue))` |

`integrationTemplates/PlayerDataWithProfileService.luau` shows player data saved with ProfileService.

## Development

Run `forest install` first, then from the repository root:

```
lune run tests/scenarios.luau
lune run tests/types/check.luau
lune run tests/compare.luau
```

The scenarios run the real server and client against each other on a Roblox stand-in, with a fuzzer. Type tests need `luau-analyze` on PATH or in `LUAU_ANALYZE`.

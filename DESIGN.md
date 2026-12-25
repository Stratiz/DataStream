# DataStream 3.0: design

Status: approved and built on `feat/datastream-v3`. Passed the Studio test (`tests/studio`) on
Studio 0.747: 24 of 24 checks in Play Solo, 30 of 30 with two players.

DataStream 3.0 replicates DataState states from the server to clients. Player
and global streams are replaced by streams that target any set of players and
can be keyed by any value, Instances included. Local state is DataState, required
on its own.

## Decisions so far

| Question | Decision |
|---|---|
| Player and global streams | Replaced by Streams with targets and an optional `Default`; keyed streams come from `MakeKeyedStream` |
| Per player data | A stream keyed by the player. No separate helper |
| Local state | DataState, required directly. DataStream only replicates |
| Same name and key twice for one player | Errors |
| Server lookup | By name (and key), plus `WaitForStream` |
| 2.x API | Removed outright. 3.0.0 with a migration section in the README |
| Read / Write | `Get` / `Set`, from DataState |
| Creating a stream | `DataStream:MakeStream(...)`. Streams are registered and shared, so no `.new` constructor (it would also reserve the name `new`) |
| Stream cleanup hook | DataState 0.2.0 `OnDestroy` (built on branch feat/datastate-ondestroy) |
| Instance keys that can't replicate | The server errors when a stream keyed by one (in ServerStorage or ServerScriptService) targets a player. Unparented keys are allowed, since they're usually parented right after. Keys still streaming in wait on the client, warning after 30 s |
| Keyed or unkeyed | `MakeKeyedStream(name, key, initial, options)`, not a `Key` option. A name's first stream fixes its shape for the session |
| Leaves (objects) in streams | Error at the write (DataState `AllowLeaves = false`, 3.2.0): remotes drop metatables and functions, and changes inside a leaf are never seen |
| Client handles across resubscribes | Unkeyed handles and their listeners carry over. A same frame switch is one change |

---

## 1. API

### Server

```lua
local DataStream = require(Packages.DataStream).Server

-- Everyone, now and later (2.x global streams)
local gameData = DataStream:MakeStream("GameData", { Round = 1 }, { Default = true })

-- A set of players
local red = DataStream:MakeStream("Team", { Score = 0 }, { Targets = { p1, p2 } })
red:AddTarget(p3)
red:RemoveTarget(p1)
red:GetTargets() --> { p2, p3 }
red:Destroy()

-- Keyed by an Instance or any other value
local playerData = DataStream:MakeKeyedStream("PlayerData", player, template, { Targets = { player } })
local health = DataStream:MakeKeyedStream("Health", model, { Value = 100 }, { Default = true })

-- A stream is a DataState state: same handles and signals
playerData.Coins += 10
health.Value:Changed(function(new, old) end)

-- Lookup by name, and by key for keyed streams
DataStream.GameData
DataStream.PlayerData[player]
DataStream:WaitForStream("PlayerData", player)
```

`DataStream:MakeStream(name, initial, options?)`
`DataStream:MakeKeyedStream(name, key, initial, options?)`

| Option | |
|---|---|
| `Targets` | Players who receive the stream |
| `Default` | Also target every player now and every player who joins |

Keys are any value except tables and functions. Several streams can share a name
with different keys.

Stream methods, on top of DataState's: `AddTarget(player)`, `RemoveTarget(player)`,
`GetTargets()`, `HasTarget(player)`, `GetKey()`, `Destroy()`.

**Rules**
- A name is either keyed or unkeyed, never both: its first stream decides, for the
  whole session. `WaitForStream` with or without a key errors once the name's shape
  is known and doesn't match.
- Several server streams can share a name and key, but a player holds at most one of
  them: targeting a player who already has one errors (`AddTarget`, or `Targets` and
  `Default` at creation).
- Name lookup (`DataStream.Team`) errors when several streams share the name and key.
  Keep the handles for those.
- Stream names can't shadow module members (`MakeStream`, `WaitForStream`, `Define`, ...). Errors at creation, as in 2.x.
- Players who leave are removed from every target list.

**Automatic cleanup**
- A stream keyed by an Instance is destroyed when that Instance is destroyed (`Destroying`).
- A stream keyed by a Player is also destroyed after `PlayerRemoving`, deferred so
  save handlers in `PlayerRemoving` can still read it.
- Unkeyed streams live until `Destroy()`.

**Switching a player between streams with the same name**

```lua
local red = DataStream:MakeStream("Team", { Name = "Red", Score = 0 })
local blue = DataStream:MakeStream("Team", { Name = "Blue", Score = 0 })

red:AddTarget(player)

-- later, in one frame: remove first, then add
red:RemoveTarget(player)
blue:AddTarget(player)
```

Within one frame the client sees a single change: its `Team` handle now reads
Blue's data, `Changed` fires once per value that differs (Score from Red's to
Blue's), and `StreamRemoved` / `StreamAdded` don't fire. Spread over two frames, the
handle reads an empty table in between and both events fire.

### Client

```lua
local DataStreamClient = require(Packages.DataStream).Client

DataStreamClient.GameData                         -- nil until it arrives
DataStreamClient.PlayerData[Players.LocalPlayer]  -- keyed lookup
DataStreamClient.Health[model]
DataStreamClient:WaitForStream("Health", model)

DataStreamClient.StreamAdded:Connect(function(name, key) end)
DataStreamClient.StreamRemoved:Connect(function(name, key) end)
```

`DataStreamClient:ObserveStreams(name, fn(key, stream) -> cleanup?)` (3.1.0) calls
back for every stream with that name the player has, then for each new one, and
runs the cleanup when the stream goes. `StreamAdded` alone can't do this: streams
held on join are announced while the module loads, before game code can connect.

Client streams are read-only DataState states: `Get`, `Changed`, `ChildAdded`,
`ChildRemoved`. Writing errors.

An unkeyed client handle stays valid for the whole session: when the player is
moved to another stream with that name, the handle and its listeners carry over.
While the player has none, the handle reads an empty table and
`DataStreamClient.Team` is nil. Keyed handles are dropped on unsubscribe, since their
keys are usually one off (NPC models).

### Types

A definitions module required by both sides carries the type:

```lua
-- ReplicatedStorage/Streams.luau
local DataStream = require(Packages.DataStream)
export type PlayerData = { Coins : number, Inventory : { { Id : number } } }
return {
    PlayerData = DataStream:Define("PlayerData") :: DataStream.Definition<PlayerData>,
}

-- Server: initial is checked against PlayerData
local data = DataStream:MakeKeyedStream(Streams.PlayerData, player, template, { Targets = { player } })
-- Client: typed, read-only
local mine = DataStreamClient:WaitForStream(Streams.PlayerData, Players.LocalPlayer)
```

A plain string name stays untyped (`any`). `Stream<T>` is `DataState.State<T>` plus
the stream methods; `ClientStream<T>` is `DataState.ReadOnlyState<T>`. Checked with
luau-analyze in `tests/types` (valid usage, and mistakes that must error).

---

## 2. Replication

What stays from 2.x: the wire format (`DataStreamWire`), path ids, Instance refs
and transport repairs, sequence numbers, per frame batching and coalescing.

What changes:
- **Identity.** On the server a stream is an object; on the client it's name plus
  key. One RemoteEvent per name, as today. Every stream gets an epoch id, sent with
  every message, so a late message from a stream a player left can't touch a newer
  one with the same name.
- **Per stream state.** Sequence counter, path id table and write queue live on the
  stream instead of in tables keyed by `name .. "\0" .. UserId`. Coalescing scans
  only that stream's queue.
- **Sending.** Each flush encodes one batch per stream and fires it to each target
  that has fetched. When the targets are every player, one `FireAllClients`.
  Roblox drops a `task.defer` 80 deep, so a flush still waiting a frame later runs
  from `Heartbeat`. An error with one stream's data is reported without stopping the
  others, and that stream's next update goes out as a snapshot.
- **Applying.** The client applies each batch inside one DataState batch (0.2.0), so
  listeners fire once per batch and see all of it.
- **Target changes** are held until the frame's flush and sent ahead of that frame's
  batches: a snapshot for an added target (data, repairs, sequence, path ids, key,
  epoch), an unsubscribe for a removed one or a destroyed stream. The snapshot uses
  the same skip by sequence logic as `GetData`, so queued writes apply once. A
  removal and an addition for the same name and key in one frame go out as just the
  snapshot (a switch).
- **Snapshots** are compact (layout in `Shared/Wire.luau`): an array with a varint
  header (epoch, sequence, flags, the path id tree in pre-order) and the data, with
  no field names. The name comes from the remote, or keys the `GetData` reply, and
  each path key is sent once per tree node. An unsubscribe is the bare epoch. On
  the compare workload a join went from about 1,238 to 887 bytes; 200 small keyed
  streams from about 26.6 KB to 11.1 KB.
- **GetData** returns only the streams the asking player is targeted by. In 2.x it
  returns any global stream by name, which would leak targeted streams.
- **Writes** reach the queue through DataState's `OnWrite`, which runs before
  listeners. The ordering fix from #6 is built in.
- **Client mirrors** are read-only DataState states. The network layer writes
  through the controller; Instance key moves become a remove plus an add.
- **Keys on the wire.** Strings, numbers and booleans go as is. An Instance key goes
  as its ref id plus the Instance, through the existing Instance ref system, so the
  client never sees a bare nil key. Until the Instance replicates, the client holds
  the stream under the ref id; it becomes reachable (and `StreamAdded` fires) when
  the Instance arrives. Lookups read the ref id attribute off the Instance passed in,
  so a model that streams out and back in (a new client object) still finds its stream.

---

## 3. Open questions

None right now.

---

## 4. Structure

DataStreamMeta.lua (900 lines) and Client/init.lua (720 lines) hold several jobs
each. Split by responsibility, folder handler style:

```
src/
  init.luau               Server / Client / define
  Shared/
    Definition.luau       define and Definition<T>
    Types.luau            Stream<T>, ClientStream<T>
    Remotes.luau          (DataStreamRemotes)
    Wire.luau             (DataStreamWire, unchanged)
    InstanceRefs.luau     (DataStreamInstanceRefs, unchanged)
  Server/
    init.luau             public API, GetData
    Stream.luau           one stream: DataState, targets, key, cleanup
    Registry.luau         name and key lookup, uniqueness, WaitForStream
    Queue.luau            per stream queue, coalescing, batch encoding, flush
    Transport.luau        PrepareValueForTransport, path encoding
    PathIds.luau          (DataStreamPathIds, unchanged)
  Client/
    init.luau             public API, StreamAdded / StreamRemoved
    Mirror.luau           one stream mirror: read-only state, sequence, path ids
    Apply.luau            batch decode and apply
    Repairs.luau          transport repairs, pending Instance refs
```

Dependencies: `stratiz/DataState` added; Signal and Cleaner stay.

---

## 5. Tests

- The Lune harness loads real DataState and Signal from `src/Packages`
  (`forest install` first), like DataState's tests.
- Port every 2.x scenario, including the three from #6.
- New: targets added and removed with writes in flight, unsubscribe and resubscribe
  in one frame, two `Team` streams swapped in one frame (one `Changed` per value, no
  `StreamAdded` / `StreamRemoved`), `Destroy`, Default streams
  and late joiners, keyed streams with Instance keys (resolved, streamed out, server
  only error), cleanup when a key Instance is destroyed, Player keys after
  `PlayerRemoving`, `GetData` refusing streams a player isn't targeted by, the
  same name error, and late `GetData` replies (a harness option) so the epoch check
  is exercised.
- The fuzzer adds random target changes and keyed streams.

## 6. Phases

1. DataState 0.2.0 with `OnDestroy` (built, awaiting merge and publish).
2. Server: Stream, Registry, Queue, Transport, GetData.
3. Client: Mirror, Apply, Repairs, keyed lookup.
4. Types and type tests.
5. Tests, README with migration, ProfileService template.

# DataState: API and structure proposal

Status: draft for review. Nothing here is built yet.

DataState is DataStream's state engine pulled out as its own package: a tree of
frozen data you read and write through path handles, with change signals at any
depth. It has no networking. Games use it directly for local state, and
DataStream 3.0 builds replicated streams on top of it.

Today this engine exists twice, in `src/Server/DataStreamMeta.lua` and
`src/Client/ClientDataStreamMeta.lua` (signal tree, old-value snapshots, change
dispatch, proxy objects). DataState replaces both.

---

## 1. Package layout

```
DataState/
  forest.json        name "datastate", root "src/init.luau"
  README.md          user docs (required to publish)
  LICENSE            MIT, same as DataStream (required to publish)
  DESIGN.md          this file (not published: only src/ ships)
  src/
    init.luau        public entry: DataState.new, DataState.controlled, exported types
    State.luau       one state: frozen root, copy-on-write writes, array ops, the write hook
    Node.luau        path handles (one shared metatable, per-handle data in a weak table)
    Listeners.luau   listener tree, change dispatch, old-value snapshots, pruning
    Tree.luau        freeze / deep-copy / get-at-path / set-at-path helpers
    Types.luau       exported types (and the typed-node type function, see section 6)
  tests/
    run.luau         Lune runner: unit tests + a differential fuzzer (section 7)
```

Only `src/` is published (Forest re-roots the archive at the root module's
folder), so `DESIGN.md` and `tests/` never ship.

**Dependencies: none (proposed).** Today the engine uses `stratiz/Signal` with one
Signal object per listened path. DataState only needs "a list of callbacks per
path, each run with `task.spawn`", which is about 20 lines. Dropping the
dependency means no nested `Packages/` folder and nothing to install inside the
linked folder. Connections keep the `RBXScriptConnection` shape
(`Connected`, `Disconnect`, `Destroy`) that `stratiz/Signal` connections have.
Dispatch semantics stay the same as `stratiz/Signal`: each listener runs
immediately on its own thread, so a listener that errors or yields can't break
the write.

---

## 2. Public API

```lua
local DataState = require(Packages.DataState)

local ui = DataState.new({
    MenuOpen = false,
    Tab = "Shop",
    Toasts = {},
})

-- Optional name, used in tostring() and error messages
local ui = DataState.new(initial, { Name = "UI" })
```

`DataState.new(initial: table, options: { Name: string? }?) -> State<T>`

The state is its root handle. Indexing a handle gives the handle for that path
(`ui.Toasts`, `ui.Toasts[1].Text`); nothing is read until you call a method.

### Every handle (root included)

| Call | Does |
|---|---|
| `node:Read()` | Current value, frozen. Free: no copying, the root included. |
| `node:Write(value)` | Replace the value. Tables are deep-copied and frozen, so the caller keeps their table. |
| `node.Key = value` | Same as `node.Key:Write(value)`. |
| `node.N += 1` (`-=`, `*=`, `/=`) | Arithmetic on number values. |
| `node:Insert(value)` / `node:Insert(position, value)` | Array insert (appends without a position). |
| `node:Remove(position?)` | Array remove, last element by default. Returns the removed value (new). |
| `node:Changed(fn(new, old)) -> Connection` | Fires when this value changes. |
| `node:ChildAdded(fn(key, value)) -> Connection` | Fires when a key appears in this table. |
| `node:ChildRemoved(fn(key, oldValue)) -> Connection` | Fires when a key disappears from this table. |

### Root only

| Call | Does |
|---|---|
| `state:Destroy()` | Disconnects every listener. Any later use of the state or its handles errors. |

### Rules carried over unchanged
- Everything you read is frozen; modifying it errors. Clone it if you need your own copy.
- A value you read never changes afterwards: writes swap tables, they never modify one.
- Any key type works, Instances included. Listener bookkeeping is pruned on disconnect so
  Instance keys aren't kept alive.
- Indexing through a nil or non-table value errors (`ui.Tab.Foo` when `Tab` is a string).
- The root is always a table; writing a non-table to the root errors.
- Data keys named like methods (`Read`, `Write`, `Changed`, `ChildAdded`, `ChildRemoved`,
  `Insert`, `Remove`, and `Destroy` at the root) are hidden behind the method. Read them
  through the parent: `node:Read().Read`.

---

## 3. Signal behavior

**Order within one write:** ancestors first (root down), then the written value,
then the values under it. A `ChildAdded` / `ChildRemoved` fires right after the
`Changed` of the table that gained or lost the key.

**A listener that writes to the same state** runs immediately, in the middle of
the outer write's dispatch (same as today). Listeners always receive the values
of the write that fired them, so the outer write's remaining listeners still get
the outer values. Read the state if you need the latest.

### Proposed changes from DataStream 2.2 (each needs your yes/no)

1. **`Changed` only fires when the value actually changed** (`new ~= old`).
   Today it fires on every write, including writing the same number again, and
   replacing a table fires `Changed` for every listener under it even when their
   values are equal. Tables compare by reference, so writing a fresh table still
   fires for that table itself.
2. **`Insert` / `Remove` fire `ChildAdded` / `ChildRemoved`** on the array, with
   the index. Today they only fire `Changed` on the array.
3. **`ChildAdded` / `ChildRemoved` fire however the key changed.** Today they only
   fire on the parent of the exact path written. Replacing a whole table
   (`ui.Toasts = {...}`) fires nothing for keys that appeared or disappeared
   inside it. Proposed: any listened table reports its added/removed keys. The
   check only runs at tables that have child listeners.
4. **Root `Changed` gets a frozen snapshot.** Today the root listener's `new` is
   the live, mutable root table.
5. **Writing under a missing parent errors.** Today `stream.A.B = 1` with `A`
   missing warns "Last step is nil", leaves the data unchanged, but still fires
   `Changed` and (in DataStream) replicates the write, which forces the client to
   re-sync.
6. **`Remove` returns the removed value.**

---

## 4. Extension API (for DataStream, documented as advanced)

DataStream needs two things DataState's public API doesn't allow: hearing about
every write (server: to queue replication) and writing to a state whose handles
are read-only (client: the network applies updates, game code can't write).

```lua
local root, controller = DataState.controlled(initial, {
    Name = "PlayerData",
    ReadOnly = true,          -- writes through handles error ("read-only")
    OnWrite = function(change) end,
    RootMethods = {           -- extra methods on the root handle
        AddTarget = function(root, player) end,
    },
})
```

`DataState.controlled(initial, options) -> (State<T>, Controller<T>)`

| Option | For |
|---|---|
| `ReadOnly` | Client mirrors: game code reads and listens, only the controller writes. |
| `OnWrite(change)` | Server streams: called after a change is applied and **before** any listener runs. |
| `RootMethods` | Server streams: `stream:AddTarget(player)` lives on the same object as `stream.Coins`. |

`change` is `{ Path: {any}, Value: any, Op: "Set" | "Insert" | "Remove", Position: number?, NewLength: number? }`:
exactly what DataStream's replication queue takes today.

| Controller call | Does |
|---|---|
| `controller:Get(path)` | Frozen value at a path. |
| `controller:Set(path, value) -> old` | Write, bypassing `ReadOnly`. Fires listeners and `OnWrite`. |
| `controller:Insert(path, position, value)` | Array insert, bypassing `ReadOnly`. |
| `controller:Remove(path, position) -> removed` | Array remove, bypassing `ReadOnly`. |

`OnWrite` running before listeners fixes a bug in DataStream 2.2.0: the server
fires `Changed` before queuing replication, so a listener that writes back (say,
clamping `Coins` to 100) queues its write first. The outer write is queued after
it, coalesces it away, and the client ends up with the unclamped value while the
server has the clamped one.

---

## 5. How DataStream 3.0 will use it

- **Server stream:** `DataState.controlled` with `OnWrite` feeding the replication
  queue and `RootMethods` for `AddTarget`, `RemoveTarget`, `GetTargets`, `Destroy`.
- **Client stream:** `DataState.controlled` with `ReadOnly = true`. The network
  layer applies batches and snapshots through the controller. Transport repairs,
  Instance-ref resolution, sequencing and path ids stay in DataStream.
- Both DataStream engine copies go away.

---

## 6. Types

Without a type, everything is `any`, like today:

```lua
local ui = DataState.new({ MenuOpen = false })   -- State<any>
```

With a type, you annotate once:

```lua
type UI = { MenuOpen: boolean, Tab: string, Toasts: { { Text: string } } }
local ui: DataState.State<UI> = DataState.new(initial)

ui.MenuOpen = true                  -- ok
ui.MenuOpen = "yes"                 -- type error
ui.Toasts:Insert({ Text = "Hi" })   -- element type checked
ui.Tab:Changed(function(new, old) end)  -- new: string, old: string?
```

The type is deliberately not inferred from `initial`: `Toasts = {}` would infer an
empty table type and reject every later insert.

**Exported types:** `State<T>`, `Node<T>`, `Connection`, `Controller<T>`, `Change`.
DataStream re-uses `Node<T>` for its stream types.

**Unverified:** typing each field (`ui.Tab` as a string handle, `+=` on number
handles, read-only handles for the client) needs Luau user-defined type
functions, which only the new type solver supports. This has to be checked with
the Luau analyzer before it ships. If it doesn't work, handles stay `any` below
the root and only the root's `Read()` / `Changed` are typed. That fallback can be
upgraded later without breaking anyone.

---

## 7. Tests (Lune)

- **Unit tests:** frozen reads; the caller's table is untouched by a write; old
  reads stay stable after later writes; `Changed` new/old at every depth; no
  `Changed` on equal writes; `ChildAdded` / `ChildRemoved` for key writes, table
  replacement, `Insert` and `Remove`; arithmetic; `Insert` / `Remove` positions and
  errors; method-name shadowing; errors for indexing through nil or non-tables
  and for writes under a missing parent; `Destroy`.
- **Extension API:** `ReadOnly` blocks handles but not the controller; `OnWrite`
  runs before listeners and sees nested writes in applied order; `RootMethods`.
- **Leaks:** disconnecting the last listener removes its bookkeeping, including
  Instance-keyed paths.
- **Differential fuzzer:** random writes, inserts and removes applied to both a
  DataState and a plain-table model, with random listeners. After every step,
  `Read()` must equal the model, and every event fired must match the diff
  between the model's before and after.

---

## 8. Release

DataState is built and tested before DataStream starts using it, so no
placeholder publish is needed: publish it once it passes, then DataStream depends
on it. `forest link ./DataState` is only needed if DataState needs changes while
DataStream 3.0 is being built.

Version: `1.0.0` if you're happy to freeze the API after this review, otherwise
`0.x` while DataStream 3.0 is in progress. Note that `^0.1.0` only allows
`0.1.x`, so a 0.x bump means updating DataStream's dependency each time.

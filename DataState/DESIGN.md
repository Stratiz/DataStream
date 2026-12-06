# DataState: design

Status: implemented in `src/`, tested (see section 7). Not yet published.

DataState is DataStream's state engine pulled out as its own package: a tree of
frozen data you read and write through path handles, with change signals at any
depth. It has no networking. Games use it directly for local state, and
DataStream 3.0 builds replicated streams on top of it.

Today this engine exists twice, in `src/Server/DataStreamMeta.lua` and
`src/Client/ClientDataStreamMeta.lua` (signal tree, old-value snapshots, change
dispatch, proxy objects). DataState replaces both.

## Decisions

| Question | Decision |
|---|---|
| `Changed` on a write that doesn't change the value | Doesn't fire, matching Roblox properties. The write is a no-op. |
| `ChildAdded` / `ChildRemoved` from `Insert` / `Remove` | No. Array members aren't children; arrays get `Changed` only. |
| Child events when a whole table is replaced | Yes, for listened tables. Documented as meaningful for dictionaries. |
| Root `Changed` value | A frozen snapshot, never the live root. |
| Write under a missing parent | Errors. |
| `Remove` return value | The removed element. |
| Signals | Keep `stratiz/Signal`, one Signal per event type per listened path. |
| Advanced constructor | Folded into `DataState.new`, which returns `(state, controller)`. |
| Reserved names | None. A method name is resolved when it's called, as today. |
| Read / write method names | `Get` and `Set` (DataStream 2.x calls them `Read` and `Write`), matching the controller. |
| Version | Starts at `0.1.0`. |

---

## 1. Package layout

```
DataState/
  forest.json          name "DataState" (public), root "src/init.luau", depends on stratiz/Signal
  README.md            user docs (required to publish)
  LICENSE              MIT, same as DataStream (required to publish)
  DESIGN.md            this file
  src/
    init.luau          public entry: DataState.new, exported types
    State.luau         one state: frozen root, copy-on-write writes, array ops, the write hook
    Node.luau          path handles (one small table each: parent and key under private keys)
    Controller.luau    the controller: privileged writes for ReadOnly states
    Listeners.luau     listener tree and change dispatch
    Tree.luau          freeze / deep-copy / get-at-path / set-at-path helpers
    Types.luau         exported types and the typed-handle type function
  tests/
    run.luau           Lune runner: unit tests + differential fuzzer
    types/             type tests: Good / Bad / Repro.luau, DataState.luau (stand-in
                       for the package), check.luau (runs luau-analyze)
```

Only `src/` is published (Forest re-roots the archive at the root module's
folder), so `DESIGN.md` and `tests/` never ship.

**Signals.** Each listened path gets one `stratiz/Signal` per event type
(`Changed`, `ChildAdded`, `ChildRemoved`), created when the first listener
connects and destroyed with the last. Today all three share one Signal and every
callback filters by event name, so firing `Changed` also spawns a thread for every
`ChildAdded` / `ChildRemoved` listener at that path. Connections are real
`SignalConnection`s made with `Signal.connection(onDisconnect)`, so disconnecting
also prunes the listener tree. Listeners run the way `stratiz/Signal` runs them:
immediately, each on its own thread, so one that errors or yields can't break the
write.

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

`DataState.new(initial: table, options: Options?) -> (State<any>, Controller<any>)`

The second return value is for advanced use (section 4); normal code ignores it.
Untyped unless you annotate the result (section 6). Unknown option names error, so
a typo like `Readonly` doesn't silently do nothing.

The state is its root handle. Indexing a handle gives the handle for that path
(`ui.Toasts`, `ui.Toasts[1].Text`); nothing is read until you call a method.

### Every handle (root included)

| Call | Does |
|---|---|
| `node:Get()` | Current value, frozen. Free: no copying, the root included. |
| `node:Set(value)` | Replace the value. Tables are deep-copied and frozen, so the caller keeps their table. |
| `node.Key = value` | Same as `node.Key:Set(value)`. |
| `node.N += 1` (`-=`, `*=`, `/=`) | Update a number value. (Luau runs `a.b += 1` as `a.b = a.b + 1`, so handles define `__add` etc. returning the number; a bare `node.N + 1` therefore also evaluates, but isn't documented.) |
| `node:Insert(value)` / `node:Insert(position, value)` | Array insert (appends without a position). |
| `node:Remove(position?)` | Array remove, last element by default. Returns the removed element. Removing from an empty array does nothing and returns nil. |
| `node:Changed(fn(new, old)) -> Connection` | Fires when this value changes. |
| `node:ChildAdded(fn(key, value)) -> Connection` | Fires when a key appears in this table. |
| `node:ChildRemoved(fn(key, oldValue)) -> Connection` | Fires when a key disappears from this table. |
| `node:Observe(fn(value, old) -> cleanup?) -> Connection` | Calls now and on every change. A returned function runs before the next call and on disconnect. |
| `node:Each(fn(key, value) -> cleanup?) -> Connection` | Calls per key now and per key added later; the returned function runs when the key goes or on disconnect. Arrays go by index. |
| `node:Touch()` | Fires `Changed` at the node and its ancestors with the current value as new and old, without a write and without `OnWrite`. For leaves. (0.3.0) |

### Root only

| Call | Does |
|---|---|
| `state:Batch(fn)` | Writes inside `fn` apply together (see below). |
| `state:Destroy()` | Disconnects every listener. Any later use of the state or its handles errors. |

### Leaves (0.3.0)

- A leaf is a table with a metatable, or one marked with `DataState:Leaf(t)`. The
  mark is a weak-keyed registry, and `Leaf` returns `t` itself, so nothing wraps it.
  Decided with Stratiz: any metatable, not only `__index`, so weak tables and
  `__call` objects count too.
- Leaves are kept by reference: never copied, frozen or looked into, by handles or
  the controller. Reads stop at them, writes through them error, they fire no
  child events, and `Each` sees no keys in them.
- `Touch` announces a change inside one. In a batch it fires at the end, once per
  listener, only where the batch's own dispatch didn't.
- `AllowLeaves = false` rejects leaves at the write, before anything changes, with
  the state and path in the error. DataStream's server streams use it: remotes
  drop metatables and functions, and changes inside a leaf are never seen.
- Types: Luau type functions see metatables, so object types and `Leaf<T>` (the
  type `setmetatable<T, { __leaf : true }>`) get opaque handles.

### Batches

- Each table is copied once per batch, however many writes touch it; the batch
  writes its own copies in place and freezes them at the end. 4000 writes into a
  4000 entry map go from quadratic copying to linear.
- At the end, `OnWrite` sees every change in order, then listeners fire once,
  diffed from the values before the batch: each fires at most once and sees the
  whole batch. Values that change and change back inside a batch fire nothing.
- `Get` inside a batch freezes what it returns, so a read is still a snapshot; a
  later write in the batch copies that table again. `controller:Get` is raw and
  can return a table the batch is still writing.
- An error or a yield inside `fn` applies nothing. A batch inside a batch joins it.
- Arrays the batch ran `Insert` or `Remove` on get no child events, as outside a batch.
- `Each` follows keys through an internal listener event, so it never misses a key:
  one written key costs O(1), a replaced table or a batch a pass over its keys.

### Rules
- Everything you read is frozen; modifying it errors. Clone it if you need your own copy.
- A value you read never changes afterwards: writes swap tables, they never modify one.
- Writing a value you read from a state stores it as-is instead of copying it
  (it's already frozen all the way down), so `ui.Saved = ui.Draft:Get()` is free.
- Writing a handle (`ui.A = ui.B` instead of `ui.B:Get()`) errors.
- Any key type works, Instances included. Listener bookkeeping is pruned on
  disconnect so Instance keys aren't kept alive.
- Indexing through a nil or non-table value errors (`ui.Tab.Foo` when `Tab` is a string).
- The root is always a table; writing a non-table to the root errors.
- **No reserved names.** `node.Get` stays a path until you call it: `node:Get()`
  reads `node`, while `node.Get.Value`, `node.Get = 5` and `node.Get:Get()`
  reach a data key named `Get`. The same goes for every method name.
- Methods must be called with `:`. `node.Set(5)` errors instead of guessing.
- Handles to the same path of the same state compare equal (`ui.Tab == ui.Tab`).
- `Insert` and `Remove` need a proper array (keys `1..n`, no holes), like
  `table.insert`: on a table with holes, `#` can differ between two tables holding
  the same keys, so positions aren't well defined. Not checked at runtime (it
  would cost a pass over the array on every call).

---

## 3. Signal behavior

**What counts as a change.** Numbers, strings, booleans and Instances compare by
value, tables by reference. Writing the value something already has is a no-op:
nothing is stored, no listener fires and `OnWrite` isn't called. This matches
Roblox, where setting a property to its current value fires nothing. Writing a
fresh table always counts as a change for that table and every table above it;
values under it only fire if they actually differ.

**Order within one write:** ancestors first (root down), then the written value,
then the values under it. A `ChildAdded` / `ChildRemoved` fires right after the
`Changed` of the table that gained or lost the key.

**Child events** are for dictionaries:
- A write that adds or removes a key fires `ChildAdded` / `ChildRemoved` on the table holding it.
- Replacing a whole table fires them for each key that appeared or disappeared, at
  every listened table at or under the write. The check only runs where someone
  listens for child events, and compares keys, not values.
- `Insert` and `Remove` never fire them on the array. Listening for child events on
  an array isn't meaningful; use `Changed`.

**A listener that writes to the same state** runs immediately, in the middle of
the outer write's dispatch. Listeners always receive the values of the write that
fired them, so the outer write's remaining listeners still get the outer values.
Read the state if you need the latest.

---

## 4. Advanced: read-only states, the write hook and the controller

DataStream needs two things normal use doesn't: hearing about every write
(server: to queue replication) and writing to a state whose handles are read-only
(client: the network applies updates, game code can't write). Games can use the
same tools, e.g. a module that hands the rest of the game a read-only state and
keeps the controller private.

```lua
local state, controller = DataState.new(initial, {
    Name = "PlayerData",
    ReadOnly = true,                 -- writes through handles error
    OnWrite = function(change) end,
    RootMethods = {                  -- extra methods on the root handle
        AddTarget = function(root, player) end,
    },
})
```

| Option | For |
|---|---|
| `Name` | Shown in `tostring()` and error messages. |
| `ReadOnly` | Game code reads and listens; only the controller writes. |
| `OnWrite(change)` | Called after every change is applied and **before** any listener runs. |
| `OnDestroy()` | Called once when the state is destroyed, after its listeners are disconnected. |
| `RootMethods` | Extra methods on the root handle, resolved on call like the built-in ones. Can't reuse a built-in method's name. |

`change` is `{ Path: {any}, Value: any, Op: "Set" | "Insert" | "Remove", Position: number?, NewLength: number? }`:
exactly what DataStream's replication queue takes today.

| Controller call | Does |
|---|---|
| `controller:Get(path)` | Frozen value at a path. |
| `controller:Set(path, value) -> old` | Write, bypassing `ReadOnly`. |
| `controller:Insert(path, position?, value)` | Array insert, bypassing `ReadOnly`. |
| `controller:Remove(path, position?) -> removed` | Array remove, bypassing `ReadOnly`. |
| `controller:Destroy()` | Same as `state:Destroy()`. |

Controller writes fire listeners and `OnWrite` like any other write. A table
passed to the controller is frozen in place rather than copied (big network
snapshots aren't copied twice), so the caller must not modify it afterwards.

`OnWrite` running before listeners fixes a bug in DataStream 2.2.0: the server
fires `Changed` before queuing replication, so a listener that writes back (say,
clamping `Coins` to 100) queues its write first. The outer write is queued after
it, coalesces it away, and the client ends up with the unclamped value while the
server has the clamped one.

---

## 5. How DataStream 3.0 will use it

- **Server stream:** `OnWrite` feeds the replication queue; `RootMethods` adds
  `AddTarget`, `RemoveTarget`, `GetTargets`; `OnDestroy` unsubscribes targets and
  unregisters the stream. No-op writes are never replicated.
- **Client stream:** `ReadOnly = true`. The network layer applies batches and
  snapshots through the controller. Transport repairs, Instance-ref resolution,
  sequencing and path ids stay in DataStream.
- Both DataStream engine copies go away.

---

## 6. Types

Without a type, everything is `any`, like today:

```lua
local ui = DataState.new({ MenuOpen = false })   -- State<any>
```

With a type, you annotate the result once:

```lua
type UI = { MenuOpen: boolean, Tab: "Shop" | "Settings", Coins: number, Toasts: { { Text: string } } }

local initial: UI = { MenuOpen = false, Tab = "Shop", Coins = 0, Toasts = {} }  -- checks initial
local ui: DataState.State<UI> = DataState.new(initial)

ui.MenuOpen = true                       -- ok
ui.MenuOpen = "yes"                      -- type error
ui.Tab = "Shopp"                         -- type error
ui.Coins += 1                            -- ok; ui.MenuOpen += 1 is a type error
ui.Toasts:Insert({ Text = "Hi" })        -- element type checked
ui.Coins:Changed(function(new, old) end) -- new: number, old: number
```

Read-only states are annotated `DataState.ReadOnlyState<T>`.

The type is deliberately not inferred from `initial`. Verified: inferring turns
`Toasts = {}` into an empty table type, which rejects every later `Insert` and
every dynamic key.

**Exported types:** `State<T>`, `ReadOnlyState<T>`, `Node<T>`, `Connection`,
`Controller`, `Change`, `Options`.

### Verified with the Luau analyzer

`tests/types/` has `Good.luau` (valid usage, must have no errors) and
`Bad.luau` (each marked line must error). Results with the Luau CLI released
2026-11-20 (new solver is its default):

| What | Result |
|---|---|
| Nested fields, literal unions, optional fields, self-referencing types | Typed |
| `Get()` return types, `Set()` argument types | Typed |
| `node.Field = value` | Checked against the field's type |
| `+=` `-=` `*=` `/=` | Checked; only allowed on number handles |
| Arrays: `Insert` (both forms), `Remove` | Element type checked; not offered on non-arrays |
| Maps `{[K]: V}`: handles, `ChildAdded` / `ChildRemoved` key and value | Typed |
| `Changed` callbacks | Typed (`(V, V)` for fields, `(V?, V?)` for map/array entries) |
| Read-only states | No `Set`, no assignment, no arithmetic, no `Insert` / `Remove` |
| Untyped states | `any`, everything allowed |

### Limits found

1. **Map/array entries can't be assigned with `=` in typed code.** Luau can't
   yet give an indexer different read and write types ("luau does not yet
   support separate read/write types for indexers"). Write entries with
   `:Set()`: `ui.Scores[key]:Set(5)`, and delete with `:Set(nil)`.
   `ui.Scores[key] = 5` still works at runtime and in untyped code. `+=` on
   entries does type-check. Named fields are unaffected.
2. **Arithmetic on a handle is typed `any`.** Luau checks `a.b += 1` against the
   *read* type of `a.b` (the handle), not its write type, so `+` on a number
   handle is declared to return `any`. `+=` stays fully checked; the only
   effect is that a bare `ui.Coins + 1` is untyped, which the README steers
   away from (read the value first: `ui.Coins:Get() + 1`).
3. **Error messages show the expanded handle type** rather than `State<UI>`, so
   type errors are long. They do point at the right line and field.
4. **A field named like a method** is typed as the method. The runtime has no
   such limit (section 2).
5. **Old type solver:** users' own code sees no errors and is simply untyped,
   but the old solver reports 3 errors inside DataState's type module, since it
   can't parse type functions. Not fixable from our side.

---

## 7. Tests

- **Unit tests (Lune):** frozen reads; the caller's table is untouched by a write;
  old reads stay stable after later writes; `Changed` new/old at every depth; no
  `Changed` on equal writes; child events for key writes and table replacement,
  and none for `Insert` / `Remove`; arithmetic; `Insert` / `Remove` positions and
  errors; method names as data keys; errors for indexing through nil or
  non-tables and for writes under a missing parent; `Destroy`.
- **Advanced API:** `ReadOnly` blocks handles but not the controller; `OnWrite`
  runs before listeners and sees nested writes in applied order; `RootMethods`.
- **Leaks:** disconnecting the last listener removes its bookkeeping, including
  Instance-keyed paths.
- **Differential fuzzer:** random writes, inserts and removes applied to both a
  DataState and a plain-table model, with random listeners. After every step,
  `Get()` must equal the model, and the events fired must be exactly the ones the
  model's before/after states call for.
- **Type tests:** `tests/types`, checked with `luau-analyze`. `Bad.luau` and
  `Repro.luau` also mark the two Luau limits (`-- LIMIT`); the check fails if one
  stops erroring, which means Luau lifted it and the types can be loosened.
- **Planted bugs:** the suite was checked against deliberately broken copies
  (Changed firing for unchanged values, missing child diffs, child events on
  array ops, `OnWrite` after listeners, a loosened `Set` type); each was caught.

Lune 0.8.9 (the version pinned for DataStream's tests) bundles a Luau that
predates type functions and can't parse `Types.luau`. That module only declares
types and returns `{}`, so `tests/run.luau` loads it as an empty module, and the
type tests check the real file with a current `luau-analyze`.

Run `forest install` in DataState/ first (dependencies install to the
gitignored src/Packages), then from the repository root:

```
lune run DataState/tests/run.luau                    unit tests + fuzzer (100 seeds x 200 steps)
lune run DataState/tests/run.luau seeds=1000 steps=300
lune run DataState/tests/types/check.luau            needs luau-analyze (or LUAU_ANALYZE=path)
```

---

## 8. Release

DataState is built and tested before DataStream starts using it: publish it once
it passes, then DataStream depends on it. `forest link ./DataState` is only needed
if DataState needs changes while DataStream 3.0 is being built.

Starts at `0.1.0`. `^0.1.0` only allows `0.1.x`, so each 0.x minor release means
bumping DataStream's dependency. 0.2.0 adds `OnDestroy`, `Batch`, `Observe` and
`Each`; 0.3.0 adds leaves, `DataState:Leaf`, `Touch` and `AllowLeaves`.

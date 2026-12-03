# DataState

Immutable state trees for Roblox. Read and write any depth of a table through path handles, and listen for changes anywhere in it. Everything you read is frozen, so reads are free and a value you read never changes under you.

DataState has no networking. It's the state engine behind [DataStream](https://forest.dev/p/roblox/stratiz/datastream), which replicates states from the server to clients; use DataState on its own for state that stays on one machine, like UI state or server-only game state.

```lua
local DataState = require(Packages.DataState)

local ui = DataState.new({
    MenuOpen = false,
    Tab = "Shop",
    Coins = 0,
    Toasts = {},
})

ui.MenuOpen = true
ui.Coins += 10
ui.Toasts:Insert({ Text = "Welcome!" })

ui.Coins:Changed(function(new, old)
    print("Coins went from", old, "to", new)
end)

print(ui.Tab:Read()) --> Shop
```

## Contents
- [Installation](#installation)
- [Reading and writing](#reading-and-writing)
- [Listening for changes](#listening-for-changes)
- [Arrays](#arrays)
- [Immutability](#immutability)
- [Types](#types)
- [Read-only states and the controller](#read-only-states-and-the-controller)
- [Destroying a state](#destroying-a-state)
- [Good to know](#good-to-know)

## Installation

DataState is on the Forest package manager:

```
forest install stratiz/datastate
```

## Reading and writing

`DataState.new(initial, options?)` copies `initial` into a new state and returns its root handle. Indexing a handle gives the handle for that path; nothing is read until you call a method.

```lua
local match = DataState.new({ Round = { Number = 1, Teams = { Red = 0, Blue = 0 } } }, { Name = "Match" })

match.Round.Number:Read()          --> 1
match.Round.Teams:Read()           --> { Red = 0, Blue = 0 } (frozen)
match:Read()                       --> the whole state (frozen)

match.Round.Number = 2             -- write
match.Round.Number:Write(3)        -- same thing
match.Round.Teams.Red += 1         -- also -=, *=, /=
match.Round.Teams = { Red = 0, Blue = 0, Green = 0 }
match.Round.Teams.Green = nil      -- delete a key
```

The optional `Name` shows up in `tostring()` and error messages (`DataState(Match).Round.Number`).

Writing under a key that doesn't exist yet errors instead of guessing:

```lua
match.Round.Missing.Value = 1 -- error: DataState(Match).Round.Missing is nil
```

## Listening for changes

| Method | Fires |
|---|---|
| `node:Changed(function(new, old) end)` | when the value at `node` changes |
| `node:ChildAdded(function(key, value) end)` | when a key appears in the table at `node` |
| `node:ChildRemoved(function(key, oldValue) end)` | when a key disappears from the table at `node` |

Each returns a connection with `Disconnect()` (and `Destroy()`, `Connected`).

- **Only real changes fire**, like Roblox properties: writing the value something already has does nothing. Numbers, strings, booleans and Instances compare by value, tables by reference.
- **Changes fire up and down the tree.** Writing `match.Round.Teams.Red` fires `Changed` on the root, `Round`, `Teams` and `Red`, in that order. Replacing `match.Round` fires `Changed` on every listened value under it whose value actually changed.
- **You can listen before a value exists.** `match.Round.Teams.Green:Changed(...)` fires when `Green` is first written.
- **Child events are for dictionaries.** They fire whenever a key appears or disappears, whether you wrote that key or replaced the whole table. Arrays only fire `Changed`; see [Arrays](#arrays).
- Listeners run immediately, each on its own thread, so one that errors or yields doesn't affect the write or the other listeners.

## Arrays

```lua
local list = DataState.new({ Items = { "a", "b" } })

list.Items:Insert("c")       -- append
list.Items:Insert(1, "z")    -- insert at a position
list.Items:Remove()          --> "c" (the last element)
list.Items:Remove(1)         --> "z"
```

`Insert` and `Remove` fire `Changed` on the array but not `ChildAdded` / `ChildRemoved`: array members shift around, so they aren't treated as children. `Remove()` on an empty array does nothing and returns nil.

Like `table.insert`, they need a proper array (keys `1..n`, no holes).

## Immutability

Everything you read is frozen with `table.freeze`. Modifying it errors instead of silently going out of sync with the state; clone it if you need your own copy:

```lua
local stats = match.Round.Teams:Read()
stats.Red += 1                    -- error: attempt to modify a readonly table
local copy = table.clone(stats)   -- fine
```

Writes never modify a table, they replace it (sharing everything that didn't change), so:
- reading costs nothing, at any depth, the root included;
- anything you `:Read()` is a snapshot that stays exactly as it was;
- tables you write are copied, so you keep yours;
- writing a value you read from a state (`ui.Saved = ui.Draft:Read()`) stores it without copying.

## Types

Without a type, a state is untyped (`any`). To type it, annotate the result:

```lua
type UI = {
    MenuOpen: boolean,
    Tab: "Shop" | "Settings",
    Coins: number,
    Toasts: { { Text: string } },
}

local initial: UI = { MenuOpen = false, Tab = "Shop", Coins = 0, Toasts = {} }
local ui: DataState.State<UI> = DataState.new(initial)

ui.MenuOpen = "yes"                       -- type error
ui.Coins += 1                             -- ok
ui.Toasts:Insert({ Text = 5 })            -- type error
ui.Tab:Changed(function(new, old) end)    -- new and old are "Shop" | "Settings"
```

Every handle is typed: `Read()` returns the field's type, writes are checked, `Insert` / `Remove` only exist on arrays and arithmetic only on numbers. Other exported types: `ReadOnlyState<T>`, `Node<T>` and `ReadOnlyNode<T>` (handles below the root), `Connection`, `Controller`, `Change`, `Options`.

Typed handles need Luau's new type solver. With the old solver your code type-checks as untyped, and the solver reports a few errors inside DataState's type module because it can't read type functions.

Two current Luau limitations:
- **Map and array entries are written with `:Write()` in typed code**: `ui.Scores[name]:Write(10)`, and `:Write(nil)` to delete. `ui.Scores[name] = 10` still works at runtime, but Luau can't yet type an indexer that reads as a handle and is written as a value. Named fields like `ui.Coins = 5` aren't affected, and `ui.Scores[name] += 1` is fine.
- **`ui.Coins + 1` on its own is untyped** (it's a number at runtime). `+=` is fully checked; use `ui.Coins:Read() + 1` when you want a typed result.

## Read-only states and the controller

`DataState.new` also returns a controller: a handle on the state that can always write. Combined with `ReadOnly`, a module can share a state with the rest of the game while keeping writes to itself:

```lua
local state, controller = DataState.new({ Phase = "Lobby" }, { ReadOnly = true })

-- Anyone holding `state` can read and listen...
state.Phase:Changed(print)
state.Phase = "Playing" -- error: DataState is read-only

-- ...only the holder of `controller` can write.
controller:Set({ "Phase" }, "Playing")
```

| Controller | Does |
|---|---|
| `controller:Get(path)` | Value at a path (`{ "Round", "Teams", "Red" }`). |
| `controller:Set(path, value)` | Write; returns the previous value. |
| `controller:Insert(path, value)` / `controller:Insert(path, position, value)` | Array insert. |
| `controller:Remove(path, position?)` | Array remove; returns the removed element. |
| `controller:Destroy()` | Same as `state:Destroy()`. |

Tables given to the controller are frozen and kept as they are instead of copied, so don't modify them afterwards.

Two more options, mainly for libraries built on DataState (DataStream uses both):

```lua
local stream = DataState.new(initial, {
    -- Called after every change is applied, before any listener runs.
    OnWrite = function(change)
        -- change.Path, change.Value, change.Op ("Set" | "Insert" | "Remove"),
        -- change.Position (Insert / Remove), change.NewLength (Remove)
    end,
    -- Extra methods on the root handle.
    RootMethods = {
        AddTarget = function(root, player) end,
    },
})
stream:AddTarget(player)
```

## Destroying a state

```lua
ui:Destroy()
```

Disconnects every listener. Using the state or any of its handles afterwards errors. Calling `Destroy` again does nothing.

## Good to know

- **Method names aren't reserved.** `node.Read` is only the method when you call it: `node.Read.Value`, `node.Read = 5` and `node.Read:Read()` all reach a data key named `Read`. (Typed code is the exception: there a field named like a method gets the method's type.)
- **Call methods with `:`**. `node.Write(5)` errors instead of doing something surprising.
- **Store values, not handles.** `ui.A = ui.B` errors; write `ui.A = ui.B:Read()`.
- **Any key type works**, Instances included.
- **Handles compare by path**: `ui.Tab == ui.Tab` is true.
- **Indexing through a missing or non-table value errors**, like indexing nil in Lua: `ui.Tab.Foo` when `Tab` is a string.

## Development

From the repository root, with [Lune](https://lune-org.github.io/docs) (pinned in `aftman.toml`):

```
lune run DataState/tests/run.luau
lune run DataState/tests/types/check.luau
```

The first runs the unit tests and a fuzzer that checks every state and every event against a plain-table model. The second runs the type tests; it needs `luau-analyze` from a [Luau release](https://github.com/luau-lang/luau/releases) on your PATH, or its path in `LUAU_ANALYZE`.

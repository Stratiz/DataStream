# DataState

Immutable state trees for Roblox with path handles and change signals. No networking: it's the state engine behind [DataStream](https://forest.dev/p/roblox/stratiz/datastream), and works on its own for local state.

```
forest install stratiz/DataState
```

```lua
local DataState = require(Packages.DataState)

local ui = DataState.new({ MenuOpen = false, Tab = "Shop", Coins = 0, Toasts = {} })

ui.MenuOpen = true
ui.Coins += 10
ui.Toasts:Insert({ Text = "Welcome!" })

ui.Coins:Changed(function(new, old)
    print(old, "->", new)
end)

print(ui.Tab:Get()) --> Shop
```

## API

`DataState.new(initial, options?)` copies `initial` and returns the root handle and a [controller](#read-only-states). Indexing a handle gives the handle for that path.

| Handle | |
|---|---|
| `node:Get()` | Current value, frozen |
| `node:Set(value)` / `node.Key = value` | Replace the value. Tables are copied |
| `node.N += 1` | Also `-=`, `*=`, `/=` |
| `node:Insert(value)` / `node:Insert(position, value)` | Array insert |
| `node:Remove(position?)` | Array remove, last by default. Returns the element |
| `node:Changed(fn(new, old))` | Value changed |
| `node:ChildAdded(fn(key, value))` | Key added to the table |
| `node:ChildRemoved(fn(key, oldValue))` | Key removed from the table |
| `node:Observe(fn(value, old))` | Called now, then on every change |
| `node:Each(fn(key, value))` | Called per key now and per key added later |
| `node:Touch()` | Fire `Changed` here and above without a write, for a [leaf](#leaves) that changed inside |
| `state:Batch(fn)` | Root only. Writes inside `fn` apply together |
| `state:Destroy()` | Root only. Disconnects everything, later use errors |

Listener methods return a connection with `Disconnect()`. `Observe` and `Each` callbacks can return a cleanup function: `Observe` runs it before the next call, `Each` when that key goes, both on disconnect.

```lua
ui.Coins:Observe(function(coins)
    label.Text = tostring(coins)
end)

ui.Toasts:Each(function(index, toast)
    local frame = makeToast(toast)
    return function()
        frame:Destroy()
    end
end)
```

`Each` goes by key, and arrays by index: `Insert` adds the last index, `Remove` drops it. A key whose value changes keeps its call; observe `ui.Toasts[index]` inside it to follow the value.

| Option | |
|---|---|
| `Name` | Shown in errors and `tostring` |
| `ReadOnly` | Handles can't write, only the controller can |
| `OnWrite(change)` | Called after each change, before listeners. `change` has `Path`, `Value`, `Op` (`"Set"`, `"Insert"`, `"Remove"`), `Position`, `NewLength` |
| `OnDestroy()` | Called once when the state is destroyed, after its listeners are disconnected |
| `RootMethods` | Extra methods on the root handle |
| `AllowLeaves` | `false` makes storing a [leaf](#leaves) error |

## Behavior

- Everything you read is frozen, and never changes after you read it. Clone it if you need a mutable copy.
- Writing the value something already has does nothing, like Roblox properties.
- A write fires `Changed` on every listened value it changed, root first.
- Child events are for dictionaries. `Insert` and `Remove` only fire `Changed` on the array.
- You can listen to a key before it exists.
- Writing under a missing parent errors: `ui.Missing.Value = 1`.
- `Insert` and `Remove` need arrays without holes, like `table.insert`.
- Method names aren't reserved. `node.Get` is a data key until you call it.
- Call methods with `:`. Store values, not handles: `ui.A = ui.B:Get()`.

## Leaves

A table with a metatable (an object: a class instance, Signal, Janitor) is a leaf: stored by reference, never copied, frozen or looked into, like a number. `DataState:Leaf(t)` makes a plain table one too, and returns `t`.

```lua
local counter = Counter.new()
ui.Counter = counter
ui.Counter:Get() == counter   -- the same object, not frozen

ui.Cache = DataState:Leaf({}) -- a plain table you keep changing yourself

counter:Increment()
ui.Counter:Touch()            -- tell listeners it changed inside
```

- `Changed` and `Observe` fire when the leaf is replaced, or on `Touch`. Changes inside it aren't seen.
- Leaves are opaque: `ui.Counter.Count` and writes through a leaf error, `Each` sees no keys, and there are no child events.
- `Touch` fires `Changed` on the node and its ancestors with the current value as both new and old. It doesn't call `OnWrite`: no data changed. In a batch it fires once, at the end.
- With `AllowLeaves = false`, storing a leaf errors at the write.
- Typed: a type with a metatable, or `DataState.Leaf<T>`, gets an opaque handle.

## Batches

```lua
ui:Batch(function()
    for id in ui.Scores:Get() do
        ui.Scores[id]:Set(0)
    end
    ui.Round += 1
end)
```

- Each table is copied once per batch however many writes touch it, so many writes into a big table stay cheap.
- When the batch ends, `OnWrite` sees every change in order, then listeners fire once each with the value from before the batch. A listener sees the whole batch applied.
- `Get` inside a batch still returns a frozen snapshot.
- If `fn` errors or yields, nothing is applied. A batch inside a batch joins it.

## Read-only states

```lua
local state, controller = DataState.new({ Phase = "Lobby" }, { ReadOnly = true })

state.Phase:Changed(print)
state.Phase = "Playing" -- error: read-only

controller:Set({ "Phase" }, "Playing")
```

The controller has `Get(path)`, `Set(path, value)`, `Insert(path, position?, value)`, `Remove(path, position?)`, `Batch(fn)` and `Destroy()`. Paths are arrays of keys. Tables passed to it are frozen in place instead of copied. Inside a batch, `controller:Get` can return a table the batch is still writing: don't keep it.

## Types

Annotate the result to get typed handles. Without one, a state is `any`.

```lua
type UI = { MenuOpen : boolean, Tab : "Shop" | "Settings", Coins : number }

local initial : UI = { MenuOpen = false, Tab = "Shop", Coins = 0 }
local ui : DataState.State<UI> = DataState.new(initial)

ui.MenuOpen = "yes" -- type error
ui.Coins += 1       -- ok
```

Needs the new type solver. Also exported: `ReadOnlyState<T>`, `Node<T>`, `ReadOnlyNode<T>`, `Connection`, `Controller`, `Change`, `Options`.

Luau limits:
- Map and array entries are written with `:Set()` in typed code (`ui.Scores[name]:Set(10)`). `=` works at runtime but can't be typed yet.
- Arithmetic is for updating. Read first to compute: `ui.Coins:Get() + 1`.

## Development

Run `forest install` in DataState/ first, then from the repository root:

```
lune run DataState/tests/run.luau
lune run DataState/tests/types/check.luau
```

Unit tests plus a fuzzer that checks state and events against a plain table model. Type tests need `luau-analyze` on PATH or in `LUAU_ANALYZE`.

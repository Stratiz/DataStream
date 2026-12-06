--!strict
-- Valid usage: luau-analyze must report no type errors here.
local DataState = require("./DataState")

type Item = { Id : number, Durability : number }
type UI = {
    MenuOpen : boolean,
    Tab : "Shop" | "Settings",
    Coins : number,
    Inventory : { Item },
    ByName : { [string] : Item },
    Nested : { Deep : { Value : number } },
    Optional : { Value : number }?,
}
type Tree = { Name : string, Children : { Tree } }

local initial : UI = {
    MenuOpen = false,
    Tab = "Shop",
    Coins = 0,
    Inventory = {},
    ByName = {},
    Nested = { Deep = { Value = 1 } },
    Optional = nil,
}
local ui : DataState.State<UI> = DataState.new(initial, { Name = "UI" })

-- reads
local _open : boolean = ui.MenuOpen:Get()
local _tab : "Shop" | "Settings" = ui.Tab:Get()
local _deep : number = ui.Nested.Deep.Value:Get()
local _whole : UI = ui:Get()
local _item : Item? = ui.Inventory[1]:Get()
local _durability : number = ui.Inventory[1].Durability:Get()
local _named : number = ui.ByName["sword"].Durability:Get()
local _optional : number = ui.Optional.Value:Get()

-- writes to named fields
ui.MenuOpen = true
ui.Tab = "Settings"
ui.Nested.Deep.Value = 5
ui.Nested = { Deep = { Value = 2 } }
ui.MenuOpen:Set(false)

-- writes to map / array entries go through :Set()
ui.ByName["sword"]:Set({ Id = 1, Durability = 100 })
ui.ByName["sword"]:Set(nil)
ui.Inventory[1].Durability = 50

-- arithmetic, on fields and entries
ui.Coins += 1
ui.Coins -= 2
ui.Coins *= 3
ui.Coins /= 4
ui.Nested.Deep.Value += 1
ui.ByName["sword"].Durability -= 10

-- arrays
ui.Inventory:Insert({ Id = 1, Durability = 100 })
ui.Inventory:Insert(1, { Id = 2, Durability = 50 })
local _removed : Item? = ui.Inventory:Remove()
ui.Inventory:Remove(1)

-- signals
ui.Coins:Changed(function(new, old)
    local _a : number = new
    local _b : number = old
end)
ui.Inventory[1]:Changed(function(new)
    local _a : Item? = new
end)
ui.ByName:ChildAdded(function(key, value)
    local _k : string = key
    local _v : Item = value
end)
local connection : DataState.Connection = ui.Tab:Changed(function() end)
connection:Disconnect()

-- handles below the root can be annotated
local coins : DataState.Node<number> = ui.Coins
coins += 1
local _coinValue : number = coins:Get()

-- self-referencing data types
local treeInitial : Tree = { Name = "root", Children = {} }
local tree : DataState.State<Tree> = DataState.new(treeInitial)
local _leaf : string = tree.Children[1].Children[2].Name:Get()

-- Observe, Each and Batch
local _observing = ui.Coins:Observe(function(value, old)
    local _v : number = value
    local _o : number? = old
end)
ui.Nested.Deep:Observe(function(deep)
    local _value : number = deep.Value
    return function() end
end)
ui.Inventory:Each(function(index, item)
    local _i : number = index
    local _itemId : number = item.Id
    return function() end
end)
ui.ByName:Each(function(name, item)
    local _n : string = name
    local _d : number = item.Durability
end)
ui:Batch(function()
    ui.Coins += 1
    ui.MenuOpen = true
end)

-- leaves: objects and Leaf<T> are opaque handles; Touch on writable handles
local Counter = {}
Counter.__index = Counter
function Counter.new() return setmetatable({ Count = 0 }, Counter) end
function Counter.Increment(self : CounterObject) self.Count += 1 end
type CounterObject = typeof(Counter.new())
type Game = { Counter : CounterObject, Cache : DataState.Leaf<{ Hits : number }>, Score : number }
local game : DataState.State<Game> = DataState.new({ Counter = Counter.new(), Cache = DataState:Leaf({ Hits = 0 }), Score = 0 })
local counter : CounterObject = game.Counter:Get()
counter:Increment()
game.Counter:Touch()
game.Counter = Counter.new()
local _hits : number = game.Cache:Get().Hits
game.Cache = DataState:Leaf({ Hits = 1 })
game.Counter:Changed(function(new, old)
    local _n : CounterObject = new
end)
game.Score:Touch()
local _, gameController = DataState.new({}, { AllowLeaves = false })
gameController:Touch({ "Score" })

-- tables whose fields differ only by name keep their own handles
type Profile = { Stats : { Level : number }, Inventory : { { Id : number } }, Deep : { A : { X : number }, B : { Y : number } } }
local profile : DataState.State<Profile> = DataState.new({ Stats = { Level = 1 }, Inventory = {}, Deep = { A = { X = 1 }, B = { Y = 2 } } })
local _level : number = profile.Stats.Level:Get()
local _id : number = profile.Inventory[1].Id:Get()
local _y : number = profile.Deep.B.Y:Get()

-- untyped stays any
local loose = DataState.new({ Toasts = {}, Board = {} })
loose.Toasts:Insert({ Text = "hi" })
loose.Board["123"] = 5
loose.Anything.Goes = true

-- read-only states and the controller
local mirror : DataState.ReadOnlyState<UI>, controller = DataState.new(initial, { ReadOnly = true })
local _mirroredCoins : number = mirror.Coins:Get()
mirror.Inventory[1].Durability:Changed(function() end)
controller:Set({ "Coins" }, 5)
controller:Insert({ "Inventory" }, { Id = 3, Durability = 1 })
controller:Insert({ "Inventory" }, 1, { Id = 4, Durability = 1 })
controller:Remove({ "Inventory" })
local _got : any = controller:Get({ "Coins" })

-- options
local _hooked = DataState.new({}, {
    OnWrite = function(change : DataState.Change)
        local _op : "Set" | "Insert" | "Remove" = change.Op
    end,
    OnDestroy = function() end,
    RootMethods = {
        Ping = function(_self) end,
    },
})

-- the root can be destroyed
ui:Destroy()

return nil

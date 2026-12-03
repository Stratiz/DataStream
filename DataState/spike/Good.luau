--!strict
-- Valid usage: luau-analyze must report no type errors here.
local DataState = require("./Types")

type Item = { Id: number, Durability: number }
type UI = {
	MenuOpen: boolean,
	Tab: "Shop" | "Settings",
	Coins: number,
	Inventory: { Item },
	ByName: { [string]: Item },
	Nested: { Deep: { Value: number } },
	Optional: { Value: number }?,
}
type Tree = { Name: string, Children: { Tree } }

local initial: UI = {
	MenuOpen = false, Tab = "Shop", Coins = 0, Inventory = {},
	ByName = {}, Nested = { Deep = { Value = 1 } }, Optional = nil,
}
local ui: DataState.State<UI> = DataState.new(initial)

-- reads
local _open: boolean = ui.MenuOpen:Read()
local _tab: "Shop" | "Settings" = ui.Tab:Read()
local _deep: number = ui.Nested.Deep.Value:Read()
local _whole: UI = ui:Read()
local _item: Item? = ui.Inventory[1]:Read()
local _durability: number = ui.Inventory[1].Durability:Read()
local _named: number = ui.ByName["sword"].Durability:Read()
local _optional: number = ui.Optional.Value:Read()

-- writes to named fields
ui.MenuOpen = true
ui.Tab = "Settings"
ui.Nested.Deep.Value = 5
ui.Nested = { Deep = { Value = 2 } }
ui.MenuOpen:Write(false)

-- writes to map / array entries go through :Write()
ui.ByName["sword"]:Write({ Id = 1, Durability = 100 })
ui.ByName["sword"]:Write(nil)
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
local _removed: Item? = ui.Inventory:Remove()
ui.Inventory:Remove(1)

-- signals
ui.Coins:Changed(function(new, old)
	local _a: number = new
	local _b: number = old
end)
ui.Inventory[1]:Changed(function(new)
	local _a: Item? = new
end)
ui.ByName:ChildAdded(function(key, value)
	local _k: string = key
	local _v: Item = value
end)
local connection = ui.Tab:Changed(function() end)
connection:Disconnect()

-- self-referencing data types
local treeInitial: Tree = { Name = "root", Children = {} }
local tree: DataState.State<Tree> = DataState.new(treeInitial)
local _leaf: string = tree.Children[1].Children[2].Name:Read()

-- untyped stays any
local loose = DataState.new({ Toasts = {}, Board = {} })
loose.Toasts:Insert({ Text = "hi" })
loose.Board["123"] = 5
loose.Anything.Goes = true

-- read-only variant (DataStream client mirrors) still reads and listens
local mirror: DataState.ReadOnlyState<UI> = DataState.readOnly(initial)
local _mirroredCoins: number = mirror.Coins:Read()
mirror.Inventory[1].Durability:Changed(function() end)

return nil

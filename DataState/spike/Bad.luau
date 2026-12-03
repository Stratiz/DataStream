--!strict
-- Mistakes: luau-analyze must report a type error on every line marked BAD,
-- and on the KNOWN LIMIT line (valid at runtime, rejected by the types).
local DataState = require("./Types")

type UI = {
	MenuOpen: boolean,
	Tab: "Shop" | "Settings",
	Coins: number,
	Inventory: { { Id: number } },
	Scores: { [string]: number },
}
local initial: UI = { MenuOpen = false, Tab = "Shop", Coins = 0, Inventory = {}, Scores = {} }
local ui: DataState.State<UI> = DataState.new(initial)

ui.MenuOpen = "yes"                         -- BAD: wrong value type
ui.Tab = "Shopp"                            -- BAD: not one of the literals
ui.Missing = 1                              -- BAD: unknown field
local _s: string = ui.Coins:Read()          -- BAD: Read returns number
ui.Inventory:Insert({ Id = "x" })           -- BAD: wrong element type
ui.MenuOpen += 1                            -- BAD: arithmetic on a boolean
ui.Scores["a"] += "x"                       -- BAD: arithmetic with a string
ui.Coins:Changed(function(_new: string) end) -- BAD: wrong callback type
ui.MenuOpen:Insert(true)                    -- BAD: Insert on a non-array
ui.Scores["a"]:Write("x")                   -- BAD: wrong entry type

local mirror: DataState.ReadOnlyState<UI> = DataState.readOnly(initial)
mirror.Coins = 5                            -- BAD: read-only write
mirror.Coins:Write(5)                       -- BAD: no Write on read-only
mirror.Coins += 1                           -- BAD: no arithmetic on read-only
mirror.Inventory:Insert({ Id = 1 })         -- BAD: no Insert on read-only

ui.Scores["a"] = 3                          -- KNOWN LIMIT: use ui.Scores["a"]:Write(3)

return nil

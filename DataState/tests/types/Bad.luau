--!strict
-- Mistakes: luau-analyze must report a type error on every line marked
-- "-- BAD", and nowhere else. Lines marked "-- LIMIT" are valid at runtime but
-- rejected by the types (see DESIGN.md section 6); if one stops erroring, Luau
-- has lifted that limit and the types can be loosened.
local DataState = require("./DataState")

type UI = {
    MenuOpen : boolean,
    Tab : "Shop" | "Settings",
    Coins : number,
    Inventory : { { Id : number } },
    Scores : { [string] : number },
    Nested : { Value : number },
}
local initial : UI = { MenuOpen = false, Tab = "Shop", Coins = 0, Inventory = {}, Scores = {}, Nested = { Value = 1 } }
local ui : DataState.State<UI> = DataState.new(initial)

ui.MenuOpen = "yes" -- BAD: wrong value type
ui.Tab = "Shopp" -- BAD: not one of the literals
ui.Missing = 1 -- BAD: unknown field
local _s : string = ui.Coins:Get() -- BAD: Get returns number
ui.Inventory:Insert({ Id = "x" }) -- BAD: wrong element type
ui.MenuOpen += 1 -- BAD: arithmetic on a boolean
ui.Scores["a"] += "x" -- BAD: arithmetic with a string
ui.Coins:Changed(function(_new : string) end) -- BAD: wrong callback type
ui.MenuOpen:Insert(true) -- BAD: Insert on a non-array
ui.Scores["a"]:Set("x") -- BAD: wrong entry type
ui.Nested:Destroy() -- BAD: Destroy is only on the root
DataState.new(5) -- BAD: initial must be a table

local mirror : DataState.ReadOnlyState<UI> = DataState.new(initial, { ReadOnly = true })
mirror.Coins = 5 -- BAD: read-only write
mirror.Coins:Set(5) -- BAD: no Set on read-only
mirror.Coins += 1 -- BAD: no arithmetic on read-only
mirror.Inventory:Insert({ Id = 1 }) -- BAD: no Insert on read-only

ui.Scores["a"] = 3 -- LIMIT: write entries with ui.Scores["a"]:Set(3)

ui.Coins:Observe(function(value) local _s : string = value end) -- BAD: value is a number
ui.Coins:Observe(function() return 5 end) -- BAD: return a cleanup function or nothing
ui.Inventory:Each(function(index : string) end) -- BAD: array keys are numbers
ui.Coins:Each(function() end) -- BAD: Each needs a table
ui:Batch(5) -- BAD: Batch takes a function
ui.Nested:Batch(function() end) -- BAD: Batch is on the root only
mirror:Batch(function() end) -- BAD: no Batch on read-only states

local Counter = {}
Counter.__index = Counter
function Counter.new() return setmetatable({ Count = 0 }, Counter) end
type Game = { Counter : typeof(Counter.new()), Cache : DataState.Leaf<{ Hits : number }> }
local game : DataState.State<Game> = DataState.new({ Counter = Counter.new(), Cache = DataState:Leaf({ Hits = 0 }) })
local _count = game.Counter.Count -- BAD: an object is opaque, read it with Get
local _hits = game.Cache.Hits -- BAD: a Leaf is opaque too
mirror.Coins:Touch() -- BAD: no Touch on read-only states
DataState.new({}, { AllowLeaves = "no" }) -- BAD: AllowLeaves is a boolean

type Profile = { Stats : { Level : number }, Inventory : { { Id : number } } }
local profile : DataState.State<Profile> = DataState.new({ Stats = { Level = 1 }, Inventory = {} })
local _id = profile.Stats.Id -- BAD: Stats has Level, not Inventory's Id

return nil

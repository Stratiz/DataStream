--!strict
-- Stands in for require(Packages.DataState) in the type tests: luau-analyze
-- resolves string requires, not Roblox instance paths. Must export the same
-- types as src/init.luau (check.luau compares the two lists).
local Types = require("../../src/Types")

export type State<T> = Types.State<T>
export type ReadOnlyState<T> = Types.ReadOnlyState<T>
export type Node<T> = Types.Node<T>
export type ReadOnlyNode<T> = Types.ReadOnlyNode<T>
export type Connection = Types.Connection
export type Controller = Types.Controller
export type Change = Types.Change
export type Options = Types.Options
export type Leaf<T> = Types.Leaf<T>

return {
    new = (nil :: any) :: Types.New,
    Leaf = (nil :: any) :: <T>(self : unknown, value : T) -> Types.Leaf<T>,
}

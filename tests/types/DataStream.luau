--!strict
-- Stands in for require(Packages.DataStream) in the type tests: luau-analyze
-- resolves string requires, not Roblox instance paths. Must export the same
-- types as src/init.luau (check.luau compares the two lists).
local Types = require("./_gen/Types")

export type Definition<T> = Types.Definition<T>
export type Stream<T> = Types.Stream<T>
export type ClientStream<T> = Types.ClientStream<T>
export type Options = Types.Options
export type Connection = Types.Connection

return {
    Define = (nil :: any) :: (self : any, name : string) -> Definition<any>,
    Server = (nil :: any) :: Types.Server,
    Client = (nil :: any) :: Types.Client,
}

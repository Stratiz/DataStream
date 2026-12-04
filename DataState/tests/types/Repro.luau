--!strict
-- Luau checks compound assignment against a property's READ type, while plain
-- assignment uses its WRITE type. That's why arithmetic on a handle is typed to
-- return `any` in src/Types.luau. If the LIMIT line stops erroring, Luau has
-- fixed this and arithmetic can return number again.
type Box = setmetatable<{ Get : (Box) -> number }, { __add : (Box, number) -> number }>
type T = { read x : Box, write x : number }
local t : T = nil :: any
t.x = 5
t.x += 1 -- LIMIT: compound assignment is checked against the read type
return nil

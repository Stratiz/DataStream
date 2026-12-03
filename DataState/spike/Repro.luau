--!strict
-- Luau checks compound assignment against a property's READ type, while plain
-- assignment uses its WRITE type. Line 7 errors; this is why arithmetic on
-- handles returns `any` in the prototype.
type Box = setmetatable<{ Read: (Box) -> number }, { __add: (Box, number) -> number }>
type T = { read x: Box, write x: number }
local t: T = nil :: any
t.x = 5
t.x += 1
return nil

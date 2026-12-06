-- Compile with Lua 5.5 luac; the result is 42.
local t = {10, 20, 30}
t["1"] = 11
t[true] = 12
t[1.0] = 13
local key = {}
t[key] = 14
local alias = t
t.self = t
t[2] = nil
t[2] = 20
return t[1] + t["1"] + t[true] + t[key] + #t +
       (t.self == alias and 1 or 0) - 12

-- Compile with Lua 5.5 luac; the result is 42.
local marker = {}
local function fail(n)
  if n == 0 then error(marker, 0) end
  return fail(n - 1)
end
local ok, object = pcall(fail, 1000)
assert(not ok and object == marker)
local outer, inner, message = pcall(pcall, error, "original", 0)
assert(outer and not inner and message == "original")
assert(select("#", pcall(error)) == 2)
local success, a, b, c = pcall(function() return 20, nil, 22 end)
assert(success and a + c == 42 and b == nil)
assert(type(pcall) == "function")
return a + c

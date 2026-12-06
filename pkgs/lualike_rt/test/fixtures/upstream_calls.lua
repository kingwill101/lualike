-- Compile with Lua 5.5 luac; the result is 42.
local function make(seed)
  local value = seed
  return function(step, ...)
    value = value + step
    return value, ...
  end, function() return value end
end
local increment, peek = make(20)
local first, extra = increment(2, 10)
local function forward(f, ...) return f(...) end
local values = {forward(increment, 20, 1, 2)}
if first ~= 22 or extra ~= 10 or values[2] ~= 1 or values[3] ~= 2 then
  local bad = nil
  return bad + 1
end
local function bounce(n)
  if n == 0 then return peek() end
  return bounce(n - 1)
end
return bounce(1000)

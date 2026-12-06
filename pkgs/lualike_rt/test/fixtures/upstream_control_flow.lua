-- Compile with Lua 5.5 luac; the result is 42.
_soft = true
_port = true
local sum = 0
for i = 1, 4 do sum = sum + i end
for i = 4, 1, -1 do sum = sum + i end
local n = 0
while n < 3 do
  sum = sum + 2
  n = n + 1
end
repeat sum = sum + 2 until sum >= 30
if _soft and _port then sum = sum + 12 else sum = -1 end
return sum

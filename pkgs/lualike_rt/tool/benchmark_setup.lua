bench_arithmetic = function()
  local sum = 0
  for i = 1, 100000 do sum = sum + i * 3 end
  return sum
end

bench_strings = function()
  local sum = 0
  for i = 1, 3000 do
    local s = string.format("%08x:%.3f", i, i / 7)
    sum = sum + #s
  end
  return sum
end

bench_sort = function()
  local a = {}
  for i = 1, 2000 do a[i] = (i * 37) % 1000 end
  table.sort(a, function(x, y) return x > y end)
  local sum = 0
  for i = 1, 2000 do sum = sum + i * a[i] end
  return sum
end

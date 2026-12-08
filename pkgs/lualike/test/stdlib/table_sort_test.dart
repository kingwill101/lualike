@TestOn('!browser')
library;

import 'package:lualike_test/test.dart';

void main() {
  group('table.sort', () {
    late LuaLike lua;

    setUp(() {
      lua = LuaLike();
    });

    test(
      'reverse comparator preserves side effects with bounded comparisons',
      () async {
        await lua.execute(r'''
        math.randomseed(1234)
        local limit = 1000
        local counter = 0
        local values = {}
        for i = 1, limit do
          values[i] = math.random()
        end

        table.sort(values, function (x, y)
          counter = counter + 1
          return y < x
        end)

        reverseSorted = true
        for i = 2, limit do
          if values[i - 1] < values[i] then
            reverseSorted = false
            break
          end
        end

        comparatorCalls = counter
      ''');

        expect(lua.getGlobal('reverseSorted').unwrap(), isTrue);
        final calls = lua.getGlobal('comparatorCalls').unwrap() as num;
        expect(calls, greaterThan(0));
        expect(calls, lessThan(40000));
      },
    );

    test('bytecode sort preserves numeric types, signs, and aliases', () async {
      final bytecode = LuaLike(engineMode: EngineMode.luaBytecode);
      await bytecode.execute(r'''
        local values = {3.5, -0.0, 0.0, -2.5}
        local original = values[1]
        table.sort(values)
        assert(original == 3.5 and values[1] == -2.5 and values[4] == 3.5)
        assert(1 / values[2] == -(1 / values[3]))

        local mixed = {3.5, 2, -0.5, 1}
        table.sort(mixed)
        assert(mixed[1] == -0.5 and mixed[2] == 1 and mixed[3] == 2 and mixed[4] == 3.5)
        assert(math.type(mixed[2]) == 'integer' and math.type(mixed[4]) == 'float')
        local ints = {math.maxinteger, math.mininteger, math.maxinteger - 1}
        table.sort(ints)
        assert(ints[1] == math.mininteger and ints[2] == math.maxinteger - 1)
      ''');
    });

    test(
      'short prefixes do not force insertion sort on a large tail',
      () async {
        final bytecode = LuaLike(engineMode: EngineMode.luaBytecode);
        await bytecode.execute(r'''
        for _, t in ipairs({{1, 2, 3, 4}, {4, 3, 2, 1}}) do
          for i = 5, 512 do t[i] = 517 - i end
          local calls = 0
          table.sort(t, function(a, b)
            calls = calls + 1
            return a < b
          end)
          for i = 1, 512 do assert(t[i] == i) end
          assert(calls > 0 and calls < 20000)
        end
      ''');
      },
    );

    test('manual collect throttling engages for repeated collects', () async {
      final interpreter = Interpreter();
      final gc = interpreter.gc;

      expect(gc.shouldThrottleManualCollect(), isFalse);

      gc.noteManualCollectCompletion();
      for (var i = 0; i < 8; i++) {
        expect(gc.shouldThrottleManualCollect(), isTrue);
      }

      await Future<void>.delayed(const Duration(milliseconds: 120));
      var attempts = 0;
      while (gc.shouldThrottleManualCollect()) {
        attempts++;
        expect(attempts, lessThan(64));
      }
    });
  });
}

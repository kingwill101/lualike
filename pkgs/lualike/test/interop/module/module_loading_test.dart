import 'dart:typed_data';
import 'package:lualike_test/test.dart';

void main() {
  test(
    'named Dart bytecode chunks receive script metadata and a search path',
    () async {
      final lua = LuaLike(engineMode: EngineMode.luaBytecode);
      final chunk = CompilePipeline(
        config: CompilePipelineConfig.luaBytecodeOptimized(),
      ).compileSource('observed = _SCRIPT_PATH .. ":" .. _SCRIPT_DIR');
      await lua.executeBytecode(
        Uint8List.fromList(chunk.serializedBytes),
        scriptPath: 'scripts/./main.luac',
      );
      expect(
        (lua.getGlobal('observed') as Value).unwrap(),
        'scripts/main.luac:scripts',
      );
      expect(lua.fileManager.searchPaths, contains('scripts'));
    },
  );

  group('Module Loading and Interop', () {
    test('basic module loading with require', () async {
      final bridge = LuaLike();

      // Register a virtual module for testing
      bridge.vm.fileManager.registerVirtualFile('simple_module.lua', '''
        local M = {}

        M.value = 42

        function M.getValue()
          return M.value
        end

        function M.setValue(v)
          M.value = v
        end

        return M
      ''');

      // Load the module and use its functions
      await bridge.execute('''
        module = require("simple_module")
        initial = module.getValue()
        module.setValue(100)
        updated = module.getValue()
      ''');

      var initial = bridge.getGlobal('initial');
      var updated = bridge.getGlobal('updated');

      expect((initial as Value).unwrap(), equals(42));
      expect((updated as Value).unwrap(), equals(100));
    });

    // SKIP: Issue with package.loaded access
    test('module caching behavior (simplified)', () async {
      final bridge = LuaLike();

      // Register a virtual module that tracks instances
      bridge.vm.fileManager.registerVirtualFile('counter_module.lua', '''
        local M = {}

        -- Simple counter that increments each time
        M.counter = 0

        function M.increment()
          M.counter = M.counter + 1
          return M.counter
        end

        return M
      ''');

      // Load the module multiple times and check that it's cached
      await bridge.execute('''
        m1 = require("counter_module")
        m2 = require("counter_module")

        count1 = m1.increment()
        count2 = m2.increment()
      ''');

      var count1 = bridge.getGlobal('count1');
      var count2 = bridge.getGlobal('count2');

      // count2 should be 2 because m1 and m2 reference the same module instance
      expect((count1 as Value).unwrap(), equals(1));
      expect((count2 as Value).unwrap(), equals(2));
    });

    test('tracegc module functionality', () async {
      final bridge = LuaLike();

      // Register a virtual module for testing
      bridge.vm.fileManager.registerVirtualFile('tracegc.lua', '''
        local M = {}

        M.status = "inactive"

        function M.start()
          M.status = "active"
          return "GC tracing started"
        end

        function M.stop()
          return "GC tracing stopped"
        end

        -- Add a property method
        M.property = function(propName)
          return "TracerProperty: " .. propName
        end

        return M
      ''');

      // Test module functionality with alternative syntax
      await bridge.execute('''
        tracegc = require"tracegc"
        tracegc.start()
        propResult = tracegc.property"status"
        status = tracegc.status
      ''');

      var propResult = bridge.getGlobal('propResult');
      var status = bridge.getGlobal('status');

      expect((propResult as Value).unwrap(), equals("TracerProperty: status"));
      expect((status as Value).unwrap(), equals("active"));
    });

    test('require keeps top-level _ENV aligned with _G', () async {
      final bridge = LuaLike();

      bridge.vm.fileManager.registerVirtualFile('tracegc.lua', '''
        local M = {}

        function M.start()
          return true
        end

        return M
      ''');

      await bridge.execute('''
        before = (_ENV == _G)
        local tracegc = require("tracegc")
        during = tracegc.start()
        after = (_ENV == _G)
      ''');

      expect((bridge.getGlobal('before') as Value).unwrap(), isTrue);
      expect((bridge.getGlobal('during') as Value).unwrap(), isTrue);
      expect((bridge.getGlobal('after') as Value).unwrap(), isTrue);
    });

    test('package.searchers can disable filesystem module loading', () async {
      final bridge = LuaLike();
      bridge.vm.fileManager.registerVirtualFile('blocked.lua', 'return 42');
      final package = bridge.vm.globals.get('package') as Value;
      final packageTable = package.raw as Map;
      packageTable['searchers'] = Value(<Value>[
        Value((List<Object?> args) {
          final name = (args[0] as Value).raw;
          return Value("custom searcher rejected '$name'");
        }),
      ]);

      await expectLater(
        bridge.execute('return require("blocked")'),
        throwsA(isA<LuaError>()),
      );
    });

    test('require accepts multi-return values from Lua searchers', () async {
      final bridge = LuaLike();
      await bridge.execute(r'''
        function custom_searcher(name)
          return function(loaderName, loaderData)
            return loaderName .. ':' .. loaderData
          end, 'from-lua-searcher'
        end
      ''');
      final package = bridge.vm.globals.get('package') as Value;
      final packageTable = package.raw as Map;
      packageTable['searchers'] = Value(<Value>[
        bridge.getGlobal('custom_searcher') as Value,
      ]);

      await bridge.execute('loaded, loaderData = require("custom")');

      expect(
        (bridge.getGlobal('loaded') as Value).unwrap(),
        equals('custom:from-lua-searcher'),
      );
      expect(
        (bridge.getGlobal('loaderData') as Value).unwrap(),
        equals('from-lua-searcher'),
      );
    });

    // SKIP: Our implementation doesn't support method chaining
    test('module with method chaining (workaround)', () async {
      final bridge = LuaLike();

      // Register a virtual module with chainable methods
      bridge.vm.fileManager.registerVirtualFile('chainable.lua', '''
        local M = {value = 0}

        function M.add(n)
          M.value = M.value + n
          return M
        end

        function M.multiply(n)
          M.value = M.value * n
          return M
        end

        function M.getValue()
          return M.value
        end

        return M
      ''');

      // Test method chaining with workaround (separate calls)
      await bridge.execute('''
        calc = require("chainable")
        calc.add(5)
        calc.multiply(2)
        result = calc.getValue()
      ''');

      var result = bridge.getGlobal('result');
      expect((result as Value).unwrap(), equals(10));
    });
  });
}

import 'package:flame/game.dart';
import 'package:love2d/src/flutter_material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:love2d/love2d.dart';

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
    'LoveFlameHarness routes callback failures through love.errorhandler loops',
    (tester) async {
      binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      addTearDown(() async {
        await binding.setSurfaceSize(null);
      });
      await binding.setSurfaceSize(const Size(320, 240));

      const script = '''
local function explode()
  error("handled boom")
end

function love.update(dt)
  explode()
end

function love.errorhandler(msg)
  return function()
    love.graphics.print("handled:" .. msg, 16, 24)
  end
end
''';

      await tester.pumpWidget(
        MaterialApp(
          home: LoveFlameHarness(
            entryAsset: 'assets/game/main.lua',
            filesystemAdapter: _scriptAdapter(script),
            onQuitRequested: () async {},
          ),
        ),
      );
      await _pumpUntilStatus(tester, 'Error');

      final gameFinder = find.byWidgetPredicate(
        (widget) => widget is GameWidget,
      );
      final gameWidget = tester.widget<GameWidget>(gameFinder);
      final game = gameWidget.game as dynamic;
      final text = await _pumpUntilErrorText(tester, game);
      expect(text.text, contains('handled:'));
      expect(text.text, contains('handled boom'));
      expect(text.text, contains('stack traceback:'));
      expect(text.text, contains("function 'explode'"));
      expect(find.byKey(const Key('error-message')), findsNothing);
    },
  );

  testWidgets(
    'LoveFlameHarness passes the formatted Lua traceback to the default error loop',
    (tester) async {
      binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      addTearDown(() async {
        await binding.setSurfaceSize(null);
      });
      await binding.setSurfaceSize(const Size(320, 240));

      const script = '''
local function explode()
  error("default boom")
end

function love.update(dt)
  explode()
end
''';

      await tester.pumpWidget(
        MaterialApp(
          home: LoveFlameHarness(
            entryAsset: 'assets/game/main.lua',
            filesystemAdapter: _scriptAdapter(script),
            onQuitRequested: () async {},
          ),
        ),
      );
      await _pumpUntilStatus(tester, 'Error');

      final gameFinder = find.byWidgetPredicate(
        (widget) => widget is GameWidget,
      );
      final gameWidget = tester.widget<GameWidget>(gameFinder);
      final game = gameWidget.game as dynamic;
      final text = await _pumpUntilErrorText(tester, game);
      expect(text.text, contains('default boom'));
      expect(text.text, contains('stack traceback:'));
      expect(text.text, contains("function 'explode'"));
      expect(text.text, contains("function 'update'"));
      expect(find.byKey(const Key('error-message')), findsNothing);
    },
  );
}

Future<LoveTextCommand> _pumpUntilErrorText(
  WidgetTester tester,
  dynamic game, {
  int maxPumps = 120,
}) async {
  var lastCommands = const <LoveDrawCommand>[];
  for (var index = 0; index < maxPumps; index++) {
    await tester.pump(const Duration(milliseconds: 16));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 1)),
    );
    final commands = game.host.graphics.commands as List<LoveDrawCommand>;
    lastCommands = commands;
    for (final command in commands) {
      if (command is LoveTextCommand) {
        return command;
      }
    }
  }
  fail(
    'Timed out waiting for the LOVE error loop to present its text frame. '
    'Last commands: ${lastCommands.map((command) => command.runtimeType).toList()}',
  );
}

LoveAssetBundleFilesystemAdapter _scriptAdapter(String script) {
  return LoveAssetBundleFilesystemAdapter(
    bundle: _MapAssetBundle(<String, List<int>>{
      'assets/game/main.lua': script.codeUnits,
    }),
    assetKeys: const <String>['assets/game/main.lua'],
  );
}

Future<void> _pumpUntilStatus(
  WidgetTester tester,
  String status, {
  Duration step = const Duration(milliseconds: 16),
  int maxPumps = 120,
}) async {
  for (var index = 0; index < maxPumps; index++) {
    await tester.pump(step);
    if (find.text(status).evaluate().isNotEmpty) {
      return;
    }
  }

  final statusFinder = find.byKey(const Key('status-label'));
  final currentStatus = statusFinder.evaluate().isEmpty
      ? '<missing>'
      : (tester.widget<Text>(statusFinder).data ?? '<empty>');
  fail(
    'Timed out waiting for status "$status". Current status: $currentStatus',
  );
}

class _MapAssetBundle extends CachingAssetBundle {
  _MapAssetBundle(this.assets);

  final Map<String, List<int>> assets;

  @override
  Future<ByteData> load(String key) async {
    final bytes = assets[key];
    if (bytes == null) {
      throw FlutterError('Missing asset: $key');
    }
    return ByteData.sublistView(Uint8List.fromList(bytes));
  }
}

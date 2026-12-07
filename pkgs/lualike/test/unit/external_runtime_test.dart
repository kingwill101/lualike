import 'package:lualike/lualike.dart';
import 'package:test/test.dart';

class RecordingRuntime implements LuaExecutionRuntime {
  @override
  EngineMode get mode => EngineMode.ir;
  @override
  void validateMode(EngineMode mode) {}
  @override
  Future<Object?> executeSource(
    String source, {
    required EngineMode mode,
    String? scriptPath,
  }) async => (source, mode, scriptPath);
}

class RegistrationRuntime extends RecordingRuntime
    implements LuaLibraryRuntime, LuaErrorRuntime {
  final registrations = <(Library, bool)>[];
  final errors = <String>[];

  @override
  void registerLibrary(Library library, {required bool initialize}) {
    registrations.add((library, initialize));
  }

  @override
  void reportHostError(String message) => errors.add(message);
}

class TestLibrary implements Library {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  test('library registration and error reporting use the external backend', () {
    final backend = RegistrationRuntime();
    final lua = LuaLike(runtime: backend);
    final library = TestLibrary();
    lua.register(library, initialize: false);
    lua.register(library);
    lua.throwError('message');
    lua.throwError();
    expect(backend.registrations, [(library, false), (library, true)]);
    expect(backend.errors, ['message', 'thrown']);
    expect(
      () => LuaLike(runtime: RecordingRuntime()).register(library),
      throwsUnsupportedError,
    );
  });

  test('external execution receives original input, mode and path', () async {
    final backend = RecordingRuntime();
    final lua = LuaLike(runtime: backend);
    expect(lua.runtime, same(backend));
    expect(await lua.execute('unparsed input!', scriptPath: 'example'), (
      'unparsed input!',
      EngineMode.ir,
      'example',
    ));
    expect(await lua.evaluate('?'), ('?', EngineMode.ast, null));
    expect(() => lua.fileManager, throwsUnsupportedError);
  });

  for (final mode in EngineMode.values) {
    test('built-in $mode still executes source', () async {
      final lua = LuaLike(engineMode: mode);
      expect(lua.vm, switch (mode) {
        EngineMode.ast => isA<Interpreter>(),
        EngineMode.ir => isA<LualikeIrRuntime>(),
        EngineMode.luaBytecode => isA<LuaBytecodeRuntime>(),
      });
      expect(((await lua.execute('return 6 * 7')) as Value).raw, 42);
    });
  }
}

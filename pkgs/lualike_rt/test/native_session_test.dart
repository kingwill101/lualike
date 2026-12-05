import 'dart:convert';
import 'dart:typed_data';

import 'package:lualike_rt/lualike_rt.dart';
import 'package:test/test.dart';

void main() {
  late NativeLuaSession session;

  setUp(() => session = NativeLuaSession());
  tearDown(() => session.close());

  test('executes source in the bundled Zig interpreter', () {
    expect(session.execute('return 2 + 3 * 4'), 14.0);
    expect(session.execute('return true'), isTrue);
    expect(session.execute('return nil'), isNull);
  });

  test('runs a loop and preserves globals between calls', () {
    expect(
      session.execute(
        'total = 0; for i = 1, 10 do total = total + i end; return total',
      ),
      55.0,
    );
    expect(session.execute('return total + 1'), 56.0);
  });

  test('accepts byte-oriented source without UTF-8 decoding', () {
    final source = Uint8List.fromList([...ascii.encode('return "'), 255, 34]);
    expect(session.executeBytes(source), [255]);
  });

  test('copies byte strings before the next call or close', () {
    final result = session.execute('return "hello"') as Uint8List;
    session.execute('return "other"');
    session.close();
    expect(utf8.decode(result), 'hello');
  });

  test('retains function source across executions', () {
    session.execute('function answer() return 42 end');
    expect(session.execute('return answer()'), 42.0);
  });

  test('direct iterator calls retain their returned strings', () {
    final result =
        session.execute(
              'local iter = string.gmatch("hello world", "%a+"); '
              'local first = iter(); local second = iter(); '
              'assert(iter() == nil); return first .. " " .. second',
            )
            as Uint8List;
    expect(utf8.decode(result), 'hello world');
  });

  test('reports syntax errors and remains usable', () {
    expect(
      () => session.execute('local ='),
      throwsA(isA<NativeLuaException>()),
    );
    expect(session.execute('return 7'), 7.0);
  });

  test('rejects complex results rather than exposing native pointers', () {
    expect(
      () => session.execute('return {}'),
      throwsA(isA<NativeLuaException>()),
    );
  });

  test('failed assertions cannot be reported as successful execution', () {
    expect(
      () => session.execute('assert(false); return 42'),
      throwsA(isA<NativeLuaException>()),
    );
    expect(session.execute('return 7'), 7.0);
  });

  test(
    'discarding results accepts tables but never suppresses script errors',
    () {
      expect(session.execute('return {}', discardResult: true), isNull);
      expect(
        () => session.execute('assert(false); return {}', discardResult: true),
        throwsA(isA<NativeLuaException>()),
      );
    },
  );

  test('protected calls safely receive multiple native results', () {
    expect(session.execute('return pcall(math.modf, 1.5)'), isTrue);
    expect(
      session.execute('return pcall(function() error("expected") end)'),
      isFalse,
    );
  });

  test('unavailable file loading fails instead of silently skipping code', () {
    expect(
      () => session.execute('dofile("missing.lua")'),
      throwsA(isA<NativeLuaException>()),
    );
  });

  test('nested call errors retain their original diagnostic', () {
    expect(
      () => session.execute('assert(error("original"))'),
      throwsA(
        isA<NativeLuaException>().having(
          (error) => error.message,
          'message',
          'original',
        ),
      ),
    );
  });

  test('equality distinguishes primitive values and table identities', () {
    expect(session.execute('return true == false'), isFalse);
    expect(session.execute('return "left" == "right"'), isFalse);
    expect(session.execute('return rawequal(1, 2)'), isFalse);
    expect(session.execute('return {} == {}'), isFalse);
    expect(session.execute('local t = {}; return t == t'), isTrue);
  });

  test('require uses the registered module and canonical loaded cache', () {
    expect(session.execute('return require("string") == string'), isTrue);
    expect(session.execute('return package.loaded["math"] == math'), isTrue);
    session.execute('package.loaded = {}');
    expect(session.execute('return require("math") == math'), isTrue);
  });

  test('repeated sessions release interpreted closure slots', () {
    for (var i = 0; i < 80; i++) {
      final temporary = NativeLuaSession();
      try {
        temporary.execute('function f() return 1 end');
        expect(temporary.execute('return f()'), 1.0);
      } finally {
        temporary.close();
      }
    }
  });

  test('close is idempotent and execution after close is rejected', () {
    session.close();
    session.close();
    expect(session.isClosed, isTrue);
    expect(() => session.execute('return 1'), throwsStateError);
  });
}

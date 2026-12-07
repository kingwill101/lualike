import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:lualike/lualike.dart';
import 'package:lualike_rt/lualike_rt.dart';
import 'package:test/test.dart';

class DelayedFiles extends FileManager {
  int reads = 0;
  @override
  Future<String?> loadSource(
    String path, {
    bool preserveRawBytes = false,
  }) async {
    await Future<void>.delayed(Duration.zero);
    reads++;
    return path == 'remote.lua' ? 'return {answer = 42}' : null;
  }
}

class RejectingStream extends RecordingDevice {
  @override
  Future<ReadResult> read([String format = 'l']) async {
    await Future<void>.delayed(Duration.zero);
    return ReadResult(null, 'device read rejected');
  }

  @override
  Future<WriteResult> writeBytes(List<int> value) async =>
      WriteResult(false, 'device write rejected');

  @override
  Future<void> flush() async => throw StateError('device flush rejected');
}

class RecordingDevice implements IODevice {
  final bytes = <int>[];
  final reads = <String>[];
  int flushes = 0;
  int closes = 0;
  BufferMode? buffering;
  int? bufferSize;
  @override
  Future<void> close() async {
    closes++;
  }

  @override
  Future<void> setBuffering(BufferMode mode, [int? size]) async {
    if (size == -1) throw StateError('invalid buffer size');
    buffering = mode;
    bufferSize = size;
  }

  final seeks = <(SeekWhence, int)>[];
  @override
  Future<int> seek(SeekWhence whence, int offset) async {
    seeks.add((whence, offset));
    if (whence == SeekWhence.set && offset < 0)
      throw StateError('negative position');
    return 21 + offset;
  }

  @override
  Future<ReadResult> read([String format = 'l']) async {
    reads.add(format);
    return ReadResult(LuaString.fromBytes([255, 0]));
  }

  @override
  Future<WriteResult> writeBytes(List<int> value) async {
    await Future<void>.delayed(Duration.zero);
    bytes.addAll(value);
    return WriteResult(true);
  }

  @override
  Future<void> flush() async {
    flushes++;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class ChunkedInput extends RecordingDevice {
  ChunkedInput(this.chunks);

  final List<List<int>> chunks;

  @override
  Future<ReadResult> read([String format = 'l']) async {
    reads.add(format);
    await Future<void>.delayed(Duration.zero);
    if (chunks.isEmpty) return ReadResult(null);
    final chunk = chunks.removeAt(0);
    if (int.parse(format) < chunk.length) throw StateError('oversized chunk');
    return ReadResult(LuaString.fromBytes(chunk));
  }
}

class MemoryPaths implements FileSystemBackend {
  final files = <String, String>{};
  final removals = <(String, bool)>[];

  @override
  Future<bool> fileExists(String path) async => files.containsKey(path);

  @override
  Future<List<int>?> readFileAsBytes(String path) async =>
      files.containsKey(path) ? utf8.encode(files[path]!) : null;

  @override
  Future<bool> deletePath(String path, {bool recursive = true}) async {
    removals.add((path, recursive));
    return files.remove(path) != null;
  }

  @override
  Future<void> renameFile(String oldPath, String newPath) async {
    final contents = files.remove(oldPath);
    if (contents == null) throw StateError('missing source');
    files[newPath] = contents;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class DelayedCloseDevice extends RecordingDevice {
  final started = Completer<void>();
  final finish = Completer<void>();

  @override
  Future<void> close() async {
    await super.close();
    started.complete();
    await finish.future;
  }
}

class LineDevice extends RecordingDevice {
  final lines = ['one', 'two'];
  @override
  Future<ReadResult> read([String format = 'l']) async =>
      ReadResult(lines.isEmpty ? null : lines.removeAt(0));
}

void main() {
  test(
    'retained nested functions survive collection across bytecode chunks',
    () async {
      final lua = LuaLike(runtime: ZigLuaRuntime());
      addTearDown(lua.close);
      final handle = await lua.execute('''
      collectgarbage("collect")
      local function outer(value)
        return function() return value end
      end
      return outer(42)
    ''') as NativeLuaHandle;
      addTearDown(handle.release);
      await lua.execute('collectgarbage("collect")');
      lua.setGlobal('retained', handle);
      expect(await lua.execute('return retained()'), 42);
    },
  );

  test('core facade is independent of the native adapter', () async {
    final uri = await Isolate.resolvePackageUri(
      Uri.parse('package:lualike/src/interop.dart'),
    );
    final source = await File.fromUri(uri!).readAsString();
    for (final dependency in [
      'package:lualike_rt/',
      'ZigLuaRuntime',
      'NativeLuaSession',
      'EngineMode.nativeRt',
    ]) {
      expect(source, isNot(contains(dependency)));
    }
  });

  test('a missing provider file cannot fall through to native disk', () async {
    final directory = await Directory.systemTemp.createTemp();
    addTearDown(() => directory.delete(recursive: true));
    final file = File('${directory.path}/private.lua');
    await file.writeAsString('return 123');
    final runtime = ZigLuaRuntime(fileManager: DelayedFiles());
    addTearDown(runtime.close);
    final lua = LuaLike(runtime: runtime);
    final name = jsonEncode(file.path);
    expect(await lua.execute('return loadfile($name) == nil'), true);
    expect(await lua.execute('return (pcall(dofile, $name))'), false);
    expect(
      await lua.execute(
        'package.path = $name; return (pcall(require, "private"))',
      ),
      false,
    );
  });

  test('extension lookup preserves virtual UTF-8 source bytes', () async {
    final files = FileManager()
      ..registerVirtualFile('greeting.lua', 'return "雪é"');
    final runtime = ZigLuaRuntime(fileManager: files);
    addTearDown(runtime.close);
    expect(
      await LuaLike(runtime: runtime).execute('return #dofile("greeting")'),
      5,
    );
  });

  test('file loading and path mutations use the runtime-scoped backend', () async {
    final dir = await Directory.systemTemp.createTemp();
    addTearDown(() => dir.delete(recursive: true));
    final real = File('${dir.path}/owned.lua');
    await real.writeAsString('return 99');
    final path = jsonEncode(real.path);
    final moved = '${dir.path}/renamed.lua';
    final renamed = jsonEncode(moved);
    final native = ZigLuaRuntime();
    final lua = LuaLike(runtime: native);
    addTearDown(lua.close);
    final backend = MemoryPaths()..files[real.path] = 'return 42';
    setFileSystemBackend(backend, interpreter: native);

    final independent = LuaLike(runtime: ZigLuaRuntime());
    addTearDown(independent.close);
    expect(await independent.execute('return dofile($path)'), 99);
    expect(await lua.execute('return dofile($path)'), 42);
    expect(await lua.execute('return os.rename($path, $renamed)'), true);
    expect(await lua.execute('return dofile($renamed)'), 42);
    expect(await lua.execute('return os.remove($renamed)'), true);
    expect(
      await lua.execute(
        'local ok, err, n = os.remove($path); return ok == nil and type(err) == "string" and n == 0',
      ),
      true,
    );
    expect(
      await lua.execute(
        'local ok, err = os.rename($path, $renamed); return ok == nil and err:find("missing source") ~= nil',
      ),
      true,
    );
    expect(backend.removals, [(moved, false), (real.path, false)]);
    expect(await real.readAsString(), 'return 99');

    setFileSystemBackend(null, interpreter: native);
    expect(await lua.execute('return dofile($path)'), 99);
    expect(await lua.execute('return os.remove($path)'), true);
    expect(await real.exists(), false);
  });

  test(
    'changing a runtime provider only affects future opens in that session',
    () async {
      final first = RecordingDevice();
      final third = RecordingDevice();
      final replacement = RecordingDevice();
      final original = FileSystemProvider(
        ioDeviceFactory: (path, _) async => path == 'first' ? first : third,
      );
      final native = ZigLuaRuntime(filesystem: original);
      final lua = LuaLike(runtime: native);
      addTearDown(lua.close);
      final other = ZigLuaRuntime(filesystem: original);
      final second = LuaLike(runtime: other);
      addTearDown(second.close);

      await lua.execute('saved = assert(io.open("first", "w"))');
      setFileSystemProvider(
        FileSystemProvider(ioDeviceFactory: (_, _) async => replacement),
        interpreter: native,
      );
      await lua.execute(
        'saved:write("a"); saved:close(); local f = assert(io.open("second", "w")); f:write("b"); f:close()',
      );
      await second.execute(
        'local f = assert(io.open("third", "w")); f:write("c"); f:close()',
      );
      expect(first.bytes, utf8.encode('a'));
      expect(third.bytes, utf8.encode('c'));
      expect(replacement.bytes, utf8.encode('b'));
      expect(first.closes, 1);
      expect(third.closes, 1);
      expect(replacement.closes, 1);
    },
  );

  test(
    'closing a suspended session waits for an in-flight device close',
    () async {
      final device = DelayedCloseDevice();
      final lua = LuaLike(
        runtime: ZigLuaRuntime(
          filesystem: FileSystemProvider(
            ioDeviceFactory: (_, _) async => device,
          ),
        ),
      );
      final execution = lua.execute(
        'local f = assert(io.open("test")); f:close()',
      );
      await device.started.future;
      final cancelled = expectLater(execution, throwsStateError);
      var closed = false;
      final first = Future<void>.sync(lua.close).then((_) => closed = true);
      final second = Future<void>.sync(lua.close).then((_) => closed = true);
      await Future<void>.delayed(Duration.zero);
      expect(closed, isFalse);
      device.finish.complete();
      await Future.wait([first, second]);
      await cancelled;
      expect(device.closes, 1);
    },
  );

  test('opened devices support file methods, GC and session cleanup', () async {
    final opened = <String, RecordingDevice>{};
    final fs = FileSystemProvider(
      ioDeviceFactory: (name, mode) async {
        if (name == 'missing') throw StateError('fixture missing');
        return opened[name] = RecordingDevice();
      },
    );
    final lua = LuaLike(runtime: ZigLuaRuntime(filesystem: fs));
    addTearDown(lua.close);
    expect(
      await lua.execute('''
      local bad, msg, code = io.open("missing")
      assert(bad == nil and msg:find("fixture missing") and code == 0)
      local f = assert(io.open("first", "w+"))
      assert(f:setvbuf("line", 128))
      assert(not pcall(f.read, f, 2.5))
      assert(not pcall(f.read, f, -1))
      assert(not pcall(f.read, f, "*unknown"))
      assert(f:write(f:read(2.0)) == f)
      f:read("*all", "*Line")
      assert(f:flush()); assert(f:seek("end", -1) == 20)
      assert(f:close() and io.type(f) == "closed file")
      held = io.output("second")
      io.open("orphan")
      collectgarbage("collect")
      return true
    '''),
      true,
    );
    expect(opened['first']!.reads, ['2', 'a', 'L']);
    expect(opened['first']!.bytes, [255, 0]);
    expect(opened['first']!.buffering, BufferMode.line);
    expect(opened['first']!.closes, 1);
    expect(opened['orphan']!.closes, 1);
    expect(opened['second']!.closes, 0);
    await lua.close();
    expect(opened['second']!.closes, 1);
  });

  test('an open completing after cancellation releases the device', () async {
    final opened = Completer<IODevice>();
    final entered = Completer<void>();
    final device = RecordingDevice();
    final fs = FileSystemProvider(
      ioDeviceFactory: (_, _) {
        entered.complete();
        return opened.future;
      },
    );
    final lua = LuaLike(runtime: ZigLuaRuntime(filesystem: fs));
    final result = expectLater(
      lua.execute('return io.open("later")'),
      throwsStateError,
    );
    await entered.future;
    await lua.close();
    opened.complete(device);
    await result;
    await Future<void>.delayed(Duration.zero);
    expect(device.closes, 1);
  });

  test(
    'file iterators close at EOF, break, and error, and scoped files close',
    () async {
      final lines = LineDevice();
      final early = LineDevice();
      final failed = LineDevice();
      final temp = RecordingDevice();
      final fs = FileSystemProvider(
        ioDeviceFactory: (name, mode) async => switch (name) {
          'lines' => lines,
          'early' => early,
          'failed' => failed,
          _ => temp,
        },
      );
      final lua = LuaLike(runtime: ZigLuaRuntime(filesystem: fs));
      addTearDown(lua.close);
      expect(
        await lua.execute('''
      local out = ""
      for line in io.lines("lines") do out = out .. line end
      for line in io.lines("early") do break end
      local ok, msg = pcall(function()
        for line in io.lines("failed") do error("loop failed", 0) end
      end)
      assert(not ok and msg == "loop failed")
      do local f <close> = assert(io.tmpfile()); f:write("ok") end
      return out
    '''),
        utf8.encode('onetwo'),
      );
      expect(lines.closes, 1);
      expect(early.closes, 1);
      expect(failed.closes, 1);
      expect(temp.closes, 1);
      expect(temp.bytes, utf8.encode('ok'));
    },
  );

  test('facade host errors cross sync and async protected calls', () async {
    final lua = LuaLike(runtime: ZigLuaRuntime());
    addTearDown(lua.close);
    expect(
      () => lua.throwError(),
      throwsA(isA<LuaError>().having((e) => e.message, 'message', 'thrown')),
    );
    lua.expose('syncError', (List<Value> _) => lua.throwError('sync'));
    lua.expose('asyncError', (List<Value> _) async => lua.throwError('async'));
    expect(
      await lua.execute('''
      local ok, msg = pcall(syncError)
      local ok2, msg2 = xpcall(asyncError, tostring)
      return not ok and not ok2 and msg == "sync" and msg2 == "async"
    '''),
      true,
    );
  });

  test(
    'value conversions preserve Lua bytes, scalars and retained handles',
    () async {
      final lua = LuaLike(runtime: ZigLuaRuntime());
      addTearDown(lua.close);
      final handle = await lua.execute('return {}') as NativeLuaHandle;
      addTearDown(handle.release);
      final bytes = Uint8List.fromList([0, 255, 128]);
      expect(bytes.toDartValue().toNativeValue(), bytes);
      expect(handle.toDartValue().toNativeValue(), same(handle));
      for (final scalar in <Object?>[null, false, 0, 1.25]) {
        expect(scalar.toDartValue().toNativeValue(), scalar);
      }
    },
  );

  test('clock rounds a pre-epoch fractional second down', () async {
    final lua = LuaLike(
      runtime: ZigLuaRuntime(
        clock: () => DateTime.fromMicrosecondsSinceEpoch(-1, isUtc: true),
      ),
    );
    addTearDown(lua.close);
    expect(await lua.execute('return os.time()'), -1);
  });

  test(
    'warnings concatenate fragments and recognize single control messages',
    () async {
      final errors = RecordingDevice();
      final lua = LuaLike(runtime: ZigLuaRuntime(errorOutput: errors));
      addTearDown(lua.close);
      await lua.execute('''
      warn("initially silent")
      assert(not pcall(warn))
      assert(not pcall(warn, "ignored", {}))
      warn("@on")
      warn("@unknown")
      warn("@off", 42, "!")
      warn("@off")
      warn("@on", "still silent")
      warn("@on")
      warn("", "@on")
    ''');
      expect(
        utf8.decode(errors.bytes),
        'Lua warning: @off42!\nLua warning: @on\n',
      );
      expect(errors.flushes, 2);
    },
  );

  test('debug console and warnings use selected provider streams', () async {
    final input = LineDevice()..lines.replaceRange(0, 2, ['ignored', 'cont']);
    final output = RecordingDevice();
    final lua = LuaLike(
      runtime: ZigLuaRuntime(input: input, output: output),
    );
    addTearDown(lua.close);
    expect(
      await lua.execute(
        'debug.debug(); warn("@on"); warn("provider warning"); return 42',
      ),
      42,
    );
    expect(
      utf8.decode(output.bytes),
      'debug> debug> Lua warning: provider warning\n',
    );
    expect(output.flushes, 3);
    expect(input.lines, isEmpty);
  });

  test(
    'explicit error output receives warnings and finalizer errors',
    () async {
      final output = RecordingDevice();
      final errors = RecordingDevice();
      final lua = LuaLike(
        runtime: ZigLuaRuntime(output: output, errorOutput: errors),
      );
      addTearDown(lua.close);
      await lua.execute('''
      print("normal")
      warn("@on")
      warn("explicit")
      do local t = setmetatable({}, {__gc=function() error("finalizer", 0) end}) end
    ''');
      await lua.execute('collectgarbage("collect")');
      expect(utf8.decode(output.bytes), 'normal\n');
      expect(utf8.decode(errors.bytes), contains('Lua warning: explicit\n'));
      expect(utf8.decode(errors.bytes), contains('error in __gc (finalizer)'));
      expect(errors.flushes, 2);
    },
  );

  test(
    'stream methods return device failures and print and warn raise them',
    () async {
      final stream = RejectingStream();
      final lua = LuaLike(
        runtime: ZigLuaRuntime(output: stream, errorOutput: stream),
      );
      addTearDown(lua.close);
      expect(
        await lua.execute('''
      for _, f in ipairs({io.stdout, io.stderr}) do
        local ok, msg, code = f:write("x")
        assert(ok == nil and msg == "device write rejected" and code == 0)
        ok, msg, code = f:flush()
        assert(ok == nil and msg:find("device flush rejected") and code == 0)
      end
      warn("@on")
      for _, fn in ipairs({print, warn}) do
        local ok, msg = pcall(fn, "x")
        assert(not ok and msg == "device write rejected")
      end
      return true
    '''),
        true,
      );
    },
  );

  final restriction = throwsA(
    isA<ArgumentError>().having(
      (e) => e.message,
      'message',
      contains('only supports EngineMode.luaBytecode'),
    ),
  );
  for (final mode in [EngineMode.ast, EngineMode.ir]) {
    test('rejects $mode at construction and execution', () async {
      expect(() => ZigLuaRuntime(mode: mode), restriction);
      final runtime = ZigLuaRuntime();
      addTearDown(runtime.close);
      expect(() => LuaLike(runtime: runtime, engineMode: mode), restriction);
      await expectLater(runtime.executeSource('?', mode: mode), restriction);
    });
  }

  test(
    'require resolves virtual paths and preserves session module identity',
    () async {
      final files = FileManager()
        ..registerVirtualFile('nested/config.lua', 'return {answer = 42}');
      final runtime = ZigLuaRuntime(fileManager: files);
      addTearDown(runtime.close);
      final lua = LuaLike(runtime: runtime);
      expect(lua.fileManager, same(files));
      expect(
        await lua.execute('return dofile("nested/config.lua").answer'),
        42,
      );
      expect(
        await lua.execute(
          'return assert(loadfile("nested/config.lua"))().answer',
        ),
        42,
      );
      expect(await lua.execute('return require("nested.config").answer'), 42);
      files.registerVirtualFile('nested/config.lua', 'return {answer = 7}');
      expect(await lua.execute('return require("nested.config").answer'), 42);
      expect(
        await lua.execute(
          'package.loaded["nested.config"] = nil; return require("nested.config").answer',
        ),
        7,
      );
    },
  );

  test(
    'opaque objects survive collection and round trip by identity',
    () async {
      final lua = LuaLike(runtime: ZigLuaRuntime());
      addTearDown(lua.close);
      for (final (expression, kind) in [
        ('{}', NativeLuaKind.table),
        ('function() return 2 end', NativeLuaKind.function),
        ('io.tmpfile()', NativeLuaKind.userdata),
        ('coroutine.create(function() end)', NativeLuaKind.thread),
      ]) {
        final handle =
            await lua.execute('return $expression') as NativeLuaHandle;
        expect(handle.kind, kind);
        await lua.execute('collectgarbage("collect")');
        lua.setGlobal('a', handle);
        lua.setGlobal('b', handle);
        handle.release();
        expect(await lua.execute('return rawequal(a, b)'), isTrue);
      }
    },
  );

  test(
    'synchronous callbacks preserve bytes, nesting and protected errors',
    () async {
      final lua = LuaLike(runtime: ZigLuaRuntime());
      addTearDown(lua.close);
      var calls = 0;
      lua.expose('replace', (List<Value> args) {
        calls++;
        return args.single;
      });
      expect(
        await lua.execute(r'return (string.gsub("a\255", ".", replace))'),
        [97, 255],
      );
      expect(calls, 2);
      lua.expose('broken', (List<Value> _) {
        calls++;
        throw StateError('specific message');
      });
      expect(
        await lua.execute(
          'local ok, e = xpcall(broken, tostring); return not ok and e:find("specific message") ~= nil',
        ),
        isTrue,
      );
      expect(calls, 3);
      expect(
        await lua.execute('return dart.string.toUpperCase("Straße")'),
        utf8.encode('Straße'.toUpperCase()),
      );
    },
  );

  test('invalid async callback replies become protected Lua errors', () async {
    final lua = LuaLike(runtime: ZigLuaRuntime());
    final owner = LuaLike(runtime: ZigLuaRuntime());
    addTearDown(lua.close);
    addTearDown(owner.close);
    final foreign = await owner.execute('return {}') as NativeLuaHandle;
    addTearDown(foreign.release);
    final released = await lua.execute('return {}') as NativeLuaHandle;
    released.release();
    final replies = <Object>[foreign, released, Object(), 42].iterator;
    lua.expose('reply', (List<Value> _) async {
      await Future<void>.delayed(Duration.zero);
      if (!replies.moveNext()) throw StateError('extra callback');
      return replies.current;
    });
    expect(
      await lua.execute('''
      for i = 1, 3 do
        local ok, err = pcall(reply)
        local expected = i == 3 and "Unsupported native ABI value Object"
                                or "Handle is released or belongs to a different session"
        assert(not ok and err:find(expected, 1, true), err)
      end
      return reply()
    '''),
      42,
    );
    owner.setGlobal('original', foreign);
    expect(await owner.execute('return type(original) == "table"'), isTrue);
  });

  test(
    'Future replies resume nested native and Lua operations exactly once',
    () async {
      final lua = LuaLike(runtime: ZigLuaRuntime());
      addTearDown(lua.close);
      var calls = 0;
      lua.expose('later', (List<Value> args) async {
        calls++;
        await Future<void>.delayed(Duration.zero);
        return args.first;
      });
      lua.expose(
        'broken',
        (List<Value> _) async => throw StateError('late error'),
      );
      expect(
        await lua.execute('''
      local ok, e = xpcall(broken, tostring)
      assert(not ok and e:find("late error"))
      local t = {3, 1, 2}
      table.sort(t, function(a,b) return later(a < b) end)
      local s = string.gsub("ab", ".", function(x) return later(x) end)
      local m = setmetatable({}, {__index = function() return later(7) end})
      local thread = coroutine.create(function() coroutine.yield(later(8)); return later(9) end)
      local success, a = coroutine.resume(thread)
      assert(success and a == 8)
      success, a = coroutine.resume(thread)
      assert(success and a == 9)
      local function values(_, i) if i < 2 then return later(i+1) end end
      local n = 0
      for x in values,nil,0 do n = n+x end
      return s == "ab" and t[1] == 1 and t[3] == 3 and m.x == 7 and n == 3
    '''),
        true,
      );
      expect(calls, greaterThanOrEqualTo(9));
    },
  );

  test(
    'closing a suspended session cancels execution and ignores a late reply',
    () async {
      final lua = LuaLike(runtime: ZigLuaRuntime());
      final started = Completer<void>();
      final reply = Completer<int>();
      var calls = 0;
      lua.expose('waitForReply', (List<Value> _) {
        calls++;
        started.complete();
        return reply.future;
      });
      final execution = lua.execute('pcall(waitForReply); waitForReply()');
      await started.future;
      final cancelled = expectLater(execution, throwsStateError);
      lua.close();
      await cancelled;
      reply.complete(42);
      await Future<void>.delayed(Duration.zero);
      expect(calls, 1);
    },
  );

  test(
    'stdin and stdout seek use their own devices and return Lua errors',
    () async {
      final input = RecordingDevice();
      final output = RecordingDevice();
      final lua = LuaLike(
        runtime: ZigLuaRuntime(input: input, output: output),
      );
      addTearDown(lua.close);
      expect(await lua.execute('return io.stdin:seek()'), 21);
      expect(await lua.execute('return io.stdout:seek("end", -2)'), 19);
      expect(
        await lua.execute(
          '''local p, msg, code = io.stdin:seek("set", -1)
      return p == nil and msg:find("negative position") ~= nil and code == 0''',
        ),
        true,
      );
      expect(input.seeks, [(SeekWhence.cur, 0), (SeekWhence.set, -1)]);
      expect(output.seeks, [(SeekWhence.end, -2)]);
    },
  );

  test(
    'standard streams delegate buffering and return device errors',
    () async {
      final input = RecordingDevice();
      final output = RecordingDevice();
      final errors = RecordingDevice();
      final lua = LuaLike(
        runtime: ZigLuaRuntime(
          input: input,
          output: output,
          errorOutput: errors,
        ),
      );
      addTearDown(lua.close);
      expect(
        await lua.execute("""
      assert(io.stdin:setvbuf('no'))
      assert(io.stdout:setvbuf('line', 512))
      assert(io.stderr:setvbuf('full', 4096))
      local ok, err = io.stdout:setvbuf('full', -1)
      return ok == nil and err:find('invalid buffer size', 1, true) ~= nil
    """),
        true,
      );
      expect((input.buffering, input.bufferSize), (BufferMode.none, null));
      expect((output.buffering, output.bufferSize), (BufferMode.line, 512));
      expect((errors.buffering, errors.bufferSize), (BufferMode.full, 4096));
    },
  );

  test('stderr writes and flushes go to the injected error device', () async {
    final output = RecordingDevice();
    final errors = RecordingDevice();
    final lua = LuaLike(
      runtime: ZigLuaRuntime(output: output, errorOutput: errors),
    );
    addTearDown(lua.close);
    expect(
      await lua.execute(
        'io.stderr:write(string.char(255, 0)); io.stderr:flush(); return io.stderr:seek("set", 3)',
      ),
      24,
    );
    expect(errors.bytes, [255, 0]);
    expect(errors.flushes, 1);
    expect(output.bytes, isEmpty);
    expect(output.flushes, 0);
  });

  test(
    'async files and stream devices share the active VM continuation',
    () async {
      final files = DelayedFiles();
      final device = RecordingDevice();
      final lua = LuaLike(
        runtime: ZigLuaRuntime(
          fileManager: files,
          input: device,
          output: device,
          clock: () => DateTime.fromMillisecondsSinceEpoch(42000),
        ),
      );
      addTearDown(lua.close);
      final result = await lua.execute('''
      local value = require("remote").answer
      local input = io.read(2.0)
      io.write(input)
      print(value)
      io.flush()
      return value + os.time()
    ''');
      expect(result, 84);
      expect(device.reads, ['2']);
      expect(device.bytes, [255, 0, 52, 50, 10]);
      expect(device.flushes, 1);
      expect(files.reads, 1);
    },
  );

  test('named source and binary chunks resolve sibling modules', () async {
    final lua = LuaLike(runtime: ZigLuaRuntime());
    addTearDown(lua.close);
    lua.fileManager.registerVirtualFile('source_dir/alpha.lua', 'return 20');
    lua.fileManager.registerVirtualFile('binary_dir/beta.lua', 'return 22');
    expect(
      await lua.execute("""
      assert(_SCRIPT_PATH == 'source_dir/main.lua' and _SCRIPT_DIR == 'source_dir')
      return require('alpha')
    """, scriptPath: 'source_dir/main.lua'),
      20,
    );
    final chunk =
        CompilePipeline(config: CompilePipelineConfig.luaBytecodeOptimized())
            .compileSource("""
      assert(_SCRIPT_PATH == 'binary_dir/main.luac' and _SCRIPT_DIR == 'binary_dir')
      return require('beta')
    """);
    expect(
      await lua.executeBytecode(
        Uint8List.fromList(chunk.serializedBytes),
        scriptPath: 'binary_dir/main.luac',
      ),
      22,
    );
  });

  test('loadfile and dofile consume asynchronous stdin through EOF', () async {
    final bytecode = CompilePipeline(
      config: CompilePipelineConfig.luaBytecodeOptimized(),
    ).compileSource(r'return "\255"').serializedBytes;
    final input = ChunkedInput([bytecode.sublist(0, 1), bytecode.sublist(1)]);
    final lua = LuaLike(runtime: ZigLuaRuntime(input: input));
    addTearDown(lua.close);

    expect(await lua.execute('return assert(loadfile(nil, "b"))()'), [255]);
    expect(input.reads.length, 3);
    input.chunks.addAll([utf8.encode('return '), utf8.encode('42')]);
    expect(await lua.execute('return dofile()'), 42);
    expect(input.reads.length, 6);
  });

  test('stdin load errors preserve the asynchronous device message', () async {
    final lua = LuaLike(runtime: ZigLuaRuntime(input: RejectingStream()));
    addTearDown(lua.close);
    expect(
      await lua.execute(
        'local f, msg = loadfile(); assert(f == nil); return msg:find("device read rejected", 1, true) ~= nil',
      ),
      true,
    );
    expect(
      await lua.execute(
        'local ok, msg = pcall(dofile); assert(not ok); return msg:find("device read rejected", 1, true) ~= nil',
      ),
      true,
    );
  });

  test('facade and binary entry point share a bytecode session', () async {
    final runtime = ZigLuaRuntime(mode: EngineMode.luaBytecode);
    addTearDown(runtime.close);
    final lua = LuaLike(runtime: runtime);
    await lua.execute('counter = 40');
    final chunk = CompilePipeline(
      config: CompilePipelineConfig.luaBytecodeOptimized(),
    ).compileSource('return counter + 2');
    expect(
      await lua.executeBytecode(Uint8List.fromList(chunk.serializedBytes)),
      42,
    );
    expect(await lua.execute('return "\\255"'), [255]);
    await expectLater(lua.evaluate('return 1'), restriction);
    final table = await lua.execute('return {answer=42}') as NativeLuaHandle;
    expect(table.kind, NativeLuaKind.table);
    await lua.execute('collectgarbage("collect")');
    lua.setGlobal('held', table);
    expect(await lua.execute('return held.answer'), 42);
    final second = lua.getGlobal('held') as NativeLuaHandle;
    table.release();
    expect(() => lua.setGlobal('stale', table), throwsStateError);
    final other = ZigLuaRuntime();
    addTearDown(other.close);
    expect(() => other.setGlobal('foreign', second), throwsStateError);
    lua.setGlobal('bytes', Value(LuaString.fromBytes([0, 255])));
    expect(lua.getGlobal('bytes'), [0, 255]);
    lua.expose('first', (List<Value> args) => args.first);
    expect(await lua.execute('return first(42, 7)'), 42);
    await lua.execute(
      'function answer(t, offset) return t.answer + offset end',
    );
    expect(await lua.call('answer', [second, Value(8)]), 50);
    expect(await lua.execute('return first(held) == held'), true);
    lua.expose(
      'fail',
      (List<Value> args) => throw StateError('callback error'),
    );
    expect(
      await lua.execute(
        'local ok, e = pcall(fail); return not ok and string.find(e, "callback error") ~= nil',
      ),
      true,
    );
    lua.close();
    expect(second.isReleased, isTrue);
    await expectLater(lua.execute('return true'), throwsStateError);
  });
}

# LuaLike native bytecode runtime

[![pub package](https://img.shields.io/pub/v/lualike_rt.svg)](https://pub.dev/packages/lualike_rt)
[![Runtime tests](https://github.com/kingwill101/lualike/actions/workflows/lualike_rt.yml/badge.svg)](https://github.com/kingwill101/lualike/actions/workflows/lualike_rt.yml)

Embed Lua in a Dart application with LuaLike’s native Zig bytecode VM. LuaLike compiles Lua source in Dart and executes the resulting Lua 5.5 chunk in the VM. You can also supply a precompiled chunk directly.

## Installation

Use Dart 3.13 or later in the 3.x series and put Zig 0.16.0 on your `PATH`. The Dart build hook compiles the native library when you run or build your application. The runtime is tested on Linux x64.

```sh
dart pub add lualike lualike_rt
```

## Execute Lua source

Save this as `bin/main.dart` and run `dart run bin/main.dart`.

```dart
import 'package:lualike/lualike.dart';
import 'package:lualike_rt/lualike_rt.dart';

Future<void> main() async {
  final runtime = ZigLuaRuntime();
  try {
    final lua = LuaLike(runtime: runtime);
    print(await lua.execute('return 6 * 7')); // 42
  } finally {
    await runtime.close();
  }
}
```

Reuse the runtime to share globals and functions across calls. Keep each runtime on one isolate and await each operation before starting the next. Close the runtime when the application has finished using it.

## Execute a bytecode file

For an existing Lua 5.5 binary chunk, pass its bytes to the same runtime:

```dart
final bytes = await File('script.luac').readAsBytes();
final result = await runtime.executeBytecode(bytes);
```

Import `dart:io` for `File`. Execution returns the first Lua result. Tables and functions return a `NativeLuaHandle`; call `release()` when you finish using the handle.

To execute a chunk from the command line in a project that depends on this package:

```sh
dart run lualike_rt:bytecode script.luac
```

# LuaLike native runtime

Experimental Zig runtime and optional Dart native-asset package. This is **not**
upstream Lua, and it is not yet Lua 5.5 conformant.

There are two execution paths:

- The `lualike --native` compiler emits LLVM machine code linked with the runtime.
- `NativeLuaSession` executes source using the runtime's own Zig parser and
  tree-walk interpreter. It does not invoke the Dart compiler or `llc`.
- `NativeLuaSession.executeBytecode` accepts the existing official Lua 5.5
  binary chunk format and dispatches a supported register-bytecode subset
  entirely in Zig. It does not invoke a source parser or fall back to the
  tree-walker.

The core `lualike` Dart package does not depend on this package.

## Runtime layout

`src/lualike_rt.zig` owns values, state, execution, and library registration.
Standard-library implementations live in `src/stdlib/`: `base.zig`, `math.zig`,
`string.zig` (with `string_patterns.zig`), `table.zig`, `package.zig`, `io.zig`, `os.zig`,
`debug.zig`, and `utf8.zig`. Each module receives the core value operations
through a compile-time `Library(Core)` parameter rather than importing the
runtime back into itself.

## Host integration and browser direction

The current scalar API is a bring-up surface, not a replacement for Dart's
`LuaRuntime`. That interface also exposes Dart ASTs, environments, stacks, and
`GenerationalGCManager`, which should not be fabricated by a native/Wasm adapter.

The intended boundary is a portable Zig execution engine with injected host
services. Reuse the existing Dart `FileSystemBackend`, `FileSystemProvider`,
`IODevice`, and `ProcessBackend` implementations through an adapter rather than
reimplementing their filesystem or remote-process abstractions in Zig. Keep
arithmetic, tables, loops, and language evaluation inside the engine.

This host adapter and the Wasm build are **not implemented yet**. In particular,
the existing providers are asynchronous: a future implementation must suspend
execution on a host request and resume it with the result. A synchronous Wasm
import cannot simply await a Dart `Future` on the browser event loop. An async
transport such as `dart_zig` does not itself provide interpreter continuations.

The extracted IO/OS modules currently preserve the old libc implementations for
native regression testing; they are not the portable host contract. Browser
capabilities must be explicit (for example, no local process spawning or dynamic
C-library loading), with separate capability results from language conformance.

## Toolchain

Use Dart 3.13+ and Zig **0.16.0**. With zvm, select it for the current shell:

```sh
export PATH="$HOME/.zvm/0.16.0:$PATH"
zig version
```

Commands below run from `pkgs/lualike_rt`. Do not use the hardcoded `/usr/bin/zig`
path in the older LLVM compilation tool as a guide to this package.

## Build and run through Dart

```sh
dart pub get
dart run example/main.dart
dart test
```

`hook/build.dart` uses `native_toolchain_zig`'s `ZigBuilder` to compile and bundle
`lualike_rt_native`. The hook selects LLVM/LLD because the Zig self-hosted linker
cannot handle the newer host libc's `.sframe` relocations on the development
machine. No manual dynamic-library search or handwritten Dart FFI declarations
are required.

```dart
import 'package:lualike_rt/lualike_rt.dart';

final session = NativeLuaSession();
try {
  print(session.execute('return 6 * 7'));
} finally {
  session.close();
}
```

Execution is synchronous. Globals persist between calls. The first return value
is exposed as `null`, `bool`, `double`, or a copied `Uint8List` for Lua byte
strings. Use `utf8.decode` for strings known to contain UTF-8. Complex results are
rejected; this API does not expose tables, functions, callbacks, or coroutines.

The bytecode entry point currently supports `LOADI`, numeric `LOADK`, `ADDI`,
register arithmetic (`ADD`, `SUB`, `MUL`, `MOD`, `POW`, `DIV`, `IDIV`), their
supported constant-right-hand-side forms, and single-value/empty returns. It
also handles `VARARGPREP` and skips the numeric fast-path `MMBIN*` companion
instruction. The loader validates the official Lua 5.5 header, prototype
sections, bounds, and numeric layout. Unsupported instructions and nonnumeric
constant loads fail explicitly. Because the scalar ABI uses `f64`, integer
constants and integer arithmetic outside the conservative safe-integer range
(`-2^53 + 1` through `2^53 - 1`) are rejected rather than rounded.
Control-flow loops, calls, closures, globals,
tables, and multi-value returns are not implemented by this bytecode slice.

Always close sessions explicitly. Do not run this runtime concurrently from
multiple isolates: it still contains process-global state. It has no execution
deadline or cancellation and must not be treated as a sandbox for untrusted code.

## Regenerate bindings

```sh
dart run native_toolchain_zig:zig bindings \
  --zig-dir . \
  --root-source-file src/api.zig \
  --output lib/src/bindings.g.dart \
  --link-libc
```

Commit the generated file; do not edit it manually. The generated asset ID is
`package:lualike_rt/src/bindings.g.dart`, matching the hook.

The generator reads the narrow `src/api.zig` interface, not the entire runtime:
internal declarations currently exceed the generator's supported source surface.
`src/native.zig` links that interface with the existing implementation. The
`build.zig.zon` paths register source dependencies for incremental hook builds.

## Native regression tests

```sh
# Fast parser-only check of the checked-in Lua files; no Dart launcher.
zig test src/parser.zig -fllvm -flld -lc \
  --test-filter 'checked-in Lua scripts parse individually'

# Existing exported C ABI regression functions, discovered automatically.
zig build test-runner -Dllvm=true --summary all

# Runtime, parser, pattern tests, plus the C ABI regressions.
zig build test -Dllvm=true --summary all

# Build the libraries without running tests.
zig build -Dllvm=true
```

`test-runner` reports each exported `test_*` function. Zig's summary counts the
reflection-based aggregate as one test; its printed count describes the individual
regression functions.

Use a process timeout while investigating runtime regressions, for example on
Linux:

```sh
timeout 120s zig build test -Dllvm=true --summary all
```

The parser check reads the existing files in `../lualike/luascripts/test/`
directly and reports each file separately. It does not download a suite, run
`all.lua`, or execute Lua code. Use it to diagnose parser failures before invoking
the Dart runner for execution checks.

The full Zig test target includes this parser corpus plus native unit/regression tests.
The Dart smoke tests verify the actual generated bindings and native-asset hook.
Neither test set proves compatibility or a performance advantage.

## Existing Lua suite runner

Use the existing runner from `pkgs/lualike`, with Zig 0.16.0 on `PATH`:

```sh
dart run tool/test.dart --native-rt
dart run tool/test.dart --native-rt --exec 'assert(2 + 2 == 4)'
dart run tool/test.dart --native-rt --test api.lua --verbose
dart run tool/test.dart --native-rt --test literals.lua --verbose
```

The runner builds the native package's small execution adapter using its existing
compiler/cache, then reuses the same test selection, subprocess timeout, output
capture, and summary. It does not add native dependencies to the core package.
The authoritative inputs are the repository's `pkgs/lualike/luascripts/test/`
files. The existing `testFiles` list selects individual files and launches each
in its own process; it does not execute `all.lua`. Native mode uses that same list,
path resolution, `_soft`/`_port` defaults, and test-selection options. No download
or alternate suite directory is needed.
`--skip-compile` and `--lualike-bin` can reuse an existing bundled adapter.
The adapter runs source files directly rather than calling the runtime's current
`dofile` placeholder.

## Known runtime limitations

- Parsing support is ahead of execution: global declarations, declaration
  attributes, goto/labels, named varargs, and explicit multi-expression iterator
  clauses retain their AST information but currently report unsupported execution.
- Numbers use `f64`; integer precision and behavior differ from upstream Lua.
- Table keys are stringified, so some distinct Lua keys collide.
- `require` resolves registered built-in modules through a per-state loaded
  cache. Searchers, external module/file loading, and coroutine execution remain
  incomplete; missing file loaders report an explicit host-provider error.
- Reference counting does not collect cycles.
- Interpreted closure capacity is limited.
- Some operations still return nil or simplified results instead of Lua errors.
- `gmatch` now advances and terminates, but the compiled-closure call path exposes
  only its first capture; multiple captures and position captures are incomplete.
- Native build and smoke-test coverage is initially Linux x64 with Zig 0.16.0;
  other targets and web/Wasm are not validated.

The existing `include/lualike_rt.h` describes older internal layouts and is not
the source of truth for the generated Dart API. Do not use it to access private
runtime structures from Dart.

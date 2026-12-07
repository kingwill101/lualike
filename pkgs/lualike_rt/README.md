# LuaLike native runtime

Experimental Zig runtime and optional Dart native-asset package. This is **not**
upstream Lua, and it is not yet Lua 5.5 conformant.

The package exposes these execution paths:

- The `lualike --native` compiler emits LLVM machine code linked with the runtime.
- `NativeLuaSession` executes source using the runtime's own Zig parser and
  tree-walk interpreter. It does not invoke the Dart compiler or `llc`.
- `NativeLuaSession.executeBytecode` accepts the existing official Lua 5.5
  binary chunk format and dispatches a supported register-bytecode subset
  entirely in Zig. It does not invoke a source parser or fall back to the
  tree-walker.

The core `lualike` Dart package does not depend on this package.

## Embed the bytecode runtime

This package owns `ZigLuaRuntime`, an adapter for the core package’s
`LuaExecutionRuntime` interface. It owns one low-level `NativeLuaSession`.
Source passed to the facade is compiled to a Lua 5.5 binary chunk in Dart.
Both that chunk and caller-supplied chunks execute through the resumable
bytecode entry point in the same Zig VM.

```dart
final runtime = ZigLuaRuntime(mode: EngineMode.luaBytecode);
try {
  final lua = LuaLike(runtime: runtime);
  final answer = await lua.execute('return 6 * 7'); // int, 42
} finally {
  await runtime.close();
}
```

Import `package:lualike/lualike.dart` and `package:lualike_rt/lualike_rt.dart`
for this example. For precompiled chunks call `runtime.executeBytecode(bytes)`.
AST and IR mode requests throw an `ArgumentError`, including the facade’s
AST-only `evaluate` method. The first Lua result crosses the scalar ABI as
null, bool, int, double, or copied string bytes. The adapter returns a
`NativeLuaHandle` for tables, functions, userdata and threads. A handle roots
the Lua object until `release()` or session close. Pass a live handle back
through `setGlobal` or a host callback to preserve object identity.
Callback arguments are Dart `Value` objects. Complex arguments contain handles
with the same release rules. The low-level session retains its scalar default.

`lua.expose` accepts Dart functions returning immediate values or futures. Lua errors raised by Dart
callbacks propagate through `pcall` and `xpcall`. Use `lua.call(name, args)` to
call a named Lua function with scalars or handles. Register virtual module sources using
`lua.fileManager.registerVirtualFile`; the native package searcher consults
the same manager for each candidate on `package.path`.
Facade operations requiring the Dart environment throw `UnsupportedError`.

## Runtime layout

```text
src/
  frontend/parser.zig       Lexer, parser, and syntax tree
  source/
    runtime.zig             Source interpreter, AOT ABI, and session bridge
    stdlib/                 Source-engine libraries
  bytecode/
    vm.zig                  Chunk reader, validation, and bytecode execution
    compiler.zig            Initial bounded source-to-bytecode lowering
    environment.zig         Bytecode globals, modules, and object ownership
    frame.zig               Calls and captured locals
    table.zig               Typed bytecode tables
    stdlib/                 Bytecode-engine libraries
  shared/                   Patterns, numeric parsing/formatting, common rules
  lualike_rt.zig             Native/AOT build entry point
  native.zig                Dart native-asset entry point
  api.zig                   Public scalar session ABI
  bytecode_tests.zig        Standalone bytecode test entry point
  parser_tests.zig          Standalone frontend test entry point
```

Each engine owns its library implementations and value representation.
`Library(Core)` binds a library to its own engine at compile time, not through
a runtime interface or conversion into the other engine's values. Shared
utilities have no dependency on either execution engine. The existing session
bridge remains in `source/runtime.zig` and explicitly selects source execution
or the bytecode VM; neither path silently falls back to the other.
The frontend is shared with the initial bytecode compiler. General source
compilation is still incomplete. `string.dump` serializes Lua closures in
Lua 5.5 chunk format, with optional stripping of debug information.

## Contributor guide to the Zig sources

The native runtime has two execution engines. They share parsing utilities and
small language helpers, but they do not share value layouts or heap ownership:

```text
source engine
  frontend/parser.zig
    -> source/runtime.zig
    -> source/stdlib/*

bytecode engine
  frontend/parser.zig
    -> bytecode/compiler.zig
    -> bytecode/prototype.zig
    -> bytecode/reader.zig
    -> bytecode/vm.zig
    -> bytecode/stdlib/*
```

### Entry points and boundaries

| File | Responsibility |
| --- | --- |
| `lualike_rt.zig` | Native/AOT build root. It imports the source session so the exported runtime is linked. |
| `native.zig` | Native-assets build root. It imports the ABI surface used by generated Dart bindings. |
| `api.zig` | Stable scalar FFI exports. It forwards calls to the session implementation and does not own VM state. |
| `bytecode.zig` | Public Zig embedding module exposing the bytecode VM, compiler, and host-service types. |
| `source/runtime.zig` | Source parser/session bridge and source-engine lifecycle. |
| `frontend/parser.zig` | Lexer, recursive-descent parser, and arena-backed source AST. |
| `frontend/goto.zig` | Lexical validation and target resolution for labels and `goto`. |
| `frontend/readonly.zig` | Compile-time checks for readonly locals and named varargs. |

### Bytecode execution path

`bytecode/reader.zig` reads and validates a binary chunk into prototypes.
`bytecode/validation.zig` checks offsets, registers, constants, and resource
limits before execution. `bytecode/vm.zig` owns instruction dispatch, calls,
returns, threads, and suspension. `bytecode/environment.zig` owns globals,
modules, heap objects, host services, and GC coordination.

The supporting modules have intentionally narrow responsibilities:

| Area | Files | Ownership rule |
| --- | --- | --- |
| Function code | `prototype.zig`, `closure.zig`, `dump.zig` | Prototypes remain alive while an executing frame or closure can reach them. |
| Calls | `frame.zig`, `frame_pool.zig`, `call_results.zig`, `call_prototype.zig` | A reused frame must release all references to the previous call first. |
| Values | `scalar.zig`, `registers.zig`, `strings.zig`, `table.zig`, `userdata.zig` | Borrowed values may not outlive the operation; escaping values are retained by the environment or a handle. |
| Memory | `heap.zig`, `collector.zig`, `native_roots.zig` | The tracked heap is an allocator/accounting layer; collection is performed by the environment. |
| Host calls | `host_services.zig`, `host_continuation.zig`, `native_binding.zig` | Callbacks use explicit capabilities, borrowed buffers, and session-owned continuation state. |
| Libraries | `libraries.zig`, `bytecode/stdlib/*` | Bytecode libraries are specialized to bytecode values and must not construct source-engine values. |

### Allocation and failure invariants

The runtime deliberately tests allocation failures with Tripwire and the
tracked heap. When adding or changing an allocation:

1. Identify the allocator that owns the resulting memory.
2. Add `errdefer` cleanup before the first ownership transfer.
3. Do not publish a partially initialized object to the VM, GC, frame, or
   handle table.
4. If an `ArrayList` or map buffer is transferred, document the transfer and
   use the matching deinitializer.
5. Preserve the failure point when it protects a specific cleanup path.
6. Ensure cancellation, callback failure, and session close release the same
   roots as the successful path.

`testing/tripwire.zig` provides named, test-only failure injection. A Tripwire
point should identify a meaningful ownership boundary, such as reserving call
results, opening a file, growing a frame, or publishing a module. It should
not be used to hide a missing cleanup path.

### Suspension and host callbacks

The VM may leave the calling stack while Dart or another embedder performs a
host operation. `host_continuation.zig` owns the alternate execution stack;
`host_services.zig` describes capabilities; `native_binding.zig` translates
values; and `native_roots.zig` keeps values alive across the wait.

The required sequence is:

```text
enter host call
  -> retain arguments and result destination
  -> suspend the current thread
  -> invoke the embedder callback
  -> resume the same thread
  -> release temporary roots
```

The operation must not restart after resumption, return a placeholder value, or
retain a borrowed callback buffer. Closing a session cancels pending work and
invalidates borrowed session pointers.

### Standard-library organization

`source/stdlib` contains callbacks specialized for the source engine's C-like
state and value representation. `bytecode/stdlib` contains callbacks
specialized for the register VM. `shared` contains only representation-neutral
rules such as Lua patterns, UTF-8, number formatting, process-environment
lookup, and cryptographic primitives.

When adding a library function, first decide which engine owns the value being
read or created. Do not move an engine-specific helper into `shared` merely to
reuse an implementation.

### Testing layout

| Test root | Scope |
| --- | --- |
| `parser_tests.zig` | Frontend/parser behavior without either execution engine. |
| `bytecode_tests.zig` | Bytecode VM and compiler test imports. |
| `bytecode/*_tests.zig` | Focused VM, collector, standard-library, and suite coverage. |
| `test_root.zig` | Production runtime plus test-only allocator controls. |
| `test_runner.zig` | C-header and source-session compatibility tests. |
| `zig_embedding_test.zig` | Public standalone Zig embedding API with injected services. |

Use the narrowest test root while developing a change, then run the package's
full documented test commands before landing it. Allocation-failure tests
should be run with the same tracked heap used by production environments.

## Host integration and browser direction

Pass a `ZigLuaRuntime` to the Dart `LuaLike` facade to run bytecode in a
persistent native session. The adapter also compiles supported Lua source to
bytecode. It validates the requested engine mode and owns its globals,
retained handles and host callbacks.

The adapter uses `FileManager` for module and chunk reads. Use
`setFileSystemBackend(backend, interpreter: runtime)` to route the default
file manager, `os.remove` and `os.rename` to a runtime-specific filesystem.
Removal requests are nonrecursive. The runtime constructor
accepts a `FileSystemProvider` for Lua file handles, Dart `IODevice` instances
for stdin, stdout and stderr, and a clock for `os.time()`. A registered Dart function can return a value immediately or
return a `Future`. On supported native targets the VM suspends its execution
stack while awaiting a provider or function, then resumes the original Lua
call with the reply. A failed future raises a Lua error. Closing the session
cancels a pending execution and discards late replies.

On x86-64, AArch64 and RISC-V64 Unix targets, the VM suspends on a separate
stack on the calling thread. On Windows, a fiber retains the VM stack while
the calling thread returns to the embedder between requests. Both implementations
invoke embedder callbacks on the thread driving the session. The browser/Wasm
backend and adaptation of process operations remain open. Standalone native execution uses the native filesystem and stream implementations.

The portable bytecode Wasm root is built separately:

```sh
zig build wasm -Dllvm=true
```

This emits `zig-out/bin/lualike_rt_wasm.wasm` from `src/wasm.zig`. It excludes
the source engine and native libc/platform providers. The Wasm ABI currently
supports persistent source/chunk execution, browser output, and an in-memory
filesystem. Dart Web session loading is provided by `lib/web.dart`; native
filesystem and process providers remain excluded from the browser target.

Zig applications can import the `lualike_bytecode` module from the
`lualike_rt` build dependency. It exposes the register VM, compiler and host
service types. Run `zig build test-embedding -Dllvm=true` to exercise that
public module from a standalone Zig test with an injected clock and persistent
globals. This build uses the target libc and runs independently of Dart and FFI.

## Toolchain

The Dart adapter supplies Unicode casing through Dart strings. The standalone
VM uses generated Unicode 17 case tables and Zig AES-CBC with PKCS7 padding.
Regenerating the Unicode tables uses ICU 78.3 and
`tool/generate_case_data.py`. Building the runtime requires neither ICU nor
OpenSSL. Byte-oriented extension results are 1-based Lua tables of
integers; byte-oriented inputs also accept Lua byte strings.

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

The bytecode entry point supports scalar moves/loads (including `LOADKX`),
arithmetic (`ADD`, `SUB`, `MUL`, `MOD`, `POW`, `DIV`, `IDIV` and supported
immediate/constant forms), boolean tests and scalar comparisons, branches,
integer/float numeric `for` loops, raw table constructors/access, Lua closures,
calls/tail calls, ordinary and named varargs, and fixed/open multiple returns.
Global reads and writes through the main `_ENV`
upvalue use a per-session environment that can also retain tables.
Bytecode globals persist between bytecode calls but are separate from the source
interpreter's globals. The initial bytecode base library provides `assert`,
`type`, `select`, `error`, `pcall`, `print`, `tonumber`, `tostring`, `next`,
`pairs`, `ipairs`, `rawget`, `rawset`, `rawlen`, `rawequal`, `getmetatable`, `setmetatable`, `require`,
and bounded `load`, plus `_G` and
`_VERSION`. Native calls use typed values
directly, preserving exact integers and table/function identity. These functions
share value-only rules with the existing native source-engine adapters; protected
call boundaries are managed by the VM. Type-name spelling has one shared mapping
for both value representations and the legacy type-query ABI.

Bytecode also supports numeric `BNOT`, `BAND`, `BOR`, `BXOR`, their constant
forms, register-based `SHL`/`SHR`, and immediate `SHLI`/`SHRI`. Bitwise operators
dispatch metamethods when numeric conversion fails, respecting left-before-right
lookup and original operand order. Arithmetic, unary minus, length, comparison,
concatenation, and calls also dispatch their corresponding metamethods.
`__index` and `__newindex` support functions and bounded table/delegation chains.
`__call` preserves all requested results; `__tostring` is shared by `tostring`,
printing, and `%s` formatting. Raw operations bypass dispatch. Concatenation
preserves right-to-left metamethod order and joins primitive runs in one pass.
Printing and numeric concatenation share Zig-native number
formatting. `print` uses the session output callback, or the existing native
runtime's stderr sink when no callback is installed, and returns no values.

### Pinned Zig suite tests

From `pkgs/lualike_rt`, run:

```sh
zig test src/bytecode_tests.zig -lc -fllvm -flld --test-filter 'suite api.lua bytecode'
```

The test reads the hardcoded `test/fixtures/checked_in_api.luac` path, checks
the original `api.lua` source hash, and asserts the exact skip notice. This
passes the file's `T == nil` path; it does **not** exercise the private C API
tests. Ordinary reruns invoke only Zig. To regenerate the fixture after a
compiler change, use `dart run tool/compile_api_fixture.dart` with Zig 0.16.0
on `PATH`. The Lua source is not modified.

`math.lua` now runs through its final `OK` in the pinned Zig test:

```sh
zig test src/bytecode_tests.zig -lc -fllvm -flld --test-filter 'suite math.lua bytecode'
```

Its fixture is generated with upstream Lua 5.5 `luac`, not the Dart compiler
(direct compilation currently encounters a constant-folding recursion failure).
From the repository root, regenerate it with:

```sh
pkgs/lualike/.tmp/lualike_luac55_cache_linux/luac55 \
  -o pkgs/lualike_rt/test/fixtures/checked_in_math.luac \
  pkgs/lualike/luascripts/test/math.lua
```

The Zig test checks the unmodified source hash, uses the runner's existing
`_soft=true`/`_port=true` settings, and requires the final `OK` output. This
includes native compilation through `load`, protected arithmetic errors,
function replacements in `gsub`, random-number checks, and binary float
round-trips. It is not a pass of the entire Lua suite or every math-test mode.
The typed standard libraries remain partial implementations. String iteration
supports position captures in `find`, `gsub`, and `gmatch`, but this is not a
full string-library conformance claim.
`require` resolves `package.loaded` and executes `package.preload` loaders as
bytecode callbacks. Its Lua file searcher uses `package.path` and the session’s
file manager. Loading native shared-library modules remains unsupported.

`bitwise.lua` also reaches its final `OK`:

```sh
zig test src/bytecode_tests.zig -lc -fllvm -flld --test-filter 'suite bitwise.lua bytecode'
```

The test pins both `bitwise.lua` and its unchanged `bwcoercion.lua` dependency.
It registers the dependency's compiled closure in `package.preload`; requiring
it executes the real Lua helper to install string bitwise metamethods.
Numeric strings are not special-cased in bitwise operators.
From the repository root, regenerate these upstream Lua 5.5 fixtures with:

```sh
for name in bitwise bwcoercion; do
  pkgs/lualike/.tmp/lualike_luac55_cache_linux/luac55 \
    -o "pkgs/lualike_rt/test/fixtures/checked_in_$name.luac" \
    "pkgs/lualike/luascripts/test/$name.lua"
done
```

`tpack.lua` runs to its final `OK` as well:

```sh
zig test src/bytecode_tests.zig -lc -fllvm -flld --test-filter 'suite tpack.lua bytecode'
```

It uses the unchanged source and an upstream-generated fixture. Regenerate it
from the repository root with:

```sh
pkgs/lualike/.tmp/lualike_luac55_cache_linux/luac55 \
  -o pkgs/lualike_rt/test/fixtures/checked_in_tpack.luac \
  pkgs/lualike/luascripts/test/tpack.lua
```

Packing and unpacking share the parser in `shared/binary_format.zig`. Supported
fields include native scalar sizes, signed/unsigned integers of 1–16 bytes,
floats, fixed/prefixed/zero-terminated strings, byte-order controls, padding,
and alignment directives. Wide integers validate sign/zero extension instead
of truncating values that do not fit a Lua integer.
`packsize` computes sizes without allocating and is bounded by the target's
`size_t`/Lua integer range. Actual packed strings remain limited to 16 MiB;
large theoretical sizes do not bypass the allocation limit.

`utf8.lua` runs through its final lowercase `ok`:

```sh
zig test src/bytecode_tests.zig -lc -fllvm -flld --test-filter 'suite utf8.lua bytecode'
```

Regenerate its upstream Lua 5.5 fixture from the repository root with:

```sh
pkgs/lualike/.tmp/lualike_luac55_cache_linux/luac55 \
  -o pkgs/lualike_rt/test/fixtures/checked_in_utf8.luac \
  pkgs/lualike/luascripts/test/utf8.lua
```

The bytecode UTF-8 library provides `char`, `len`, `codepoint`, `offset`,
`codes`, and `charpattern`. Strict decoding accepts Unicode scalar values;
lax decoding also accepts Lua's historical 5–6-byte sequences and surrogates.
Both reject malformed and overlong encodings. `offset` reports Lua 5.5's
start/end byte positions and handles truncated sequences without treating
offset calculation as validation.
Encoding is shared with the frontend's short-string escape decoding, including
`\u{...}`. Long strings remain literal. `string.gmatch` stores its iterator
state in ordinary bytecode closures, including across session executions.
The bytecode `table` module provides `create`, `concat`, `pack`, `unpack`,
`insert`, `remove`, `move`, and `sort`. Sequence operations use VM length/index/
store dispatch where required. Receivers currently must be tables; general
userdata-backed table proxies are not implemented.

`pm.lua` reaches its final `OK` with the standard `_soft=true` setting:

```sh
zig test src/bytecode_tests.zig -lc -fllvm -flld --test-filter 'suite pm.lua bytecode'
```

Regenerate the unchanged source's upstream fixture from the repository root:

```sh
pkgs/lualike/.tmp/lualike_luac55_cache_linux/luac55 \
  -o pkgs/lualike_rt/test/fixtures/checked_in_pm.luac \
  pkgs/lualike/luascripts/test/pm.lua
```

The bytecode pattern APIs distinguish a failed match from malformed patterns,
invalid captures, and excessive recursive backtracking. Unchanged `gsub`
results reuse the original byte storage; applied replacements produce a result
even if the bytes compare equal. `%p` exposes current storage addresses;
runtime values now preserve that identity through reads, stores, and captures.

`vararg.lua` reaches its final `OK`, including its allocation-free named-vararg
read check, without changing its source or adding skip conditions:

```sh
zig test src/bytecode_tests.zig -lc -fllvm -flld --test-filter 'suite vararg.lua bytecode'
```

The fixture is generated with upstream Lua 5.5, not by the partial native source
compiler. Regenerate it from the repository root with:

```sh
pkgs/lualike/.tmp/lualike_luac55_cache_linux/luac55 \
  -o pkgs/lualike_rt/test/fixtures/checked_in_vararg.luac \
  pkgs/lualike/luascripts/test/vararg.lua
```

`GETVARG` reads hidden arguments directly, including numeric keys and `"n"`,
without materializing a table. Prototypes that require a named-vararg table
create one at entry; subsequent `...` expansions honor its contents and mutable
integer `n`. Captured tables survive their call frames. `ERRNNIL` implements
the runtime check for redefined globals, and validation rejects branches back
into the vararg prologue.

`constructs.lua` reaches its final `OK` with the suite's `_soft=true` setting:

```sh
zig test src/bytecode_tests.zig -lc -fllvm -flld --test-filter 'suite constructs.lua bytecode'
```

The unchanged, hash-checked source exercises dynamically compiled operators and
functions, constructors with more than 256 constants, short-circuit expression
combinations, const diagnostics, and call-name lookup. `_soft` reduces the
combination depth from four to three; no new skips are added. Regenerate the
upstream fixture from the repository root with:

```sh
pkgs/lualike/.tmp/lualike_luac55_cache_linux/luac55 \
  -o pkgs/lualike_rt/test/fixtures/checked_in_constructs.luac \
  pkgs/lualike/luascripts/test/constructs.lua
```

`closure.lua` runs through its final `OK`, including its weak-reference loop
that waits for automatic garbage collection:

```sh
zig test src/bytecode_tests.zig -lc -fllvm -flld --test-filter 'suite closure.lua bytecode'
```

The source is unchanged and hash-checked, with no added skips or interpreter
fallback. Regenerate the upstream Lua 5.5 fixture from the repository root:

```sh
pkgs/lualike/.tmp/lualike_luac55_cache_linux/luac55 \
  -o pkgs/lualike_rt/test/fixtures/checked_in_closure.luac \
  pkgs/lualike/luascripts/test/closure.lua
```

`events.lua` reaches its final `OK` and its explicit `return 12`:

```sh
zig test src/bytecode_tests.zig -lc -fllvm -flld --test-filter 'suite events.lua bytecode'
```

The unchanged, hash-checked file exercises dispatch precedence, operand types,
delegation, protected metatables, primitive metatables, and collection during
metamethod calls. Its existing `T == nil` branch skips the private C API userdata
tests; that skipped block is not a conformance claim. Regenerate the fixture:

```sh
pkgs/lualike/.tmp/lualike_luac55_cache_linux/luac55 \
  -o pkgs/lualike_rt/test/fixtures/checked_in_events.luac \
  pkgs/lualike/luascripts/test/events.lua
```

The initial bytecode `io` module exposes `io.stdin` as actual file userdata
wrapping the host's borrowed standard-input handle, plus `io.type`. Identity and
metatables participate in normal userdata dispatch and collection. Collection
and session teardown free only the wrapper; they never close borrowed stdin.
File opening, reading, writing, and closing APIs are not implemented.

`sort.lua` reaches its final `OK` with the existing `_soft=true` setting
(5,000 elements in the large sort cases):

```sh
zig test src/bytecode_tests.zig -lc -fllvm -flld --test-filter 'suite sort.lua bytecode'
```

The unchanged, hash-checked file covers real preallocation, sequence boundaries,
overlapping moves, malformed ordering functions, and comparator callbacks that
compile source and collect garbage. No added skips or fallback are used. The
private `T.querytab` storage-layout probes are unavailable; the allocation-count
and sequence checks still execute. Regenerate the upstream fixture:

```sh
pkgs/lualike/.tmp/lualike_luac55_cache_linux/luac55 \
  -o pkgs/lualike_rt/test/fixtures/checked_in_sort.luac \
  pkgs/lualike/luascripts/test/sort.lua
```

`table.create` reserves actual backing capacity without populating entries.
Both hints reserve space in the current hash-based storage; this does not claim
an upstream-compatible array/hash layout. Entry credits prevent subsequent
inserts from charging the reservation twice. Sorting is in-place median-of-three
quicksort, recursing only into the smaller partition. Comparisons, moves, and
shifts charge the VM's work budget. Native operations root held values across
callbacks, including pivots and removed results.

### Native-only T test harness

`src/testing/allocator.zig` provides an opt-in Zig test harness over a
`bytecode.Heap`. Its `alloccount` sets a limit on size-changing allocator
operations against that heap: allocations, resizes, and remaps consume one
permit; frees and same-size resizes/remaps do not. A zero limit fails the next
size change, and `null` disables the limit. This mirrors Lua 5.5.1
`ltests.c`'s `alloccount` allowance semantics, but applies only to this runtime's
tracked heap (not caller-owned input, scratch arenas, or unrelated backing
allocator activity). The failure checks are compiled out of production builds.
`installLua(Core, environment)` explicitly exposes the partial `T` module in
dedicated Zig test environments; production sessions never install it.

`querytab` deliberately returns `IncompatibleTableRepresentation`: this
runtime's tables are hash maps, not Lua's private array/hash storage. `newuserdata`
and `testC` are not provided: they require native userdata construction and the
upstream Lua C stack/API, respectively. No partial `T` object is registered in
full-suite pin sessions. Lua `T.alloccount()` resets the control; a nonnegative
integer arms it. The checked-in Lua suite and installed Lua 5.5 oracle remain
unchanged; upstream 5.5.1 `ltests` expectations must not be conflated with that
oracle's exact revision.

`os.clock()` reads Zig’s process CPU clock and reports
`UnsupportedProcessCpuClock` when the target lacks that clock.
`os.time()` and `os.date()` read the injected wall clock, or Zig’s realtime
clock in a standalone session.

`strings.lua` reaches its final `OK` with the existing `_soft=true` and
`_port=true` settings. The unchanged source is hash-checked, and its upstream
fixture also runs through the native session ABI:

```sh
zig test src/bytecode_tests.zig -lc -fllvm -flld --test-filter 'suite strings.lua bytecode'
```

Regenerate from the repository root:

```sh
pkgs/lualike/.tmp/lualike_luac55_cache_linux/luac55 \
  -o pkgs/lualike_rt/test/fixtures/checked_in_strings.luac \
  pkgs/lualike/luascripts/test/strings.lua
```

Formatting validates Lua conversion specifications before using bounded libc
numeric formatting. `%q` supports strings, integers, floats, booleans, and nil,
including exact integer boundaries and non-finite numeric literals. Plain `%s`
preserves embedded zeros; modified `%s` rejects them. Locale-dependent tests
remain excluded by `_port`; private `T` tests remain unavailable.

Strings use immutable session-owned storage: short strings (up to 40 bytes)
are interned by content, and separately constructed long strings have distinct
storage. Table/global/capture reads preserve identity. The store has a 64 MiB
logical byte-and-metadata budget and is released at session close, not by GC.
Failed code admission rolls back unpublished literals. Native-call temporary
buffers are released after result promotion, including caught failure paths.

The `coroutine` module provides real thread identities, `running`, `create`,
`status`, `resume`, `yield`, and `wrap`. Threads retain their frame/scratch state
and pending call destination across suspension. Resumed arguments become the
yield call's results, including nil holes and protected-call prefixes. Open
captures keep their suspended owning thread alive. Main/current/resumer
identities are tracked during nested execution. `isyieldable` reports suspended
and directly running VM threads; `close` unwinds suspended frames and runs
to-be-closed handlers, preserving close errors. Closing from inside a closer and
yielding across synchronous native callbacks remain unsupported.

The full upstream `coroutine.lua` pin is not yet enabled. Its remaining
sections require continuation-safe yields through native callbacks, hook
execution, extended debug stack metadata, and complete close-from-inside
control transfer. Focused lifecycle tests cover the implemented state,
yieldability, suspended close, and error-preservation paths without claiming
full coroutine conformance.

`nextvar.lua` reaches final `OK` using unchanged, hash-checked source:

```sh
zig test src/bytecode_tests.zig -lc -fllvm -flld --test-filter 'suite nextvar.lua bytecode'
```

The pin exercises suspended traversal across collection, yielding inside
`__pairs`, and generic-for closing values. `pairs` delegates to `__pairs` on
the VM's ordinary call path; `ipairs` uses index dispatch. Bytecode `TBC` and
`CLOSE` run closing methods in reverse order on normal exit and error unwinding,
preserving replacement error objects. Yielding inside closing methods is not
supported. Sparse table length probing falls back to a cardinality-bounded border
instead of selecting enormous borders from exponential sparse keys.

Regenerate the fixture from the repository root:

```sh
pkgs/lualike/.tmp/lualike_luac55_cache_linux/luac55 \
  -o pkgs/lualike_rt/test/fixtures/checked_in_nextvar.luac \
  pkgs/lualike/luascripts/test/nextvar.lua
```

The existing private `T` blocks remain excluded in this pin: allocator-count
controls alone do not establish Lua array/hash layout or general userdata
conformance.

`goto.lua` reaches final `OK` using unchanged, hash-checked source and an
upstream-compiled fixture:

```sh
zig test src/bytecode_tests.zig -lc -fllvm -flld --test-filter 'suite goto.lua bytecode'
```

Its `load` snippets compile natively. Label resolution uses lexical declaration
identities, rejects entry into local/global-declaration scopes, and handles
end-of-block labels separately from repeat-until conditions. Legal jumps close
the locals they leave. Native source supports multiple local initializers,
`<close>` locals, and global declarations with wildcard/const policies,
shadowing, nil-fill/multiple-result adjustment, and runtime redefinition checks.
`global` remains a contextual word in production parsing. Returned calls are
not tail-call optimized while closing locals remain active.

Regenerate from the repository root:

```sh
pkgs/lualike/.tmp/lualike_luac55_cache_linux/luac55 \
  -o pkgs/lualike_rt/test/fixtures/checked_in_goto.luac \
  pkgs/lualike/luascripts/test/goto.lua
```

This does not establish native compilation of the entire source file: general
outer-local captures, named function declarations, and generic-for lowering
remain outside the source compiler's current subset.

### Strings milestone checkpoint

The broader checks passed: 2,019 Dart-package tests (3 existing skips), plus
30/30 checked-in suite files under each Dart engine using the runner's defaults
(`dart run tool/test.dart --all-engines`). These are separate from native pins.

`tool/benchmark_bytecode.dart` compares the same upstream-generated bytecode in
the Dart bytecode VM and native session. Compile `tool/benchmark_setup.lua` into
`setup.luac`, plus call chunks containing `return bench_arithmetic()`,
`return bench_strings()`, and `return bench_sort()`, named `arithmetic.luac`,
`strings.luac`, and `sort.luac`. Then run:

```sh
dart run tool/benchmark_bytecode.dart DIRECTORY arithmetic strings sort
```

One local Linux checkpoint using this Dart JIT harness, three warmups, and
median-of-five measurements produced:

| Workload | Dart bytecode | Native bytecode |
| --- | ---: | ---: |
| 100,000 arithmetic iterations | 75.784 ms | 5.673 ms |
| 3,000 formatted strings | 136.272 ms | 8.328 ms |
| 2,000 values, Lua sort comparator | 6,168.116 ms | 183.102 ms |

Results matched in both engines. Setup/compilation are excluded; native timings
include FFI and decoding the small call chunk, whereas Dart uses a preloaded
call chunk. These are illustrative local measurements, not an AOT comparison
or a general speed guarantee.

A separate existing optimized-Dart-emitter issue remains reproducible: this
source returns `6` upstream, but its optimized Dart-emitted chunk errors on the
missing element even when upstream Lua executes it:

```lua
local t = {}
for i = 1, 6 do t[i] = {n = 7 - i} end
setmetatable(t, {__index = function() error("missing initialized element") end})
return t[1].n
```

It was not changed in this native milestone. Native lifecycle regressions
construct the affected test objects at runtime instead.

`load` accepts source or binary strings, enforces text/binary mode, and binds
the supplied environment to the first upvalue. Text compilation currently
supports empty chunks and return expressions (literals, locals, globals,
indexing, table constructors, unary operations, arithmetic, comparisons,
concatenation, bitwise operators, short-circuit `and`/`or`, varargs, and calls),
local/global declarations, `<close>` locals, single-target assignments,
labels/gotos, `if`/`elseif`/`else`,
numeric `for`, `while`, `repeat`, scoped `do` blocks, `break`, and call statements.
Function expressions support parameters, locals, anonymous varargs and inherited
global `_ENV` access. General outer-local captures (including a local `_ENV`),
named-vararg function expressions, and named function declarations are not yet
lowered; unsupported captures fail explicitly rather than becoming global reads.
Trailing calls and varargs expand in returns, argument lists, and constructors;
parentheses force one result, and eligible return calls use `TAILCALL`.
Indexed assignment expressions preserve their evaluated receivers and keys.
Bare global stores use the current `_ENV` after RHS evaluation, and global
initialization reads it again after a potentially effectful existing-value check.
Lexical checks diagnose const writes with source lines, including captured
named-vararg and `<close>` bindings. Parser errors report expected tokens and
unknown attributes. Method calls and other unsupported statements return
`nil, error`; there is no AST execution fallback.
Source lowering has a 4096-token limit, bounded parser nesting (128 levels per
recursive path), a 64-level expression-lowering limit, and the VM's 255-register
limit. Temporary and disjoint lexical scopes reuse registers; constant indices
are not restricted to an 8-bit field. Loaded prototypes
are retained under the session's code-memory budget. Reader-function inputs
and full chunk-name/source-location diagnostics are not implemented.

The bytecode `debug` module currently supports `getinfo(level_or_function, "n")`
for call-site names and `namewhat`. Imported local/upvalue metadata and native
compiler local lifetimes are retained; names are resolved on demand, not on every
call. A Lua frame called by C has no Lua call-site name. Traversal across
unrepresented protected/native-callback frames fails explicitly.
`debug.upvalueid` returns a non-owning light-userdata cell identity;
`debug.upvaluejoin` redirects a Lua closure's selected upvalue to the other
closure's actual cell. Identities are not numbers and do not keep cells alive.
`debug.setmetatable` bypasses `__metatable` protection and supports table/userdata
metatables and shared primitive-type metatables. Primitive metatables remain
rooted across executions until replaced or removed.
The Dart scalar-result API does not expose light userdata. Lua code can
inspect hooks, walk a traceback, access active locals and upvalues, and
inspect the registry. `debug.memtree()` reports native allocation sites
recorded while `debug.memtrace(true)` was enabled.

The random generator is per-session xoshiro256**, with Lua-compatible explicit
seeding and unbiased integer intervals. Without host entropy, the initial state
is deterministic and no-argument `randomseed()` derives a new seed pair from
the current generator. It does not provide cryptographic randomness.

The loader validates the Lua 5.5 header, prototype sections, operand bounds,
and branch destinations, including rejecting jumps into companion/data words.
Register reads are checked at execution time, so skipped definitions do not
silently initialize values. Unsupported instructions fail explicitly.
`executeBytecode()` preserves signed 64-bit
integer constants and returns them as Dart `int`; floating-point results remain
`double`. Integer addition, subtraction, and multiplication wrap at 64 bits,
while mixed arithmetic uses Lua's floating-point conversion rules. Source
execution through `execute()` still uses `double` numbers.
Boolean, nil, and copied byte-string results are also supported.
Table keys preserve their types and identity: `1` and `1.0` address the same
entry, but `"1"`, `true`, table objects, and functions remain distinct keys. Nil removes
an entry; nil and NaN are rejected as write keys. `LEN` returns a Lua border,
not a count of entries in a sparse table. `SELF` preserves the receiver for
method calls.

Tables, threads, userdata wrappers, closures, and capture cells use non-incremental mark/sweep collection.
Tracing is iterative, follows prototype constants and captures, and handles weak
keys/values plus ephemeron chains. Roots include globals/module registries,
active frames and transient buffers across nested native callbacks, and explicit
host roots. Weak-edge removal is preflighted before graph mutation; allocation
failure during tracing leaves objects and edges intact.

Automatic collection runs between instructions in response to tracked allocation
pressure. `collectgarbage()` and `collectgarbage("collect")` request a collection
and return zero. Register snapshots are conservative: unused temporary values can
remain reachable until overwritten or their frame exits. Removed keys retain
iteration-cursor storage until a new key is inserted or the table is collected,
so `next` can continue after a field is deleted, including weak-entry removal.
Loaded code arenas and owned strings remain retained until session close.
Execution scratch lives until execution ends; native-call scratch has a shorter
call-scoped lifetime and is released after promoting results. Storage budgets
still apply. Finalizers are not implemented: attaching a metatable with `__gc`
fails explicitly instead of silently dropping the finalizer.

Zig embedders must put host-held object values in the borrowed
`Environment.external_roots` slice while those values must survive later
collections. String results from `execute`, `executeWithEnvironment`, and
`executePrepared` are owned copies in the supplied allocator; free them with
that allocator or use an arena. The Dart wrapper handles result ownership.

VM frames are pooled during an execution. Tail calls reuse the VM stack; non-tail calls
have a 1,024-frame limit. Each frame or standalone argument/result buffer is
limited to 16,384 slots; a frame's available output space depends on the result's
destination register. Fixed-arity calls discard unrequested results before
building protected-call prefixes, and delivery failures remain protected.
Captured locals share cells that close on block exit, return, tail call, or error.
`pcall` preserves all success results and original error objects (including nil,
tables, functions, and byte strings), and closes only frames inside the protected
boundary. Nested protected wrappers and tail calls do not recurse through the
host stack. Contiguous protected wrappers have a limit of 128. Native-library
callbacks such as `gsub`, preload loaders, and operator metamethods re-enter the VM synchronously with a separate limit
of 16 native callback levels and share the outer instruction budget.
The Dart facade returns the first Lua result, including a retained handle for
complex values. The low-level scalar entry points accept `discardResult: true`
for execution-only callers.

`collectgarbage("count")` reports live requested bytes on the bytecode environment's
tracked heap in KiB, including frame/result storage and owned code-arena slabs.
Input buffers, execution scratch, and the backing allocator's internal
bookkeeping, are excluded. Allocation, resizing, remapping, and freeing update
the count; transferring a tracked code arena does not count its slabs again.
Incremental/generational collection and other control modes (`step`, `stop`,
`restart`, etc.) are not implemented and fail explicitly with
`UnsupportedGarbageCollectionMode`. This is not full Lua garbage-collector
conformance; in particular, strings and code are not individually traced.

Full `load` compilation, finalization, complete coroutine closing, and yielding across synchronous native
callbacks remain unsupported. To-be-closed variables execute through both
native source lowering and upstream-compiled `TBC` instructions.
Numeric `for` accepts
numeric operands, not numeric-string coercions yet. String comparisons use byte
ordering (the default C locale), not locale-aware collation.
Error objects are preserved, but debug stack traces and source-location prefixes
for `error`'s level argument are not implemented yet.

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
zig test src/parser_tests.zig -fllvm -flld -lc \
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

### Native bytecode mode

From `pkgs/lualike`, use `dart run tool/test.dart --native-bytecode` to
compile each selected source file to Lua 5.5 bytecode and execute it in Zig.
Selection, `_soft`/`_port` defaults, subprocess timeouts, and reporting reuse
the existing runner. `--native-rt` continues to run the source interpreter.
The bytecode mode never falls back to source execution. Temporary chunks are
removed even when compilation, process startup, or execution fails.

This mode is a bring-up path, not a conformance pass. The normal `_soft` and
`_port` assignments now work; simple arithmetic, branches and numeric loops can
run through `--native-bytecode --exec`. Missing standard-library calls and other
VM features still fail explicitly. Fixed-count and open-result `SETLIST`
constructors are supported.
Compiler failures are reported per test and
do not abort the remaining selected files. The subprocess timeout covers native
execution, not the in-process Dart compilation stage.

## Known runtime limitations

- Parsing support is ahead of execution: global declarations, declaration
  attributes, goto/labels, named varargs, and explicit multi-expression iterator
  clauses retain their AST information but currently report unsupported execution.
- Source-interpreter numbers use `f64`; integer precision and behavior differ
  from upstream Lua. The bytecode VM preserves distinct `i64` and `f64` values.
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

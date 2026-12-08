import 'dart:async';
import 'dart:typed_data';

import 'package:lualike/src/ast.dart';
import 'package:lualike/src/call_stack.dart';
import 'package:lualike/src/coroutine.dart';
import 'package:lualike/src/config.dart';
import 'package:lualike/src/lua_string.dart';
import 'package:lualike/src/environment.dart';
import 'package:lualike/src/file_manager.dart';
import 'package:lualike/src/gc/generational_gc.dart';
import 'package:lualike/src/stdlib/library.dart';
import 'package:lualike/src/stack.dart';
import 'package:lualike/src/value.dart';

/// Produces a stable cache key for Lua strings based on their raw byte
/// sequence. This avoids collisions between textual keys such as the string
/// `"100"` and a one-byte string whose byte value is `100` (`"d"`).
String luaStringCacheKey(List<int> bytes) {
  return luaStringCacheKeyFromRawString(String.fromCharCodes(bytes));
}

/// Produces a Lua string cache key for a Dart string whose code units already
/// represent the intended Lua byte sequence.
String luaStringCacheKeyFromRawString(String value) => 'b:$value';

/// Produces a cache key for public Dart-string [Value] wrappers.
String dartStringCacheKey(String value) => 's:$value';

/// Result of loading a chunk through the active runtime engine.
class LuaChunkLoadResult {
  const LuaChunkLoadResult.success(this.chunk) : errorMessage = null;

  const LuaChunkLoadResult.failure(this.errorMessage) : chunk = null;

  final Value? chunk;
  final String? errorMessage;

  bool get isSuccess => chunk != null;
}

/// Request for loading source or binary chunk input through the active engine.
class LuaChunkLoadRequest {
  const LuaChunkLoadRequest({
    required this.source,
    required this.chunkName,
    this.mode = 'bt',
    this.environment,
  });

  final Value source;
  final String chunkName;
  final String mode;
  final Value? environment;
}

/// Engine-neutral callable artifact marker for compiled runtime closures.
abstract interface class LuaCallableArtifact {
  LuaFunctionDebugInfo? get debugInfo;
}

/// Function metadata that debug helpers can consume without engine-specific casts.
class LuaFunctionDebugInfo {
  const LuaFunctionDebugInfo({
    required this.source,
    required this.shortSource,
    this.what = 'Lua',
    this.lineDefined = -1,
    this.lastLineDefined = -1,
    this.nups = 0,
    this.nparams = 0,
    this.isVararg = true,
  });

  final String source;
  final String shortSource;
  final String what;
  final int lineDefined;
  final int lastLineDefined;
  final int nups;
  final int nparams;
  final bool isVararg;
}

/// A runtime that can be supplied to the LuaLike facade.
sealed class LuaRuntimeBackend {}

/// Mode selection belongs to runtimes that declare a fixed execution engine.
abstract interface class LuaModeRuntime {
  EngineMode get mode;
  void validateMode(EngineMode requested);
}

mixin FixedLuaMode implements LuaModeRuntime {
  @override
  void validateMode(EngineMode requested) {
    if (requested != mode) {
      throw ArgumentError(
        'runtime type $runtimeType does not match engineMode $requested',
      );
    }
  }
}

/// Execution without a Dart interpreter environment or garbage collector.
abstract interface class LuaExecutionRuntime
    implements LuaRuntimeBackend, LuaModeRuntime {
  Future<Object?> executeSource(
    String source, {
    required EngineMode mode,
    String? scriptPath,
  });
}

abstract interface class LuaBinaryRuntime {
  FutureOr<Object?> executeBytecode(Uint8List bytes);
}

/// A binary runtime that can resolve modules relative to a named chunk.
abstract interface class LuaNamedBinaryRuntime implements LuaBinaryRuntime {
  @override
  FutureOr<Object?> executeBytecode(Uint8List bytes, {String? scriptPath});
}

abstract interface class LuaCloseableRuntime {
  FutureOr<void> close();
}

abstract interface class LuaHostFunctionRuntime {
  void expose(String name, Function function);
}

/// Reports an embedding error using the backend's own execution context.
abstract interface class LuaErrorRuntime {
  void reportHostError(String message);
}

/// Optional support for registering Dart libraries with a backend.
abstract interface class LuaLibraryRuntime {
  void registerLibrary(Library library, {required bool initialize});
}

abstract interface class LuaInvocationRuntime {
  FutureOr<Object?> call(String name, List<Object?> args);
}

abstract interface class LuaGlobalRuntime {
  Object? getGlobal(String name);
  void setGlobal(String name, Object? value);
}

/// A backend that resolves files using the host file manager.
abstract interface class LuaFileRuntime {
  FileManager get fileManager;
}

/// Shared runtime capabilities required by stdlib, lualike IR VM, and the AST interpreter.
///
/// This interface will be implemented by both execution engines, allowing shared
/// components (stdlib, values, GC helpers) to interact without depending on a
/// concrete interpreter implementation.
abstract interface class LuaRuntime implements LuaRuntimeBackend {
  // Environment & globals
  Environment get globals;
  Environment getCurrentEnv();
  void setCurrentEnv(Environment env);

  // Execution & invocation
  Future<Object?> runAst(List<AstNode> program);
  Future<Object?> callFunction(
    Value function,
    List<Object?> args, {
    String? debugName,
    String debugNameWhat = '',
  });
  Future<Object?> evaluateAst(AstNode node);
  Future<LuaChunkLoadResult> loadChunk(LuaChunkLoadRequest request);
  Object? dumpFunction(Value function, {bool stripDebugInfo = false});
  LuaFunctionDebugInfo? debugInfoForFunction(Value function);
  Value constantStringValue(List<int> bytes);
  Value internComputedString(LuaString string);
  Value constantRawStringValue(String value);
  Value constantDartStringValue(String value);
  Value constantPrimitiveValue(Object? raw);
  Value wrapRuntimeValue(Object? raw);

  // Call stack & debugging
  CallStack get callStack;
  Stack get evalStack;
  Value get debugRegistry;
  String? get currentScriptPath;
  set currentScriptPath(String? value);

  // Coroutine lifecycle
  Coroutine? getCurrentCoroutine();
  void setCurrentCoroutine(Coroutine? coroutine);
  Coroutine getMainThread();
  void registerCoroutine(Coroutine coroutine);
  void unregisterCoroutine(Coroutine coroutine);

  // Protected calls & yieldability
  void enterProtectedCall();
  void exitProtectedCall();
  bool get isInProtectedCall;
  bool get isYieldable;
  set isYieldable(bool value);

  // Garbage collection
  GenerationalGCManager get gc;
  List<Object?> getRoots();
  bool get shouldAbandonIncrementalCycleBeforeManualCollect;
  void pushExternalGcRoots(Iterable<Object?> Function() provider);
  void popExternalGcRoots(Iterable<Object?> Function() provider);
  void runAutoGcAtSafePoint();
  bool shouldRunLoopGcAtSafePoint(int loopCounter);
  Future<void> runLoopGcAtSafePoint(int loopCounter);

  // IO / modules
  FileManager get fileManager;
  LibraryRegistry get libraryRegistry;

  /// Per-interpreter set of open (non-standard) file Value wrappers.
  /// Used as GC roots so the lualike collector does not finalize live handles.
  Set<Value> get openFiles;

  // Diagnostics
  void reportError(
    String message, {
    StackTrace? trace,
    Object? error,
    AstNode? node,
  });

  /// Convenience to load a precompiled bytecode module.
  ///
  /// The bytecode can be either Lua 5.4 binary chunks (starting with `\x1b`)
  /// or lualike IR serialized chunks.
  Future<Value> loadBytecode(List<int> bytes, {required String moduleName});

  /// Cache of compiled bytecode keyed by source path.
  ///
  /// When `require("mod")` loads a file, the compiled result is stored
  /// here so subsequent requires of the same module skip parsing and
  /// compilation.  The cache is invalidated when the source file changes
  /// (checked by stat mtime, though not all backends support this).
  Map<String, Value> get moduleBytecodeCache;
}

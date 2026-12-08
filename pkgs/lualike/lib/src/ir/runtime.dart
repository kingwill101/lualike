import 'package:lualike/src/ast.dart';
import 'package:lualike/src/builtin_function.dart';
import 'package:lualike/src/ir/bytecode_lowering.dart';
import 'package:lualike/src/ir/compiler.dart';
import 'package:lualike/src/ir/prototype.dart';
import 'package:lualike/src/ir/serialization.dart';
import 'package:lualike/src/ir/textual_formatter.dart';
import 'package:lualike/src/call_stack.dart';
import 'package:lualike/src/config.dart';
import 'package:lualike/src/coroutine.dart';
import 'package:lualike/src/environment.dart';
import 'package:lualike/src/file_manager.dart';
import 'package:lualike/src/gc/generational_gc.dart';
import 'package:lualike/src/gc/gc.dart' show LuaGcPolicy;
import 'package:lualike/src/interpreter/interpreter.dart';
import 'package:lualike/src/lua_error.dart';
import 'package:lualike/src/lua_bytecode/runtime.dart';
import 'package:lualike/src/lua_bytecode/chunk.dart';
import 'package:lualike/src/lua_bytecode/serializer.dart';
import 'package:lualike/src/lua_bytecode/vm.dart';
import 'package:lualike/src/lua_bytecode/vm_value_helpers.dart';
import 'package:lualike/src/lua_string.dart';
import 'package:lualike/src/runtime/compiled_artifact_support.dart';
import 'package:lualike/src/runtime/chunk_loading_support.dart';
import 'package:lualike/src/runtime/lua_results.dart';
import 'package:lualike/src/runtime/lua_runtime.dart';
import 'package:lualike/src/runtime/runtime_bootstrap.dart';
import 'package:lualike/src/runtime/lua_slot.dart';
import 'package:lualike/src/semantic_checker.dart';
import 'package:lualike/src/stack.dart';
import 'package:lualike/src/ir/ssa.dart';
import 'package:lualike/src/ir/ssa_type_analysis.dart';
import 'package:lualike/src/ir/llvm_lowering.dart';
import 'package:lualike/src/ir/dart_lowering.dart';
import 'package:lualike/src/stdlib/library.dart';
import 'package:lualike/src/stdlib/metatables.dart';
import 'package:lualike/src/value.dart';

/// Runtime wrapper that executes code via the lualike IR VM while satisfying
/// the [LuaRuntime] contract expected by higher-level tooling.
class LualikeIrRuntime with FixedLuaMode implements LuaRuntime {
  @override
  EngineMode get mode => EngineMode.ir;

  LualikeIrRuntime({
    FileManager? fileManager,
    LuaGcPolicy gcPolicy = LuaGcPolicy.luaCompatible,
  }) : _interpreter = Interpreter(
         fileManager: fileManager,
         initializeStandardLibraries: false,
         gcPolicy: gcPolicy,
       ) {
    _libraryRegistry = LibraryRegistry(this);
    final runtimeEnv = Environment(interpreter: this);
    _globalEnvironment = runtimeEnv;
    initializeRuntimeBootstrap(
      runtime: this,
      interpreter: _interpreter,
      environment: runtimeEnv,
    );
    _ensureEnvironmentBinding(runtimeEnv);
    _bytecodeVm = LuaBytecodeVm(this);
  }

  final Interpreter _interpreter;
  late final LuaBytecodeVm _bytecodeVm;
  late final Environment _globalEnvironment;
  late final LibraryRegistry _libraryRegistry;

  Interpreter get debugInterpreter => _interpreter;

  @override
  Environment get globals {
    final env = _globalEnvironment;
    _ensureEnvironmentBinding(env);
    return env;
  }

  @override
  Environment getCurrentEnv() {
    final env = _interpreter.getCurrentEnv();
    _ensureEnvironmentBinding(env);
    return env;
  }

  @override
  Value get debugRegistry => _interpreter.debugRegistry;

  @override
  void setCurrentEnv(Environment env) {
    _ensureEnvironmentBinding(env);
    _interpreter.setCurrentEnv(env);
  }

  @override
  Future<Object?> runAst(List<AstNode> program) async {
    final ast = Program(program);
    final semanticError = validateProgramSemantics(ast);
    if (semanticError != null) {
      throw Exception(semanticError);
    }
    final chunk = LualikeIrCompiler().compile(ast);
    _dumpDisassemblyIfEnabled(chunk);
    final cfg = LuaLikeConfig();
    if (cfg.dumpIr || cfg.emitLlvm || cfg.emitDart) {
      return null;
    }
    return _executeChunk(chunk);
  }

  @override
  Future<Object?> evaluateAst(AstNode node) {
    final returnStatement = node is ReturnStatement
        ? node
        : ReturnStatement([node]);
    return runAst([returnStatement]);
  }

  @override
  Future<Object?> callFunction(
    Value function,
    List<Object?> args, {
    String? debugName,
    String debugNameWhat = '',
  }) async {
    final prepared = _prepareCallable(function, args);
    final callee = prepared.callee;
    args = prepared.args;
    _ensureValueInterpreter(callee);
    _attachInterpreterToArgs(args);
    final raw = rawLuaSlot(callee);
    if (raw is LuaBytecodeClosure) {
      final results = await _bytecodeVm.invoke(
        raw,
        args,
        functionValue: callee,
        callName: debugName ?? callee.functionName,
        callNameWhat: debugNameWhat,
        isEntryFrame: true,
      );
      if (results.isEmpty) {
        return null;
      }
      if (results.length == 1) {
        return results.single;
      }
      return LuaResults(results);
    }
    return callee.call(args);
  }

  @override
  final Map<String, Value> moduleBytecodeCache = <String, Value>{};

  @override
  Future<Value> loadBytecode(
    List<int> bytes, {
    required String moduleName,
  }) async {
    final result = await loadChunk(
      LuaChunkLoadRequest(
        source: Value.primitive(bytes),
        chunkName: moduleName,
        mode: 'b',
      ),
    );
    if (!result.isSuccess) {
      throw Exception(
        'Failed to load bytecode module \'$moduleName\': '
        '${result.errorMessage}',
      );
    }
    return result.chunk!;
  }

  @override
  Future<LuaChunkLoadResult> loadChunk(LuaChunkLoadRequest request) async {
    if (request.environment != null) {
      _ensureValueInterpreter(request.environment!);
    }
    final normalized = await normalizeChunkLoadRequest(this, request);
    if (normalized.failure case final failure?) {
      return failure;
    }

    final normalizedRequest = normalized.request;
    final luaBytecodeResult = tryLoadLuaBytecodeArtifact(
      this,
      normalizedRequest,
    );
    if (luaBytecodeResult != null) {
      return luaBytecodeResult;
    }

    final irResult = _loadIrArtifact(normalizedRequest);
    if (irResult != null) {
      return irResult;
    }

    final sourceBytes = compiledArtifactSourceBytes(normalizedRequest.source);
    if (sourceBytes != null &&
        sourceBytes.isNotEmpty &&
        !looksLikeTrackedLuaBytecodeBytes(sourceBytes) &&
        sourceBytes.first == 0x1B) {
      return loadChunkWithLegacyAstSupport(this, normalizedRequest);
    }

    if (!normalizedRequest.mode.contains('t')) {
      return LuaChunkLoadResult.failure(
        "attempt to load a text chunk (mode is '${normalizedRequest.mode}')",
      );
    }

    return loadLuaBytecodeSourceChunk(this, normalizedRequest);
  }

  @override
  Object? dumpFunction(Value function, {bool stripDebugInfo = false}) {
    _ensureValueInterpreter(function);
    switch (rawLuaSlot(function)) {
      case LuaBytecodeClosure(:final prototype):
        final chunk = LuaBytecodeBinaryChunk(
          header: const LuaBytecodeChunkHeader.official(),
          rootUpvalueCount: prototype.upvalues.length,
          mainPrototype: stripDebugInfo
              ? _stripBytecodePrototypeDebugInfo(prototype)
              : prototype,
        );
        return LuaString.fromBytes(serializeLuaBytecodeChunk(chunk));
    }
    return dumpFunctionWithLegacyAstTransport(
      function,
      stripDebugInfo: stripDebugInfo,
    );
  }

  @override
  LuaFunctionDebugInfo? debugInfoForFunction(Value function) {
    _ensureValueInterpreter(function);
    return defaultDebugInfoForFunction(this, function);
  }

  @override
  Value internComputedString(LuaString string) =>
      _interpreter.internComputedString(string)..interpreter = this;

  @override
  Value constantStringValue(List<int> bytes) {
    return _interpreter.constantStringValue(bytes)..interpreter = this;
  }

  @override
  Value constantRawStringValue(String value) {
    return _interpreter.constantRawStringValue(value)..interpreter = this;
  }

  @override
  Value constantDartStringValue(String value) {
    return _interpreter.constantDartStringValue(value)..interpreter = this;
  }

  @override
  Value constantPrimitiveValue(Object? raw) {
    final value = _interpreter.constantPrimitiveValue(raw);
    if (_defaultPrimitiveMetatableActive(raw)) {
      _ensureValueInterpreter(value);
    }
    return value;
  }

  @override
  Value wrapRuntimeValue(Object? raw) => valueFromLuaSlot(this, raw);

  @override
  CallStack get callStack => _interpreter.callStack;

  @override
  Stack get evalStack => _interpreter.evalStack;

  @override
  String? get currentScriptPath => _interpreter.currentScriptPath;

  @override
  set currentScriptPath(String? value) {
    _interpreter.currentScriptPath = value;
  }

  @override
  Coroutine? getCurrentCoroutine() => _interpreter.getCurrentCoroutine();

  @override
  void setCurrentCoroutine(Coroutine? coroutine) {
    _interpreter.setCurrentCoroutine(coroutine);
  }

  @override
  Coroutine getMainThread() => _interpreter.getMainThread();

  @override
  void registerCoroutine(Coroutine coroutine) {
    _interpreter.registerCoroutine(coroutine);
  }

  @override
  void unregisterCoroutine(Coroutine coroutine) {
    _interpreter.unregisterCoroutine(coroutine);
  }

  @override
  void enterProtectedCall() => _interpreter.enterProtectedCall();

  @override
  void exitProtectedCall() => _interpreter.exitProtectedCall();

  @override
  bool get isInProtectedCall => _interpreter.isInProtectedCall;

  @override
  bool get isYieldable => _interpreter.isYieldable;

  @override
  set isYieldable(bool value) {
    _interpreter.isYieldable = value;
  }

  @override
  GenerationalGCManager get gc => _interpreter.gc;

  @override
  List<Object?> getRoots() => _interpreter.getRoots();

  @override
  bool get shouldAbandonIncrementalCycleBeforeManualCollect => false;

  @override
  void pushExternalGcRoots(Iterable<Object?> Function() provider) {
    _interpreter.pushExternalGcRoots(provider);
  }

  @override
  void popExternalGcRoots(Iterable<Object?> Function() provider) {
    _interpreter.popExternalGcRoots(provider);
  }

  @override
  void runAutoGcAtSafePoint() {
    _interpreter.runAutoGcAtSafePoint();
  }

  @override
  bool shouldRunLoopGcAtSafePoint(int loopCounter) {
    return _interpreter.shouldRunLoopGcAtSafePoint(loopCounter);
  }

  @override
  Future<void> runLoopGcAtSafePoint(int loopCounter) {
    return _interpreter.runLoopGcAtSafePoint(loopCounter);
  }

  @override
  FileManager get fileManager => _interpreter.fileManager;

  @override
  Set<Value> get openFiles => _interpreter.openFiles;

  @override
  LibraryRegistry get libraryRegistry => _libraryRegistry;

  @override
  void reportError(
    String message, {
    StackTrace? trace,
    Object? error,
    AstNode? node,
  }) {
    _interpreter.reportError(message, trace: trace, error: error, node: node);
  }

  void _ensureEnvironmentBinding(Environment env) {
    final root = env.root;
    if (!identical(root.interpreter, this)) {
      root.interpreter = this;
    }
  }

  ({Value callee, List<Object?> args}) _prepareCallable(
    Value original,
    List<Object?> args,
  ) {
    var callee = original;
    var normalizedArgs = List<Object?>.from(args, growable: false);
    var extraArgs = 0;

    while (true) {
      final raw = rawLuaSlot(callee);
      if (raw is String) {
        final lookup = globals.get(raw);
        if (lookup != null) {
          callee = valueFromLuaSlot(this, lookup);
          continue;
        }
      }

      if (raw is Function ||
          raw is BuiltinFunction ||
          raw is FunctionDef ||
          raw is FunctionLiteral ||
          raw is LuaCallableArtifact ||
          raw is FunctionBody ||
          raw is LuaBytecodeClosure) {
        return (callee: callee, args: normalizedArgs);
      }

      if (!callee.hasMetamethod('__call')) {
        return (callee: callee, args: normalizedArgs);
      }

      final callMeta = callee.getMetamethod('__call');
      if (callMeta == null) {
        return (callee: callee, args: normalizedArgs);
      }

      if (extraArgs >= 15) {
        throw LuaError("'__call' chain too long");
      }

      final originalCallee = callee;
      callee = valueFromLuaSlot(this, callMeta);
      normalizedArgs = <Object?>[originalCallee, ...normalizedArgs];
      extraArgs += 1;
    }
  }

  void _ensureValueInterpreter(Value value) {
    if (!identical(value.interpreter, this)) {
      value.interpreter = this;
    }
  }

  bool _defaultPrimitiveMetatableActive(Object? raw) {
    final type = switch (raw) {
      null => 'nil',
      bool() => 'boolean',
      _ => 'number',
    };
    return MetaTable().isDefaultMetatableActive(type);
  }

  void _attachInterpreterToArgs(List<Object?> args) {
    for (var i = 0; i < args.length; i++) {
      final candidate = args[i];
      if (candidate is Value && !identical(candidate.interpreter, this)) {
        candidate.interpreter = this;
      }
    }
  }

  Future<Object?> _executeChunk(LualikeIrChunk chunk) {
    final env = _interpreter.getCurrentEnv();
    _ensureEnvironmentBinding(env);
    final lowered = lowerIrChunkToLuaBytecodeChunk(
      chunk,
      chunkName: currentScriptPath ?? '=(lualike_ir)',
    );
    final closure = LuaBytecodeClosure.main(
      runtime: this,
      chunk: lowered,
      chunkName: currentScriptPath ?? '=(lualike_ir)',
      environment: env,
    );
    return closure.call(_currentChunkArgs(env)).then(_finalizeChunkResult);
  }

  Object? _finalizeChunkResult(Object? result) {
    final raw = rawLuaSlot(result);
    if (result is Value && result.isMulti && raw is List) {
      final values = raw;
      if (values.isEmpty) {
        return null;
      }
      return List<dynamic>.from(values.map(_finalizeChunkValue));
    }
    return _finalizeChunkValue(result);
  }

  Object? _finalizeChunkValue(Object? value) {
    if (value is Value && value.isPrimitiveLike) {
      return rawLuaSlot(value);
    }
    return value;
  }

  List<Object?> _currentChunkArgs(Environment env) {
    final varargs = env.get('...');
    return switch (varargs) {
      Value(isMulti: true, raw: final List values) => List<Object?>.from(
        values,
      ),
      Value(raw: null) || null => const <Object?>[],
      final Value value => <Object?>[value],
      _ => <Object?>[varargs],
    };
  }

  void _dumpDisassemblyIfEnabled(LualikeIrChunk chunk) {
    final cfg = LuaLikeConfig();
    if (cfg.dumpIr) {
      _dumpIr(chunk);
    }
    if (cfg.emitLlvm) {
      _emitLlvm(chunk);
    }
    if (cfg.emitDart) {
      _emitDart(chunk);
    }
  }

  void _dumpIr(LualikeIrChunk chunk) {
    final formatted = formatLualikeIrChunk(chunk);
    if (formatted.isEmpty) return;
    print('--- Lualike IR ---');
    print(formatted);
    print('--- End Lualike IR ---');
  }

  void _emitLlvm(LualikeIrChunk chunk) {
    final prototype = chunk.mainPrototype;
    final ssaFunction = LualikeIrSsaFunction.fromPrototype(
      prototype,
    ).simplifyTrivialPhis();
    final typeAnalysis = analyzeLualikeIrSsaTypes(prototype, ssaFunction);

    final emitter = LualikeIrToLlvm(
      prototype: prototype,
      ssaFunction: ssaFunction,
      typeAnalysis: typeAnalysis,
    );

    final llvm = emitter.generateModule();
    if (llvm.isEmpty) return;

    print('--- Lualike LLVM IR ---');
    print(llvm);
    print('--- End Lualike LLVM IR ---');
  }

  void _emitDart(LualikeIrChunk chunk) {
    final emitter = LualikeIrToDart(chunk: chunk);

    final dart = emitter.generateStandalone();
    if (dart.isEmpty) return;

    print('--- Lualike Dart ---');
    print(dart);
    print('--- End Lualike Dart ---');
  }

  LuaChunkLoadResult? _loadIrArtifact(LuaChunkLoadRequest request) {
    final bytes = _sourceBytes(request.source);
    if (bytes == null || !looksLikeLualikeIrBytes(bytes)) {
      return null;
    }
    if (!request.mode.contains('b')) {
      return LuaChunkLoadResult.failure(
        "attempt to load a binary chunk (mode is '${request.mode}')",
      );
    }

    try {
      final chunk = deserializeLualikeIrBytes(bytes);
      final loadEnvironment = _createLoadEnvironment(
        currentEnv: getCurrentEnv(),
        providedEnv: request.environment,
      );
      final lowered = lowerIrChunkToLuaBytecodeChunk(
        chunk,
        chunkName: request.chunkName,
      );
      final closure = LuaBytecodeClosure.main(
        runtime: this,
        chunk: lowered,
        chunkName: request.chunkName,
        environment: loadEnvironment,
      );
      final value = Value(closure)..interpreter = this;
      return LuaChunkLoadResult.success(value);
    } on FormatException catch (error) {
      return LuaChunkLoadResult.failure(error.message);
    }
  }

  Environment _createLoadEnvironment({
    required Environment currentEnv,
    required Value? providedEnv,
  }) {
    final loadEnv = Environment(
      parent: null,
      interpreter: this,
      isLoadIsolated: true,
    );
    final globalValue = currentEnv.get('_G') ?? currentEnv.root.get('_G');
    if (providedEnv != null) {
      loadEnv.declare('_ENV', providedEnv);
      if (globalValue != null) {
        loadEnv.declare('_G', globalValue);
      }
      return loadEnv;
    }

    if (globalValue != null) {
      loadEnv
        ..declare('_ENV', globalValue)
        ..declare('_G', globalValue);
    }
    return loadEnv;
  }

  List<int>? _sourceBytes(Value source) {
    return switch (rawLuaSlot(source)) {
      final LuaString luaString => luaString.bytes,
      final String text => text.codeUnits,
      final List<int> bytes => bytes,
      _ => null,
    };
  }
}

LuaBytecodePrototype _stripBytecodePrototypeDebugInfo(
  LuaBytecodePrototype prototype,
) {
  return LuaBytecodePrototype(
    lineDefined: prototype.lineDefined,
    lastLineDefined: prototype.lastLineDefined,
    parameterCount: prototype.parameterCount,
    flags: prototype.flags,
    maxStackSize: prototype.maxStackSize,
    code: prototype.code,
    constants: prototype.constants,
    upvalues: prototype.upvalues,
    prototypes: List<LuaBytecodePrototype>.unmodifiable(
      prototype.prototypes.map(_stripBytecodePrototypeDebugInfo),
    ),
    source: '=?',
    lineInfo: const <int>[],
    absoluteLineInfo: const <LuaBytecodeAbsLineInfo>[],
    localVariables: const <LuaBytecodeLocalVariableDebugInfo>[],
    upvalueNames: List<String?>.filled(prototype.upvalues.length, null),
  );
}

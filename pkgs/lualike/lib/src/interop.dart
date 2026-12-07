import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:lualike/src/ast.dart';
import 'package:lualike/src/builtin_function.dart';
import 'package:lualike/src/config.dart';
import 'package:lualike/src/executor.dart';
import 'package:lualike/src/interpreter/interpreter.dart';
import 'package:lualike/src/lua_error.dart';
import 'package:lualike/src/logging/logger.dart';
import 'package:lualike/src/parse.dart';
import 'package:lualike/src/compile/pipeline.dart';
import 'package:lualike/src/lua_bytecode/runtime.dart';
import 'package:lualike/src/runtime/lua_runtime.dart';
import 'package:lualike/src/runtime/lua_slot.dart';
import 'package:lualike/src/semantic_checker.dart';
import 'package:lualike/src/stdlib/lib_debug.dart';
import 'package:lualike/src/value.dart';
import 'package:lualike/src/utils/file_system_utils.dart' as fs;
import 'package:lualike/src/file_manager.dart';
import 'package:lualike/src/gc/gc.dart' show LuaGcPolicy;
import 'package:lualike/src/ir/runtime.dart';
import 'package:lualike/src/stdlib/library.dart';
import 'package:path/path.dart' as path;

/// Wrapper for Dart functions to make them callable from LuaLike.
///
/// Provides a bridge between Dart functions and the LuaLike runtime,
/// handling argument conversion and function calling conventions.
class DartFunction extends BuiltinFunction {
  /// The wrapped Dart function.
  final Function dartFunction;

  /// Creates a new DartFunction wrapping the given Dart function.
  DartFunction(this.dartFunction, [super.interpreter]);

  Object? _wrapResult(Object? result) {
    return cachedPrimitiveOrValue(interpreter, result);
  }

  @override
  Object? call(List<Object?> args) {
    try {
      // First try calling directly with the args list
      final result = dartFunction(args);
      return _wrapResult(result);
    } catch (_) {
      try {
        // If that fails, try calling with spread arguments
        final unwrappedArgs = args.map(rawLuaSlot).toList();

        final result = Function.apply(dartFunction, unwrappedArgs);
        return _wrapResult(result);
      } catch (e) {
        throw Exception("Failed to call Dart function: $e");
      }
    }
  }
}

/// Extension methods for the VM to add Dart interop capabilities
extension VMInterop on LuaRuntime {
  /// Registers a Dart function to be callable from LuaLike.
  ///
  /// The function should either:
  /// 1. Accept a `List<Object?>` as its only parameter, or
  /// 2. Accept individual parameters that will be spread from the args list
  ///
  /// [name] - The name to register the function under
  /// [function] - The Dart function to expose
  void expose(String name, Function function) {
    globals.define(name, DartFunction(function, this));
  }

  /// Register a Dart function to be callable from LuaLike
  void registerDartFunction(String name, Function function) {
    globals.define(name, DartFunction(function, this));
  }

  /// Evaluates a LuaLike expression from Dart.
  ///
  /// [code] - The LuaLike code to evaluate
  /// [scriptPath] - Optional path of the script being executed
  /// Returns the result of the evaluation
  Future<Object?> evaluate(String code, {String? scriptPath}) async {
    final ast = parse(code, url: scriptPath); // Assuming parse() is available

    final semanticError = validateProgramSemantics(ast);
    if (semanticError != null) {
      throw Exception(semanticError);
    }

    // Store the script path in the interpreter
    if (scriptPath != null) {
      // Use absolute path to ensure consistency
      String absolutePath;

      if (path.isAbsolute(scriptPath)) {
        absolutePath = scriptPath;
      } else {
        // Resolve relative paths against the current working directory
        try {
          final currentDir = fs.getCurrentDirectory(interpreter: this);
          if (currentDir != null) {
            absolutePath = path.normalize(path.join(currentDir, scriptPath));
          } else {
            absolutePath = path.absolute(scriptPath);
          }
          Logger.debugLazy(
            () =>
                "Resolved relative script path '$scriptPath' to absolute path '$absolutePath' using current directory",
            category: 'Interpreter',
          );
        } catch (e) {
          // Fallback to simple absolute path
          absolutePath = path.absolute(scriptPath);
          Logger.debugLazy(
            () => "Error resolving script path: $e, using $absolutePath",
            category: 'Interpreter',
          );
        }
      }

      currentScriptPath = absolutePath;

      // Normalize using path library: split (handles \ or /) and rejoin with URL-style forward slashes
      final normalizedAbsolutePath = path.url.joinAll(
        path.split(path.normalize(absolutePath)),
      );

      // Also store it in the global environment as _SCRIPT_PATH and _SCRIPT_DIR
      globals.define(
        '_SCRIPT_PATH',
        valueFromLuaSlot(this, normalizedAbsolutePath),
      );

      // Get the directory part of the script path
      final scriptDir = path.dirname(absolutePath);
      final normalizedScriptDir = path.url.joinAll(
        path.split(path.normalize(scriptDir)),
      );
      globals.define(
        '_SCRIPT_DIR',
        valueFromLuaSlot(this, normalizedScriptDir),
      );

      Logger.debugLazy(
        () =>
            "Set script path globals: _SCRIPT_PATH(norm)=$normalizedAbsolutePath, _SCRIPT_DIR(norm)=$normalizedScriptDir | originals: path=$absolutePath, dir=$scriptDir",
        category: 'Interpreter',
      );

      // Ensure the script directory is in the file manager's search paths
      // Add it at the beginning to prioritize it
      fileManager.addSearchPath(scriptDir);
    }

    // Just call run() directly and let any errors propagate up
    return runAst(ast.statements);
  }

  /// Calls a LuaLike function from Dart.
  ///
  /// [functionName] - The name of the function to call
  /// [args] - The arguments to pass to the function
  /// Returns the result of the function call
  Future<Object?> callFunction(String functionName, List<Object?> args) async {
    // Create function call AST node
    final call = FunctionCall(
      Identifier(functionName),
      args
          .map((arg) {
            // Convert Dart values to LuaLike AST nodes
            if (arg is num) return NumberLiteral(arg);
            if (arg is String) return StringLiteral(arg);
            if (arg is bool) return BooleanLiteral(arg);
            if (arg == null) return NilValue();
            throw LuaError('Unsupported argument type: ${arg.runtimeType}');
          })
          .toList()
          .cast<AstNode>(),
    );

    // Execute the function call
    return await evaluateAst(call);
  }
}

/// Bridge class to manage Dart-LuaLike interop.
///
/// Provides a high-level interface for interacting with LuaLike code from Dart,
/// including function registration, code execution, and value exchange.
class LuaLike {
  /// The underlying LuaLike runtime instance.
  final LuaRuntimeBackend runtime;

  /// Access to operations backed by a Dart runtime environment.
  LuaRuntime get vm {
    final backend = runtime;
    if (backend is LuaRuntime) return backend;
    throw UnsupportedError(
      'This runtime does not expose a Dart LuaRuntime environment',
    );
  }

  /// The execution engine mode selected for this facade.
  final EngineMode engineMode;

  /// Creates a new bridge with a runtime instance.
  ///
  /// If [runtime] is omitted, [engineMode] selects the runtime implementation.
  /// When [engineMode] is omitted, [LuaLikeConfig.defaultEngineMode] is used.
  factory LuaLike({
    LuaRuntimeBackend? runtime,
    EngineMode? engineMode,
    LuaGcPolicy gcPolicy = LuaGcPolicy.luaCompatible,
  }) {
    final modeRuntime = runtime is LuaModeRuntime
        ? runtime as LuaModeRuntime
        : null;
    final selectedMode =
        engineMode ?? modeRuntime?.mode ?? LuaLikeConfig().defaultEngineMode;
    modeRuntime?.validateMode(selectedMode);
    if (runtime is LuaExecutionRuntime) {
      return LuaLike._internal(runtime, selectedMode);
    }
    final dartRuntime = runtime as LuaRuntime?;
    if (dartRuntime != null && dartRuntime.gc.policy != gcPolicy) {
      throw ArgumentError(
        'runtime GC policy ${dartRuntime.gc.policy.name} does not match requested policy ${gcPolicy.name}',
      );
    }
    final LuaRuntime selected =
        dartRuntime ??
        switch (selectedMode) {
          EngineMode.ir => LualikeIrRuntime(gcPolicy: gcPolicy),
          EngineMode.luaBytecode => LuaBytecodeRuntime(gcPolicy: gcPolicy),
          EngineMode.ast => Interpreter(gcPolicy: gcPolicy),
        };
    return LuaLike._internal(selected, selectedMode);
  }

  /// Internal constructor
  LuaLike._internal(this.runtime, this.engineMode);

  /// Compiles Lua source code to bytecode and returns a [LuaLike] instance
  /// ready to execute it.
  ///
  /// The returned instance uses a [LuaBytecodeRuntime] with the compiled
  /// bytecode pre-loaded. Call [execute] with an empty string to run it,
  /// or use [call] to invoke specific functions.
  ///
  /// ```dart
  /// final lua = await LuaLike.compile('''
  ///   local M = {}
  ///   function M.add(a, b) return a + b end
  ///   return M
  /// ''');
  /// final result = await lua.call('add', [1, 2]);
  /// ```
  static Future<LuaLike> compile(
    String source, {
    String? moduleName,
    bool enableConstantFolding = true,
    bool enablePeephole = true,
  }) async {
    final runtime = LuaBytecodeRuntime();
    final program = parse(source, url: moduleName ?? '=(compile)');

    final pipeline = CompilePipeline(
      config: enablePeephole
          ? CompilePipelineConfig.luaBytecodeOptimized()
          : CompilePipelineConfig(
              target: CompileBackend.luaBytecode,
              enableConstantFolding: enableConstantFolding,
              enablePeephole: false,
            ),
    );

    final artifact = pipeline.compile(program) as LuaBytecodeArtifact;
    final chunk = await runtime.loadBytecode(
      artifact.serializedBytes,
      moduleName: moduleName ?? '=(compiled)',
    );
    await runtime.callFunction(chunk, const <Object?>[]);

    return LuaLike._internal(runtime, EngineMode.luaBytecode);
  }

  /// Register a Dart function to be callable from LuaLike
  void expose(String name, Function function) {
    final backend = runtime;
    if (backend is LuaHostFunctionRuntime) {
      (backend as LuaHostFunctionRuntime).expose(name, function);
      return;
    }
    vm.registerDartFunction(name, function);
  }

  /// Register and initialize a [Library] with this runtime.
  ///
  /// This is a convenience shorthand for:
  /// ```dart
  /// lua.vm.libraryRegistry.register(MyLibrary());
  /// lua.vm.libraryRegistry.initializeLibrary(MyLibrary());
  /// ```
  ///
  /// Set [initialize] to `false` to register without initializing (e.g. when
  /// you want to defer setup).
  void register(Library library, {bool initialize = true}) {
    final backend = runtime;
    if (backend is LuaLibraryRuntime) {
      (backend as LuaLibraryRuntime).registerLibrary(
        library,
        initialize: initialize,
      );
      return;
    }
    if (backend is! LuaRuntime) {
      throw UnsupportedError(
        'This runtime does not support Dart library registration',
      );
    }
    backend.libraryRegistry.register(library);
    if (initialize) {
      backend.libraryRegistry.initializeLibrary(library);
    }
  }

  /// The file manager used for module resolution and virtual files.
  ///
  /// Register virtual files without a physical filesystem:
  /// ```dart
  /// lua.fileManager.registerVirtualFile('config.lua', '''
  ///   return {debug = true}
  /// ''');
  /// ```
  FileManager get fileManager {
    final backend = runtime;
    if (backend is LuaFileRuntime) {
      return (backend as LuaFileRuntime).fileManager;
    }
    return vm.fileManager;
  }

  /// Executes a precompiled chunk using the supplied runtime.
  Future<Object?> executeBytecode(Uint8List bytes, {String? scriptPath}) async {
    final backend = runtime;
    if (backend is LuaNamedBinaryRuntime) {
      return (backend as LuaNamedBinaryRuntime).executeBytecode(
        bytes,
        scriptPath: scriptPath,
      );
    }
    if (backend is LuaBinaryRuntime) {
      if (scriptPath != null) {
        throw UnsupportedError(
          'This runtime does not support named binary chunks',
        );
      }
      return (backend as LuaBinaryRuntime).executeBytecode(bytes);
    }
    if (engineMode != EngineMode.luaBytecode || backend is! LuaRuntime) {
      throw UnsupportedError('This runtime does not support binary chunks');
    }
    if (scriptPath != null) _updateScriptMetadata(backend, scriptPath);
    final chunk = await backend.loadBytecode(
      bytes,
      moduleName: scriptPath ?? '=(binary)',
    );
    return backend.callFunction(chunk, const []);
  }

  /// Releases resources owned by an explicitly closeable backend.
  FutureOr<void> close() {
    final backend = runtime;
    if (backend is LuaCloseableRuntime) {
      return (backend as LuaCloseableRuntime).close();
    }
  }

  /// Run LuaLike code
  ///
  /// [code] - The LuaLike code to run
  /// [scriptPath] - Optional path of the script being executed
  /// This method ensures proper line tracking by setting the script path
  /// and ensuring the debug library has access to the interpreter
  Future<Object?> execute(String code, {String? scriptPath}) async {
    final backend = runtime;
    if (backend is LuaExecutionRuntime) {
      return backend.executeSource(
        code,
        mode: engineMode,
        scriptPath: scriptPath,
      );
    }
    try {
      if (scriptPath != null) {
        _updateScriptMetadata(vm, scriptPath);
      }

      final result = await executeCode(
        code,
        vm: vm,
        mode: engineMode,
        url: scriptPath,
        onRuntimeSetup: (runtime) {
          runtime.globals.interpreter = runtime;
          final debugLib = runtime.globals.get('debug');
          if (debugLib != null && debugLib.isTable) {
            defineDebugLibrary(env: runtime.globals, vm: runtime);
            Logger.debugLazy(
              () => 'Updated debug library with interpreter reference',
              category: 'LineTracking',
            );
          }
        },
      );

      // If a multi-value was returned, unwrap it into a Dart List so callers
      // receive a simple List<Value> like the top-level runCode helper.
      final results = luaResultValues(result);
      if (results != null) {
        return results.map((entry) => valueFromLuaSlot(vm, entry)).toList();
      }

      return result == null ? null : valueFromLuaSlot(vm, result);
    } catch (e) {
      // Log the error and rethrow
      Logger.error("Error executing code: $e");
      rethrow;
    }
  }

  /// Evaluate LuaLike code and handle line information correctly
  ///
  /// This method is used internally by execute to parse and evaluate the code
  /// while ensuring line information is correctly set
  Future<Object?> evaluate(String code, {String? scriptPath}) async {
    final backend = runtime;
    if (backend is LuaExecutionRuntime) {
      return backend.executeSource(
        code,
        mode: EngineMode.ast,
        scriptPath: scriptPath,
      );
    }
    try {
      if (scriptPath != null) {
        _updateScriptMetadata(vm, scriptPath);
      }

      return await executeCode(
        code,
        vm: vm,
        mode: EngineMode.ast,
        url: scriptPath,
        onRuntimeSetup: (runtime) {
          runtime.globals.interpreter = runtime;
          final debugLib = runtime.globals.get('debug');
          if (debugLib != null && debugLib.isTable) {
            defineDebugLibrary(env: runtime.globals, vm: runtime);
          }
        },
      );
    } catch (e) {
      Logger.error("Error evaluating code: $e");
      rethrow;
    }
  }

  void _updateScriptMetadata(LuaRuntime runtime, String scriptPath) {
    final script = FileManager.scriptPaths(scriptPath);
    Logger.debugLazy(
      () =>
          'Setting script metadata _SCRIPT_PATH=${script.path} (original=$scriptPath)',
      category: 'Interpreter',
    );
    runtime.globals.define(
      '_SCRIPT_PATH',
      valueFromLuaSlot(runtime, script.path),
    );
    runtime.callStack.setScriptPath(script.path);
    runtime.globals.define(
      '_SCRIPT_DIR',
      valueFromLuaSlot(runtime, script.directory),
    );
    runtime.fileManager.addSearchPath(script.directory);
  }

  /// Get a value from LuaLike global environment
  /// Returns the raw Value object (not unwrapped)
  Object? getGlobal(String name) {
    final backend = runtime;
    if (backend is LuaGlobalRuntime) {
      return (backend as LuaGlobalRuntime).getGlobal(name);
    }
    final value = vm.globals.get(name);
    // Already a Value or null
    return value;
  }

  /// Set a value in LuaLike global environment
  void setGlobal(String name, Object? value) {
    final backend = runtime;
    if (backend is LuaGlobalRuntime) {
      (backend as LuaGlobalRuntime).setGlobal(name, value);
      return;
    }
    vm.globals.define(name, valueFromLuaSlot(vm, value));
  }

  /// Call a LuaLike function from Dart
  Future<Object?> call(String functionName, List<Object?> args) async {
    final backend = runtime;
    if (backend is LuaInvocationRuntime) {
      return (backend as LuaInvocationRuntime).call(functionName, args);
    }
    return vm.callFunction(valueFromLuaSlot(vm, functionName), args);
  }

  void throwError([String? message]) {
    final backend = runtime;
    if (backend is LuaErrorRuntime) {
      (backend as LuaErrorRuntime).reportHostError(message ?? "thrown");
      return;
    }
    vm.reportError(
      message ?? "thrown",
      trace: StackTrace.current,
      error: Exception(message),
      node: null,
    );
  }
}

/// Runs a Lua file with the given path.
Future<List<Value>> runFile(
  String pathStr, {
  Map<String, dynamic>? env,
  LuaRuntime? runtime,
}) async {
  if (!await fs.fileExists(pathStr, interpreter: runtime)) {
    throw Exception('File not found: $pathStr');
  }
  final bytes = await fs.readFileAsBytes(pathStr, interpreter: runtime);
  if (bytes == null) {
    throw Exception('Could not read file: $pathStr');
  }
  final code = utf8.decode(bytes);

  // Create a new environment if one wasn't provided
  env ??= {};

  // Set the script path in the environment (normalized)
  final normalizedEnvPath = path.url.joinAll(
    path.split(path.normalize(pathStr)),
  );
  Logger.debugLazy(
    () =>
        'runFile: setting _SCRIPT_PATH (norm)=$normalizedEnvPath | original=$pathStr',
    category: 'Interpreter',
  );
  env['_SCRIPT_PATH'] = normalizedEnvPath;

  // Mark this as the main chunk
  env['_MAIN_CHUNK'] = true;

  return runCode(code, filePath: pathStr, env: env, runtime: runtime);
}

/// Runs Lua code with the given environment.
Future<List<Value>> runCode(
  String code, {
  String? filePath,
  Map<String, dynamic>? env,
  LuaRuntime? runtime,
}) async {
  final interpreter = runtime ?? Interpreter();

  // Create a new environment if one wasn't provided
  env ??= {};

  // Set the script path in the environment if provided
  if (filePath != null) {
    final normalizedEnvPath = path.url.joinAll(
      path.split(path.normalize(filePath)),
    );
    Logger.debugLazy(
      () =>
          'runCode: setting _SCRIPT_PATH (norm)=$normalizedEnvPath | original=$filePath',
      category: 'Interpreter',
    );
    env['_SCRIPT_PATH'] = normalizedEnvPath;
  }

  // Mark this as the main chunk if it's being run directly
  env['_MAIN_CHUNK'] = true;

  // Initialize the environment by setting globals
  for (final entry in env.entries) {
    interpreter.globals.define(
      entry.key,
      valueFromLuaSlot(interpreter, entry.value),
    );
  }

  // Parse and evaluate the code
  final result = await interpreter.evaluate(code, scriptPath: filePath);

  // Convert the result to a List<Value>
  final results = luaResultValues(result);
  if (results != null) {
    return results.map((item) => valueFromLuaSlot(interpreter, item)).toList();
  } else if (result is List) {
    return result.map((item) => valueFromLuaSlot(interpreter, item)).toList();
  } else if (result != null) {
    return [valueFromLuaSlot(interpreter, result)];
  } else {
    return [];
  }
}

/// Loads a Lua script from a file.
Future<Value> loadFile(String path, {LuaRuntime? runtime}) async {
  try {
    if (!await fs.fileExists(path, interpreter: runtime)) {
      throw LuaError.typeError('File not found: $path');
    }
    final bytes = await fs.readFileAsBytes(path, interpreter: runtime);
    if (bytes == null) {
      throw LuaError.typeError('Could not read file: $path');
    }
    final content = utf8.decode(bytes);
    // runCode returns a list, loadFile should return the first result or nil
    final results = await runCode(content, filePath: path, runtime: runtime);
    return results.isNotEmpty ? results[0] : Value.primitive(null);
  } catch (e) {
    if (e is LuaError) {
      rethrow;
    }
    throw LuaError.typeError('Error loading file: $e');
  }
}

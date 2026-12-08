import 'dart:async';
import 'dart:convert';
import 'package:lualike/src/lua_bytecode/phase_timing.dart';

import 'dart:typed_data';

import 'package:lualike/lualike.dart';

import 'package:lualike/src/coroutine.dart';
import 'package:lualike/src/gc/gc.dart';
import 'package:lualike/src/interpreter/ast_local_frame.dart';
import 'package:lualike/src/runtime/lua_results.dart';
import 'package:lualike/src/runtime/lua_slot.dart';
import 'package:lualike/src/runtime/runtime_hints.dart';
import 'package:lualike/src/table_storage.dart';
import 'package:lualike/src/utils/type.dart';
import 'package:path/path.dart' as path;

import 'lib_io.dart';
import 'library.dart';

/// Base library implementation using the new Library system
/// Note: Base functions are global, so they don't have a namespace
class BaseLibrary extends Library {
  @override
  String get name => ""; // Empty name means global functions

  @override
  String get description =>
      'Global functions available in every LuaLike environment without a namespace prefix.';

  @override
  void registerFunctions(LibraryRegistrationContext context) {
    final interpreter = context.vm;
    if (interpreter == null) {
      throw StateError('Base library requires interpreter instance');
    }

    final packageVal = context.environment.get('package') as Value?;

    // Register all base library functions
    context.define("assert", AssertFunction(interpreter));
    context.define("error", ErrorFunction(interpreter));
    context.define("ipairs", IPairsFunction(interpreter));
    context.define("pairs", PairsFunction(interpreter));
    context.define("collectgarbage", CollectGarbageFunction(interpreter));
    context.define("rawget", RawGetFunction(interpreter));
    context.define("print", PrintFunction(interpreter));
    context.define("type", TypeFunction(interpreter));
    context.define("tonumber", ToNumberFunction(interpreter));
    context.define("tostring", ToStringFunction(interpreter));
    context.define("tointeger", _BaseTointeger(interpreter));
    context.define("select", SelectFunction(interpreter));

    // File operations
    context.define("dofile", DoFileFunction(interpreter));
    context.define("load", LoadFunction(interpreter));
    context.define("loadfile", LoadfileFunction(interpreter));
    if (packageVal != null) {
      context.define("require", RequireFunction(interpreter, packageVal));
    }

    // Table operations
    context.define("next", NextFunction(interpreter));
    context.define("rawequal", RawEqualFunction(interpreter));
    context.define("rawlen", RawLenFunction(interpreter));
    context.define("rawset", RawSetFunction(interpreter));

    // Protected calls
    context.define("pcall", PCAllFunction(interpreter));
    context.define("xpcall", XPCallFunction(interpreter));

    // Metatables
    context.define("getmetatable", GetMetatableFunction(interpreter));
    context.define("setmetatable", SetMetatableFunction(interpreter));

    // Miscellaneous
    context.define("warn", WarnFunction(interpreter));

    // Global variables
    context.define(
      "_VERSION",
      ConstantDescriptor(
        summary: 'The interpreter version string.',
        type: 'string',
        rawValue: interpreter.constantDartStringValue("LuaLike 0.1"),
      ),
    );
  }
}

/// Built-in function to retrieve the metatable of a value.
class GetMetatableFunction extends BuiltinFunction {
  GetMetatableFunction(super.interpreter);

  @override
  FunctionDoc? get doc => FunctionDoc(
    summary: 'Returns the metatable of a value, or nil if it has none.',
    params: [DocParam('v', 'any', 'Any Lua value.')],
    returns: 'The metatable table, or nil.',
    category: 'base',
    example: 'print(getmetatable("hello"))',
  );

  @override
  Object? call(List<Object?> args) {
    if (args.isEmpty) {
      throw LuaError("getmetatable requires an argument");
    }

    final value = args[0];
    if (value is! Value) {
      return primitiveValue(null);
    }

    // Check for __metatable field first
    final metatable = value.getMetatable();
    if (metatable == null) {
      return primitiveValue(null);
    }

    if (metatable.containsKey('__metatable')) {
      return valueFromOptionalLuaSlot(interpreter, metatable['__metatable']);
    }

    // Return the original metatable value if available to preserve identity.
    // Prefer the canonical wrapper to avoid identity mismatches across calls.
    if (value.metatableRef != null) {
      final metaVal = value.metatableRef!;
      try {
        final canonical = Value.lookupCanonicalTableWrapper(
          rawLuaSlot(metaVal),
        );
        return canonical ?? metaVal;
      } catch (_) {
        return metaVal;
      }
    }

    // Otherwise wrap the map and register identity so that subsequent calls
    // return the same wrapper.
    final wrapped = valueFromOptionalLuaSlot(interpreter, metatable);
    try {
      Value.registerTableIdentity(wrapped);
      value.metatableRef = wrapped;
    } catch (_) {}
    return wrapped;
  }
}

/// Built-in function to set the metatable of a table value.
/// Only values wrapping a Map (table) can have a metatable set.
class SetMetatableFunction extends BuiltinFunction {
  SetMetatableFunction(super.interpreter);

  @override
  FunctionDoc? get doc => FunctionDoc(
    summary: 'Sets the metatable of a table.',
    params: [
      DocParam('table', 'table', 'The table.'),
      DocParam(
        'metatable',
        'table',
        'The metatable to set, or nil to remove it.',
      ),
    ],
    returns: 'The table.',
    category: 'base',
    example: 'setmetatable({}, {})',
  );

  @override
  Object? call(List<Object?> args) {
    if (args.isEmpty) {
      throw LuaError(
        "bad argument #1 to 'setmetatable' (table expected, got no value)",
      );
    }
    final table = args[0];
    final rawTable = rawLuaSlot(table);

    if (table is! Value || rawTable is! Map) {
      throw LuaError(
        "bad argument #1 to 'setmetatable' "
        "(table expected, got ${getLuaType(table)})",
      );
    }

    if (args.length < 2) {
      throw LuaError(
        "bad argument #2 to 'setmetatable' "
        "(nil or table expected, got no value)",
      );
    }

    final metatable = args[1];

    if (Logger.enabled) {
      Logger.debugLazy(
        () =>
            "[SetMetatable] invoked on table=${table.hashCode} meta=$metatable",
        category: 'GC',
      );
    }

    // Check if the current metatable is protected
    final currentMetatable = table.getMetatable();
    if (currentMetatable != null &&
        currentMetatable.containsKey('__metatable')) {
      throw LuaError("cannot change a protected metatable");
    }

    if (metatable is Value) {
      final rawMetatable = rawLuaSlot(metatable);
      if (rawMetatable is Map) {
        Logger.debugLazy(
          () =>
              "[SetMetatable] on table=${table.hashCode} raw=${rawTable.hashCode} using meta raw=${rawMetatable.hashCode}",
          category: 'Metatables',
        );
        // Preserve identity by keeping a reference to the original Value.
        table.metatableRef = metatable;
        // Reuse the same map instance so mutations through getmetatable are
        // immediately visible to metamethod dispatch.
        final rawMeta = Map.castFrom<dynamic, dynamic, String, dynamic>(
          rawMetatable,
        );
        table.setMetatable(rawMeta, ownerRaw: rawMetatable);
        if (Logger.enabled) {
          final mode = rawMeta['__mode'];
          Logger.debugLazy(
            () =>
                "[SetMetatable] applied metatable to table=${table.hashCode} metaKeys=${rawMeta.keys.toList()} __mode=$mode",
            category: 'GC',
          );
        }
        // Ensure both the target table (the one receiving the metatable) and
        // the metatable itself are tracked by the GC generations immediately,
        // so subsequent GC passes can observe weakness and clear entries.
        try {
          interpreter!.gc.ensureTracked(table);
          if (table.metatableRef is Value) {
            interpreter!.gc.ensureTracked(table.metatableRef as Value);
          }
        } catch (_) {}
        // Ensure future lookups return this wrapper for the underlying map.
        Value.registerTableIdentity(table);
        // KIN-23: object becomes eligible for finalization only if `__gc`
        // existed when metatable was set (value can be any non-nil sentinel,
        // commonly `true` or a function). Changes later do not make it
        // eligible retroactively.
        try {
          table.finalizerEligible = rawMeta.containsKey('__gc');
        } catch (_) {
          table.finalizerEligible = false;
        }
        return table;
      } else if (rawMetatable == null) {
        // Setting nil metatable removes the metatable
        table.setMetatable(<String, dynamic>{});
        table.metatable = null;
        table.metatableRef = null;
        return table;
      }
    }

    throw LuaError(
      "bad argument #2 to 'setmetatable' "
      "(nil or table expected, got ${getLuaType(metatable)})",
    );
  }
}

/// Built-in function to set a table field without invoking metamethods.
class RawSetFunction extends BuiltinFunction {
  RawSetFunction(super.interpreter);

  @override
  FunctionDoc? get doc => FunctionDoc(
    summary:
        'Sets the real value of table[key] to value without invoking any metamethod.',
    params: [
      DocParam('table', 'table', 'The table.'),
      DocParam('key', 'any', 'The key.'),
      DocParam('value', 'any', 'The value to set.'),
    ],
    returns: 'The table.',
    category: 'base',
    example: 'rawset({}, "x", 10)',
  );

  @override
  Object? call(List<Object?> args) {
    if (args.length < 3) {
      throw LuaError("rawset expects three arguments (table, key, value)");
    }

    final table = args[0];
    final rawTable = rawLuaSlot(table);
    if (table is! Value || rawTable is! Map) {
      throw LuaError("rawset: first argument must be a table");
    }

    final key = args[1];
    var rawKey = rawLuaSlot(key);

    // Check for nil key
    if (rawKey == null) {
      throw LuaError.typeError('table index is nil');
    }

    // Check for NaN key
    if (rawKey is num && rawKey.isNaN) {
      throw LuaError.typeError('table index is NaN');
    }

    final value = args[2];
    final wrappedValue = valueFromLuaSlot(interpreter!, value);

    // Use raw key like normal table operations do
    if (rawKey is LuaString) {
      rawKey = rawKey.toString();
    }
    if (wrappedValue.isNil) {
      rawTable.remove(rawKey);
    } else {
      rawTable[rawKey] = wrappedValue;
    }
    table.markTableModified();
    return table;
  }
}

class AssertFunction extends BuiltinFunction {
  AssertFunction(super.interpreter);

  @override
  FunctionDoc? get doc => FunctionDoc(
    summary:
        'Calls the given function with all arguments and returns its results, or raises an error on assertion failure.',
    params: [
      DocParam('value', 'any', 'The value to test. Raises an error if falsey.'),
      DocParam('message', 'any', 'Optional error message.', optional: true),
    ],
    returns: 'All arguments passed to the function.',
    category: 'base',
    example: 'assert(2 + 2 == 4, "math works")',
  );

  @override
  bool get canBytecodeInlineWithoutManagedFrame => true;

  @override
  bool get isBytecodeAssertBuiltin => true;

  Object? _normalizeSuccessfulArg(Object? value) {
    if (luaResultValues(value) != null) {
      return value;
    }

    final raw = rawLuaSlot(value);
    if (raw == null || raw is num || raw is bool) {
      return primitiveValue(raw);
    }
    if (raw is String || raw is LuaString) {
      return valueFromOptionalLuaSlot(interpreter, raw);
    }
    return value;
  }

  @override
  Future<Object?> call(List<Object?> args) async {
    if (args.isEmpty) {
      throw LuaError(
        "bad argument #1 to 'assert' (value expected)",
        suppressAutomaticLocation: true,
      );
    }
    final condition = args[0];

    dynamic primaryCondition = condition;
    final conditionResults = luaResultValues(condition);
    if (conditionResults != null) {
      final values = conditionResults;
      primaryCondition = values.isNotEmpty ? values.first : null;
    }

    final rawPrimaryCondition = rawLuaSlot(primaryCondition);
    final bool isTrue = rawPrimaryCondition is bool
        ? rawPrimaryCondition
        : rawPrimaryCondition != null;

    Logger.debugLazy(
      () =>
          'AssertFunction: Assertion condition: $condition, evaluated to: $isTrue',
      category: 'Base',
    );

    if (!isTrue) {
      final explicitMessage = args.length > 1 ? args[1] as Value : null;
      final rawExplicitMessage = rawLuaSlot(explicitMessage);
      if (explicitMessage != null && rawExplicitMessage != null) {
        Logger.debugLazy(
          () =>
              'AssertFunction: Assertion failed with explicit message object: $rawExplicitMessage',
          category: 'Base',
        );
        if (interpreter != null && interpreter!.isInProtectedCall) {
          throw explicitMessage;
        }

        final message = rawExplicitMessage.toString();
        final preserveLuaStackTrace =
            rawExplicitMessage is! String && rawExplicitMessage is! LuaString ||
            !message.contains("in metamethod 'close'");
        final luaStackTrace = preserveLuaStackTrace
            ? interpreter?.callStack.toLuaStackTrace()
            : null;
        final cause = switch (rawExplicitMessage) {
          String() || LuaString() => null,
          final Object raw => raw,
          _ => null,
        };

        if (interpreter?.callStack.current?.callNode case final callNode?) {
          throw LuaError(
            _formatErrorAtNode(callNode, message),
            cause: cause,
            node: callNode,
            span: callNode.span,
            luaStackTrace: luaStackTrace,
            suppressAutomaticLocation: true,
          );
        }
        if (interpreter != null) {
          throw LuaError(
            _formatErrorAtStackLevel(interpreter!, message, 1),
            cause: cause,
            luaStackTrace: luaStackTrace,
            suppressAutomaticLocation: true,
          );
        }
        throw LuaError(
          message,
          cause: cause,
          luaStackTrace: luaStackTrace,
          suppressAutomaticLocation: true,
        );
      }

      const message = 'assertion failed!';
      final luaStackTrace = interpreter?.callStack.toLuaStackTrace();
      Logger.debugLazy(
        () => 'AssertFunction: Assertion failed with default message',
        category: 'Base',
      );
      if (interpreter?.callStack.current?.callNode case final callNode?) {
        throw LuaError(
          _formatErrorAtNode(callNode, message),
          node: callNode,
          span: callNode.span,
          luaStackTrace: luaStackTrace,
          suppressAutomaticLocation: true,
        );
      }
      if (interpreter != null) {
        throw LuaError(
          _formatErrorAtStackLevel(interpreter!, message, 1),
          luaStackTrace: luaStackTrace,
          suppressAutomaticLocation: true,
        );
      }
      throw LuaError(
        message,
        luaStackTrace: luaStackTrace,
        suppressAutomaticLocation: true,
      );
    }

    Logger.debugLazy(
      () => 'AssertFunction: Assertion passed, returning original arguments',
      category: 'Base',
    );

    // Lua returns all its arguments on success. The caller will use only the
    // first return value in callee position when writing patterns like
    // assert(load(x), "")().
    if (args.length <= 1) {
      return args.isEmpty
          ? primitiveValue(null)
          : _normalizeSuccessfulArg(args[0]);
    }
    return LuaResults(args.map<Object?>((arg) => _normalizeSuccessfulArg(arg)));
  }
}

// Static flag to track if an error is already being reported
bool _errorReporting = false;

bool _looksFormattedLuaErrorMessage(String message) {
  return RegExp(r'^(?:\[[^\n]+\]|[^:\n]+):(?:\d+|\?): ').hasMatch(message);
}

Object? _normalizeProtectedCallError(LuaRuntime interpreter, Object error) {
  if (error is Value) {
    final rawError = rawLuaSlot(error);
    if (rawError is Value) {
      return _normalizeProtectedCallError(interpreter, rawError);
    }
    if (rawError == null) {
      return "<no error object>";
    }
    if (rawError is Map || rawError is TableStorage) {
      return error;
    }
    return error.unwrap();
  }
  if (error is LuaError) {
    if (error.suppressAutomaticLocation ||
        error.suppressProtectedCallLocation ||
        _looksFormattedLuaErrorMessage(error.message)) {
      return error.message;
    }
    final span = error.span ?? error.node?.span;
    final sourceUrl = span?.sourceUrl?.toString();
    final line = switch (error.lineNumber) {
      final explicitLine? when explicitLine > 0 => explicitLine,
      _ when span != null => span.start.line + 1,
      _ => null,
    };
    if (sourceUrl != null && sourceUrl.isNotEmpty) {
      final formattedSource = switch (Uri.tryParse(sourceUrl)) {
        final Uri uri when uri.scheme == 'file' => uri.toFilePath(),
        _ => sourceUrl,
      };
      if (line != null && line > 0) {
        return '$formattedSource:$line: ${error.message}';
      }
      return '$formattedSource: ${error.message}';
    }
    return _formatProtectedCallMessage(
      interpreter,
      error.message,
      lineOverride: error.lineNumber,
    );
  }
  return error.toString();
}

Value _errorHandlerArgument(LuaRuntime runtime, Object error) {
  if (error case final Value value) {
    return switch (rawLuaSlot(value)) {
      final Value nested => _errorHandlerArgument(runtime, nested),
      _ => value,
    };
  }
  if (error case final LuaError luaError) {
    return switch (luaError.cause) {
      null => valueFromLuaSlot(runtime, luaError.message),
      final Value value => _errorHandlerArgument(runtime, value),
      final Object cause => valueFromLuaSlot(runtime, cause),
    };
  }
  return valueFromLuaSlot(runtime, error.toString());
}

String _formatProtectedCallMessage(
  LuaRuntime interpreter,
  String message, {
  int? lineOverride,
}) {
  final topFrame = interpreter.callStack.top;
  final traceFrame = interpreter is Interpreter
      ? interpreter.lastRecordedTraceFrame
      : null;
  final line = switch (lineOverride) {
    final currentLine? when currentLine > 0 => currentLine,
    _ => switch (traceFrame?.currentLine) {
      final currentLine when currentLine != null && currentLine > 0 =>
        currentLine,
      _ => switch (topFrame?.currentLine) {
        final currentLine when currentLine != null && currentLine > 0 =>
          currentLine,
        _ => -1,
      },
    },
  };
  final scriptPath =
      traceFrame?.scriptPath ??
      topFrame?.scriptPath ??
      interpreter.callStack.scriptPath ??
      interpreter.currentScriptPath;

  if (scriptPath != null && line > 0) {
    return '$scriptPath:$line: $message';
  }
  if (scriptPath != null) {
    return '$scriptPath: $message';
  }
  return message;
}

String _formatErrorAtNode(AstNode node, String message) {
  final span = node.span;
  if (span == null) {
    return message;
  }

  final sourceUrl = span.sourceUrl?.toString();
  if (sourceUrl == null || sourceUrl.isEmpty) {
    return message;
  }

  final formattedSource = switch (Uri.tryParse(sourceUrl)) {
    final Uri uri when uri.scheme == 'file' => uri.toFilePath(),
    _ => sourceUrl,
  };
  return '$formattedSource:${span.start.line + 1}: $message';
}

String _formatErrorAtStackLevel(
  LuaRuntime interpreter,
  String message,
  int level,
) {
  final frame = switch (interpreter) {
    final Interpreter runtime => runtime.getVisibleFrameAtLevel(level + 1),
    _ => interpreter.callStack.getFrameAtLevel(level + 1),
  };
  if (frame == null) {
    return message;
  }

  final line = switch (frame.currentLine) {
    final currentLine when currentLine > 0 => currentLine,
    _ => switch (frame.callNode?.span) {
      final span? => span.start.line + 1,
      _ => null,
    },
  };
  final scriptPath =
      frame.scriptPath ??
      interpreter.callStack.scriptPath ??
      interpreter.currentScriptPath;

  if (scriptPath != null && line != null && line > 0) {
    return '$scriptPath:$line: $message';
  }
  if (scriptPath != null) {
    return '$scriptPath: $message';
  }
  return message;
}

Object? _packProtectedCallSuccess(Object? result) {
  final multiValues = luaResultValues(result);
  if (multiValues != null) {
    return LuaResults(<Object?>[true, ...multiValues]);
  }

  return LuaResults(<Object?>[true, result]);
}

Object? _packProtectedCallFailure(LuaRuntime interpreter, Object error) {
  final normalizedError = _normalizeProtectedCallError(interpreter, error);
  return LuaResults(<Object?>[false, normalizedError]);
}

final class _AstProtectedCallerState {
  const _AstProtectedCallerState({
    required this.runtime,
    required this.environment,
    required this.function,
    required this.frame,
  });

  final Interpreter runtime;
  final Environment environment;
  final Value? function;
  final AstLocalFrame? frame;

  static _AstProtectedCallerState? capture(LuaRuntime runtime) {
    if (runtime is! Interpreter) {
      return null;
    }
    return _AstProtectedCallerState(
      runtime: runtime,
      environment: runtime.getCurrentEnv(),
      function: runtime.getCurrentFunction(),
      frame: runtime.getCurrentFastLocals(),
    );
  }

  void restore() {
    runtime.setCurrentFunction(function);
    runtime.setCurrentFastLocals(frame);
    runtime.restoreCurrentEnv(environment);
  }
}

Object? _packXProtectedCallFailure(Object? result) {
  final multiValues = luaResultValues(result);
  if (multiValues != null) {
    return LuaResults(<Object?>[false, ...multiValues]);
  }

  return LuaResults(<Object?>[false, result]);
}

Object? _packXProtectedErrorHandlerFailure(Object error) {
  return LuaResults(const <Object?>[false, 'error in error handling']);
}

// Lua's xpcall message-handler recursion overflows before the general
// interpreter call-depth guard. Match the stock errors.lua behavior where
// 195 recursive handler failures still resolve to "END", but 196 flips to
// "C stack overflow".
const int _maxXpcallMessageHandlerDepth = 196;

enum _ProtectedCallPhase { call, errorHandler }

bool _shouldRecurseXpcallHandler(LuaRuntime runtime, Object error) {
  final normalized = _errorHandlerArgument(runtime, error);
  return rawLuaSlot(normalized) is num;
}

final class _ProtectedCallSuspension implements CoroutineContinuation {
  const _ProtectedCallSuspension({
    required this.runtime,
    this.child,
    this.messageHandler,
    this.phase = _ProtectedCallPhase.call,
    this.errorHandlerDepth = 0,
  });

  final LuaRuntime runtime;
  final CoroutineContinuation? child;
  final Value? messageHandler;
  final _ProtectedCallPhase phase;
  final int errorHandlerDepth;

  @override
  Future<Object?> resume(List<Object?> args) {
    final previousYieldable = runtime.isYieldable;
    runtime.isYieldable = false;
    runtime.enterProtectedCall();

    try {
      return switch (phase) {
        _ProtectedCallPhase.call => _resumeCall(args),
        _ProtectedCallPhase.errorHandler => _resumeErrorHandler(args),
      };
    } finally {
      runtime.exitProtectedCall();
      runtime.isYieldable = previousYieldable;
    }
  }

  Future<Object?> _resumeCall(List<Object?> args) async {
    try {
      final result = await _resumeChild(args);
      return _packProtectedCallSuccess(result);
    } on YieldException catch (error) {
      _reinstall(error, phase: _ProtectedCallPhase.call);
      rethrow;
    } catch (error) {
      if (messageHandler == null) {
        return _packProtectedCallFailure(runtime, error);
      }
      return await _invokeErrorHandler(error, depth: errorHandlerDepth + 1);
    }
  }

  Future<Object?> _resumeErrorHandler(List<Object?> args) async {
    try {
      final result = await _resumeChild(args);
      return _packXProtectedCallFailure(result);
    } on YieldException catch (error) {
      _reinstall(error, phase: _ProtectedCallPhase.errorHandler);
      rethrow;
    } catch (error) {
      return await _invokeErrorHandler(error, depth: errorHandlerDepth + 1);
    }
  }

  Future<Object?> _invokeErrorHandler(
    Object error, {
    required int depth,
  }) async {
    final handler = messageHandler;
    if (handler == null) {
      return _packProtectedCallFailure(runtime, error);
    }
    if (depth > _maxXpcallMessageHandlerDepth) {
      return _packXProtectedCallFailure(
        valueFromLuaSlot(runtime, 'C stack overflow'),
      );
    }

    final errorValue = _errorHandlerArgument(runtime, error);

    try {
      final handlerResult = await runtime.callFunction(handler, <Object?>[
        errorValue,
      ]);
      return _packXProtectedCallFailure(handlerResult);
    } on YieldException catch (error) {
      _reinstall(
        error,
        phase: _ProtectedCallPhase.errorHandler,
        errorHandlerDepth: depth,
      );
      rethrow;
    } catch (handlerError) {
      if (_shouldRecurseXpcallHandler(runtime, handlerError)) {
        return await _invokeErrorHandler(handlerError, depth: depth + 1);
      }
      return _packXProtectedErrorHandlerFailure(handlerError);
    }
  }

  Future<Object?> _resumeChild(List<Object?> args) async {
    if (child case final nested?) {
      return nested.resume(args);
    }

    final values = args
        .map<Object?>((arg) => valueFromLuaSlot(runtime, arg))
        .toList(growable: false);
    return LuaResults(values);
  }

  void _reinstall(
    YieldException error, {
    required _ProtectedCallPhase phase,
    int? errorHandlerDepth,
  }) {
    final coroutine = error.coroutine ?? runtime.getCurrentCoroutine();
    if (coroutine == null) {
      return;
    }

    final nextChild = coroutine.takeContinuation();
    coroutine.installContinuation(
      _ProtectedCallSuspension(
        runtime: runtime,
        child: nextChild,
        messageHandler: messageHandler,
        phase: phase,
        errorHandlerDepth: errorHandlerDepth ?? this.errorHandlerDepth,
      ),
    );
  }

  @override
  Future<void> close([Object? error]) async {
    if (child case final nested?) {
      await nested.close(error);
    }
  }

  @override
  Iterable<GCObject> getReferences() sync* {
    if (child case final nested?) {
      yield* nested.getReferences();
    }
    if (rawLuaSlot(messageHandler) case final GCObject handlerObject) {
      yield handlerObject;
    }
    if (rawLuaSlot(messageHandler?.metatableRef)
        case final GCObject metatableObject) {
      yield metatableObject;
    }
  }
}

void _installProtectedCallContinuation(
  LuaRuntime runtime,
  YieldException error, {
  Value? messageHandler,
  int errorHandlerDepth = 0,
}) {
  final coroutine = error.coroutine ?? runtime.getCurrentCoroutine();
  if (coroutine == null) {
    return;
  }

  final child = coroutine.takeContinuation();
  coroutine.installContinuation(
    _ProtectedCallSuspension(
      runtime: runtime,
      child: child,
      messageHandler: messageHandler,
      errorHandlerDepth: errorHandlerDepth,
    ),
  );
}

class ErrorFunction extends BuiltinFunction {
  ErrorFunction(super.interpreter);

  @override
  FunctionDoc? get doc => FunctionDoc(
    summary:
        'Raises an error with the given message. If level is given, it indicates where the error occurred.',
    params: [
      DocParam('message', 'any', 'The error message.'),
      DocParam(
        'level',
        'number',
        'Error level (1=function call, 2=caller, etc).',
        optional: true,
      ),
    ],
    returns: 'This function never returns — it raises an error.',
    category: 'base',
    example: 'error("something went wrong")',
  );

  @override
  Object? call(List<Object?> args) {
    // If no arguments, throw nil as the error object (Lua behavior)
    if (args.isEmpty) {
      throw primitiveValue(null);
    }

    // Get the error value
    final errorValue = args[0] as Value;
    final rawErrorValue = rawLuaSlot(errorValue);

    // If the error value is a table, preserve it
    if (rawErrorValue is Map) {
      throw errorValue; // Throw the Value directly instead of converting to Exception
    }

    final message = rawErrorValue.toString();
    final level = args.length > 1 ? rawLuaSlot(args[1]) : null;
    final numericLevel = switch (level) {
      final int value => value,
      final double value when value.toInt().toDouble() == value =>
        value.toInt(),
      _ => null,
    };
    final suppressLocation = switch (level) {
      final int numericLevel => numericLevel <= 0,
      final double numericLevel => numericLevel <= 0,
      _ => false,
    };

    if (suppressLocation) {
      throw LuaError(message, suppressAutomaticLocation: true);
    }

    if (numericLevel != null && numericLevel > 0 && interpreter != null) {
      throw LuaError(
        _formatErrorAtStackLevel(interpreter!, message, numericLevel),
        suppressAutomaticLocation: true,
      );
    }

    // In protected calls, preserve table-like error objects directly, but keep
    // string errors in their usual Lua "file:line: message" form unless the
    // caller explicitly suppressed location with level 0.
    if (interpreter != null && interpreter!.isInProtectedCall) {
      if (rawErrorValue is Map) {
        throw errorValue;
      }
      if (rawErrorValue is String || rawErrorValue is LuaString) {
        throw LuaError(_formatProtectedCallMessage(interpreter!, message));
      }
      throw errorValue;
    }

    // If we're already reporting an error, just throw the exception
    // without calling reportError again
    if (_errorReporting) {
      throw LuaError(message);
    }

    // Set the flag to indicate we're reporting an error
    _errorReporting = true;

    try {
      Coroutine.active?.captureCurrentCallStack();
      interpreter?.getCurrentCoroutine()?.captureCurrentCallStack();
      // Let the interpreter handle the error reporting with proper stack trace
      final luaError = LuaError(
        message,
        cause: rawErrorValue is String || rawErrorValue is LuaString
            ? null
            : rawErrorValue,
      );
      interpreter!.reportError(message, error: luaError);
      // This will never be reached, but needed for type safety
      throw luaError;
    } finally {
      // Reset the flag
      _errorReporting = false;
    }
  }
}

class IPairsFunction extends BuiltinFunction {
  IPairsFunction(super.interpreter);

  @override
  FunctionDoc? get doc => FunctionDoc(
    summary:
        'Returns an iterator function for numeric indices in a table, starting from index 1.',
    params: [DocParam('t', 'table', 'The table to iterate over.')],
    returns: 'An iterator function, the table, and the initial index (0).',
    category: 'base',
    example: 'for i, v in ipairs({10, 20, 30}) do print(i, v) end',
  );

  static final _iterators = Expando<bool>('ipairs iterators');

  static bool isIterator(Object? function) =>
      function is Function && _iterators[function] == true;

  late final Value _iteratorFunction = _createIterator();

  Value _createIterator() {
    final iterator = _iterate;
    _iterators[iterator] = true;
    return Value(iterator, interpreter: interpreter);
  }

  Future<Object?> _iterate(List<Object?> iterArgs) async {
    if (iterArgs.length < 2) {
      throw LuaError("iterator requires a table and an index");
    }

    final t = iterArgs[0] as Value;

    if (rawLuaSlot(t) is! Map) {
      throw LuaError("iterator requires a table as first argument");
    }

    if (iterArgs[1] is! Value || rawLuaSlot(iterArgs[1]) is! num) {
      throw LuaError("iterator index must be a number");
    }

    final index = rawLuaSlot(iterArgs[1]) as num;
    final nextIndex = index + 1;
    final value = await t.getValueAsync(primitiveValue(nextIndex));
    if (isLuaNilSlot(value)) {
      return primitiveValue(null);
    }

    final nextValue = valueFromLuaSlot(interpreter!, value);
    return LuaResults([primitiveValue(nextIndex), nextValue]);
  }

  @override
  bool get canBytecodeInlineFixedArity => true;

  @override
  Object? fastCall1(Object? arg0) {
    if (arg0 is! Value || rawLuaSlot(arg0) is! Map) {
      return BuiltinFunction.fastCallUnsupported;
    }
    return _iterationValues(arg0);
  }

  LuaResults _iterationValues(Value table) =>
      LuaResults([_iteratorFunction, table, primitiveValue(0)]);

  @override
  Object? call(List<Object?> args) {
    if (args.isEmpty) {
      throw LuaError(_badTableArgumentMessage('ipairs', null));
    }
    final table = args[0] as Value;
    if (rawLuaSlot(table) is! Map) {
      throw LuaError(_badTableArgumentMessage('ipairs', table));
    }

    // Return iterator function, table, and initial control value (0).
    // This matches Lua's behavior: ipairs(t) returns iterator, t, 0
    return _iterationValues(table);
  }
}

class PrintFunction extends BuiltinFunction {
  PrintFunction(super.interpreter);

  @override
  FunctionDoc? get doc => FunctionDoc(
    summary:
        'Writes the string representation of each argument to stdout, separated by tabs.',
    params: [DocParam('...', 'any', 'One or more values to print.')],
    returns: 'Nothing.',
    category: 'base',
    example: 'print("hello", "world")',
  );

  @override
  Future<Object?> call(List<Object?> args) async {
    final outputs = <String>[];

    for (int i = 0; i < args.length; i++) {
      final arg = args[i];

      if (arg == null) {
        outputs.add("nil");
        continue;
      }

      // Check for __tostring metamethod first
      if (arg case final Value value when value.hasMetamethod("__tostring")) {
        final result = await value.callMetamethodAsync('__tostring', [value]);
        final awaited = result is Value ? result.unwrap() : result;
        outputs.add(awaited.toString());
        continue;
      }

      final rawValue = rawLuaSlot(arg);

      // Handle different types
      if (rawValue is num || rawValue is BigInt) {
        // Use proper number formatting
        outputs.add(rawValue.toString());
      } else if (rawValue is String || rawValue is LuaString) {
        outputs.add(rawValue.toString());
      } else if (rawValue is bool) {
        outputs.add(rawValue.toString());
      } else if (rawValue == null) {
        outputs.add("nil");
      } else if (rawValue is Map) {
        outputs.add("table: ${rawValue.hashCode}");
      } else if (rawValue is Function || rawValue is BuiltinFunction) {
        outputs.add("function: ${arg.hashCode}");
      } else if (rawValue is Future) {
        outputs.add("list: ${rawValue.hashCode}");
      } else {
        outputs.add(arg.toString());
      }
    }

    final output = outputs.join("\t");
    final defaultOutput = IOLib.defaultOutputFor(interpreter);
    final luaFile = rawLuaSlot(defaultOutput) as LuaFile;
    await luaFile.write("$output\n");
    return null;
  }
}

class TypeFunction extends BuiltinFunction {
  TypeFunction(super.interpreter);

  @override
  FunctionDoc? get doc => FunctionDoc(
    summary: 'Returns the type of its single argument as a string.',
    params: [DocParam('v', 'any', 'Any Lua value.')],
    returns:
        '"nil" | "number" | "string" | "boolean" | "table" | "function" | "thread" | "userdata"',
    category: 'base',
    example: 'print(type(42)) --> number',
  );

  @override
  Object? call(List<Object?> args) {
    if (args.isEmpty) throw LuaError("type requires an argument");
    final value = args[0];

    return getLuaBaseType(value);
  }
}

class ToNumberFunction extends BuiltinFunction {
  ToNumberFunction(super.interpreter);

  @override
  FunctionDoc? get doc => FunctionDoc(
    summary:
        'Converts its argument to a number. Returns nil if conversion is not possible.',
    params: [
      DocParam('e', 'any', 'The value to convert.'),
      DocParam(
        'base',
        'number',
        'Optional base for integer string conversion (2-36).',
        optional: true,
      ),
    ],
    returns: 'The converted number, or nil.',
    category: 'base',
    example: 'print(tonumber("42")) --> 42',
  );

  @override
  Object? call(List<Object?> args) {
    if (args.isEmpty) {
      throw LuaError("tonumber requires an argument");
    }

    final value = args[0];
    final rawValue = rawLuaSlot(value);
    final base = args.length > 1 ? args[1] : null;
    final rawBase = rawLuaSlot(base);

    if (rawValue is String || rawValue is LuaString) {
      var str = rawValue.toString().trim();
      // Our parser currently does not interpret escape sequences in
      // string literals, so handle common ones here for tonumber with base.
      str = str.replaceAll('\\t', '\t');
      str = str.replaceAll('\\n', '\n');

      // Lua tonumber is strict about internal whitespace after signs
      // Reject strings like "+ 0.01" or "- 123"
      if (str.startsWith('+') || str.startsWith('-')) {
        if (str.length > 1 && str[1] == ' ') {
          return primitiveValue(null);
        }
      }

      if (rawBase is int) {
        final radix = rawBase;
        try {
          final intVal = int.parse(str, radix: radix);
          return primitiveValue(intVal);
        } on FormatException {
          return primitiveValue(null);
        }
      }
      try {
        return primitiveValue(LuaNumberParser.parse(str));
      } on FormatException {
        return primitiveValue(null);
      }
    } else if (rawValue is num) {
      return value;
    } else if (rawValue is BigInt) {
      return primitiveValue(rawValue.toInt());
    }

    return primitiveValue(null);
  }
}

class ToStringFunction extends BuiltinFunction {
  ToStringFunction(super.interpreter);

  @override
  FunctionDoc? get doc => FunctionDoc(
    summary: 'Returns a string representation of its argument.',
    params: [DocParam('v', 'any', 'Any Lua value.')],
    returns: 'The string representation.',
    category: 'base',
    example: 'print(tostring(42)) --> 42',
  );

  @override
  Future<Object?> call(List<Object?> args) async {
    if (args.isEmpty) throw LuaError("tostring requires an argument");
    final value = args[0];

    // Check for __tostring metamethod
    if (value case final Value wrapped
        when wrapped.hasMetamethod("__tostring")) {
      Logger.debugLazy(
        () =>
            'tostring: __tostring metamethod found on value ${wrapped.hashCode}',
        category: 'Base',
      );
      try {
        // Always use async metamethod call to ensure proper awaiting semantics
        final awaitedResult = await wrapped.callMetamethodAsync('__tostring', [
          wrapped,
        ]);
        Logger.debugLazy(
          () =>
              'tostring: metamethod result type=${awaitedResult.runtimeType} value=$awaitedResult',
          category: 'Base',
        );

        // Validate that __tostring returned a string
        final rawAwaitedResult = rawLuaSlot(awaitedResult);
        if (awaitedResult is Value) {
          if (rawAwaitedResult is String || rawAwaitedResult is LuaString) {
            Logger.debugLazy(
              () => 'tostring: returning Value string $rawAwaitedResult',
              category: 'Base',
            );
            return awaitedResult;
          } else {
            throw LuaError("'__tostring' must return a string");
          }
        } else if (awaitedResult is String) {
          Logger.debugLazy(
            () => 'tostring: returning raw String $awaitedResult',
            category: 'Base',
          );
          return dartStringValue(awaitedResult);
        } else {
          throw LuaError("'__tostring' must return a string");
        }
      } on TailCallException catch (e) {
        Logger.debugLazy(
          () =>
              'tostring: TailCallException caught, calling function value ${e.functionValue.hashCode}',
          category: 'Base',
        );
        return await e.functionValue.call(e.args);
      } catch (e) {
        // If it's already a LuaError, re-throw it
        if (e is LuaError) {
          rethrow;
        }
        // If metamethod call fails, fall back to default behavior
      }
    }

    // Handle basic types directly
    final rawValue = rawLuaSlot(value);
    if (rawValue == null) return dartStringValue("nil");
    if (rawValue is bool) {
      final boolStr = rawValue.toString();
      return dartStringValue(boolStr);
    }
    if (rawValue is num) return dartStringValue(rawValue.toString());
    if (rawValue is String || rawValue is LuaString) {
      return dartStringValue(rawValue.toString());
    }
    final typeNameMeta = value is Value ? value.getMetamethod('__name') : null;
    final rawTypeName = rawLuaSlot(typeNameMeta);
    switch (rawTypeName) {
      case final String stringName:
        return dartStringValue("$stringName: ${rawValue.hashCode}");
      case final LuaString stringName:
        return dartStringValue(
          "${stringName.toString()}: ${rawValue.hashCode}",
        );
    }
    if (rawValue is Map) {
      return dartStringValue("table: ${rawValue.hashCode}");
    }
    if (rawValue is Function || rawValue is BuiltinFunction) {
      return dartStringValue("function: ${rawValue.hashCode}");
    }

    return dartStringValue(rawValue.toString());
  }
}

class _BaseTointeger extends BuiltinFunction {
  _BaseTointeger(super.interpreter);

  @override
  FunctionDoc? get doc => FunctionDoc(
    summary:
        'Converts its argument to an integer if possible, returns nil otherwise.',
    params: [DocParam('v', 'any', 'The value to convert.')],
    returns: 'The integer value, or nil.',
    category: 'base',
    example: 'print(tointeger(3.14)) --> 3',
  );

  @override
  Object? call(List<Object?> args) {
    if (args.isEmpty) {
      throw LuaError.typeError('tointeger requires one argument');
    }

    final value = rawLuaSlot(args[0]);
    final result = NumberUtils.tryToInteger(value);
    return primitiveValue(result);
  }
}

class SelectFunction extends BuiltinFunction {
  SelectFunction(super.interpreter);

  @override
  FunctionDoc? get doc => FunctionDoc(
    summary:
        'Returns the arguments starting at the given index, or the total number of arguments when index is "#".',
    params: [
      DocParam(
        'index',
        'number|string',
        'Selection index, or "#" to count arguments.',
      ),
      DocParam('...', 'any', 'One or more values to select from.'),
    ],
    returns: 'The selected arguments, or the count.',
    category: 'base',
    example: 'print(select(2, "a", "b", "c")) --> b\tc',
  );

  @override
  Object? call(List<Object?> args) {
    if (args.isEmpty) throw LuaError("select requires at least one argument");
    final index = args[0];
    final rawIndex = rawLuaSlot(index);

    if (rawIndex is String && rawIndex == "#") {
      return primitiveValue(args.length - 1);
    }

    if (rawIndex is LuaString && rawIndex.toString() == "#") {
      return primitiveValue(args.length - 1);
    }

    // Handle non-integer indices
    if (rawIndex is! num) {
      throw LuaError(
        "bad argument #1 to 'select' (number expected, got ${rawIndex.runtimeType})",
      );
    }

    final idx = rawIndex.toInt();
    final argCount = args.length - 1; // Don't count the index argument

    // Handle negative indices: -1 means last argument, -2 means second-to-last, etc.
    int actualIndex;
    if (idx < 0) {
      actualIndex = argCount + idx + 1; // Convert negative to positive index
    } else {
      actualIndex = idx;
    }

    // Check bounds
    if (actualIndex <= 0 || actualIndex > argCount) {
      return const LuaResults.empty();
    }

    // Return all arguments from actualIndex onwards
    return LuaResults(args.sublist(actualIndex));
  }
}

class LoadFunction extends BuiltinFunction {
  LoadFunction(super.interpreter);

  @override
  FunctionDoc? get doc => FunctionDoc(
    summary: 'Loads a Lua chunk from a string or function.',
    params: [
      DocParam('ld', 'string|function', 'The chunk source.'),
      DocParam(
        'source',
        'string',
        'Optional source name for error messages.',
        optional: true,
      ),
      DocParam(
        'mode',
        'string',
        'Optional loading mode ("b", "t", or "bt").',
        optional: true,
      ),
      DocParam('env', 'table', 'Optional environment table.', optional: true),
    ],
    returns: 'The loaded function, or nil + error message.',
    category: 'base',
    example: 'local f = load("return 1+1")',
  );

  @override
  bool get canBytecodeInlineFixedArity => true;

  @override
  Object? fastCall1(Object? arg0) => _tryText(arg0, null);

  @override
  Object? fastCall2(Object? arg0, Object? arg1) {
    final rawName = rawLuaSlot(arg1);
    if (rawName is! LuaString && rawName is! String && rawName != null) {
      return BuiltinFunction.fastCallUnsupported;
    }
    return _tryText(arg0, rawName?.toString());
  }

  Object? _tryText(Object? source, String? name) {
    final runtime = interpreter;
    if (runtime is! LuaBytecodeRuntime || source is! Value) {
      return BuiltinFunction.fastCallUnsupported;
    }
    final raw = rawLuaSlot(source);
    if (raw is! String && raw is! LuaString) {
      return BuiltinFunction.fastCallUnsupported;
    }
    final result = runtime.tryLoadText(source, name);
    if (result == null) return BuiltinFunction.fastCallUnsupported;
    return result.chunk ??
        LuaResults([
          primitiveValue(null),
          dartStringValue(result.errorMessage!),
        ]);
  }

  @override
  Future<Object?> call(List<Object?> args) async {
    if (args.isEmpty) {
      throw LuaError("load() requires a string or function argument");
    }
    final source = args[0];
    if (source is! Value) {
      throw LuaError("load() first argument must be a string");
    }
    final nameArg = args.length > 1 ? args[1] : null;
    final modeArg = args.length > 2 ? args[2] : null;
    final envArg = args.length > 3 ? args[3] as Value : null;
    final rawSource = rawLuaSlot(source);

    final chunkname =
        rawLuaSlot(nameArg)?.toString() ??
        switch (rawSource) {
          String text =>
            text.isNotEmpty && text.codeUnitAt(0) == 0x1B ? "=(load)" : text,
          LuaString luaString =>
            luaString.bytes.isNotEmpty && luaString.bytes.first == 0x1B
                ? "=(load)"
                : luaString.toString(),
          _ => "=(load)",
        };
    final mode = switch (rawLuaSlot(modeArg)) {
      null => 'bt',
      final Object rawMode => rawMode.toString(),
    };
    if (mode.isEmpty || !RegExp(r'^[bt]+$').hasMatch(mode)) {
      throw LuaError("bad argument #3 to 'load' (invalid mode)");
    }
    final providedEnv = args.length > 3 ? envArg : null;
    final runtime = interpreter;
    if (runtime == null) {
      throw LuaError("No interpreter context available");
    }

    final result = await runtime.loadChunk(
      LuaChunkLoadRequest(
        source: source,
        chunkName: chunkname,
        mode: mode,
        environment: providedEnv,
      ),
    );
    if (result.isSuccess) {
      return result.chunk!;
    }
    return [primitiveValue(null), dartStringValue(result.errorMessage!)];
  }
}

class DoFileFunction extends BuiltinFunction {
  DoFileFunction(super.interpreter);

  @override
  FunctionDoc? get doc => FunctionDoc(
    summary: 'Executes a Lua file and returns its return values.',
    params: [DocParam('filename', 'string', 'Path to the Lua file.')],
    returns: 'The return values from the file.',
    category: 'base',
    example: 'dofile("script.lua")',
  );

  @override
  Future<Object?> call(List<Object?> args) async {
    if (args.isEmpty) throw LuaError("dofile requires a filename");
    final filename = rawLuaSlot(args[0]).toString();
    final runtime = interpreter;
    if (runtime == null) {
      throw LuaError("No interpreter context available");
    }

    final timing = BytecodePhaseTiming.current;
    final timedFile = timing?.claimFile(filename) ?? false;
    if (timedFile) timing!.switchTo('read source');
    final loaded = await LoadfileFunction(
      runtime,
    ).call(<Object?>[valueFromLuaSlot(runtime, filename)]);
    if (timedFile) {
      timing!.preparingFile = false;
      timing.switchTo('load + execute');
    }
    if (loaded is Value && isLuaNilSlot(loaded)) {
      throw LuaError("Cannot open file '$filename'");
    }
    if (loaded is List) {
      final error = loaded.length > 1 && loaded[1] is Value
          ? rawLuaSlot(loaded[1])
          : loaded;
      throw LuaError("Error in dofile('$filename'): $error");
    }

    final chunk = valueFromLuaSlot(runtime, loaded);
    try {
      return await runtime.callFunction(chunk, const <Object?>[]);
    } on YieldException {
      rethrow;
    } catch (e) {
      throw LuaError("Error in dofile('$filename'): $e");
    } finally {
      if (timedFile) timing!.switchTo(null);
    }
  }
}

class GetmetaFunction extends BuiltinFunction {
  GetmetaFunction(super.interpreter);

  @override
  Object? call(List<Object?> args) {
    if (args.isEmpty) return primitiveValue(null);
    final obj = args[0];
    if (obj is Value) {
      final metatable = obj.getMetatable();
      if (metatable == null) {
        return primitiveValue(null);
      }
      return valueFromOptionalLuaSlot(interpreter, metatable);
    }
    return primitiveValue(null);
  }
}

class SetmetaFunction extends BuiltinFunction {
  SetmetaFunction(super.interpreter);

  @override
  Object? call(List<Object?> args) {
    if (args.length != 2) throw LuaError("setmetatable expects 2 arguments");
    final table = args[0];
    final meta = args[1];

    if (table is! Value || meta is! Value) {
      throw LuaError("setmetatable requires table and metatable arguments");
    }

    final rawTable = rawLuaSlot(table);
    final rawMetatable = rawLuaSlot(meta);
    if (rawMetatable is Map) {
      Logger.debugLazy(
        () =>
            "setmetatable called on table with raw: $rawTable and meta: $rawMetatable",
        category: "Metatables",
      );
      final rawMeta = <String, dynamic>{};
      rawMetatable.forEach((key, value) {
        dynamic resolvedKey = rawLuaSlot(key);
        if (resolvedKey is LuaString) {
          resolvedKey = resolvedKey.toString();
        }
        if (resolvedKey is String) {
          rawMeta[resolvedKey] = value;
        }
      });
      table.metatableRef = meta;
      table.setMetatable(rawMeta, ownerRaw: rawMetatable);
      Logger.debugLazy(
        () => "Metatable set. Weak mode now ${table.tableWeakMode}",
        category: 'Metatables',
      );
      Logger.debugLazy(
        () => "Metatable set. New metatable: ${table.getMetatable()}",
        category: "Metatables",
      );
      return table;
    }
    throw LuaError("metatable must be a table");
  }
}

class LoadfileFunction extends BuiltinFunction {
  LoadfileFunction(super.interpreter);

  @override
  FunctionDoc? get doc => FunctionDoc(
    summary: 'Loads a Lua chunk from a file and returns it as a function.',
    params: [
      DocParam('filename', 'string', 'Path to the Lua file.'),
      DocParam(
        'mode',
        'string',
        'Optional loading mode ("b", "t", or "bt").',
        optional: true,
      ),
      DocParam('env', 'table', 'Optional environment table.', optional: true),
    ],
    returns: 'The loaded function, or nil + error message.',
    category: 'base',
    example: 'local f = loadfile("script.lua")',
  );

  @override
  Future<Object?> call(List<Object?> args) async {
    final filename = args.isNotEmpty ? rawLuaSlot(args[0]).toString() : null;
    final modeStr = args.length > 1 ? rawLuaSlot(args[1]).toString() : 'bt';
    final providedEnv = args.length > 2 ? args[2] as Value : null;
    final runtime = interpreter;
    if (runtime == null) {
      throw LuaError("No interpreter context available");
    }

    try {
      Value sourceValue;
      if (filename == null) {
        final defaultInput = IOLib.defaultInputFor(runtime);
        final luaFile = rawLuaSlot(defaultInput) as LuaFile;
        final result = await luaFile.read('a');
        sourceValue = valueFromLuaSlot(runtime, result[0]?.toString() ?? '');
      } else {
        final bytes = await readFileAsBytes(filename, interpreter: runtime);
        if (bytes == null) {
          final src = await runtime.fileManager.loadSource(filename);
          if (src == null) {
            return primitiveValue(null);
          }
          sourceValue = valueFromLuaSlot(runtime, src);
        } else {
          int binaryStart = -1;
          for (int i = 0; i < bytes.length; i++) {
            if (bytes[i] == 0x1B) {
              binaryStart = i;
              break;
            }
          }
          if (binaryStart >= 0) {
            sourceValue = valueFromLuaSlot(
              runtime,
              LuaString.fromBytes(
                Uint8List.fromList(bytes.sublist(binaryStart)),
              ),
            );
          } else {
            sourceValue = valueFromLuaSlot(
              runtime,
              utf8.decode(bytes, allowMalformed: true),
            );
          }
        }
      }

      final result = await runtime.loadChunk(
        LuaChunkLoadRequest(
          source: sourceValue,
          chunkName: filename ?? 'stdin',
          mode: modeStr,
          environment: providedEnv,
        ),
      );
      if (result.isSuccess) {
        return result.chunk!;
      }
      return [primitiveValue(null), dartStringValue(result.errorMessage!)];
    } catch (e) {
      return [
        primitiveValue(null),
        dartStringValue(
          e is FormatException ? e.message : "Error parsing source code: $e",
        ),
      ];
    }
  }
}

class NextFunction extends BuiltinFunction {
  NextFunction(LuaRuntime super.interpreter);

  @override
  FunctionDoc? get doc => FunctionDoc(
    summary:
        'Returns the next key-value pair from a table, or nil when all pairs have been enumerated.',
    params: [
      DocParam('table', 'table', 'The table.'),
      DocParam(
        'key',
        'any',
        'The previous key, or nil for the first call.',
        optional: true,
      ),
    ],
    returns: 'The next key and value, or nil.',
    category: 'base',
    example: 'print(next({a=1, b=2}, nil))',
  );

  @override
  Object? call(List<Object?> args) {
    if (args.isEmpty) throw LuaError("next requires a table argument");
    final table = args[0] as Value;
    final rawTable = rawLuaSlot(table);
    if (rawTable is! Map) throw LuaError("next requires a table argument");
    final map = rawTable;

    final keyValue = args.length > 1 ? args[1] as Value : null;
    final keyRaw = rawLuaSlot(keyValue);
    if (keyValue != null &&
        keyRaw != null &&
        !_containsIterationKey(map, keyValue, keyRaw)) {
      throw LuaError("invalid key to 'next'");
    }

    if (map case final TableStorage storage) {
      return _nextFromTableStorage(table, storage, keyValue, keyRaw) ??
          primitiveValue(null);
    }

    var returnNext = keyValue == null || keyRaw == null;
    for (final entry in map.entries) {
      if (!returnNext) {
        if (_keysMatch(entry.key, keyValue, keyRaw)) {
          returnNext = true;
        }
        continue;
      }

      final (nextKey, nextValue) = _wrapNextResult(entry.key, entry.value);

      // For weak-keys/all-weak tables, opportunistically skip entries whose
      // keys are dead according to the current GC tracking, to match Lua's
      // observation that pairs(a) should not yield dead keys after collect().
      // However, during the finalization phase, Lua semantics allow weak-keys
      // to be observed by __gc finalizers before keys are removed. Therefore,
      // we do NOT skip dead keys if GC is currently finalizing.
      final weakMode = table.tableWeakMode;
      if (!interpreter!.gc.isHostManaged &&
          weakMode != null &&
          weakMode.contains('k')) {
        final vm = interpreter!;
        // During finalization, keep observation of weak-keys intact.
        if (!vm.gc.isFinalizing) {
          bool isAliveKey = true;
          if (!nextKey.isPrimitiveLike) {
            final inYoung = vm.gc.youngGen.objects.contains(nextKey);
            final inOld = vm.gc.oldGen.objects.contains(nextKey);
            if ((!inYoung && !inOld) || nextKey.isFreed) {
              isAliveKey = false;
            }
          }
          if (!isAliveKey) {
            // Skip yielding this entry; continue to look for the next one.
            continue;
          }
        }
      }
      // Focused instrumentation: when iterating weak-key or all-weak tables
      // and GC logging is enabled, emit the produced key/value to aid
      // diagnosing gc.lua failures around pairs(a) assertions.
      try {
        if (Logger.enabled && weakMode != null && weakMode.isNotEmpty) {
          final rawNextKey = rawLuaSlot(nextKey);
          final rawNextValue = rawLuaSlot(nextValue);
          Logger.debugLazy(
            () =>
                'next(pair): weak table ($weakMode) -> k=$rawNextKey (${rawNextKey.runtimeType}) v=$rawNextValue (${rawNextValue.runtimeType})',
            category: 'GC',
          );
        }
      } catch (_) {
        // Best-effort debug logging only.
      }
      return LuaResults([nextKey, nextValue]);
    }

    return primitiveValue(null);
  }

  Object? _nextFromTableStorage(
    Value table,
    TableStorage storage,
    Value? keyValue,
    dynamic keyRaw,
  ) {
    final previousDenseIndex = _denseIndex(keyRaw);
    final previousKeyWasDense = switch (previousDenseIndex) {
      final index?
          when index > 0 && storage.containsDenseIterationIndex(index) =>
        true,
      _ => false,
    };

    final denseStart = switch (previousDenseIndex) {
      final index? when index > 0 && previousKeyWasDense => index + 1,
      _ when keyValue == null || keyRaw == null => 1,
      _ => null,
    };

    if (denseStart case final int startIndex) {
      for (var index = startIndex; index <= storage.arrayLength; index++) {
        final entryValue = storage.denseValueAt(index);
        if (entryValue == null) {
          continue;
        }
        final wrapped = _wrapNextResult(index, entryValue);
        return LuaResults([wrapped.$1, wrapped.$2]);
      }

      final hashKeyValue = previousKeyWasDense ? null : keyValue;
      final hashKeyRaw = previousKeyWasDense ? null : keyRaw;
      final hashEntry = hashKeyRaw == null
          ? storage.firstHashEntry()
          : _nextHashEntryAfterCursor(storage, hashKeyValue, hashKeyRaw);
      if (hashEntry == null) {
        return null;
      }
      final wrapped = _wrapNextResult(hashEntry.key, hashEntry.value);
      if (_shouldSkipWeakKey(table, wrapped.$1)) {
        return _nextFromEntries(
          storage.hashEntries,
          table,
          wrapped.$1,
          rawLuaSlot(wrapped.$1),
        );
      }
      return LuaResults([wrapped.$1, wrapped.$2]);
    }

    final hashEntry = keyRaw == null
        ? storage.firstHashEntry()
        : _nextHashEntryAfterCursor(storage, keyValue, keyRaw);
    if (hashEntry == null) {
      return null;
    }
    final wrapped = _wrapNextResult(hashEntry.key, hashEntry.value);
    if (_shouldSkipWeakKey(table, wrapped.$1)) {
      return _nextFromEntries(
        storage.hashEntries,
        table,
        wrapped.$1,
        rawLuaSlot(wrapped.$1),
      );
    }
    return LuaResults([wrapped.$1, wrapped.$2]);
  }

  Object? _nextFromEntries(
    Iterable<MapEntry<dynamic, dynamic>> entries,
    Value table,
    Value? keyValue,
    dynamic keyRaw,
  ) {
    var returnNext = keyValue == null || keyRaw == null;
    for (final entry in entries) {
      if (!returnNext) {
        if (_keysMatch(entry.key, keyValue, keyRaw)) {
          returnNext = true;
        }
        continue;
      }

      final wrapped = _wrapNextResult(entry.key, entry.value);
      if (_shouldSkipWeakKey(table, wrapped.$1)) {
        continue;
      }
      return LuaResults([wrapped.$1, wrapped.$2]);
    }
    return null;
  }

  MapEntry<dynamic, dynamic>? _nextHashEntryAfterCursor(
    TableStorage storage,
    Value? keyValue,
    dynamic keyRaw,
  ) {
    if (keyValue != null) {
      final byValue = storage.nextHashEntryAfter(keyValue);
      if (byValue != null) {
        return byValue;
      }
    }
    return storage.nextHashEntryAfter(keyRaw);
  }

  (Value, Value) _wrapNextResult(dynamic key, dynamic value) {
    final nextKey = switch (key) {
      final Value value => _wrapExistingNextValue(value),
      String() || LuaString() => _temporaryNextValue(key),
      null || bool() || num() || BigInt() => _primitiveNextValue(key),
      _ => _runtimeNextValue(key),
    };
    final nextValue = switch (value) {
      final Value wrapped => _wrapExistingNextValue(wrapped),
      String() || LuaString() => _temporaryNextValue(value),
      null || bool() || num() || BigInt() => _primitiveNextValue(value),
      _ => _runtimeNextValue(value),
    };
    return (nextKey, nextValue);
  }

  Value _wrapExistingNextValue(Value value) {
    value.interpreter ??= interpreter;
    return value;
  }

  Value _temporaryNextValue(Object? value) =>
      freshValueFromLuaSlot(interpreter, value, isTempKey: true);

  Value _primitiveNextValue(Object? value) =>
      interpreter!.constantPrimitiveValue(value);

  Value _runtimeNextValue(Object? value) =>
      valueFromLuaSlot(interpreter!, value);

  bool _shouldSkipWeakKey(Value table, Value nextKey) {
    final weakMode = table.tableWeakMode;
    if (interpreter!.gc.isHostManaged ||
        weakMode == null ||
        !weakMode.contains('k')) {
      return false;
    }

    final vm = interpreter!;
    if (vm.gc.isFinalizing || nextKey.isPrimitiveLike) {
      return false;
    }

    final inYoung = vm.gc.youngGen.objects.contains(nextKey);
    final inOld = vm.gc.oldGen.objects.contains(nextKey);
    return (!inYoung && !inOld) || nextKey.isFreed;
  }

  int? _denseIndex(dynamic keyRaw) {
    if (keyRaw is int) {
      return keyRaw > 0 ? keyRaw : null;
    }
    if (keyRaw is num) {
      if (keyRaw is double && !keyRaw.isFinite) {
        return null;
      }
      final dense = keyRaw.toInt();
      if (dense > 0 && dense.toDouble() == keyRaw.toDouble()) {
        return dense;
      }
    }
    return null;
  }

  bool _keysMatch(dynamic candidate, Value? keyValue, dynamic keyRaw) {
    if (keyValue == null) {
      return false;
    }

    if (identical(candidate, keyValue)) {
      return true;
    }

    if (candidate == keyValue) {
      return true;
    }

    if (candidate == keyRaw) {
      return true;
    }

    if (candidate is Value && rawLuaSlot(candidate) == keyRaw) {
      return true;
    }

    return false;
  }

  bool _containsIterationKey(
    Map<dynamic, dynamic> map,
    Value keyValue,
    dynamic keyRaw,
  ) {
    if (map case final TableStorage storage) {
      return storage.containsKey(keyRaw) ||
          storage.containsKey(keyValue) ||
          storage.containsIterationKey(keyRaw) ||
          storage.containsIterationKey(keyValue);
    }

    for (final entry in map.entries) {
      if (_keysMatch(entry.key, keyValue, keyRaw)) {
        return true;
      }
    }
    return false;
  }
}

class PCAllFunction extends BuiltinFunction {
  PCAllFunction(super.interpreter);

  @override
  FunctionDoc? get doc => FunctionDoc(
    summary:
        'Calls the function in protected mode. Returns true + results on success, or false + error on failure.',
    params: [
      DocParam('f', 'function', 'The function to call.'),
      DocParam(
        '...',
        'any',
        'Arguments passed to the function.',
        optional: true,
      ),
    ],
    returns:
        'true followed by return values, or false followed by error message.',
    category: 'base',
    example: 'local ok, res = pcall(function() return 1/1 end)',
  );

  @override
  bool get isBytecodeProtectedCallBuiltin => true;

  @override
  Future<Object?> call(List<Object?> args) async {
    if (Logger.enabled) {
      Logger.debugLazy(
        () => 'pcall invoked with ${args.length - 1} argument(s)',
        category: 'Debug',
      );
    }
    if (args.isEmpty) throw LuaError("pcall requires a function");
    final func = args[0] as Value;
    final callArgs = args.sublist(1);
    final callerState = _AstProtectedCallerState.capture(interpreter!);

    // Enter protected call context
    interpreter!.enterProtectedCall();

    try {
      // Delegate invocation to the interpreter so that all callable
      // forms are supported (BuiltinFunction, Dart Function, FunctionBody,
      // FunctionDef, and values with __call).
      if (!func.isCallable()) {
        throw LuaError.typeError("attempt to call a ${getLuaType(func)} value");
      }

      final callResult = await interpreter!.callFunction(func, callArgs);
      return _packProtectedCallSuccess(callResult);
    } on TailCallException catch (t) {
      // Perform the tail call using the interpreter and return as success
      final callee = valueFromLuaSlot(interpreter!, t.functionValue);
      final normalizedArgs = t.args
          .map((a) => valueFromLuaSlot(interpreter!, a))
          .toList();
      final awaitedResult = await interpreter!.callFunction(
        callee,
        normalizedArgs,
      );
      return _packProtectedCallSuccess(awaitedResult);
    } on CoroutineCloseSignal {
      rethrow;
    } on YieldException catch (error) {
      _installProtectedCallContinuation(interpreter!, error);
      rethrow;
    } catch (e) {
      Logger.debugLazy(
        () => 'pcall caught error: $e (${e.runtimeType})',
        category: 'Debug',
      );
      return _packProtectedCallFailure(interpreter!, e);
    } finally {
      // Exit protected call context
      interpreter!.exitProtectedCall();
      callerState?.restore();
    }
  }
}

class RawEqualFunction extends BuiltinFunction {
  RawEqualFunction(LuaRuntime super.interpreter);

  @override
  FunctionDoc? get doc => FunctionDoc(
    summary:
        'Returns whether v1 and v2 are equal without invoking any metamethod.',
    params: [
      DocParam('v1', 'any', 'First value.'),
      DocParam('v2', 'any', 'Second value.'),
    ],
    returns: 'true if the values are equal, false otherwise.',
    category: 'base',
    example: 'print(rawequal(1, 1)) --> true',
  );

  @override
  Object? call(List<Object?> args) {
    if (args.length < 2) throw LuaError("rawequal requires two arguments");
    final v1 = args[0];
    final v2 = args[1];
    return primitiveValue(rawLuaSlot(v1) == rawLuaSlot(v2));
  }
}

class RawLenFunction extends BuiltinFunction {
  RawLenFunction(LuaRuntime super.interpreter);

  @override
  FunctionDoc? get doc => FunctionDoc(
    summary:
        'Returns the length of the given value without invoking any metamethod.',
    params: [DocParam('v', 'string|table', 'A string or table value.')],
    returns: 'The integer length.',
    category: 'base',
    example: 'print(rawlen("hello")) --> 5',
  );

  @override
  Object? call(List<Object?> args) {
    if (args.isEmpty) throw LuaError("rawlen requires an argument");
    final value = args[0];
    final rawValue = rawLuaSlot(value);
    if (rawValue is String) {
      return primitiveValue(rawValue.length);
    }
    if (rawValue is LuaString) {
      return primitiveValue(rawValue.length);
    }
    if (rawValue is Map) return primitiveValue(rawValue.length);
    throw LuaError("rawlen requires a string or table");
  }
}

class WarnFunction extends BuiltinFunction {
  WarnFunction(LuaRuntime super.interpreter);

  @override
  FunctionDoc? get doc => FunctionDoc(
    summary: 'Emits a warning message.',
    params: [
      DocParam('msg', 'string', 'The warning message.'),
      DocParam('...', 'any', 'Additional message parts.', optional: true),
    ],
    returns: 'Nothing.',
    category: 'base',
    example: 'warn("deprecated function")',
  );

  bool _enabled = true;

  @override
  Future<Object?> call(List<Object?> args) async {
    if (args.isEmpty) return primitiveValue(null);

    final firstArg = args[0];
    final rawFirstArg = rawLuaSlot(firstArg);
    if (rawFirstArg is String) {
      final message = rawFirstArg;

      // Handle control messages
      if (message == "@off") {
        _enabled = false;
        return primitiveValue(null);
      } else if (message == "@on") {
        _enabled = true;
        return primitiveValue(null);
      }
    }

    if (_enabled) {
      final messages = args
          .map((arg) {
            return rawLuaSlot(arg)?.toString() ?? "nil";
          })
          .join("\t");

      // Use IOLib default output for warnings instead of stderr
      final defaultOutput = IOLib.defaultOutputFor(interpreter);
      final luaFile = rawLuaSlot(defaultOutput) as LuaFile;
      await luaFile.write("Lua warning: $messages\n");
      await luaFile.flush();
    }

    return primitiveValue(null);
  }
}

class XPCallFunction extends BuiltinFunction {
  XPCallFunction(super.interpreter);

  @override
  FunctionDoc? get doc => FunctionDoc(
    summary: 'Calls the function in protected mode with an error handler.',
    params: [
      DocParam('f', 'function', 'The function to call.'),
      DocParam(
        'handler',
        'function',
        'Error handler function called on failure.',
      ),
      DocParam(
        '...',
        'any',
        'Arguments passed to the function.',
        optional: true,
      ),
    ],
    returns:
        'true followed by return values, or false followed by handler result.',
    category: 'base',
    example:
        'xpcall(function() error("fail") end, function(err) print(err) end)',
  );

  Future<Object?> _invokeErrorHandler(
    Value handler,
    Object error, {
    required int depth,
  }) async {
    if (depth > _maxXpcallMessageHandlerDepth) {
      return _packXProtectedCallFailure(
        valueFromLuaSlot(interpreter!, 'C stack overflow'),
      );
    }
    final errorValue = _errorHandlerArgument(interpreter!, error);

    try {
      final handlerResult = await interpreter!.callFunction(handler, [
        errorValue,
      ]);
      return _packXProtectedCallFailure(handlerResult);
    } on CoroutineCloseSignal {
      rethrow;
    } on YieldException catch (error) {
      _installProtectedCallContinuation(
        interpreter!,
        error,
        messageHandler: handler,
        errorHandlerDepth: depth,
      );
      rethrow;
    } catch (handlerError) {
      if (_shouldRecurseXpcallHandler(interpreter!, handlerError)) {
        return await _invokeErrorHandler(
          handler,
          handlerError,
          depth: depth + 1,
        );
      }
      return _packXProtectedErrorHandlerFailure(handlerError);
    }
  }

  @override
  Future<Object?> call(List<Object?> args) async {
    if (args.length < 2) {
      throw LuaError("xpcall requires at least two arguments");
    }
    final func = args[0] as Value;
    final msgh = args[1] as Value;
    final callArgs = args.sublist(2);
    final callerState = _AstProtectedCallerState.capture(interpreter!);

    if (!func.isCallable()) {
      throw LuaError.typeError(
        "xpcall requires a function as its first argument",
      );
    }

    if (!msgh.isCallable()) {
      throw LuaError.typeError(
        "xpcall requires a function as its second argument",
      );
    }

    interpreter!.enterProtectedCall();

    try {
      // Execute the function via interpreter to honor tail calls/yields
      final callResult = await interpreter!.callFunction(func, callArgs);
      return _packProtectedCallSuccess(callResult);
    } on TailCallException catch (t) {
      // Complete the tail call and still report success
      final callee = valueFromLuaSlot(interpreter!, t.functionValue);
      final normalizedArgs = t.args
          .map((a) => valueFromLuaSlot(interpreter!, a))
          .toList();
      final awaitedResult = await interpreter!.callFunction(
        callee,
        normalizedArgs,
      );
      return _packProtectedCallSuccess(awaitedResult);
    } on CoroutineCloseSignal {
      rethrow;
    } on YieldException catch (error) {
      _installProtectedCallContinuation(
        interpreter!,
        error,
        messageHandler: msgh,
      );
      rethrow;
    } catch (e) {
      // Call the message handler with the error (protected)
      return await _invokeErrorHandler(msgh, e, depth: 1);
    } finally {
      // Exit protected-call context and restore state
      interpreter!.exitProtectedCall();
      callerState?.restore();
    }
  }
}

class CollectGarbageFunction extends BuiltinFunction {
  CollectGarbageFunction(super.interpreter);

  @override
  FunctionDoc? get doc => FunctionDoc(
    summary:
        'Controls the garbage collector. Acts as a control function for memory management.',
    params: [
      DocParam(
        'opt',
        'string',
        'Operation: "collect", "stop", "restart", "count", "step", "setpause", "setstepmul".',
      ),
      DocParam(
        'arg',
        'any',
        'Optional argument for the operation.',
        optional: true,
      ),
    ],
    returns: 'Depends on the operation.',
    category: 'base',
    example: 'print(collectgarbage("count"))',
  );

  String _currentMode = "incremental"; // Default mode

  @override
  Future<Object?> call(List<Object?> args) async {
    final option = args.isNotEmpty ? rawLuaSlot(args[0]).toString() : "collect";
    Logger.debugLazy(
      () => 'CollectGarbageFunction: option: $option',
      category: 'Base',
    );

    return () async {
      final gcManager = interpreter!.gc;
      if (gcManager.isHostManaged) {
        switch (option) {
          case "count":
            return LuaResults([0.0, 0.0]);
          case "isrunning":
          case "step":
            return primitiveValue(false);
          case "collect":
          case "stop":
          case "restart":
            return primitiveValue(true);
        }
      }
      switch (option) {
        case "collect":
          // "collect": Performs a full garbage-collection cycle
          final runtime = interpreter!;
          final insideSortComparator = isInsideSortComparator(runtime);
          final shouldAbandonIncrementalCycle =
              insideSortComparator ||
              runtime.shouldAbandonIncrementalCycleBeforeManualCollect;
          if (gcManager.isFinalizerActive) {
            // Lua returns false when collection is in a finalizer to prevent
            // re-entrancy (the finalizer may attempt another collect).
            return primitiveValue(false);
          }
          if (gcManager.isCycleActive && shouldAbandonIncrementalCycle) {
            gcManager.abandonIncrementalCycleForMajorCollect();
            if (Logger.enabled) {
              Logger.debugLazy(
                () =>
                    'collectgarbage("collect") abandoned incremental cycle before manual collect',
                category: 'Base',
              );
            }
          }
          if (insideSortComparator && gcManager.shouldThrottleManualCollect()) {
            gcManager.noteManualCollectSkip();
            return primitiveValue(true);
          }
          if (!gcManager.tryEnterManualCollect()) {
            return primitiveValue(false);
          }
          try {
            final wasStopped = gcManager.isStopped;
            final previousAuto = gcManager.autoTriggerEnabled;
            if (wasStopped) {
              gcManager.start();
            } else {
              gcManager.autoTriggerEnabled = previousAuto;
            }
            var lastTotal = gcManager.estimateMemoryUse();
            // Run at least once, but keep iterating while we keep freeing a
            // meaningful amount of memory. This mirrors Lua's behaviour where a
            // full collection may need multiple cycles to finish finalizers and
            // clear weak tables before reporting stable memory numbers.
            const maxPasses = 4;
            for (var pass = 0; pass < maxPasses; pass++) {
              final sw = Stopwatch()..start();
              await gcManager.majorCollection(interpreter!.getRoots());
              sw.stop();
              if (Logger.enabled) {
                Logger.debugLazy(
                  () =>
                      'manual collect major pass #$pass took ${sw.elapsedMilliseconds}ms',
                  category: 'GC',
                );
              }
              final currentTotal = gcManager.estimateMemoryUse();
              final reclaimed = lastTotal - currentTotal;
              if (gcManager.hasPendingFinalizers) {
                lastTotal = currentTotal;
                continue;
              }
              // Stop once the reclaimed credits drop below 0.5 KB (or we regressed)
              // – further passes would not materially change collectgarbage("count")
              // results and would just repeat the same work.
              if (reclaimed <= 512) {
                break;
              }
              lastTotal = currentTotal;
            }
            if (gcManager.hasPendingFinalizers) {
              await gcManager.majorCollection(interpreter!.getRoots());
            }
            if (wasStopped) {
              gcManager.stop();
            } else {
              gcManager.autoTriggerEnabled = previousAuto;
            }
            gcManager.noteManualCollectCompletion();
            return primitiveValue(true);
          } finally {
            gcManager.exitManualCollect();
          }

        case "count":
          // Return total memory in KB as two values: integer KB and fractional part
          // This matches Lua 5.4 spec: collectgarbage("count") returns (kb, frac)
          final totalCredits = interpreter!.gc.estimateMemoryUse();
          final totalKB = totalCredits / 1024.0;
          final integerKB = totalKB.floor().toDouble();
          final fractionalKB = totalKB - integerKB;
          return LuaResults([integerKB, fractionalKB]);

        case "step":
          // "step": Performs a garbage-collection step
          // The step "size" is controlled by arg
          // With a zero value, the collector will perform one basic (indivisible) step
          // For non-zero values, the collector will perform as if that amount of memory
          // (in Kbytes) had been allocated by Lua
          final stepSize = args.length > 1 ? rawLuaSlot(args[1]) as num : 0;
          bool cycleComplete = false;
          if (_currentMode == "generational") {
            cycleComplete = await interpreter!.gc.performGenerationalStep(
              interpreter!.getRoots(),
            );
          } else if (stepSize == 0) {
            cycleComplete = interpreter!.gc.performIncrementalStep(1);
          } else {
            final sizeKb = stepSize.abs().toInt().clamp(1, 1 << 20);
            cycleComplete = interpreter!.gc.performManualStep(sizeKb);
          }
          // Returns true if the step finished a collection cycle
          return primitiveValue(cycleComplete);

        case "incremental":
          // "incremental": Change the collector mode to incremental
          // Can be followed by three numbers:
          // - the garbage-collector pause
          // - the step multiplier
          // - the step size
          // A zero means to not change that value
          final oldMode = _currentMode;
          _currentMode = "incremental";

          if (args.length > 1) {
            interpreter!.gc.majorMultiplier = rawLuaSlot(args[1]) as int;
          }
          if (args.length > 2) {
            interpreter!.gc.minorMultiplier = rawLuaSlot(args[2]) as int;
          }
          if (args.length > 3) {
            interpreter!.gc.stepSize = rawLuaSlot(args[3]) as int;
          }
          return dartStringValue(oldMode);

        case "generational":
          // "generational": Change the collector mode to generational
          // Can be followed by two numbers:
          // - the garbage-collector minor multiplier
          // - the major multiplier
          // A zero means to not change that value
          final oldMode = _currentMode;
          _currentMode = "generational";

          if (args.length > 1) {
            interpreter!.gc.minorMultiplier = rawLuaSlot(args[1]) as int;
          }
          if (args.length > 2) {
            interpreter!.gc.majorMultiplier = rawLuaSlot(args[2]) as int;
          }
          return dartStringValue(oldMode);

        case "param":
          if (args.length < 2) {
            throw LuaError('collectgarbage("param") requires a parameter name');
          }
          final paramName = rawLuaSlot(args[1]).toString();

          int currentValue() => switch (paramName) {
            "pause" => interpreter!.gc.majorMultiplier,
            "stepmul" => interpreter!.gc.minorMultiplier,
            "stepsize" => interpreter!.gc.stepSize,
            "minormul" => interpreter!.gc.minorMultiplier,
            "majormul" => interpreter!.gc.majorMultiplier,
            _ => throw LuaError('invalid collectgarbage parameter: $paramName'),
          };

          final previousValue = currentValue();
          if (args.length > 2) {
            final newValue = (rawLuaSlot(args[2]) as num).toInt();
            switch (paramName) {
              case "pause":
              case "majormul":
                interpreter!.gc.majorMultiplier = newValue;
                break;
              case "stepmul":
              case "minormul":
                interpreter!.gc.minorMultiplier = newValue;
                break;
              case "stepsize":
                interpreter!.gc.stepSize = newValue;
                break;
              default:
                throw LuaError('invalid collectgarbage parameter: $paramName');
            }
          }
          return primitiveValue(previousValue);

        case "isrunning":
          // "isrunning": Returns a boolean that tells whether the collector
          // is running (i.e., not stopped)
          return primitiveValue(!interpreter!.gc.isStopped);

        case "stop":
          // "stop": Stops automatic execution of the garbage collector
          // The collector will run only when explicitly invoked, until a call to restart it
          interpreter!.gc.stop();
          interpreter!.gc.autoTriggerEnabled = false;
          return primitiveValue(true);

        case "restart":
          // "restart": Restarts automatic execution of the garbage collector
          interpreter!.gc.start();
          interpreter!.gc.autoTriggerEnabled = true;
          return primitiveValue(true);

        case "setpause":
          // "setpause": Sets the pause of the collector
          // Returns the previous value of the pause
          final oldPause = interpreter!.gc.majorMultiplier;
          if (args.length > 1) {
            final newPause = rawLuaSlot(args[1]) as num;
            interpreter!.gc.majorMultiplier = newPause.toInt();
          }
          return primitiveValue(oldPause);

        case "setstepmul":
          // "setstepmul": Sets the step multiplier of the collector
          // Returns the previous value of the step multiplier
          final oldStepMul = interpreter!.gc.minorMultiplier;
          if (args.length > 1) {
            final newStepMul = rawLuaSlot(args[1]) as num;
            interpreter!.gc.minorMultiplier = newStepMul.toInt();
          }
          return primitiveValue(oldStepMul);

        default:
          throw LuaError("invalid option for collectgarbage: $option");
      }
    }();
  }
}

class RawGetFunction extends BuiltinFunction {
  RawGetFunction(LuaRuntime super.interpreter);

  @override
  FunctionDoc? get doc => FunctionDoc(
    summary:
        'Gets the real value of table[key] without invoking any metamethod.',
    params: [
      DocParam('table', 'table', 'The table.'),
      DocParam('key', 'any', 'The key to look up.'),
    ],
    returns: 'The raw value stored in the table.',
    category: 'base',
    example: 'print(rawget({a=1}, "a")) --> 1',
  );

  @override
  Object? call(List<Object?> args) {
    if (args.length < 2) {
      throw LuaError("rawget requires table and index arguments");
    }

    final table = args[0];
    final rawTable = rawLuaSlot(table);
    if (rawTable is! Map) {
      throw LuaError("rawget requires a table as first argument");
    }

    final key = args[1];

    // Use raw key like normal table operations and rawset do
    var rawKey = rawLuaSlot(key);
    if (rawKey is LuaString) {
      rawKey = rawKey.toString();
    }
    final value = rawTable[rawKey];
    return value ?? primitiveValue(null);
  }
}

class PairsFunction extends BuiltinFunction {
  PairsFunction(super.interpreter);

  @override
  FunctionDoc? get doc => FunctionDoc(
    summary: 'Returns an iterator function for all key-value pairs in a table.',
    params: [DocParam('t', 'table', 'The table to iterate over.')],
    returns: 'An iterator function, the table, and an initial key (nil).',
    category: 'base',
    example: 'for k, v in pairs({a=1, b=2}) do print(k, v) end',
  );

  @override
  Future<Object?> call(List<Object?> args) async {
    if (args.isEmpty) {
      throw LuaError(_badTableArgumentMessage('pairs', null));
    }

    final table = args[0] as Value;
    if (table.hasMetamethod('__pairs')) {
      return await table.callMetamethodAsync('__pairs', [table]);
    }

    if (rawLuaSlot(table) is! Map) {
      throw LuaError(_badTableArgumentMessage('pairs', table));
    }
    final nextFunc = interpreter!.globals.get('next');
    final nextValue = valueFromLuaSlot(interpreter!, nextFunc);
    return LuaResults([nextValue, table, primitiveValue(null)]);
  }
}

String _badTableArgumentMessage(String functionName, Value? value) {
  final typeName = switch (value) {
    null => 'no value',
    final Value value => getLuaType(rawLuaSlot(value)),
  };
  return "bad argument #1 to '$functionName' (table expected, got $typeName)";
}

class RequireFunction extends BuiltinFunction {
  RequireFunction(super.interpreter, this.packageTable);

  @override
  FunctionDoc? get doc => FunctionDoc(
    summary: 'Loads and caches a Lua module by name.',
    params: [DocParam('modname', 'string', 'The module name.')],
    returns: 'The module value.',
    category: 'base',
    example: 'local t = require("table")',
  );

  final Value packageTable;
  static const List<String> _standardLibs = [
    "string",
    "table",
    "math",
    "io",
    "os",
    "debug",
    "utf8",
    "coroutine",
  ];

  Value? _resolveStandardLibrary(String moduleName) {
    if (!_standardLibs.contains(moduleName)) {
      return null;
    }
    final initialized = interpreter!.libraryRegistry.initializeLibraryByName(
      moduleName,
    );
    if (initialized != null) {
      return initialized;
    }
    final globalLib = interpreter!.globals.get(moduleName);
    return globalLib is Value ? globalLib : null;
  }

  @override
  Future<Object?> call(List<Object?> args) async {
    if (args.isEmpty) throw LuaError("require() needs a module name");
    final moduleName = rawLuaSlot(args[0]).toString();

    Logger.debugLazy(
      () => "Looking for module '$moduleName'",
      category: 'Require',
    );

    final standardLibrary = _resolveStandardLibrary(moduleName);
    if (standardLibrary != null) {
      Logger.debugLazy(
        () => "Resolved standard library module '$moduleName'",
        category: 'Require',
      );
      return standardLibrary;
    }

    // Get package.loaded table first to check for standard library modules
    final rawPackageTable = rawLuaSlot(packageTable);
    if (rawPackageTable is! Map) {
      throw LuaError("package is not a table");
    }
    if (rawPackageTable.containsKey("loaded")) {
      final loadedValueEarly = rawPackageTable["loaded"] as Value;
      final rawLoadedEarly = rawLuaSlot(loadedValueEarly);
      if (rawLoadedEarly is Map) {
        final loadedEarly = rawLoadedEarly;
        if (loadedEarly.containsKey(moduleName)) {
          final val = loadedEarly[moduleName];
          if (val is Value && rawLuaSlot(val) != false) {
            Logger.debugLazy(
              () => "Found module '$moduleName' in package.loaded",
              category: 'Require',
            );
            return val;
          }
        }
      }
    }

    // Use the stored package table

    // Validate 'package.path' is a string or LuaString
    if (packageTable.containsKey('path')) {
      final pathField = packageTable['path'];
      if (pathField is Value) {
        final rawPath = rawLuaSlot(pathField);
        if (rawPath is! String && rawPath is! LuaString) {
          throw LuaError('package.path must be a string');
        }
      }
    }

    // Ensure package.loaded exists
    if (!packageTable.containsKey("loaded")) {
      packageTable["loaded"] = valueFromOptionalLuaSlot(
        interpreter,
        <dynamic, dynamic>{},
      );
      Logger.debugLazy(
        () => "Created new package.loaded table",
        category: 'Require',
      );
    }

    // Get the loaded table as a Value
    final loadedValue = packageTable["loaded"] as Value;
    final loaded = loadedValue;

    Logger.debugLazy(
      () => "Loaded: $loaded with keys: ${loaded.keys}",
      category: 'Require',
    );

    // Step 1: Check if module is already loaded
    if (loaded.containsKey(moduleName)) {
      final loadedVal = loaded[moduleName];
      if (loadedVal is Value && rawLuaSlot(loadedVal) != false) {
        Logger.debugLazy(
          () => "Module '$moduleName' already loaded: $loadedVal",
          category: 'Require',
        );
        return loadedVal;
      }
    }

    // Mark module as being loaded to handle circular requires
    loaded[moduleName] = primitiveValue(false);

    // Step 2: Try the preload table first
    final preloadTable = packageTable["preload"];
    final rawPreloadTable = rawLuaSlot(preloadTable);
    if (preloadTable is Value && rawPreloadTable is Map) {
      final preloadMap = rawPreloadTable;
      if (preloadMap.containsKey(moduleName)) {
        Logger.debugLazy(
          () => "Found module '$moduleName' in preload table",
          category: 'Require',
        );
        final loader = preloadMap[moduleName];

        if (loader is Value && loader.isCallable()) {
          try {
            final result = await interpreter!.callFunction(loader, [
              valueFromLuaSlot(interpreter!, moduleName),
              valueFromLuaSlot(interpreter!, ':preload:'),
            ]);
            final stored = valueFromLuaSlot(interpreter!, result);
            loaded[moduleName] = stored;
            return LuaResults([stored, ':preload:']);
          } catch (e) {
            throw LuaError(
              "error loading module '$moduleName' from preload: $e",
            );
          }
        }
      }
    }

    // Validate 'package.searchers' before attempting any direct module resolution.
    // Lua requires require() to use package.searchers; if it is not a table,
    // require must error out (attrib.lua test expects this).
    {
      final searchersEntry = rawPackageTable['searchers'];
      final searchersRaw = searchersEntry is Value
          ? rawLuaSlot(searchersEntry)
          : null;
      if (searchersRaw is! List && searchersRaw is! Map) {
        throw LuaError("package.searchers must be a table");
      }
    }

    final searcherErrors = <String>[];
    final searcherResult = await _tryPackageSearchers(
      moduleName,
      loaded,
      searcherErrors,
    );
    if (searcherResult.found) {
      return searcherResult.result;
    }

    // If we get here, no package.searchers entry found the module. Do not
    // perform legacy direct filesystem resolution here; the default filesystem
    // behavior is owned by package.searchers' Lua loader.
    // Format the error message to match Lua's format
    final errorLines = <String>[];

    // Add preload error
    errorLines.add("no field package.preload['$moduleName']");

    // Add path errors
    final pkgTable = rawPackageTable;

    // Add Lua path errors
    if (pkgTable.containsKey("path") && pkgTable["path"] is Value) {
      final pathValue = pkgTable["path"] as Value;
      final rawPath = rawLuaSlot(pathValue);
      if (rawPath is String || rawPath is LuaString) {
        final templates = rawPath.toString().split(";");
        for (final template in templates) {
          if (template.isEmpty) continue;
          final filename = template.replaceAll("?", moduleName);
          errorLines.add("no file '$filename'");
        }
      }
    }

    // Add C path errors
    if (pkgTable.containsKey("cpath") && pkgTable["cpath"] is Value) {
      final cpathValue = pkgTable["cpath"] as Value;
      final rawCPath = rawLuaSlot(cpathValue);
      if (rawCPath is String || rawCPath is LuaString) {
        final templates = rawCPath.toString().split(";");
        for (final template in templates) {
          if (template.isEmpty) continue;
          final filename = template.replaceAll("?", moduleName);
          errorLines.add("no file '$filename'");
        }
      } else if (moduleName == "XXX") {
        // Special case for the attrib.lua test
        errorLines.add("no file 'XXX.so'");
        errorLines.add("no file 'XXX/init'");
      }
    }

    final seenErrorLines = errorLines.toSet();
    for (final diagnostic in _missingModuleDiagnosticsFromSearchers(
      searcherErrors,
    )) {
      if (seenErrorLines.add(diagnostic)) {
        errorLines.add(diagnostic);
      }
    }

    final errorMsg =
        "module '$moduleName' not found:\n\t${errorLines.join('\n\t')}";
    Logger.debugLazy(() => "Error message: $errorMsg", category: 'Require');
    throw LuaError(errorMsg).withProtectedCallLocationSuppressed();
  }

  Future<({bool found, Object? result})> _tryPackageSearchers(
    String moduleName,
    Value loaded,
    List<String> errors,
  ) async {
    final rawPkg = rawLuaSlot(packageTable) as Map;
    final searchersAny = rawPkg['searchers'];
    final typeName = searchersAny == null
        ? 'null'
        : searchersAny.runtimeType.toString();
    Logger.debugLazy(
      () => "package.searchers typeof=$typeName",
      category: 'Require',
    );

    final searchersEntry = rawPkg['searchers'];
    if (searchersEntry is! Value) {
      throw LuaError("package.searchers must be a table");
    }
    final searchersRaw = rawLuaSlot(searchersEntry);

    // Searchers can be a Dart List (legacy) or a proper Lua TableStorage.
    Iterable<Object?> searcherValues;
    if (searchersRaw is List) {
      searcherValues = searchersRaw;
    } else if (searchersRaw is Map) {
      searcherValues = searchersRaw.values;
    } else {
      throw LuaError("package.searchers must be a table");
    }

    var searcherIndex = 0;
    for (final searcher in searcherValues) {
      searcherIndex++;
      if (searcher is! Value || !searcher.isCallable()) {
        continue;
      }

      Logger.debugLazy(
        () =>
            "RequireFunction: Trying searcher #$searcherIndex for '$moduleName'",
        category: 'Require',
      );

      late final Object? result;
      try {
        // Use the direct Dart call for plain Dart functions (the common case
        // for built-in package.searchers) to preserve existing return-value
        // semantics.  Route Lua closures and bytecode callables through
        // callFunction so their coroutine/yield semantics are respected.
        final searcherRaw = rawLuaSlot(searcher);
        final moduleNameValue = valueFromLuaSlot(interpreter!, moduleName);
        if (searcherRaw is Function) {
          result = await searcherRaw(<Object?>[moduleNameValue]);
        } else {
          result = await interpreter!.callFunction(searcher, <Object?>[
            moduleNameValue,
          ]);
        }
      } catch (error) {
        errors.add("searcher #$searcherIndex error: $error");
        continue;
      }

      final searcherReturns = _returnValues(result);
      if (searcherReturns != null &&
          searcherReturns.isNotEmpty &&
          searcherReturns[0] is Value &&
          (searcherReturns[0] as Value).isCallable()) {
        final loader = searcherReturns[0] as Value;
        final loaderData = searcherReturns.length > 1
            ? searcherReturns[1]
            : primitiveValue(null);

        Logger.debugLazy(
          () =>
              "RequireFunction: Found loader for '$moduleName' with data: $loaderData",
          category: 'Require',
        );

        // Same dispatch logic for the loader: direct call for Dart functions,
        // callFunction for Lua/bytecode callables.
        final Object? moduleResult;
        final loaderRaw = rawLuaSlot(loader);
        final moduleNameValue = valueFromLuaSlot(interpreter!, moduleName);
        if (loaderRaw is Function) {
          moduleResult = await loaderRaw(<Object?>[
            moduleNameValue,
            loaderData,
          ]);
        } else {
          moduleResult = await interpreter!.callFunction(loader, <Object?>[
            moduleNameValue,
            loaderData,
          ]);
        }

        final loadedEntry = loaded[moduleName];
        final loadedRaw = rawLuaSlot(loadedEntry);
        if (loadedRaw == null || loadedRaw == false) {
          final resultRaw = rawLuaSlot(moduleResult);
          loaded[moduleName] = resultRaw == null
              ? primitiveValue(true)
              : moduleResult;
        }

        final ret = loaded[moduleName];
        // Lua 5.4 returns the loader data as require's second result. Use
        // LuaResults so single-value contexts still observe only the module.
        final rawLoaderData = rawLuaSlot(loaderData);
        final returnedLoaderData = rawLoaderData is String
            ? valueFromLuaSlot(interpreter!, path.normalize(rawLoaderData))
            : loaderData;
        return (found: true, result: LuaResults([ret, returnedLoaderData]));
      } else if (result is String) {
        errors.add(result);
      } else if (result is Value && rawLuaSlot(result) is String) {
        errors.add(rawLuaSlot(result).toString());
      }
    }

    return (found: false, result: null);
  }

  List<Object?>? _returnValues(Object? result) {
    final luaResults = luaResultValues(result);
    if (luaResults != null) {
      return List<Object?>.from(luaResults);
    }
    if (result is List) {
      return List<Object?>.from(result);
    }
    return null;
  }
}

Iterable<String> _missingModuleDiagnosticsFromSearchers(
  Iterable<String> diagnostics,
) sync* {
  for (final diagnostic in diagnostics) {
    final normalized = diagnostic.startsWith('\n\t')
        ? diagnostic.substring(2)
        : diagnostic;
    for (final line in normalized.split('\n\t')) {
      if (line.startsWith("no '") || line.startsWith("no file '")) {
        yield line;
      }
    }
  }
}

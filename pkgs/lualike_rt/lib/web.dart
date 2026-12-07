/// Browser adapter for the portable lualike_rt Wasm session.
library;

import 'dart:convert';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:typed_data';

/// Loads and drives the portable Wasm bytecode VM from browser Dart.
final class WebLuaSession {
  WebLuaSession._(this._runtime, this._session);

  final _WasmRuntime _runtime;
  int _session;

  void _checkOpen() {
    if (_session == 0) throw StateError('WebLuaSession is closed');
  }

  /// Loads the generated Wasm asset and creates its persistent VM session.
  static Future<WebLuaSession> load({
    String wasmUrl = 'lualike_rt_wasm.wasm',
  }) async {
    final bytes = await _fetchBytes(wasmUrl);
    final runtime = await _WasmRuntime.fromBytes(bytes);
    final session = runtime.callInt('lualike_wasm_session_create');
    if (session == 0) {
      throw StateError('Unable to create lualike_rt Wasm session');
    }
    return WebLuaSession._(runtime, session);
  }

  /// Executes source through the Zig bytecode compiler and VM.
  Object? execute(String source) {
    _checkOpen();
    final bytes = utf8.encode(source);
    final pointer = _runtime.callInt(
      'lualike_wasm_alloc',
      <Object?>[bytes.length],
    );
    if (pointer == 0) {
      throw StateError('Unable to allocate lualike_rt input buffer');
    }
    try {
      _runtime.u8View(pointer, bytes.length).setAll(0, bytes);
      final status = _runtime.callInt(
        'lualike_wasm_session_execute',
        <Object?>[_session, pointer, bytes.length],
      );
      if (status != 0) {
        final errorPointer = _runtime.callInt(
          'lualike_wasm_session_error',
          <Object?>[_session],
        );
        final errorLength = _runtime.callInt(
          'lualike_wasm_session_error_length',
          <Object?>[_session],
        );
        final message = errorLength == 0
            ? 'status $status'
            : utf8.decode(
                _runtime.u8View(errorPointer, errorLength),
                allowMalformed: true,
              );
        throw StateError('lualike_rt execution failed: $message');
      }
      return _readResult();
    } finally {
      _runtime.callInt(
        'lualike_wasm_free',
        <Object?>[pointer, bytes.length],
      );
    }
  }

  /// Returns output emitted by `print` and warning functions during execution.
  String takeOutput() {
    _checkOpen();
    final pointer = _runtime.callInt(
      'lualike_wasm_session_output',
      <Object?>[_session],
    );
    final length = _runtime.callInt(
      'lualike_wasm_session_output_length',
      <Object?>[_session],
    );
    if (length == 0) return '';
    return utf8.decode(
      _runtime.u8View(pointer, length),
      allowMalformed: true,
    );
  }

  Object? _readResult() {
    final tag = _runtime.callInt(
      'lualike_wasm_session_result_type',
      <Object?>[_session],
    );
    return switch (tag) {
      0 => null,
      1 => _runtime.callInt(
        'lualike_wasm_session_boolean',
        <Object?>[_session],
      ) != 0,
      2 => _runtime.callDouble(
        'lualike_wasm_session_number',
        <Object?>[_session],
      ),
      4 => _runtime.readInteger(_session),
      3 => _readString(),
      _ => throw StateError('Unsupported lualike_rt result tag: $tag'),
    };
  }

  String _readString() {
    final pointer = _runtime.callInt(
      'lualike_wasm_session_string',
      <Object?>[_session],
    );
    final length = _runtime.callInt(
      'lualike_wasm_session_string_length',
      <Object?>[_session],
    );
    return utf8.decode(
      _runtime.u8View(pointer, length),
      allowMalformed: true,
    );
  }

  /// Closes the Wasm VM session.
  void close() {
    if (_session == 0) return;
    _runtime.callInt(
      'lualike_wasm_session_destroy',
      <Object?>[_session],
    );
    _session = 0;
  }
}

Future<Uint8List> _fetchBytes(String url) async {
  final global = globalContext;
  final fetch = global['fetch']! as JSFunction;
  final response =
      await (fetch.callAsFunction(global, url.toJS)! as JSPromise<JSAny?>)
          .toDart;
  final responseObject = response! as JSObject;
  final arrayBuffer = responseObject['arrayBuffer']! as JSFunction;
  final buffer =
      await (arrayBuffer.callAsFunction(responseObject)! as JSPromise<JSAny?>)
          .toDart;
  return (buffer! as JSArrayBuffer).toDart.asUint8List();
}

final class _WasmRuntime {
  _WasmRuntime(this._exports, this._memory);

  final JSObject _exports;
  final JSObject _memory;

  static Future<_WasmRuntime> fromBytes(Uint8List bytes) async {
    final webAssembly = globalContext['WebAssembly']! as JSObject;
    final instantiate = webAssembly['instantiate']! as JSFunction;
    final result = await (instantiate.callAsFunction(
      webAssembly,
      bytes.toJS,
      <String, Object?>{}.jsify(),
    )! as JSPromise<JSAny?>).toDart;
    final object = result! as JSObject;
    final instance = object['instance']! as JSObject;
    final exports = instance['exports']! as JSObject;
    final memory = exports['memory']! as JSObject;
    return _WasmRuntime(exports, memory);
  }

  int callInt(String name, [List<Object?> args = const <Object?>[]]) {
    final result = _exports.callMethodVarArgs<JSAny?>(
      name.toJS,
      args.map(_toJs).toList(growable: false),
    );
    final value = result?.dartify();
    if (value is num) return value.toInt();
    if (value is BigInt) return value.toInt();
    if (value is bool) return value ? 1 : 0;
    return 0;
  }

  double callDouble(String name, [List<Object?> args = const <Object?>[]]) {
    final result = _exports.callMethodVarArgs<JSAny?>(
      name.toJS,
      args.map(_toJs).toList(growable: false),
    );
    final value = result?.dartify();
    if (value is num) return value.toDouble();
    if (value is BigInt) return value.toDouble();
    throw StateError('Unexpected return type from $name');
  }

  Object readInteger(int session) {
    final value = _exports.callMethod<JSBigInt>(
      'lualike_wasm_session_integer'.toJS,
      session.toJS,
    );
    final digits = globalContext.callMethod<JSString>('String'.toJS, value);
    final exact = BigInt.parse(digits.toDart);
    return exact.abs().bitLength <= 53 ? exact.toInt() : exact;
  }

  Uint8List u8View(int pointer, int length) {
    if (length == 0) return Uint8List(0);
    final buffer = (_memory['buffer']! as JSArrayBuffer).toDart;
    return Uint8List.view(buffer, pointer, length);
  }
}

JSAny? _toJs(Object? value) {
  if (value == null) return null;
  if (value is bool) return value.toJS;
  if (value is num) return value.toJS;
  if (value is String) return value.toJS;
  throw ArgumentError.value(value);
}

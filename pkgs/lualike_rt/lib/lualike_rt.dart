/// Experimental direct execution in LuaLike's Zig interpreter.
///
/// This package does not embed upstream Lua or compile scripts through LLVM.
library;

import 'dart:convert';
import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import 'src/bindings.g.dart' as native;

const _maxBytecodeChunkBytes = 16 * 1024 * 1024;

/// A synchronous, explicitly owned native interpreter session.
///
/// Always call [close], preferably in a `finally` block. Do not use this
/// experimental runtime concurrently from multiple isolates: its implementation
/// still contains process-global state. It is not a sandbox for untrusted code,
/// and execution has no timeout or cancellation.
final class NativeLuaSession {
  NativeLuaSession() : _handle = native.lualike_session_create() {
    if (_handle == nullptr) {
      throw StateError('Unable to allocate a native LuaLike session');
    }
  }

  Pointer<Void> _handle;

  bool get isClosed => _handle == nullptr;

  /// Executes UTF-8 source and returns its first scalar result.
  ///
  /// Results are `null`, [bool], [double], or a copied [Uint8List] for a Lua byte
  /// string. Decode the latter with `utf8.decode` when it contains UTF-8 text.
  /// Tables and functions cannot cross this API; additional results are ignored.
  /// Set [discardResult] when only execution success matters (for example a CLI);
  /// in that mode a successful complex return is discarded and this returns null.
  ///
  /// Globals persist until [close]. This is an incomplete Lua implementation;
  /// successful execution does not imply upstream Lua compatibility.
  Object? execute(String source, {bool discardResult = false}) =>
      executeBytes(utf8.encode(source), discardResult: discardResult);

  /// Executes byte-oriented Lua source without requiring UTF-8 decoding.
  ///
  /// This is the file-loading entry point; Lua source may contain arbitrary
  /// bytes inside string literals. Result and ownership rules match [execute].
  Object? executeBytes(Uint8List bytes, {bool discardResult = false}) {
    if (isClosed) throw StateError('Native LuaLike session is closed');
    final buffer = calloc<Uint8>(bytes.length + 1);
    try {
      buffer.asTypedList(bytes.length).setAll(0, bytes);
      final status = native.lualike_session_execute(
        _handle,
        buffer,
        bytes.length,
      );
      // Status 2 means execution succeeded but its return cannot cross the
      // scalar ABI. It is not a script error when the caller discards results.
      if (status != 0 && !(discardResult && status == 2)) {
        throw NativeLuaException(status, _errorMessage());
      }
      if (discardResult) return null;
      return switch (native.lualike_session_result_type(_handle)) {
        0 => null,
        1 => native.lualike_session_boolean(_handle),
        2 => native.lualike_session_number(_handle),
        3 => Uint8List.fromList(
          native
              .lualike_session_string(_handle)
              .asTypedList(native.lualike_session_string_length(_handle)),
        ),
        final tag => throw StateError('Unsupported native result tag: $tag'),
      };
    } finally {
      calloc.free(buffer);
    }
  }

  /// Executes an official Lua 5.5 binary chunk in the native register VM.
  ///
  /// Supports scalar operations, branches, numeric loops, raw tables, closures,
  /// calls/tail calls, ordinary varargs, and globals through `_ENV`.
  /// Integer results are exact signed 64-bit [int] values; floating-point
  /// results are [double]. Nil/empty returns produce `null`; booleans are [bool]
  /// and strings are copied [Uint8List] values.
  ///
  /// Bytecode globals persist across bytecode calls in this session. They are
  /// separate from the source interpreter's globals. The initial base library
  /// provides `assert`, `type`, `select`, `error`, and `pcall`;
  /// most other libraries are absent.
  /// Tables, closures and retained code stay in the session until [close];
  /// allocation is bounded but unreachable objects are not yet collected.
  /// Multiple results are supported inside the VM; this API exposes the first.
  /// Unsupported chunks and opcodes raise [NativeLuaException]; no source
  /// interpreter fallback is attempted.
  /// Set [discardResult] for execution-only callers such as the suite runner;
  /// successful table/function results are discarded instead of crossing the ABI.
  Object? executeBytecode(Uint8List bytes, {bool discardResult = false}) {
    if (isClosed) throw StateError('Native LuaLike session is closed');
    if (bytes.length > _maxBytecodeChunkBytes) {
      throw const NativeLuaException(1, 'ChunkLimitExceeded');
    }
    final buffer = calloc<Uint8>(bytes.length + 1);
    try {
      buffer.asTypedList(bytes.length).setAll(0, bytes);
      final status = native.lualike_session_execute_bytecode(
        _handle,
        buffer,
        bytes.length,
      );
      if (status != 0 && !(discardResult && status == 2)) {
        throw NativeLuaException(status, _errorMessage());
      }
      if (discardResult) return null;
      return switch (native.lualike_session_result_type(_handle)) {
        0 => null,
        2 => native.lualike_session_number(_handle),
        4 => native.lualike_session_integer(_handle),
        1 => native.lualike_session_boolean(_handle),
        3 => Uint8List.fromList(
          native
              .lualike_session_string(_handle)
              .asTypedList(native.lualike_session_string_length(_handle)),
        ),
        final tag => throw StateError(
          'Unsupported native bytecode result tag: $tag',
        ),
      };
    } finally {
      calloc.free(buffer);
    }
  }

  String _errorMessage() {
    final text = native.lualike_session_error(_handle).cast<Utf8>();
    return utf8.decode(
      text.cast<Uint8>().asTypedList(text.length),
      allowMalformed: true,
    );
  }

  /// Releases the session. Calling this more than once is harmless.
  void close() {
    if (isClosed) return;
    native.lualike_session_destroy(_handle);
    _handle = nullptr;
  }
}

/// A parse, execution, or unsupported-result error reported by the native API.
final class NativeLuaException implements Exception {
  const NativeLuaException(this.status, this.message);

  final int status;
  final String message;

  @override
  String toString() => 'NativeLuaException($status): $message';
}

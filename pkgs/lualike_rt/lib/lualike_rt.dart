/// Experimental direct execution in LuaLike's Zig interpreter.
///
/// This package does not embed upstream Lua or compile scripts through LLVM.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:lualike/lualike.dart' show LuaError;

import 'src/bindings.g.dart' as native;
import 'src/callback_arguments.dart';

export 'src/value_conversion.dart';
export 'src/zig_lua_runtime.dart';

typedef _CaseMap = Int32 Function(
  Int32,
  Pointer<Uint16>,
  Int32,
  Pointer<Uint16>,
  Int32,
);

int _dartCaseMap(
  int upper,
  Pointer<Uint16> output,
  int capacity,
  Pointer<Uint16> input,
  int length,
) {
  final source = String.fromCharCodes(input.asTypedList(length));
  final mapped = upper == 0 ? source.toLowerCase() : source.toUpperCase();
  if (output != nullptr && capacity >= mapped.length) {
    output.asTypedList(mapped.length).setAll(0, mapped.codeUnits);
  }
  return mapped.length;
}

const _maxBytecodeChunkBytes = 16 * 1024 * 1024;

enum _ReplyKind { chunk, end, failure }

final class _NativeRequest {
  _NativeRequest(
    this.id,
    this.bytes,
    this._send, {
    required this.isPending,
  });

  final int id;
  final Uint8List bytes;
  final Future<void> Function(int, _ReplyKind, Uint8List) _send;
  final bool Function(int) isPending;
  bool _busy = false;
  bool _finished = false;

  Future<void> add(Uint8List bytes) => _write(_ReplyKind.chunk, bytes);

  Future<void> finish() => _write(_ReplyKind.end, Uint8List(0));

  Future<void> fail(String message) => _write(
    _ReplyKind.failure,
    Uint8List.fromList(utf8.encode(message)),
  );

  Future<void> _write(_ReplyKind kind, Uint8List bytes) async {
    if (_finished) throw StateError('Request $id is already complete.');
    if (_busy) throw StateError('Await the previous request write.');
    _busy = true;
    try {
      await _send(id, kind, bytes);
      if (kind != _ReplyKind.chunk) _finished = true;
    } finally {
      _busy = false;
    }
  }
}

/// A synchronous, explicitly owned native interpreter session.
///
/// Always call [close], preferably in a `finally` block. Do not use this
/// experimental runtime concurrently from multiple isolates: its implementation
/// still contains process-global state. Closing a session cancels suspended
/// host requests. Synchronous execution has no wall-clock timeout.
final class NativeLuaSession {
  NativeLuaSession() : _handle = native.lualike_session_create() {
    if (_handle == nullptr) {
      throw StateError('Unable to allocate a native LuaLike session');
    }
  }

  Pointer<Void> _handle;

  NativeCallable<Pointer<Uint8> Function(Pointer<Uint8>, Size, Pointer<Size>)>?
  _lookup;
  Pointer<Uint8> _fileBytes = nullptr;

  /// The callback borrows a candidate path and supplies a copy of its contents.
  void setVirtualFileLookup(String? Function(String) lookup) {
    _checkIdle();
    if (_inCallback) throw StateError('Cannot replace an active callback');
    final callback =
        NativeCallable<
          Pointer<Uint8> Function(Pointer<Uint8>, Size, Pointer<Size>)
        >.isolateLocal((Pointer<Uint8> path, int length, Pointer<Size> size) {
          _inCallback = true;
          try {
            if (_fileBytes != nullptr) calloc.free(_fileBytes);
            _fileBytes = nullptr;
            final content = lookup(utf8.decode(path.asTypedList(length)));
            if (content == null) return nullptr;
            final bytes = utf8.encode(content);
            size.value = bytes.length;
            _fileBytes = calloc<Uint8>(bytes.length + 1);
            _fileBytes.asTypedList(bytes.length).setAll(0, bytes);
            return _fileBytes;
          } finally {
            _inCallback = false;
          }
        });
    native.lualike_session_set_virtual_file(
      _handle,
      callback.nativeFunction.cast(),
    );
    _lookup?.close();
    _lookup = callback;
  }

  /// Use Dart string casing for the bytecode runtime's Dart string extensions.
  void useDartUnicode() {
    _checkIdle();
    native.lualike_session_set_case_map(
      _handle,
      Pointer.fromFunction<_CaseMap>(_dartCaseMap, -1).cast(),
    );
  }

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
    if (_inCallback || _running)
      throw StateError('Cannot reenter an executing session');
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
  Object? executeBytecode(
    Uint8List bytes, {
    bool discardResult = false,
    bool retainHandles = false,
  }) {
    if (isClosed) throw StateError('Native LuaLike session is closed');
    if (bytes.length > _maxBytecodeChunkBytes) {
      throw const NativeLuaException(1, 'ChunkLimitExceeded');
    }
    if (_inCallback || _running)
      throw StateError('Cannot reenter an executing session');
    final buffer = calloc<Uint8>(bytes.length + 1);
    try {
      buffer.asTypedList(bytes.length).setAll(0, bytes);
      final execute = retainHandles && !discardResult
          ? native.lualike_session_execute_retained
          : native.lualike_session_execute_bytecode;
      final status = execute(_handle, buffer, bytes.length);
      if (status != 0 && !(discardResult && status == 2)) {
        throw NativeLuaException(status, _errorMessage());
      }
      if (discardResult) return null;
      return _bytecodeResult();
    } finally {
      calloc.free(buffer);
    }
  }

  Object? _bytecodeResult() {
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
      final tag when tag >= 5 && tag <= 8 => NativeLuaHandle._(
        this,
        native.lualike_session_integer(_handle),
        NativeLuaKind.values[tag - 5],
      ),
      final tag => throw StateError(
        'Unsupported native bytecode result tag: $tag',
      ),
    };
  }

  Object? getGlobal(String name) => using((arena) {
    _checkIdle();
    final key = name.toNativeUtf8(allocator: arena);
    final status = native.lualike_session_get_global(
      _handle,
      key.cast(),
      utf8.encode(name).length,
    );
    if (status != 0) throw NativeLuaException(status, _errorMessage());
    return _bytecodeResult();
  });

  void setGlobal(String name, Object? value) => using((arena) {
    _checkIdle();
    final key = name.toNativeUtf8(allocator: arena);
    final (tag, integer, number, data, size) = _encodeValue(arena, value);
    final status = native.lualike_session_set_global(
      _handle,
      key.cast(),
      utf8.encode(name).length,
      tag,
      integer,
      number,
      data,
      size,
    );
    if (status != 0) throw NativeLuaException(status, _errorMessage());
  });

  (int, int, double, Pointer<Uint8>, int) _encodeValue(
    Arena arena,
    Object? value,
  ) {
    final bytes = switch (value) {
      String text => utf8.encode(text),
      Uint8List data => data,
      _ => null,
    };
    final data = arena<Uint8>((bytes?.length ?? 0) + 1);
    if (bytes != null) data.asTypedList(bytes.length).setAll(0, bytes);
    final tag = switch (value) {
      null => 0,
      bool() => 1,
      double() => 2,
      String() || Uint8List() => 3,
      int() => 4,
      NativeLuaHandle h when identical(h._session, this) && !h.isReleased =>
        5 + h.kind.index,
      NativeLuaHandle() => throw StateError(
        'Handle is released or belongs to a different session',
      ),
      _ => throw UnsupportedError(
        'Unsupported native ABI value ${value.runtimeType}',
      ),
    };
    final integer = switch (value) {
      int n => n,
      true => 1,
      NativeLuaHandle h => h._id,
      _ => 0,
    };
    return (
      tag,
      integer,
      value is double ? value : 0.0,
      data,
      bytes?.length ?? 0,
    );
  }

  Future<Object?> executeResumable(Uint8List chunk) => _run(chunk, false);

  Future<Object?> call(String name, List<Object?> args) async {
    _checkIdle();
    using((arena) {
      native.lualike_session_begin_call(_handle);
      for (final arg in args) {
        final (tag, integer, number, data, size) = _encodeValue(arena, arg);
        final status = native.lualike_session_add_argument(
          _handle,
          tag,
          integer,
          number,
          data,
          size,
        );
        if (status != 0) throw NativeLuaException(status, _errorMessage());
      }
    });
    return _run(utf8.encode(name), true);
  }

  bool _running = false;
  Future<Object?>? _pending;
  Uint8List? _pendingHeader;
  Completer<void>? _closing;

  void _checkIdle() {
    if (isClosed) throw StateError('Native LuaLike session is closed');
    if (_running || _inCallback)
      throw StateError('Native LuaLike session is busy');
  }

  /// Called on the isolate stack after the VM collects a hosted file.
  Future<void> Function(int)? releaseFile;

  Future<void> _releaseRetiredFiles() async {
    final release = releaseFile;
    if (release == null) return;
    while (!isClosed) {
      final id = native.lualike_session_take_retired_file(_handle);
      if (id == 0) break;
      await release(id);
    }
  }

  Future<Object?> _run(Uint8List bytes, bool isCall) async {
    _checkIdle();
    if (bytes.length > _maxBytecodeChunkBytes)
      throw const NativeLuaException(1, 'ChunkLimitExceeded');
    _running = true;
    try {
      var status = using((arena) {
        final input = arena<Uint8>(bytes.length + 1);
        input.asTypedList(bytes.length).setAll(0, bytes);
        return native.lualike_session_start(
          _handle,
          input,
          bytes.length,
          isCall,
        );
      });
      while (status == 3) {
        final id = native.lualike_session_request_id(_handle);
        final pending = _pending!;
        _pending = null;
        final closing = _closing = Completer<void>();
        final request = _NativeRequest(
          id,
          _pendingHeader!,
          (id, kind, bytes) async {
            if (isClosed) throw StateError('Native LuaLike session is closed');
            final next = using((arena) {
              final data = arena<Uint8>(bytes.length + 1);
              data.asTypedList(bytes.length).setAll(0, bytes);
              return native.lualike_session_reply(
                _handle,
                id,
                kind.index,
                data,
                bytes.length,
              );
            });
            if (kind == _ReplyKind.chunk) {
              if (next != 0) throw NativeLuaException(next, _errorMessage());
            } else {
              status = next;
            }
          },
          isPending: (candidate) =>
              !isClosed &&
              _running &&
              native.lualike_session_request_id(_handle) == candidate,
        );
        try {
          final result = await Future.any<Object?>([pending, closing.future]);
          await _releaseRetiredFiles();
          if (isClosed) throw StateError('Native LuaLike session is closed');
          await request.add(_replyBytes(result));
          await request.finish();
        } catch (error) {
          if (isClosed) throw StateError('Native LuaLike session is closed');
          await request.fail(_hostErrorMessage(error));
        } finally {
          _closing = null;
        }
      }
      if (status != 0) throw NativeLuaException(status, _errorMessage());
      return _bytecodeResult();
    } finally {
      try {
        await _releaseRetiredFiles();
      } finally {
        _running = false;
      }
    }
  }

  Uint8List _replyBytes(Object? value) => using((arena) {
    final (tag, integer, number, data, size) = _encodeValue(arena, value);
    final bytes = Uint8List(
      1 +
          (tag == 3
              ? size
              : tag == 0
              ? 0
              : 8),
    );
    bytes[0] = tag;
    if (tag == 3) {
      bytes.setRange(1, bytes.length, data.asTypedList(size));
    } else if (tag == 2) {
      ByteData.sublistView(bytes).setFloat64(1, number, Endian.little);
    } else if (tag != 0) {
      ByteData.sublistView(bytes).setInt64(1, integer, Endian.little);
    }
    return bytes;
  });

  final _functions = <Object? Function(List<Object?>)>[];
  NativeCallable<Int32 Function(Int64, Size)>? _dispatcher;
  bool _inCallback = false;

  var _services = <NativeHostService, Object? Function(List<Object?>)>{};

  void setHostServices(
    Map<NativeHostService, Object? Function(List<Object?>)> services,
  ) {
    _checkIdle();
    _dispatcher ??= NativeCallable<Int32 Function(Int64, Size)>.isolateLocal(
      _dispatch,
      exceptionalReturn: 1,
    );
    final replacement = Map.of(services);
    final mask = replacement.keys.fold<int>(
      0,
      (mask, key) => mask | (1 << key.index),
    );
    native.lualike_session_services(
      _handle,
      mask,
      _dispatcher!.nativeFunction.cast(),
    );
    _services = replacement;
  }

  void bindFunction(String name, Object? Function(List<Object?>) function) {
    _checkIdle();
    _dispatcher ??= NativeCallable<Int32 Function(Int64, Size)>.isolateLocal(
      _dispatch,
      exceptionalReturn: 1,
    );
    using((arena) {
      final key = name.toNativeUtf8(allocator: arena);
      final status = native.lualike_session_bind_function(
        _handle,
        key.cast(),
        utf8.encode(name).length,
        _functions.length,
        _dispatcher!.nativeFunction.cast(),
      );
      if (status != 0) throw NativeLuaException(status, _errorMessage());
    });
    _functions.add(function);
  }

  static String _hostErrorMessage(Object error) =>
      error is LuaError ? error.message : error.toString();

  int _dispatch(int id, int count) {
    _inCallback = true;
    try {
      final fn = id >= 0
          ? _functions[id]
          : _services[NativeHostService.values[-id - 1]]!;
      final args = decodeCallbackArguments(count, (index) {
        final status = native.lualike_session_callback_arg(_handle, index);
        if (status != 0) throw NativeLuaException(status, _errorMessage());
        return _bytecodeResult();
      });
      final result = fn(args);
      if (result is Future) {
        if (!_running) {
          // The callback has already started, but this entry point cannot await it.
          result.ignore();
          throw UnsupportedError(
            'An asynchronous host callback requires resumable execution',
          );
        }
        _pending = result;
        final header = ByteData(16)
          ..setInt64(0, id, Endian.little)
          ..setInt64(8, count, Endian.little);
        _pendingHeader = header.buffer.asUint8List();
        return 2;
      }
      _returnToLua(result);
      return 0;
    } catch (error) {
      _returnToLua(_hostErrorMessage(error));
      return 1;
    } finally {
      _inCallback = false;
    }
  }

  void _returnToLua(Object? result) => using((arena) {
    final (tag, integer, number, bytes, size) = _encodeValue(arena, result);
    if (native.lualike_session_callback_result(
          _handle,
          tag,
          integer,
          number,
          bytes,
          size,
        ) !=
        0) {
      throw StateError('Unable to deliver host callback result');
    }
  });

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
    if (_inCallback)
      throw StateError('Cannot close a session inside a host callback');
    final status = native.lualike_session_try_destroy(_handle);
    if (status != 0) throw NativeLuaException(status, _errorMessage());
    _handle = nullptr;
    _closing?.complete();
    _dispatcher?.close();
    _functions.clear();
    _services.clear();
    releaseFile = null;
    _lookup?.close();
    _lookup = null;
    if (_fileBytes != nullptr) calloc.free(_fileBytes);
    _fileBytes = nullptr;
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

enum NativeHostService {
  moduleFile,
  stdoutWrite,
  stdoutFlush,
  stdinRead,
  wallClock,
  stdinSeek,
  stdoutSeek,
  stderrWrite,
  stderrFlush,
  stderrSeek,
  fileOpen,
  fileTmp,
  fileRead,
  fileWrite,
  fileFlush,
  fileSeek,
  fileBuffer,
  fileClose,
  stdinBuffer,
  stdoutBuffer,
  stderrBuffer,
  pathRemove,
  pathRename,
}

enum NativeLuaKind { table, function, userdata, thread }

/// One strong reference owned by a session. Release it when the host is done.
final class NativeLuaHandle {
  NativeLuaHandle._(this._session, this._id, this.kind);
  final NativeLuaSession _session;
  final int _id;
  final NativeLuaKind kind;
  bool _released = false;
  bool get isReleased => _released || _session.isClosed;
  void release() {
    if (isReleased) return;
    native.lualike_session_release_handle(_session._handle, _id);
    _released = true;
  }
}

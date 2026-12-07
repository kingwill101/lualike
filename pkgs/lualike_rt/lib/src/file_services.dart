import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:lualike/lualike.dart';

import '../lualike_rt.dart' show NativeHostService;

/// Owns the devices opened by one native Lua session.
final class FileServices {
  FileServices(this.runtime);

  final LuaRuntimeBackend runtime;

  FileSystemProvider get provider => currentFileSystemProviderFor(runtime);
  final _devices = <int, IODevice>{};
  int _nextId = 1;
  final _releasing = <Future<void>>{};
  Completer<void>? _closed;

  Map<NativeHostService, Object? Function(List<Object?>)> get services => {
    NativeHostService.pathRemove: (args) {
      final backend = currentFileSystemBackendFor(runtime);
      if (backend == null) return null;
      return _operation(() async {
        final path = _text(args.single);
        if (!await backend.deletePath(path, recursive: false)) {
          return "cannot remove '$path'";
        }
        return true;
      });
    },
    NativeHostService.pathRename: (args) {
      final backend = currentFileSystemBackendFor(runtime);
      if (backend == null) return null;
      return _operation(() async {
        await backend.renameFile(_text(args[0]), _text(args[1]));
        return true;
      });
    },
    NativeHostService.fileOpen: (args) =>
        _open(provider.openFile(_text(args[0]), _text(args[1]))),
    NativeHostService.fileTmp: (_) => _open(provider.createTempFile('lua')),
    NativeHostService.fileRead: (args) async {
      final format = args[1] is int ? args[1].toString() : _text(args[1]);
      final result = await _device(args)
          .read(format.startsWith('*') ? format.substring(1) : format);
      if (!result.isSuccess) throw StateError(result.error!);
      final value = result.value;
      return value is LuaString ? value.bytes : value;
    },
    NativeHostService.fileWrite: (args) =>
        write(_devices[args.first], args[1] as Uint8List),
    NativeHostService.fileSeek: (args) => _operation(
      () =>
          _device(args).seek(SeekWhence.values[args[1] as int], args[2] as int),
    ),
    NativeHostService.fileFlush: (args) => flush(_devices[args.first]),
    NativeHostService.fileBuffer: (args) =>
        setBuffering(_devices[args.first], args[1], args[2] as int?),
    NativeHostService.fileClose: (args) => _operation(() async {
      await release(args.first as int);
      return true;
    }),
  };

  static Future<Object> write(IODevice? device, Uint8List bytes) =>
      _operation(() async {
        if (device == null) throw StateError('closed file');
        final result = await device.writeBytes(bytes);
        if (!result.success) return result.error ?? 'write failed';
        return true;
      });

  static Future<Object> flush(IODevice? device) => _operation(() async {
    if (device == null) throw StateError('closed file');
    await device.flush();
    return true;
  });

  static Future<Object> setBuffering(
    IODevice? device,
    Object? name,
    int? size,
  ) => _operation(() async {
    if (device == null) throw StateError('closed file');
    final mode = switch (_text(name)) {
      'no' => BufferMode.none,
      'line' => BufferMode.line,
      'full' => BufferMode.full,
      final other => throw ArgumentError.value(other),
    };
    await device.setBuffering(mode, size);
    return true;
  });

  static String _text(Object? bytes) => utf8.decode(bytes as Uint8List);
  IODevice _device(List<Object?> args) =>
      _devices[args.first] ?? (throw StateError('closed file'));

  static Future<Object> _operation(Future<Object> Function() body) async {
    try {
      return await body();
    } catch (error) {
      return error.toString();
    }
  }

  Future<Object> _open(Future<IODevice> pending) => _operation(() async {
    final device = await pending;
    if (_closed != null) {
      await device.close();
      throw StateError('session closed while opening file');
    }
    final id = _nextId++;
    _devices[id] = device;
    return id;
  });

  Future<void> release(int id) {
    final device = _devices.remove(id);
    if (device == null || _devices.values.any((d) => identical(d, device))) {
      return Future.value();
    }
    late final Future<void> pending;
    pending = Future.microtask(device.close)
        .whenComplete(() => _releasing.remove(pending));
    _releasing.add(pending);
    return pending;
  }

  Future<void> close() {
    final previous = _closed;
    if (previous != null) return previous.future;
    final closing = _closed = Completer<void>();
    closing.complete(
      Future.wait([..._releasing, ..._devices.keys.toList().map(release)])
          .then<void>((_) {}),
    );
    return closing.future;
  }
}

import 'dart:typed_data';
import 'dart:convert';

import 'package:lualike/lualike.dart';

import 'file_services.dart';
import 'value_conversion.dart';
import '../lualike_rt.dart' show NativeLuaSession, NativeHostService;

/// Executes Lua 5.5 chunks in one explicitly owned session.
final class ZigLuaRuntime
    implements
        LuaExecutionRuntime,
        LuaFileRuntime,
        LuaGlobalRuntime,
        LuaHostFunctionRuntime,
        LuaNamedBinaryRuntime,
        LuaCloseableRuntime,
        LuaErrorRuntime,
        LuaInvocationRuntime {
  ZigLuaRuntime({
    this.mode = EngineMode.luaBytecode,
    FileManager? fileManager,
    FileSystemProvider? filesystem,
    IODevice? input,
    IODevice? output,
    IODevice? errorOutput,
    DateTime Function()? clock,
  }) {
    validateMode(mode);
    this.fileManager = fileManager ?? FileManager(filesystemRuntime: this);
    if (filesystem != null)
      setFileSystemProvider(filesystem, interpreter: this);
    _files = FileServices(this);
    _session = NativeLuaSession()
      ..releaseFile = _files.release
      ..useDartUnicode()
      ..setVirtualFileLookup(this.fileManager.virtualFile)
      ..setHostServices({
        ..._files.services,
        NativeHostService.moduleFile: (args) async {
          final path = utf8.decode(args.single as Uint8List);
          final contents = await this.fileManager.loadSource(
            path,
            preserveRawBytes: true,
          );
          if (contents == null) return null;
          return latin1.encode(contents);
        },
        if (input != null)
          NativeHostService.stdinSeek: (args) => _seek(input, args),
        if (output != null)
          NativeHostService.stdoutSeek: (args) => _seek(output, args),
        NativeHostService.wallClock: (_) {
          final micros = (clock ?? DateTime.now)().microsecondsSinceEpoch;
          const unit = Duration.microsecondsPerSecond;
          return (micros - micros % unit) ~/ unit;
        },
        if (errorOutput != null) ...{
          NativeHostService.stderrSeek: (args) => _seek(errorOutput, args),
          NativeHostService.stderrWrite: (args) => _write(errorOutput, args),
          NativeHostService.stderrFlush: (_) => errorOutput.flush(),
        },
        if (output != null) ...{
          NativeHostService.stdoutWrite: (args) => _write(output, args),
          NativeHostService.stdoutFlush: (_) => output.flush(),
        },
        if (input != null)
          NativeHostService.stdinBuffer: (args) =>
              FileServices.setBuffering(input, args[0], args[1] as int?),
        if (output != null)
          NativeHostService.stdoutBuffer: (args) =>
              FileServices.setBuffering(output, args[0], args[1] as int?),
        if (errorOutput != null)
          NativeHostService.stderrBuffer: (args) =>
              FileServices.setBuffering(errorOutput, args[0], args[1] as int?),
        if (input != null)
          NativeHostService.stdinRead: (args) async {
            final spec = args.single;
            final format = spec is Uint8List
                ? utf8.decode(spec)
                : spec.toString();
            final result = await input.read(
              format.startsWith('*') ? format.substring(1) : format,
            );
            if (!result.isSuccess) throw StateError(result.error!);
            return _hostValue(result.value);
          },
      });
  }

  static Future<void> _write(IODevice device, List<Object?> args) async {
    final result = await device.writeBytes(args.single as Uint8List);
    if (!result.success)
      throw StateError(result.error ?? 'stream write failed');
  }

  static Future<Object> _seek(IODevice device, List<Object?> args) async {
    try {
      return await device.seek(
        SeekWhence.values[args[0] as int],
        args[1] as int,
      );
    } catch (error) {
      return error.toString();
    }
  }

  @override
  final EngineMode mode;
  @override
  late final FileManager fileManager;
  late final FileServices _files;
  late final NativeLuaSession _session;

  @override
  void validateMode(EngineMode mode) {
    if (mode != EngineMode.luaBytecode) {
      throw ArgumentError.value(
        mode,
        'mode',
        'ZigLuaRuntime only supports EngineMode.luaBytecode',
      );
    }
  }

  @override
  Future<Object?> executeSource(
    String source, {
    required EngineMode mode,
    String? scriptPath,
  }) async {
    validateMode(mode);
    final program = parse(source, url: scriptPath);
    final artifact = CompilePipeline(
      config: CompilePipelineConfig.luaBytecodeOptimized(),
    ).compile(program) as LuaBytecodeArtifact;
    return executeBytecode(
      Uint8List.fromList(artifact.serializedBytes),
      scriptPath: scriptPath,
    );
  }

  @override
  Future<Object?> executeBytecode(Uint8List bytes, {String? scriptPath}) {
    if (scriptPath != null) {
      final script = FileManager.scriptPaths(scriptPath);
      setGlobal('_SCRIPT_PATH', script.path);
      setGlobal('_SCRIPT_DIR', script.directory);
      fileManager.addSearchPath(script.directory);
    }
    return _session.executeResumable(bytes);
  }

  @override
  void expose(String name, Function function) {
    _session.bindFunction(name, (rawArgs) {
      final args = rawArgs.map((raw) => raw.toDartValue()).toList();
      final result = function is Object? Function(List<Value>)
          ? function(args)
          : DartFunction(function).call(args);
      final raw = _hostValue(result);
      return raw is Future ? raw.then(_hostValue) : raw;
    });
  }

  @override
  Never reportHostError(String message) => throw LuaError(message);

  @override
  Object? getGlobal(String name) => _session.getGlobal(name);

  @override
  void setGlobal(String name, Object? value) =>
      _session.setGlobal(name, _hostValue(value));

  @override
  Object? call(String name, List<Object?> args) =>
      _session.call(name, args.map(_hostValue).toList());

  static Object? _hostValue(Object? value) {
    if (value is Value) return value.toNativeValue();
    return value is LuaString ? value.bytes : value;
  }

  @override
  Future<void> close() {
    _session.close();
    return _files.close();
  }
}

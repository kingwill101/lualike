import 'package:lualike/src/builtin_function.dart';
import 'package:lualike/src/runtime/lua_runtime.dart';
import 'package:lualike/src/logging/logger.dart';
import 'package:lualike/src/lua_error.dart';
import 'package:lualike/src/lua_string.dart';
import 'package:lualike/src/number_utils.dart';
import 'package:lualike/src/runtime/lua_results.dart';
import 'package:lualike/src/runtime/lua_slot.dart';
import 'package:lualike/src/stdlib/doc.dart';
import 'package:lualike/src/utils/io_abstractions.dart' as io_abs;
import 'package:lualike/src/utils/platform_utils.dart' as platform;
import 'package:lualike/src/utils/type.dart' show getLuaType;
import 'package:lualike/src/value.dart';

import '../io/filesystem_provider.dart';
import '../io/io_device.dart';
import '../io/lua_file.dart';
import 'library.dart';

/// IO library implementation using the new Library system
class IOLibrary extends Library {
  @override
  String get name => "io";

  @override
  String get description => 'Basic I/O functions for file reading and writing.';

  @override
  Map<String, Function>? getMetamethods(LuaRuntime interpreter) => null;

  @override
  void registerFunctions(LibraryRegistrationContext context) {
    final interpreter = context.interpreter;
    if (interpreter == null) {
      throw StateError('IO library requires interpreter instance');
    }

    // Register all IO functions directly with interpreter reference
    context.define("close", IOClose(interpreter));
    context.define("flush", IOFlush(interpreter));
    context.define("input", IOInput(interpreter));
    context.define("lines", IOLines(interpreter));
    context.define("open", IOOpen(interpreter));
    context.define("output", IOOutput(interpreter));
    context.define("popen", IOPopen(interpreter));
    context.define("read", IORead(interpreter));
    context.define("tmpfile", IOTmpfile(interpreter));
    context.define("type", IOType(interpreter));
    context.define("write", IOWrite(interpreter));

    // Add standard streams. Each runtime owns its wrappers and selected
    // defaults even though the underlying process streams may be shared.
    context.define("stdin", IOLib.registerStdin(interpreter));
    context.define("stdout", IOLib.registerStdout(interpreter));
    context.define(
      "stderr",
      createLuaFile(
        IOLib.stderrDeviceFor(interpreter),
        isStandardFile: true,
        interpreter: context.interpreter,
      ),
    );
  }
}

String _ioString(Object? value) => rawLuaSlotString(value);

List<String> _ioStringList(Iterable<Object?> values) =>
    values.map(_ioString).toList();

LuaFile? extractLuaFile(dynamic value) {
  final raw = rawLuaSlot(value);
  return raw is LuaFile ? raw : null;
}

/// Helper function to check if a value represents a LuaFile
bool isLuaFile(dynamic value) => extractLuaFile(value) != null;

bool _isLuaFileWrapperFor(Value? value, LuaFile file) =>
    identical(extractLuaFile(value), file);

class IOLibraryState {
  FileSystemProvider? fileSystemProvider;
  StdinDevice? stdinDevice;
  StdoutDevice? stdoutDevice;
  StdoutDevice? stderrDevice;
  Value? stdinValue;
  Value? stdoutValue;
  Value? defaultInput;
  Value? defaultOutput;
  bool defaultOutputExplicitlyClosed = false;
}

class IOLib {
  static final IOLibraryState _globalState = IOLibraryState();
  static final Expando<IOLibraryState> _runtimeStates = Expando(
    'lualikeIoState',
  );

  /// Returns the IO state owned by [interpreter], or the legacy global state
  /// when no interpreter is supplied.
  static IOLibraryState stateFor(LuaRuntimeBackend? interpreter) {
    if (interpreter == null) return _globalState;
    return _runtimeStates[interpreter] ??= IOLibraryState();
  }

  static final bool _debugFileOps =
      platform.getEnvironmentVariable('LUALIKE_DEBUG_FILE_OPS') == '1';

  static void _debugOpenFileLog(String message) {
    io_abs.stderr.writeln('[file-debug] $message');
  }

  /// Returns GC roots for [runtime]'s IO state: standard handles plus every
  /// open file registered with that interpreter instance.
  static List<Object?> gcRootsFor(
    LuaRuntime runtime, {
    bool includeOpenFiles = true,
  }) {
    final state = stateFor(runtime);
    final roots = <Object?>[];
    final seen = Expando<bool>('ioGcRootsSeen');

    void add(Value? value) {
      if (value == null) return;
      if (seen[value] == true) return;
      seen[value] = true;
      roots.add(value);
    }

    add(state.stdinValue);
    add(state.stdoutValue);
    add(state.defaultInput);
    add(state.defaultOutput);
    // The AST interpreter also keeps canonical file wrappers alive for aliases
    // in loaded chunks. Bytecode frames enumerate their own live handles.
    if (includeOpenFiles) {
      for (final v in runtime.openFiles) {
        add(v);
      }
    }
    return roots;
  }

  static void registerOpenFile(Value fileValue, {LuaRuntime? interpreter}) {
    final luaFile = extractLuaFile(fileValue);
    if (luaFile != null && !luaFile.isStandardFile) {
      final rt = interpreter ?? fileValue.interpreter;
      rt?.openFiles.add(fileValue);
      if (_debugFileOps) {
        _debugOpenFileLog(
          'register fileValue=${identityHashCode(fileValue)} '
          'raw=${identityHashCode(luaFile)} '
          'device=${identityHashCode(luaFile.device)} '
          'interpreter=${identityHashCode(rt)} '
          'openCount=${rt?.openFiles.length ?? -1}',
        );
      }
    }
  }

  static void unregisterOpenFile(Value fileValue, {LuaRuntime? interpreter}) {
    if (extractLuaFile(fileValue) case final LuaFile luaFile) {
      final rt = interpreter ?? fileValue.interpreter;
      if (_debugFileOps) {
        _debugOpenFileLog(
          'unregister fileValue=${identityHashCode(fileValue)} '
          'raw=${identityHashCode(luaFile)} '
          'device=${identityHashCode(luaFile.device)} '
          'interpreter=${identityHashCode(rt)} '
          'before=${rt?.openFiles.length ?? -1}',
        );
      }
      rt?.openFiles.remove(fileValue);
    }
  }

  static void unregisterOpenFileForLuaFile(
    LuaFile file, {
    LuaRuntime? interpreter,
  }) {
    interpreter?.openFiles.removeWhere(
      (value) => _isLuaFileWrapperFor(value, file),
    );
  }

  static Value? trackedOpenFileWrapper(
    LuaFile file, {
    LuaRuntime? interpreter,
  }) {
    final set = interpreter?.openFiles;
    if (set == null) {
      if (_debugFileOps) {
        _debugOpenFileLog(
          'tracked-miss (no interpreter) raw=${identityHashCode(file)} '
          'device=${identityHashCode(file.device)}',
        );
      }
      return null;
    }
    for (final value in set) {
      if (_isLuaFileWrapperFor(value, file)) {
        if (_debugFileOps) {
          _debugOpenFileLog(
            'tracked-hit fileValue=${identityHashCode(value)} '
            'raw=${identityHashCode(file)} '
            'device=${identityHashCode(file.device)}',
          );
        }
        return value;
      }
    }
    if (_debugFileOps) {
      _debugOpenFileLog(
        'tracked-miss raw=${identityHashCode(file)} '
        'device=${identityHashCode(file.device)} '
        'openCount=${set.length}',
      );
    }
    return null;
  }

  static bool isCurrentDefaultFile(LuaFile file) {
    return isCurrentDefaultFileFor(file);
  }

  static bool isCurrentDefaultFileFor(LuaFile file, {LuaRuntime? interpreter}) {
    final state = stateFor(interpreter);
    return _isLuaFileWrapperFor(state.defaultInput, file) ||
        _isLuaFileWrapperFor(state.defaultOutput, file);
  }

  // Global accessors are retained for hosts that intentionally configure one
  // provider for every runtime. Runtime-aware hosts should use the `For`
  // methods so provider replacement cannot redirect another interpreter.
  static StdinDevice get stdinDevice => stdinDeviceFor(null);

  static StdinDevice stdinDeviceFor(LuaRuntime? interpreter) {
    final state = stateFor(interpreter);
    return state.stdinDevice ??= _globalState.stdinDevice ?? StdinDevice();
  }

  static StdoutDevice get stdoutDevice => stdoutDeviceFor(null);

  static StdoutDevice stdoutDeviceFor(LuaRuntime? interpreter) {
    final state = stateFor(interpreter);
    return state.stdoutDevice ??=
        _globalState.stdoutDevice ?? StdoutDevice(io_abs.stdout, false);
  }

  static StdoutDevice get stderrDevice => stderrDeviceFor(null);

  static StdoutDevice stderrDeviceFor(LuaRuntime? interpreter) {
    final state = stateFor(interpreter);
    return state.stderrDevice ??=
        _globalState.stderrDevice ?? StdoutDevice(io_abs.stderr);
  }

  static FileSystemProvider get fileSystemProvider =>
      fileSystemProviderFor(null);

  static FileSystemProvider fileSystemProviderFor(
    LuaRuntimeBackend? interpreter,
  ) {
    final state = stateFor(interpreter);
    return state.fileSystemProvider ??=
        _globalState.fileSystemProvider ?? FileSystemProvider();
  }

  static set fileSystemProvider(FileSystemProvider provider) {
    setFileSystemProviderFor(provider);
  }

  static void setFileSystemProviderFor(
    FileSystemProvider provider, {
    LuaRuntimeBackend? interpreter,
  }) {
    Logger.debugLazy(
      () => 'Setting file system provider to: ${provider.providerName}',
      category: 'FileSystem',
    );
    stateFor(interpreter).fileSystemProvider = provider;
  }

  static set stdinDevice(StdinDevice device) {
    _globalState.stdinDevice = device;
    _globalState.stdinValue = null;
  }

  static void setStdinDeviceFor(StdinDevice device, LuaRuntime interpreter) {
    final state = stateFor(interpreter);
    state.stdinDevice = device;
    state.stdinValue = null;
  }

  static set stdoutDevice(StdoutDevice device) {
    _globalState.stdoutDevice = device;
    _globalState.stdoutValue = null;
  }

  static void setStdoutDeviceFor(StdoutDevice device, LuaRuntime interpreter) {
    final state = stateFor(interpreter);
    state.stdoutDevice = device;
    state.stdoutValue = null;
  }

  static set stderrDevice(StdoutDevice device) {
    _globalState.stderrDevice = device;
  }

  static void setStderrDeviceFor(StdoutDevice device, LuaRuntime interpreter) {
    stateFor(interpreter).stderrDevice = device;
  }

  static Value registerStdin(LuaRuntime interpreter) {
    final state = stateFor(interpreter);
    return state.stdinValue ??= createLuaFile(
      stdinDeviceFor(interpreter),
      isStandardFile: true,
      interpreter: interpreter,
    );
  }

  static Value registerStdout(LuaRuntime interpreter) {
    final state = stateFor(interpreter);
    return state.stdoutValue ??= createLuaFile(
      stdoutDeviceFor(interpreter),
      isStandardFile: true,
      interpreter: interpreter,
    );
  }

  static Value get defaultInput => defaultInputFor(null);

  static Value defaultInputFor(LuaRuntime? interpreter) {
    final state = stateFor(interpreter);
    Logger.debugLazy(() => 'Getting default input', category: 'IO');
    return state.defaultInput ??=
        state.stdinValue ??
        createLuaFile(
          stdinDeviceFor(interpreter),
          isStandardFile: true,
          interpreter: interpreter,
        );
  }

  static set defaultInput(Value? file) {
    setDefaultInputFor(file);
  }

  static void setDefaultInputFor(Value? file, {LuaRuntime? interpreter}) {
    stateFor(interpreter).defaultInput = file;
  }

  static Value get defaultOutput => defaultOutputFor(null);

  static Value defaultOutputFor(LuaRuntime? interpreter) {
    final state = stateFor(interpreter);
    return state.defaultOutput ??=
        state.stdoutValue ??
        createLuaFile(
          stdoutDeviceFor(interpreter),
          isStandardFile: true,
          interpreter: interpreter,
        );
  }

  static set defaultOutput(Value? file) {
    setDefaultOutputFor(file);
  }

  static void setDefaultOutputFor(Value? file, {LuaRuntime? interpreter}) {
    stateFor(interpreter).defaultOutput = file;
  }

  static Future<void> reset({LuaRuntime? interpreter}) async {
    final state = stateFor(interpreter);
    final defaultInputValue = state.defaultInput;
    final defaultInputFile = extractLuaFile(defaultInputValue);
    if (defaultInputFile != null && defaultInputFile.device is! StdinDevice) {
      await defaultInputFile.close();
      unregisterOpenFileForLuaFile(
        defaultInputFile,
        interpreter: defaultInputValue?.interpreter,
      );
    }
    state.defaultInput = null;

    final defaultOutputValue = state.defaultOutput;
    final defaultOutputFile = extractLuaFile(defaultOutputValue);
    if (defaultOutputFile != null &&
        defaultOutputFile.device is! StdoutDevice) {
      await defaultOutputFile.close();
      unregisterOpenFileForLuaFile(
        defaultOutputFile,
        interpreter: defaultOutputValue?.interpreter,
      );
    }
    state.defaultOutput = null;
    state.defaultOutputExplicitlyClosed = false;
    state.stdinValue = null;
    state.stdoutValue = null;
  }
}

class IOClose extends BuiltinFunction {
  IOClose([super.interpreter]);

  @override
  FunctionDoc? get doc => FunctionDoc(
    summary: 'Closes an open file handle, or closes the default output file.',
    params: [
      DocParam(
        'file',
        'file',
        'Optional file handle to close.',
        optional: true,
      ),
    ],
    returns: 'true on success, or nil + error on failure.',
    category: 'io',
    example: 'io.close(file)',
  );

  @override
  Future<Object?> call(List<Object?> args) async {
    Logger.debugLazy(() => 'Executing IO close', category: 'IO');
    if (args.isEmpty) {
      Logger.debugLazy(() => 'Closing default output', category: 'IO');
      final state = IOLib.stateFor(interpreter);
      final defaultOutput = IOLib.defaultOutputFor(interpreter);
      final luaFile = extractLuaFile(defaultOutput)!;
      final result = await luaFile.close();
      state.defaultOutputExplicitlyClosed = true;
      Logger.debugLazy(
        () => 'Set _defaultOutputExplicitlyClosed to true',
        category: 'IO',
      );
      state.defaultOutput = null; // Reset to stdout on next access
      if (result.isNotEmpty && result[0] == true) {
        IOLib.unregisterOpenFileForLuaFile(luaFile, interpreter: interpreter);
      }
      return LuaResults(result);
    }

    final file = args[0];
    if (!isLuaFile(file)) {
      Logger.debugLazy(
        () => 'Attempt to close non-file object',
        category: 'IO',
      );
      return LuaResults([null, "attempt to close a non-file object"]);
    }

    Logger.debugLazy(() => 'Closing file', category: 'IO');
    final luaFile = extractLuaFile(file)!;
    final runtime = (file is Value ? file.interpreter : null) ?? interpreter;

    // Check if this is a standard file (stdin, stdout, stderr)
    if (luaFile.isStandardFile) {
      Logger.debugLazy(() => 'Cannot close standard file', category: 'IO');
      return primitiveValue(false); // Standard files cannot be closed
    }

    // Check if file is already closed
    if (luaFile.isClosed) {
      Logger.debugLazy(() => 'File is already closed', category: 'IO');

      // Special handling for default input/output files
      // If this is the default input or output file that was closed (e.g., by GC),
      // we should return success rather than throwing an error
      if (IOLib.isCurrentDefaultFileFor(luaFile, interpreter: runtime)) {
        Logger.debugLazy(
          () => 'Default input/output file already closed, returning success',
          category: 'IO',
        );
        return LuaResults([true]);
      }

      // For other files, throw an error as expected
      throw LuaError("closed file");
    }

    final result = await luaFile.close();
    if (result.isNotEmpty && result[0] == true) {
      IOLib.unregisterOpenFileForLuaFile(luaFile, interpreter: runtime);
    }
    final state = IOLib.stateFor(interpreter);
    if (_isLuaFileWrapperFor(state.defaultOutput, luaFile)) {
      // When closing the current output file, revert to stdout
      Logger.debugLazy(
        () => 'Resetting default output to stdout',
        category: 'IO',
      );
      state.defaultOutput = null;
    }

    // Note: We don't reset _defaultInput to null here because we want
    // subsequent io.read calls to detect the closed file and throw an error
    return LuaResults(result);
  }
}

class IOFlush extends BuiltinFunction {
  IOFlush([super.interpreter]);

  @override
  FunctionDoc? get doc => FunctionDoc(
    summary: 'Flushes buffered data to the default output file.',
    params: [],
    returns: 'Nothing.',
    category: 'io',
    example: 'io.flush()',
  );

  @override
  Future<Object?> call(List<Object?> args) async {
    Logger.debugLazy(() => 'Executing IO flush', category: 'IO');
    final defaultOutput = IOLib.defaultOutputFor(interpreter);
    final luaFile = extractLuaFile(defaultOutput)!;
    final result = await luaFile.flush();
    return LuaResults(result);
  }
}

class IOInput extends BuiltinFunction {
  IOInput([super.interpreter]);

  @override
  FunctionDoc? get doc => FunctionDoc(
    summary: 'Sets or returns the default input file.',
    params: [
      DocParam(
        'file',
        'file|string',
        'A file handle or filename to use as default input.',
        optional: true,
      ),
    ],
    returns: 'The default input file handle.',
    category: 'io',
    example: 'io.input("input.txt")',
  );

  @override
  Future<Object?> call(List<Object?> args) async {
    Logger.debugLazy(() => 'Executing IO input', category: 'IO');
    if (args.isEmpty) {
      Logger.debugLazy(() => 'Returning default input', category: 'IO');
      return IOLib.defaultInputFor(interpreter);
    }

    Value? newFile;
    Object? result;

    if (isLuaFile(args[0])) {
      Logger.debugLazy(
        () => 'Setting default input to provided file',
        category: 'IO',
      );
      newFile = args[0] as Value;
      result = args[0];
    } else {
      final argument = args[0];
      if (!isLuaStringSlot(argument)) {
        throw LuaError.typeError(
          "bad argument #1 to 'input' (FILE* expected, got ${getLuaType(argument)})",
        );
      }
      final filename = _ioString(argument);
      Logger.debugLazy(
        () => 'Opening file for input: $filename',
        category: 'IO',
      );
      try {
        final device = await IOLib.fileSystemProviderFor(
          interpreter,
        ).openFile(filename, "r");
        newFile = createLuaFile(device, interpreter: interpreter);
        result = newFile;
      } catch (e) {
        Logger.debugLazy(() => 'Error opening file: $e', category: 'IO');
        // Match Lua's behavior: throw an error instead of returning error values
        throw LuaError("cannot open file '$filename' ($e)");
      }
    }

    // Do not auto-close the previous default input (matches Lua semantics),
    // but once it is no longer the default handle it should not stay pinned as
    // an interpreter-global GC root solely through openFiles.
    final state = IOLib.stateFor(interpreter);
    final previousDefault = state.defaultInput;
    if (!identical(previousDefault, newFile)) {
      if (previousDefault != null) {
        IOLib.unregisterOpenFile(previousDefault, interpreter: interpreter);
      }
      state.defaultInput = newFile;
    }
    return result;
  }
}

class IOLines extends BuiltinFunction {
  IOLines([super.interpreter]);

  @override
  FunctionDoc? get doc => FunctionDoc(
    summary: 'Returns an iterator function that reads lines from a file.',
    params: [
      DocParam(
        'filename',
        'string',
        'Optional filename to read from.',
        optional: true,
      ),
      DocParam('...', 'any', 'Optional read format arguments.', optional: true),
    ],
    returns: 'An iterator function for reading lines.',
    category: 'io',
    example: 'for line in io.lines("file.txt") do print(line) end',
  );

  @override
  Future<Object?> call(List<Object?> args) async {
    Logger.debugLazy(
      () => 'Executing IO lines with ${args.length} args',
      category: 'IO',
    );

    // Log the arguments
    for (int i = 0; i < args.length; i++) {
      final arg = args[i];
      final rawArg = rawLuaSlot(arg);
      Logger.debugLazy(
        () => 'Arg $i: $rawArg (type: ${rawArg.runtimeType})',
        category: 'IO',
      );
    }

    // Check for too many arguments (Lua limit is around 251)
    if (args.length > 251) {
      throw LuaError("too many arguments");
    }

    Value fileValue;
    List<String> formats;

    if (args.isEmpty) {
      Logger.debugLazy(
        () => 'Using default input for lines (no args)',
        category: 'IO',
      );
      Logger.debugLazy(() => 'About to get defaultInput...', category: 'IO');
      fileValue = IOLib.defaultInputFor(interpreter);
      Logger.debugLazy(() => 'Got defaultInput: $fileValue', category: 'IO');
      formats = ["l"];
      Logger.debugLazy(() => 'About to call file.lines()...', category: 'IO');
      final luaFile = extractLuaFile(fileValue)!;
      return await luaFile.lines(formats, false, fileValue);
    } else if (isLuaFile(args[0])) {
      Logger.debugLazy(() => 'Using provided file for lines', category: 'IO');
      fileValue = args[0] as Value;
      final luaFile = extractLuaFile(fileValue)!;
      formats = _ioStringList(args.skip(1));
      if (formats.isEmpty) formats = ["l"];
      return await luaFile.lines(formats, false, fileValue);
    } else if (rawLuaSlot(args[0]) != null) {
      Logger.debugLazy(() => 'Opening new file for lines', category: 'IO');
      final filename = _ioString(args[0]);
      try {
        final device = await IOLib.fileSystemProviderFor(
          interpreter,
        ).openFile(filename, "r");
        final luaFile = LuaFile(device);
        formats = _ioStringList(args.skip(1));
        if (formats.isEmpty) formats = ["l"];
        final toClose = wrapLuaFileValue(luaFile);
        final iterator = await luaFile.lines(
          formats,
          true,
          toClose,
        ); // closeOnEof = true for io.lines(filename)
        return LuaResults([
          iterator,
          primitiveValue(null),
          primitiveValue(null),
          toClose,
        ]);
      } catch (e) {
        Logger.debugLazy(() => 'Error opening file: $e', category: 'IO');
        throw LuaError(e.toString());
      }
    } else {
      // First argument is nil, use default input
      Logger.debugLazy(
        () => 'Using default input for lines (nil argument)',
        category: 'IO',
      );
      Logger.debugLazy(
        () => 'About to get defaultInput for nil case...',
        category: 'IO',
      );
      fileValue = IOLib.defaultInputFor(interpreter);
      Logger.debugLazy(
        () => 'Got defaultInput for nil case: $fileValue',
        category: 'IO',
      );
      final luaFile = extractLuaFile(fileValue)!;
      formats = _ioStringList(args.skip(1));
      if (formats.isEmpty) formats = ["l"];
      Logger.debugLazy(
        () =>
            'About to call file.lines() for nil case with formats: $formats...',
        category: 'IO',
      );
      return await luaFile.lines(formats, false, fileValue);
    }
  }
}

class IOOpen extends BuiltinFunction {
  IOOpen([super.interpreter]);

  @override
  FunctionDoc? get doc => FunctionDoc(
    summary: 'Opens a file for reading or writing.',
    params: [
      DocParam('filename', 'string', 'Path to the file.'),
      DocParam(
        'mode',
        'string',
        'File mode: "r", "w", "a", "r+", "w+", "a+" (default "r").',
        optional: true,
      ),
    ],
    returns: 'A file handle, or nil + error message.',
    category: 'io',
    example: 'local f, err = io.open("file.txt", "r")',
  );

  @override
  Future<Object?> call(List<Object?> args) async {
    Logger.debugLazy(() => 'Executing IO open', category: 'IO');
    if (args.isEmpty) {
      Logger.debugLazy(() => 'Missing filename', category: 'IO');
      return LuaResults([null, "missing filename"]);
    }

    final filename = _ioString(args[0]);
    final mode = args.length > 1 ? _ioString(args[1]) : "r";
    Logger.debugLazy(
      () => 'Opening file: $filename with mode: $mode',
      category: 'IO',
    );

    try {
      final device = await IOLib.fileSystemProviderFor(
        interpreter,
      ).openFile(filename, mode);
      return createLuaFile(device, interpreter: interpreter);
    } catch (e) {
      Logger.debugLazy(() => 'Error opening file: $e', category: 'IO');

      // Invalid mode should throw (not return tuple)
      if (e is LuaError && e.message == "invalid mode") {
        rethrow;
      }

      // File system errors should return tuple
      final errno = io_abs.extractOsErrorCode(e);
      return LuaResults([null, e.toString(), errno]);
    }
  }
}

class IOOutput extends BuiltinFunction {
  IOOutput([super.interpreter]);

  @override
  FunctionDoc? get doc => FunctionDoc(
    summary: 'Sets or returns the default output file.',
    params: [
      DocParam(
        'file',
        'file|string',
        'A file handle or filename to use as default output.',
        optional: true,
      ),
    ],
    returns: 'The default output file handle.',
    category: 'io',
    example: 'io.output("output.txt")',
  );

  @override
  Future<Object?> call(List<Object?> args) async {
    Logger.debugLazy(() => 'IOOutput.call() started', category: 'IO');
    if (args.isEmpty) {
      Logger.debugLazy(
        () => 'No args - returning default output',
        category: 'IO',
      );
      return IOLib.defaultOutputFor(interpreter);
    }

    Logger.debugLazy(
      () => 'IOOutput.call() processing arguments',
      category: 'IO',
    );
    Value? newFile;

    if (isLuaFile(args[0])) {
      Logger.debugLazy(
        () => 'Arg is LuaFile - setting as output',
        category: 'IO',
      );
      newFile = args[0] as Value;
    } else {
      final argument = args[0];
      if (!isLuaStringSlot(argument)) {
        throw LuaError.typeError(
          "bad argument #1 to 'output' (FILE* expected, got ${getLuaType(argument)})",
        );
      }
      final filename = _ioString(argument);
      Logger.debugLazy(
        () => 'Arg is filename: $filename - opening file',
        category: 'IO',
      );

      Logger.debugLazy(
        () => 'About to call fileSystemProvider.openFile',
        category: 'IO',
      );
      try {
        final device = await IOLib.fileSystemProviderFor(
          interpreter,
        ).openFile(filename, "w");
        Logger.debugLazy(
          () => 'fileSystemProvider.openFile succeeded',
          category: 'IO',
        );

        Logger.debugLazy(() => 'Creating LuaFile wrapper', category: 'IO');
        newFile = createLuaFile(device, interpreter: interpreter);
        Logger.debugLazy(() => 'File opening complete', category: 'IO');
      } catch (e) {
        Logger.debugLazy(() => 'File opening failed: $e', category: 'IO');
        rethrow;
      }
    }

    Logger.debugLazy(
      () => 'About to handle current default output',
      category: 'IO',
    );
    // Avoid hanging - just set the new output without closing problematic files
    final state = IOLib.stateFor(interpreter);
    final previousDefault = state.defaultOutput;
    final currentFile = extractLuaFile(previousDefault);
    if (currentFile != null) {
      if (currentFile.device is! StdoutDevice) {
        Logger.debugLazy(
          () => 'Closing previous default output before replacement',
          category: 'IO',
        );
        await currentFile.close();
        IOLib.unregisterOpenFileForLuaFile(
          currentFile,
          interpreter: interpreter,
        );
      }
    }

    if (previousDefault != null && !identical(previousDefault, newFile)) {
      IOLib.unregisterOpenFile(previousDefault, interpreter: interpreter);
    }

    Logger.debugLazy(() => 'Setting new default output', category: 'IO');
    state.defaultOutput = newFile;
    state.defaultOutputExplicitlyClosed =
        false; // Reset the flag when setting new output
    Logger.debugLazy(
      () => 'Reset _defaultOutputExplicitlyClosed to false',
      category: 'IO',
    );
    Logger.debugLazy(() => 'IOOutput.call() completed', category: 'IO');
    return newFile;
  }
}

class IOPopen extends BuiltinFunction {
  IOPopen([super.interpreter]);

  @override
  FunctionDoc? get doc => FunctionDoc(
    summary: 'Opens a process by running a command.',
    params: [
      DocParam('prog', 'string', 'The program/command to run.'),
      DocParam(
        'mode',
        'string',
        '"r" to read from process stdout, "w" to write to stdin.',
      ),
    ],
    returns: 'A file handle for the process, or nil + error.',
    category: 'io',
    example: 'local f = io.popen("ls", "r")',
  );

  @override
  Future<Object?> call(List<Object?> args) async {
    Logger.debugLazy(() => 'Executing IO popen', category: 'IO');
    if (args.isEmpty) {
      throw LuaError.typeError("io.popen requires a command string");
    }

    final cmd = _ioString(args[0]);
    var mode = args.length > 1 ? _ioString(args[1]) : 'r';

    // Only 'r' or 'w' (optionally with trailing 'b') are valid for popen
    if (mode.endsWith('b')) {
      mode = mode.substring(0, mode.length - 1);
    }
    if (mode != 'r' && mode != 'w') {
      throw LuaError('invalid mode');
    }

    try {
      final device = await ProcessIODevice.start(cmd, mode);

      final file = PopenLuaFile(device);
      return wrapLuaFileValue(file, interpreter: interpreter);
    } catch (e) {
      Logger.debugLazy(
        () => 'Error starting popen process: $e',
        category: 'IO',
      );
      return LuaResults([null, e.toString()]);
    }
  }
}

class IORead extends BuiltinFunction {
  IORead([super.interpreter]);

  @override
  FunctionDoc? get doc => FunctionDoc(
    summary: 'Reads from the default input file.',
    params: [
      DocParam(
        '...',
        'string|number',
        'Read formats: "*l" (line), "*a" (all), "*n" (number), or a number (chars).',
        optional: true,
      ),
    ],
    returns: 'The read data, or nil on EOF.',
    category: 'io',
    example: 'local content = io.read("*a")',
  );

  @override
  Future<Object?> call(List<Object?> args) async {
    Logger.debugLazy(() => 'Executing IO read', category: 'IO');

    final formats = args.isEmpty ? ["l"] : _ioStringList(args);
    Logger.debugLazy(() => 'Reading with formats: $formats', category: 'IO');
    final results = <Object?>[];
    bool encounteredFailure = false;

    for (final format in formats) {
      if (encounteredFailure) {
        // If any previous read failed, all subsequent reads return nil
        results.add(null);
        continue;
      }

      Logger.debugLazy(() => 'Reading format: $format', category: 'IO');

      try {
        final defaultInput = IOLib.defaultInputFor(interpreter);
        final luaFile = extractLuaFile(defaultInput)!;
        final result = await luaFile.read(format);
        if (format == '1') {
          final v = result.isNotEmpty ? result[0] : null;
          if (v is LuaString) {
            Logger.debugLazy(
              () =>
                  'IORead(1): byte=${v.bytes.isNotEmpty ? v.bytes[0] : 'nil'}',
              category: 'IO',
            );
          } else {
            Logger.debugLazy(
              () => 'IORead(1): non-LuaString value=$v',
              category: 'IO',
            );
          }
        }

        // Check if this is an error or EOF condition
        if (result[0] == null && result.length > 1 && result[1] != null) {
          // This is an error
          Logger.debugLazy(
            () => 'Error reading format: ${result[1]}',
            category: 'IO',
          );
          return LuaResults(result);
        }

        if (result[0] == null) {
          // This read failed (EOF or parse error), mark failure for subsequent reads
          encounteredFailure = true;
        }

        // Even if null (EOF), add it to results
        results.add(result[0]);
      } catch (e) {
        // Catch device-level errors and convert to expected error message
        Logger.debugLazy(
          () => 'IORead caught exception: ${e.toString()}',
          category: 'IO',
        );
        if (e.toString().contains("attempt to use a closed file")) {
          Logger.debugLazy(
            () => 'Converting closed file error to input file closed',
            category: 'IO',
          );
          throw LuaError(" input file is closed");
        }
        // Re-throw other errors as-is
        Logger.debugLazy(() => 'Re-throwing exception as-is', category: 'IO');
        rethrow;
      }
    }

    return LuaResults(results);
  }
}

class IOTmpfile extends BuiltinFunction {
  IOTmpfile([super.interpreter]);

  @override
  FunctionDoc? get doc => FunctionDoc(
    summary: 'Returns a handle for a temporary file opened in "w+" mode.',
    params: [],
    returns: 'A temporary file handle.',
    category: 'io',
    example: 'local f = io.tmpfile()',
  );

  @override
  Future<Object?> call(List<Object?> args) async {
    Logger.debugLazy(() => 'Executing IO tmpfile', category: 'IO');
    try {
      final device = await IOLib.fileSystemProviderFor(
        interpreter,
      ).createTempFile('lua_temp');
      return createLuaFile(device, interpreter: interpreter);
    } catch (e) {
      Logger.debugLazy(
        () => 'Error creating temporary file: $e',
        category: 'IO',
      );
      return LuaResults([null, e.toString()]);
    }
  }
}

class IOType extends BuiltinFunction {
  IOType([super.interpreter]);

  @override
  FunctionDoc? get doc => FunctionDoc(
    summary:
        'Returns "file" if the given object is a file handle, "closed file" if closed, or nil otherwise.',
    params: [DocParam('obj', 'any', 'The object to check.')],
    returns: '"file", "closed file", or nil.',
    category: 'io',
    example: 'print(io.type(f))',
  );

  @override
  Future<Object?> call(List<Object?> args) async {
    Logger.debugLazy(() => 'Executing IO type', category: 'IO');
    if (args.isEmpty) return primitiveValue(null);

    final obj = args[0];
    if (!isLuaFile(obj)) return primitiveValue(null);

    final file = extractLuaFile(obj)!;
    final type = file.isClosed ? "closed file" : "file";
    Logger.debugLazy(() => 'File type: $type', category: 'IO');
    return dartStringValue(type);
  }
}

class IOWrite extends BuiltinFunction {
  IOWrite([super.interpreter]);

  @override
  FunctionDoc? get doc => FunctionDoc(
    summary: 'Writes values to the default output file.',
    params: [DocParam('...', 'any', 'Values to write (converted to strings).')],
    returns: 'The file handle.',
    category: 'io',
    example: 'io.write("hello ", "world\\n")',
  );

  @override
  Future<Object?> call(List<Object?> args) async {
    Logger.debugLazy(() => 'Executing IO write', category: 'IO');

    // Check if default output was explicitly closed
    Logger.debugLazy(
      () =>
          'Checking _defaultOutputExplicitlyClosed: ${IOLib.stateFor(interpreter).defaultOutputExplicitlyClosed}',
      category: 'IO',
    );
    if (IOLib.stateFor(interpreter).defaultOutputExplicitlyClosed) {
      Logger.debugLazy(
        () => 'Default output was explicitly closed, throwing error',
        category: 'IO',
      );
      throw LuaError(" output file is closed");
    }

    if (args.isEmpty) {
      Logger.debugLazy(() => 'No arguments to write', category: 'IO');
      return LuaResults([true]);
    }

    for (final arg in args) {
      final rawVal = rawLuaSlot(arg);
      try {
        final defaultOutput = IOLib.defaultOutputFor(interpreter);
        final luaFile = extractLuaFile(defaultOutput)!;
        if (rawVal is LuaString) {
          final bytes = rawVal.bytes;
          Logger.debugLazy(
            () => 'Writing ${bytes.length} raw bytes',
            category: 'IO',
          );
          final result = await luaFile.writeBytes(bytes);
          if (result[0] == null) {
            Logger.debugLazy(
              () => 'Error writing raw bytes: ${result[1]}',
              category: 'IO',
            );
            return LuaResults(result);
          }
        } else if (rawVal is String || rawVal is num || rawVal is BigInt) {
          final str = rawVal.toString();
          Logger.debugLazy(() => 'Writing string: $str', category: 'IO');
          final result = await luaFile.write(str);
          if (result[0] == null) {
            Logger.debugLazy(
              () => 'Error writing: ${result[1]}',
              category: 'IO',
            );
            return LuaResults(result);
          }
        } else {
          throw LuaError.typeError(
            "bad argument #1 to 'io.write' (string expected, got ${getLuaType(arg)})",
          );
        }
      } catch (e) {
        // Catch device-level errors and convert to expected error message
        Logger.debugLazy(
          () => 'IOWrite caught exception: ${e.toString()}',
          category: 'IO',
        );
        if (e.toString().contains("attempt to use a closed file")) {
          Logger.debugLazy(
            () => 'Converting closed file error to output file closed',
            category: 'IO',
          );
          throw LuaError(" output file is closed");
        }
        // Re-throw other errors as-is
        Logger.debugLazy(() => 'Re-throwing exception as-is', category: 'IO');
        rethrow;
      }
    }

    // Get current Library metamethods from interpreter
    final state = IOLib.stateFor(interpreter);
    if (state.defaultOutput != null) {
      return state.defaultOutput;
    }
    return IOLib.defaultOutputFor(interpreter);
  }
}

// File method implementations that work on LuaFile objects
class FileClose extends BuiltinFunction {
  FileClose([super.interpreter]);

  @override
  FunctionDoc? get doc => FunctionDoc(
    summary: 'Closes this file handle.',
    params: [],
    returns: 'true on success, or nil + error.',
    category: 'io',
    example: 'file:close()',
  );

  @override
  Future<Object?> call(List<Object?> args) async {
    Logger.debugLazy(() => 'File method: close', category: 'IO');

    if (args.isEmpty) {
      throw LuaError("got no value");
    }

    final file = args[0];
    if (!isLuaFile(file)) {
      Logger.debugLazy(
        () =>
            'Attempt to close non-file object file type: ${file.runtimeType} and value: $file',
        category: 'IO',
      );
      throw LuaError.typeError("file expected");
    }

    final luaFile = extractLuaFile(file)!;
    final runtime = (file is Value ? file.interpreter : null) ?? interpreter;

    // Check if this is a standard file (stdin, stdout, stderr)
    if (luaFile.isStandardFile) {
      Logger.debugLazy(() => 'Cannot close standard file', category: 'IO');
      return primitiveValue(false); // Standard files cannot be closed
    }

    final result = await luaFile.close();

    if (result.isNotEmpty && result[0] == true) {
      // Unregister from the per-interpreter open-files set using the file
      // Value's own interpreter reference (args[0] carries it).
      final fileValue = file is Value ? file : null;
      IOLib.unregisterOpenFileForLuaFile(
        luaFile,
        interpreter: fileValue?.interpreter ?? runtime,
      );
    }

    // If this file was the current default output, reset it to stdout
    final state = IOLib.stateFor(runtime);
    if (_isLuaFileWrapperFor(state.defaultOutput, luaFile)) {
      Logger.debugLazy(
        () => 'Resetting default output to stdout after file close',
        category: 'IO',
      );
      state.defaultOutput = null;
      state.defaultOutputExplicitlyClosed = false; // Reset the flag
    }

    // Similarly for default input
    if (_isLuaFileWrapperFor(state.defaultInput, luaFile)) {
      Logger.debugLazy(
        () => 'Resetting default input to stdin after file close',
        category: 'IO',
      );
      state.defaultInput = null;
    }

    return LuaResults(result);
  }
}

class FileFlush extends BuiltinFunction {
  FileFlush([super.interpreter]);

  @override
  FunctionDoc? get doc => FunctionDoc(
    summary: 'Flushes buffered data to this file.',
    params: [],
    returns: 'Nothing.',
    category: 'io',
    example: 'file:flush()',
  );

  @override
  Future<Object?> call(List<Object?> args) async {
    Logger.debugLazy(() => 'File method: flush', category: 'IO');
    final file = args[0];
    if (!isLuaFile(file)) {
      throw LuaError.typeError("file expected");
    }
    final result = await extractLuaFile(file)!.flush();
    return LuaResults(result);
  }
}

class FileRead extends BuiltinFunction {
  FileRead([super.interpreter]);

  @override
  FunctionDoc? get doc => FunctionDoc(
    summary: 'Reads data from this file using the specified formats.',
    params: [
      DocParam(
        '...',
        'string|number',
        'Read formats: "*l" (line), "*a" (all), "*n" (number), or a number (chars).',
        optional: true,
      ),
    ],
    returns: 'The read data, or nil on EOF.',
    category: 'io',
    example: 'local line = file:read("*l")',
  );

  @override
  Future<Object?> call(List<Object?> args) async {
    Logger.debugLazy(() => 'File method: read', category: 'IO');
    final file = args[0];
    if (!isLuaFile(file)) {
      throw LuaError.typeError("file expected");
    }

    // Skip the self parameter
    final actualArgs = args.skip(1).toList();
    final formats = actualArgs.isNotEmpty ? _ioStringList(actualArgs) : ["l"];

    final luaFile = extractLuaFile(file)!;
    final results = <Object?>[];
    bool encounteredFailure = false;

    for (final format in formats) {
      if (encounteredFailure) {
        // If any previous read failed, all subsequent reads return nil
        results.add(null);
        continue;
      }

      final result = await luaFile.read(format);
      if (result[0] == null && result.length > 1 && result[1] != null) {
        // This is an error (not just EOF), return the error immediately
        return LuaResults(result);
      }

      if (result[0] == null) {
        // This read failed (EOF or parse error), mark failure for subsequent reads
        encounteredFailure = true;
      }

      results.add(result[0]);
    }

    return LuaResults(results);
  }
}

class FileWrite extends BuiltinFunction {
  FileWrite([super.interpreter]);

  @override
  FunctionDoc? get doc => FunctionDoc(
    summary: 'Writes values to this file.',
    params: [DocParam('...', 'any', 'Values to write (converted to strings).')],
    returns: 'The file handle.',
    category: 'io',
    example: 'file:write("data\\n")',
  );

  @override
  Future<Object?> call(List<Object?> args) async {
    Logger.debugLazy(() => 'File method: write', category: 'IO');
    final file = args[0];
    if (!isLuaFile(file)) {
      throw LuaError.typeError("file expected");
    }

    // Skip the self parameter
    final actualArgs = args.skip(1).toList();
    // In Lua, file:write returns the file handle on success to allow chaining.
    // Even when called with no arguments, it should return the file itself.
    if (actualArgs.isEmpty) {
      return file;
    }

    final luaFile = extractLuaFile(file)!;
    for (final arg in actualArgs) {
      final rawVal = rawLuaSlot(arg);
      List<Object?> result;
      if (rawVal is LuaString) {
        final bytes = rawVal.bytes;
        Logger.debugLazy(
          () => 'File:write raw ${bytes.length} bytes',
          category: 'IO',
        );
        result = await luaFile.writeBytes(bytes);
      } else {
        final str = rawVal.toString();
        result = await luaFile.write(str);
      }
      if (result[0] == null) {
        // On failure, propagate the (nil, errmsg[, errno]) tuple.
        return LuaResults(result);
      }
    }
    // Success: return the file handle (self) for chaining.
    return file;
  }
}

class FileSeek extends BuiltinFunction {
  FileSeek([super.interpreter]);

  @override
  FunctionDoc? get doc => FunctionDoc(
    summary: 'Sets and returns the current file position.',
    params: [
      DocParam(
        'whence',
        'string',
        'Position: "set" (start), "cur" (current), "end" (end). Defaults to "cur".',
        optional: true,
      ),
      DocParam(
        'offset',
        'number',
        'Offset in bytes (defaults to 0).',
        optional: true,
      ),
    ],
    returns: 'The new position from the beginning of the file.',
    category: 'io',
    example: 'file:seek("set", 0)',
  );

  @override
  Future<Object?> call(List<Object?> args) async {
    Logger.debugLazy(() => 'File method: seek', category: 'IO');
    final file = args[0];
    if (!isLuaFile(file)) {
      throw LuaError.typeError("file expected");
    }

    // Skip the self parameter
    final actualArgs = args.skip(1).toList();
    final whence = actualArgs.isNotEmpty ? _ioString(actualArgs[0]) : "cur";
    final offset = actualArgs.length > 1 ? rawLuaSlot(actualArgs[1]) as int : 0;

    final result = await extractLuaFile(file)!.seek(whence, offset);
    return LuaResults(result);
  }
}

class FileLines extends BuiltinFunction {
  FileLines([super.interpreter]);

  @override
  FunctionDoc? get doc => FunctionDoc(
    summary: 'Returns an iterator function that reads lines from this file.',
    params: [
      DocParam('...', 'any', 'Optional read format arguments.', optional: true),
    ],
    returns: 'An iterator function.',
    category: 'io',
    example: 'for line in file:lines() do print(line) end',
  );

  @override
  Future<Object?> call(List<Object?> args) async {
    Logger.debugLazy(() => 'File method: lines', category: 'IO');
    final file = args[0];
    if (!isLuaFile(file)) {
      throw LuaError.typeError("file expected");
    }

    // Skip the self parameter
    final actualArgs = args.skip(1).toList();
    final formats = actualArgs.isNotEmpty ? _ioStringList(actualArgs) : ["l"];

    final result = await extractLuaFile(
      file,
    )!.lines(formats, false, file as Value);
    return result;
  }
}

class FileSetvbuf extends BuiltinFunction {
  FileSetvbuf([super.interpreter]);

  @override
  FunctionDoc? get doc => FunctionDoc(
    summary: 'Sets the buffering mode for this file.',
    params: [
      DocParam('mode', 'string', 'Buffering mode: "full", "line", or "no".'),
      DocParam('size', 'number', 'Buffer size (optional).', optional: true),
    ],
    returns: 'true on success, or nil + error.',
    category: 'io',
    example: 'file:setvbuf("line")',
  );

  @override
  Future<Object?> call(List<Object?> args) async {
    Logger.debugLazy(() => 'File method: setvbuf', category: 'IO');
    if (args.isEmpty) {
      throw LuaError("got no value");
    }
    final file = args[0];
    if (!isLuaFile(file)) {
      throw LuaError.typeError("file expected");
    }

    // Skip self parameter
    final actualArgs = args.skip(1).toList();
    final mode = actualArgs.isNotEmpty ? _ioString(actualArgs[0]) : 'full';
    final size = actualArgs.length > 1
        ? NumberUtils.toInt(rawLuaSlot(actualArgs[1]))
        : null;

    final result = await extractLuaFile(file)!.setvbuf(mode, size);
    return LuaResults(result);
  }
}

// void defineIOLibrary - removed as part of migration to Library system

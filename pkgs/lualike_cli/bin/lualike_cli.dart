import 'dart:io';
import 'dart:typed_data';

import 'package:lualike/command/lualike_command_runner.dart';
import 'package:lualike_rt/lualike_rt.dart';

/// The normal lualike entrypoint with an opt-in native runtime branch.
Future<void> main(List<String> args) async {
  if (!args.contains('--native-rt')) {
    final runner = LuaLikeCommandRunner();
    try {
      await runner.run(args);
    } catch (error, stackTrace) {
      stderr.writeln(error);
      stderr.writeln(stackTrace);
      exitCode = 1;
    }
    return;
  }
  await _runNative([...args]..remove('--native-rt'));
}

Future<void> _runNative(List<String> args) async {
  final execute = <String>[];
  final rest = <String>[];
  var help = false;
  var version = false;
  for (var i = 0; i < args.length; i++) {
    final arg = args[i];
    if (arg == '-h' || arg == '--help') {
      help = true;
    } else if (arg == '--version') {
      version = true;
    } else if (arg == '-e' || arg == '--execute') {
      if (i + 1 >= args.length) throw FormatException('$arg requires a value');
      execute.add(args[++i]);
    } else if (arg.startsWith('--execute=')) {
      execute.add(arg.substring('--execute='.length));
    } else if (arg.startsWith('-e') && arg.length > 2) {
      execute.add(arg.substring(2));
    } else if (arg.startsWith('-')) {
      throw FormatException('Unsupported --native-rt option: $arg');
    } else {
      rest.add(arg);
    }
  }
  if (help) {
    stdout.writeln('Usage: lualike_cli [--native-rt] [-e CODE] [FILE]');
    stdout.writeln('  --native-rt  Execute with the native lualike_rt runtime');
    stdout.writeln('  -e CODE      Execute source before FILE');
    return;
  }
  if (version) {
    stdout.writeln('lualike_cli 0.1.0');
    return;
  }
  if (rest.length > 1)
    throw const FormatException('Only one script file is supported');
  if (execute.isEmpty && rest.isEmpty) {
    throw const FormatException('Provide -e CODE or a script file');
  }
  final session = NativeLuaSession();
  try {
    for (final source in execute) {
      session.execute(source, discardResult: true);
    }
    if (rest.isNotEmpty) {
      final bytes = Uint8List.fromList(await File(rest.single).readAsBytes());
      final isChunk =
          bytes.length >= 4 &&
          bytes[0] == 0x1b &&
          bytes[1] == 0x4c &&
          bytes[2] == 0x75 &&
          bytes[3] == 0x61;
      if (isChunk) {
        session.executeBytecode(bytes, discardResult: true);
      } else {
        session.executeBytes(bytes, discardResult: true);
      }
    }
  } finally {
    session.close();
  }
}

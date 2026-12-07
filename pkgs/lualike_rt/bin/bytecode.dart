import 'dart:io';
import 'dart:convert';

import 'package:args/args.dart';
import 'package:lualike_rt/lualike_rt.dart';

Future<void> main(List<String> arguments) async {
  final parser = ArgParser()..addFlag('help', abbr: 'h', negatable: false);
  try {
    final options = parser.parse(arguments);
    if (options['help'] as bool) {
      stdout.writeln('Usage: lualike_rt_bytecode CHUNK.luac');
      return;
    }
    if (options.rest.length != 1) {
      throw const FormatException('Provide one serialized Lua bytecode chunk');
    }
    final session = NativeLuaSession();
    try {
      final report = Platform.environment['LUALIKE_BYTECODE_TIMING_FILE'];
      final timer = report == null ? null : (Stopwatch()..start());
      final bytes = await File(options.rest.single).readAsBytes();
      final read = timer?.elapsedMicroseconds;
      timer?.reset();
      try {
        session.executeBytecode(bytes, discardResult: true);
      } finally {
        if (report != null) {
          final execute = timer!.elapsedMicroseconds;
          await File(report).writeAsString(
            jsonEncode({'read chunk': read, 'load + execute': execute}),
          );
        }
      }
    } finally {
      session.close();
    }
  } on FormatException catch (error) {
    stderr.writeln(error.message);
    stderr.writeln(parser.usage);
    exitCode = 64;
  } catch (error) {
    stderr.writeln(error);
    exitCode = 1;
  }
}

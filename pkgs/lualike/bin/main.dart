import 'dart:convert';
import 'dart:io';
import 'package:lualike/src/lua_bytecode/phase_timing.dart';

import 'package:lualike/command/lualike_command_runner.dart';

/// Main entry point for the LuaLike interpreter
Future<void> main(List<String> args) async {
  final runner = LuaLikeCommandRunner();

  final report = Platform.environment['LUALIKE_BYTECODE_TIMING_FILE'];
  final timing = report == null
      ? null
      : BytecodePhaseTiming(
          Platform.environment['LUALIKE_BYTECODE_TIMING_SOURCE'],
        );
  BytecodePhaseTiming.current = timing;
  try {
    await runner.run(args);
  } catch (e, s) {
    print(s);
    // if (runner.debugMode) {
    //   Logger.error('Error: $e');
    //   Logger.error('Stack trace: $stackTrace');
    // }
    exitCode = 1;
  } finally {
    if (timing != null) {
      timing.switchTo(null);
      await File(report!).writeAsString(jsonEncode(timing.totals));
    }
  }
  exit(exitCode);
}

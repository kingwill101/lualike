import 'dart:io';
import 'dart:typed_data';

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
      session.executeBytecode(
        Uint8List.fromList(await File(options.rest.single).readAsBytes()),
        discardResult: true,
      );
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

import 'dart:io';

import 'package:args/args.dart';
import 'package:lualike_rt/lualike_rt.dart';

/// CLI execution adapter for the existing LuaLike suite runner.
Future<void> main(List<String> arguments) async {
  final parser = ArgParser()
    ..addMultiOption('execute', abbr: 'e', splitCommas: false)
    ..addFlag('help', abbr: 'h', negatable: false);
  try {
    final options = parser.parse(arguments);
    if (options['help'] as bool) {
      stdout.writeln('Usage: lualike_rt [-e CODE] [FILE.lua]');
      stdout.writeln(parser.usage);
      return;
    }
    if (options.rest.length > 1) {
      throw const FormatException('Only one script file is supported');
    }
    final snippets = options['execute'] as List<String>;
    if (snippets.isEmpty && options.rest.isEmpty) {
      throw const FormatException('Provide -e CODE or a script file');
    }
    final session = NativeLuaSession();
    try {
      for (final source in snippets) {
        session.execute(source, discardResult: true);
      }
      if (options.rest.isNotEmpty) {
        var source = await File(options.rest.single).readAsBytes();
        // Lua's file loader accepts a BOM and initial interpreter directive.
        if (source.length >= 3 &&
            source[0] == 0xef &&
            source[1] == 0xbb &&
            source[2] == 0xbf) {
          source = source.sublist(3);
        }
        if (source.isNotEmpty && source[0] == 35) {
          final newline = source.indexOf(10);
          source = source.sublist(newline < 0 ? source.length : newline);
        }
        session.executeBytes(source, discardResult: true);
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

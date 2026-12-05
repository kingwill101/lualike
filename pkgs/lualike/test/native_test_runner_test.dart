import 'dart:io';

import 'package:test/test.dart';

import '../tool/test.dart' as runner;

void main() {
  test('byte-oriented Lua output remains reportable', () async {
    final output = await runner.collectProcessOutput(
      Stream<List<int>>.fromIterable([
        [255, 10],
      ]),
    );
    expect(output, ['\ufffd']);
  });

  test('native mode shares the checked-in individual test inventory', () {
    expect(runner.testFiles, contains('api.lua'));
    expect(runner.testFiles, contains('literals.lua'));
    expect(runner.testFiles, isNot(contains('all.lua')));
  });

  test('native-rt is an explicit existing-runner mode', () {
    final options = runner.TestRunner().argParser.parse(['--native-rt']);
    expect(options['native-rt'], isTrue);
    expect(options['all-engines'], isFalse);
  });

  test('native-rt rejects incompatible engine flags before compiling', () {
    expect(
      () => runner.TestRunner().run(['--native-rt', '--ir']),
      throwsArgumentError,
    );
  });

  group('native execution arguments', () {
    late Directory directory;
    late File executable;
    late File script;

    setUp(() async {
      directory = await Directory.systemTemp.createTemp('native-runner-test-');
      executable = File('${directory.path}/echo-args');
      await executable.writeAsString('#!/bin/sh\nprintf "%s\\n" "\$@"\n');
      final chmod = await Process.run('chmod', ['+x', executable.path]);
      expect(chmod.exitCode, 0);
      script = File('${directory.path}/case.lua');
      await script.writeAsString('return 42');
    });

    tearDown(() => directory.delete(recursive: true));

    test('passes source path without calling stub dofile', () async {
      final results = await runner.runTests(
        tests: [script.path],
        lualikeBinaryPath: executable.path,
        nativeRt: true,
        soft: false,
        port: false,
        timeoutSeconds: 5,
      );
      expect(results.single.passed, isTrue);
      expect(results.single.output, [
        '-e',
        '_port = false; _soft = false',
        script.path,
      ]);
    });

    test('inline code uses the same result and timeout machinery', () async {
      final results = await runner.runTests(
        inlineCode: 'assert(2 + 2 == 4)',
        lualikeBinaryPath: executable.path,
        nativeRt: true,
        timeoutSeconds: 5,
      );
      expect(results.single.passed, isTrue);
      expect(results.single.output, [
        '-e',
        '_port = true; _soft = true',
        '-e',
        'assert(2 + 2 == 4)',
      ]);
    });

    test('named suite files resolve to the checked-in copy', () async {
      final results = await runner.runTests(
        tests: ['api.lua'],
        lualikeBinaryPath: executable.path,
        nativeRt: true,
        timeoutSeconds: 5,
      );
      expect(results.single.passed, isTrue);
      expect(
        results.single.output.last,
        File('luascripts/test/api.lua').absolute.path,
      );
    });
  }, skip: Platform.isWindows ? 'POSIX argv fixture' : false);
}

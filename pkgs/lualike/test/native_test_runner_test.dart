import 'dart:io';

import 'package:test/test.dart';

import '../tool/compiler.dart';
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

  test('native-bytecode parses as a separate runner mode', () {
    final options = runner.TestRunner().argParser.parse(['--native-bytecode']);
    expect(options['native-bytecode'], isTrue);
    expect(options['native-rt'], isFalse);
  });

  test('native-bytecode rejects incompatible modes before compiling', () {
    for (final flag in ['--native-rt', '--ir', '--lua-bytecode', '--debug']) {
      expect(
        () => runner.TestRunner().run(['--native-bytecode', flag]),
        throwsArgumentError,
      );
    }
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

    test(
      'compiler caches distinct targets sharing a launcher separately',
      () async {
        final fakeDart = File('${directory.path}/fake-dart');
        await fakeDart.writeAsString(
          '#!/bin/sh\n'
          'mkdir -p "\$4/bundle/bin"\n'
          'printf "%s" "\$6" > "\$4/bundle/bin/main"\n',
        );
        expect((await Process.run('chmod', ['+x', fakeDart.path])).exitCode, 0);
        SmartCompiler compiler(String target) => SmartCompiler(
          projectRoot: directory.path,
          cacheDir: '${directory.path}/cache',
          binaryName: '${directory.path}/launcher',
          sourceDirectories: const [],
          dartPath: fakeDart.path,
          target: target,
        );
        final first = await compiler('source/main.dart').smartCompile();
        final second = await compiler('bytecode/main.dart').smartCompile();
        expect(first.success && second.success, isTrue);
        expect(first.executablePath, isNot(second.executablePath));
        expect(second.recompiled, isTrue);
        expect(
          await File(second.executablePath!).readAsString(),
          'bytecode/main.dart',
        );
        final reused = await compiler('source/main.dart').smartCompile();
        expect(reused.recompiled, isFalse);
        expect(
          await File(reused.executablePath!).readAsString(),
          'source/main.dart',
        );
      },
    );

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

    test('native-bytecode sends serialized chunk file to runtime', () async {
      final captured = File('${directory.path}/captured.luac');
      await executable.writeAsString(
        '#!/bin/sh\ncp "\$1" "${captured.path}"\nprintf "%s\\n" "\$@"\n',
      );
      final results = await runner.runTests(
        inlineCode: 'return 40 + 2',
        lualikeBinaryPath: executable.path,
        nativeBytecode: true,
        timeoutSeconds: 5,
      );
      expect(results.single.passed, isTrue);
      expect(results.single.output.single, endsWith('.luac'));
      expect(await File(results.single.output.single).exists(), isFalse);
      expect((await captured.readAsBytes()).sublist(0, 5), [
        0x1b,
        0x4c,
        0x75,
        0x61,
        0x55,
      ]);
    });

    test('native-bytecode reports compile failure and continues', () async {
      await script.writeAsString('local = ');
      final valid = File('${directory.path}/valid.lua');
      await valid.writeAsString('return 42');
      final results = await runner.runTests(
        tests: [script.path, valid.path],
        lualikeBinaryPath: executable.path,
        nativeBytecode: true,
        timeoutSeconds: 5,
      );
      expect(results, hasLength(2));
      expect(results.first.passed, isFalse);
      expect(results.first.errors, isNotEmpty);
      expect(results.last.passed, isTrue);
    });

    test('native-bytecode removes chunks when process start fails', () async {
      final results = await runner.runTests(
        inlineCode: 'return 42',
        lualikeBinaryPath: '${directory.path}/missing',
        nativeBytecode: true,
        timeoutSeconds: 5,
      );
      expect(results.single.passed, isFalse);
      final chunkPath = RegExp(
        r'(/[^\s]+/chunk\.luac)',
      ).firstMatch(results.single.errors.join('\n'))!.group(1)!;
      expect(await File(chunkPath).exists(), isFalse);
      expect(await File(chunkPath).parent.exists(), isFalse);
    });

    test('native-bytecode removes chunks after timeout', () async {
      await executable.writeAsString(
        '#!/bin/sh\nprintf "%s\\n" "\$1"\nexec sleep 30\n',
      );
      final results = await runner.runTests(
        inlineCode: 'return 42',
        lualikeBinaryPath: executable.path,
        nativeBytecode: true,
        timeoutSeconds: 1,
      );
      expect(results.single.timedOut, isTrue);
      final chunk = File(results.single.output.single);
      expect(await chunk.exists(), isFalse);
      expect(await chunk.parent.exists(), isFalse);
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

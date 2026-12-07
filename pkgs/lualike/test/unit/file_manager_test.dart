import 'dart:convert';
import 'dart:io';

import 'package:lualike/lualike.dart';
import 'package:test/test.dart';

void main() {
  test(
    'virtual paths normalize and expose either text or UTF-8 bytes',
    () async {
      final files = FileManager()
        ..registerVirtualFile('modules/greeting.lua', '雪é');
      expect(files.virtualFile('modules/./greeting.lua'), '雪é');
      expect(files.virtualFile('missing.lua'), isNull);
      expect(await files.loadSource('modules/greeting'), '雪é');
      final raw = await files.loadSource(
        'modules/greeting',
        preserveRawBytes: true,
      );
      expect(latin1.encode(raw!), utf8.encode('雪é'));
    },
  );

  test('raw physical file loading preserves non-UTF-8 bytes', () async {
    final dir = await Directory.systemTemp.createTemp('lualike-file-test');
    addTearDown(() => dir.delete(recursive: true));
    final file = File('${dir.path}/chunk.luac');
    await file.writeAsBytes([0, 255, 128]);
    final raw = await FileManager().loadSource(
      file.path,
      preserveRawBytes: true,
    );
    expect(latin1.encode(raw!), [0, 255, 128]);
  });
}

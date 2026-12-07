@TestOn('vm')
library;

import 'dart:io';

import 'package:lualike/lualike.dart';
import 'package:test/test.dart';

class _Bytes implements Stdin {
  _Bytes(List<int> bytes) : _iterator = bytes.iterator;

  final Iterator<int> _iterator;

  @override
  int readByteSync() => _iterator.moveNext() ? _iterator.current : -1;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  test('stdin probes preserve binary bytes, short reads and EOF', () async {
    final input = _Bytes([255, 0, 13, 10, 65]);
    await IOOverrides.runZoned(() async {
      final device = StdinDevice();
      expect(await device.isEOF(), isFalse);
      expect((await device.read('0')).value, '');
      expect(((await device.read('2')).value as LuaString).bytes, [255, 0]);
      expect((await device.read('*L')).value, '\r\n');
      expect(((await device.read('4096')).value as LuaString).bytes, [65]);
      expect((await device.read('0')).value, isNull);
      expect((await device.read('2')).value, isNull);
      expect((await device.read('a')).value, '');
    }, stdin: () => input);
  });
}

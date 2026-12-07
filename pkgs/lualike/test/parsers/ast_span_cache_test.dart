import 'package:lualike/src/ast.dart';
import 'package:source_span/source_span.dart';
import 'package:test/test.dart';

void main() {
  test('line and interpreter caches follow span replacement and removal', () {
    final node = Identifier('value');
    final source = SourceFile.fromString('first\nsecond\nthird');
    expect(node.cachedStartLine, -1);
    expect(node.cachedEndLine, -1);

    node.setSpan(source.span(0, 6));
    expect(node.cachedStartLine, 0);
    expect(node.cachedEndLine, 1);
    node.cachedDebugHookLine = 1;
    node.cachedTraceLine = 2;

    node.span = source.span(6, 13);
    expect(node.cachedDebugHookLine, -2);
    expect(node.cachedTraceLine, -2);
    expect(node.cachedEndLine, 2);
    expect(node.cachedStartLine, 1);

    node.span = null;
    expect(node.cachedStartLine, -1);
    expect(node.cachedEndLine, -1);
  });
}

import 'dart:typed_data';

import 'package:lualike/lualike.dart';
import 'package:lualike_rt/lualike_rt.dart';
import 'package:test/test.dart';

Uint8List _compile(String source) => Uint8List.fromList(
  CompilePipeline(config: CompilePipelineConfig.luaBytecodeOptimized())
      .compileSource(source)
      .serializedBytes,
);

void main() {
  test('yieldability and close expose actual native thread state', () {
    final session = NativeLuaSession();
    addTearDown(session.close);
    for (final source in [
      'local main=coroutine.running(); return not coroutine.isyieldable() and not coroutine.isyieldable(main)',
      'local co=coroutine.create(function() local me=coroutine.running(); return coroutine.isyieldable() and coroutine.isyieldable(me) end); local ok,v=coroutine.resume(co); return ok and v',
      'local co=coroutine.create(function() coroutine.yield(1) end); assert(coroutine.resume(co)); local ok=coroutine.close(co); return ok and coroutine.status(co)=="dead" and coroutine.close(co)',
      'local co=coroutine.create(function() coroutine.yield(1) end); assert(coroutine.resume(co)); local ok,e=pcall(coroutine.close,coroutine.running()); return not ok and type(e)=="string"',
      'local co=coroutine.create(function() coroutine.yield(1) end); assert(coroutine.resume(co)); local closed=false; local mt={__close=function() closed=true end}; local original=co; local ok=coroutine.close(co); return ok and closed==false and coroutine.status(original)=="dead"',
    ]) {
      expect(session.executeBytecode(_compile(source)), isTrue, reason: source);
    }
  });
}

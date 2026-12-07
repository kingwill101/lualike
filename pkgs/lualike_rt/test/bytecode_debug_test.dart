import 'dart:typed_data';

import 'package:lualike/lualike.dart';
import 'package:lualike_rt/lualike_rt.dart';
import 'package:test/test.dart';

void main() {
  Uint8List compile(String source) => Uint8List.fromList(
    CompilePipeline(config: CompilePipelineConfig.luaBytecodeOptimized())
        .compileSource(source)
        .serializedBytes,
  );

  test('native debug names come from active call sites', () {
    final session = NativeLuaSession();
    addTearDown(session.close);
    for (final source in [
      'function F() return debug.getinfo(1,"n").name end; local name=F(); return name=="F"',
      'function F() return debug.getinfo(1,"n").name end; alias=F; local name=alias(); return name=="alias"',
      'local t={}; function t.method(self) return debug.getinfo(1,"n").name end; local name=t:method(); return name=="method"',
      'return debug.getinfo(-1,"n")==nil and debug.getinfo(999,"n")==nil',
      'local info=debug.getinfo(print,"n"); return info.name==nil and info.namewhat==""',
      'return require("debug")==debug',
      'return assert(load("probe=function() local n=debug.getinfo(1,\'n\'); return n.name end; local n=probe(); return n"))()=="probe"',
      'return assert(load("local f=function() local n=debug.getinfo(1,\'n\'); return n.name end; local n=f(); return n"))()=="f"',
      'return assert(load("local n=debug.getinfo(0,\'n\'); return n.name"))()=="getinfo"',
      'local info=debug.getinfo(1,"S"); return info.what=="Lua" and type(info.linedefined)=="number"',
      'local ok,e=pcall(debug.getinfo,1,"?"); return not ok and e=="UnsupportedDebugOptions"',
    ]) {
      expect(session.executeBytecode(compile(source)), isTrue, reason: source);
    }
  });
}

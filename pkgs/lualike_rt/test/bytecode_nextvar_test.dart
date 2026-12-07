import 'dart:io';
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
  test('nextvar fixture completes through the native session ABI', () {
    final session = NativeLuaSession();
    addTearDown(session.close);
    session.executeBytecode(compile('_soft=true; _port=true'));
    expect(
      session.executeBytecode(
        File('test/fixtures/checked_in_nextvar.luac').readAsBytesSync(),
      ),
      isNull,
    );
  });
  test('table traversal preserves values and package registry identity', () {
    final session = NativeLuaSession();
    addTearDown(session.close);
    for (final source in [
      'return package.loaded.package==package and package.loaded._G==_G and require("package")==package',
      'local s=string.rep("x",300); local t=table.pack(s); local p=string.format("%p",s); local k,v=next(t); for _,value in ipairs(t) do assert(string.format("%p",value)==p) end; return string.format("%p",rawget(t,1))==p',
      'local s=string.rep("x",300); local t=table.create(0); t[s]=s; local k,v=next(t); return string.format("%p",k)==string.format("%p",s) and string.format("%p",v)==string.format("%p",s)',
      'local t=table.create(0); for i=0,62 do t[1<<i]=true end; return #t<=63 and t[#t] and not t[#t+1]',
    ]) {
      expect(session.executeBytecode(compile(source)), isTrue, reason: source);
    }
  });
}

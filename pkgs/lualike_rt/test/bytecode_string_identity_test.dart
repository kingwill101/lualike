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

  test('string identity follows interning and construction rules', () {
    final session = NativeLuaSession();
    addTearDown(session.close);
    for (final source in [
      'return string.format("%p",string.rep("a",10))==string.format("%p",string.rep("aa",5))',
      'local a=string.rep("a",300); local b=string.rep("a",300); return a==b and string.format("%p",a)~=string.format("%p",b)',
      'local s=string.rep("a",300); local p=string.format("%p",s); local t=table.pack(s); collectgarbage(); return p==string.format("%p",t[1]) and p==string.format("%p",table.remove(t))',
      'local s=string.rep("a",300); return string.format("%p",s)==string.format("%p",(string.gsub(s,"b","c")))',
      'local ok,e=pcall(assert(load("local x=0;return 1//x","=z"))); return not ok and string.format("%p",e)==string.format("%p","z:1: attempt to divide by zero")',
    ]) {
      expect(session.executeBytecode(compile(source)), isTrue, reason: source);
    }
  });

  test('stored and captured strings retain identity across executions', () {
    final session = NativeLuaSession();
    addTearDown(session.close);
    session.executeBytecode(
      compile('''
      saved=string.rep("x",300)
      identity=string.format("%p",saved)
      local captured=saved
      getSaved=function() return captured end
      local source='return "'..string.rep("y",300)..'"'
      literal=assert(load(source))
      literalIdentity=string.format("%p",literal())
    '''),
    );
    expect(
      session.executeBytecode(
        compile('''
        collectgarbage()
        return identity==string.format("%p",saved)
          and identity==string.format("%p",getSaved())
          and literalIdentity==string.format("%p",literal())
      '''),
      ),
      isTrue,
    );
  });

  test('strings fixture completes through the native session ABI', () {
    final session = NativeLuaSession();
    addTearDown(session.close);
    session.executeBytecode(compile('_soft=true; _port=true'));
    expect(
      session.executeBytecode(
        File('test/fixtures/checked_in_strings.luac').readAsBytesSync(),
      ),
      isNull,
    );
  });

  test('formatting preserves binary strings and numeric coercion', () {
    final session = NativeLuaSession();
    addTearDown(session.close);
    for (final source in [
      'local s=string.char(0,1,255); return string.format("%s",s)==s and not pcall(string.format,"%3s",s)',
      'return string.format("%d %x %.1f","12","16","2.5")=="12 10 2.5"',
      'return string.byte(string.format("%c",256))==0 and string.byte(string.format("%c",-1))==255',
      'local t=setmetatable(table.create(0),{__name="named"}); return string.format("%.7s",t)=="named: "',
    ]) {
      expect(session.executeBytecode(compile(source)), isTrue, reason: source);
    }
  });
}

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

  test('collection preserves parent frames across native callbacks', () {
    final session = NativeLuaSession();
    addTearDown(session.close);
    for (final source in [
      'local parent={value=42}; local weak=setmetatable({parent},{__mode="v"}); '
          'local s=string.gsub("abc",".",function(c) collectgarbage(); return c end); '
          'return s=="abc" and weak[1]==parent and parent.value==42',
      // Runtime initialization avoids a separate Dart constant-folding issue.
      'local parent={}; parent.value=42; local s=string.gsub("a",".",function(c) '
          'return string.gsub(c,".",function(d) collectgarbage("collect"); return d end) end); '
          'return s=="a" and parent.value==42',
    ]) {
      expect(session.executeBytecode(compile(source)), isTrue, reason: source);
    }
  });

  test('closed captures remain rooted across session executions', () {
    final session = NativeLuaSession();
    addTearDown(session.close);
    session.executeBytecode(
      compile(
        'local t={value=42}; saved=function() return t.value end; '
        'weak=setmetatable({t},{__mode="v"})',
      ),
    );
    expect(
      session.executeBytecode(
        compile('collectgarbage(); return weak[1]~=nil and saved()==42'),
      ),
      isTrue,
    );
    expect(
      session.executeBytecode(
        compile('saved=nil; collectgarbage(); return weak[1]==nil'),
      ),
      isTrue,
    );
  });

  test('next accepts removed keys and collection modes are explicit', () {
    final session = NativeLuaSession();
    addTearDown(session.close);
    for (final source in [
      'local t={a=1,b=2,c=3}; local n=0; for k in pairs(t) do t[k]=nil; n=n+1 end; return n==3 and next(t)==nil',
      'local t={10,20,30}; local k=next(t); local expected=next(t,k); t[k]=nil; return next(t,k)==expected',
      'return collectgarbage()==0 and collectgarbage("collect")==0 and type(collectgarbage("count"))=="number"',
      'local ok,e=pcall(setmetatable,{}, {__gc=function() end}); return not ok and e=="UnsupportedFinalizers"',
    ]) {
      expect(session.executeBytecode(compile(source)), isTrue, reason: source);
    }
  });

  test('upvalue identities are opaque and joins share actual cells', () {
    final session = NativeLuaSession();
    addTearDown(session.close);
    expect(
      session.executeBytecode(
        compile('''
        local x,y=3,5
        local function f(v) if v then x=v end; return x end
        local function g(v) if v then y=v end; return y end
        local id=debug.upvalueid(f,1)
        assert(type(id)=="userdata" and id==debug.upvalueid(f,"1"))
        assert(id~=debug.upvalueid(g,1))
        local ids={[id]=42}
        assert(ids[debug.upvalueid(f,1)]==42)
        assert(string.format("%p",id)~="(null)")
        assert(debug.upvalueid(f,0)==nil and debug.upvalueid(f,99)==nil)
        assert(debug.upvalueid(print,1)==nil)
        assert(select("#",debug.setupvalue(print,1,6))==0)
        assert(select("#",debug.setupvalue(f,2,6))==0)
        local stripped=assert(load(string.dump(f,true)))
        assert(debug.setupvalue(stripped,1,42)=="(no name)" and stripped()==42)
        assert(not pcall(debug.upvalueid,print,"not a number"))
        assert(not pcall(debug.upvalueid,f,1.5))
        assert(not pcall(debug.upvaluejoin,f,0,g,1))
        assert(not pcall(debug.upvaluejoin,f,1,print,1))
        assert(select("#",debug.upvaluejoin(f,1,g,1))==0)
        assert(f()==5 and debug.upvalueid(f,1)==debug.upvalueid(g,1))
        f(9)
        collectgarbage()
        return g()==9
      '''),
      ),
      isTrue,
    );
  });

  test('pinned closure fixture completes through the native session ABI', () {
    final session = NativeLuaSession();
    addTearDown(session.close);
    expect(
      session.executeBytecode(
        File('test/fixtures/checked_in_closure.luac').readAsBytesSync(),
      ),
      isNull,
    );
  });
}

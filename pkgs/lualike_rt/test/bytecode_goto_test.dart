import 'dart:io';
import 'dart:typed_data';

import 'package:lualike/lualike.dart';
import 'package:lualike_rt/lualike_rt.dart';
import 'package:test/test.dart';

Uint8List compile(String source) => Uint8List.fromList(
  CompilePipeline(config: CompilePipelineConfig.luaBytecodeOptimized())
      .compileSource(source)
      .serializedBytes,
);

void main() {
  test('native load resolves labels and lexical global declarations', () {
    for (final source in [
      'local n=0; ::again:: n=n+1; if n<4 then goto again end; return n==4',
      'do goto done; local x=error(); ::done:: end; return true',
      'local x=1; do global x; x=2 end; return x==1 and _ENV.x==2',
      'do global none end; unlisted=3; return unlisted==3',
      'local f=function() global none; return 1 end; unlisted=4; return unlisted==4',
      'global a,b,c=10; return a==10 and b==nil and c==nil',
      'global a,b,c=(function() return 1,2,3,4 end)(); return a==1 and b==2 and c==3',
      'local a,b=10,20; local a,b=b,a; return a==20 and b==10',
      'global = 3; return global==3',
      'local global=4; return (function(global) return global end)(global)==4',
      'local x=1; global<const> *; x=2; return x==2',
      'global _ENV; local x=1; return x==1',
      'return (function(p) local x=1; goto done; ::done:: return p+x end)(41)==42',
      'local x=0; repeat global x; x=1 until x==1; return x==0 and _ENV.x==1',
      'local t={}; local _ENV=t; global _ENV=4; return t._ENV==4',
      'local t={}; local _ENV=t; global _ENV,a=4,5; return t._ENV==4 and t.a==5',
      'local old,rg=_ENV,rawget; setmetatable(old,{__index=function() _ENV={} end}); global a=3; return (rg(old,"a") or 0)*10+(a or 0)==3',
      'flag=1; local x <close> = setmetatable({}, {__close=function() flag=2 end}); local f=function() return flag==1 end; return f()',
    ]) {
      final session = NativeLuaSession();
      try {
        expect(
          session.executeBytecode(
            compile('return assert(load([=[$source]=]))()'),
          ),
          isTrue,
          reason: source,
        );
      } finally {
        session.close();
      }
    }
  });

  test(
    'native diagnostics reject scope entry and undeclared or const writes',
    () {
      final session = NativeLuaSession();
      addTearDown(session.close);
      for (final pair in [
        ["goto done; local x=1; ::done:: return x", "scope of 'x'"],
        ["goto done; global *; ::done:: return 1", "scope of '*'"],
        ["repeat goto done; local x=1; ::done:: until x>0", "scope of 'x'"],
        ["goto done; do ::done:: end", "label 'done'"],
        ["::same:: do ::same:: end", "label 'same'"],
        ["global none; return x", "variable 'x'"],
        ["global none; local function f() x=1 end", "variable 'x'"],
        ["global _ENV,a; a=10", "variable 'a'"],
        ["global <close> *", "cannot be"],
        ["global x<close>", "cannot be"],
        ["global<const> *; x=1", "const variable 'x'"],
        [
          "local x<close>,y<close> = false,false; return 3",
          "multiple to-be-closed",
        ],
      ]) {
        expect(
          session.executeBytecode(
            compile('''
          local f,e=load([=[${pair[0]}]=])
          return f==nil and string.find(e,[=[${pair[1]}]=],1,true)~=nil
        '''),
          ),
          isTrue,
          reason: pair[0],
        );
      }
    },
  );

  test(
    'native goto closes only exited scopes and evaluates extra initializers',
    () {
      final session = NativeLuaSession();
      addTearDown(session.close);
      session.executeBytecode(
        compile('''
      closed=0
      make=function()
        return setmetatable(table.create(0),{__close=function() closed=closed+1 end})
      end
      ticks=0
      tick=function() ticks=ticks+1; return 2 end
    '''),
      );
      for (final source in [
        'do local x <close> = make(); goto done end; ::done:: return closed==1',
        'do local x <close> = make(); goto label; ::label:: assert(closed==1) end; return closed==2',
        'local n=0; ::again:: do local x <close> = make(); n=n+1; if n<3 then goto again end end; return closed==5',
        'global a=1,tick(); return a==1', // tick is used before declaration policy takes effect.
      ]) {
        expect(
          session.executeBytecode(
            compile('return assert(load([=[$source]=]))()'),
          ),
          isTrue,
          reason: source,
        );
      }
      expect(session.executeBytecode(compile('return ticks==1')), isTrue);
    },
  );

  test('goto fixture completes through the native session ABI', () {
    final session = NativeLuaSession();
    addTearDown(session.close);
    session.executeBytecode(compile('_soft=true; _port=true'));
    expect(
      session.executeBytecode(
        File('test/fixtures/checked_in_goto.luac').readAsBytesSync(),
      ),
      isNull,
    );
  });
  test('close receives the error argument only during unwinding', () {
    final session = NativeLuaSession();
    addTearDown(session.close);
    expect(
      session.executeBytecode(
        compile('''
        local body=assert(load([[
          local value <close> = setmetatable({}, {__close=function(...)
            closeCount=select("#",...)
            if closeCount==2 then closeCaller=debug.getinfo(2) end
          end})
          if ... then error(12) end
        ]]))
        body(false)
        assert(closeCount==1)
        local ok,e=pcall(body,true)
        return not ok and e==12 and closeCount==2 and closeCaller.what=="C" and closeCaller.name=="pcall"
      '''),
      ),
      isTrue,
    );
  });

  test('returned calls finish before closing locals, including on error', () {
    final session = NativeLuaSession();
    addTearDown(session.close);
    expect(
      session.executeBytecode(
        compile('''
      reason=false
      f=assert(load('error("raised")',"=closer"))
      local body=assert(load([[
        local x <close> = setmetatable({}, {__close=function(_,e) reason=e end})
        return f()
      ]]))
      local ok,e=pcall(body)
      return not ok and e=="closer:1: raised" and reason==e
    '''),
      ),
      isTrue,
    );
  });
}

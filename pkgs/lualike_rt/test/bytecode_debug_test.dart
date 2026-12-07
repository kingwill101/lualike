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

  test('nested message handler errors recover or report stack exhaustion', () {
    final session = NativeLuaSession();
    addTearDown(session.close);
    expect(
      session.executeBytecode(
        compile('''
      local function handler(n)
        if type(n)~="number" then return n end
        if n==0 then return "done" end
        error(n-1)
      end
      local ok,a=xpcall(error,handler,170)
      local ok2,b=xpcall(error,handler,300)
      return not ok and not ok2 and a=="done" and b=="C stack overflow"
    '''),
      ),
      isTrue,
    );
  });

  test('source locations survive assert and closing callback errors', () {
    final session = NativeLuaSession();
    addTearDown(session.close);
    expect(
      session.executeBytecode(
        compile('''
        local f=assert(load("assert(false)", "@failed.lua"))
        local ok,msg=pcall(f)
        assert(not ok and msg=="failed.lua:1: assertion failed!",msg)
        local close=assert(load([[local t <close> = setmetatable({},
          {__close=function() error("close failed") end})]], "@close.lua"))
        ok,msg=xpcall(close,debug.traceback)
        assert(not ok,msg)
        assert(string.find(msg,"in metamethod 'close'",1,true),msg)
        return true
      '''),
      ),
      isTrue,
    );
  });

  test('failed coroutine keeps its traceback and closes on request', () {
    final session = NativeLuaSession();
    addTearDown(session.close);
    final source = '''
      closed=false
      local body=assert(load([[
        local resource <close> = setmetatable({}, {__close=function(_, reason)
          closed=reason
        end})
        error(73)
      ]],"=failed_worker"))
      local co=coroutine.create(body)
      local ok,reason=coroutine.resume(co)
      assert(not ok and reason==73 and closed==false)
      collectgarbage()
      local trace=debug.traceback(co)
      assert(trace:find("failed_worker",1,true) and trace:find("'error'",1,true))
      ok,reason=coroutine.close(co)
      return not ok and reason==73 and closed==73 and coroutine.close(co)
    ''';
    expect(session.executeBytecode(compile(source)), isTrue);
  });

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
      'local f=assert(load(string.dump(function() return 2 end,true))); local line=true; debug.sethook(function(_,n) line=n end,"l"); local a=f(); debug.sethook(); return line==nil and a==2',
      'local t=setmetatable({}, {__add=function() local i=debug.getinfo(1,"n"); return i.namewhat.." "..i.name end}); return t+1=="metamethod add"',
      'local co=coroutine.create(function(x) coroutine.yield(); return x end); coroutine.resume(co,41); local n,v=debug.getlocal(co,1,1); local info=debug.getinfo(co,1,"fl"); return n=="x" and v==41 and type(info.func)=="function" and debug.getinfo(co,2)==nil',
      'return assert(load("probe=function() local n=debug.getinfo(1,\'n\'); return n.name end; local n=probe(); return n"))()=="probe"',
      'return assert(load("local f=function() local n=debug.getinfo(1,\'n\'); return n.name end; local n=f(); return n"))()=="f"',
      'return assert(load("local n=debug.getinfo(0,\'n\'); return n.name"))()=="getinfo"',
      'local info=debug.getinfo(1,"S"); return info.what=="main" and info.linedefined==0',
      'local ok,e=pcall(debug.getinfo,1,"?"); return not ok and e=="UnsupportedDebugOptions"',
    ]) {
      expect(session.executeBytecode(compile(source)), isTrue, reason: source);
    }
  });
}

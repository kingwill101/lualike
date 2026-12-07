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

  test(
    'native threads own execution identity and complete with all results',
    () {
      final session = NativeLuaSession();
      addTearDown(session.close);
      for (final source in [
        'local me,main=coroutine.running(); return main and type(me)=="thread" and coroutine.status(me)=="running" and string.format("%p",me)~="(null)"',
        'local co=coroutine.create(function(a,b) local me,main=coroutine.running(); assert(not main and coroutine.status(me)=="running"); return a,nil,b end); assert(coroutine.status(co)=="suspended"); local r=table.pack(coroutine.resume(co,7,9)); return r.n==4 and r[1] and r[2]==7 and r[3]==nil and r[4]==9 and coroutine.status(co)=="dead" and not coroutine.resume(co)',
        'local wrapped=coroutine.wrap(function(...) return ... end); local r=table.pack(wrapped(1,nil,3)); return r.n==3 and r[1]==1 and r[2]==nil and r[3]==3 and not pcall(wrapped)',
        'local f=string.gmatch("1 2 3","%d+"); assert(f()=="1"); return coroutine.wrap(f)()=="2" and f()=="3"',
        'local co=coroutine.create(type); local ok,v=coroutine.resume(co,42); return ok and v=="number"',
        'local marker=table.create(0); local co=coroutine.create(function() error(marker) end); local ok,e=coroutine.resume(co); return not ok and e==marker and coroutine.status(co)=="dead"',
        'local co=coroutine.create(function() return coroutine.yield(42) end); local ok,v=coroutine.resume(co); assert(ok and v==42 and coroutine.status(co)=="suspended"); local r=table.pack(coroutine.resume(co,7,nil,9)); return r.n==4 and r[1] and r[2]==7 and r[3]==nil and r[4]==9 and coroutine.status(co)=="dead"',
      ]) {
        expect(
          session.executeBytecode(compile(source)),
          isTrue,
          reason: source,
        );
      }
    },
  );

  test('nested native threads retain their resumer and captured values', () {
    final session = NativeLuaSession();
    addTearDown(session.close);
    expect(
      session.executeBytecode(
        compile('''
        local outer=coroutine.create(function()
          local parent=coroutine.running()
          local held=table.create(0)
          held.answer=42
          local child=coroutine.create(function()
            collectgarbage()
            assert(coroutine.status(parent)=="normal")
            return held.answer
          end)
          local ok,value=coroutine.resume(child)
          assert(coroutine.status(parent)=="running")
          return ok,value
        end)
        local ok,inner,value=coroutine.resume(outer)
        return ok and inner and value==42
      '''),
      ),
      isTrue,
    );
  });

  test(
    'yield preserves frames, protected calls and resumed argument windows',
    () {
      final session = NativeLuaSession();
      addTearDown(session.close);
      for (final source in [
        'local co=coroutine.wrap(function() local x=coroutine.yield(1,nil,3); return x+1 end); local r=table.pack(co()); assert(r.n==3 and r[1]==1 and r[3]==3); collectgarbage(); return co(41)==42',
        'local co=coroutine.wrap(function() return pcall(coroutine.yield,"pause") end); assert(co()=="pause"); local ok,x,y=co(7,9); return ok and x==7 and y==9',
        'local co=coroutine.wrap(function() return string.gsub("x","x",function() coroutine.yield() end) end); local ok,e=pcall(co); return not ok and string.find(e,"native%-call boundary")~=nil',
        'local t=setmetatable({10,20,30},{__pairs=function(t) local inc=coroutine.yield("ready"); return function(t,i) if i>1 then return i-inc,t[i-inc] end end,t,4 end}); local co=coroutine.wrap(function() local sum=0; for _,v in pairs(t) do sum=sum+v end; return sum end); return co()=="ready" and co(1)==60',
      ]) {
        expect(
          session.executeBytecode(compile(source)),
          isTrue,
          reason: source,
        );
      }
    },
  );

  test('an escaping open capture keeps its suspended thread alive', () {
    final session = NativeLuaSession();
    addTearDown(session.close);
    session.executeBytecode(
      compile('''
      weakOwner=setmetatable(table.create(0),{__mode="v"})
      local co=coroutine.create(function()
        local state=table.create(0)
        state.answer=42
        getSuspended=function() return state.answer end
        coroutine.yield()
        state.answer=43
      end)
      weakOwner[1]=co
      assert(coroutine.resume(co))
    '''),
    );
    expect(
      session.executeBytecode(
        compile('''
      collectgarbage()
      assert(weakOwner[1]~=nil and getSuspended()==42)
      assert(coroutine.resume(weakOwner[1]))
      return getSuspended()==43
    '''),
      ),
      isTrue,
    );
  });

  test(
    'fresh threads survive across executions and unreachable threads collect',
    () {
      final session = NativeLuaSession();
      addTearDown(session.close);
      session.executeBytecode(
        compile('''
      local value=string.rep("x",300)
      pending=coroutine.create(function() return value end)
      weakThreads=setmetatable(table.create(0),{__mode="v"})
      weakThreads[1]=coroutine.create(function() end)
    '''),
      );
      expect(
        session.executeBytecode(
          compile('''
        collectgarbage()
        assert(weakThreads[1]==nil)
        local ok,value=coroutine.resume(pending)
        return ok and #value==300 and coroutine.status(pending)=="dead"
      '''),
        ),
        isTrue,
      );
    },
  );
}

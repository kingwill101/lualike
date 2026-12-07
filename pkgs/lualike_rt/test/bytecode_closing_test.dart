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
    'closing values unwind in reverse order and preserve replacement errors',
    () {
      final session = NativeLuaSession();
      addTearDown(session.close);
      expect(
        session.executeBytecode(
          compile('''
      local order=""
      local original=table.create(0)
      local replacement=table.create(0)
      local mt={__close=function(value,reason)
        order=order..value.id
        collectgarbage()
        if value.id==2 then assert(reason==original); error(replacement) end
        assert(reason==replacement)
      end}
      local function make(id)
        local t=table.create(0)
        t.id=id
        return setmetatable(t,mt)
      end
      local ok,e=pcall(function()
        local a <close> = make(1)
        local b <close> = make(2)
        error(original)
      end)
      return not ok and e==replacement and order=="21"
    '''),
        ),
        isTrue,
      );
    },
  );
  test(
    'normal close preserves returned values and survives coroutine suspension',
    () {
      final session = NativeLuaSession();
      addTearDown(session.close);
      for (final source in [
        'local closed=false; local f=function() local t <close> = setmetatable(table.create(0),{__close=function(_,e) assert(e==nil); collectgarbage(); closed=true end}); return t,nil,7 end; local t,n,v=f(); return closed and type(t)=="table" and n==nil and v==7',
        'local closed=false; local co=coroutine.wrap(function() local t <close> = setmetatable(table.create(0),{__close=function() closed=true end}); coroutine.yield(1); return 2 end); assert(co()==1 and not closed); return co()==2 and closed',
        'local ok,e=pcall(function() local t <close> = true end); return not ok and string.find(e,"non%-closable")~=nil',
      ]) {
        expect(
          session.executeBytecode(compile(source)),
          isTrue,
          reason: source,
        );
      }
    },
  );
  test('a coroutine can yield while closing after a protected error', () {
    final session = NativeLuaSession();
    addTearDown(session.close);
    expect(
      session.executeBytecode(
        compile('''
      local co=coroutine.wrap(assert(load([[
        return pcall(function()
          local a <close> = setmetatable({}, {__close=function(_,err)
            assert(debug.getinfo(2).what=="C")
            coroutine.yield(err)
            error(43)
          end})
          error(42)
        end)
      ]])))
      assert(co()==42)
      local ok,msg=co()
      return not ok and msg==43
    '''),
      ),
      isTrue,
    );
  });

  test('nested close callbacks report the native reentry limit', () {
    final session = NativeLuaSession();
    addTearDown(session.close);
    expect(
      session.executeBytecode(
        compile('''
      return assert(load([[
      local prev=nil
      for i=1,40 do
        local nextThread=prev
        prev=coroutine.create(function()
          local resource <close> = setmetatable({}, {__close=function()
            if nextThread then assert(coroutine.close(nextThread)) end
          end})
          coroutine.yield()
        end)
        assert(coroutine.resume(prev))
      end
      local ok,msg=coroutine.close(prev)
      assert(not ok,msg or "close returned success")
      assert(string.find(msg,"C stack overflow",1,true),msg)
      return true
      ]]))()
    '''),
      ),
      isTrue,
    );
  });

  test('failed resume-result delivery still unwinds closing values', () {
    final session = NativeLuaSession();
    addTearDown(session.close);
    expect(
      session.executeBytecode(
        compile('''
      local closed=false
      local co=coroutine.create(function(a,b,c,d,e)
        local t <close> = setmetatable(table.create(0),{__close=function()
          closed=true
        end})
        local values=table.pack(coroutine.yield())
        return a+b+c+d+e+values.n
      end)
      assert(coroutine.resume(co,1,2,3,4,5))
      local ok,message=coroutine.resume(co,table.unpack({},1,16380))
      return not ok and message=="ResultLimitExceeded" and closed
    '''),
      ),
      isTrue,
    );
  });
}

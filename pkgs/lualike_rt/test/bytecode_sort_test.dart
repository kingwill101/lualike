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

  test('sort handles order functions empty ranges and return arity', () {
    final session = NativeLuaSession();
    addTearDown(session.close);
    for (final source in [
      'local t={5,1,4,1,3,2}; assert(select("#",table.sort(t))==0); return table.concat(t,",")=="1,1,2,3,4,5"',
      'local t={1,5,3,2,4}; table.sort(t,function(a,b) collectgarbage(); return a>b end); return table.concat(t,",")=="5,4,3,2,1"',
      'local t={false,false,false}; table.sort(t,function() return nil end); return #t==3 and t[1]==false',
      'local t=setmetatable({}, {__len=function() return -1 end}); table.sort(t,error); return true',
      'local ok,e=pcall(table.sort,{1,2,3,4},function() return true end); return not ok and string.find(e,"invalid order function",1,true)~=nil',
      'local ok,e=pcall(table.sort,{1,2,3,4},function(a,b) return (a==2 and b==3) or (a==3 and b==2) end); return not ok and string.find(e,"invalid order function",1,true)~=nil',
      'table.sort({},false); table.sort({1},false); return true',
      'local backing={2,1}; local t=setmetatable({}, {__len=function() return 2 end,__index=function(_,k) local v=backing[k]; backing[k]=nil; return v end,__newindex=backing}); table.sort(t); return backing[1]==1 and backing[2]==2',
      'local reads=0; local backing={}; local t=setmetatable({}, {__len=function() return 2 end,__index=function(_,k) collectgarbage(); reads=reads+1; return {n=3-k} end,__newindex=function(_,k,v) collectgarbage(); backing[k]=v end}); table.sort(t,function(a,b) return a.n<b.n end); return reads==2 and backing[1].n==1 and backing[2].n==2',
      'local marker={}; local ok,e=pcall(table.sort,{2,1},function() error(marker) end); return not ok and e==marker',
      'local mt={__lt=function(a,b) collectgarbage(); return a.n<b.n end}; local t={setmetatable({n=3},mt),setmetatable({n=1},mt),setmetatable({n=2},mt)}; table.sort(t); return t[1].n==1 and t[3].n==3',
      'local backing={3,1,2}; local t=setmetatable({}, {__len=function() return 3 end,__index=function(_,k) collectgarbage(); return backing[k] end,__newindex=function(_,k,v) collectgarbage(); backing[k]=v end}); table.sort(t); return table.concat(backing,",")=="1,2,3"',
    ]) {
      expect(session.executeBytecode(compile(source)), isTrue, reason: source);
    }
  });

  test('create reserves storage without adding logical entries', () {
    final session = NativeLuaSession();
    addTearDown(session.close);
    expect(
      session.executeBytecode(
        compile('''
        collectgarbage()
        local before=collectgarbage("count")
        local t=table.create(10000,100)
        local after=collectgarbage("count")
        assert(after>before and #t==0 and next(t)==nil)
        t[1]=42
        return #t==1 and t[1]==42 and not pcall(table.create,-1)
          and not pcall(table.create) and not pcall(table.create,nil)
      '''),
      ),
      isTrue,
    );
  });

  test('quoted byte strings round-trip through native load', () {
    final session = NativeLuaSession();
    addTearDown(session.close);
    session.executeBytecode(
      compile('quote_input=string.char(0,49,10,13,127,255,34,92)'),
    );
    expect(
      session.executeBytecode(
        compile(r'''
        local s=quote_input
        local quoted=string.format("%q",s)
        return assert(load("return "..quoted))()==s
      '''),
      ),
      isTrue,
    );
  });

  test('sort roots its pivot across an indexing callback', () {
    final session = NativeLuaSession();
    addTearDown(session.close);
    expect(
      session.executeBytecode(
        compile('''
        local t=table.create(6)
        for i=1,6 do
          local item=table.create(0)
          item.n=7-i
          t[i]=item
        end
        local weak=table.create(1)
        setmetatable(weak, {__mode="v"})
        setmetatable(t,{__index=function(_,k)
          assert(k==4, "unexpected index "..k)
          collectgarbage()
          assert(weak[1]~=nil, "pivot was collected")
          return {n=3}
        end})
        local calls=0
        table.sort(t,function(a,b)
          calls=calls+1
          -- The first partition comparison holds its pivot in b. Remove
          -- its table edge, then make the right scan call a collecting getter.
          if calls==4 then weak[1]=b; t[5]=nil; t[4]=nil end
          return a.n<b.n
        end)
        return t[1].n==1 and t[6].n==6
      '''),
      ),
      isTrue,
    );
  });

  test('two-element swaps do not copy large strings twice', () {
    final session = NativeLuaSession();
    addTearDown(session.close);
    session.executeBytecode(
      compile(
        'large={string.rep("z",5*1024*1024),string.rep("a",5*1024*1024)}',
      ),
    );
    expect(
      session.executeBytecode(
        compile('table.sort(large); return string.byte(large[1])==97'),
      ),
      isTrue,
    );
    expect(
      session.executeBytecode(compile('return string.byte(large[2])==122')),
      isTrue,
    );
  });

  test('sort fixture completes through the native session ABI', () {
    final session = NativeLuaSession();
    addTearDown(session.close);
    session.executeBytecode(compile('_soft=true; _port=true'));
    expect(
      session.executeBytecode(
        File('test/fixtures/checked_in_sort.luac').readAsBytesSync(),
      ),
      isNull,
    );
  });
}

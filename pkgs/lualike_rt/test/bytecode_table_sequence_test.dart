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

  test('native sequence operations preserve overlap and result arity', () {
    final session = NativeLuaSession();
    addTearDown(session.close);
    for (final source in [
      'local t={10,20,30}; table.insert(t,2,15); assert(table.remove(t,2)==15); return table.concat(t,",")=="10,20,30"',
      'local t={10,20,30}; table.move(t,1,3,2,t); return t[1]==10 and t[2]==10 and t[3]==20 and t[4]==30',
      'local t=setmetatable({}, {__index=function(_,k) return k*2 end}); local d=setmetatable({}, {__newindex=function(t,k,v) rawset(t,k,v) end}); assert(table.move(t,1,3,2,d)==d); return d[2]==2 and d[4]==6',
      'local t=setmetatable({}, {__len=function() return 3 end,__index=function(_,k) return k end}); return table.unpack(t,1,3)==1',
      'local t=setmetatable({}, {__len=function() return 2 end,__index=function(_,k) return k end,__newindex=function(t,k,v) rawset(t,k,v) end}); table.remove(t,1); return rawget(t,1)==2 and rawget(t,2)==nil',
      'local ok,e=pcall(table.unpack,{},1,16385); return not ok and string.find(e,"too many results")~=nil',
      'local marker={}; local t=setmetatable({}, {__len=function() error(marker) end}); local a,b=pcall(table.unpack,t); local c,d=pcall(table.insert,t); local e,f=pcall(table.concat,t,{}); return not a and b==marker and not c and d==marker and not e and f==marker',
      'local t=setmetatable({}, {__len=error,__index=function(_,k) return k end}); return select("#",table.unpack(t,2,1))==0 and table.unpack(t,3,3)==3',
      'local t=setmetatable({}, {__len=function() return math.maxinteger end}); table.insert(t,42); return rawget(t,math.mininteger)==42',
      'local t=setmetatable({}, {__len=function() return math.maxinteger end}); table.insert(t,1,42); return rawget(t,1)==42',
      'local backing={10,20,30}; local mt={__index=backing,__newindex=backing,__eq=function() return true end}; local a=setmetatable({},mt); local b=setmetatable({},mt); table.move(a,1,3,2,b); return table.concat(backing,",")=="10,10,20,30"',
      'local t=setmetatable({}, {__len=function() return 2 end,__index=function(_,k) if k==1 then return {answer=42} end; collectgarbage(); return 7 end,__newindex=function() collectgarbage() end}); local result=table.remove(t,1); return result.answer==42',
    ]) {
      expect(session.executeBytecode(compile(source)), isTrue, reason: source);
    }
  });
}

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
    'native compiler accepts deep constructors and diagnoses local limits',
    () {
      final session = NativeLuaSession();
      addTearDown(session.close);
      expect(
        session.executeBytecode(
          compile('''
      local f=assert(load("return "..string.rep("{",100).."9"..string.rep("}",100)))
      local t=f()
      for i=1,100 do t=t[1] end
      local bad,msg=load("function inner() local "..string.rep("a,",200).."z end")
      return t==9 and not bad and string.find(msg,"too many local variables",1,true)~=nil
    '''),
        ),
        isTrue,
      );
    },
  );

  test('compiler preserves logical values and branch predicates', () {
    final session = NativeLuaSession();
    addTearDown(session.close);
    for (final source in [
      'return assert(load("return (false or 7)==7 and (0 and 8)==8"))()',
      'return assert(load("local x=0; if true then x=4 else x=9 end; return x"))()==4',
      'return assert(load("local x=0; while x<4 do x=x+1 end; return x"))()==4',
      'return assert(load("local x=0; repeat x=x+1 until x==4; return x"))()==4',
      'return assert(load("local x=0; while true do x=x+1; if x==3 then break end end; return x"))()==3',
      'return assert(load("local x=0; if false then x=1 elseif true then x=2 else x=3 end; return x"))()==2',
      'return assert(load("local x=1; do local x=2; x=3 end; return x"))()==1',
      'return assert(load("local n=0; for i=1,10 do if i==4 then break end; n=n+i end; return n"))()==6',
      'return assert(load("local n=0; while true do while true do n=n+1; break end; if n==2 then break end end; return n"))()==2',
      'return assert(load("repeat local done=true until done; return 1"))()==1',
      'return assert(load("local x=0; repeat x=x+1; if x==2 then break end until false; return x"))()==2',
      'return assert(load("return false and error(), 3"))()==false',
      'return assert(load("return true or error()"))()==true',
      'return assert(load("local F<const> = false; if F then error() end; return F"))()==false',
      'return assert(load("local k10<const> = 10; if k10 then marker=true end; return k10"))()==10 and marker==true',
    ]) {
      expect(session.executeBytecode(compile(source)), isTrue, reason: source);
    }
  });

  test('compiled function expressions preserve parameters returns and globals', () {
    final session = NativeLuaSession();
    addTearDown(session.close);
    for (final source in [
      'local f=assert(load("return function(x,y) return x+y end"))(); return f(20,22)==42',
      'local f=assert(load("return function(a,b,c,d,e) local x=a>=b or c or (d and e) or nil; return x end"))(); return f(2,1)==true and f(1,2,nil,1,"x")=="x" and f(1,2)==nil',
      'local f=assert(load("return function(a,...) return a,... end"))(); local t=table.pack(f(1,nil,3,nil)); return t.n==4 and t[1]==1 and t[2]==nil and t[3]==3 and t[4]==nil',
      'local f=assert(load("return function() end"))(); return select("#",f())==0',
      'local f=assert(load("return function() return answer end",nil,"t",{answer=42}))(); return f()==42',
      'local f=assert(load("return function() return function(x) return x end end"))()(); return f(42)==42',
      'return assert(load("countdown=function(n) if n==0 then return 42 end; return countdown(n-1) end; return countdown(2000)"))()==42',
      'return assert(load("local x=1; return function() return x end"))()()==1',
      'return assert(load("local _ENV={x=1}; return function() return x end"))()()==1',
      'local make=assert(load("local x=1; return function() return function(n) x=x+n; return x end end"))(); local a,b=make(),make(); return a(2)==3 and b(4)==7',
    ]) {
      expect(session.executeBytecode(compile(source)), isTrue, reason: source);
    }
  });

  test('long arithmetic chains preserve left-to-right evaluation', () {
    final session = NativeLuaSession();
    addTearDown(session.close);
    final expression = List.filled(200, 'step()').join(' - ');
    final program =
        'local i=0; local step=function() i=i+1; return i end; '
        'return $expression';
    expect(
      session.executeBytecode(compile('return assert(load("$program"))()')),
      -20098,
    );
  });

  test('large constructors reuse temporaries and wide constant indices', () {
    final session = NativeLuaSession();
    addTearDown(session.close);
    final fields = List.generate(257, (i) => '${i + 1}.1').join(',');
    final program = 'local x={$fields}; return math.floor(x[257])';
    expect(
      session.executeBytecode(
        compile('return assert(load("$program"))()==257'),
      ),
      isTrue,
    );
  });

  test('mutually exclusive branches share the register budget', () {
    final session = NativeLuaSession();
    addTearDown(session.close);
    final first = List.generate(127, (i) => 'local a$i;').join();
    final second = List.generate(127, (i) => 'local b$i;').join();
    for (final condition in ['true', 'false']) {
      final program =
          'if $condition then $first return 1 else $second return 2 end';
      expect(
        session.executeBytecode(compile('return assert(load("$program"))()')),
        condition == 'true' ? 1 : 2,
      );
    }
  });

  test(
    'load preserves the native return count limit and binary diagnostics',
    () {
      final session = NativeLuaSession();
      addTearDown(session.close);
      expect(
        session.executeBytecode(
          compile('''
      local code="return 1"..string.rep(",1",253)
      assert(select("#",assert(load(code))())==254)
      local f,e=load(code..",1")
      assert(not f and string.find(e,"too many returns",1,true))
      local chunk=string.dump(function() return 1 end)
      for i=1,#chunk-1 do
        local f,e=load(string.sub(chunk,1,i),"@chunk")
        assert(not f and e=="chunk: bad binary format (truncated chunk)")
      end
      return true
    '''),
        ),
        isTrue,
      );
    },
  );

  test(
    'compiled methods evaluate the receiver once and preserve result counts',
    () {
      final session = NativeLuaSession();
      addTearDown(session.close);
      expect(
        session.executeBytecode(
          compile('''
      local n=0
      local t={m=function(self,a,b) return self,a,b end}
      local env={obj=function() n=n+1; return t end,select=select}
      local f=assert(load("return obj():m(4,5)",nil,"t",env))
      local self,a,b=f()
      assert(n==1 and self==t and a==4 and b==5)
      return assert(load("return select('#',(obj():m()))",nil,"t",env))()==1
    '''),
        ),
        isTrue,
      );
    },
  );

  test(
    'named function declarations bind recursion, method self, and source lines',
    () {
      final session = NativeLuaSession();
      addTearDown(session.close);
      expect(
        session.executeBytecode(
          compile('''
      local run=assert(load([[
local function sum(n) if n==0 then return 0 end; return n+sum(n-1) end
local t={part={base=2}}
function t.part:total(x)
  return self.base+sum(x)
end
function t.part.get() return t.part.total end
return t.part:total(4),t.part.get()
      ]]))
      local n,f=run()
      local info=debug.getinfo(f,"Su")
      return n==12 and info.linedefined==3 and info.lastlinedefined==5 and info.nparams==2
    '''),
        ),
        isTrue,
      );
    },
  );

  test('main-thread line hook errors reach the active protected call', () {
    final session = NativeLuaSession();
    addTearDown(session.close);
    expect(
      session.executeBytecode(
        compile('''
      local marker={}
      local ok,err=pcall(function()
        debug.sethook(function() debug.sethook(); error(marker,0) end,"l")
        local x=1
        return x
      end)
      return not ok and err==marker and debug.gethook()==nil
    '''),
      ),
      isTrue,
    );
  });

  test('multiline operator errors retain the failing instruction line', () {
    final session = NativeLuaSession();
    addTearDown(session.close);
    for (final (source, line) in [
      ('local a\nfor i=1,"x" do end', 2),
      ('for k,v in\n3\ndo end', 2),
      ('unbound\n(23)', 2),
      ('local zero=0\nreturn 1%zero', 2),
      ('function g() f() end\nfunction f() error("boom",3) end\ng()', 3),
      ('return 1\n+\n(2\n/\nprint)', 4),
      ('return\n-\nprint', 2),
    ]) {
      expect(
        session.executeBytecode(
          compile(
            'local ok,e=pcall(assert(load([[$source]],"=test"))); '
            'return not ok and string.find(e,"test:$line:",1,true)==1',
          ),
        ),
        isTrue,
        reason: source,
      );
    }
  });

  test(
    'generic loops capture each iteration and close their iterator state',
    () {
      final session = NativeLuaSession();
      addTearDown(session.close);
      final source = """
      local closed=0
      local closer=setmetatable({}, {__close=function() closed=closed+1 end})
      local function advance(n,k) if k<n then return k+1,(k+1)*10 end end
      local function iter() return advance,3,0,closer end
      local f={}
      for k,v in iter() do
        f[k]=function() return v end
        if k==2 then break end
      end
      assert(closed==1 and f[1]()==10 and f[2]()==20)
      for k in iter() do goto done end
      ::done::
      local function first() for k,v in iter() do return v end end
      return first()==10 and closed==3
    """;
      expect(
        session.executeBytecode(compile('return assert(load([[$source]]))()')),
        isTrue,
      );
    },
  );

  test('line hooks report a multiline branch and its implicit return', () {
    final session = NativeLuaSession();
    addTearDown(session.close);
    expect(
      session.executeBytecode(
        compile('''return assert(load([=[
      local f=assert(load([[if
math.sin(1)
then
  a=1
else
  a=2
end
]],"=branch"))
      assert(debug.getinfo(1,"S").what=="main")
      local lines={}
      local hook=function(_,line)
        assert(debug.getinfo(1).namewhat=="hook","hook call name")
        assert(debug.traceback():find("in hook '?'",1,true))
        lines[#lines+1]=line
      end
      debug.sethook(hook,"l"); f(); debug.sethook()
      assert(table.concat(lines,",")=="2,4,7")
      local loop=assert(load("for i=1,4 do a=1 end")); lines={}
      debug.sethook(hook,"l"); loop(); debug.sethook()
      assert(table.concat(lines,",")=="1,1,1,1")
      local sum=assert(load([[local b={10}
a=b[1]
+
b[1]
b=4]])); lines={}
      debug.sethook(hook,"l"); sum(); debug.sethook()
      assert(table.concat(lines,",")=="1,3,4,3,4,5")
      local iterator=string.gmatch("a","a")
      assert(debug.getupvalue(iterator,1)=="","iterator upvalue name")
      assert(debug.getinfo(iterator,"u").isvararg and iterator(1,2,3)=="a")
      local hooks=debug.getregistry()._HOOKKEY
      assert(getmetatable(hooks).__mode=="k","hook registry mode")
      local thread=coroutine.create(function() end)
      debug.sethook(thread,hook,"l")
      assert(hooks[thread]==hook and debug.gethook(thread)==hook,"thread hook registration")
      debug.sethook(thread)
      assert(hooks[thread]==nil,"thread hook removal")
      local seen={}
      local function watch(event)
        if event=="call" then
          local fn=debug.getinfo(2,"f").func
          seen[fn]=true
        end
      end
      local function called() math.abs(-1) end
      debug.sethook(watch,"c"); called(); debug.sethook()
      assert(seen[called] and seen[math.abs],"call hook function identity")
      local input,output
      debug.sethook(function(event)
        local info=debug.getinfo(2,"fr")
        if info.func==math.abs then
          assert(info.ntransfer==1)
          local _,v=debug.getlocal(2,info.ftransfer)
          if event=="call" then input=v else output=v end
        end
      end,"cr")
      math.abs(-8); debug.sethook()
      assert(input==-8 and output==8,"native transfer values")
      local ok,trace=pcall(debug.traceback)
      assert(ok and trace:find("pcall",1,true))
      local ticks=0
      debug.sethook(function(event) assert(event=="count"); ticks=ticks+1 end,"",3)
      for i=1,12 do local j=i end
      debug.sethook()
      assert(ticks>0,"instruction count hooks")
      local name,value=debug.getlocal(0,2)
      return name=="(C temporary)" and value==2 and debug.getlocal(0,3)==nil
]=]))()
    '''),
      ),
      isTrue,
    );
  });

  test(
    'parallel assignment saves indexed targets before evaluating results',
    () {
      final session = NativeLuaSession();
      addTearDown(session.close);
      expect(
        session.executeBytecode(
          compile('''
      return assert(load([[
        local t,i={},1
        local function results() return 7,2 end
        t[i],i=results()
        local a,b=1,2
        a,b=b,a
        return t[1]==7 and i==2 and a==2 and b==1
      ]]))()
    '''),
        ),
        isTrue,
      );
    },
  );

  test('operator errors report the operand types', () {
    final session = NativeLuaSession();
    addTearDown(session.close);
    for (final (expression, message) in [
      ("({_ENV={}})._ENV.x + 1", "nil value (field 'x')"),
      ("1 + ('_ENV').x", "nil value (field 'x')"),
      ("setmetatable({}, {__add=34}) + 1", "number value (metamethod 'add')"),
      ("setmetatable({}, {__lt={}}) < 1", "table value (metamethod 'lt')"),
      ("missing_global.x", "nil value (global 'missing_global')"),
      ("({x=2}).x.y", "number value (field 'x')"),
      ("-math", "table value (global 'math')"),
      (
        "setmetatable({}, {__index='text'}).upper('ok') == 'OK' and error('delegated')",
        "delegated",
      ),
      (
        "(function() local a=2^100; return a<<2 end)()",
        "number (local 'a') has no integer representation",
      ),
      ("1 % 0", "attempt to perform 'n%0'"),
      ("setmetatable({}, {__name='My Type'})+1", "on a My Type value"),
      (
        "(function() for i=io.stdin,10 do end end)()",
        "initial value (number expected, got FILE*)",
      ),
      (
        "(function() for i=1,{} do end end)()",
        "limit (number expected, got table)",
      ),
      (
        "(function() for i=1,3,print do end end)()",
        "step (number expected, got function)",
      ),
      ("math.sin(io.input())", "(number expected, got FILE*)"),
      (
        "io.input(setmetatable({}, {__name='My Type'}))",
        "(FILE* expected, got My Type)",
      ),
      (
        "debug.setuservalue(debug.upvalueid(function() return _ENV end,1),{})",
        "(userdata expected, got light userdata)",
      ),
      ("(io.write or print)({})", "to 'io.write' (string expected, got table)"),
      (
        "(collectgarbage or print)({})",
        "to 'collectgarbage' (string expected, got table)",
      ),
      (
        "assert(load(string.dump(function(a) return a+1 end,true)))({})",
        "?:?: attempt to perform arithmetic on a table value",
      ),
      ("collectgarbage('nooption')", "invalid option 'nooption'"),
      ("setmetatable({}, {__index=string}):sub()", "calling 'sub' on bad self"),
      ("string.sub('abc',{})", "bad argument #2 to 'sub'"),
      ("('abc'):sub({})", "bad argument #1 to 'sub'"),
      ("assert(string.sub(123,2,nil)=='23') and error('checked')", "checked"),
      (
        "table.sort({1,2,3},table.sort)",
        "to 'table.sort' (table expected, got number)",
      ),
      (
        "string.gsub('s','s',setmetatable)",
        "to 'setmetatable' (table expected, got string)",
      ),
      ('{} | 1', 'perform bitwise operation on a table value'),
      ('{} < 1', 'compare table with number'),
      ('{} <= {}', 'compare two table values'),
      ('math.pi()', "number value (field 'pi')"),
      ('_G()', "table value (global '_G')"),
      ('#42', 'get length of a number value'),
      ('(1)..{}', 'concatenate a table value'),
    ]) {
      final code =
          'local ok,e=pcall(assert(load("return $expression"))); '
          'return not ok and string.find(e,"$message",1,true)~=nil';
      expect(
        session.executeBytecode(compile(code)),
        isTrue,
        reason: expression,
      );
    }
  });

  test('load reports source lines and syntax expectations', () {
    final session = NativeLuaSession();
    addTearDown(session.close);
    for (final (source, message) in [
      ('local x<XXX> = 10', "unknown attribute 'XXX'"),
      (
        'local x<const> = 1; x=2',
        ":1: attempt to assign to const variable 'x'",
      ),
      ('local <close> a,b', ':1: multiple to-be-closed'),
      ('for x do', 'expected'),
      ('x:call', 'expected'),
    ]) {
      expect(
        session.executeBytecode(
          compile(
            'local f,e=load("$source"); return f==nil and string.find(e,"$message",1,true)~=nil',
          ),
        ),
        isTrue,
        reason: source,
      );
    }
  });
}

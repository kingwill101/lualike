import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:lualike/lualike.dart';
import 'package:lualike_rt/lualike_rt.dart';
import 'package:lualike_rt/src/callback_arguments.dart';
import 'package:test/test.dart';

void main() {
  Uint8List compile(String source) => Uint8List.fromList(
    CompilePipeline(config: CompilePipelineConfig.luaBytecodeOptimized())
        .compileSource(source)
        .serializedBytes,
  );

  test('global checks can yield and resume without changing the environment', () {
    final session = NativeLuaSession();
    addTearDown(session.close);
    final chunk = compile('''
local co = coroutine.create(function()
  local _ENV = setmetatable({}, {__index = function()
    coroutine.yield("lookup")
    return nil
  end})
  global value = 42
  return value
end)
local ok, value = coroutine.resume(co)
assert(ok and value == "lookup", value)
ok, value = coroutine.resume(co)
assert(ok, value)
return value
''');
    expect(session.executeBytecode(chunk), 42);
  });

  test('resuming a failed coroutine returns the Lua error without a host traceback', () {
    final session = NativeLuaSession();
    addTearDown(session.close);
    expect(session.executeBytecode(compile('''
local ok, message = coroutine.resume(coroutine.create(function()
  local x = nil
  return x + 1
end))
return not ok and message:find("arithmetic", 1, true) ~= nil
  and message:find("stack traceback", 1, true) == nil
''')), isTrue);
  });

  test('synchronous execution rejects a Future and consumes its late error', () async {
    final pending = Completer<Object?>();
    final session = NativeLuaSession();
    addTearDown(session.close);
    session.bindFunction('later', (_) => pending.future);
    final chunk = compile(
      'local ok, reason = pcall(later); return not ok and '
      'reason:find("requires resumable execution", 1, true) ~= nil',
    );
    expect(session.executeBytecode(chunk), isTrue);
    pending.completeError(StateError('late callback failure'));
    await Future<void>.delayed(Duration.zero);
    expect(session.executeBytecode(compile('return 42')), 42);
  });

  test('partial callback decoding releases only undelivered handles', () {
    final session = NativeLuaSession();
    addTearDown(session.close);
    session.executeBytecode(compile('held = {}'));
    final delivered = decodeCallbackArguments(
      1,
      (_) => session.getGlobal('held'),
    );
    final first = delivered.single as NativeLuaHandle;
    addTearDown(first.release);
    late NativeLuaHandle abandoned;
    final failure = StateError('argument unavailable');
    expect(
      () => decodeCallbackArguments(3, (index) {
        if (index == 0) return null;
        if (index == 1)
          return abandoned = session.getGlobal('held') as NativeLuaHandle;
        throw failure;
      }),
      throwsA(same(failure)),
    );
    expect(abandoned.isReleased, isTrue);
    expect(first.isReleased, isFalse);
    session.setGlobal('alias', first);
    expect(session.executeBytecode(compile('return held == alias')), isTrue);
  });

  test('failed host service replacement preserves installed callbacks', () {
    final session = NativeLuaSession();
    addTearDown(session.close);
    final clock = compile('return os.time()');
    session.setHostServices({NativeHostService.wallClock: (_) => 42});
    final invalid = <NativeHostService, Object>{
      NativeHostService.wallClock: (List<Object?> _) => 11,
      NativeHostService.stdinRead: 0,
    }.cast<NativeHostService, Object? Function(List<Object?>)>();
    expect(() => session.setHostServices(invalid), throwsA(isA<TypeError>()));
    expect(session.executeBytecode(clock), 42);
    session.setHostServices({NativeHostService.wallClock: (_) => 84});
    expect(session.executeBytecode(clock), 84);
  });

  test('native load preserves vararg expansion and table constructors', () {
    final session = NativeLuaSession();
    addTearDown(session.close);
    for (final source in [
      'local f=assert(load("return ...")); return select("#",f(nil,2,nil))==3 and select("#",f())==0',
      'local f=assert(load("return (...)")); return select("#",f())==1 and f(7,8)==7',
      'local f=assert(load("return (...), ...")); local t=table.pack(f(7,nil,9)); return t.n==4 and t[1]==7 and t[2]==7 and t[3]==nil and t[4]==9',
      'local f=assert(load("return {a=1,9,...}")); local t=f(nil,2,nil); return t.a==1 and t[1]==9 and t[2]==nil and t[3]==2 and t[4]==nil',
      'producer=function() return 2,nil,4 end; local t=assert(load("return {a=1,8,producer()}"))(); return t.a==1 and t[1]==8 and t[2]==2 and t[3]==nil and t[4]==4',
      'local f=assert(load("return select(\'#\',...)")); return f(1,nil,3)==3 and f()==0',
      'local t=table.pack(); return t.n==0 and next(t)=="n" and next(t,"n")==nil',
      'local t=table.pack(1,nil,3,nil); return t.n==4 and t[1]==1 and t[2]==nil and t[3]==3 and t[4]==nil',
      'wide={}; return table.pack(table.unpack(wide,1,10000)).n==10000',
      'return not pcall(table.unpack,{},1,16385)',
      'local ok=pcall(table.unpack,{},1,16384); return ok',
      'local function f() return table.unpack({},1,16384) end; local ok=pcall(f); return ok',
      'local t=table.pack(pcall(table.unpack,{},1,16384)); return t.n==2 and t[1]==false and t[2]=="ResultLimitExceeded"',
    ]) {
      expect(session.executeBytecode(compile(source)), isTrue, reason: source);
    }
  });

  test('native load scopes locals and numeric loops', () {
    final session = NativeLuaSession();
    addTearDown(session.close);
    for (final source in [
      'return assert(load("local x=0; for i=1,4 do x=x+i end; return x"))()==10',
      'return assert(load("local x=0; for i=4,1,-1 do x=x+i end; return x"))()==10',
      'return assert(load("local x=9; for i=2,1 do x=1 end; return x"))()==9',
      'return assert(load("local i=42; for i=1,2 do local i=10 end; return i"))()==42',
      'return assert(load("local x=1; local x=x+1; return x"))()==2',
      'return assert(load("local _ENV={x=20}; x=x+22; return x"))()==42',
      'local f=assert(load("local x={...}; for i=1,select(\'#\',...) do assert(x[i]==select(i,...)) end; return true")); return f(10,nil,30) and f()',
      'return assert(load("local x<close> = nil; return 1"))()==1',
      'local f,e=load("for i=1,2 do return 1; x=2 end"); return f==nil',
      'local f,e=load("local x=1; (x)=2; return x"); return f==nil and string.find(e,"expected",1,true)~=nil',
    ]) {
      expect(session.executeBytecode(compile(source)), isTrue, reason: source);
    }
    for (final comparison in ['1==1', '1~=2', '1<2', '2<=2', '2>1', '2>=2']) {
      expect(
        session.executeBytecode(
          compile('return assert(load("return $comparison"))()'),
        ),
        isTrue,
        reason: comparison,
      );
    }
    for (final comparison in ['1==2', '1~=1', '2<1', '2<=1', '1>2', '1>=2']) {
      expect(
        session.executeBytecode(
          compile('return assert(load("return $comparison"))()'),
        ),
        isFalse,
        reason: comparison,
      );
    }
  });

  test('native load counts nested open calls once toward its depth limit', () {
    final session = NativeLuaSession();
    addTearDown(session.close);
    var expression = '1';
    for (var i = 0; i < 36; i++) {
      expression = 'identity($expression)';
    }
    expect(
      session.executeBytecode(
        compile(
          'identity=function(x) return x end; return assert(load("return $expression"))()==1',
        ),
      ),
      isTrue,
    );
  });

  test('native heap count measures growth and steps preserve collector state', () {
    final session = NativeLuaSession();
    addTearDown(session.close);
    expect(
      session.executeBytecode(
        compile(
          'local before=collectgarbage("count"); held={}; for i=1,100 do held[i]={i} end; return collectgarbage("count")>before',
        ),
      ),
      isTrue,
    );
    expect(
      session.executeBytecode(
        compile(
          'local before=collectgarbage("count"); held_code=assert(load("return 42")); return collectgarbage("count")>before and held_code()==42',
        ),
      ),
      isTrue,
    );
    expect(
      session.executeBytecode(
        compile('''
        assert(collectgarbage("isrunning") and collectgarbage("stop")==0)
        local weak=setmetatable({}, {__mode="v"})
        local function fill()
          weak[1]={}
          for i=1,12000 do local garbage={} end
          assert(weak[1] and not collectgarbage("isrunning"), "automatic collection ran while stopped")
        end
        fill()
        collectgarbage()
        assert(not weak[1] and not collectgarbage("isrunning"), "explicit collection while stopped")
        return collectgarbage("restart")==0 and collectgarbage("isrunning")
      '''),
      ),
      isTrue,
    );
    expect(
      session.executeBytecode(
        compile(
          'collectgarbage("stop"); local done=collectgarbage("step"); return type(done)=="boolean" and not collectgarbage("isrunning")',
        ),
      ),
      isTrue,
    );
  });

  test(
    'pinned vararg fixture also completes through the native session ABI',
    () {
      final session = NativeLuaSession();
      addTearDown(session.close);
      expect(
        session.executeBytecode(
          File('test/fixtures/checked_in_vararg.luac').readAsBytesSync(),
        ),
        isNull,
      );
    },
  );

  test('native load diagnoses lexical const writes before lowering', () {
    final session = NativeLuaSession();
    addTearDown(session.close);
    for (final (body, name) in [
      ('return function (...t) t=1 end', 't'),
      (
        'return function (...extra) return function () extra=nil end end',
        'extra',
      ),
      ('return function (..._ENV) global <const> a; a=10 end', 'a'),
      ('local x<const> = 1; x=2', 'x'),
      ('for i=1,2 do i=3 end', 'i'),
    ]) {
      final source =
          'local f,e=load("$body"); return f==nil and string.find(e,"const variable \'$name\'",1,true)~=nil';
      expect(session.executeBytecode(compile(source)), isTrue, reason: body);
    }
    for (final body in [
      'return function (...t) local t=1; t=2 end',
      'return function (...t) return function (t) t=1 end end',
      'return function (...t) global function t() end; t=10 end',
    ]) {
      final source =
          'local f,e=load("$body"); return f==nil and string.find(e,"const variable",1,true)==nil';
      expect(session.executeBytecode(compile(source)), isTrue, reason: body);
    }
    expect(
      session.executeBytecode(
        compile('''
      local x={}
      local f=assert(load("local self<const> = {}; return function () function x:m() self=1 end end",nil,"t",{x=x}))
      f()()
      x:m()
      return type(x.m)=="function"
    '''),
      ),
      isTrue,
    );
  });

  test('native load preserves call windows global stores and open results', () {
    final session = NativeLuaSession();
    addTearDown(session.close);
    for (final source in [
      'assert(load("x=string.gsub(\'alo\', \'.\', string.upper)"))(); return x=="ALO"',
      'return assert(load("a=\'hello\'; return a .. \'!\'"))()=="hello!"',
      'supply=function() return 20,nil,22 end; local a,b,c=assert(load("return supply()"))(); return a+c==42 and b==nil',
      'local a,b,c,d=assert(load("return 1,supply()"))(); return a==1 and b==20 and c==nil and d==22',
      'return assert(load("return select(\'#\',supply())"))()==3',
      'return assert(load("return select(\'#\',(supply()))"))()==1',
      'return select("#",assert(load("return (supply())"))())==1',
      'replacement={value=42}; return assert(load("_ENV=replacement; return value"))()==42',
      'assert(load("a,b=1,2"))(); return a==1 and b==2',
      'local function recurse(n) if n==0 then return 0 end; return 1+recurse(n-1) end; return recurse(300)==300',
    ]) {
      expect(session.executeBytecode(compile(source)), isTrue, reason: source);
    }
  });

  test(
    'patterns report malformed captures and gsub preserves no-change results',
    () {
      final session = NativeLuaSession();
      addTearDown(session.close);
      for (final source in [
        'return string.match("abc","abc")=="abc"',
        'return string.match("]]]ab","[^]]+")=="ab"',
        'local ok,e=pcall(string.match,"a","("); return not ok and string.find(e,"unfinished capture")~=nil',
        'local ok,e=pcall(string.find,"a",".)"); return not ok and string.find(e,"invalid pattern capture")~=nil',
        'local ok,e=pcall(string.gsub,"a","(%0)","x"); return not ok and string.find(e,"invalid capture index %%0")~=nil',
        'local ok,e=pcall(string.match,"a","()%1"); return not ok and string.find(e,"invalid capture index %%1")~=nil',
        'local ok,e=pcall(string.gsub,"a",".","%9"); return not ok and string.find(e,"invalid capture index %%9")~=nil',
        'local ok,e=pcall(string.gsub,"a",".","%x"); return not ok and string.find(e,"invalid use")~=nil',
        'local f=string.gmatch("a","["); local ok,e=pcall(f); return not ok and string.find(e,"malformed")~=nil',
        'local s=string.rep("a",100); local r,n=string.gsub(s,".",function() return nil end); return n==100 and string.format("%p",s)==string.format("%p",r)',
        'local s=string.rep("a",100); local r=string.gsub(s,".",function(c) return c end); return s==r and string.format("%p",s)~=string.format("%p",r)',
      ]) {
        expect(
          session.executeBytecode(compile(source)),
          isTrue,
          reason: source,
        );
      }
    },
  );

  test('index lookup is shared by VM reads and table replacements', () {
    final session = NativeLuaSession();
    addTearDown(session.close);
    for (final source in [
      'local t=setmetatable({}, {__index=function(_,k) return string.upper(k) end}); return t.hello=="HELLO" and string.gsub("alo hi","%w+",t)=="ALO HI"',
      'local t=setmetatable({x=false},{__index={x=42,y=43}}); return t.x==false and t.y==43 and rawget(t,"y")==nil',
      'local marker={}; local t=setmetatable({}, {__index=function() error(marker) end}); local ok,e=pcall(function() return t.x end); return not ok and e==marker',
      'local t={}; setmetatable(t,{__index=t}); return not pcall(function() return t.x end)',
      'local env=setmetatable({}, {__index=function(_,k) if k=="answer" then return 42 end end}); return assert(load("return answer",nil,"t",env))()==42',
      'local t={"a","b","c"}; return table.remove(t,1)=="a" and table.concat(t)=="bc" and table.remove(t,3)==nil and #t==2',
    ]) {
      expect(session.executeBytecode(compile(source)), isTrue, reason: source);
    }
  });

  test('UTF-8 validates byte ranges and supports Lua lax codepoints', () {
    final session = NativeLuaSession();
    addTearDown(session.close);
    for (final source in [
      'return utf8.len(123)==3',
      'local s=utf8.char(0,127,128,2047,2048,65535,65536,1114111); return utf8.len(s)==8',
      'local s=utf8.char(0xD800,0x7FFFFFFF); return utf8.len(s)==nil and utf8.len(s,1,-1,true)==2 and select(2,utf8.codepoint(s,1,-1,true))==0x7FFFFFFF',
      'local n,p=utf8.len("ab"..string.char(128)); return n==nil and p==3',
      'return utf8.len(string.char(0xC0,0x80),1,-1,true)==nil',
      'local s=utf8.char(233); local p,e=utf8.offset(s,0,2); return p==1 and e==2 and utf8.len(s,1,1)==1',
      'local p,e=utf8.offset(string.char(0xE0,0x9E),-1); return p==1 and e==2',
      'local p,e=utf8.offset("a"..string.char(128),1); return p==1 and e==1 and not pcall(utf8.offset,string.char(128),0)',
      'local f=utf8.codes(""); return f("",math.mininteger)==nil',
      'return select("#",utf8.codepoint("a",math.maxinteger,0))==0',
      'local ok=pcall(function() for p,c in utf8.codes("a"..string.char(128)) do end end); return not ok',
      'local s=utf8.char(0x7FFFFFFF); local n=0; for p,c in utf8.codes(s,true) do n=n+1; assert(p==1 and c==0x7FFFFFFF) end; return n==1',
      r'''return assert(load("return '\\u{D800}\\u{7FFFFFFF}'"))()==utf8.char(0xD800,0x7FFFFFFF)''',
      r'''return assert(load("return [[\\u{41}]]"))()=="\\u{41}"''',
      'return string.format("%x",0x7fffffff)=="7fffffff" and string.format("%X",255)=="FF"',
    ]) {
      expect(session.executeBytecode(compile(source)), isTrue, reason: source);
    }
  });

  test(
    'gmatch iterators persist independently and return position captures',
    () {
      final session = NativeLuaSession();
      addTearDown(session.close);
      for (final source in [
        'first=string.gmatch("a1b2","()(%d)"); second=string.gmatch("xy","."); local p,c=first(); return p==2 and c=="1" and second()=="x"',
        'local p,c=first(); return p==4 and c=="2" and second()=="y"',
        'return first()==nil and second()==nil and first()==nil',
        'local f=string.gmatch("ab","()"); return f()==1 and f()==2 and f()==3 and f()==nil',
        'local f=string.gmatch("a","a*"); return f()=="a" and f()==nil',
        'return string.gmatch("a",".",math.maxinteger)()==nil',
        'local a,b,p=string.find("ab","()(%a)"); return a==1 and b==1 and p==1',
        'local s,n=string.gsub("ab","()",function(p) return p end); return s=="1a2b3" and n==3',
        'return string.gsub("a","()","%1")=="1a2"',
        'local t={10,nil,30}; local a,b,c=table.unpack(t,1,3); return a==10 and b==nil and c==30',
        'return table.concat({10,"x",30},"-")=="10-x-30" and select("#",table.unpack({},2,1))==0',
      ]) {
        expect(
          session.executeBytecode(compile(source)),
          isTrue,
          reason: source,
        );
      }
    },
  );

  test('packing handles wide integers strings alignment and bounds', () {
    final session = NativeLuaSession();
    addTearDown(session.close);
    for (final source in [
      'local s=string.pack(">i16",-1); return #s==16 and s==string.rep(string.char(255),16) and string.unpack(">i16",s)==-1',
      'local s=string.pack("<I16",-1); return s==string.rep(string.char(255),8)..string.rep(string.char(0),8) and string.unpack("<I16",s)==-1',
      'local s=string.pack("!8 b Xj j c3 z s2",1,42,"a","bc","de"); local a,b,c,d,e,p=string.unpack("!8 b Xj j c3 z s2",s); return a==1 and b==42 and c=="a\\0\\0" and d=="bc" and e=="de" and p==#s+1',
      'local s=string.pack("!4 i4 i4",1,2); local n,p=string.unpack("!4i4",s,-7); return n==2 and p==9',
      'local s=string.pack("c0zc0","", "", ""); local a,b,c,p=string.unpack("c0zc0",s); return a=="" and b=="" and c=="" and p==2',
      'return string.packsize("c16777217")==16777217 and not pcall(string.pack,"c16777217","")',
      'return string.packsize("c"..math.maxinteger)==math.maxinteger and not pcall(string.packsize,"c"..math.maxinteger.."x")',
      'return not pcall(string.unpack,"i16",string.rep(string.char(3),16))',
      'return not pcall(string.pack,"z","a\\0b") and not pcall(string.unpack,"z","unterminated")',
      'return not pcall(string.pack,"s1",string.rep("a",256)) and not pcall(string.unpack,"s2",string.char(255,255))',
      'return not pcall(string.packsize,"X i") and not pcall(string.packsize,"!4i3")',
      'return string.pack("xXxXs")=="\\0" and string.packsize("xXxXs")==1',
      'return string.unpack(">f",string.pack(">f","1.5"))==1.5',
    ]) {
      expect(session.executeBytecode(compile(source)), isTrue, reason: source);
    }
    // Keep this a runtime operation: constant folding of byte-string method
    // calls in the Dart frontend is a separate compatibility issue.
    session.executeBytecode(compile('reverse_input="a\\0b"'));
    expect(
      session.executeBytecode(
        compile('return reverse_input:reverse()=="b\\0a"'),
      ),
      isTrue,
    );
  });

  test('preload modules execute once and preserve Lua require results', () {
    final session = NativeLuaSession();
    addTearDown(session.close);
    for (final source in [
      'local n=0; local module={}; package.preload.example=function(name,data) assert(name=="example" and data==":preload:"); n=n+1; return module end; '
          'local m,data=require("example"); return m==module and data==":preload:" and require("example")==module and select("#",require("example"))==1 and n==1',
      'package.preload.empty=function() end; return require("empty")==true and package.loaded.empty==true',
      'local marker={}; package.preload.assigned=function() package.loaded.assigned=marker end; return require("assigned")==marker',
      'local n=0; package.preload.falsevalue=function() n=n+1; return false end; local m=require("falsevalue"); require("falsevalue"); return m==false and package.loaded.falsevalue==false and n==2',
      'package.preload.text=function() return "persistent" end; require("text"); local s=require("text"); package.loaded.text=nil; return s=="persistent"',
      'local marker={}; package.preload.broken=function() error(marker) end; local ok,e=pcall(require,"broken"); return not ok and e==marker and package.loaded.broken==nil',
      'package.preload.recursive=function() return require("recursive") end; local ok,e=pcall(require,"recursive"); return not ok and e=="C stack overflow"',
    ]) {
      expect(session.executeBytecode(compile(source)), isTrue, reason: source);
    }
  });

  test('bitwise metamethods preserve order precedence and error objects', () {
    final session = NativeLuaSession();
    addTearDown(session.close);
    for (final source in [
      'return not pcall(function() return "2" & 3 end)',
      'local a,b; local t=setmetatable({}, {__band=function(x,y) a=x; b=y; return false end}); local r=5&t; return r==false and a==5 and b==t',
      'local a,b; local t=setmetatable({}, {__bor=function(x,y) a=x; b=y; return nil end}); local r=t|5; return r==nil and a==t and b==5',
      'local a,b; local t=setmetatable({}, {__shl=function(x,y) a=x; b=y; return 42 end}); return (t<<2)==42 and a==t and b==2',
      'local a,b; local t=setmetatable({}, {__shl=function(x,y) a=x; b=y; return 42 end}); return (2<<t)==42 and a==2 and b==t',
      'local a,b; local t=setmetatable({}, {__shr=function(x,y) a=x; b=y; return 42 end}); return (t >> -2)==42 and a==t and b==-2',
      'local a,b; local t=setmetatable({}, {__bnot=function(x,y) a=x; b=y; return 42 end}); return (~t)==42 and a==t and b==t',
      'local left=setmetatable({}, {__bxor=function() return 1 end}); local right=setmetatable({}, {__bxor=function() return 2 end}); return (left~right)==1 and ({}~right)==2',
      'local marker={}; local t=setmetatable({}, {__band=function() error(marker) end}); local ok,e=pcall(function() return t&1 end); return not ok and e==marker',
      'local t=setmetatable({}, {__metatable=false}); return getmetatable(t)==false and not pcall(setmetatable,t,{})',
      'local mt=getmetatable(""); mt.__band=function() return 42 end; return ("2"&3)==42',
    ]) {
      expect(session.executeBytecode(compile(source)), isTrue, reason: source);
    }
  });

  test('native load compiles source into persistent bytecode closures', () {
    final session = NativeLuaSession();
    addTearDown(session.close);
    for (final source in [
      'return assert(load("return 6*7"))()==42',
      'return assert(load("return 9223372036854775807"))()==9223372036854775807',
      'local f=assert(load("return 20,nil,22")); local a,b,c=f(); return a+c==42 and b==nil',
      'return select("#",assert(load(""))())==0',
      'local env={answer=42}; return assert(load("return answer",nil,"t",env))()==42',
      'local env={answer=42}; return assert(load("return _ENV",nil,"t",env))()==env',
      'saved=assert(load("return answer")); answer=41; return saved()==41',
      'answer=42; return saved()==42',
      'local ok,e=pcall(assert(load("return 2 // 0"))); return not ok and string.find(e,"divide by zero")~=nil',
      'local ok,e=pcall(assert(load("return math.huge << 1"))); return not ok and string.find(e,"field")~=nil',
      'local f,e=load("return 1; return 2"); return f==nil and type(e)=="string"',
      'local f,e=load("return 1","test","b"); return f==nil and type(e)=="string"',
      'return assert(load("local x=1; return x"))()==1',
      'return assert(load("return function() return 1 end"))()()==1',
      'local f,e=load("return "..string.rep("- ",300).."1"); return f==nil and e=="C stack overflow"',
    ]) {
      expect(session.executeBytecode(compile(source)), isTrue, reason: source);
    }
  });

  test('native load accepts binary chunks and respects mode', () {
    final session = NativeLuaSession();
    addTearDown(session.close);
    final bytes = File('test/fixtures/upstream_return_42.luac')
        .readAsBytesSync();
    final literal =
        '"${bytes.map((b) => '\\${b.toString().padLeft(3, '0')}').join()}"';
    expect(
      session.executeBytecode(
        compile('return assert(load($literal,nil,"b"))()==42'),
      ),
      isTrue,
    );
    expect(
      session.executeBytecode(
        compile(
          'local f,e=load($literal,nil,"t"); return f==nil and type(e)=="string"',
        ),
      ),
      isTrue,
    );
  });

  test('gsub callbacks execute bytecode and preserve unwinding', () {
    final session = NativeLuaSession();
    addTearDown(session.close);
    for (final source in [
      'local n=0; local s,c=string.gsub("a1b2","%d",function(x) n=n+1; return tonumber(x)+1 end); return s=="a2b3" and c==2 and n==2',
      'local s,c=string.gsub("abc","", "-"); return s=="-a-b-c-" and c==4',
      'local s,c=string.gsub("abc","^", "-"); return s=="-abc" and c==1',
      'local s,c=string.gsub("abc",".", {a="A",b=false}); return s=="Abc" and c==3',
      'local s,c=string.gsub("a1b2","(%d)","[%1]",1); return s=="a[1]b2" and c==1',
      'local marker={}; local get; local ok,e=pcall(string.gsub,"a",".",function() local x=42; get=function() return x end; error(marker) end); return not ok and e==marker and get()==42',
      'local function f() return string.gsub("a",".",f) end; local ok,e=pcall(f); return not ok and e=="C stack overflow"',
    ]) {
      expect(session.executeBytecode(compile(source)), isTrue, reason: source);
    }
  });

  test('binary string fields preserve integers endianness and float bits', () {
    final session = NativeLuaSession();
    addTearDown(session.close);
    for (final source in [
      'local s=string.pack("<j",9223372036854775807); local n,p=string.unpack("<j",s); return n==9223372036854775807 and p==9 and #s==string.packsize("j")',
      'local s=string.pack(">i2I2",-2,258); local a,b,p=string.unpack(">i2I2",s); return a==-2 and b==258 and p==5 and string.byte(s,1)==255 and string.byte(s,4)==2',
      'local s=string.pack("<n",-0.0); local n=string.unpack("<n",s); return 1/n==-math.huge',
      'return not pcall(string.pack,"i1",128)',
      'return not pcall(string.unpack,"j","short")',
      'return not pcall(string.packsize,"i0")',
      'return not pcall(string.packsize,"z")',
    ]) {
      expect(session.executeBytecode(compile(source)), isTrue, reason: source);
    }
  });

  test('Lua random vectors replay without sharing state between sessions', () {
    final first = NativeLuaSession();
    final second = NativeLuaSession();
    addTearDown(first.close);
    addTearDown(second.close);
    final seed = compile('math.randomseed(1007,0)');
    first.executeBytecode(seed);
    second.executeBytecode(seed);
    final random = compile('return math.random(0)');
    expect(first.executeBytecode(random), 0x7a7040a5a323c9d6);
    first.executeBytecode(random);
    expect(second.executeBytecode(random), 0x7a7040a5a323c9d6);
    expect(
      first.executeBytecode(
        compile(
          'local a,b=math.randomseed(); local n=math.random(0); math.randomseed(a,b); return n==math.random(0)',
        ),
      ),
      isTrue,
    );
  });

  test('conditional fallthrough and computed callees keep valid frames', () {
    final session = NativeLuaSession();
    addTearDown(session.close);
    for (final source in [
      'local function f(n) if n>0 then return n,f(n-1) end end; '
          'return select("#",f(0))==0 and select("#",f(3))==3',
      'return (missing or select)("#",42)==1',
      'local function f(a,b) return a==42 and b==43 end; '
          'return (missing or f)(missing or 42,43)',
    ]) {
      expect(session.executeBytecode(compile(source)), isTrue, reason: source);
    }
  });

  test(
    'protected calls preserve success results and original error objects',
    () {
      final session = NativeLuaSession();
      addTearDown(session.close);
      for (final source in [
        'local ok,a,b,c=pcall(function() return 20,nil,22 end); return ok and a+c==42 and b==nil',
        'return select("#",pcall(function() end)) == 1',
        'local ok,a,b=pcall(select,2,10,20,22); return ok and a+b==42',
        'local marker={}; local ok,e=pcall(error,marker,0); return not ok and e==marker',
        'local marker={}; local ok,e=pcall(error,marker,nil); return not ok and e==marker',
        'local marker=function() end; local ok,e=pcall(error,marker,0); return not ok and e==marker',
        'local ok,e=pcall(error,9223372036854775807,0); return not ok and e==9223372036854775807',
        'local ok,e=pcall(error); return not ok and e=="<no error object>" and select("#",pcall(error))==2',
        r'local ok,e=pcall(error,"a\000\255",0); return not ok and e=="a\000\255"',
        'local ok,e=pcall(assert,false,"boom"); return not ok and e=="boom"',
        'local ok,e=pcall(function() local x=nil; return x+1 end); return not ok and type(e)=="string"',
        'local ok,e=pcall(nil); return not ok and e=="attempt to call a nil value"',
        'local ok,inner,e=pcall(pcall,error,"boom",0); return ok and not inner and e=="boom"',
        'local ok,inner,a,b=pcall(pcall,function() return 20,22 end); return ok and inner and a+b==42',
        'local ok,e=pcall(pcall); return not ok and type(e)=="string"',
        'local function outer() return pcall(function() error(99,0) end) end; local a,b,c=pcall(outer); return a and not b and c==99',
        'local ok,e=pcall(function() local inner=pcall(error,"a"); error("b",0) end); return not ok and e=="b"',
        'local _,first=pcall(error,"first",0); local ok,second=pcall(function() local x=nil; return x+1 end); return not ok and second~="first"',
      ]) {
        Object? result;
        try {
          result = session.executeBytecode(compile(source));
        } catch (error) {
          fail('$source: $error');
        }
        expect(result, isTrue, reason: source);
      }
    },
  );

  test('protected boundaries survive tail calls and close failed frames', () {
    final session = NativeLuaSession();
    addTearDown(session.close);
    expect(
      session.executeBytecode(
        compile(
          'local function f(n) if n==0 then error("boom",0) end; return f(n-1) end; '
          'local ok,e=pcall(f,10000); return not ok and e=="boom"',
        ),
      ),
      isTrue,
    );
    expect(
      session.executeBytecode(
        compile(
          'local ok,e=pcall(function() local function f(n) return 1+f(n+1) end; return f(0) end); '
          'return not ok and e=="stack overflow"',
        ),
      ),
      isTrue,
    );
    expect(
      session.executeBytecode(
        compile(
          'local ok=pcall(function() local x=42; saved=function() return x end; error("stop",0) end); '
          'return not ok and saved()==42',
        ),
      ),
      isTrue,
    );
    expect(session.executeBytecode(compile('return saved()')), 42);
    expect(
      () => session.executeBytecode(compile('error("uncaught",0)')),
      throwsA(
        isA<NativeLuaException>().having(
          (e) => e.message,
          'message',
          'uncaught',
        ),
      ),
    );
    expect(session.executeBytecode(compile('return assert(42)')), 42);
  });

  test('executes upstream protected-call bytecode', () async {
    final session = NativeLuaSession();
    addTearDown(session.close);
    final bytes = await File('test/fixtures/upstream_protected_calls.luac')
        .readAsBytes();
    expect(session.executeBytecode(bytes), 42);
  });

  test('native base calls preserve values and open result lists', () {
    final session = NativeLuaSession();
    addTearDown(session.close);
    for (final entry in <String, Object?>{
      'return assert(9223372036854775807)': 9223372036854775807,
      'local t={}; local f=function() end; local a,b,c=assert(t,f,9223372036854775807); return a==t and b==f and c==9223372036854775807':
          true,
      'local function check(...) return assert(...) end; return check(42)': 42,
      'local a,b=select(2,10,20,22); return a+b': 42,
      'return select("#", 10, nil, 32)': 3,
      'return select("#suffix", 10, nil, 32)': 3,
      'return select(-1,10,nil,42)': 42,
      'return select("0xffffffffffffffff",10,42)': 42,
      'return select("2e0",10,42)': 42,
      'return select("#",select(-2,10,nil,42))': 2,
      'return select("#",select(9,10,20))': 0,
      'return _G.assert == assert and type(assert) == "function"': true,
      'local t={}; t[assert]=42; return t[_G.assert]': 42,
    }.entries) {
      expect(
        session.executeBytecode(compile(entry.key)),
        entry.value,
        reason: entry.key,
      );
    }
    for (final entry in <String, String>{
      'return type(nil)': 'nil',
      'return type(9223372036854775807)': 'number',
      'return type(1.5)': 'number',
      'return type({})': 'table',
      'return type(function() end)': 'function',
      'return type(select)': 'function',
    }.entries) {
      expect(
        utf8.decode(session.executeBytecode(compile(entry.key)) as Uint8List),
        entry.value,
      );
    }
  });

  test(
    'base registration does not overwrite session globals on later calls',
    () {
      final session = NativeLuaSession();
      final other = NativeLuaSession();
      addTearDown(session.close);
      addTearDown(other.close);
      session.executeBytecode(
        compile('assert=function(value) return value+1 end'),
      );
      expect(session.executeBytecode(compile('return assert(41)')), 42);
      expect(other.executeBytecode(compile('return assert(41)')), 41);
    },
  );

  test('native base failures propagate and leave the next call usable', () {
    final session = NativeLuaSession();
    addTearDown(session.close);
    for (final entry in <String, String>{
      'assert(false, "boom")': 'boom',
      'assert()': 'value expected',
      'type()': 'value expected',
      'select(0,10,20)': 'index out of range',
      'select(-3,10,20)': 'index out of range',
      'select(1.5,10,20)': 'integer representation',
      'select("bad",10,20)': 'number expected',
      r'assert(false, "\255")': '\ufffd',
    }.entries) {
      expect(
        () => session.executeBytecode(compile(entry.key), discardResult: true),
        throwsA(
          isA<NativeLuaException>().having(
            (e) => e.message,
            'message',
            contains(entry.value),
          ),
        ),
        reason: entry.key,
      );
      expect(session.executeBytecode(compile('return assert(42)')), 42);
    }
    // The source tree-walker still does not expand multi-result assignments.
    // Exercise its shared native select adapter without relying on that gap.
    expect(session.execute('return select(2,10,42)'), 42.0);
    expect(
      () => session.execute('select(0,10,20)'),
      throwsA(
        isA<NativeLuaException>().having(
          (e) => e.message,
          'message',
          contains('index out of range'),
        ),
      ),
    );
    expect(
      () => session.execute(r'assert(false, "\255")'),
      throwsA(isA<NativeLuaException>()),
    );
  });

  test('executes calls, captures, multiple results and varargs', () {
    final session = NativeLuaSession();
    addTearDown(session.close);
    for (final entry in <String, Object?>{
      'local function add(a,b) return a+b end; local result=add(20,22); return result':
          42,
      'local x=1; local function add(v) x=x+v; return x end; add(20); return add(21)':
          42,
      'local function make(x) return function(y) x=x+y; return x end end; local f=make(20); return f(22)':
          42,
      'local function make() local x=0; return function() x=x+1; return x end, function() return x end end; local inc,get=make(); inc(); inc(); return get()':
          2,
      'local function fact(n) if n<=1 then return 1 end; return n*fact(n-1) end; return fact(5)':
          120,
      'local function sum(n,a) if n==0 then return a end; return sum(n-1,a+1) end; return sum(10000,0)':
          10000,
      'local function f(...) return ... end; local a,b,c=f(10,nil,32); return a+c':
          42,
      'local function pair() return 20,22 end; local function add(a,b) return a+b end; return add(pair())':
          42,
      'local function values() return 20,nil,22 end; local t={1,values()}; return t[2]+t[4]':
          42,
      'local function f(a,b) return b end; return f(1)': null,
      'local function f() return end; local a,b=f(); return a==nil and b==nil':
          true,
      'local f; do local x=20; f=function() return x end end; local x=99; return f()':
          20,
      'local f,g; do local x=20; f=function(v) x=v end; g=function() return x end end; f(42); return g()':
          42,
      'local t={x=20}; function t:add(n) self.x=self.x+n; return self.x end; return t:add(22)':
          42,
      'local t={}; local f=function() end; local g=function() end; t[f]=42; return t[f]==42 and t[g]==nil':
          true,
      'local function make() local _ENV={answer=42}; return function() return answer end end; local f=make(); return f()':
          42,
    }.entries) {
      Object? result;
      try {
        result = session.executeBytecode(compile(entry.key));
      } catch (error) {
        fail('${entry.key}: $error');
      }
      expect(result, entry.value, reason: entry.key);
    }
  });

  test('stored closures retain their code and close captures on errors', () {
    final session = NativeLuaSession();
    addTearDown(session.close);
    final bytes = compile('local x=20; saved=function(y) x=x+y; return x end');
    session.executeBytecode(bytes);
    bytes.fillRange(0, bytes.length, 0);
    expect(session.executeBytecode(compile('return saved(22)')), 42);
    expect(
      () => session.executeBytecode(
        compile(
          'local function bad(x) saved=function() return x end; local y=nil; return y+1 end; bad(73)',
        ),
      ),
      throwsA(isA<NativeLuaException>()),
    );
    expect(session.executeBytecode(compile('return saved()')), 73);
    session.executeBytecode(
      compile('factory=function(x) return function() return x end end'),
    );
    final argumentChunk = compile(r'saved=factory("a\000\255")');
    session.executeBytecode(argumentChunk);
    argumentChunk.fillRange(0, argumentChunk.length, 0);
    expect(session.executeBytecode(compile('return saved()')), [97, 0, 255]);
  });

  test('bounds non-tail recursion without overflowing the host stack', () {
    final session = NativeLuaSession();
    addTearDown(session.close);
    expect(
      () => session.executeBytecode(
        compile(
          'local function recurse(n) return 1+recurse(n+1) end; return recurse(0)',
        ),
      ),
      throwsA(
        isA<NativeLuaException>().having(
          (error) => error.message,
          'message',
          'CallDepthExceeded',
        ),
      ),
    );
    expect(session.executeBytecode(compile('return 42')), 42);
  });

  test('executes upstream closures calls and open results', () async {
    final session = NativeLuaSession();
    addTearDown(session.close);
    final bytes = await File('test/fixtures/upstream_calls.luac').readAsBytes();
    expect(session.executeBytecode(bytes), 42);
  });

  test('executes table constructors, typed keys and raw length', () {
    final session = NativeLuaSession();
    addTearDown(session.close);
    for (final entry in <String, Object?>{
      'local t = {}; t.answer = 42; return t.answer': 42,
      'local t = {10, 20, 30}; return t[1] + t[2] + t[3]': 60,
      'local t = {10, 20, 30}; return #t': 3,
      'local t = {10, 20, 30}; t[3] = nil; return #t': 2,
      'local t = {}; t[1] = 10; t["1"] = 20; t[true] = 30; return t[1] + t["1"] + t[true]':
          60,
      'local t = {}; t[1.0] = 3; t[1] = 4; return t[1.0]': 4,
      'local t = {}; t[-0.0] = 42; return t[0]': 42,
      'local t = {}; t[9007199254740993] = 11; t[9007199254740992.0] = 22; return t[9007199254740993] + t[9007199254740992.0]':
          33,
      'local t = {}; local a = {}; local b = {}; t[a] = 42; return t[a] == 42 and t[b] == nil':
          true,
      'local t = {}; t.self = t; return t.self == t': true,
      'local t = {}; return t[nil]': null,
      'local t = {}; local nan = 0/0; return t[nan]': null,
      r'return #"a\000\255"': 3,
      'local t = {answer = 42}; local key = "answer"; return t[key]': 42,
    }.entries) {
      Object? result;
      try {
        result = session.executeBytecode(compile(entry.key));
      } catch (error) {
        fail('${entry.key}: $error');
      }
      expect(result, entry.value, reason: entry.key);
    }
  });

  test('table objects and byte strings persist safely between chunks', () {
    final session = NativeLuaSession();
    addTearDown(session.close);
    final bytes = compile(r'saved = {}; saved["k\000"] = "v\255"; return 42');
    expect(session.executeBytecode(bytes), 42);
    bytes.fillRange(0, bytes.length, 0);
    expect(session.executeBytecode(compile(r'return saved["k\000"]')), [
      118,
      255,
    ]);
    expect(
      session.executeBytecode(
        compile(
          r'local old = saved["k\000"]; saved["k\000"] = "new"; return old',
        ),
      ),
      [118, 255],
    );
    expect(
      session.executeBytecode(compile('return saved'), discardResult: true),
      isNull,
    );
    expect(
      () => session.executeBytecode(compile('return saved')),
      throwsA(isA<NativeLuaException>().having((e) => e.status, 'status', 2)),
    );
  });

  test(
    'table key and receiver errors cannot turn into successful execution',
    () {
      final session = NativeLuaSession();
      addTearDown(session.close);
      for (final source in [
        'local t = {}; t[nil] = 1',
        'local t = {}; local nan = 0/0; t[nan] = 1',
        'local t = 1; return t.answer',
      ]) {
        expect(
          () => session.executeBytecode(compile(source), discardResult: true),
          throwsA(
            isA<NativeLuaException>().having((e) => e.status, 'status', 1),
          ),
        );
      }
    },
  );

  test('executes upstream Lua table bytecode with typed keys', () async {
    final session = NativeLuaSession();
    addTearDown(session.close);
    final bytes = await File('test/fixtures/upstream_tables.luac')
        .readAsBytes();
    expect(session.executeBytecode(bytes), 42);
  });

  test('executes scalar loads, globals and conditional selection', () {
    final session = NativeLuaSession();
    addTearDown(session.close);
    for (final entry in <String, Object?>{
      'return true': true,
      'return false': false,
      'local x; return x': null,
      'local a = 3.0; return a': 3.0,
      '_soft = true; _port = true; return _soft and _port': true,
      'local x = 0; return not x': false,
      'local x = false; return x or 42': 42,
      'local x = true; return x and 42': 42,
      'local a = 2; local b = 3; return a < b': true,
      'local a = 3; local b = 3; return a == b': true,
      'local a = 9007199254740993; local b = 9007199254740992.0; return a == b':
          false,
      'local a = 9007199254740993; local b = 9007199254740992.0; return a > b':
          true,
      'local a = 0/0; return a < 1': false,
      'local a = 0/0; return a == a': false,
    }.entries) {
      Object? result;
      try {
        result = session.executeBytecode(compile(entry.key));
      } catch (error) {
        fail('${entry.key}: $error');
      }
      expect(result, entry.value, reason: entry.key);
      if (entry.value is double) expect(result, isA<double>());
    }
  });

  test('owns byte strings and exact globals across bytecode calls', () {
    final session = NativeLuaSession();
    final other = NativeLuaSession();
    addTearDown(session.close);
    addTearDown(other.close);
    final chunk = compile(
      r'value = "a\000\255"; exact = 9223372036854775807; return value',
    );
    final result = session.executeBytecode(chunk) as Uint8List;
    chunk.fillRange(
      0,
      chunk.length,
      0,
    ); // Globals cannot borrow FFI input bytes.
    expect(result, [97, 0, 255]);
    expect(
      session.executeBytecode(compile('return exact')),
      9223372036854775807,
    );
    expect(
      session.executeBytecode(
        compile('local old = value; value = "new"; return old'),
      ),
      [97, 0, 255],
    );
    expect(other.executeBytecode(compile('return exact')), isNull);
    expect(result, [
      97,
      0,
      255,
    ]); // Returned bytes remain valid after execution.
  });

  test('executes numeric loops and branches emitted by Dart', () {
    final session = NativeLuaSession();
    addTearDown(session.close);
    for (final entry in <String, num>{
      'local sum = 0; for i = 1, 4 do sum = sum + i end; return sum': 10,
      'local sum = 0; for i = 4, 1, -1 do sum = sum + i end; return sum': 10,
      'local sum = 0; for i = 4, 1 do sum = sum + i end; return sum': 0,
      'local sum = 0; for i = 0.5, 2, 0.5 do sum = sum + i end; return sum':
          5.0,
      'local sum = 0; for i = 1, 3.9 do sum = sum + i end; return sum': 6,
      'local sum = 0; for i = 3, 0.1, -1 do sum = sum + i end; return sum': 6,
      'local n = 0; while n < 4 do n = n + 1 end; return n': 4,
      'local n = 0; repeat n = n + 1 until n >= 4; return n': 4,
      'local n = 2; if n == 2 then n = 42 else n = 0 end; return n': 42,
      'local n = 0; for i = 9223372036854775806, 9223372036854775807 do n = n + 1 end; return n':
          2,
      'local n = 0; for i = 0x8000000000000001, 0x8000000000000000, -1 do n = n + 1 end; return n':
          2,
      'local n = 0; for i = 9223372036854775807, 0x8000000000000000, 0x8000000000000000 do n = n + 1 end; return n':
          2,
    }.entries) {
      expect(
        session.executeBytecode(compile(entry.key)),
        entry.value,
        reason: entry.key,
      );
    }
  });

  test('executes upstream Lua 5.5 control-flow bytecode', () async {
    final session = NativeLuaSession();
    addTearDown(session.close);
    final bytes = await File('test/fixtures/upstream_control_flow.luac')
        .readAsBytes();
    expect(session.executeBytecode(bytes), 42);
  });

  test(
    'reports invalid arithmetic and zero for steps rather than trapping',
    () {
      final session = NativeLuaSession();
      addTearDown(session.close);
      for (final source in [
        'local x = true; return x + 1',
        'local n = 0; for i = 1, 3, 0 do n = n + 1 end; return n',
      ]) {
        expect(
          () => session.executeBytecode(compile(source)),
          throwsA(isA<NativeLuaException>()),
        );
      }
    },
  );

  test('executes register arithmetic emitted by the Dart compiler', () {
    final artifact = CompilePipeline(
      config: CompilePipelineConfig.luaBytecodeOptimized(),
    ).compileSource('local left = 40; local right = 2; return left + right');
    final session = NativeLuaSession();
    try {
      expect(
        session.executeBytecode(Uint8List.fromList(artifact.serializedBytes)),
        42,
      );
    } finally {
      session.close();
    }
  });

  test('executes Dart-emitted ADDK and Lua-sign modulo', () {
    final pipeline = CompilePipeline(
      config: CompilePipelineConfig.luaBytecodeOptimized(),
    );
    final sources = <String, num>{
      'local x = 40; return x + 200': 240,
      'local x = 40; return x + 2': 42,
      'local x = 40; return x - 2': 38,
      'local x = 40; return x - 200': -160,
      'local x = 40; return x / 2': 20,
      'local x = 5; local y = -3; return x % y': -1,
    };
    for (final item in sources.entries) {
      final artifact = pipeline.compileSource(item.key);
      final session = NativeLuaSession();
      try {
        expect(
          session.executeBytecode(Uint8List.fromList(artifact.serializedBytes)),
          item.value,
          reason: item.key,
        );
      } finally {
        session.close();
      }
    }
  });

  test('executes an upstream luac55 chunk', () async {
    final bytes = await File('test/fixtures/upstream_return_42.luac')
        .readAsBytes();
    final session = NativeLuaSession();
    try {
      expect(session.executeBytecode(Uint8List.fromList(bytes)), 42);
    } finally {
      session.close();
    }
  });

  test('executes upstream constant arithmetic and negative modulo', () async {
    for (final fixture in <String, num>{
      'upstream_add_k_240.luac': 240,
      'upstream_add_i_42.luac': 42,
      'upstream_sub_i_38.luac': 38,
      'upstream_mod_negative.luac': -1,
      'upstream_addi_flipped_42.luac': 42,
      'upstream_addk_flipped_240.luac': 240,
      'upstream_mulk_flipped_8000.luac': 8000,
    }.entries) {
      final bytes = await File('test/fixtures/${fixture.key}').readAsBytes();
      final session = NativeLuaSession();
      try {
        expect(
          session.executeBytecode(Uint8List.fromList(bytes)),
          fixture.value,
          reason: fixture.key,
        );
      } finally {
        session.close();
      }
    }
  });

  test(
    'accepts upstream source-line metadata above the chunk-size cap',
    () async {
      final bytes = await File('test/fixtures/upstream_high_line_nested.luac')
          .readAsBytes();
      final session = NativeLuaSession();
      try {
        expect(session.executeBytecode(Uint8List.fromList(bytes)), 5);
      } finally {
        session.close();
      }
    },
  );

  test('executes Dart-emitted Lua 5.5 register bytecode natively', () {
    final artifact = CompilePipeline(
      config: CompilePipelineConfig.luaBytecodeOptimized(),
    ).compileSource('return 40 + 2', chunkName: '=zig-native-test');
    final session = NativeLuaSession();
    try {
      expect(
        session.executeBytecode(Uint8List.fromList(artifact.serializedBytes)),
        42,
      );
    } finally {
      session.close();
    }
  });

  test('rejects malformed bytecode without source fallback', () {
    final session = NativeLuaSession();
    try {
      expect(
        () => session.executeBytecode(Uint8List.fromList([0x1b, 0x4c])),
        throwsA(isA<NativeLuaException>()),
      );
    } finally {
      session.close();
    }
  });

  test('rejects oversized bytecode before making the FFI input copy', () {
    final session = NativeLuaSession();
    try {
      expect(
        () => session.executeBytecode(Uint8List(16 * 1024 * 1024 + 1)),
        throwsA(
          isA<NativeLuaException>().having(
            (error) => error.message,
            'message',
            'ChunkLimitExceeded',
          ),
        ),
      );
    } finally {
      session.close();
    }
  });

  test('missing stdlib calls fail rather than entering source execution', () {
    final artifact = CompilePipeline(
      config: CompilePipelineConfig.luaBytecodeOptimized(),
    ).compileSource('return math.missing_function()');
    final session = NativeLuaSession();
    try {
      expect(
        () => session.executeBytecode(
          Uint8List.fromList(artifact.serializedBytes),
        ),
        throwsA(
          isA<NativeLuaException>().having(
            (error) => error.message,
            'message',
            contains(
              "(lualike_ir):1: attempt to call a nil value "
              "(field 'missing_function')",
            ),
          ),
        ),
      );
    } finally {
      session.close();
    }
  });

  test('preserves exact integer constants through the native ABI', () async {
    final session = NativeLuaSession();
    try {
      for (final value in <int>[
        9007199254740993,
        9223372036854775807,
        -9223372036854775808,
      ]) {
        // Decimal 9223372036854775808 is a float before unary minus.
        // Lua's hexadecimal syntax represents mininteger as an integer.
        final source = value == -9223372036854775808
            ? 'return 0x8000000000000000'
            : 'return $value';
        final artifact = CompilePipeline(
          config: CompilePipelineConfig.luaBytecodeOptimized(),
        ).compileSource(source);
        final result = session.executeBytecode(
          Uint8List.fromList(artifact.serializedBytes),
        );
        expect(result, isA<int>(), reason: source);
        expect(result, value, reason: source);
      }
      final upstreamInteger = await File(
        'test/fixtures/upstream_integer_max.luac',
      ).readAsBytes();
      expect(
        session.executeBytecode(Uint8List.fromList(upstreamInteger)),
        9223372036854775807,
      );
    } finally {
      session.close();
    }
  });

  test('wraps integer arithmetic and keeps floating results distinct', () {
    final pipeline = CompilePipeline(
      config: CompilePipelineConfig.luaBytecodeOptimized(),
    );
    final session = NativeLuaSession();
    addTearDown(session.close);
    final cases = <String, num>{
      'local x = 9223372036854775807; return x + 1': -9223372036854775808,
      'local x = 0x8000000000000000; return x - 1': 9223372036854775807,
      'local x = 9223372036854775807; local y = 2; return x * y': -2,
      'local x = 0x8000000000000000; local y = -1; return x // y':
          -9223372036854775808,
      'local x = 0x8000000000000000; local y = -1; return x % y': 0,
      'local x = -5; local y = 3; return x // y': -2,
      'local x = 5; local y = -3; return x % y': -1,
      'local x = 5; local y = 2; return x / y': 2.5,
      'local x = 5; local y = 2.5; return x + y': 7.5,
      'local x = 2; local y = 3; return x ^ y': 8.0,
      'local x = 1.0000000000000002; local y = 3196577161301000000; return x ^ y':
          double.infinity,
    };
    for (final entry in cases.entries) {
      final result = session.executeBytecode(
        Uint8List.fromList(pipeline.compileSource(entry.key).serializedBytes),
      );
      expect(result, entry.value, reason: entry.key);
      expect(
        result,
        entry.value is int ? isA<int>() : isA<double>(),
        reason: entry.key,
      );
    }
  });

  test('clears exact integer result across errors and source execution', () {
    final pipeline = CompilePipeline(
      config: CompilePipelineConfig.luaBytecodeOptimized(),
    );
    final session = NativeLuaSession();
    addTearDown(session.close);
    final bytes = Uint8List.fromList(
      pipeline.compileSource('return 9223372036854775807').serializedBytes,
    );
    expect(session.executeBytecode(bytes), 9223372036854775807);
    expect(session.execute('return 7'), allOf(isA<double>(), 7.0));
    expect(session.executeBytecode(bytes), 9223372036854775807);
    expect(
      () => session.executeBytecode(Uint8List(0)),
      throwsA(isA<NativeLuaException>()),
    );
    expect(
      session.executeBytecode(
        Uint8List.fromList(pipeline.compileSource('return').serializedBytes),
      ),
      isNull,
    );
    expect(session.executeBytecode(bytes), 9223372036854775807);
  });
}

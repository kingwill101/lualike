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

  test('events fixture finishes and returns its declared result', () {
    final session = NativeLuaSession();
    addTearDown(session.close);
    expect(
      session.executeBytecode(
        File('test/fixtures/checked_in_events.luac').readAsBytesSync(),
      ),
      12,
    );
  });

  test('metamethod calls preserve arity ordering and protected errors', () {
    final session = NativeLuaSession();
    addTearDown(session.close);
    for (final source in [
      'local t=setmetatable({}, {__call=function(self,...) assert(self~=nil); return ... end}); local a,b,c=t(1,nil,3); return a==1 and b==nil and c==3',
      'local t={}; setmetatable(t,{__call=t}); local ok,e=pcall(t); return not ok and e=="\'__call\' chain too long"',
      'local marker={}; local t=setmetatable({}, {__newindex=function() error(marker) end}); local ok,e=pcall(function() t.x=1 end); return not ok and e==marker',
      'local fallback={}; local t=setmetatable({x=1}, {__newindex=fallback}); t.x=2; t.y=3; return t.x==2 and rawget(t,"y")==nil and fallback.y==3',
      'local t=setmetatable({}, {__newindex=function(t,k,v) collectgarbage(); rawset(t,k,v) end}); t.x=42; return t.x==42',
      'local t={}; setmetatable(t,{__newindex=t}); local ok,e=pcall(function() t.x=1 end); return not ok and string.find(e,"chain too long",1,true)~=nil',
      'local t=setmetatable({}, {__add=function(a,b) return b,99 end}); return select("#",t+42)==1 and t+42==42',
      'local a=setmetatable({}, {__add=false}); local b=setmetatable({}, {__add=function() return 42 end}); return not pcall(function() return a+b end)',
    ]) {
      expect(session.executeBytecode(compile(source)), isTrue, reason: source);
    }
  });

  test('raw operations bypass metamethods and formatting uses tostring', () {
    final session = NativeLuaSession();
    addTearDown(session.close);
    for (final source in [
      'local t=setmetatable({1,2,3},{__len=function(a,b) assert(a==b); return 42 end}); return #t==42 and rawlen(t)==3',
      'local a=setmetatable({}, {__eq=function() return true end}); local b={}; return a==b and not rawequal(a,b) and rawequal(a,a)',
      'local a=setmetatable({}, {__eq=function() error("identity must bypass eq") end}); return a==a',
      'local t=setmetatable({}, {__tostring=function(v) collectgarbage(); return "named" end}); return tostring(t)=="named" and string.format("%s",t)=="named"',
      'local t=setmetatable({}, {__tostring=function() return 42 end}); return not pcall(tostring,t)',
      'return rawlen("a\\0b")==3 and not pcall(rawlen,io.stdin)',
    ]) {
      expect(session.executeBytecode(compile(source)), isTrue, reason: source);
    }
  });

  test('primitive metatables remain rooted and can be removed', () {
    final session = NativeLuaSession();
    addTearDown(session.close);
    for (final source in [
      'local mt={__len=function() return 42 end}; assert(debug.setmetatable(1,mt)==1); collectgarbage(); assert(getmetatable(1.5)==mt and #3.5==42); debug.setmetatable(0,nil); return getmetatable(1)==nil',
      'local mt={__index=function(a,b) return b end}; debug.setmetatable(false,mt); collectgarbage(); assert((true).x=="x"); debug.setmetatable(true,nil); return getmetatable(false)==nil',
      'local mt={__add=function(a,b) return 42 end}; debug.setmetatable(nil,mt); collectgarbage(); assert(nil+1==42 and 1+nil==42); debug.setmetatable(nil,nil); return getmetatable(nil)==nil',
      'local t=setmetatable({}, {__metatable=false}); assert(getmetatable(t)==false); assert(not pcall(setmetatable,t,nil)); return debug.setmetatable(t,nil)==t and getmetatable(t)==nil',
      'return type(io.stdin)=="userdata" and io.type(io.stdin)=="file" and io.type({})==nil and rawequal(io.stdin,io.stdin)',
      'local mt={__index=function() return 42 end}; debug.setmetatable(io.stdin,mt); collectgarbage(); assert(io.stdin.answer==42); debug.setmetatable(io.stdin,nil); return io.type(io.stdin)=="file"',
    ]) {
      expect(session.executeBytecode(compile(source)), isTrue, reason: source);
    }
  });

  test('comparison and concatenation preserve Lua metamethod rules', () {
    final session = NativeLuaSession();
    addTearDown(session.close);
    for (final source in [
      'local a=setmetatable({}, {__lt=function(x,y) collectgarbage(); return true end}); return a<1 and 1>a',
      'local a=setmetatable({}, {__lt=function() return true end}); return not pcall(function() return a<=1 end)',
      'local a=setmetatable({}, {__lt=function() return false end}); return not pcall(function() return 1<=a end)',
      'local calls={}; local mt={__concat=function(a,b) calls[#calls+1]=a; collectgarbage(); return b end}; local t=setmetatable({},mt); return 1 .. 2 .. t==t and calls[1]==2 and calls[2]==1',
      'local t=setmetatable({}, {__concat=function(a,b) return a end}); return t .. "x"==t',
      'local s="9007199254740993"; return math.type(s+0)=="integer" and s+0==9007199254740993 and math.type(-s)=="integer"',
    ]) {
      expect(session.executeBytecode(compile(source)), isTrue, reason: source);
    }
  });

  test('primitive metatables survive without Lua variable roots', () {
    for (final (install, probe) in [
      (
        'debug.setmetatable(1,{__len=function() return 42 end})',
        'local n=#2.5; debug.setmetatable(0,nil); return n==42',
      ),
      (
        'debug.setmetatable(false,{__index=function() return 42 end})',
        'local n=(true).answer; debug.setmetatable(false,nil); return n==42',
      ),
      (
        'debug.setmetatable(nil,{__add=function() return 42 end})',
        'local n=nil+1; debug.setmetatable(nil,nil); return n==42',
      ),
      (
        'debug.setmetatable(print,{__index=function() return 42 end})',
        'local n=print.answer; debug.setmetatable(print,nil); return n==42',
      ),
    ]) {
      final session = NativeLuaSession();
      try {
        session.executeBytecode(compile(install), discardResult: true);
        expect(
          session.executeBytecode(compile('collectgarbage(); $probe')),
          isTrue,
          reason: install,
        );
      } finally {
        session.close();
      }
    }
  });

  test('mixed concatenation joins primitive runs without quadratic copies', () {
    final session = NativeLuaSession();
    addTearDown(session.close);
    final operands = List.filled(64, 'chunk').join(' .. ');
    expect(
      session.executeBytecode(
        compile(
          'chunk=string.rep("x",32768); '
          'local t=setmetatable({}, {__concat=function() return "" end}); '
          'local result=$operands .. t; return #result==63*32768',
        ),
      ),
      isTrue,
    );
  });
}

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

  test('native indexed stores evaluate and snapshot targets before RHS', () {
    final session = NativeLuaSession();
    addTearDown(session.close);
    for (final source in [
      'events=""; a={}; receiver=function() events=events.."r"; return a end; key=function() events=events.."k"; return "x" end; value=function() events=events.."v"; return 7 end; assert(load("receiver()[key()]=value()"))(); return events=="rkv" and a.x==7',
      'old={}; replacement={}; target=old; index="before"; rhs=function() target=replacement; index="after"; return 42 end; assert(load("target[index]=rhs()"))(); return old.before==42 and replacement.after==nil',
      'old={}; replacement={}; target=old; rhs=function() target=replacement; return 42 end; assert(load("target.answer=rhs()"))(); return old.answer==42 and replacement.answer==nil',
      'return assert(load("local old=_ENV; change=function() _ENV={}; return 42 end; answer=change(); return old.answer==nil and _ENV.answer==42",nil,"t",{}))()',
      'return assert(load("local _ENV={target={}}; target.answer=42; return target.answer"))()==42',
      'marker={}; target=setmetatable({}, {__newindex=function() collectgarbage(); error(marker) end}); local f=assert(load("target.answer=42")); local ok,e=pcall(f); return not ok and e==marker',
    ]) {
      expect(session.executeBytecode(compile(source)), isTrue, reason: source);
    }
  });

  test(
    'native calls reuse argument temporaries while a store target is live',
    () {
      final session = NativeLuaSession();
      addTearDown(session.close);
      session.executeBytecode(
        compile('countArgs=function(...) return select("#",...) end'),
      );
      final locals = List.generate(180, (i) => 'local v$i=$i;').join();
      final args = List.generate(60, (i) => '$i').join(',');
      final source = '$locals answer=countArgs($args); return answer';
      expect(
        session.executeBytecode(compile('return assert(load([[$source]]))()')),
        60,
      );
    },
  );
}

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

  test('native string.format handles flags precision and integer bases', () {
    final session = NativeLuaSession();
    addTearDown(session.close);
    expect(
      session.executeBytecode(
        compile('''
        return string.format("%+08d|%#x|%#o|%.4d|%u",
          31501, 100, 10, -3, -1)
          == "+0031501|0x64|012|-0003|18446744073709551615"
      '''),
      ),
      isTrue,
    );
  });

  test('native string.format supports exponent and general float forms', () {
    final session = NativeLuaSession();
    addTearDown(session.close);
    expect(
      session.executeBytecode(
        compile('''
        local e=string.format("%.2e", 12)
        local E=string.format("%.2E", 12)
        local g=string.format("%.3g", 12)
        return e=="1.20e+01" and E=="1.20E+01" and g=="12"
          and string.format("%+.3G",1.5)=="+1.5"
          and tonumber(string.format("%a",0.1))==0.1
      '''),
      ),
      isTrue,
    );
  });

  test('native string.format %q round-trips non-string literals', () {
    final session = NativeLuaSession();
    addTearDown(session.close);
    expect(
      session.executeBytecode(
        compile('''
        local function check(v)
          local literal=string.format("%q",v)
          local loaded=assert(load("return "..literal))()
          return v==loaded and math.type(v)==math.type(loaded)
        end
        assert(check(math.maxinteger), "maxinteger")
        assert(check(math.mininteger), "mininteger")
        assert(check(math.pi), "pi")
        assert(check(0.1), "fraction")
        assert(check(true), "true")
        assert(check(false), "false")
        assert(check(nil), "nil")
        assert(check(math.huge), "infinity")
        assert(check(-math.huge), "negative infinity")
        assert(string.format("%q",0/0)=="(0/0)", "nan")
        assert(not pcall(string.format,"%q",{}), "table diagnostic")
        return true
      '''),
      ),
      isTrue,
    );
  });

  test('native string.format diagnoses unsupported conversions', () {
    final session = NativeLuaSession();
    addTearDown(session.close);
    expect(
      session.executeBytecode(
        compile('''
        local ok,err=pcall(string.format, "%z", 1)
        return not ok and string.find(err, "format", 1, true)~=nil
      '''),
      ),
      isTrue,
    );
  });
}

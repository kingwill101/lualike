import 'package:lualike/lualike.dart';
import 'package:lualike/src/lua_bytecode/instruction.dart';
import 'package:lualike/src/lua_bytecode/instruction_analysis.dart';
import 'package:lualike/src/lua_bytecode/opcode.dart';
import 'package:lualike/src/lua_bytecode/parser.dart';
import 'package:test/test.dart';

void main() {
  LuaBytecodeInstructionWord word(Opcode opcode, {bool k = false}) =>
      LuaBytecodeInstructionWord.abc(
        opcode: opcode.code,
        a: 2,
        b: 4,
        c: 6,
        k: k,
      );

  test('Lua source operands distinguish A reads from destinations', () {
    for (final opcode in [Opcode.test, Opcode.return1, Opcode.errNNil]) {
      expect(word(opcode).readsRegister(2), isTrue, reason: '$opcode');
      expect(word(opcode).readsRegister(4), isFalse, reason: '$opcode');
    }
    for (final opcode in [Opcode.eq, Opcode.lt, Opcode.le]) {
      expect(word(opcode).readsRegister(2), isTrue);
      expect(word(opcode).readsRegister(4), isTrue);
      expect(word(opcode).readsRegister(6), isFalse);
    }
  });

  test('table stores and companions distinguish constants from registers', () {
    for (final opcode in [
      Opcode.setTabUp,
      Opcode.setTable,
      Opcode.setI,
      Opcode.setField,
    ]) {
      expect(word(opcode).readsRegister(6), isTrue);
      expect(word(opcode, k: true).readsRegister(6), isFalse);
    }
    expect(word(Opcode.setTabUp).readsRegister(2), isFalse);
    expect(word(Opcode.setField).readsRegister(4), isFalse);
    expect(word(Opcode.mmBin).readsRegister(4), isTrue);
    expect(word(Opcode.mmBinI).readsRegister(4), isFalse);
    expect(word(Opcode.mmBinK).readsRegister(4), isFalse);
    expect(word(Opcode.concat).readsRegister(2), isTrue);
    expect(word(Opcode.concat).readsRegister(5), isTrue);
    expect(word(Opcode.concat).readsRegister(6), isFalse);
  });

  test('peephole preserves the definition read by a short-circuit TEST', () {
    final bytes = CompilePipeline(
      config: CompilePipelineConfig.luaBytecodeOptimized(),
    ).compileSource('local x = false; return x or 42').serializedBytes;
    final code = const LuaBytecodeParser().parse(bytes).mainPrototype.code;
    final testPc = code.indexWhere((w) => w.opcode == Opcode.test);
    expect(testPc, greaterThan(0));
    final register = code[testPc].a;
    expect(
      code
          .take(testPc)
          .any((w) => w.opcode == Opcode.loadFalse && w.a == register),
      isTrue,
    );
  });
}

import 'package:lualike/src/lua_bytecode/chunk.dart';
import 'package:lualike/src/lua_bytecode/instruction.dart';
import 'package:lualike/src/lua_bytecode/opcode.dart';
import 'package:lualike/src/lua_bytecode/peephole_pass.dart';
import 'package:test/test.dart';

void main() {
  final load = LuaBytecodeInstructionWord.abc(
    opcode: Opcode.loadTrue.code,
    a: 5,
    b: 0,
    c: 0,
  );
  final move = LuaBytecodeInstructionWord.abc(
    opcode: Opcode.move.code,
    a: 6,
    b: 5,
    c: 0,
  );
  final ret = LuaBytecodeInstructionWord.abc(
    opcode: Opcode.return0.code,
    a: 0,
    b: 0,
    c: 0,
  );
  List<Opcode> optimize(List<LuaBytecodeInstructionWord> code) {
    final chunk = LuaBytecodeBinaryChunk(
      header: const LuaBytecodeChunkHeader.official(),
      rootUpvalueCount: 0,
      mainPrototype: LuaBytecodePrototype(
        lineDefined: 0,
        lastLineDefined: 0,
        parameterCount: 0,
        flags: 0,
        maxStackSize: 7,
        code: code,
      ),
    );
    return LuaBytecodePeepholePass().optimize(chunk).mainPrototype.opcodesByPc;
  }

  for (final opcode in [Opcode.jmp, Opcode.forPrep, Opcode.tForPrep]) {
    test('keeps MOVE targeted by forward ${opcode.name}', () {
      final branch = opcode == Opcode.jmp
          ? LuaBytecodeInstructionWord.sj(opcode: opcode.code, sJ: 1)
          : LuaBytecodeInstructionWord.abx(
              opcode: opcode.code,
              a: 0,
              bx: opcode == Opcode.forPrep ? 0 : 1,
            );
      expect(optimize([branch, load, move, ret]), [
        opcode,
        Opcode.loadTrue,
        Opcode.move,
        Opcode.return0,
      ]);
    });
  }
  for (final opcode in [Opcode.forLoop, Opcode.tForLoop]) {
    test('keeps MOVE targeted by backward ${opcode.name}', () {
      final branch = LuaBytecodeInstructionWord.abx(
        opcode: opcode.code,
        a: 0,
        bx: 3,
      );
      expect(optimize([load, move, load, branch, ret]), [
        Opcode.loadTrue,
        Opcode.move,
        Opcode.loadTrue,
        opcode,
        Opcode.return0,
      ]);
    });
  }
  test('removing a fallthrough jump still permits a later load fold', () {
    final jump = LuaBytecodeInstructionWord.sj(opcode: Opcode.jmp.code, sJ: 0);
    expect(optimize([jump, load, move, ret]), [
      Opcode.loadTrue,
      Opcode.return0,
    ]);
  });
}

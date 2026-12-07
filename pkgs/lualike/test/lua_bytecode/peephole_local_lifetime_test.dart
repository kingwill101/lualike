import 'package:lualike/src/lua_bytecode/chunk.dart';
import 'package:lualike/src/lua_bytecode/instruction.dart';
import 'package:lualike/src/lua_bytecode/opcode.dart';
import 'package:lualike/src/lua_bytecode/peephole_pass.dart';
import 'package:test/test.dart';

void main() {
  test(
    'remaps local lifetimes across removed instructions and the code end',
    () {
      final nop = LuaBytecodeInstructionWord.sj(opcode: Opcode.jmp.code, sJ: 0);
      final ret = LuaBytecodeInstructionWord.abc(
        opcode: Opcode.return0.code,
        a: 0,
        b: 0,
        c: 0,
      );
      final chunk = LuaBytecodeBinaryChunk(
        header: const LuaBytecodeChunkHeader.official(),
        rootUpvalueCount: 0,
        mainPrototype: LuaBytecodePrototype(
          lineDefined: 0,
          lastLineDefined: 0,
          parameterCount: 0,
          flags: 0,
          maxStackSize: 2,
          code: [nop, ret, nop, ret],
          localVariables: const [
            LuaBytecodeLocalVariableDebugInfo(
              name: 'whole',
              startPc: 0,
              endPc: 4,
              register: 0,
            ),
            LuaBytecodeLocalVariableDebugInfo(
              name: 'first',
              startPc: 1,
              endPc: 2,
              register: 1,
            ),
            LuaBytecodeLocalVariableDebugInfo(
              name: 'empty',
              startPc: 2,
              endPc: 3,
              register: 1,
            ),
            LuaBytecodeLocalVariableDebugInfo(
              name: 'outside',
              startPc: -1,
              endPc: 6,
            ),
          ],
        ),
      );
      final result = LuaBytecodePeepholePass().optimize(chunk).mainPrototype;
      expect(result.code.length, 2);
      expect(
        [
          for (final local in result.localVariables)
            (local.name, local.startPc, local.endPc, local.register),
        ],
        [
          ('whole', 0, 2, 0),
          ('first', 0, 1, 1),
          ('empty', 1, 1, 1),
          ('outside', 0, 4, null),
        ],
      );
    },
  );
}

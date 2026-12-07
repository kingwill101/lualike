@Tags(['ir'])
library;

import 'package:lualike/src/ir/chunk_builder.dart';
import 'package:lualike/src/ir/instruction.dart';
import 'package:lualike/src/ir/opcode.dart';
import 'package:lualike/src/ir/prototype.dart';
import 'package:lualike/src/ir/ssa_dead_code_pass.dart';
import 'package:test/test.dart';

void main() {
  for (final opcode in [
    LualikeIrOpcode.getTabUp,
    LualikeIrOpcode.getTable,
    LualikeIrOpcode.getI,
    LualikeIrOpcode.getField,
    LualikeIrOpcode.selfOp,
  ]) {
    test(
      'preserves unused ${opcode.name} because lookup can invoke __index',
      () {
        final lookup = ABCInstruction(opcode: opcode, a: 2, b: 0, c: 1);
        final builder =
            LualikeIrPrototypeBuilder(registerCount: 4, paramCount: 2)
              ..addConstant(const ShortStringConstant("t"))
              ..addConstant(const ShortStringConstant("key"))
              ..upvalueDescriptors.add(
                const LualikeIrUpvalueDescriptor(inStack: 0, index: 0),
              )
              ..addInstruction(lookup)
              ..addInstruction(
                const ABCInstruction(
                  opcode: LualikeIrOpcode.return0,
                  a: 0,
                  b: 0,
                  c: 0,
                ),
              );
        final optimized = eliminateDeadCode(builder.build());
        expect(optimized.instructions, contains(same(lookup)));
      },
    );
  }
}

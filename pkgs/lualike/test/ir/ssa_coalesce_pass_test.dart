@Tags(['ir'])
library;

import 'package:lualike/src/ir/chunk_builder.dart';
import 'package:lualike/src/ir/instruction.dart';
import 'package:lualike/src/ir/opcode.dart';
import 'package:lualike/src/ir/ssa_coalesce_pass.dart';
import 'package:test/test.dart';

void main() {
  const move = ABCInstruction(opcode: LualikeIrOpcode.move, a: 0, b: 2, c: 0);
  const ret = ABCInstruction(opcode: LualikeIrOpcode.ret, a: 0, b: 2, c: 0);

  test(
    'a positional return operand leaves its source MOVE at a fixed point',
    () {
      final prototype =
          (LualikeIrPrototypeBuilder(registerCount: 3)
                ..addInstruction(move)
                ..addInstruction(ret))
              .build();
      expect(coalesceRegisters(prototype), same(prototype));
    },
  );

  test('an unchanged positional return still permits child coalescing', () {
    final parent = LualikeIrPrototypeBuilder(registerCount: 3)
      ..addInstruction(move)
      ..addInstruction(ret);
    parent.createChild().builder
      ..registerCount = 1
      ..addInstruction(
        const ABCInstruction(opcode: LualikeIrOpcode.move, a: 0, b: 0, c: 0),
      )
      ..addInstruction(ret);
    final result = coalesceRegisters(parent.build());
    expect(result.instructions, [move, ret]);
    expect(result.prototypes.single.instructions, [ret]);
    expect(coalesceRegisters(result), same(result));
  });
}

@TestOn('!browser')
@Tags(['ir'])
library;

import 'package:lualike/src/ir/instruction.dart';
import 'package:lualike/src/ir/opcode.dart';
import 'package:lualike/src/ir/prototype.dart';
import 'package:lualike/src/ir/ssa_escape_pass.dart';
import 'package:test/test.dart';

LualikeIrPrototype _prototype({
  required int registerCount,
  required List<LualikeIrInstruction> instructions,
  List<LualikeIrUpvalueDescriptor> upvalues = const [],
  List<LualikeIrPrototype> children = const [],
}) {
  return LualikeIrPrototype(
    registerCount: registerCount,
    paramCount: 0,
    isVararg: false,
    upvalueDescriptors: upvalues,
    instructions: instructions,
    constants: const [ShortStringConstant('field')],
    prototypes: children,
    lineDefined: 0,
    lastLineDefined: 0,
    registerConstFlags: List<bool>.filled(registerCount, false),
    constSealPoints: const {},
  );
}

void main() {
  group('SSA escape analysis', () {
    for (final store in [LualikeIrOpcode.setField, LualikeIrOpcode.setI]) {
      test('preserves constant operands when replacing ${store.name}', () {
        final prototype = _prototype(
          registerCount: 1,
          instructions: [
            const ABCInstruction(
              opcode: LualikeIrOpcode.newTable,
              a: 0,
              b: 0,
              c: 0,
            ),
            ABCInstruction(opcode: store, a: 0, b: 0, c: 0, k: true),
          ],
        );
        final write =
            replaceScalars(prototype).instructions.last as ABxInstruction;
        expect(write.opcode, LualikeIrOpcode.loadK);
        expect(write.a, 1);
        expect(write.bx, 0);
      });
    }

    test('propagates escape through cyclic stores in reverse order', () {
      final prototype = _prototype(
        registerCount: 6,
        instructions: [
          for (var reg = 0; reg < 4; reg++)
            ABCInstruction(
              opcode: LualikeIrOpcode.newTable,
              a: reg,
              b: 0,
              c: 0,
            ),
          const ABCInstruction(
            opcode: LualikeIrOpcode.setField,
            a: 2,
            b: 0,
            c: 1,
          ),
          const ABCInstruction(
            opcode: LualikeIrOpcode.setField,
            a: 1,
            b: 0,
            c: 2,
          ),
          const ABCInstruction(
            opcode: LualikeIrOpcode.setField,
            a: 0,
            b: 0,
            c: 1,
          ),
          const ABCInstruction(
            opcode: LualikeIrOpcode.setField,
            a: 3,
            b: 0,
            c: 4,
          ),
          const ABCInstruction(
            opcode: LualikeIrOpcode.return1,
            a: 0,
            b: 0,
            c: 0,
          ),
        ],
      );

      final code = replaceScalars(prototype).instructions;
      expect(
        code.take(3).map((inst) => inst.opcode),
        everyElement(LualikeIrOpcode.newTable),
      );
      expect(code[3].opcode, LualikeIrOpcode.loadNil);
      expect(code[7].opcode, LualikeIrOpcode.move);
    });

    for (final (opcode, b, kept) in [
      (LualikeIrOpcode.call, 2, [1, 2]),
      (LualikeIrOpcode.tailCall, 0, [1, 2, 3]),
      (LualikeIrOpcode.ret, 1, <int>[]),
      (LualikeIrOpcode.ret, 3, [1, 2]),
      (LualikeIrOpcode.ret, 0, [1, 2, 3]),
    ]) {
      test(
        'keeps only table registers in the ${opcode.name} window for B=$b',
        () {
          final prototype = _prototype(
            registerCount: 5,
            instructions: [
              for (var reg = 0; reg < 4; reg++) ...[
                ABCInstruction(
                  opcode: LualikeIrOpcode.newTable,
                  a: reg,
                  b: 0,
                  c: 0,
                ),
                ABCInstruction(
                  opcode: LualikeIrOpcode.setField,
                  a: reg,
                  b: 0,
                  c: 4,
                ),
              ],
              ABCInstruction(opcode: opcode, a: 1, b: b, c: 1),
            ],
          );
          final code = replaceScalars(prototype).instructions;
          expect([
            for (var reg = 0; reg < 4; reg++)
              if (code[2 * reg].opcode == LualikeIrOpcode.newTable) reg,
          ], kept);
        },
      );
    }

    test('keeps a table copied through MOVE', () {
      final prototype = _prototype(
        registerCount: 3,
        instructions: const [
          ABCInstruction(opcode: LualikeIrOpcode.newTable, a: 0, b: 0, c: 0),
          ABCInstruction(opcode: LualikeIrOpcode.setField, a: 0, b: 0, c: 1),
          ABCInstruction(opcode: LualikeIrOpcode.move, a: 2, b: 0, c: 0),
          ABCInstruction(opcode: LualikeIrOpcode.return1, a: 2, b: 0, c: 0),
        ],
      );

      final optimized = replaceScalars(prototype);

      expect(optimized.instructions.first.opcode, LualikeIrOpcode.newTable);
      expect(optimized.instructions[1].opcode, LualikeIrOpcode.setField);
    });

    test('keeps a table captured by a child prototype', () {
      final child = _prototype(
        registerCount: 1,
        instructions: const [
          ABCInstruction(opcode: LualikeIrOpcode.return0, a: 0, b: 0, c: 0),
        ],
        upvalues: const [LualikeIrUpvalueDescriptor(inStack: 1, index: 0)],
      );
      final prototype = _prototype(
        registerCount: 3,
        children: [child],
        instructions: const [
          ABCInstruction(opcode: LualikeIrOpcode.newTable, a: 0, b: 0, c: 0),
          ABCInstruction(opcode: LualikeIrOpcode.setField, a: 0, b: 0, c: 1),
          ABxInstruction(opcode: LualikeIrOpcode.closure, a: 2, bx: 0),
          ABCInstruction(opcode: LualikeIrOpcode.return0, a: 0, b: 0, c: 0),
        ],
      );

      final optimized = replaceScalars(prototype);

      expect(optimized.instructions.first.opcode, LualikeIrOpcode.newTable);
      expect(optimized.instructions[1].opcode, LualikeIrOpcode.setField);
    });

    test('keeps an environment table read by CHECKGLOBAL', () {
      final prototype = _prototype(
        registerCount: 2,
        instructions: const [
          ABCInstruction(opcode: LualikeIrOpcode.newTable, a: 0, b: 0, c: 0),
          ABCInstruction(opcode: LualikeIrOpcode.setField, a: 0, b: 0, c: 1),
          ABxInstruction(opcode: LualikeIrOpcode.checkGlobal, a: 0, bx: 0),
          ABCInstruction(opcode: LualikeIrOpcode.return0, a: 0, b: 0, c: 0),
        ],
      );

      final optimized = replaceScalars(prototype);

      expect(optimized.instructions.first.opcode, LualikeIrOpcode.newTable);
      expect(optimized.instructions[1].opcode, LualikeIrOpcode.setField);
    });
  });
}

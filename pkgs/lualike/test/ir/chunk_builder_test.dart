import 'package:lualike/src/ir/chunk_builder.dart';
import 'package:lualike/src/ir/instruction.dart';
import 'package:lualike/src/ir/opcode.dart';
import 'package:test/test.dart';

void main() {
  test(
    'indexed reads reflect jump patches and earlier snapshots stay stable',
    () {
      final builder = LualikeIrPrototypeBuilder();
      const placeholder = AsJInstruction(opcode: LualikeIrOpcode.jmp, sJ: 0);
      const patched = AsJInstruction(opcode: LualikeIrOpcode.jmp, sJ: 1);

      expect(builder.instructionCount, 0);
      expect(() => builder.instructionAt(0), throwsRangeError);
      final pc = builder.addInstruction(placeholder);
      final snapshot = builder.instructions;
      builder.addInstruction(placeholder);
      builder.replaceInstruction(pc, patched);

      expect(builder.instructionCount, 2);
      expect(builder.instructionAt(pc), same(patched));
      expect(builder.instructionAt(1), same(placeholder));
      expect(snapshot, [placeholder]);
      expect(() => snapshot.clear(), throwsUnsupportedError);
    },
  );
}

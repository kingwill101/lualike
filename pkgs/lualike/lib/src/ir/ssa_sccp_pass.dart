/// Propagates integer constants in straight-line IR and folds arithmetic.
library;

import '../lua_bytecode/instruction.dart';
import 'control_flow.dart';
import 'instruction.dart';
import 'opcode.dart';
import 'prototype.dart';

LualikeIrPrototype runSccp(LualikeIrPrototype prototype) {
  final code = List.of(prototype.instructions);
  var changed = false;
  for (final block in LualikeIrControlFlowGraph.fromPrototype(
    prototype,
  ).blocks) {
    // Facts are about physical registers *at this PC*. A different incoming
    // edge or a subsequent reuse of the register need not supply this value.
    final constants = <int, int>{};
    for (final pc in block.instructionPcs) {
      final inst = code[pc];
      if (inst is AsBxInstruction && inst.opcode == LualikeIrOpcode.loadI) {
        constants[inst.a] = inst.sBx;
        continue;
      }
      if (inst is ABCInstruction) {
        final left = constants[inst.b];
        final right = constants[inst.c];
        if (inst.opcode == LualikeIrOpcode.move) {
          if (left != null) {
            constants[inst.a] = left;
          } else {
            constants.remove(inst.a);
          }
          continue;
        }
        if (left != null && right != null) {
          final value = switch (inst.opcode) {
            LualikeIrOpcode.add => left + right,
            LualikeIrOpcode.sub => left - right,
            LualikeIrOpcode.mul => left * right,
            _ => null,
          };
          if (value != null) {
            constants[inst.a] = value;
            const limit = LuaBytecodeInstructionLayout.offsetSBx;
            if (value >= -limit && value <= limit) {
              code[pc] = AsBxInstruction(
                opcode: LualikeIrOpcode.loadI,
                a: inst.a,
                sBx: value,
              );
              changed = true;
            }
            continue;
          }
        }
      }
      // Other operations may write a register range or call a metamethod
      // that updates a captured local.
      constants.clear();
    }
  }
  final children = [for (final child in prototype.prototypes) runSccp(child)];
  if (!changed &&
      !children.indexed.any((e) => e.$2 != prototype.prototypes[e.$1])) {
    return prototype;
  }
  return LualikeIrPrototype(
    instructions: code,
    constants: prototype.constants,
    registerCount: prototype.registerCount,
    paramCount: prototype.paramCount,
    isVararg: prototype.isVararg,
    namedVarargRegister: prototype.namedVarargRegister,
    upvalueDescriptors: prototype.upvalueDescriptors,
    prototypes: children,
    lineDefined: prototype.lineDefined,
    lastLineDefined: prototype.lastLineDefined,
    debugInfo: prototype.debugInfo,
    registerConstFlags: prototype.registerConstFlags,
    constSealPoints: prototype.constSealPoints,
  );
}

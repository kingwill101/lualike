/// Register coalescing pass for the lualike IR.
///
/// Eliminates `MOVE dst, src` by renaming later uses of `dst` to `src` when
/// safe, then deleting dead moves. Reduces instruction count and pressure.
///
/// ## Critical safety rules (do not regress)
///
/// ### Multi-register windows
///
/// Lua `CALL` / `RETURN` / `CONCAT` / `SETLIST` use **register ranges**, not
/// just the B/C fields. Example: `CALL A B C` with `B == 3` reads
/// `R(A)`, `R(A+1)`, `R(A+2)` as callee + two args.
///
/// GVN often turns a second identical `LOADI 1` into `MOVE R4, R3` so both
/// call args hold the same constant. Coalesce **must not** delete that MOVE
/// just because field-level B/C don't mention R4 — otherwise
/// `debug.getlocal(1, 1)` loses its second argument and returns nil.
///
/// [_readsReg] therefore checks multi-register windows, and coalescing aborts
/// when src and dst are both live as distinct operands of the same later op.
///
/// ### Short-circuit `and` / `or` (control-flow merges)
///
/// The IR compiler lowers `x or y` as:
/// ```
/// MOVE t, x
/// TEST t
/// JMP skip          -- truthy: keep t == x
/// <write y into t>  -- falsy only
/// skip:
/// use t
/// ```
/// Linear scan that treats the falsy-path write as killing `t` will delete the
/// seed MOVE while the join still reads `t` on the truthy path — `local pad =
/// inset or 0` then yields nil when `inset` is truthy (snake demo drawCell).
/// Branch instructions are barriers: a write to `dst` after a JMP does not
/// prove the seed MOVE is dead.
library;

import 'control_flow.dart';
import 'instruction.dart';
import 'instruction_compact.dart';
import 'opcode.dart';
import 'prototype.dart';

/// Coalesces register-to-register MOVEs in [prototype] and nested protos.
///
/// Runs a bounded number of iterations until a fixed point.
LualikeIrPrototype coalesceRegisters(LualikeIrPrototype prototype) {
  var current = prototype;
  for (var iter = 0; iter < 10; iter++) {
    final result = _runCoalesceOnce(current);
    if (result == null) {
      return current;
    }
    current = result;
  }
  return current;
}

/// Whether [inst] may transfer control so later writes do not dominate.
///
/// Used as a conservative barrier for dead-MOVE elimination: after a branch,
/// a write to `dst` may execute on only one path.
bool _isBranch(LualikeIrInstruction inst) {
  return switch (inst.opcode) {
    LualikeIrOpcode.jmp ||
    LualikeIrOpcode.forPrep ||
    LualikeIrOpcode.forLoop ||
    LualikeIrOpcode.tForPrep ||
    LualikeIrOpcode.tForLoop => true,
    _ => false,
  };
}

bool _writesReg(LualikeIrInstruction inst, int reg) {
  if (reg < 0) return false;
  return inst.when(
    abc: (i) {
      switch (i.opcode) {
        case LualikeIrOpcode.jmp:
        case LualikeIrOpcode.close:
        case LualikeIrOpcode.tbc:
        case LualikeIrOpcode.ret:
        case LualikeIrOpcode.return1:
        case LualikeIrOpcode.return0:
        case LualikeIrOpcode.setTabUp:
        case LualikeIrOpcode.setTable:
        case LualikeIrOpcode.setI:
        case LualikeIrOpcode.setField:
        case LualikeIrOpcode.setList:
        case LualikeIrOpcode.test:
          // TEST only inspects R(A); it does not write.
          return false;
        case LualikeIrOpcode.tForCall:
          // TFORCALL writes loop vars to A+3 and beyond.
          // C encodes the number of loop variables.
          return reg >= i.a + 3 && reg < i.a + 3 + i.c;
        case LualikeIrOpcode.call:
        case LualikeIrOpcode.tailCall:
          // Results land at A..(A+C-2) when C > 1; open results when C == 0.
          if (i.c == 0) {
            return reg >= i.a;
          }
          if (i.c >= 2) {
            return reg >= i.a && reg <= i.a + i.c - 2;
          }
          return false;
        case LualikeIrOpcode.loadNil:
          return reg >= i.a && reg <= i.a + i.b;
        default:
          return i.a == reg;
      }
    },
    abx: (i) => i.a == reg,
    asbx: (i) {
      if (i.opcode == LualikeIrOpcode.forPrep ||
          i.opcode == LualikeIrOpcode.forLoop) {
        return reg >= i.a && reg <= i.a + 2;
      }
      if (i.opcode == LualikeIrOpcode.tForPrep) {
        return reg == i.a + 2 || reg == i.a + 3;
      }
      if (i.opcode == LualikeIrOpcode.tForLoop) {
        return false;
      }
      return i.a == reg;
    },
    ax: (_) => false,
    asj: (_) => false,
    avbc: (i) => i.a == reg,
  );
}

/// Whether [inst] reads [reg], a validated MOVE operand within the frame.
bool _readsReg(LualikeIrInstruction inst, int reg) {
  if (inst is AsBxInstruction) {
    return switch (inst.opcode) {
      LualikeIrOpcode.forPrep ||
      LualikeIrOpcode.forLoop ||
      LualikeIrOpcode.tForPrep => reg >= inst.a && reg <= inst.a + 2,
      LualikeIrOpcode.tForLoop => reg >= inst.a && reg <= inst.a + 3,
      _ => false,
    };
  }
  if (inst is! ABCInstruction) return false;
  switch (inst.opcode) {
    case LualikeIrOpcode.tForCall:
      return reg >= inst.a && reg <= inst.a + 2;
    case LualikeIrOpcode.call:
    case LualikeIrOpcode.tailCall:
      return reg == inst.a ||
          (reg > inst.a && (inst.b == 0 || reg < inst.a + inst.b));
    case LualikeIrOpcode.ret:
      return reg >= inst.a && (inst.b == 0 || reg < inst.a + inst.b - 1);
    case LualikeIrOpcode.concat:
      return reg >= inst.b && reg <= inst.c;
    case LualikeIrOpcode.setList:
      return reg == inst.a ||
          (reg > inst.a && (inst.b == 0 || reg <= inst.a + inst.b));
    case LualikeIrOpcode.setTable:
      return reg == inst.a || reg == inst.b || (!inst.k && reg == inst.c);
    case LualikeIrOpcode.setI:
    case LualikeIrOpcode.setField:
      return reg == inst.a || (!inst.k && reg == inst.c);
    case LualikeIrOpcode.setTabUp:
      return !inst.k && reg == inst.c;
    case LualikeIrOpcode.return1:
    case LualikeIrOpcode.return0:
    case LualikeIrOpcode.test:
      return reg == inst.a;
    case LualikeIrOpcode.getVarArg:
      return inst.c == reg;
    default:
      return (reg == inst.b && _bIsRegister(inst.opcode)) ||
          (reg == inst.c && _cIsRegister(inst.opcode));
  }
}

/// Whether field B of [opcode] is a register index (vs upval/Kst/count).
bool _bIsRegister(LualikeIrOpcode opcode) {
  return switch (opcode) {
    LualikeIrOpcode.move ||
    LualikeIrOpcode.unm ||
    LualikeIrOpcode.bnot ||
    LualikeIrOpcode.notOp ||
    LualikeIrOpcode.len ||
    LualikeIrOpcode.testSet ||
    LualikeIrOpcode.getTable ||
    LualikeIrOpcode.getI ||
    LualikeIrOpcode.getField ||
    LualikeIrOpcode.selfOp ||
    LualikeIrOpcode.setTable ||
    LualikeIrOpcode.add ||
    LualikeIrOpcode.sub ||
    LualikeIrOpcode.mul ||
    LualikeIrOpcode.mod ||
    LualikeIrOpcode.pow ||
    LualikeIrOpcode.div ||
    LualikeIrOpcode.idiv ||
    LualikeIrOpcode.band ||
    LualikeIrOpcode.bor ||
    LualikeIrOpcode.bxor ||
    LualikeIrOpcode.shl ||
    LualikeIrOpcode.shr ||
    LualikeIrOpcode.eq ||
    LualikeIrOpcode.lt ||
    LualikeIrOpcode.le ||
    LualikeIrOpcode.eqI ||
    LualikeIrOpcode.ltI ||
    LualikeIrOpcode.leI ||
    LualikeIrOpcode.gtI ||
    LualikeIrOpcode.geI ||
    LualikeIrOpcode.eqK ||
    LualikeIrOpcode.addI ||
    LualikeIrOpcode.subI ||
    LualikeIrOpcode.shlI ||
    LualikeIrOpcode.shrI ||
    LualikeIrOpcode.addK ||
    LualikeIrOpcode.subK ||
    LualikeIrOpcode.mulK ||
    LualikeIrOpcode.modK ||
    LualikeIrOpcode.powK ||
    LualikeIrOpcode.divK ||
    LualikeIrOpcode.idivK ||
    LualikeIrOpcode.bandK ||
    LualikeIrOpcode.borK ||
    LualikeIrOpcode.bxorK ||
    LualikeIrOpcode.concat => true,
    _ => false,
  };
}

/// Whether field C of [opcode] is a register index.
bool _cIsRegister(LualikeIrOpcode opcode) {
  return switch (opcode) {
    LualikeIrOpcode.getTable ||
    LualikeIrOpcode.setTable ||
    LualikeIrOpcode.setI ||
    LualikeIrOpcode.setField ||
    LualikeIrOpcode.setTabUp ||
    LualikeIrOpcode.setUpval ||
    LualikeIrOpcode.add ||
    LualikeIrOpcode.sub ||
    LualikeIrOpcode.mul ||
    LualikeIrOpcode.mod ||
    LualikeIrOpcode.pow ||
    LualikeIrOpcode.div ||
    LualikeIrOpcode.idiv ||
    LualikeIrOpcode.band ||
    LualikeIrOpcode.bor ||
    LualikeIrOpcode.bxor ||
    LualikeIrOpcode.shl ||
    LualikeIrOpcode.shr ||
    LualikeIrOpcode.eq ||
    LualikeIrOpcode.lt ||
    LualikeIrOpcode.le ||
    LualikeIrOpcode.concat => true,
    _ => false,
  };
}

LualikeIrInstruction _renameInstr(
  LualikeIrInstruction inst,
  int oldReg,
  int newReg,
) {
  // Multi-register windows are positional — do not partial-rename.
  if (inst case ABCInstruction(:final opcode)
      when opcode == LualikeIrOpcode.call ||
          opcode == LualikeIrOpcode.tailCall ||
          opcode == LualikeIrOpcode.ret ||
          opcode == LualikeIrOpcode.concat ||
          opcode == LualikeIrOpcode.setList ||
          opcode == LualikeIrOpcode.loadNil) {
    return inst;
  }

  return inst.when(
    abc: (i) {
      // Rename register *uses* only. A is a use for stores/calls/tests;
      // for MOVE/LOAD/GET/arith A is a def and must stay.
      var a = i.a;
      var b = i.b;
      var c = i.c;
      if (_aIsRegisterUse(i.opcode) && a == oldReg) {
        a = newReg;
      }
      if (_bIsRegister(i.opcode) && b == oldReg) {
        b = newReg;
      }
      if (_cIsRegister(i.opcode) && c == oldReg) {
        c = newReg;
      }
      if (a == i.a && b == i.b && c == i.c) {
        return inst;
      }
      return ABCInstruction(opcode: i.opcode, a: a, b: b, c: c, k: i.k);
    },
    abx: (_) => inst,
    asbx: (_) => inst,
    ax: (_) => inst,
    asj: (_) => inst,
    avbc: (_) => inst,
  );
}

/// Whether A is a source register use (not a destination def).
bool _aIsRegisterUse(LualikeIrOpcode opcode) {
  return switch (opcode) {
    LualikeIrOpcode.setTable ||
    LualikeIrOpcode.setI ||
    LualikeIrOpcode.setField ||
    LualikeIrOpcode.call ||
    LualikeIrOpcode.tailCall ||
    LualikeIrOpcode.ret ||
    LualikeIrOpcode.test ||
    LualikeIrOpcode.close ||
    LualikeIrOpcode.tbc ||
    LualikeIrOpcode.setList => true,
    _ => false,
  };
}

/// Registers named in IR debug locals — visible to `debug.getlocal`.
Set<int> _debugLocalRegisters(LualikeIrPrototype prototype) {
  final locals = prototype.debugInfo?.localNames;
  if (locals == null || locals.isEmpty) {
    return const <int>{};
  }
  return <int>{
    for (final local in locals)
      if (local.register case final reg? when reg >= 0) reg,
  };
}

LualikeIrPrototype? _runCoalesceOnce(LualikeIrPrototype prototype) {
  // Copy to mutable list — prototype.instructions may be unmodifiable
  final instructions = List<LualikeIrInstruction>.of(prototype.instructions);
  if (instructions.isEmpty) return null;
  final registerCount = prototype.registerCount;
  final leaders = LualikeIrControlFlowGraph.blockLeaders(instructions);
  final debugLocals = _debugLocalRegisters(prototype);
  var attemptedRename = false;
  var changed = false;

  // Scan each MOVE and try to forward it
  for (var i = 0; i < instructions.length; i++) {
    final inst = instructions[i];
    if (inst.opcode != LualikeIrOpcode.move) continue;
    if (inst is! ABCInstruction) continue;

    final dst = inst.a;
    final src = inst.b;
    if (dst < 0 || src < 0 || dst >= registerCount || src >= registerCount) {
      continue;
    }
    if (dst == src) {
      continue;
    }
    // Keep MOVE into a named local even if the program never reads it —
    // debug.getlocal still observes that slot.
    if (debugLocals.contains(dst)) {
      continue;
    }

    // Find uses of dst before the next *dominating* write to src or dst.
    // Stop at branches: renaming past a JMP would ignore phi-like merges
    // (`or`/`and` seed value vs alternate path write).
    final renameIndices = <int>[];
    var interferes = false;
    for (var j = i + 1; j < instructions.length; j++) {
      final later = instructions[j];
      if (_isBranch(later) || leaders.contains(j)) {
        break;
      }
      // If src is written before any use of dst, we can't coalesce further
      if (_writesReg(later, src)) {
        break;
      }
      final readsDst = _readsReg(later, dst);
      // Interference: e.g. CALL needs R3 and R4 both live as consecutive args.
      // Deleting MOVE R4,R3 would leave R4 uninitialized. Keep the MOVE.
      if (readsDst && _readsReg(later, src)) {
        interferes = true;
        break;
      }
      // Track uses of dst
      if (readsDst) {
        renameIndices.add(j);
      }
      // If dst is redefined, no more uses of our MOVE's output
      if (_writesReg(later, dst)) {
        break;
      }
    }

    if (interferes) {
      continue;
    }

    if (renameIndices.isEmpty) {
      // No straight-line uses — may still be live after a branch; dead-MOVE
      // phase decides with control-flow awareness.
      continue;
    }

    attemptedRename = true;
    for (final j in renameIndices) {
      final original = instructions[j];
      final renamed = _renameInstr(original, dst, src);
      if (!identical(original, renamed)) {
        instructions[j] = renamed;
        changed = true;
      }
    }
  }

  // Build new instruction list, removing dead MOVEs
  final deadMoves = <int>{};
  for (var i = 0; i < instructions.length; i++) {
    final inst = instructions[i];
    if (inst.opcode != LualikeIrOpcode.move || inst is! ABCInstruction) {
      continue;
    }
    final dst = inst.a;
    if (dst == inst.b) {
      deadMoves.add(i);
      continue;
    }
    if (debugLocals.contains(dst)) {
      continue;
    }
    // A successor (including a backwards edge) may still read the value.
    // Only a kill within this basic block proves the move dead locally.
    final validDst = dst >= 0 && dst < registerCount;
    var used = false;
    for (var j = i + 1; j < instructions.length; j++) {
      final later = instructions[j];
      if (_isBranch(later) || leaders.contains(j)) {
        used = true;
        break;
      }
      if (validDst && _readsReg(later, dst)) {
        used = true;
        break;
      }
      if (_writesReg(later, dst)) {
        break;
      }
    }
    if (!used) {
      deadMoves.add(i);
    }
  }

  if (!attemptedRename && deadMoves.isEmpty) {
    return null;
  }
  // A positional read can keep its MOVE. In that case children still get
  // their usual visit, but repeat the pass only if something actually changed.
  final children = _coalesceSubProtos(prototype.prototypes);
  if (!changed &&
      deadMoves.isEmpty &&
      identical(children, prototype.prototypes)) {
    return null;
  }

  final List<LualikeIrInstruction> newInstructions;
  final LualikeIrDebugInfo? newDebug;
  if (deadMoves.isNotEmpty) {
    newInstructions = compactIrInstructions(instructions, deadMoves);
    newDebug = remapDebugInfoAfterCompact(
      prototype.debugInfo,
      instructions.length,
      deadMoves,
    );
  } else {
    // Renames only — keep list length and debug PCs.
    newInstructions = instructions;
    newDebug = prototype.debugInfo;
  }

  return LualikeIrPrototype(
    instructions: newInstructions,
    constants: prototype.constants,
    registerCount: prototype.registerCount,
    paramCount: prototype.paramCount,
    isVararg: prototype.isVararg,
    namedVarargRegister: prototype.namedVarargRegister,
    upvalueDescriptors: prototype.upvalueDescriptors,
    prototypes: children,
    lineDefined: prototype.lineDefined,
    lastLineDefined: prototype.lastLineDefined,
    debugInfo: newDebug,
    registerConstFlags: prototype.registerConstFlags,
    constSealPoints: prototype.constSealPoints,
  );
}

List<LualikeIrPrototype> _coalesceSubProtos(List<LualikeIrPrototype> protos) {
  List<LualikeIrPrototype>? updated;
  for (var i = 0; i < protos.length; i++) {
    final child = coalesceRegisters(protos[i]);
    if (!identical(child, protos[i])) {
      (updated ??= List.of(protos))[i] = child;
    }
  }
  return updated ?? protos;
}

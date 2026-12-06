import 'dart:math' as math;

import 'package:lualike/src/ast.dart';
import 'package:lualike/src/compile/fold_result.dart';
import 'package:lualike/src/lua_bytecode/instruction.dart';

import 'chunk_builder.dart';
import 'emitter.dart';
import 'instruction.dart';
import 'opcode.dart';
import 'prototype.dart';

/// Compiles AST programs into lualike IR chunks understood by the upcoming VM.
///
/// The initial implementation focuses on a restricted subset (literal
/// expressions, expression statements, and basic return statements) to validate
/// the lualike IR infrastructure. Coverage will expand incrementally as we port
/// additional interpreter features.
class LualikeIrCompiler {
  /// Optional constant folding result that marks nodes whose values can be
  /// precomputed at compile time.
  final ConstantFoldingResult? foldingResult;

  /// Whether to unroll constant-bounded for-loops.
  ///
  /// Unrolling increases IR instruction count (slow in the IR interpreter)
  /// but produces tighter bytecode for the bytecode VM.
  final bool enableLoopUnrolling;

  /// Whether compilation must preserve source-level debug frame semantics.
  ///
  /// Loop unrolling currently duplicates lexical scopes, so it is only safe
  /// when debug metadata will be stripped from the final bytecode.
  final bool preserveDebug;

  LualikeIrCompiler({
    this.foldingResult,
    this.enableLoopUnrolling = false,
    this.preserveDebug = true,
  });

  LualikeIrChunk compile(Program program) {
    final chunkBuilder = LualikeIrChunkBuilder();
    final prototypeBuilder = chunkBuilder.mainPrototypeBuilder;
    // Root _ENV is part of the finalized IR closure shape. Lowering must not
    // synthesize captures that are absent from the IR prototype.
    prototypeBuilder.upvalueDescriptors.add(
      const LualikeIrUpvalueDescriptor(inStack: 1, index: 0),
    );
    prototypeBuilder.upvalueNames.add('_ENV');
    final context = _PrototypeContext(
      prototypeBuilder,
      isVararg: true,
      foldingResult: foldingResult,
      enableLoopUnrolling: enableLoopUnrolling,
      preserveDebug: preserveDebug,
    );

    final bodyTerminates = context._emitBlock(
      program.statements,
      useNewScope: false,
    );
    context.finalize(bodyTerminates: bodyTerminates);
    return chunkBuilder.build();
  }
}

class _CallEmissionResult {
  const _CallEmissionResult({
    required this.base,
    required this.resultCount,
    this.capturesAll = false,
  });

  final int base;
  final int resultCount;
  final bool capturesAll;
}

final class _CurrentFunctionBinding {
  const _CurrentFunctionBinding._({this.register, required this.isGlobal});

  const _CurrentFunctionBinding.local(int register)
    : this._(register: register, isGlobal: false);

  const _CurrentFunctionBinding.global() : this._(isGlobal: true);

  const _CurrentFunctionBinding.none() : this._(isGlobal: false);

  final int? register;
  final bool isGlobal;
}

class _ExpressionListResult {
  const _ExpressionListResult({
    required this.registers,
    required this.temporaries,
  });

  final List<int> registers;
  final List<int> temporaries;
}

abstract class _AssignmentTargetPlan {
  _AssignmentTargetPlan({required List<int> temporaries})
    : temporaries = List<int>.unmodifiable(temporaries);

  final List<int> temporaries;
}

class _IdentifierAssignmentPlan extends _AssignmentTargetPlan {
  _IdentifierAssignmentPlan(this.name) : super(temporaries: const []);

  final String name;
}

class _EnvFieldAssignmentPlan extends _AssignmentTargetPlan {
  _EnvFieldAssignmentPlan({
    required this.fieldConstIndex,
    super.temporaries = const [],
  });

  final int fieldConstIndex;
}

class _TableFieldAssignmentPlan extends _AssignmentTargetPlan {
  _TableFieldAssignmentPlan({
    required this.tableReg,
    required this.fieldConstIndex,
    super.temporaries = const [],
  });

  final int tableReg;
  final int fieldConstIndex;
}

class _TableIndexAssignmentPlan extends _AssignmentTargetPlan {
  _TableIndexAssignmentPlan({
    required this.tableReg,
    this.indexReg,
    this.numericIndex,
    super.temporaries = const [],
  });

  final int tableReg;
  final int? indexReg;
  final int? numericIndex;
}

class _PrototypeContext {
  _PrototypeContext(
    this.builder, {
    this.parent,
    List<String> parameterNames = const <String>[],
    this.isVararg = false,
    this.foldingResult,
    this.enableLoopUnrolling = false,
    this.preserveDebug = true,
  }) : emitter = LualikeIrEmitter(builder),
       _localScopes = <Map<String, int>>[<String, int>{}],
       _globalBindingScopes = <Set<String>>[<String>{}],
       _wildcardGlobalScopes = <bool>[false],
       _localDebugScopes = <List<_ActiveLocalDebug>>[<_ActiveLocalDebug>[]],
       _toBeClosedScopes = <List<int>>[<int>[]],
       _nextRegister = parameterNames.length,
       _maxRegister = parameterNames.length {
    builder.paramCount = parameterNames.length;
    builder.isVararg = isVararg;

    for (var i = 0; i < parameterNames.length; i++) {
      _declareLocal(parameterNames[i], i, startPc: 0);
    }

    if (isVararg) {
      _emitVarargPrep(parameterNames.length);
    }
  }

  final LualikeIrPrototypeBuilder builder;
  final LualikeIrEmitter emitter;
  final _PrototypeContext? parent;
  final bool isVararg;

  /// Optional constant folding result.
  final ConstantFoldingResult? foldingResult;

  /// Whether to unroll constant-bounded for-loops.
  final bool enableLoopUnrolling;

  /// Whether source-level debug frame semantics must remain observable.
  final bool preserveDebug;

  int _nextRegister;
  int _maxRegister;
  final List<Map<String, int>> _localScopes;
  final List<Set<String>> _globalBindingScopes;
  final List<bool> _wildcardGlobalScopes;
  final List<List<_ActiveLocalDebug>> _localDebugScopes;
  final List<List<int>> _toBeClosedScopes;
  final List<int> _activeImplicitToBeClosedRegisters = <int>[];
  final Map<String, int> _upvalues = <String, int>{};
  final List<Map<String, int>> _labelScopes = <Map<String, int>>[
    <String, int>{},
  ];
  final List<int> _scopeIdStack = <int>[0];
  final List<_PendingGoto> _pendingGotos = <_PendingGoto>[];
  final List<_LoopContext> _loopStack = <_LoopContext>[];
  int _nextScopeId = 1;

  _CurrentFunctionBinding _resolveCurrentFunctionBinding(String name) {
    for (var i = _localScopes.length - 1; i >= 0; i--) {
      final reg = _localScopes[i][name];
      if (reg != null) {
        return _CurrentFunctionBinding.local(reg);
      }
      if (_wildcardGlobalScopes[i] || _globalBindingScopes[i].contains(name)) {
        return const _CurrentFunctionBinding.global();
      }
    }
    return const _CurrentFunctionBinding.none();
  }

  bool _isRegisterOccupiedByLocal(int reg) {
    for (final scope in _localScopes) {
      if (scope.containsValue(reg)) {
        return true;
      }
    }
    return false;
  }

  int _firstFreeRegister() {
    var maxReg = -1;
    for (final scope in _localScopes) {
      for (final reg in scope.values) {
        if (reg > maxReg) {
          maxReg = reg;
        }
      }
    }
    return maxReg + 1;
  }

  void _pushLocalScope() {
    _localScopes.add(<String, int>{});
    _globalBindingScopes.add(<String>{});
    _wildcardGlobalScopes.add(false);
    _localDebugScopes.add(<_ActiveLocalDebug>[]);
    _toBeClosedScopes.add(<int>[]);
    _labelScopes.add(<String, int>{});
    _scopeIdStack.add(_nextScopeId++);
  }

  void _popLocalScope({bool emitClose = true}) {
    assert(_localScopes.length > 1, 'Cannot pop the root scope');
    final scopeIndex = _localScopes.length - 1;
    if (emitClose) {
      _emitCloseForScope(scopeIndex);
    }
    final debugScope = _localDebugScopes.removeLast();
    final endPc = _currentInstructionIndex;
    for (final local in debugScope) {
      builder.localDebugEntries.add(
        LocalDebugEntry(
          name: local.name,
          startPc: local.startPc,
          endPc: endPc,
          register: local.register,
        ),
      );
    }
    _toBeClosedScopes.removeLast();
    _localScopes.removeLast();
    _globalBindingScopes.removeLast();
    _wildcardGlobalScopes.removeLast();
    _labelScopes.removeLast();
    _scopeIdStack.removeLast();
  }

  void _declareLocal(String name, int register, {int? startPc}) {
    _localScopes.last[name] = register;
    _localDebugScopes.last.add(
      _ActiveLocalDebug(
        name: name,
        register: register,
        startPc: startPc ?? _currentInstructionIndex,
      ),
    );
  }

  bool _reassignLocalRegister(int oldRegister, int newRegister) {
    for (var i = _localScopes.length - 1; i >= 0; i--) {
      final scope = _localScopes[i];
      for (final entry in scope.entries) {
        if (entry.value == oldRegister) {
          scope[entry.key] = newRegister;
          return true;
        }
      }
    }
    return false;
  }

  int? _lookupLocal(String name) {
    for (var i = _localScopes.length - 1; i >= 0; i--) {
      final reg = _localScopes[i][name];
      if (reg != null) {
        return reg;
      }
    }
    return null;
  }

  void _declareGlobalBinding(String name) {
    _globalBindingScopes.last.add(name);
  }

  void _declareWildcardGlobalBinding() {
    _wildcardGlobalScopes[_wildcardGlobalScopes.length - 1] = true;
  }

  bool _resolvesCurrentFunctionBindingAsGlobal(String name) {
    return _resolveCurrentFunctionBinding(name).isGlobal;
  }

  void _recordToBeClosed(int register) {
    _toBeClosedScopes.last.add(register);
  }

  int? _lowestToBeClosedRegisterForScope(int scopeIndex) {
    int? minReg;
    for (final reg in _toBeClosedScopes[scopeIndex]) {
      if (minReg == null || reg < minReg) {
        minReg = reg;
      }
    }
    return minReg;
  }

  int? _lowestToBeClosedRegisterForScopesFrom(int scopeCount) {
    int? minReg;
    for (var i = scopeCount; i < _localScopes.length; i++) {
      final scopeMin = _lowestToBeClosedRegisterForScope(i);
      if (scopeMin == null) {
        continue;
      }
      if (minReg == null || scopeMin < minReg) {
        minReg = scopeMin;
      }
    }
    return minReg;
  }

  int? _lowestActiveToBeClosedRegister() {
    int? minReg;
    for (final scope in _toBeClosedScopes) {
      for (final reg in scope) {
        if (minReg == null || reg < minReg) {
          minReg = reg;
        }
      }
    }
    for (final reg in _activeImplicitToBeClosedRegisters) {
      if (minReg == null || reg < minReg) {
        minReg = reg;
      }
    }
    return minReg;
  }

  bool _emitCloseForActiveToBeClosed({bool clear = false}) {
    final minReg = _lowestActiveToBeClosedRegister();
    if (minReg == null) {
      return false;
    }
    emitter.emitABC(opcode: LualikeIrOpcode.close, a: minReg, b: 0, c: 0);
    if (clear) {
      for (final scope in _toBeClosedScopes) {
        scope.clear();
      }
    }
    return true;
  }

  bool _emitCloseForScope(int scopeIndex) {
    final minReg = _lowestToBeClosedRegisterForScope(scopeIndex);
    if (minReg == null) {
      return false;
    }
    emitter.emitABC(opcode: LualikeIrOpcode.close, a: minReg, b: 0, c: 0);
    return true;
  }

  bool _emitCloseForExitedScopesFrom(int scopeCount) {
    final minReg = _lowestToBeClosedRegisterForScopesFrom(scopeCount);
    if (minReg == null) {
      return false;
    }
    emitter.emitABC(opcode: LualikeIrOpcode.close, a: minReg, b: 0, c: 0);
    return true;
  }

  int? _lowestLocalRegisterHiddenByGoto(int targetPc, int targetScopeIndex) {
    int? minReg;
    for (var i = targetScopeIndex; i < _localDebugScopes.length; i++) {
      for (final local in _localDebugScopes[i]) {
        final leavesScope = i > targetScopeIndex;
        final declaredAfterLabel =
            i == targetScopeIndex && local.startPc > targetPc;
        if (leavesScope || declaredAfterLabel) {
          if (minReg == null || local.register < minReg) {
            minReg = local.register;
          }
        }
      }
    }
    return minReg;
  }

  _LoopContext _beginLoop() {
    final loop = _LoopContext(scopeCountBeforeLoop: _localScopes.length);
    _loopStack.add(loop);
    return loop;
  }

  void _endLoop(_LoopContext loop) {
    final removed = _loopStack.removeLast();
    assert(identical(loop, removed), 'Loop contexts must unwind in order');
    final endIndex = _currentInstructionIndex;
    for (final jumpIndex in loop.breakJumps) {
      _patchJump(jumpIndex, endIndex);
    }
  }

  void _emitVarargPrep(int fixedParamCount) {
    emitter.emitABC(
      opcode: LualikeIrOpcode.varArgPrep,
      a: fixedParamCount,
      b: 0,
      c: 0,
    );
  }

  void _ensureVarargAvailable() {
    if (!isVararg) {
      throw UnsupportedError(
        'Varargs are not available in the current function context.',
      );
    }
  }

  int? _resolveUpvalueIndex(String name) {
    // The root environment is represented by prototype metadata and accessed
    // directly by GETTABUP/SETTABUP. Treating it as a captured lookup here
    // would materialize _ENV into a register for every global access.
    if (name == '_ENV' && parent == null) {
      return null;
    }
    final existing = _upvalues[name];
    if (existing != null) {
      return existing;
    }
    final resolved = parent?._ensureUpvalueForChild(name);
    if (resolved == null) {
      return null;
    }
    final index = _addUpvalueDescriptor(
      name,
      LualikeIrUpvalueDescriptor(
        inStack: resolved.inStack ? 1 : 0,
        index: resolved.index,
      ),
    );
    _upvalues[name] = index;
    return index;
  }

  _UpvalueReference? _ensureUpvalueForChild(String name) {
    final localRegister = _lookupLocal(name);
    if (localRegister != null) {
      return _UpvalueReference(inStack: true, index: localRegister);
    }

    if (name == '_ENV' && parent == null) {
      return const _UpvalueReference(inStack: false, index: 0);
    }

    if (name != '_ENV' && _resolvesCurrentFunctionBindingAsGlobal(name)) {
      return null;
    }

    final existing = _upvalues[name];
    if (existing != null) {
      return _UpvalueReference(inStack: false, index: existing);
    }

    final ancestor = parent?._ensureUpvalueForChild(name);
    if (ancestor == null) {
      return null;
    }

    final index = _addUpvalueDescriptor(
      name,
      LualikeIrUpvalueDescriptor(
        inStack: ancestor.inStack ? 1 : 0,
        index: ancestor.index,
      ),
    );
    _upvalues[name] = index;
    return _UpvalueReference(inStack: false, index: index);
  }

  int _addUpvalueDescriptor(
    String name,
    LualikeIrUpvalueDescriptor descriptor,
  ) {
    final index = builder.upvalueDescriptors.length;
    builder.upvalueDescriptors.add(descriptor);
    builder.upvalueNames.add(name);
    return index;
  }

  bool emitStatement(AstNode node) {
    switch (node) {
      case ReturnStatement():
        _emitReturn(node);
        return true;
      case Assignment():
        _emitAssignment(node);
        return false;
      case IfStatement():
        return _emitIfStatement(node);
      case WhileStatement():
        _emitWhileStatement(node);
        return false;
      case RepeatUntilLoop():
        _emitRepeatUntilLoop(node);
        return false;
      case ForLoop():
        _emitForLoop(node);
        return false;
      case ForInLoop():
        _emitForInLoop(node);
        return false;
      case FunctionDef():
        _emitFunctionDef(node);
        return false;
      case LocalFunctionDef():
        _emitLocalFunctionDef(node);
        return false;
      case LocalDeclaration():
        _emitLocalDeclaration(node);
        return false;
      case GlobalDeclaration():
        _emitGlobalDeclaration(node);
        return false;
      case ExpressionStatement(:final expr):
        if (expr is FunctionCall) {
          _emitFunctionCall(expr, discardResult: true);
        } else if (expr is MethodCall) {
          _emitMethodCall(expr, discardResult: true);
        } else {
          final reg = _emitExpression(expr);
          _releaseRegister(reg);
        }
        return false;
      case DoBlock():
        return _emitDoBlock(node);
      case AssignmentIndexAccessExpr():
        _emitAssignmentIndexAccessExpr(node);
        return false;
      case Label():
        _trackSource(node);
        _defineLabel(node.label.name);
        return false;
      case Break():
        _emitBreak(node);
        return true;
      case Goto():
        _emitGoto(node);
        return true;
      default:
        throw UnsupportedError(
          'Lualike IR compiler does not yet support statement type: '
          '${node.runtimeType}',
        );
    }
  }

  void _emitReturn(ReturnStatement node) {
    _trackSource(node);
    final hasActiveToBeClosed = _lowestActiveToBeClosedRegister() != null;

    if (node.expr.isEmpty) {
      emitter.emitABC(opcode: LualikeIrOpcode.return0, a: 0, b: 0, c: 0);
      return;
    }

    if (node.expr.length == 1) {
      final expression = node.expr.first;
      if (expression is FunctionCall) {
        if (hasActiveToBeClosed) {
          final call = _emitFunctionCall(expression, captureAll: true);
          emitter.emitABC(
            opcode: LualikeIrOpcode.ret,
            a: call.base,
            b: 0,
            c: 0,
          );
        } else {
          _emitFunctionCall(expression, discardResult: false, asTailCall: true);
        }
        return;
      }

      if (expression is MethodCall) {
        if (hasActiveToBeClosed) {
          final call = _emitMethodCall(expression, captureAll: true);
          emitter.emitABC(
            opcode: LualikeIrOpcode.ret,
            a: call.base,
            b: 0,
            c: 0,
          );
        } else {
          _emitMethodCall(expression, discardResult: false, asTailCall: true);
        }
        return;
      }

      if (expression is VarArg) {
        final reg = _emitVarArg(resultCount: 0);
        emitter.emitABC(opcode: LualikeIrOpcode.ret, a: reg, b: 0, c: 0);
        return;
      }

      if (expression is FunctionLiteral) {
        final reg = _emitExpression(expression);
        emitter.emitABC(opcode: LualikeIrOpcode.return1, a: reg, b: 0, c: 0);
        return;
      }

      // Emit the expression into its natural register, then return from it.
      // Passing target: 0 here is counterproductive when reg0 is occupied
      // by a local (e.g. `return a + b` inside function(a,b)) — the extra
      // MOVE adds an instruction that the bytecode peephole can't always
      // eliminate safely.
      final reg = _emitExpression(expression);
      emitter.emitABC(opcode: LualikeIrOpcode.return1, a: reg, b: 0, c: 0);
      return;
    }

    final valueRegs = <int>[];
    var capturesAll = false;

    for (var i = 0; i < node.expr.length; i++) {
      final expr = node.expr[i];
      final isLast = i == node.expr.length - 1;

      if (!isLast) {
        // Simple identifier reads: use the local's register directly.
        // _emitExpression would allocate a temp + MOVE, which is harmless
        // but wasteful when we're about to return from these registers.
        if (expr is Identifier) {
          final binding = _resolveCurrentFunctionBinding(expr.name);
          final localReg = binding.register;
          if (localReg != null) {
            valueRegs.add(localReg);
            continue;
          }
        }
        final reg = _emitExpression(expr);
        valueRegs.add(reg);
        continue;
      }

      if (expr is FunctionCall) {
        final call = _emitFunctionCall(expr, captureAll: true);
        valueRegs.add(call.base);
        capturesAll = true;
        continue;
      }

      if (expr is MethodCall) {
        final call = _emitMethodCall(expr, captureAll: true);
        valueRegs.add(call.base);
        capturesAll = true;
        continue;
      }

      if (expr is VarArg) {
        final reg = _emitVarArg(resultCount: 0);
        valueRegs.add(reg);
        capturesAll = true;
        continue;
      }

      // Last expression: also use local register directly for simple reads.
      if (expr is Identifier) {
        final binding = _resolveCurrentFunctionBinding(expr.name);
        final localReg = binding.register;
        if (localReg != null) {
          valueRegs.add(localReg);
          continue;
        }
      }
      final reg = _emitExpression(expr);
      valueRegs.add(reg);
    }

    // Open-result last expression (`f()` / `...`): fixed prefix values must
    // sit in consecutive registers immediately before the open window so
    // `RETURN A, 0` yields a contiguous multi-return list. Evaluating
    // `return a, b, rawget(...)` into scattered regs and returning from the
    // first reg was leaking holes (and leftover stack values) into results.
    if (capturesAll) {
      final openBase = valueRegs.last;
      final fixedCount = valueRegs.length - 1;
      final returnBase = openBase - fixedCount;
      if (returnBase < 0) {
        throw StateError(
          'IR return packing: open base $openBase cannot hold '
          '$fixedCount fixed results',
        );
      }
      // Move high indices first so we do not clobber still-needed sources.
      for (var i = fixedCount - 1; i >= 0; i--) {
        final sourceReg = valueRegs[i];
        final targetReg = returnBase + i;
        if (sourceReg == targetReg) {
          continue;
        }
        emitter.emitABC(
          opcode: LualikeIrOpcode.move,
          a: targetReg,
          b: sourceReg,
          c: 0,
        );
      }
      emitter.emitABC(opcode: LualikeIrOpcode.ret, a: returnBase, b: 0, c: 0);
      return;
    }

    final valueCount = valueRegs.length;

    // Fast path: when all result values sit in a contiguous block of
    // registers (e.g. computed by sequential arithmetic ops), return
    // directly from that block instead of MOVing everything to a fresh
    // base.  luac55 always uses this form.
    bool isContiguous(List<int> regs) {
      if (regs.isEmpty) return false;
      for (var i = 1; i < regs.length; i++) {
        if (regs[i] != regs[i - 1] + 1) return false;
      }
      return true;
    }

    final packedBase = isContiguous(valueRegs)
        ? valueRegs.first
        : _allocateRegister();

    if (!isContiguous(valueRegs)) {
      if (valueCount > 1) {
        _ensureRegister(packedBase + valueCount - 1);
      }
      for (var i = 0; i < valueCount; i++) {
        final sourceReg = valueRegs[i];
        final targetReg = packedBase + i;
        if (sourceReg == targetReg) {
          continue;
        }
        emitter.emitABC(
          opcode: LualikeIrOpcode.move,
          a: targetReg,
          b: sourceReg,
          c: 0,
        );
      }
    }
    emitter.emitABC(
      opcode: LualikeIrOpcode.ret,
      a: packedBase,
      b: valueCount + 1,
      c: 0,
    );
  }

  int _emitExpression(AstNode node, {int? target}) {
    _trackSource(node);

    // If the constant folding pass determined this node's value at compile
    // time, emit a loadK / loadI directly instead of lowering the full
    // expression tree.
    //
    // Tables (Map) are mutable identity values: each evaluation of `{}` or
    // `{...}` must allocate a fresh table. Folding may still use the Map to
    // resolve field reads, but emission must fall through to NEWTABLE.
    if (foldingResult != null && foldingResult!.isConstant(node)) {
      final folded = foldingResult!.getValue(node);
      if (folded is! Map) {
        return _emitFoldedConstant(node, folded, target: target);
      }
    }

    if (node is BinaryExpression && node.op == '..') {
      return _emitConcatenation(node, target: target);
    }
    switch (node) {
      case NumberLiteral(:final value):
        final reg = _materializeRegister(target);
        _emitNumericConstant(reg, value);
        return reg;
      case BooleanLiteral(:final value):
        final reg = _materializeRegister(target);
        emitter.emitABC(
          opcode: value ? LualikeIrOpcode.loadTrue : LualikeIrOpcode.loadFalse,
          a: reg,
          b: 0,
          c: 0,
        );
        return reg;
      case NilValue():
        final reg = _materializeRegister(target);
        emitter.emitABC(opcode: LualikeIrOpcode.loadNil, a: reg, b: 0, c: 0);
        return reg;
      case StringLiteral(:final bytes):
        final reg = _materializeRegister(target);
        final text = String.fromCharCodes(bytes);
        final constant = text.length <= 40
            ? ShortStringConstant(text)
            : LongStringConstant(text);
        final index = builder.addConstant(constant);
        emitter.emitABx(opcode: LualikeIrOpcode.loadK, a: reg, bx: index);
        return reg;
      case Identifier(:final name):
        final binding = _resolveCurrentFunctionBinding(name);
        final localReg = binding.register;
        if (localReg != null) {
          if (target != null) {
            final dest = _materializeRegister(target);
            if (dest != localReg) {
              emitter.emitABC(
                opcode: LualikeIrOpcode.move,
                a: dest,
                b: localReg,
                c: 0,
              );
            }
            return dest;
          }
          final temp = _allocateRegister();
          emitter.emitABC(
            opcode: LualikeIrOpcode.move,
            a: temp,
            b: localReg,
            c: 0,
          );
          return temp;
        }
        if (binding.isGlobal) {
          final envField = _emitEnvFieldRead(name, target: target);
          if (envField != null) {
            return envField;
          }
          final reg = _materializeRegister(target);
          final constant = name.length <= 40
              ? ShortStringConstant(name)
              : LongStringConstant(name);
          final index = builder.addConstant(constant);
          emitter.emitABC(
            opcode: LualikeIrOpcode.getTabUp,
            a: reg,
            b: 0,
            c: index,
          );
          return reg;
        }
        final upvalueIndex = _resolveUpvalueIndex(name);
        if (upvalueIndex != null) {
          final dest = _materializeRegister(target);
          emitter.emitABC(
            opcode: LualikeIrOpcode.getUpval,
            a: dest,
            b: upvalueIndex,
            c: 0,
          );
          return dest;
        }
        final envField = _emitEnvFieldRead(name, target: target);
        if (envField != null) {
          return envField;
        }
        final reg = _materializeRegister(target);
        final constant = name.length <= 40
            ? ShortStringConstant(name)
            : LongStringConstant(name);
        final index = builder.addConstant(constant);
        emitter.emitABC(
          opcode: LualikeIrOpcode.getTabUp,
          a: reg,
          b: 0,
          c: index,
        );
        return reg;
      case BinaryExpression():
        return _emitBinaryExpression(node, target: target);
      case UnaryExpression():
        return _emitUnaryExpression(node, target: target);
      case GroupedExpression(:final expr):
        return _emitExpression(expr, target: target);
      case TableFieldAccess():
        return _emitTableFieldAccess(node, target: target);
      case TableIndexAccess():
        return _emitTableIndexAccess(node.table, node.index, target: target);
      case TableConstructor():
        return _emitTableConstructor(node, target: target);
      case FunctionCall():
        return _useCallResult(_emitFunctionCall(node), target: target);
      case MethodCall():
        return _useCallResult(_emitMethodCall(node), target: target);
      case TableAccessExpr():
        final index = node.index;
        if (index is Identifier) {
          return _emitTableFieldAccess(
            TableFieldAccess(node.table, index),
            target: target,
          );
        }
        return _emitTableIndexAccess(node.table, index, target: target);
      case FunctionLiteral():
        return _emitFunctionLiteral(node, target: target);
      case VarArg():
        return _emitVarArg(target: target);
      default:
        throw UnsupportedError(
          'Lualike IR compiler does not yet support expression type: '
          '${node.runtimeType}',
        );
    }
  }

  void _emitSingleAssignment(AstNode target, AstNode valueNode) {
    switch (target) {
      case Identifier(:final name):
        _emitIdentifierAssignment(name, valueNode);
        return;
      case TableFieldAccess():
        _emitTableFieldAssignment(target, valueNode);
        return;
      case TableIndexAccess():
        _emitTableIndexAssignment(target.table, target.index, valueNode);
        return;
      case TableAccessExpr():
        final index = target.index;
        if (index is Identifier) {
          _emitTableFieldAssignment(
            TableFieldAccess(target.table, index),
            valueNode,
          );
          return;
        }
        _emitTableIndexAssignment(target.table, index, valueNode);
        return;
      case AssignmentIndexAccessExpr():
        _emitTableIndexAssignment(target.target, target.index, valueNode);
        return;
      default:
        throw UnsupportedError(
          'Lualike IR compiler does not yet support assignment target type: '
          '${target.runtimeType}',
        );
    }
  }

  void _emitAssignment(Assignment node) {
    _trackSource(node);
    if (node.targets.length == 1 && node.exprs.length == 1) {
      _emitSingleAssignment(node.targets.single, node.exprs.single);
      return;
    }

    final targetPlans = <_AssignmentTargetPlan>[];
    final targetTemporaries = <int>[];
    for (final target in node.targets) {
      final plan = _prepareAssignmentTarget(target);
      targetPlans.add(plan);
      targetTemporaries.addAll(plan.temporaries);
    }

    final result = _emitAssignmentValues(node.exprs, node.targets.length);

    for (var i = 0; i < targetPlans.length; i++) {
      final plan = targetPlans[i];
      final valueReg = result.registers[i];
      _ensureRegister(valueReg);
      if (plan is _IdentifierAssignmentPlan) {
        final name = plan.name;
        final localReg = _lookupLocal(name);
        if (localReg != null) {
          if (localReg != valueReg) {
            emitter.emitABC(
              opcode: LualikeIrOpcode.move,
              a: localReg,
              b: valueReg,
              c: 0,
            );
          }
          continue;
        }

        final upvalueIndex = _resolveUpvalueIndex(name);
        if (upvalueIndex != null) {
          emitter.emitABC(
            opcode: LualikeIrOpcode.setUpval,
            a: 0,
            b: upvalueIndex,
            c: valueReg,
          );
          continue;
        }

        final constantIndex = _ensureConstantIndex(name);
        emitter.emitABC(
          opcode: LualikeIrOpcode.setTabUp,
          a: 0,
          b: constantIndex,
          c: valueReg,
        );
        continue;
      }

      if (plan is _EnvFieldAssignmentPlan) {
        emitter.emitABC(
          opcode: LualikeIrOpcode.setTabUp,
          a: 0,
          b: plan.fieldConstIndex,
          c: valueReg,
        );
        continue;
      }

      if (plan is _TableFieldAssignmentPlan) {
        emitter.emitABC(
          opcode: LualikeIrOpcode.setField,
          a: plan.tableReg,
          b: plan.fieldConstIndex,
          c: valueReg,
        );
        continue;
      }

      if (plan is _TableIndexAssignmentPlan) {
        if (plan.numericIndex != null) {
          emitter.emitABC(
            opcode: LualikeIrOpcode.setI,
            a: plan.tableReg,
            b: plan.numericIndex!,
            c: valueReg,
          );
          continue;
        }
        emitter.emitABC(
          opcode: LualikeIrOpcode.setTable,
          a: plan.tableReg,
          b: plan.indexReg!,
          c: valueReg,
        );
        continue;
      }

      throw UnsupportedError(
        'Lualike IR compiler does not yet support assignment target type: '
        '${plan.runtimeType}',
      );
    }

    _releaseDownTo(_firstFreeRegister());
  }

  _AssignmentTargetPlan _prepareAssignmentTarget(AstNode target) {
    if (target is Identifier) {
      return _IdentifierAssignmentPlan(target.name);
    }

    if (target is TableFieldAccess) {
      if (_isEnvIdentifier(target.table)) {
        final fieldIndex = _ensureConstantIndex(target.fieldName.name);
        return _EnvFieldAssignmentPlan(fieldConstIndex: fieldIndex);
      }
      final tableReg = _emitExpression(target.table);
      return _TableFieldAssignmentPlan(
        tableReg: tableReg,
        fieldConstIndex: _ensureConstantIndex(target.fieldName.name),
        temporaries: <int>[tableReg],
      );
    }

    if (target is TableIndexAccess) {
      return _prepareTableIndexAssignment(target.table, target.index);
    }

    if (target is TableAccessExpr) {
      final index = target.index;
      if (index is Identifier) {
        return _prepareAssignmentTarget(TableFieldAccess(target.table, index));
      }
      return _prepareTableIndexAssignment(target.table, index);
    }

    if (target is AssignmentIndexAccessExpr) {
      return _prepareTableIndexAssignment(target.target, target.index);
    }

    throw UnsupportedError(
      'Lualike IR compiler does not yet support assignment target type: '
      '${target.runtimeType}',
    );
  }

  _AssignmentTargetPlan _prepareTableIndexAssignment(
    AstNode tableNode,
    AstNode indexNode,
  ) {
    if (_isEnvIdentifier(tableNode) && indexNode is StringLiteral) {
      final fieldName = String.fromCharCodes(indexNode.bytes);
      final fieldIndex = _ensureConstantIndex(fieldName);
      return _EnvFieldAssignmentPlan(fieldConstIndex: fieldIndex);
    }

    final tableReg = _emitExpression(tableNode);
    final temporaries = <int>[tableReg];
    final numericIndex = _numericLiteralValue(indexNode);
    if (numericIndex is int && _fitsInlineTableIntegerIndex(numericIndex)) {
      return _TableIndexAssignmentPlan(
        tableReg: tableReg,
        numericIndex: numericIndex,
        temporaries: temporaries,
      );
    }

    final indexReg = _emitExpression(indexNode);
    temporaries.add(indexReg);
    return _TableIndexAssignmentPlan(
      tableReg: tableReg,
      indexReg: indexReg,
      temporaries: temporaries,
    );
  }

  void _emitLocalDeclaration(LocalDeclaration node) {
    _trackSource(node);
    final nameCount = node.names.length;
    if (nameCount == 0) {
      return;
    }

    final closableIndices = <int>[];
    for (var i = 0; i < node.attributes.length; i++) {
      final attribute = node.attributes[i];
      if (attribute.isEmpty) {
        continue;
      }
      if (attribute == 'close') {
        closableIndices.add(i);
        continue;
      }
      if (attribute == 'const') {
        // Const locals behave like regular locals in the VM today. Enforcement
        // is handled by the interpreter when values escape to environments.
        continue;
      }
      throw UnsupportedError(
        'Lualike IR compiler does not yet support local declaration attribute '
        '<$attribute>.',
      );
    }

    if (closableIndices.length > 1) {
      throw UnsupportedError(
        'a list of variables can contain at most one to-be-closed variable',
      );
    }

    // Lowered bytecode currently mishandles direct `<close>` bindings that
    // occupy register 0. Keep the first closable local off register 0 so IR
    // execution continues to route through the shared bytecode VM.
    if (closableIndices.isNotEmpty && _nextRegister == 0) {
      _allocateRegister();
    }

    final targets = <({String name, int register})>[];
    for (final identifier in node.names) {
      final register = _allocateRegister();
      targets.add((name: identifier.name, register: register));
    }
    final targetRegs = [for (final t in targets) t.register];
    final result = _emitAssignmentValues(
      node.exprs,
      nameCount,
      targetRegisters: targetRegs,
    );
    for (var i = 0; i < nameCount; i++) {
      final target = targets[i];
      _declareLocal(target.name, target.register);
      final targetReg = target.register;
      final valueReg = result.registers[i];
      final attribute = node.attributes.length > i ? node.attributes[i] : '';
      final isConst = attribute == 'const';
      if (targetReg != valueReg) {
        emitter.emitABC(
          opcode: LualikeIrOpcode.move,
          a: targetReg,
          b: valueReg,
          c: 0,
        );
        if (isConst) {
          final sealPc = _currentInstructionIndex - 1;
          builder.scheduleConstSeal(sealPc, targetReg);
        }
      } else {
        if (isConst) {
          final sealPc = _currentInstructionIndex - 1;
          builder.scheduleConstSeal(sealPc, targetReg);
        }
      }
      if (isConst) {
        builder.markRegisterConst(targetReg);
      }
    }

    if (closableIndices.isNotEmpty) {
      final closableIndex = closableIndices.first;
      final reg = targets[closableIndex].register;
      builder.toBeClosedNamesByPc[_currentInstructionIndex] =
          targets[closableIndex].name;
      emitter.emitABC(opcode: LualikeIrOpcode.tbc, a: reg, b: 0, c: 0);
      _recordToBeClosed(reg);
    }

    _releaseDownTo(_firstFreeRegister());
  }

  void _emitGlobalDeclaration(GlobalDeclaration node) {
    _trackSource(node);
    if (node.isWildcard || node.names.isEmpty) {
      if (node.isWildcard) {
        _declareWildcardGlobalBinding();
      }
      return;
    }

    if (node.exprs.isEmpty) {
      for (final name in node.names) {
        _declareGlobalBinding(name.name);
      }
      return;
    }

    final result = _emitAssignmentValues(node.exprs, node.names.length);
    try {
      for (var index = 0; index < node.names.length; index++) {
        final name = node.names[index].name;
        final valueReg = result.registers[index];
        _ensureRegister(valueReg);
        _emitCheckGlobalUndefined(name);
        if (_emitEnvFieldWrite(name, valueReg)) {
          continue;
        }
        final constantIndex = _ensureConstantIndex(name);
        emitter.emitABC(
          opcode: LualikeIrOpcode.setTabUp,
          a: 0,
          b: constantIndex,
          c: valueReg,
        );
      }
    } finally {
      _releaseTemporaryRegisters(result.temporaries);
    }
    for (final name in node.names) {
      _declareGlobalBinding(name.name);
    }
  }

  void _emitCheckGlobalUndefined(String name) {
    final constantIndex = _ensureConstantIndex(name);
    final localEnvReg = _lookupLocal('_ENV');
    final upvalueEnvIndex = localEnvReg == null
        ? _resolveUpvalueIndex('_ENV')
        : null;
    if (localEnvReg != null) {
      emitter.emitABx(
        opcode: LualikeIrOpcode.checkGlobal,
        a: localEnvReg,
        bx: constantIndex,
      );
      return;
    }
    if (upvalueEnvIndex != null) {
      final envValueReg = _allocateRegister();
      emitter.emitABC(
        opcode: LualikeIrOpcode.getUpval,
        a: envValueReg,
        b: upvalueEnvIndex,
        c: 0,
      );
      emitter.emitABx(
        opcode: LualikeIrOpcode.checkGlobal,
        a: envValueReg,
        bx: constantIndex,
      );
      _releaseRegister(envValueReg);
      return;
    }

    if (parent == null &&
        builder.upvalueDescriptors.isNotEmpty &&
        builder.upvalueNames.first == '_ENV') {
      final envValueReg = _allocateRegister();
      emitter.emitABC(
        opcode: LualikeIrOpcode.getUpval,
        a: envValueReg,
        b: 0,
        c: 0,
      );
      emitter.emitABx(
        opcode: LualikeIrOpcode.checkGlobal,
        a: envValueReg,
        bx: constantIndex,
      );
      _releaseRegister(envValueReg);
      return;
    }

    throw StateError('global declaration check requires an _ENV binding');
  }

  bool _emitDoBlock(DoBlock node) {
    _trackSource(node);
    return _emitBlock(node.body);
  }

  /// Emit a load instruction for a compile-time folded constant.
  ///
  /// This is the mechanism by which the constant folding pass feeds its
  /// results into the IR: instead of emitting the full expression tree,
  /// we emit a single [loadK] / [loadI] / [loadNil] / [loadTrue] / [loadFalse]
  /// instruction with the precomputed value.
  int _emitFoldedConstant(AstNode node, Object? value, {int? target}) {
    final reg = _materializeRegister(target);

    if (value == ConstantFoldingResult.constantNil) {
      emitter.emitABC(opcode: LualikeIrOpcode.loadNil, a: reg, b: 0, c: 0);
      return reg;
    }

    if (value is bool) {
      emitter.emitABC(
        opcode: value ? LualikeIrOpcode.loadTrue : LualikeIrOpcode.loadFalse,
        a: reg,
        b: 0,
        c: 0,
      );
      return reg;
    }

    if (value is int) {
      _emitNumericConstant(reg, value);
      return reg;
    }

    if (value is double) {
      _emitNumericConstant(reg, value);
      return reg;
    }

    if (value is BigInt) {
      final intValue = value.toInt();
      if (_fitsSignedImmediate(intValue)) {
        emitter.emitAsBx(opcode: LualikeIrOpcode.loadI, a: reg, sBx: intValue);
        return reg;
      }
      final constant = IntegerConstant(intValue);
      final index = builder.addConstant(constant);
      emitter.emitABx(opcode: LualikeIrOpcode.loadK, a: reg, bx: index);
      return reg;
    }

    if (value is num) {
      final intValue = value.toInt();
      if (_fitsSignedImmediate(intValue)) {
        emitter.emitAsBx(opcode: LualikeIrOpcode.loadI, a: reg, sBx: intValue);
        return reg;
      }
      final constant = NumberConstant(value.toDouble());
      final index = builder.addConstant(constant);
      emitter.emitABx(opcode: LualikeIrOpcode.loadK, a: reg, bx: index);
      return reg;
    }

    if (value is List<int>) {
      // Folded string constant.
      final text = String.fromCharCodes(value);
      final constant = text.length <= 40
          ? ShortStringConstant(text)
          : LongStringConstant(text);
      final index = builder.addConstant(constant);
      emitter.emitABx(opcode: LualikeIrOpcode.loadK, a: reg, bx: index);
      return reg;
    }

    if (value is String) {
      final constant = value.length <= 40
          ? ShortStringConstant(value)
          : LongStringConstant(value);
      final index = builder.addConstant(constant);
      emitter.emitABx(opcode: LualikeIrOpcode.loadK, a: reg, bx: index);
      return reg;
    }

    // Maps are handled by the caller (skip fold → NEWTABLE). Other unknown
    // folded types must not silently become nil — that produced empty-table
    // bugs (`local mt = {}` → LOADNIL) under constant folding.
    throw StateError(
      'unsupported folded constant type ${value.runtimeType} '
      'for ${node.runtimeType}',
    );
  }

  void _emitAssignmentIndexAccessExpr(AssignmentIndexAccessExpr node) {
    _trackSource(node);
    _emitTableIndexAssignment(node.target, node.index, node.value);
  }

  int _emitTableConstructor(TableConstructor node, {int? target}) {
    _trackSource(node);
    final hints = _computeTableConstructorHints(node);
    final originalTarget = target;
    final bool needsTempTarget =
        target != null && _isRegisterOccupiedByLocal(target);
    final int tableReg = needsTempTarget
        ? _allocateRegister()
        : _materializeRegister(target);
    final arrayHint = hints.arraySlots.clamp(0, 0xFF).toInt();
    final hashHint = hints.hashSlots.clamp(0, 0xFF).toInt();
    emitter.emitABC(
      opcode: LualikeIrOpcode.newTable,
      a: tableReg,
      b: arrayHint,
      c: hashHint,
    );

    var arrayIndex = 1;
    var pendingCount = 0;
    var pendingStart = -1;

    void flushPending() {
      if (pendingCount == 0) {
        return;
      }
      emitter.emitABC(
        opcode: LualikeIrOpcode.setList,
        a: tableReg,
        b: pendingCount,
        c: arrayIndex,
      );
      for (var i = pendingCount - 1; i >= 0; i--) {
        _releaseRegister(pendingStart + i);
      }
      arrayIndex += pendingCount;
      pendingCount = 0;
      pendingStart = -1;
    }

    bool isExpandableTail(TableEntry entry, int entryIndex) {
      if (entryIndex != node.entries.length - 1) {
        return false;
      }
      if (entry case TableEntryLiteral(expr: final expr)) {
        return expr is VarArg || expr is FunctionCall || expr is MethodCall;
      }
      return false;
    }

    void expandTail(TableEntryLiteral entry) {
      final expr = entry.expr;
      final baseRegister = tableReg + 1;
      if (expr is VarArg) {
        _emitVarArg(target: baseRegister, resultCount: 0);
      } else if (expr is FunctionCall) {
        _emitFunctionCall(expr, captureAll: true, baseRegister: baseRegister);
      } else if (expr is MethodCall) {
        _emitMethodCall(expr, captureAll: true, baseRegister: baseRegister);
      } else {
        throw UnsupportedError(
          'Unexpected expandable tail expression: ${expr.runtimeType}',
        );
      }

      emitter.emitABC(
        opcode: LualikeIrOpcode.setList,
        a: tableReg,
        b: 0,
        c: arrayIndex,
      );

      while (_nextRegister > baseRegister) {
        _releaseRegister(_nextRegister - 1);
      }
    }

    for (var i = 0; i < node.entries.length; i++) {
      final entry = node.entries[i];
      if (entry is TableEntryLiteral) {
        if (isExpandableTail(entry, i)) {
          flushPending();
          expandTail(entry);
          arrayIndex = -1;
          break;
        }
        final targetReg = tableReg + 1 + pendingCount;
        _emitExpression(entry.expr, target: targetReg);
        if (pendingStart == -1) {
          pendingStart = targetReg;
        }
        pendingCount += 1;
        if (pendingCount == 50) {
          flushPending();
        }
        continue;
      }

      flushPending();

      switch (entry) {
        case KeyedTableEntry():
          final key = entry.key;
          int? fieldIndex;
          int? keyReg;
          if (key is Identifier) {
            fieldIndex = _ensureConstantIndex(key.name);
          } else {
            keyReg = _emitExpression(key);
          }
          // Check if value is a literal that can be inlined as Kst.
          final constantIndex = _tryLiteralConstant(entry.value);
          if (fieldIndex != null && constantIndex != null) {
            // SETFIELD with k=true: C is a Kst constant index.
            emitter.emitABC(
              opcode: LualikeIrOpcode.setField,
              a: tableReg,
              b: fieldIndex,
              c: constantIndex,
              k: true,
            );
            _releaseDownTo(tableReg + 1);
          } else {
            final valueReg = _emitExpression(entry.value);
            if (fieldIndex != null) {
              emitter.emitABC(
                opcode: LualikeIrOpcode.setField,
                a: tableReg,
                b: fieldIndex,
                c: valueReg,
              );
              _releaseDownTo(tableReg + 1);
            } else {
              emitter.emitABC(
                opcode: LualikeIrOpcode.setTable,
                a: tableReg,
                b: keyReg!,
                c: valueReg,
              );
              _releaseDownTo(tableReg + 1);
            }
          }
          break;
        case IndexedTableEntry():
          final keyReg = _emitExpression(entry.key);
          final valueReg = _emitExpression(entry.value);
          emitter.emitABC(
            opcode: LualikeIrOpcode.setTable,
            a: tableReg,
            b: keyReg,
            c: valueReg,
          );
          _releaseDownTo(tableReg + 1);
          break;
        default:
          throw UnsupportedError(
            'Unsupported table entry type: ${entry.runtimeType}',
          );
      }
    }

    flushPending();
    if (originalTarget != null && tableReg != originalTarget) {
      emitter.emitABC(
        opcode: LualikeIrOpcode.move,
        a: originalTarget,
        b: tableReg,
        c: 0,
      );
      _releaseRegister(tableReg);
      return originalTarget;
    }
    return tableReg;
  }

  void _emitTableFieldAssignment(TableFieldAccess target, AstNode valueNode) {
    final fieldIndex = _ensureConstantIndex(target.fieldName.name);
    if (_isEnvIdentifier(target.table)) {
      final valueReg = _emitExpression(valueNode);
      emitter.emitABC(
        opcode: LualikeIrOpcode.setTabUp,
        a: 0,
        b: fieldIndex,
        c: valueReg,
      );
      _releaseDownTo(valueReg);
      return;
    }

    final tableReg = _emitExpression(target.table);
    final valueReg = _emitExpression(valueNode);
    emitter.emitABC(
      opcode: LualikeIrOpcode.setField,
      a: tableReg,
      b: fieldIndex,
      c: valueReg,
    );
    _releaseDownTo(tableReg);
  }

  void _emitTableIndexAssignment(
    AstNode tableNode,
    AstNode indexNode,
    AstNode valueNode,
  ) {
    final tableReg = _emitExpression(tableNode);
    final numericIndex = _numericLiteralValue(indexNode);
    if (numericIndex is int && _fitsInlineTableIntegerIndex(numericIndex)) {
      final valueReg = _emitExpression(valueNode);
      emitter.emitABC(
        opcode: LualikeIrOpcode.setI,
        a: tableReg,
        b: numericIndex,
        c: valueReg,
      );
      _releaseDownTo(tableReg);
      return;
    }

    if (_isEnvIdentifier(tableNode) && indexNode is StringLiteral) {
      final fieldName = String.fromCharCodes(indexNode.bytes);
      final fieldIndex = _ensureConstantIndex(fieldName);
      final valueReg = _emitExpression(valueNode);
      emitter.emitABC(
        opcode: LualikeIrOpcode.setTabUp,
        a: 0,
        b: fieldIndex,
        c: valueReg,
      );
      _releaseDownTo(tableReg);
      return;
    }

    final indexReg = _emitExpression(indexNode);
    final valueReg = _emitExpression(valueNode);
    emitter.emitABC(
      opcode: LualikeIrOpcode.setTable,
      a: tableReg,
      b: indexReg,
      c: valueReg,
    );
    _releaseDownTo(tableReg);
  }

  void _emitIdentifierAssignment(String name, AstNode valueNode) {
    final binding = _resolveCurrentFunctionBinding(name);
    final localReg = binding.register;
    if (valueNode is FunctionLiteral) {
      if (localReg != null) {
        final valueReg = _emitFunctionLiteral(
          valueNode,
          debugName: name,
          debugNameWhat: 'local',
        );
        if (valueReg != localReg) {
          emitter.emitABC(
            opcode: LualikeIrOpcode.move,
            a: localReg,
            b: valueReg,
            c: 0,
          );
          _releaseDownTo(valueReg);
        }
        return;
      }

      if (binding.isGlobal) {
        final valueReg = _emitFunctionLiteral(
          valueNode,
          debugName: name,
          debugNameWhat: 'global',
        );
        if (_emitEnvFieldWrite(name, valueReg)) {
          _releaseDownTo(valueReg);
          return;
        }
        final constantIndex = _ensureConstantIndex(name);
        emitter.emitABC(
          opcode: LualikeIrOpcode.setTabUp,
          a: 0,
          b: constantIndex,
          c: valueReg,
        );
        _releaseDownTo(valueReg);
        return;
      }

      final upvalueIndex = _resolveUpvalueIndex(name);
      if (upvalueIndex != null) {
        final valueReg = _emitFunctionLiteral(
          valueNode,
          debugName: name,
          debugNameWhat: 'upvalue',
        );
        emitter.emitABC(
          opcode: LualikeIrOpcode.setUpval,
          a: 0,
          b: upvalueIndex,
          c: valueReg,
        );
        _releaseDownTo(valueReg);
        return;
      }

      final valueReg = _emitFunctionLiteral(
        valueNode,
        debugName: name,
        debugNameWhat: 'global',
      );
      if (_emitEnvFieldWrite(name, valueReg)) {
        _releaseDownTo(valueReg);
        return;
      }
      final constantIndex = _ensureConstantIndex(name);
      emitter.emitABC(
        opcode: LualikeIrOpcode.setTabUp,
        a: 0,
        b: constantIndex,
        c: valueReg,
      );
      _releaseDownTo(valueReg);
      return;
    }

    if (localReg != null) {
      // Pass the local register as target so _emitBinaryExpression (and
      // other expression forms) can write directly into it.  For a simple
      // `sum = sum + i` this eliminates three MOVEs that would otherwise
      // copy operands to temps and copy the result back.
      final valueReg = _emitExpression(valueNode, target: localReg);
      if (valueReg != localReg) {
        emitter.emitABC(
          opcode: LualikeIrOpcode.move,
          a: localReg,
          b: valueReg,
          c: 0,
        );
        _releaseDownTo(valueReg);
      }
      return;
    }

    if (binding.isGlobal) {
      final valueReg = _emitExpression(valueNode);
      if (_emitEnvFieldWrite(name, valueReg)) {
        _releaseDownTo(valueReg);
        return;
      }
      final constantIndex = _ensureConstantIndex(name);
      emitter.emitABC(
        opcode: LualikeIrOpcode.setTabUp,
        a: 0,
        b: constantIndex,
        c: valueReg,
      );
      _releaseDownTo(valueReg);
      return;
    }

    final upvalueIndex = _resolveUpvalueIndex(name);
    if (upvalueIndex != null) {
      final valueReg = _emitExpression(valueNode);
      emitter.emitABC(
        opcode: LualikeIrOpcode.setUpval,
        a: 0,
        b: upvalueIndex,
        c: valueReg,
      );
      _releaseDownTo(valueReg);
      return;
    }

    final valueReg = _emitExpression(valueNode);
    if (_emitEnvFieldWrite(name, valueReg)) {
      _releaseDownTo(valueReg);
      return;
    }
    final constantIndex = _ensureConstantIndex(name);
    emitter.emitABC(
      opcode: LualikeIrOpcode.setTabUp,
      a: 0,
      b: constantIndex,
      c: valueReg,
    );
    _releaseDownTo(valueReg);
  }

  int? _emitEnvFieldRead(String name, {int? target}) {
    final dest = _materializeRegister(target);
    final localEnvReg = _lookupLocal('_ENV');
    final upvalueEnvIndex = localEnvReg == null
        ? _resolveUpvalueIndex('_ENV')
        : null;
    if (localEnvReg == null && upvalueEnvIndex == null) {
      return null;
    }
    final envValueReg = localEnvReg ?? _allocateRegister();
    if (upvalueEnvIndex != null) {
      emitter.emitABC(
        opcode: LualikeIrOpcode.getUpval,
        a: envValueReg,
        b: upvalueEnvIndex,
        c: 0,
      );
    }
    final constant = name.length <= 40
        ? ShortStringConstant(name)
        : LongStringConstant(name);
    final index = builder.addConstant(constant);
    emitter.emitABC(
      opcode: LualikeIrOpcode.getField,
      a: dest,
      b: envValueReg,
      c: index,
    );
    if (upvalueEnvIndex != null) {
      _releaseRegister(envValueReg);
    }
    return dest;
  }

  bool _emitEnvFieldWrite(String name, int valueReg) {
    final localEnvReg = _lookupLocal('_ENV');
    final upvalueEnvIndex = localEnvReg == null
        ? _resolveUpvalueIndex('_ENV')
        : null;
    if (localEnvReg == null && upvalueEnvIndex == null) {
      return false;
    }
    final envValueReg = localEnvReg ?? _allocateRegister();
    if (upvalueEnvIndex != null) {
      emitter.emitABC(
        opcode: LualikeIrOpcode.getUpval,
        a: envValueReg,
        b: upvalueEnvIndex,
        c: 0,
      );
    }
    final constant = name.length <= 40
        ? ShortStringConstant(name)
        : LongStringConstant(name);
    final index = builder.addConstant(constant);
    emitter.emitABC(
      opcode: LualikeIrOpcode.setField,
      a: envValueReg,
      b: index,
      c: valueReg,
    );
    if (upvalueEnvIndex != null) {
      _releaseRegister(envValueReg);
    }
    return true;
  }

  bool _emitIfStatement(IfStatement node) {
    _trackSource(node);

    // Dead branch elimination: if the condition is a compile-time constant,
    // emit only the live branch and skip dead code entirely.
    if (foldingResult != null && foldingResult!.isConstant(node.cond)) {
      return _emitIfStatementFolded(node);
    }

    final exitJumps = <int>[];
    final falseJump = _emitConditionJump(node.cond, jumpWhenTrue: false);
    final thenReturns = _emitBlock(node.thenBlock);
    if (!thenReturns) {
      exitJumps.add(_emitJumpPlaceholder());
    }
    _patchJump(falseJump, _currentInstructionIndex);

    var allBranchesReturn = thenReturns;

    for (final clause in node.elseIfs) {
      final clauseFalseJump = _emitConditionJump(
        clause.cond,
        jumpWhenTrue: false,
      );
      final clauseReturns = _emitBlock(clause.thenBlock);
      allBranchesReturn = allBranchesReturn && clauseReturns;
      if (!clauseReturns) {
        exitJumps.add(_emitJumpPlaceholder());
      }
      _patchJump(clauseFalseJump, _currentInstructionIndex);
    }

    if (node.elseBlock.isNotEmpty) {
      final elseReturns = _emitBlock(node.elseBlock);
      allBranchesReturn = allBranchesReturn && elseReturns;
    } else {
      allBranchesReturn = false;
    }

    final endIndex = _currentInstructionIndex;
    for (final jump in exitJumps) {
      _patchJump(jump, endIndex);
    }

    return allBranchesReturn;
  }

  /// Dead branch elimination for if-statements with a compile-time constant
  /// condition.  Only the live branch is emitted.
  bool _emitIfStatementFolded(IfStatement node) {
    final condValue = foldingResult!.getValue(node.cond);
    final truthy = _isFoldedTruthy(condValue);

    if (truthy) {
      // Condition is truthy — only the then-branch is reachable.
      return _emitBlock(node.thenBlock);
    }

    // Condition is falsy — walk the else-if chain.
    for (final clause in node.elseIfs) {
      if (foldingResult!.isConstant(clause.cond)) {
        if (_isFoldedTruthy(foldingResult!.getValue(clause.cond))) {
          return _emitBlock(clause.thenBlock);
        }
        // else-if condition is also falsy — continue checking.
      } else {
        // Non-const else-if: can't eliminate, emit normally.
        return _emitIfStatementWithSkip(node, clause);
      }
    }

    // All conditions falsy — only else-block is reachable.
    if (node.elseBlock.isNotEmpty) {
      return _emitBlock(node.elseBlock);
    }

    return false;
  }

  /// Helper for when we have a falsy condition but non-const else-ifs.
  /// Emits the first non-const else-if clause's then-block followed by the
  /// remaining branches.
  bool _emitIfStatementWithSkip(IfStatement node, ElseIfClause firstNonConst) {
    final exitJumps = <int>[];
    var foundFirst = false;

    for (final clause in node.elseIfs) {
      if (!foundFirst) {
        if (identical(clause, firstNonConst)) {
          foundFirst = true;
          final clauseFalseJump = _emitConditionJump(
            clause.cond,
            jumpWhenTrue: false,
          );
          _emitBlock(clause.thenBlock);
          exitJumps.add(_emitJumpPlaceholder());
          _patchJump(clauseFalseJump, _currentInstructionIndex);
        }
        // Earlier falsy-const else-ifs are skipped entirely.
      } else {
        final clauseFalseJump = _emitConditionJump(
          clause.cond,
          jumpWhenTrue: false,
        );
        _emitBlock(clause.thenBlock);
        exitJumps.add(_emitJumpPlaceholder());
        _patchJump(clauseFalseJump, _currentInstructionIndex);
      }
    }

    if (node.elseBlock.isNotEmpty) {
      _emitBlock(node.elseBlock);
    }

    final endIndex = _currentInstructionIndex;
    for (final jump in exitJumps) {
      _patchJump(jump, endIndex);
    }
    return false;
  }

  /// Whether a folded value is truthy (following Lua semantics).
  bool _isFoldedTruthy(Object? value) {
    if (value == null || value == ConstantFoldingResult.constantNil) {
      return false;
    }
    if (value is bool) return value;
    return true;
  }

  void _emitWhileStatement(WhileStatement node) {
    _trackSource(node);

    // If the condition is a compile-time false, the loop body is dead code.
    if (foldingResult != null &&
        foldingResult!.isConstant(node.cond) &&
        !_isFoldedTruthy(foldingResult!.getValue(node.cond))) {
      return; // Entire loop is dead code.
    }

    final loop = _beginLoop();
    final loopStart = _currentInstructionIndex;
    final exitJump = _emitConditionJump(node.cond, jumpWhenTrue: false);
    _emitBlock(node.body, useNewScope: true);

    final backJumpIndex = emitter.emitAsJ(opcode: LualikeIrOpcode.jmp, sJ: 0);
    _patchJump(backJumpIndex, loopStart);
    _patchJump(exitJump, _currentInstructionIndex);
    _endLoop(loop);
  }

  void _emitRepeatUntilLoop(RepeatUntilLoop node) {
    _trackSource(node);
    final loop = _beginLoop();
    final loopStart = _currentInstructionIndex;
    _pushLocalScope();

    final terminated = _emitBlock(node.body, useNewScope: false);
    if (!terminated) {
      final condReg = _emitExpression(node.cond);
      _emitCloseForScope(_localScopes.length - 1);
      emitter.emitABC(
        opcode: LualikeIrOpcode.test,
        a: condReg,
        b: 0,
        c: 0,
        k: false,
      );
      final continueJump = _emitJumpPlaceholder();
      _releaseRegister(condReg);
      _popLocalScope(emitClose: false);
      _patchJump(continueJump, loopStart);
    } else {
      _popLocalScope();
    }

    _endLoop(loop);
  }

  /// Maximum number of iterations to unroll for a constant-bounded for loop.
  static const int _maxUnrollCount = 64;

  void _emitForLoop(ForLoop node) {
    _trackSource(node);

    // Keep this disabled for debug-preserving builds until duplicated lexical
    // scopes can be represented without changing debug.getlocal/getinfo.
    if (enableLoopUnrolling &&
        !preserveDebug &&
        _canSafelyUnrollBlock(node.body) &&
        foldingResult != null &&
        foldingResult!.isConstant(node.start) &&
        foldingResult!.isConstant(node.endExpr) &&
        foldingResult!.isConstant(node.stepExpr)) {
      final startVal = _numericFoldedValue(foldingResult!.getValue(node.start));
      final endVal = _numericFoldedValue(foldingResult!.getValue(node.endExpr));
      final stepVal = _numericFoldedValue(
        foldingResult!.getValue(node.stepExpr),
      );

      if (startVal != null && endVal != null && stepVal != null) {
        final iterCount = _constantForIterationCount(startVal, endVal, stepVal);
        if (iterCount != null &&
            iterCount > 0 &&
            iterCount <= _maxUnrollCount) {
          _emitUnrolledForLoop(node, startVal, stepVal, iterCount);
          return;
        }
      }
    }

    // Normal for-loop emission.
    final loop = _beginLoop();
    final base = _allocateRegister();
    final limitReg = _allocateRegister();
    final stepReg = _allocateRegister();

    _emitExpression(node.start, target: base);
    _emitExpression(node.endExpr, target: limitReg);

    _emitExpression(node.stepExpr, target: stepReg);

    final forPrepIndex = emitter.emitAsBx(
      opcode: LualikeIrOpcode.forPrep,
      a: base,
      sBx: 0,
    );

    final bodyStart = _currentInstructionIndex;

    _pushLocalScope();
    _declareLocal(node.varName.name, stepReg);
    _emitBlock(node.body, useNewScope: false);
    _popLocalScope();

    final forLoopIndex = emitter.emitAsBx(
      opcode: LualikeIrOpcode.forLoop,
      a: base,
      sBx: 0,
    );
    _extendRecentLocalDebugLifetime(
      node.varName.name,
      register: stepReg,
      endPc: forLoopIndex + 1,
    );

    final patchedForPrep = AsBxInstruction(
      opcode: LualikeIrOpcode.forPrep,
      a: base,
      sBx: forLoopIndex - forPrepIndex - 1,
    );
    builder.replaceInstruction(forPrepIndex, patchedForPrep);

    final forLoopOffset = bodyStart - (forLoopIndex + 1);
    final patchedForLoop = AsBxInstruction(
      opcode: LualikeIrOpcode.forLoop,
      a: base,
      sBx: forLoopOffset,
    );
    builder.replaceInstruction(forLoopIndex, patchedForLoop);

    _endLoop(loop);
    _releaseDownTo(base);
  }

  /// Unroll a for-loop with constant bounds into N sequential copies of
  /// the loop body, each with the loop variable bound to its iteration value.
  void _emitUnrolledForLoop(
    ForLoop node,
    num startVal,
    num stepVal,
    int iterCount,
  ) {
    for (var i = 0; i < iterCount; i++) {
      final iterValue = startVal + i * stepVal;
      final reg = _allocateRegister();

      _pushLocalScope();
      _declareLocal(node.varName.name, reg);
      _emitLoadConstantTo(reg, iterValue);
      _emitBlock(node.body, useNewScope: false);
      _popLocalScope();
      // The body may declare additional locals. Reclaim the complete copied
      // scope so all iterations reuse the same slots instead of growing
      // maxstack linearly with the iteration count.
      _releaseDownTo(reg);
    }
  }

  int? _constantForIterationCount(num start, num end, num step) {
    if (!start.isFinite || !end.isFinite || !step.isFinite || step == 0) {
      return null;
    }
    if ((step > 0 && start > end) || (step < 0 && start < end)) {
      return 0;
    }
    final span = (end - start) / step;
    if (!span.isFinite || span < 0) {
      return null;
    }
    return span.floor() + 1;
  }

  /// Returns whether duplicating [statements] preserves runtime semantics.
  ///
  /// Non-local control flow, declarations with identity, closures, nested
  /// loops, and attributed locals stay on the normal loop path. This is
  /// intentionally a whitelist: unsupported shapes cost an optimization, not
  /// correctness.
  bool _canSafelyUnrollBlock(List<AstNode> statements) {
    for (final statement in statements) {
      final safe = switch (statement) {
        Assignment() ||
        AssignmentIndexAccessExpr() ||
        ExpressionStatement() => !_containsFunctionLiteral(statement),
        LocalDeclaration(:final attributes) =>
          attributes.every((attribute) => attribute.isEmpty) &&
              !_containsFunctionLiteral(statement),
        IfStatement(
          :final cond,
          :final thenBlock,
          :final elseIfs,
          :final elseBlock,
        ) =>
          !_containsFunctionLiteral(cond) &&
              _canSafelyUnrollBlock(thenBlock) &&
              elseIfs.every(
                (clause) =>
                    !_containsFunctionLiteral(clause.cond) &&
                    _canSafelyUnrollBlock(clause.thenBlock),
              ) &&
              _canSafelyUnrollBlock(elseBlock),
        DoBlock(:final body) => _canSafelyUnrollBlock(body),
        _ => false,
      };
      if (!safe) {
        return false;
      }
    }
    return true;
  }

  bool _containsFunctionLiteral(AstNode node) {
    if (node is FunctionLiteral || node is! Dumpable) {
      return true;
    }

    bool inspect(Object? value) {
      if (value is Map) {
        if (value['type'] == 'FunctionLiteral' || value['type'] == 'Unknown') {
          return true;
        }
        return value.values.any(inspect);
      }
      if (value is Iterable) {
        return value.any(inspect);
      }
      return false;
    }

    return inspect((node as Dumpable).dump());
  }

  /// Emit a numeric load into a specific register.
  void _emitLoadConstantTo(int reg, num value) {
    _emitNumericConstant(reg, value);
  }

  bool _fitsSignedImmediate(int value) {
    final limit = LuaBytecodeInstructionLayout.offsetSBx;
    return value >= -limit && value <= limit;
  }

  void _emitNumericConstant(int reg, num value) {
    if (value is int && _fitsSignedImmediate(value)) {
      emitter.emitAsBx(opcode: LualikeIrOpcode.loadI, a: reg, sBx: value);
      return;
    }
    if (value is double) {
      final intValue = value.toInt();
      if (value == intValue.toDouble() && _fitsSignedImmediate(intValue)) {
        emitter.emitAsBx(opcode: LualikeIrOpcode.loadF, a: reg, sBx: intValue);
        return;
      }
    }

    final constant = value is int
        ? IntegerConstant(value)
        : NumberConstant(value.toDouble());
    final index = builder.addConstant(constant);
    emitter.emitABx(opcode: LualikeIrOpcode.loadK, a: reg, bx: index);
  }

  /// Extract a numeric value from a folded value, or null if not numeric.
  num? _numericFoldedValue(Object? value) {
    if (value is num) return value;
    if (value is BigInt) {
      try {
        return value.toInt();
      } on UnsupportedError {
        return null;
      }
    }
    return null;
  }

  void _emitForInLoop(ForInLoop node) {
    _trackSource(node);
    final loop = _beginLoop();
    if (node.iterators.isEmpty || node.names.isEmpty) {
      throw UnsupportedError('Generic for loop requires iterators and names');
    }

    final base = _allocateRegister();
    for (var offset = 1; offset <= 3; offset++) {
      _ensureRegister(base + offset);
    }

    final iteratorValues = _emitAssignmentValues(node.iterators, 4);
    try {
      for (var i = 0; i < 4; i++) {
        final sourceReg = iteratorValues.registers[i];
        final targetReg = base + i;
        if (sourceReg == targetReg) {
          continue;
        }
        emitter.emitABC(
          opcode: LualikeIrOpcode.move,
          a: targetReg,
          b: sourceReg,
          c: 0,
        );
      }
    } finally {
      _releaseDownTo(base + 4);
    }

    final loopVarRegs = <int>[];
    for (var i = 0; i < node.names.length; i++) {
      loopVarRegs.add(_ensureRegister(base + 3 + i));
    }

    final tforPrepIndex = emitter.emitAsBx(
      opcode: LualikeIrOpcode.tForPrep,
      a: base,
      sBx: 0,
    );

    final bodyStart = _currentInstructionIndex;

    _activeImplicitToBeClosedRegisters.add(base + 2);
    try {
      _pushLocalScope();
      for (var i = 0; i < node.names.length; i++) {
        _declareLocal(node.names[i].name, loopVarRegs[i]);
      }
      _emitBlock(node.body, useNewScope: false);
      _popLocalScope();
    } finally {
      _activeImplicitToBeClosedRegisters.removeLast();
    }

    final tforCallIndex = emitter.emitABC(
      opcode: LualikeIrOpcode.tForCall,
      a: base,
      b: 0,
      c: node.names.length,
    );

    final tforLoopIndex = emitter.emitAsBx(
      opcode: LualikeIrOpcode.tForLoop,
      a: base,
      sBx: 0,
    );
    for (var i = 0; i < node.names.length; i++) {
      _extendRecentLocalDebugLifetime(
        node.names[i].name,
        register: loopVarRegs[i],
        endPc: tforLoopIndex + 1,
      );
    }

    final patchedTforPrep = AsBxInstruction(
      opcode: LualikeIrOpcode.tForPrep,
      a: base,
      sBx: tforCallIndex - (tforPrepIndex + 1),
    );
    builder.replaceInstruction(tforPrepIndex, patchedTforPrep);

    final patchedTforLoop = AsBxInstruction(
      opcode: LualikeIrOpcode.tForLoop,
      a: base,
      sBx: bodyStart - (tforLoopIndex + 1),
    );
    builder.replaceInstruction(tforLoopIndex, patchedTforLoop);

    // Breaks must land on the closing instruction so the loop's implicit
    // to-be-closed slot is finalized before control leaves the loop.
    _endLoop(loop);
    emitter.emitABC(opcode: LualikeIrOpcode.close, a: base, b: 0, c: 0);
    _releaseDownTo(base);
  }

  void _emitFunctionDef(FunctionDef node) {
    _trackSource(node);
    final register = _allocateRegister();
    final simpleName = node.name.first.name;
    final hasSimpleName = !node.implicitSelf && node.name.rest.isEmpty;
    final declaresSimpleGlobal =
        node.explicitGlobal && hasSimpleName && node.name.method == null;
    if (declaresSimpleGlobal) {
      _declareGlobalBinding(simpleName);
    }
    final currentBinding = hasSimpleName
        ? _resolveCurrentFunctionBinding(simpleName)
        : const _CurrentFunctionBinding.none();
    final debugName = node.implicitSelf
        ? node.name.method!.name
        : node.name.rest.isNotEmpty
        ? node.name.rest.last.name
        : simpleName;
    final localTarget = hasSimpleName && !node.explicitGlobal
        ? currentBinding.register
        : null;
    final upvalueTarget =
        hasSimpleName &&
            !node.explicitGlobal &&
            localTarget == null &&
            !currentBinding.isGlobal
        ? _resolveUpvalueIndex(simpleName)
        : null;
    final debugNameWhat = switch ((
      node.implicitSelf,
      hasSimpleName,
      localTarget,
      upvalueTarget,
    )) {
      (true, _, _, _) => 'method',
      (false, false, _, _) => 'field',
      (false, true, int _, _) => 'local',
      (false, true, null, int _) => 'upvalue',
      _ => 'global',
    };
    final prototypeIndex = _compileFunctionBody(
      node.body,
      debugName: debugName,
      debugNameWhat: debugNameWhat,
      declaredGlobals: declaresSimpleGlobal ? <String>{simpleName} : const {},
      implicitSelf: node.implicitSelf,
    );
    emitter.emitABx(
      opcode: LualikeIrOpcode.closure,
      a: register,
      bx: prototypeIndex,
    );

    final rest = node.name.rest;
    if (!node.implicitSelf && rest.isEmpty) {
      final name = node.name.first.name;
      final binding = node.explicitGlobal
          ? const _CurrentFunctionBinding.global()
          : _resolveCurrentFunctionBinding(name);
      final localReg = binding.register;
      if (localReg != null) {
        emitter.emitABC(
          opcode: LualikeIrOpcode.move,
          a: localReg,
          b: register,
          c: 0,
        );
        _releaseRegister(register);
        return;
      }

      final upvalueIndex = node.explicitGlobal || binding.isGlobal
          ? null
          : _resolveUpvalueIndex(name);
      if (upvalueIndex != null) {
        emitter.emitABC(
          opcode: LualikeIrOpcode.setUpval,
          a: 0,
          b: upvalueIndex,
          c: register,
        );
        _releaseRegister(register);
        return;
      }

      if (_emitEnvFieldWrite(name, register)) {
        _releaseRegister(register);
        return;
      }

      final constantIndex = _ensureConstantIndex(name);
      emitter.emitABC(
        opcode: LualikeIrOpcode.setTabUp,
        a: 0,
        b: constantIndex,
        c: register,
      );
      _releaseRegister(register);
      return;
    }

    late final String fieldName;
    final tablePath = <Identifier>[];

    if (node.implicitSelf) {
      fieldName = node.name.method!.name;
      tablePath.add(node.name.first);
      tablePath.addAll(rest);
    } else {
      fieldName = rest.last.name;
      tablePath.add(node.name.first);
      tablePath.addAll(rest.take(rest.length - 1));
    }

    if (tablePath.isEmpty) {
      final envReg = _lookupLocal('_ENV');
      final constantIndex = _ensureConstantIndex(fieldName);
      if (envReg != null) {
        emitter.emitABC(
          opcode: LualikeIrOpcode.setField,
          a: envReg,
          b: constantIndex,
          c: register,
        );
      } else {
        emitter.emitABC(
          opcode: LualikeIrOpcode.setTabUp,
          a: 0,
          b: constantIndex,
          c: register,
        );
      }
      _releaseRegister(register);
      return;
    }

    final usesEnv = tablePath.length == 1 && tablePath.first.name == '_ENV';
    final fieldIndex = _ensureConstantIndex(fieldName);

    if (usesEnv) {
      final envReg = _lookupLocal('_ENV');
      if (envReg != null) {
        emitter.emitABC(
          opcode: LualikeIrOpcode.setField,
          a: envReg,
          b: fieldIndex,
          c: register,
        );
      } else {
        emitter.emitABC(
          opcode: LualikeIrOpcode.setTabUp,
          a: 0,
          b: fieldIndex,
          c: register,
        );
      }
      _releaseRegister(register);
      return;
    }

    final tableExpr = _buildTableExpression(tablePath);
    final tableReg = _emitExpression(tableExpr);
    emitter.emitABC(
      opcode: LualikeIrOpcode.setField,
      a: tableReg,
      b: fieldIndex,
      c: register,
    );
    _releaseDownTo(_firstFreeRegister());
  }

  void _emitLocalFunctionDef(LocalFunctionDef node) {
    _trackSource(node);
    final register = _allocateRegister();
    _declareLocal(node.name.name, register);
    final prototypeIndex = _compileFunctionBody(
      node.funcBody,
      debugName: node.name.name,
      debugNameWhat: 'local',
    );
    emitter.emitABx(
      opcode: LualikeIrOpcode.closure,
      a: register,
      bx: prototypeIndex,
    );
  }

  int _compileFunctionBody(
    FunctionBody body, {
    String? debugName,
    String debugNameWhat = '',
    Set<String> declaredGlobals = const <String>{},
    bool implicitSelf = false,
  }) {
    final positionalParams = <String>[
      for (final param in body.parameters ?? const <Identifier>[]) param.name,
    ];

    if (implicitSelf || body.implicitSelf) {
      if (positionalParams.isEmpty || positionalParams.first != 'self') {
        positionalParams.insert(0, 'self');
      }
    }

    final childBuilder = builder.createChild();
    childBuilder.builder.preferredDebugName = debugName;
    childBuilder.builder.preferredDebugNameWhat = debugNameWhat;
    final childContext = _PrototypeContext(
      childBuilder.builder,
      parent: this,
      parameterNames: positionalParams,
      isVararg: body.isVararg,
      foldingResult: foldingResult,
      enableLoopUnrolling: enableLoopUnrolling,
      preserveDebug: preserveDebug,
    );
    for (final name in declaredGlobals) {
      childContext._declareGlobalBinding(name);
    }
    if (body.varargName case final Identifier varargName) {
      final register = childContext._allocateRegister();
      childContext._declareLocal(varargName.name, register);
      childBuilder.builder.namedVarargRegister = register;
    }

    final bodyTerminates = childContext._emitBlock(
      body.body,
      useNewScope: false,
    );
    childContext.finalize(bodyTerminates: bodyTerminates);
    return childBuilder.index;
  }

  int _emitFunctionLiteral(
    FunctionLiteral node, {
    int? target,
    String? debugName,
    String debugNameWhat = '',
  }) {
    final originalTarget = target;
    int? preservedLocalRegister;
    if (target != null && _isRegisterOccupiedByLocal(target)) {
      preservedLocalRegister = _allocateRegister();
      emitter.emitABC(
        opcode: LualikeIrOpcode.move,
        a: preservedLocalRegister,
        b: target,
        c: 0,
      );
      _reassignLocalRegister(target, preservedLocalRegister);
    }

    int register;
    if (preservedLocalRegister != null) {
      register = _allocateRegister();
    } else {
      register = _materializeRegister(target);
    }
    final prototypeIndex = _compileFunctionBody(
      node.funcBody,
      debugName: debugName,
      debugNameWhat: debugNameWhat,
    );
    emitter.emitABx(
      opcode: LualikeIrOpcode.closure,
      a: register,
      bx: prototypeIndex,
    );
    if (originalTarget != null && register != originalTarget) {
      emitter.emitABC(
        opcode: LualikeIrOpcode.move,
        a: originalTarget,
        b: register,
        c: 0,
      );
      _releaseRegister(register);
      return originalTarget;
    }
    return register;
  }

  int _emitVarArg({int? target, int resultCount = 1}) {
    _ensureVarargAvailable();
    final register = _materializeRegister(target);
    final bOperand = resultCount == 0 ? 0 : resultCount + 1;
    emitter.emitABC(
      opcode: LualikeIrOpcode.varArg,
      a: register,
      b: bOperand,
      c: 0,
    );
    return register;
  }

  int _emitConditionJump(AstNode cond, {required bool jumpWhenTrue}) {
    final condReg = _emitExpression(cond);
    emitter.emitABC(
      opcode: LualikeIrOpcode.test,
      a: condReg,
      b: 0,
      c: 0,
      k: jumpWhenTrue,
    );
    final jumpIndex = _emitJumpPlaceholder();
    _releaseRegister(condReg);
    return jumpIndex;
  }

  int _emitJumpPlaceholder() {
    return emitter.emitAsJ(opcode: LualikeIrOpcode.jmp, sJ: 0);
  }

  bool _emitBlock(List<AstNode> statements, {bool useNewScope = true}) {
    var returned = false;
    if (useNewScope) {
      _pushLocalScope();
    }
    for (final statement in statements) {
      if (returned) {
        if (statement is Label) {
          emitStatement(statement);
          returned = false;
        }
        continue;
      }
      if (emitStatement(statement)) {
        returned = true;
      }
    }
    if (useNewScope) {
      _popLocalScope();
    }
    return returned;
  }

  int _emitLogicalBinaryExpression(BinaryExpression node, {int? target}) {
    _trackSource(node);
    final isAnd = node.op == 'and';
    final tempReg = _emitExpression(node.left);
    emitter.emitABC(
      opcode: LualikeIrOpcode.test,
      a: tempReg,
      b: 0,
      c: 0,
      k: !isAnd,
    );
    final jumpIndex = _emitJumpPlaceholder();
    _emitExpression(node.right, target: tempReg);
    _patchJump(jumpIndex, _currentInstructionIndex);

    if (target != null) {
      final destination = _ensureRegister(target);
      if (destination != tempReg) {
        emitter.emitABC(
          opcode: LualikeIrOpcode.move,
          a: destination,
          b: tempReg,
          c: 0,
        );
        _releaseRegister(tempReg);
      }
      return destination;
    }

    return tempReg;
  }

  int get _currentInstructionIndex => builder.instructions.length;

  void _patchJump(int jumpIndex, int targetIndex) {
    final instruction = builder.instructions[jumpIndex] as AsJInstruction;
    final offset = targetIndex - jumpIndex - 1;
    builder.replaceInstruction(
      jumpIndex,
      AsJInstruction(opcode: instruction.opcode, sJ: offset),
    );
  }

  _CallEmissionResult _emitFunctionCall(
    FunctionCall node, {
    bool discardResult = false,
    bool asTailCall = false,
    int? resultCount,
    bool captureAll = false,
    int? baseRegister,
  }) {
    _trackSource(node);
    assert(
      !(captureAll && resultCount != null),
      'Cannot request a fixed result count when capturing all results.',
    );

    var base = baseRegister != null
        ? _ensureRegister(baseRegister)
        : _allocateRegister();
    if (baseRegister == null) {
      while (_isRegisterOccupiedByLocal(base)) {
        base = _allocateRegister();
      }
    }
    _emitExpression(node.name, target: base);

    final argRegs = <int>[];
    var hasVariadicArgs = false;
    for (var i = 0; i < node.args.length; i++) {
      final argument = node.args[i];
      // CALL reads a contiguous window, even when evaluating the callee or
      // an earlier argument leaves temporary registers above that window.
      final reg = _ensureRegister(base + i + 1);
      argRegs.add(reg);
      final isLastArg = i == node.args.length - 1;
      if (argument is VarArg) {
        final requested = isLastArg ? 0 : 1;
        _emitVarArg(target: reg, resultCount: requested);
        if (requested == 0) {
          hasVariadicArgs = true;
        }
      } else if (argument is FunctionCall && isLastArg) {
        final call = _emitFunctionCall(
          argument,
          captureAll: true,
          baseRegister: reg,
        );
        if (call.capturesAll) {
          hasVariadicArgs = true;
        }
      } else if (argument is MethodCall && isLastArg) {
        final call = _emitMethodCall(
          argument,
          captureAll: true,
          baseRegister: reg,
        );
        if (call.capturesAll) {
          hasVariadicArgs = true;
        }
      } else {
        _emitExpression(argument, target: reg);
      }
    }

    final bOperand = hasVariadicArgs ? 0 : argRegs.length + 1;
    final opcode = asTailCall ? LualikeIrOpcode.tailCall : LualikeIrOpcode.call;

    int producedResults = 0;
    final int cOperand;
    if (asTailCall) {
      cOperand = 0;
    } else if (discardResult) {
      cOperand = 1;
    } else if (captureAll) {
      cOperand = 0;
    } else {
      final requested = resultCount ?? 1;
      cOperand = requested + 1;
      producedResults = requested;
    }

    emitter.emitABC(opcode: opcode, a: base, b: bOperand, c: cOperand);

    if (hasVariadicArgs || captureAll) {
      while (_nextRegister > base + 1) {
        _releaseRegister(_nextRegister - 1);
      }
    }

    if (baseRegister == null && !hasVariadicArgs && !captureAll) {
      _releaseDownTo(base + 1);
    }

    if (asTailCall || discardResult) {
      _releaseRegister(base);
    } else if (!captureAll) {
      final requested = resultCount ?? 1;
      if (requested > 1) {
        _ensureRegister(base + requested - 1);
      }
    }

    return _CallEmissionResult(
      base: base,
      resultCount: producedResults,
      capturesAll: captureAll || asTailCall,
    );
  }

  _CallEmissionResult _emitMethodCall(
    MethodCall node, {
    bool discardResult = false,
    bool asTailCall = false,
    int? resultCount,
    bool captureAll = false,
    int? baseRegister,
  }) {
    _trackSource(node);
    if (node.methodName is! Identifier) {
      throw UnsupportedError(
        'Lualike IR compiler requires identifier method names for method calls.',
      );
    }

    final methodIdentifier = node.methodName as Identifier;
    var funcReg = baseRegister != null
        ? _ensureRegister(baseRegister)
        : _allocateRegister();
    if (baseRegister == null) {
      while (_isRegisterOccupiedByLocal(funcReg)) {
        funcReg = _allocateRegister();
      }
    }
    final fieldIndex = _ensureConstantIndex(methodIdentifier.name);

    final argRegs = <int>[];
    var hasVariadicArgs = false;
    _ensureRegister(funcReg + 1);
    final objectReg = _emitExpression(node.prefix, target: funcReg + 1);
    emitter.emitABC(
      opcode: LualikeIrOpcode.selfOp,
      a: funcReg,
      b: objectReg,
      c: fieldIndex,
    );
    argRegs.add(funcReg + 1);

    for (var i = 0; i < node.args.length; i++) {
      final reg = funcReg + 2 + i;
      _ensureRegister(reg);
      argRegs.add(reg);
      final argument = node.args[i];
      final isLastArg = i == node.args.length - 1;
      if (argument is VarArg) {
        final requested = isLastArg ? 0 : 1;
        _emitVarArg(target: reg, resultCount: requested);
        if (requested == 0) {
          hasVariadicArgs = true;
        }
      } else if (argument is FunctionCall && isLastArg) {
        final call = _emitFunctionCall(
          argument,
          captureAll: true,
          baseRegister: reg,
        );
        if (call.capturesAll) {
          hasVariadicArgs = true;
        }
      } else if (argument is MethodCall && isLastArg) {
        final call = _emitMethodCall(
          argument,
          captureAll: true,
          baseRegister: reg,
        );
        if (call.capturesAll) {
          hasVariadicArgs = true;
        }
      } else {
        _emitExpression(argument, target: reg);
      }
    }

    final opcode = asTailCall ? LualikeIrOpcode.tailCall : LualikeIrOpcode.call;
    final bOperand = hasVariadicArgs ? 0 : argRegs.length + 1;

    int producedResults = 0;
    final int cOperand;
    if (asTailCall) {
      cOperand = 0;
    } else if (discardResult) {
      cOperand = 1;
    } else if (captureAll) {
      cOperand = 0;
    } else {
      final requested = resultCount ?? 1;
      cOperand = requested + 1;
      producedResults = requested;
    }

    emitter.emitABC(opcode: opcode, a: funcReg, b: bOperand, c: cOperand);

    if (hasVariadicArgs || captureAll) {
      while (_nextRegister > funcReg + 1) {
        _releaseRegister(_nextRegister - 1);
      }
    }

    if (!hasVariadicArgs && !captureAll) {
      for (var i = argRegs.length - 1; i >= 0; i--) {
        _releaseRegister(argRegs[i]);
      }
    }

    if (asTailCall || discardResult) {
      _releaseRegister(funcReg);
    } else if (!captureAll) {
      final requested = resultCount ?? 1;
      if (requested > 1) {
        _ensureRegister(funcReg + requested - 1);
      }
    }

    return _CallEmissionResult(
      base: funcReg,
      resultCount: producedResults,
      capturesAll: captureAll || asTailCall,
    );
  }

  int _useCallResult(_CallEmissionResult call, {int? target}) {
    final base = call.base;
    if (target != null) {
      final dest = _materializeRegister(target);
      if (dest != base) {
        emitter.emitABC(opcode: LualikeIrOpcode.move, a: dest, b: base, c: 0);
        _releaseRegister(base);
      }
      return dest;
    }
    return base;
  }

  void _emitExpressionAndDiscard(AstNode expr) {
    switch (expr) {
      case FunctionCall():
        _emitFunctionCall(expr, discardResult: true);
        return;
      case MethodCall():
        _emitMethodCall(expr, discardResult: true);
        return;
      case VarArg():
        final reg = _emitVarArg();
        _releaseRegister(reg);
        return;
      default:
        final reg = _emitExpression(expr);
        _releaseRegister(reg);
    }
  }

  /// Emit expressions for an assignment or local declaration.
  ///
  /// If [targetRegisters] is provided, each expression tries to write
  /// directly into its slot, avoiding a followup MOVE.  Simple literals
  /// (LOADI, LOADK, etc.) honor this directly; complex expressions may
  /// fall back to a temp and rely on the caller's MOVE that follows.
  _ExpressionListResult _emitAssignmentValues(
    List<AstNode> exprs,
    int targetCount, {
    List<int>? targetRegisters,
  }) {
    final registers = <int>[];
    final temporaries = <int>[];

    for (var i = 0; i < exprs.length; i++) {
      final expr = exprs[i];
      final isLast = i == exprs.length - 1;
      final needValue = registers.length < targetCount;
      final remainingTargets = targetCount - registers.length;
      final preferredReg = targetRegisters != null && i < targetRegisters.length
          ? targetRegisters[i]
          : null;

      if (!needValue) {
        _emitExpressionAndDiscard(expr);
        continue;
      }

      if (isLast && expr is FunctionCall) {
        // Pass preferredReg as base so results land directly in the
        // named variable registers (eliminates MOVEs from temp to target).
        final call = _emitFunctionCall(
          expr,
          resultCount: remainingTargets,
          baseRegister: preferredReg,
        );
        final base = call.base;
        if (remainingTargets > 1) {
          _ensureRegister(base + remainingTargets - 1);
        }
        for (var offset = 0; offset < remainingTargets; offset++) {
          registers.add(base + offset);
          temporaries.add(base + offset);
        }
        continue;
      }

      if (isLast && expr is MethodCall) {
        final call = _emitMethodCall(expr, resultCount: remainingTargets);
        final base = call.base;
        if (remainingTargets > 1) {
          _ensureRegister(base + remainingTargets - 1);
        }
        for (var offset = 0; offset < remainingTargets; offset++) {
          registers.add(base + offset);
          temporaries.add(base + offset);
        }
        continue;
      }

      if (isLast && expr is VarArg) {
        final resultReg = _emitVarArg(resultCount: remainingTargets);
        if (remainingTargets > 1) {
          _ensureRegister(resultReg + remainingTargets - 1);
        }
        for (var offset = 0; offset < remainingTargets; offset++) {
          registers.add(resultReg + offset);
          temporaries.add(resultReg + offset);
        }
        continue;
      }

      final reg = _emitExpression(expr, target: preferredReg);
      registers.add(reg);
      temporaries.add(reg);
    }

    while (registers.length < targetCount) {
      final reg = _allocateRegister();
      emitter.emitABC(opcode: LualikeIrOpcode.loadNil, a: reg, b: 0, c: 0);
      registers.add(reg);
      temporaries.add(reg);
    }

    return _ExpressionListResult(
      registers: registers,
      temporaries: temporaries,
    );
  }

  int _emitBinaryExpression(BinaryExpression node, {int? target}) {
    _trackSource(node);
    if (node.op == 'and' || node.op == 'or') {
      return _emitLogicalBinaryExpression(node, target: target);
    }

    if (node.op == '..') {
      return _emitConcatenation(node, target: target);
    }

    final isComparison = const {
      '==',
      '~=',
      '!=',
      '<',
      '>',
      '<=',
      '>=',
    }.contains(node.op);
    // Target register is safe to use as output: the bytecode VM reads B
    // and C operands before writing to A, so ADD 0,0,1 is always correct
    // even when A overlaps a source register.  The Identifier expression
    // handler still creates temp copies for multi-expression sequences
    // (return a+b, a-1) so expression evaluation won't trample shared
    // variable registers.
    final canWriteDirectlyToTarget = !isComparison && target != null;

    final leftReg = isComparison
        ? _emitExpression(node.left)
        : _emitExpression(
            node.left,
            target: canWriteDirectlyToTarget ? target : null,
          );
    final resultReg = target != null ? _materializeRegister(target) : leftReg;

    final literalInfo = _literalValue(node.right);
    final literalValue = literalInfo.value;

    if (isComparison) {
      if (literalInfo.isLiteral) {
        final handled = switch (node.op) {
          '==' => _emitEqualityWithLiteral(
            leftReg,
            resultReg,
            literalValue,
            negate: false,
          ),
          '~=' || '!=' => _emitEqualityWithLiteral(
            leftReg,
            resultReg,
            literalValue,
            negate: true,
          ),
          '<' => _emitRelationalWithLiteral(
            leftReg,
            resultReg,
            literalValue,
            LualikeIrOpcode.ltI,
          ),
          '<=' => _emitRelationalWithLiteral(
            leftReg,
            resultReg,
            literalValue,
            LualikeIrOpcode.leI,
          ),
          '>' => _emitRelationalWithLiteral(
            leftReg,
            resultReg,
            literalValue,
            LualikeIrOpcode.gtI,
          ),
          '>=' => _emitRelationalWithLiteral(
            leftReg,
            resultReg,
            literalValue,
            LualikeIrOpcode.geI,
          ),
          _ => false,
        };
        if (handled) {
          _releaseDownTo(_releaseFloorForResult(resultReg));
          return resultReg;
        }
      }

      // A local comparison operand is read-only, so use its binding directly.
      // Materializing it into leftReg would overwrite the left operand before
      // EQ/LT/LE reads it.
      final rightReg = _emitReadOnlyComparisonOperand(node.right);
      switch (node.op) {
        case '==':
          emitter.emitABC(
            opcode: LualikeIrOpcode.eq,
            a: resultReg,
            b: leftReg,
            c: rightReg,
            k: true,
          );
          break;
        case '~=':
        case '!=':
          emitter.emitABC(
            opcode: LualikeIrOpcode.eq,
            a: resultReg,
            b: leftReg,
            c: rightReg,
            k: false,
          );
          break;
        case '<':
          emitter.emitABC(
            opcode: LualikeIrOpcode.lt,
            a: resultReg,
            b: leftReg,
            c: rightReg,
            k: true,
          );
          break;
        case '>':
          emitter.emitABC(
            opcode: LualikeIrOpcode.lt,
            a: resultReg,
            b: rightReg,
            c: leftReg,
            k: true,
          );
          break;
        case '<=':
          emitter.emitABC(
            opcode: LualikeIrOpcode.le,
            a: resultReg,
            b: leftReg,
            c: rightReg,
            k: true,
          );
          break;
        case '>=':
          emitter.emitABC(
            opcode: LualikeIrOpcode.le,
            a: resultReg,
            b: rightReg,
            c: leftReg,
            k: true,
          );
          break;
      }
      _releaseDownTo(_releaseFloorForResult(resultReg));
      return resultReg;
    }

    if (literalInfo.isLiteral && literalValue is int) {
      final intLiteral = literalValue;
      if (node.op == '<<' && intLiteral >= 0 && intLiteral <= 255) {
        emitter.emitABC(
          opcode: LualikeIrOpcode.shlI,
          a: leftReg,
          b: leftReg,
          c: intLiteral & 0x1FF,
        );
        final finalReg = _finalizeBinaryResult(
          leftReg,
          target: target,
          canWriteDirectlyToTarget: canWriteDirectlyToTarget,
        );
        _releaseDownTo(_releaseFloorForResult(finalReg));
        return finalReg;
      }
      if (node.op == '>>' && intLiteral >= 0 && intLiteral <= 255) {
        emitter.emitABC(
          opcode: LualikeIrOpcode.shrI,
          a: leftReg,
          b: leftReg,
          c: intLiteral & 0x1FF,
        );
        final finalReg = _finalizeBinaryResult(
          leftReg,
          target: target,
          canWriteDirectlyToTarget: canWriteDirectlyToTarget,
        );
        _releaseDownTo(_releaseFloorForResult(finalReg));
        return finalReg;
      }
    }

    // Prefer ADDI (luac55) for encodable integer immediates before ADDK.
    if (literalInfo.isLiteral && literalValue is int && node.op == '+') {
      final imm = literalValue;
      if (LuaBytecodeInstructionLayout.fitsSignedArgC(imm)) {
        emitter.emitABC(
          opcode: LualikeIrOpcode.addI,
          a: leftReg,
          b: leftReg,
          c: imm,
          k: true,
        );
        final finalReg = _finalizeBinaryResult(
          leftReg,
          target: target,
          canWriteDirectlyToTarget: canWriteDirectlyToTarget,
        );
        _releaseDownTo(_releaseFloorForResult(finalReg));
        return finalReg;
      }
    }
    // `x - n` as SUBI with n when it fits (lowered to ADDI + __sub event).
    // Lowering emits ADDI with C = -n, so both n and -n must fit signed C
    // (range -127..128). n=128 fits, but -128 does not — fall through to SUBK.
    if (literalInfo.isLiteral && literalValue is int && node.op == '-') {
      final imm = literalValue;
      if (LuaBytecodeInstructionLayout.fitsSignedArgC(imm) &&
          LuaBytecodeInstructionLayout.fitsSignedArgC(-imm)) {
        emitter.emitABC(
          opcode: LualikeIrOpcode.subI,
          a: leftReg,
          b: leftReg,
          c: imm,
          k: true,
        );
        final finalReg = _finalizeBinaryResult(
          leftReg,
          target: target,
          canWriteDirectlyToTarget: canWriteDirectlyToTarget,
        );
        _releaseDownTo(_releaseFloorForResult(finalReg));
        return finalReg;
      }
    }

    if (literalInfo.isLiteral && literalValue is num) {
      final numericValue = literalValue;
      final opcode = _opcodeForBinaryConstant(node.op);
      if (opcode != null) {
        final constantIndex = _ensureConstantIndex(numericValue);
        emitter.emitABC(
          opcode: opcode,
          a: leftReg,
          b: leftReg,
          c: constantIndex,
          k: true,
        );
        final finalReg = _finalizeBinaryResult(
          leftReg,
          target: target,
          canWriteDirectlyToTarget: canWriteDirectlyToTarget,
        );
        _releaseDownTo(_releaseFloorForResult(finalReg));
        return finalReg;
      }
    }

    if (literalInfo.isLiteral) {
      final value = literalValue;
      final handled = switch (node.op) {
        '==' => _emitEqualityWithLiteral(
          leftReg,
          leftReg,
          value,
          negate: false,
        ),
        '~=' ||
        '!=' => _emitEqualityWithLiteral(leftReg, leftReg, value, negate: true),
        '<' => _emitRelationalWithLiteral(
          leftReg,
          leftReg,
          value,
          LualikeIrOpcode.ltI,
        ),
        '<=' => _emitRelationalWithLiteral(
          leftReg,
          leftReg,
          value,
          LualikeIrOpcode.leI,
        ),
        '>' => _emitRelationalWithLiteral(
          leftReg,
          leftReg,
          value,
          LualikeIrOpcode.gtI,
        ),
        '>=' => _emitRelationalWithLiteral(
          leftReg,
          leftReg,
          value,
          LualikeIrOpcode.geI,
        ),
        _ => false,
      };
      if (handled) {
        return _finalizeBinaryResult(
          leftReg,
          target: target,
          canWriteDirectlyToTarget: canWriteDirectlyToTarget,
        );
      }
    }

    final rightReg = _emitExpression(node.right);

    switch (node.op) {
      case '==':
        emitter.emitABC(
          opcode: LualikeIrOpcode.eq,
          a: leftReg,
          b: leftReg,
          c: rightReg,
          k: true,
        );
        break;
      case '~=':
      case '!=':
        // Inverted EQ (k=false): skip next when condition IS true,
        // giving `not equal` semantics without a separate NOT instruction.
        emitter.emitABC(
          opcode: LualikeIrOpcode.eq,
          a: leftReg,
          b: leftReg,
          c: rightReg,
          k: false,
        );
        break;
      case '<':
        emitter.emitABC(
          opcode: LualikeIrOpcode.lt,
          a: leftReg,
          b: leftReg,
          c: rightReg,
        );
        break;
      case '>':
        emitter.emitABC(
          opcode: LualikeIrOpcode.lt,
          a: leftReg,
          b: rightReg,
          c: leftReg,
        );
        break;
      case '<=':
        emitter.emitABC(
          opcode: LualikeIrOpcode.le,
          a: leftReg,
          b: leftReg,
          c: rightReg,
        );
        break;
      case '>=':
        emitter.emitABC(
          opcode: LualikeIrOpcode.le,
          a: leftReg,
          b: rightReg,
          c: leftReg,
        );
        break;
      case '..':
        _releaseRegister(rightReg);
        _releaseRegister(leftReg);
        return _emitConcatenation(node, target: target);
      default:
        final opcode = _opcodeForBinary(node.op);
        if (opcode == null) {
          _releaseRegister(rightReg);
          throw UnsupportedError(
            'Operator ${node.op} is not supported by lualike IR compiler',
          );
        }
        emitter.emitABC(opcode: opcode, a: leftReg, b: leftReg, c: rightReg);
    }

    final finalReg = _finalizeBinaryResult(
      leftReg,
      target: target,
      canWriteDirectlyToTarget: canWriteDirectlyToTarget,
    );
    _releaseDownTo(_releaseFloorForResult(finalReg));
    return finalReg;
  }

  int _finalizeBinaryResult(
    int valueReg, {
    required int? target,
    required bool canWriteDirectlyToTarget,
  }) {
    if (target == null || canWriteDirectlyToTarget || target == valueReg) {
      return valueReg;
    }

    final dest = _materializeRegister(target);
    emitter.emitABC(opcode: LualikeIrOpcode.move, a: dest, b: valueReg, c: 0);
    return dest;
  }

  /// Returns a comparison source without clobbering another live operand.
  ///
  /// Local identifiers can be read from their binding register. Other
  /// expressions still need normal evaluation into a temporary register.
  int _emitReadOnlyComparisonOperand(AstNode node) {
    if (node case Identifier(:final name)) {
      final localReg = _resolveCurrentFunctionBinding(name).register;
      if (localReg != null) {
        return localReg;
      }
    }
    return _emitExpression(node);
  }

  int _releaseFloorForResult(int resultReg) {
    final firstFree = _firstFreeRegister();
    final keepResultFloor = resultReg + 1;
    return keepResultFloor > firstFree ? keepResultFloor : firstFree;
  }

  int _emitConcatenation(BinaryExpression node, {int? target}) {
    final operands = <AstNode>[];

    void collect(AstNode expr) {
      if (expr is BinaryExpression && expr.op == '..') {
        collect(expr.left);
        collect(expr.right);
      } else {
        operands.add(expr);
      }
    }

    collect(node);

    if (operands.isEmpty) {
      throw StateError('Concatenation requires at least one operand.');
    }

    final tempRegs = <int>[];
    for (final operand in operands) {
      final reg = _allocateRegister();
      _emitExpression(operand, target: reg);
      tempRegs.add(reg);
    }

    final baseReg = tempRegs.first;
    final lastReg = tempRegs.last;
    emitter.emitABC(
      opcode: LualikeIrOpcode.concat,
      a: baseReg,
      b: baseReg,
      c: lastReg,
    );

    for (var i = tempRegs.length - 1; i >= 1; i--) {
      _releaseRegister(tempRegs[i]);
    }

    final resultReg = tempRegs.first;
    if (target != null && resultReg != target) {
      emitter.emitABC(
        opcode: LualikeIrOpcode.move,
        a: target,
        b: resultReg,
        c: 0,
      );
      _releaseRegister(resultReg);
      return target;
    }

    return resultReg;
  }

  LualikeIrOpcode? _opcodeForBinary(String operatorToken) {
    return switch (operatorToken) {
      '+' => LualikeIrOpcode.add,
      '-' => LualikeIrOpcode.sub,
      '*' => LualikeIrOpcode.mul,
      '/' => LualikeIrOpcode.div,
      '%' => LualikeIrOpcode.mod,
      '^' => LualikeIrOpcode.pow,
      '//' => LualikeIrOpcode.idiv,
      '&' => LualikeIrOpcode.band,
      '|' => LualikeIrOpcode.bor,
      '~' => LualikeIrOpcode.bxor,
      '<<' => LualikeIrOpcode.shl,
      '>>' => LualikeIrOpcode.shr,
      '..' => LualikeIrOpcode.concat,
      _ => null,
    };
  }

  LualikeIrOpcode? _opcodeForBinaryConstant(String operatorToken) {
    return switch (operatorToken) {
      '+' => LualikeIrOpcode.addK,
      '-' => LualikeIrOpcode.subK,
      '*' => LualikeIrOpcode.mulK,
      '/' => LualikeIrOpcode.divK,
      '%' => LualikeIrOpcode.modK,
      '^' => LualikeIrOpcode.powK,
      '//' => LualikeIrOpcode.idivK,
      '&' => LualikeIrOpcode.bandK,
      '|' => LualikeIrOpcode.borK,
      '~' => LualikeIrOpcode.bxorK,
      _ => null,
    };
  }

  num? _numericLiteralValue(AstNode node) {
    switch (node) {
      case NumberLiteral(value: final value):
        if (value is int) {
          return value;
        }
        if (value is double) {
          return value;
        }
        if (value is BigInt && value.bitLength <= 63) {
          return value.toInt();
        }
        return null;
      case UnaryExpression(op: '-', expr: final expr):
        final inner = _numericLiteralValue(expr);
        return inner == null ? null : -inner;
      default:
        return null;
    }
  }

  bool _fitsInlineTableIntegerIndex(int index) => index >= 0 && index <= 0xFF;

  bool _fitsInlineCompareInteger(int value) =>
      value >= -LuaBytecodeInstructionLayout.offsetSB &&
      value <= LuaBytecodeInstructionLayout.offsetSB;

  ({bool isLiteral, Object? value}) _literalValue(AstNode node) {
    switch (node) {
      case NilValue():
        return (isLiteral: true, value: null);
      case BooleanLiteral(value: final value):
        return (isLiteral: true, value: value);
      case StringLiteral(:final bytes):
        return (isLiteral: true, value: String.fromCharCodes(bytes));
      case NumberLiteral():
      case UnaryExpression():
        final numeric = _numericLiteralValue(node);
        return (isLiteral: numeric != null, value: numeric);
      default:
        return (isLiteral: false, value: null);
    }
  }

  bool _emitEqualityWithLiteral(
    int leftReg,
    int resultReg,
    Object? value, {
    required bool negate,
  }) {
    // k=true for `==` (skip JMP when NOT equal, i.e. condition FALSE).
    // k=false for `~=` (skip JMP when equal, i.e. condition TRUE).
    // The lowering passes instruction.k through instead of hardcoding true.
    if (value is int && _fitsInlineCompareInteger(value)) {
      emitter.emitABC(
        opcode: LualikeIrOpcode.eqI,
        a: resultReg,
        b: leftReg,
        c: value,
        k: !negate,
      );
    } else {
      final constantIndex = _ensureConstantIndex(value);
      emitter.emitABC(
        opcode: LualikeIrOpcode.eqK,
        a: resultReg,
        b: leftReg,
        c: constantIndex,
        k: !negate,
      );
    }

    return true;
  }

  bool _emitRelationalWithLiteral(
    int leftReg,
    int resultReg,
    Object? value,
    LualikeIrOpcode opcode,
  ) {
    if (value is! int || !_fitsInlineCompareInteger(value)) {
      return false;
    }
    emitter.emitABC(
      opcode: opcode,
      a: resultReg,
      b: leftReg,
      c: value,
      k: true,
    );
    return true;
  }

  bool _isEnvIdentifier(AstNode node) {
    return node is Identifier && node.name == '_ENV';
  }

  AstNode _buildTableExpression(List<Identifier> path) {
    if (path.isEmpty) {
      throw ArgumentError('Table path must contain at least one segment.');
    }
    AstNode expr = Identifier(path.first.name);
    for (var i = 1; i < path.length; i++) {
      expr = TableFieldAccess(expr, Identifier(path[i].name));
    }
    return expr;
  }

  /// If [node] is a literal (number, string, bool, nil) return its
  /// constant pool index.  Used by SETFIELD to inline the value as a
  /// Kst instead of emitting a LOADI + register reference.
  int? _tryLiteralConstant(AstNode node) {
    return switch (node) {
      NumberLiteral(:final value) when value is int => _ensureConstantIndex(
        value,
      ),
      NumberLiteral(:final value) => _ensureConstantIndex(value.toDouble()),
      StringLiteral(:final bytes) => _ensureConstantIndex(
        String.fromCharCodes(bytes),
      ),
      BooleanLiteral(:final value) => _ensureConstantIndex(value),
      NilValue() => _ensureConstantIndex(null),
      _ => null,
    };
  }

  int _ensureConstantIndex(Object? value) {
    final constant = switch (value) {
      null => const NilConstant(),
      bool boolValue => BooleanConstant(boolValue),
      int intValue => IntegerConstant(intValue),
      num numValue => NumberConstant(numValue.toDouble()),
      String stringValue when stringValue.length <= 40 => ShortStringConstant(
        stringValue,
      ),
      String stringValue => LongStringConstant(stringValue),
      _ => throw UnsupportedError(
        'Unsupported literal constant type: ${value.runtimeType}',
      ),
    };
    return builder.addConstant(constant);
  }

  int _emitTableFieldAccess(TableFieldAccess node, {int? target}) {
    final tableReg = _emitExpression(node.table, target: target);
    final fieldIndex = _ensureConstantIndex(node.fieldName.name);
    emitter.emitABC(
      opcode: LualikeIrOpcode.getField,
      a: tableReg,
      b: tableReg,
      c: fieldIndex,
    );
    return tableReg;
  }

  int _emitTableIndexAccess(
    AstNode tableNode,
    AstNode indexNode, {
    int? target,
  }) {
    final tableReg = _emitExpression(tableNode, target: target);
    final numericIndex = _numericLiteralValue(indexNode);
    if (numericIndex is int && _fitsInlineTableIntegerIndex(numericIndex)) {
      emitter.emitABC(
        opcode: LualikeIrOpcode.getI,
        a: tableReg,
        b: tableReg,
        c: numericIndex,
      );
      return tableReg;
    }

    final indexReg = _emitExpression(indexNode);
    emitter.emitABC(
      opcode: LualikeIrOpcode.getTable,
      a: tableReg,
      b: tableReg,
      c: indexReg,
    );
    _releaseRegister(indexReg);
    return tableReg;
  }

  int _emitUnaryExpression(UnaryExpression node, {int? target}) {
    final reg = _emitExpression(node.expr, target: target);
    final opcode = switch (node.op) {
      'not' => LualikeIrOpcode.notOp,
      '-' => LualikeIrOpcode.unm,
      '~' => LualikeIrOpcode.bnot,
      '#' => LualikeIrOpcode.len,
      _ => throw UnsupportedError(
        'Unary operator ${node.op} is not supported by lualike IR compiler',
      ),
    };

    emitter.emitABC(opcode: opcode, a: reg, b: reg, c: 0);
    return reg;
  }

  void finalize({required bool bodyTerminates}) {
    // An explicit return in one branch does not terminate the other paths.
    // Use the whole body's control-flow result, not whether any return exists.
    if (!bodyTerminates) {
      _emitCloseForActiveToBeClosed(clear: true);
      emitter.emitABC(opcode: LualikeIrOpcode.return0, a: 0, b: 0, c: 0);
    }

    if (_pendingGotos.isNotEmpty) {
      final unresolved = _pendingGotos.map((g) => g.label).toSet().join(', ');
      throw UnsupportedError('no visible label for goto $unresolved');
    }

    final rootEndPc = _currentInstructionIndex;
    for (final local in _localDebugScopes.first) {
      builder.localDebugEntries.add(
        LocalDebugEntry(
          name: local.name,
          startPc: local.startPc,
          endPc: rootEndPc,
          register: local.register,
        ),
      );
    }
    _localDebugScopes.first.clear();

    final registers = _maxRegister == 0 ? 1 : _maxRegister;
    builder.registerCount = registers;
  }

  void _extendRecentLocalDebugLifetime(
    String name, {
    required int register,
    required int endPc,
  }) {
    for (
      var index = builder.localDebugEntries.length - 1;
      index >= 0;
      index--
    ) {
      final entry = builder.localDebugEntries[index];
      if (entry.name != name || entry.register != register) {
        continue;
      }
      if (entry.endPc >= endPc) {
        return;
      }
      builder.localDebugEntries[index] = LocalDebugEntry(
        name: entry.name,
        startPc: entry.startPc,
        endPc: endPc,
        register: entry.register,
      );
      return;
    }
  }

  void _trackSource(AstNode node) {
    final span = node.span;
    if (span == null) {
      return;
    }
    final line = span.start.line + 1;
    emitter.currentLine = line;
    final url = span.sourceUrl;
    if (url != null && builder.sourcePath == null) {
      builder.sourcePath = _normalizeSourcePath(url);
    }
    if (builder.lineDefined == 0 && line > 0) {
      builder.lineDefined = line;
    }
    if (line > builder.lastLineDefined) {
      builder.lastLineDefined = line;
    }
  }

  String _normalizeSourcePath(Uri url) {
    if (url.scheme == 'file' || url.scheme.isEmpty) {
      try {
        return url.toFilePath();
      } catch (_) {
        // Fall back to string form below
      }
    }
    return url.toString();
  }

  void _emitGoto(Goto node) {
    _trackSource(node);
    final visibleTarget = _findVisibleLabel(node.label.name);
    if (visibleTarget != null) {
      final (target, targetScopeIndex) = visibleTarget;
      final closeFrom = _lowestLocalRegisterHiddenByGoto(
        target,
        targetScopeIndex,
      );
      if (closeFrom != null) {
        emitter.emitABC(
          opcode: LualikeIrOpcode.close,
          a: closeFrom,
          b: 0,
          c: 0,
        );
      }
      final offset = target - _currentInstructionIndex - 1;
      emitter.emitAsJ(opcode: LualikeIrOpcode.jmp, sJ: offset);
      return;
    }

    // Snapshot closable registers before a forward target can pop their scopes.
    // Resolution uses the snapshot to close only scopes crossed by the goto.
    final closeRegisterByScopeId = <int, int>{};
    for (var i = 0; i < _scopeIdStack.length; i++) {
      if (_lowestToBeClosedRegisterForScope(i) case final closeFrom?) {
        closeRegisterByScopeId[_scopeIdStack[i]] = closeFrom;
      }
    }
    if (_activeImplicitToBeClosedRegisters.isNotEmpty) {
      final implicitCloseFrom = _activeImplicitToBeClosedRegisters.reduce(
        math.min,
      );
      final scopeId = _scopeIdStack.last;
      final explicitCloseFrom = closeRegisterByScopeId[scopeId];
      closeRegisterByScopeId[scopeId] = explicitCloseFrom == null
          ? implicitCloseFrom
          : math.min(explicitCloseFrom, implicitCloseFrom);
    }

    int? closeIndex;
    if (closeRegisterByScopeId.values case final closeRegisters
        when closeRegisters.isNotEmpty) {
      final closeFrom = closeRegisters.reduce(math.min);
      closeIndex = emitter.emitABC(
        opcode: LualikeIrOpcode.close,
        a: closeFrom,
        b: 0,
        c: 0,
      );
    }
    final jumpIndex = emitter.emitAsJ(opcode: LualikeIrOpcode.jmp, sJ: 0);
    _pendingGotos.add(
      _PendingGoto(
        label: node.label.name,
        jumpIndex: jumpIndex,
        visibleScopeIds: List<int>.unmodifiable(List<int>.from(_scopeIdStack)),
        closeRegisterByScopeId: Map<int, int>.unmodifiable(
          closeRegisterByScopeId,
        ),
        closeIndex: closeIndex,
      ),
    );
    _resolveGoto(node.label.name);
  }

  void _defineLabel(String name) {
    final position = _currentInstructionIndex;
    for (var i = _labelScopes.length - 1; i >= 0; i--) {
      if (_labelScopes[i].containsKey(name)) {
        throw UnsupportedError("label '$name' already defined");
      }
    }
    _labelScopes.last[name] = position;
    _resolveGoto(name, targetScopeId: _scopeIdStack.last);
  }

  void _resolveGoto(String label, {int? targetScopeId}) {
    int? resolvedTarget;
    int? resolvedScopeId;
    if (targetScopeId != null) {
      final scopeIndex = _scopeIdStack.indexOf(targetScopeId);
      if (scopeIndex != -1) {
        final target = _labelScopes[scopeIndex][label];
        if (target != null) {
          resolvedTarget = target;
          resolvedScopeId = targetScopeId;
        }
      }
    } else {
      for (var i = _labelScopes.length - 1; i >= 0; i--) {
        final target = _labelScopes[i][label];
        if (target != null) {
          resolvedTarget = target;
          resolvedScopeId = _scopeIdStack[i];
          break;
        }
      }
    }
    final target = resolvedTarget;
    if (target == null) {
      return;
    }
    for (var i = 0; i < _pendingGotos.length;) {
      final entry = _pendingGotos[i];
      if (entry.label != label ||
          !entry.visibleScopeIds.contains(resolvedScopeId)) {
        i += 1;
        continue;
      }
      // Resolve against the goto-site snapshot: exited scopes may no longer be
      // present in the compiler's active scope stacks at this point.
      if (entry.closeIndex case final closeIdx?) {
        final targetScopeIndex = entry.visibleScopeIds.indexOf(
          resolvedScopeId!,
        );
        int? closeNeeded;
        for (
          var scopeIndex = targetScopeIndex + 1;
          scopeIndex < entry.visibleScopeIds.length;
          scopeIndex++
        ) {
          final register =
              entry.closeRegisterByScopeId[entry.visibleScopeIds[scopeIndex]];
          if (register != null &&
              (closeNeeded == null || register < closeNeeded)) {
            closeNeeded = register;
          }
        }
        if (closeNeeded == null) {
          builder.replaceInstruction(
            closeIdx,
            AsJInstruction(opcode: LualikeIrOpcode.jmp, sJ: 0),
          );
        } else {
          builder.replaceInstruction(
            closeIdx,
            ABCInstruction(
              opcode: LualikeIrOpcode.close,
              a: closeNeeded,
              b: 0,
              c: 0,
            ),
          );
        }
      }
      final instruction =
          builder.instructions[entry.jumpIndex] as AsJInstruction;
      final offset = target - entry.jumpIndex - 1;
      builder.replaceInstruction(
        entry.jumpIndex,
        AsJInstruction(opcode: instruction.opcode, sJ: offset),
      );
      _pendingGotos.removeAt(i);
    }
  }

  (int, int)? _findVisibleLabel(String label) {
    for (var i = _labelScopes.length - 1; i >= 0; i--) {
      final target = _labelScopes[i][label];
      if (target != null) {
        return (target, i);
      }
    }
    return null;
  }

  void _emitBreak(Break node) {
    _trackSource(node);
    if (_loopStack.isEmpty) {
      throw UnsupportedError('break statement is not inside a loop');
    }

    final loop = _loopStack.last;
    _emitCloseForExitedScopesFrom(loop.scopeCountBeforeLoop);
    loop.breakJumps.add(_emitJumpPlaceholder());
  }

  int _materializeRegister(int? target) {
    if (target != null) {
      return _ensureRegister(target);
    }
    return _allocateRegister();
  }

  int _allocateRegister() {
    final minFree = _firstFreeRegister();
    if (_nextRegister < minFree) {
      _nextRegister = minFree;
    }
    final reg = _nextRegister;
    _nextRegister += 1;
    if (_nextRegister > _maxRegister) {
      _maxRegister = _nextRegister;
    }
    return reg;
  }

  int _ensureRegister(int reg) {
    if (_nextRegister <= reg) {
      _nextRegister = reg + 1;
    }
    if (_nextRegister > _maxRegister) {
      _maxRegister = _nextRegister;
    }
    return reg;
  }

  void _releaseRegister(int reg) {
    if (_nextRegister == 0) {
      return;
    }
    assert(
      reg == _nextRegister - 1,
      'Registers must be released in LIFO order '
      '(attempted=$reg, expected=${_nextRegister - 1}, next=$_nextRegister)',
    );
    _nextRegister -= 1;
    final minFree = _firstFreeRegister();
    if (_nextRegister < minFree) {
      _nextRegister = minFree;
    }
  }

  void _releaseDownTo(int nextRegister) {
    while (_nextRegister > nextRegister) {
      _releaseRegister(_nextRegister - 1);
    }
  }

  void _releaseTemporaryRegisters(
    Iterable<int> registers, {
    Set<int> protected = const <int>{},
  }) {
    final seen = <int>{};
    final ordered = <int>[];
    for (final reg in registers) {
      if (protected.contains(reg) || !seen.add(reg)) {
        continue;
      }
      ordered.add(reg);
    }
    ordered.sort((left, right) => right.compareTo(left));
    for (final reg in ordered) {
      _releaseRegister(reg);
    }
  }
}

class _ActiveLocalDebug {
  const _ActiveLocalDebug({
    required this.name,
    required this.register,
    required this.startPc,
  });

  final String name;
  final int register;
  final int startPc;
}

/// A forward goto whose label position and exited scopes are not known yet.
///
/// Closable registers are captured at the goto site because scope stacks may
/// be popped before the label is defined.
class _PendingGoto {
  const _PendingGoto({
    required this.label,
    required this.jumpIndex,
    required this.visibleScopeIds,
    required this.closeRegisterByScopeId,
    this.closeIndex,
  });

  final String label;
  final int jumpIndex;
  final List<int> visibleScopeIds;

  /// The lowest closable register owned by each visible lexical scope.
  final Map<int, int> closeRegisterByScopeId;

  /// Index of a provisional CLOSE immediately before the pending jump.
  final int? closeIndex;
}

class _LoopContext {
  _LoopContext({required this.scopeCountBeforeLoop});

  final int scopeCountBeforeLoop;
  final List<int> breakJumps = <int>[];
}

class _TableConstructorHints {
  const _TableConstructorHints({
    required this.arraySlots,
    required this.hashSlots,
  });

  final int arraySlots;
  final int hashSlots;
}

_TableConstructorHints _computeTableConstructorHints(TableConstructor node) {
  var arraySlots = 0;
  var hashSlots = 0;

  for (var i = 0; i < node.entries.length; i++) {
    final entry = node.entries[i];
    if (entry is TableEntryLiteral) {
      final expr = entry.expr;
      final isTailExpandable =
          i == node.entries.length - 1 &&
          (expr is VarArg || expr is FunctionCall || expr is MethodCall);
      if (!isTailExpandable) {
        arraySlots += 1;
      }
    } else if (entry is KeyedTableEntry || entry is IndexedTableEntry) {
      hashSlots += 1;
    }
  }

  return _TableConstructorHints(arraySlots: arraySlots, hashSlots: hashSlots);
}

class _UpvalueReference {
  const _UpvalueReference({required this.inStack, required this.index});

  final bool inStack;
  final int index;
}

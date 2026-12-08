import 'dart:math' as math;

import 'package:source_span/source_span.dart';

import '../ast.dart';
import '../compile/fold_result.dart';
import '../parse.dart';
import 'builder.dart';
import 'chunk.dart';
import 'instruction.dart';
import 'serializer.dart';

/// Semantic facts shared between the direct source -> lua_bytecode backends.
final class LuaBytecodeEmitterFacts {
  const LuaBytecodeEmitterFacts({
    required this.locals,
    required this.nextRegister,
    required this.hasExplicitReturn,
  });

  final List<LuaBytecodeLocalFact> locals;
  final int nextRegister;
  final bool hasExplicitReturn;

  int get maxStackSize => nextRegister == 0 ? 2 : nextRegister;
}

final class LuaBytecodeLocalFact {
  const LuaBytecodeLocalFact({
    required this.name,
    required this.register,
    required this.statementIndex,
    required this.attribute,
  });

  final String name;
  final int register;
  final int statementIndex;
  final String attribute;
}

final class LuaBytecodeEmitterArtifact {
  const LuaBytecodeEmitterArtifact({
    required this.facts,
    required this.chunk,
    required this.bytes,
  });

  final LuaBytecodeEmitterFacts facts;
  final LuaBytecodeBinaryChunk chunk;
  final List<int> bytes;
}

final class LuaBytecodeEmitter {
  /// Optional constant folding result that marks nodes whose values can be
  /// precomputed at compile time.
  final ConstantFoldingResult? foldingResult;

  const LuaBytecodeEmitter({this.foldingResult});

  LuaBytecodeEmitterArtifact compileSource(
    String source, {
    String chunkName = '=(lua_bytecode emitter)',
    String? sourceName,
  }) {
    final program = parse(source, url: chunkName);
    return compileProgram(
      program,
      chunkName: chunkName,
      sourceName: sourceName,
    );
  }

  LuaBytecodeEmitterArtifact compileProgram(
    Program program, {
    String chunkName = '=(lua_bytecode emitter)',
    String? sourceName,
  }) {
    final (chunk, compiler) = _compile(program, chunkName, sourceName);
    return LuaBytecodeEmitterArtifact(
      facts: compiler.buildFacts(),
      chunk: chunk,
      bytes: serializeLuaBytecodeChunk(chunk),
    );
  }

  /// Emits an executable chunk for in-process callers that do not need bytes.
  LuaBytecodeBinaryChunk compileChunk(
    Program program, {
    required String chunkName,
    String? sourceName,
  }) => _compile(program, chunkName, sourceName).$1;

  (LuaBytecodeBinaryChunk, LuaBytecodeStructuredCompiler) _compile(
    Program program,
    String chunkName,
    String? sourceName,
  ) {
    final builder = LuaBytecodeChunkBuilder.foundation(
      chunkName: chunkName,
      sourceName: sourceName,
    );
    final compiler = LuaBytecodeStructuredCompiler.topLevel(
      builder.mainPrototype,
      foldingResult: foldingResult,
    );
    compiler.compileProgram(program);
    final mainPrototype = builder.mainPrototype;
    final lastInstructionLine = mainPrototype.lastInstructionLine;
    if (lastInstructionLine != null && lastInstructionLine > 0) {
      final inferredLastLine = lastInstructionLine + 1;
      if (mainPrototype.lastLineDefined <= 0 ||
          mainPrototype.lastLineDefined > inferredLastLine) {
        mainPrototype.lastLineDefined = inferredLastLine;
      }
    }

    return (builder.build(), compiler);
  }
}

const Set<String> _supportedUnaryOps = <String>{'-', '~', 'not', '#'};
const Set<String> _supportedBinaryOps = <String>{
  '+',
  '-',
  '*',
  '/',
  '//',
  '%',
  '^',
  '&',
  '|',
  '~',
  '<<',
  '>>',
  '==',
  '~=',
  '<',
  '<=',
  '>',
  '>=',
  '..',
};

const Set<String> _leftLinearBinaryOps = <String>{
  '+',
  '-',
  '*',
  '/',
  '//',
  '%',
  '&',
  '|',
  '~',
  '<<',
  '>>',
};

final class LuaBytecodeStructuredCompiler {
  LuaBytecodeStructuredCompiler.topLevel(this._prototype, {this.foldingResult})
    : _parent = null,
      _virtualVarargName = null,
      _declaredGlobals = <String>{},
      _inheritedDeclaredGlobals = <String>{},
      _nextRegister = 0,
      _nextTemp = 0 {
    _enterScope();
  }

  LuaBytecodeStructuredCompiler.nested(
    this._prototype,
    this._parent, {
    required List<Identifier> parameters,
    Set<String> declaredGlobals = const <String>{},
    String? virtualVarargName,
    this.foldingResult,
  }) : _nextRegister = _prototype.parameterCount,
       _nextTemp = _prototype.parameterCount,
       _virtualVarargName = virtualVarargName,
       _declaredGlobals = <String>{...declaredGlobals},
       _inheritedDeclaredGlobals = <String>{
         ...?_parent?._declaredGlobals,
         ...?_parent?._inheritedDeclaredGlobals,
       } {
    _enterScope();
    for (var index = 0; index < parameters.length; index++) {
      _declareParameter(parameters[index].name, register: index);
    }
  }

  final LuaBytecodePrototypeBuilder _prototype;
  final LuaBytecodeStructuredCompiler? _parent;
  final String? _virtualVarargName;

  /// Optional constant folding result.
  final ConstantFoldingResult? foldingResult;
  final Set<String> _declaredGlobals;
  final Set<String> _inheritedDeclaredGlobals;
  final Map<String, List<LuaBytecodeStructuredLocal>> _localsByName =
      <String, List<LuaBytecodeStructuredLocal>>{};
  final List<List<LuaBytecodeStructuredLocal>> _scopes =
      <List<LuaBytecodeStructuredLocal>>[];
  final List<bool> _scopesInsideToBeClosed = <bool>[];
  final List<List<LuaBytecodeStructuredLabel>> _labelScopes =
      <List<LuaBytecodeStructuredLabel>>[];
  final List<int> _scopeIds = <int>[];
  final Map<String, LuaBytecodeStructuredUpvalue> _upvaluesByName =
      <String, LuaBytecodeStructuredUpvalue>{};
  final Set<LuaBytecodeStructuredLocal> _capturedLocals =
      <LuaBytecodeStructuredLocal>{};
  final Map<String, List<LuaBytecodeStructuredLabel>> _labelsByName =
      <String, List<LuaBytecodeStructuredLabel>>{};
  final List<LuaBytecodeStructuredPendingGoto> _pendingGotos =
      <LuaBytecodeStructuredPendingGoto>[];
  final List<List<int>> _breakFixups = <List<int>>[];
  final List<LuaBytecodeLocalFact> _factLocals = <LuaBytecodeLocalFact>[];
  var _nextRegister = 0;
  var _nextTemp = 0;
  var _nextLocalSequence = 0;
  var _hasExplicitReturn = false;
  var _loopDepth = 0;
  var _nextScopeId = 0;
  var _lastStatementEndLine = 0;
  int? _stickySourceLineOverride;

  bool get _isTopLevel => _parent == null;

  LuaBytecodeEmitterFacts buildFacts() {
    return LuaBytecodeEmitterFacts(
      locals: List<LuaBytecodeLocalFact>.unmodifiable(_factLocals),
      nextRegister: _nextRegister,
      hasExplicitReturn: _hasExplicitReturn,
    );
  }

  void compileProgram(Program program) {
    if (program.statements.isNotEmpty) {
      final firstLine = _startLine(program.statements.first);
      if (!_isTopLevel && _prototype.lineDefined <= 0 && firstLine > 0) {
        _prototype.lineDefined = firstLine;
      }
      final lastLine = _endLine(program.statements.last);
      if (lastLine > 0 &&
          (_prototype.lastLineDefined <= 0 ||
              _prototype.lastLineDefined > lastLine)) {
        _prototype.lastLineDefined = lastLine;
      }
    }
    _compileStatements(program.statements, trackStatementIndexes: _isTopLevel);
    _ensureResolvedGotos();
    _finalizeFunction();
  }

  void compileFunctionBody(List<AstNode> statements) {
    _compileStatements(statements, trackStatementIndexes: false);
    _ensureResolvedGotos();
    _finalizeFunction();
  }

  T _withNodeLine<T>(AstNode node, T Function() action) {
    final previousLine = _prototype.currentSourceLine;
    _prototype.currentSourceLine = _startLine(node);
    try {
      return action();
    } finally {
      _prototype.currentSourceLine = previousLine;
    }
  }

  T _withSourceLine<T>(int? line, T Function() action) {
    if (line == null || line <= 0) {
      return action();
    }
    final previousLine = _prototype.currentSourceLine;
    _prototype.currentSourceLine = line;
    try {
      return action();
    } finally {
      _prototype.currentSourceLine = previousLine;
    }
  }

  T _withStickySourceLine<T>(int? line, T Function() action) {
    if (line == null || line <= 0) {
      return action();
    }
    final previousLine = _stickySourceLineOverride;
    _stickySourceLineOverride = line;
    try {
      return action();
    } finally {
      _stickySourceLineOverride = previousLine;
    }
  }

  void _compileStatements(
    List<AstNode> statements, {
    required bool trackStatementIndexes,
  }) {
    if (_isTopLevel || _prototypeHasVarargs) {
      if (_isTopLevel) {
        _prototype.emitVarargPrep();
      } else {
        _prototype.emitVarargPrepWithoutLine();
      }
    }

    _compileStatementList(
      statements,
      trackStatementIndexes: trackStatementIndexes,
    );
  }

  void _compileStatementList(
    List<AstNode> statements, {
    required bool trackStatementIndexes,
    bool allowTerminalLabels = true,
  }) {
    for (var index = 0; index < statements.length; index++) {
      final terminalLabelInScope =
          allowTerminalLabels &&
          statements[index] is Label &&
          statements.skip(index + 1).every((statement) => statement is Label);
      _compileStatement(
        statements[index],
        statementIndex: trackStatementIndexes ? index : -1,
        terminalLabelInScope: terminalLabelInScope,
      );
    }
  }

  void _finalizeFunction() {
    final previousLine = _prototype.currentSourceLine;
    final hasExecutableStatements = _lastStatementEndLine > 0;
    final returnLine = switch (_lastStatementEndLine) {
      final int line when line > 0 =>
        _prototype.lastLineDefined > 0
            ? math.min(_prototype.lastLineDefined, line + 1)
            : line,
      _ when _prototype.lineDefined > 0 && _prototype.lastLineDefined > 0 =>
        math.min(_prototype.lastLineDefined, _prototype.lineDefined + 1),
      _ when _prototype.lineDefined > 0 => _prototype.lineDefined,
      _ when _prototype.lastLineDefined > 0 => _prototype.lastLineDefined,
      _ => 0,
    };
    if (returnLine > 0) {
      _prototype.currentSourceLine = returnLine;
    }
    _prototype.emitReturn(
      firstRegister: _nextRegister == 0 ? 0 : _nextRegister,
      resultCount: 0,
    );
    _prototype.currentSourceLine = previousLine;
    if (returnLine > 0) {
      if (!_isTopLevel && _prototype.lineDefined <= 0) {
        _prototype.lineDefined = returnLine;
      }
      if (hasExecutableStatements || _prototype.lastLineDefined <= 0) {
        _prototype.lastLineDefined = returnLine;
      }
    }
    final endPc = _prototype.currentPc + 1;
    while (_scopes.isNotEmpty) {
      _exitScope(endPc: endPc, emitCloseInstruction: false);
    }
  }

  void _compileStatement(
    AstNode statement, {
    required int statementIndex,
    bool terminalLabelInScope = false,
  }) {
    final statementEndLine = _endLine(statement);
    if (statementEndLine > _lastStatementEndLine) {
      _lastStatementEndLine = statementEndLine;
    }
    _withNodeLine(statement, () {
      switch (statement) {
        case LocalDeclaration():
          _compileLocalDeclaration(statement, statementIndex: statementIndex);
        case GlobalDeclaration():
          _compileGlobalDeclaration(statement);
        case Assignment():
          _compileAssignment(statement);
        case ExpressionStatement():
          _compileExpressionStatement(statement);
        case ReturnStatement():
          _compileReturn(statement);
        case IfStatement():
          _compileIfStatement(statement);
        case WhileStatement():
          _compileWhileStatement(statement);
        case DoBlock():
          _compileScopedBlock(statement.body);
        case ForLoop():
          _compileForLoop(statement);
        case ForInLoop():
          _compileForInLoop(statement);
        case RepeatUntilLoop():
          _compileRepeatUntilLoop(statement);
        case Break():
          _compileBreak();
        case Label():
          _compileLabel(statement, terminalInScope: terminalLabelInScope);
        case Goto():
          _compileGoto(statement);
        case LocalFunctionDef():
          _compileLocalFunctionDef(statement, statementIndex: statementIndex);
        case FunctionDef():
          _compileFunctionDef(statement);
        default:
          throw UnsupportedError(
            'lua_bytecode emitter does not support ${statement.runtimeType}',
          );
      }
    });
  }

  void _compileLocalDeclaration(
    LocalDeclaration statement, {
    required int statementIndex,
  }) {
    final closableIndices = <int>[];
    for (var index = 0; index < statement.attributes.length; index++) {
      final attribute = statement.attributes[index];
      if (attribute.isEmpty || attribute == 'const') {
        continue;
      }
      if (attribute == 'close') {
        closableIndices.add(index);
        continue;
      }
      throw UnsupportedError(
        'lua_bytecode emitter does not support local declaration attribute '
        '<$attribute>',
      );
    }

    final pendingLocals = <LuaBytecodeStructuredLocal>[];
    for (
      var localIndex = 0;
      localIndex < statement.names.length;
      localIndex++
    ) {
      pendingLocals.add(
        _prepareLocal(
          statement.names[localIndex].name,
          statementIndex: statementIndex,
          attribute: localIndex < statement.attributes.length
              ? statement.attributes[localIndex]
              : '',
        ),
      );
    }

    var localIndex = 0;
    for (var exprIndex = 0; exprIndex < statement.exprs.length; exprIndex++) {
      final expr = statement.exprs[exprIndex];
      final isLastExpression = exprIndex == statement.exprs.length - 1;
      final remainingLocals = pendingLocals.length - localIndex;

      if (remainingLocals <= 0) {
        if (isLastExpression && _isCallExpression(expr)) {
          _emitDiscardedCall(_unwrapExpression(expr) as Call);
        } else {
          final scratch = _reserveTempBlock(1);
          _emitExpressionToRegister(expr, scratch);
          _releaseTempBlock(scratch, 1);
        }
        continue;
      }

      if (isLastExpression && _isOpenResultExpression(expr)) {
        _emitFixedResultExpression(
          expr,
          baseRegister: pendingLocals[localIndex].register,
          resultCount: remainingLocals,
        );
        localIndex = pendingLocals.length;
        continue;
      }

      _emitExpressionToRegister(expr, pendingLocals[localIndex].register);
      localIndex += 1;
    }

    while (localIndex < pendingLocals.length) {
      _prototype.emitLoadNil(target: pendingLocals[localIndex].register);
      localIndex += 1;
    }

    final needsDeferredActivation = statement.exprs.any(
      (expr) => _isCallExpression(_unwrapExpression(expr)),
    );
    final startPc = _prototype.currentPc + (needsDeferredActivation ? 2 : 1);
    for (final local in pendingLocals) {
      _activatePreparedLocal(local, startPc: startPc);
    }
    for (final closableIndex in closableIndices) {
      _prototype.emitToBeClosed(
        register: pendingLocals[closableIndex].register,
      );
    }
    if (closableIndices.isNotEmpty) {
      _markCurrentScopeInsideToBeClosed();
    }
  }

  void _compileAssignment(Assignment statement) {
    final targets = [
      for (final target in statement.targets) _resolveStoreTarget(target),
    ];
    BinaryExpression? multilineBinaryExpr;
    if (statement.targets.length == 1 && statement.exprs.length == 1) {
      final expr = _unwrapExpression(statement.exprs.single);
      if (expr is BinaryExpression) {
        multilineBinaryExpr = expr;
      }
    }
    final storeLine = switch (multilineBinaryExpr) {
      final BinaryExpression expr => _multilineBinaryRightLine(expr),
      _ => null,
    };
    try {
      _emitValueList(
        statement.exprs,
        valueCount: targets.length,
        onValue: (index, register) {
          if (index >= targets.length) {
            return;
          }
          _withSourceLine(
            index == 0 ? storeLine : null,
            () => _storeRegisterToTarget(register, targets[index]),
          );
        },
        onNil: (index) {
          if (index >= targets.length) {
            return;
          }
          final scratch = _reserveTempBlock(1);
          _prototype.emitLoadNil(target: scratch);
          _storeRegisterToTarget(scratch, targets[index]);
          _releaseTempBlock(scratch, 1);
        },
      );
    } finally {
      for (final target in targets.reversed) {
        _releaseStoreTargetTemps(target);
      }
    }
  }

  void _compileExpressionStatement(ExpressionStatement statement) {
    final expr = _unwrapExpression(statement.expr);
    if (expr is! Call) {
      throw UnsupportedError(
        'lua_bytecode emitter only supports call expression statements',
      );
    }
    _emitDiscardedCall(expr);
  }

  void _compileReturn(ReturnStatement statement) {
    _hasExplicitReturn = true;
    if (statement.expr.isEmpty) {
      _prototype.emitReturn(firstRegister: 0, resultCount: 0);
      return;
    }

    if (statement.expr.length == 1) {
      final rawExpr = statement.expr.single;
      final expr = _unwrapExpression(rawExpr);
      if (expr case Identifier(name: final name)) {
        switch (_resolveVariable(name)) {
          case LuaBytecodeStructuredResolvedVariable(
            kind: LuaBytecodeStructuredResolvedVariableKind.local,
            register: final register,
          ):
            _prototype.emitReturn(firstRegister: register!, resultCount: 1);
            return;
          case LuaBytecodeStructuredResolvedVariable(
            kind: LuaBytecodeStructuredResolvedVariableKind.upvalue,
            upvalueIndex: final upvalueIndex,
          ):
            final scratch = _reserveTempBlock(1);
            _prototype.emitGetUpvalue(target: scratch, upvalue: upvalueIndex!);
            _prototype.emitReturn(firstRegister: scratch, resultCount: 1);
            _releaseTempBlock(scratch, 1);
            return;
          default:
            break;
        }
      }

      if (rawExpr is! GroupedExpression && expr is Call) {
        final base = _reserveTempBlock(_callRegisterWidth(expr));
        if (_hasVisibleCloseOrCapturedLocals || _shouldDeoptTailCall(expr)) {
          _emitOpenResultExpression(expr, baseRegister: base);
        } else {
          _emitTailCall(expr, baseRegister: base);
        }
        _prototype.emitOpenReturn(firstRegister: base);
        return;
      }

      if (rawExpr is! GroupedExpression && expr is VarArg) {
        final base = _reserveTempBlock(1);
        _emitVarArgExpression(base, resultCount: 0);
        _prototype.emitOpenReturn(firstRegister: base);
        return;
      }
    }

    final lastExpression = statement.expr.last;
    final prefixCount = _isOpenResultExpression(lastExpression)
        ? statement.expr.length - 1
        : statement.expr.length;
    final reservedWidth = _isOpenResultExpression(lastExpression)
        ? prefixCount + _openResultRegisterWidth(lastExpression)
        : prefixCount;
    final returnBase = _reserveTempBlock(math.max(reservedWidth, 1));

    for (var index = 0; index < prefixCount; index++) {
      _emitExpressionToRegister(statement.expr[index], returnBase + index);
    }

    if (_isOpenResultExpression(lastExpression)) {
      final callBase = returnBase + prefixCount;
      _emitOpenResultExpression(lastExpression, baseRegister: callBase);
      _prototype.emitOpenReturn(firstRegister: returnBase);
      return;
    }

    _prototype.emitReturn(
      firstRegister: returnBase,
      resultCount: statement.expr.length,
    );
  }

  void _compileIfStatement(IfStatement statement) {
    final endJumps = <int>[];
    var nextClausePc = _emitFalseJumpForCondition(statement.cond);
    _compileScopedBlock(statement.thenBlock);

    final hasTrailingBranch =
        statement.elseIfs.isNotEmpty || statement.elseBlock.isNotEmpty;
    if (hasTrailingBranch) {
      final previousLine = _prototype.currentSourceLine;
      final endLine = _endLine(statement);
      if (endLine > 0) {
        _prototype.currentSourceLine = endLine;
      }
      endJumps.add(_prototype.emitJumpPlaceholder());
      _prototype.currentSourceLine = previousLine;
    }
    _prototype.patchJumpTarget(
      instructionPc: nextClausePc,
      targetPc: _prototype.currentPc,
    );

    for (var index = 0; index < statement.elseIfs.length; index++) {
      final clause = statement.elseIfs[index];
      nextClausePc = _emitFalseJumpForCondition(clause.cond);
      _compileScopedBlock(clause.thenBlock);
      final hasMoreBranches =
          index != statement.elseIfs.length - 1 ||
          statement.elseBlock.isNotEmpty;
      if (hasMoreBranches) {
        final previousLine = _prototype.currentSourceLine;
        final endLine = _endLine(statement);
        if (endLine > 0) {
          _prototype.currentSourceLine = endLine;
        }
        endJumps.add(_prototype.emitJumpPlaceholder());
        _prototype.currentSourceLine = previousLine;
      }
      _prototype.patchJumpTarget(
        instructionPc: nextClausePc,
        targetPc: _prototype.currentPc,
      );
    }

    if (statement.elseBlock.isNotEmpty) {
      _compileScopedBlock(statement.elseBlock);
    }

    final endPc = _prototype.currentPc;
    for (final jumpPc in endJumps) {
      _prototype.patchJumpTarget(instructionPc: jumpPc, targetPc: endPc);
    }
  }

  void _compileWhileStatement(WhileStatement statement) {
    final loopStartPc = _prototype.currentPc;
    final exitJumpPc = _emitFalseJumpForCondition(statement.cond);
    _breakFixups.add(<int>[]);
    _loopDepth += 1;
    _enterScope();
    _compileStatementList(statement.body, trackStatementIndexes: false);
    final closeFrom = _minimumCloseRegisterForLocals(_scopes.last);
    int? breakClosePc;
    int? breakExitJumpPc;
    if (closeFrom != null && _breakFixups.last.isNotEmpty) {
      breakClosePc = _prototype.currentPc;
      _prototype.emitClose(fromRegister: closeFrom);
      breakExitJumpPc = _prototype.emitJumpPlaceholder();
    }
    _exitScope(endPc: _prototype.currentPc + 1, emitCloseInstruction: false);
    _loopDepth -= 1;
    if (closeFrom != null) {
      _prototype.emitClose(fromRegister: closeFrom);
    }
    _prototype.emitJump(loopStartPc - _prototype.currentPc - 1);
    final endPc = _prototype.currentPc;
    _prototype.patchJumpTarget(instructionPc: exitJumpPc, targetPc: endPc);
    final breakFixups = _breakFixups.removeLast();
    if (breakClosePc != null && breakExitJumpPc != null) {
      _prototype.patchJumpTarget(
        instructionPc: breakExitJumpPc,
        targetPc: endPc,
      );
      for (final breakJump in breakFixups) {
        _prototype.patchJumpTarget(
          instructionPc: breakJump,
          targetPc: breakClosePc,
        );
      }
      return;
    }
    for (final breakJump in breakFixups) {
      _prototype.patchJumpTarget(instructionPc: breakJump, targetPc: endPc);
    }
  }

  void _compileForLoop(ForLoop statement) {
    final baseRegister = _allocateRegisters(3);
    _emitExpressionToRegister(statement.start, baseRegister);
    _emitExpressionToRegister(statement.endExpr, baseRegister + 1);
    _emitExpressionToRegister(statement.stepExpr, baseRegister + 2);

    final forPrepPc = _prototype.emitAbxPlaceholder('FORPREP', a: baseRegister);
    final bodyStartPc = _prototype.currentPc;

    _enterScope();
    final hiddenStateStartPc = bodyStartPc + 1;
    _bindSyntheticLocal(
      '(for state)',
      register: baseRegister,
      startPc: hiddenStateStartPc,
    );
    _bindSyntheticLocal(
      '(for state)',
      register: baseRegister + 1,
      startPc: hiddenStateStartPc,
    );
    _breakFixups.add(<int>[]);
    _loopDepth += 1;
    _enterScope();
    _bindAllocatedRegister(
      statement.varName.name,
      register: baseRegister + 2,
      statementIndex: -1,
      attribute: '',
      startPc: bodyStartPc + 1,
    );
    _compileStatementList(
      statement.body,
      trackStatementIndexes: false,
      allowTerminalLabels: false,
    );
    final bodyCloseFrom = _minimumCloseRegisterForLocals(_scopes.last);
    _exitScope(endPc: _prototype.currentPc + 1);
    _loopDepth -= 1;

    final forLoopPc = _prototype.currentPc;
    _prototype.emitAbx(
      'FORLOOP',
      a: baseRegister,
      bx: forLoopPc + 1 - bodyStartPc,
    );
    final breakClosePc = _prototype.currentPc;
    if (bodyCloseFrom != null) {
      _prototype.emitClose(fromRegister: bodyCloseFrom);
    }
    final closeFrom = _minimumCloseRegisterForLocals(_scopes.last);
    if (closeFrom != null) {
      _prototype.emitClose(fromRegister: closeFrom);
    }
    final endPc = _prototype.currentPc;
    _prototype.patchBx(instructionPc: forPrepPc, bx: endPc - forPrepPc - 2);
    for (final breakJump in _breakFixups.removeLast()) {
      _prototype.patchJumpTarget(
        instructionPc: breakJump,
        targetPc: breakClosePc < endPc ? breakClosePc : endPc,
      );
    }
    _exitScope(endPc: endPc + (closeFrom != null ? 1 : 0));
  }

  void _compileForInLoop(ForInLoop statement) {
    if (statement.names.isEmpty || statement.iterators.isEmpty) {
      throw UnsupportedError(
        'lua_bytecode emitter requires names and iterators for ForInLoop',
      );
    }

    final baseRegister = _allocateRegisters(3 + statement.names.length);
    final statementLine = _startLine(statement);
    final iteratorLine = _startLine(statement.iterators.first);
    final iteratorCallLine = iteratorLine > statementLine ? iteratorLine : null;
    _emitValueList(
      statement.iterators,
      valueCount: 4,
      onValue: (index, register) {
        final targetRegister = baseRegister + index;
        if (register != targetRegister) {
          _prototype.emitMove(target: targetRegister, source: register);
        }
      },
      onNil: (index) {
        _prototype.emitLoadNil(target: baseRegister + index);
      },
    );

    final tforPrepPc = _prototype.emitTForPrepPlaceholder(
      baseRegister: baseRegister,
    );
    final bodyStartPc = _prototype.currentPc;

    _enterScope();
    final hiddenStateStartPc = bodyStartPc + 1;
    _bindSyntheticLocal(
      '(for state)',
      register: baseRegister,
      startPc: hiddenStateStartPc,
    );
    _bindSyntheticLocal(
      '(for state)',
      register: baseRegister + 1,
      startPc: hiddenStateStartPc,
    );
    _bindSyntheticLocal(
      '(for state)',
      register: baseRegister + 2,
      startPc: hiddenStateStartPc,
      attribute: 'close',
    );
    _bindSyntheticLocal(
      '(for state)',
      register: baseRegister + 3,
      startPc: hiddenStateStartPc,
    );
    _markCurrentScopeInsideToBeClosed();
    _enterScope();
    for (var index = 0; index < statement.names.length; index++) {
      _bindAllocatedRegister(
        statement.names[index].name,
        register: baseRegister + 3 + index,
        statementIndex: -1,
        attribute: '',
        startPc: bodyStartPc + 1,
      );
    }
    _breakFixups.add(<int>[]);
    _loopDepth += 1;
    _compileStatementList(statement.body, trackStatementIndexes: false);
    _loopDepth -= 1;
    _exitScope(endPc: _prototype.currentPc + 1);

    final tforCallPc = _prototype.currentPc;
    _withSourceLine(
      iteratorCallLine,
      () => _prototype.emitTForCall(
        baseRegister: baseRegister,
        loopVariableCount: statement.names.length,
      ),
    );

    final tforLoopPc = _prototype.currentPc;
    _prototype.emitTForLoop(
      baseRegister: baseRegister,
      bx: tforLoopPc + 1 - bodyStartPc,
    );

    final closePc = _prototype.currentPc;
    _prototype.emitClose(fromRegister: baseRegister);
    final endPc = _prototype.currentPc;

    _prototype.patchBx(
      instructionPc: tforPrepPc,
      bx: tforCallPc - (tforPrepPc + 1),
    );
    for (final breakJump in _breakFixups.removeLast()) {
      _prototype.patchJumpTarget(instructionPc: breakJump, targetPc: closePc);
    }
    _exitScope(endPc: endPc + 1, emitCloseInstruction: false);
  }

  void _compileRepeatUntilLoop(RepeatUntilLoop statement) {
    final loopStartPc = _prototype.currentPc;
    _enterScope();
    _breakFixups.add(<int>[]);
    _loopDepth += 1;
    _compileStatementList(
      statement.body,
      trackStatementIndexes: false,
      allowTerminalLabels: false,
    );
    _loopDepth -= 1;

    final retryJumpPc = _emitFalseJumpForCondition(statement.cond);
    final closeFrom = _minimumCloseRegisterForLocals(_scopes.last);
    final scopeEndPc = _prototype.currentPc + (closeFrom != null ? 1 : 0);
    _exitScope(endPc: scopeEndPc, emitCloseInstruction: false);

    int? exitClosePc;
    int? exitJumpPc;
    int? retryClosePc;
    if (closeFrom != null) {
      exitClosePc = _prototype.currentPc;
      _prototype.emitClose(fromRegister: closeFrom);
      exitJumpPc = _prototype.emitJumpPlaceholder();
      retryClosePc = _prototype.currentPc;
      _prototype.emitClose(fromRegister: closeFrom);
      _prototype.emitJump(loopStartPc - _prototype.currentPc - 1);
    }
    final endPc = _prototype.currentPc;
    if (exitJumpPc != null) {
      _prototype.patchJumpTarget(instructionPc: exitJumpPc, targetPc: endPc);
    }

    _prototype.patchJumpTarget(
      instructionPc: retryJumpPc,
      targetPc: retryClosePc ?? loopStartPc,
    );
    for (final breakJump in _breakFixups.removeLast()) {
      _prototype.patchJumpTarget(
        instructionPc: breakJump,
        targetPc: exitClosePc ?? endPc,
      );
    }
  }

  void _compileLabel(Label statement, {required bool terminalInScope}) {
    final name = statement.label.name;
    final visible = terminalInScope
        ? _visibleLocals().difference(
            _scopes.last.where((local) => local.hasStorage).toSet(),
          )
        : _visibleLocals();
    final existing = _labelsByName[name];
    if (existing != null && existing.isNotEmpty) {
      throw UnsupportedError("label '$name' already defined");
    }
    final label = LuaBytecodeStructuredLabel(
      name: name,
      targetPc: _prototype.currentPc,
      scopeDepth: _scopes.length,
      scopePath: List<int>.unmodifiable(_scopeIds),
      loopDepth: _loopDepth,
      visibleLocals: visible,
    );
    _labelScopes.last.add(label);
    (_labelsByName[name] ??= <LuaBytecodeStructuredLabel>[]).add(label);
    _resolvePendingGotos(name);
  }

  void _compileGoto(Goto statement) {
    final jumpPc = _prototype.emitJumpPlaceholder();
    final closePc = _prototype.currentPc;
    _prototype.emitClose(fromRegister: 0);
    final pending = LuaBytecodeStructuredPendingGoto(
      label: statement.label.name,
      jumpPc: jumpPc,
      closePc: closePc,
      line: _startLine(statement),
      scopeDepth: _scopes.length,
      scopePath: List<int>.from(_scopeIds),
      loopDepth: _loopDepth,
      visibleLocals: _visibleLocals(),
      closeFrom: null,
    );
    _pendingGotos.add(pending);
    _resolvePendingGotos(statement.label.name);
  }

  void _compileBreak() {
    if (_breakFixups.isEmpty) {
      throw UnsupportedError(
        'lua_bytecode emitter does not support break here',
      );
    }
    _breakFixups.last.add(_prototype.emitJumpPlaceholder());
  }

  void _compileLocalFunctionDef(
    LocalFunctionDef statement, {
    required int statementIndex,
  }) {
    final binding = _prepareLocal(
      statement.name.name,
      statementIndex: statementIndex,
      attribute: '',
    );
    _activatePreparedLocal(binding, startPc: _prototype.currentPc + 1);
    final previousLine = _prototype.currentSourceLine;
    if (statement.funcBody.body.isEmpty) {
      final endLine = _endLine(statement);
      if (endLine > 0) {
        _prototype.currentSourceLine = endLine;
      }
    }
    try {
      _emitFunctionBodyToRegister(
        statement.funcBody,
        binding.register,
        debugNode: statement,
      );
    } finally {
      _prototype.currentSourceLine = previousLine;
    }
  }

  void _compileFunctionDef(FunctionDef statement) {
    final declaresSimpleGlobal =
        statement.explicitGlobal &&
        !statement.implicitSelf &&
        statement.name.rest.isEmpty &&
        statement.name.method == null;
    if (declaresSimpleGlobal) {
      _declaredGlobals.add(statement.name.first.name);
      _bindScopeBarrier(
        statement.name.first.name,
        startPc: _prototype.currentPc + 1,
      );
    }

    final scratch = _reserveTempBlock(1);
    _emitFunctionBodyToRegister(
      statement.body,
      scratch,
      debugNode: statement,
      implicitSelf: statement.implicitSelf,
      declaredGlobals: declaresSimpleGlobal
          ? <String>{statement.name.first.name}
          : const <String>{},
    );

    if (!statement.implicitSelf && statement.name.rest.isEmpty) {
      if (statement.explicitGlobal) {
        _emitGlobalStore(statement.name.first.name, scratch);
      } else {
        final target = _resolveStoreTarget(statement.name.first);
        _storeRegisterToTarget(scratch, target);
      }
    } else {
      _storeRegisterToFunctionNamePath(statement.name, scratch);
    }
    _releaseTempBlock(scratch, 1);
  }

  void _compileGlobalDeclaration(GlobalDeclaration statement) {
    if (statement.isWildcard) {
      _bindScopeBarrier('*', startPc: _prototype.currentPc + 1);
      return;
    }
    if (statement.names.isEmpty) {
      return;
    }

    if (statement.exprs.isEmpty) {
      final startPc = _prototype.currentPc + 1;
      for (final name in statement.names) {
        _declaredGlobals.add(name.name);
        _bindScopeBarrier(name.name, startPc: startPc);
      }
      return;
    }

    _emitValueList(
      statement.exprs,
      valueCount: statement.names.length,
      onValue: (_, _) {},
      onNil: (_) {},
      onComplete: (realizedCount, stagingBase) {
        for (final name in statement.names) {
          _emitCheckGlobalUndefined(name.name);
        }
        for (var index = 0; index < realizedCount; index++) {
          _emitGlobalStore(statement.names[index].name, stagingBase + index);
        }
        for (
          var index = realizedCount;
          index < statement.names.length;
          index++
        ) {
          final scratch = _reserveTempBlock(1);
          _prototype.emitLoadNil(target: scratch);
          _emitGlobalStore(statement.names[index].name, scratch);
          _releaseTempBlock(scratch, 1);
        }
      },
    );

    final startPc = _prototype.currentPc + 1;
    for (final name in statement.names) {
      _declaredGlobals.add(name.name);
      _bindScopeBarrier(name.name, startPc: startPc);
    }
  }

  void _compileScopedBlock(List<AstNode> statements) {
    _enterScope();
    _compileStatementList(statements, trackStatementIndexes: false);
    _exitScope(endPc: _prototype.currentPc + 1);
  }

  void _emitValueList(
    List<AstNode> expressions, {
    required int valueCount,
    required void Function(int index, int register) onValue,
    required void Function(int index) onNil,
    void Function(int realizedCount, int stagingBase)? onComplete,
  }) {
    if (valueCount == 0) {
      if (expressions.isNotEmpty && _isCallExpression(expressions.last)) {
        _emitDiscardedCall(_unwrapExpression(expressions.last) as Call);
      }
      return;
    }

    final stagingBase = _reserveTempBlock(valueCount);
    var valueIndex = 0;
    try {
      for (var exprIndex = 0; exprIndex < expressions.length; exprIndex++) {
        final expr = expressions[exprIndex];
        final isLastExpression = exprIndex == expressions.length - 1;
        final remainingValues = valueCount - valueIndex;

        if (remainingValues <= 0) {
          if (isLastExpression && _isCallExpression(expr)) {
            _emitDiscardedCall(_unwrapExpression(expr) as Call);
          } else {
            final scratch = _reserveTempBlock(1);
            _emitExpressionToRegister(expr, scratch);
            _releaseTempBlock(scratch, 1);
          }
          continue;
        }

        if (isLastExpression && _isOpenResultExpression(expr)) {
          _emitFixedResultExpression(
            expr,
            baseRegister: stagingBase + valueIndex,
            resultCount: remainingValues,
          );
          valueIndex = valueCount;
          continue;
        }

        _emitExpressionToRegister(expr, stagingBase + valueIndex);
        valueIndex += 1;
      }

      if (onComplete != null) {
        onComplete(valueIndex, stagingBase);
      } else {
        for (var index = 0; index < valueIndex; index++) {
          onValue(index, stagingBase + index);
        }
        while (valueIndex < valueCount) {
          onNil(valueIndex);
          valueIndex += 1;
        }
      }
    } finally {
      _releaseTempBlock(stagingBase, valueCount);
    }
  }

  int _emitFalseJumpForCondition(AstNode condition) {
    if (_unwrapExpression(condition) case BinaryExpression comparison
        when _isComparisonOperator(comparison.op) &&
            _startLine(condition) == _endLine(condition) &&
            !(foldingResult?.isConstant(condition) ?? false)) {
      final base = _reserveTempBlock(2);
      final jump = _withNodeLine(condition, () {
        _emitComparisonTest(
          comparison.left,
          comparison.op,
          comparison.right,
          base,
          invert: true,
        );
        return _prototype.emitJumpPlaceholder();
      });
      _releaseTempBlock(base, 2);
      return jump;
    }
    final register = _reserveTempBlock(1);
    _emitExpressionToRegister(condition, register);
    final previousLine = _prototype.currentSourceLine;
    final conditionLine = _endLine(condition);
    if (conditionLine > 0) {
      _prototype.currentSourceLine = conditionLine;
    }
    _prototype.emitTest(register: register, kFlag: false);
    final jumpPc = _prototype.emitJumpPlaceholder();
    _prototype.currentSourceLine = previousLine;
    _releaseTempBlock(register, 1);
    return jumpPc;
  }

  void _emitExpressionToRegister(
    AstNode node,
    int targetRegister, {
    int? lineOverride,
  }) {
    _withSourceLine(
      _stickySourceLineOverride ?? lineOverride ?? _startLine(node),
      () {
        // If the constant folding pass determined this node's value at
        // compile time, emit a LOADK / LOADI directly.
        // Tables (Map) are mutable identity values — never replace allocation.
        if (foldingResult != null && foldingResult!.isConstant(node)) {
          final folded = foldingResult!.getValue(node);
          if (folded is! Map) {
            _emitFoldedConstant(node, folded, targetRegister);
            return;
          }
        }

        final savedTemp = _nextTemp;
        final tempFloor = math.max(_nextTemp, targetRegister + 1);
        _nextTemp = tempFloor;
        try {
          switch (_unwrapExpression(node)) {
            case NilValue():
              _prototype.emitLoadNil(target: targetRegister);
            case BooleanLiteral(value: final value):
              _prototype.emitLoadLiteral(
                target: targetRegister,
                literal: value,
              );
            case NumberLiteral(value: final value):
              _prototype.emitLoadLiteral(
                target: targetRegister,
                literal: value,
              );
            case StringLiteral(bytes: final bytes):
              _prototype.emitLoadLiteral(
                target: targetRegister,
                literal: String.fromCharCodes(bytes),
              );
            case Identifier(name: final name):
              _emitIdentifierToRegister(name, targetRegister);
            case VarArg():
              _emitVarArgExpression(targetRegister);
            case UnaryExpression(op: final op, expr: final expr):
              _emitUnaryExpression(op, expr, targetRegister);
            case BinaryExpression(
                  left: final left,
                  op: final op,
                  right: final right,
                )
                when op == 'and' || op == 'or':
              _emitLogicalBinaryExpression(left, op, right, targetRegister);
            case BinaryExpression(op: '..'):
              _emitConcatExpression(node, targetRegister);
            case BinaryExpression(
              left: final left,
              op: final op,
              right: final right,
            ):
              _emitBinaryExpression(
                _unwrapExpression(node) as BinaryExpression,
                left,
                op,
                right,
                targetRegister,
              );
            case TableFieldAccess(
              table: final table,
              fieldName: final fieldName,
            ):
              _emitTableFieldAccess(table, fieldName.name, targetRegister);
            case TableIndexAccess(table: final table, index: final index):
              _emitTableIndexAccess(table, index, targetRegister);
            case TableAccessExpr(table: final table, index: final index):
              _emitLegacyTableAccess(table, index, targetRegister);
            case TableConstructor(entries: final entries):
              _emitTableConstructor(entries, targetRegister);
            case FunctionCall():
              _emitSingleResultCall(
                _unwrapExpression(node) as FunctionCall,
                targetRegister: targetRegister,
              );
            case MethodCall():
              _emitSingleResultCall(
                _unwrapExpression(node) as MethodCall,
                targetRegister: targetRegister,
              );
            case FunctionLiteral(funcBody: final funcBody):
              _withSourceLine(
                _endLine(funcBody),
                () => _emitFunctionBodyToRegister(
                  funcBody,
                  targetRegister,
                  debugNode: node,
                  closureLine: math.max(1, _definitionEndLine(node) - 1),
                ),
              );
            default:
              throw UnsupportedError(
                'lua_bytecode emitter does not support '
                '${node.runtimeType} expressions',
              );
          }
        } finally {
          if (_nextTemp != tempFloor) {
            final snippet = node
                .toSource()
                .replaceAll('\n', r'\n')
                .replaceAll('\r', r'\r');
            final trimmedSnippet = snippet.length > 160
                ? '${snippet.substring(0, 157)}...'
                : snippet;
            throw StateError(
              'lua_bytecode emitter leaked temporaries while lowering '
              '${node.runtimeType} at line ${_startLine(node)}: '
              'expected $tempFloor, found $_nextTemp '
              '(source=${_prototype.source}, snippet=$trimmedSnippet)',
            );
          }
          _nextTemp = savedTemp;
        }
      },
    );
  }

  /// Emit a load instruction for a compile-time folded constant.
  void _emitFoldedConstant(AstNode node, Object? value, int targetRegister) {
    if (value == ConstantFoldingResult.constantNil) {
      _prototype.emitLoadNil(target: targetRegister);
      return;
    }

    if (value is bool) {
      _prototype.emitLoadLiteral(target: targetRegister, literal: value);
      return;
    }

    if (value is int) {
      _prototype.emitLoadLiteral(target: targetRegister, literal: value);
      return;
    }

    if (value is double) {
      _prototype.emitLoadLiteral(target: targetRegister, literal: value);
      return;
    }

    if (value is num) {
      // BigInt or other numeric.
      _prototype.emitLoadLiteral(
        target: targetRegister,
        literal: value.toInt(),
      );
      return;
    }

    if (value is List<int>) {
      // Folded string constant.
      _prototype.emitLoadLiteral(
        target: targetRegister,
        literal: String.fromCharCodes(value),
      );
      return;
    }

    if (value is String) {
      _prototype.emitLoadLiteral(target: targetRegister, literal: value);
      return;
    }

    // Maps are skipped by the caller so TableConstructor still allocates.
    throw StateError(
      'unsupported folded constant type ${value.runtimeType} '
      'for ${node.runtimeType}',
    );
  }

  void _emitIdentifierToRegister(String name, int targetRegister) {
    switch (_resolveVariable(name)) {
      case LuaBytecodeStructuredResolvedVariable(
        kind: LuaBytecodeStructuredResolvedVariableKind.local,
        register: final register,
      ):
        if (register != targetRegister) {
          _prototype.emitMove(target: targetRegister, source: register!);
        }
      case LuaBytecodeStructuredResolvedVariable(
        kind: LuaBytecodeStructuredResolvedVariableKind.upvalue,
        upvalueIndex: final upvalueIndex,
      ):
        _prototype.emitGetUpvalue(
          target: targetRegister,
          upvalue: upvalueIndex!,
        );
      case LuaBytecodeStructuredResolvedVariable(
        kind: LuaBytecodeStructuredResolvedVariableKind.global,
        name: final globalName,
      ):
        _emitGlobalAccessToRegister(globalName!, targetRegister);
    }
  }

  void _emitGlobalAccessToRegister(String name, int targetRegister) {
    switch (_resolveVariable('_ENV')) {
      case LuaBytecodeStructuredResolvedVariable(
        kind: LuaBytecodeStructuredResolvedVariableKind.local,
        register: final register,
      ):
        _emitFieldAccessToRegister(
          tableRegister: register!,
          fieldName: name,
          targetRegister: targetRegister,
        );
        return;
      case LuaBytecodeStructuredResolvedVariable(
        kind: LuaBytecodeStructuredResolvedVariableKind.upvalue,
      ):
        break;
      default:
        throw UnsupportedError(
          'lua_bytecode emitter requires an accessible _ENV binding for global access',
        );
    }

    final constantIndex = _prototype.addStringConstant(name);
    if (_fitsShortStringOperand(constantIndex)) {
      _prototype.emitGetTabUp(
        target: targetRegister,
        upvalue: _environmentUpvalueIndex,
        constantIndex: constantIndex,
      );
      return;
    }

    final keyRegister = _reserveTempBlock(1);
    _prototype.emitGetUpvalue(
      target: targetRegister,
      upvalue: _environmentUpvalueIndex,
    );
    _prototype.emitLoadLiteral(target: keyRegister, literal: name);
    _prototype.emitGetTable(
      target: targetRegister,
      table: targetRegister,
      key: keyRegister,
    );
    _releaseTempBlock(keyRegister, 1);
  }

  void _emitFieldAccessToRegister({
    required int tableRegister,
    required String fieldName,
    required int targetRegister,
  }) {
    final constantIndex = _prototype.addStringConstant(fieldName);
    if (_fitsShortStringOperand(constantIndex)) {
      _prototype.emitGetField(
        target: targetRegister,
        table: tableRegister,
        constantIndex: constantIndex,
      );
      return;
    }

    final keyRegister = _reserveTempBlock(1);
    _prototype.emitLoadLiteral(target: keyRegister, literal: fieldName);
    _prototype.emitGetTable(
      target: targetRegister,
      table: tableRegister,
      key: keyRegister,
    );
    _releaseTempBlock(keyRegister, 1);
  }

  void _emitFieldStore({
    required int tableRegister,
    required String fieldName,
    required int sourceRegister,
  }) {
    final constantIndex = _prototype.addStringConstant(fieldName);
    if (_fitsShortStringOperand(constantIndex)) {
      _prototype.emitSetField(
        table: tableRegister,
        constantIndex: constantIndex,
        source: sourceRegister,
      );
      return;
    }

    final keyRegister = _reserveTempBlock(1);
    _prototype.emitLoadLiteral(target: keyRegister, literal: fieldName);
    _prototype.emitSetTable(
      table: tableRegister,
      key: keyRegister,
      source: sourceRegister,
    );
    _releaseTempBlock(keyRegister, 1);
  }

  void _emitGlobalStore(String name, int sourceRegister) {
    switch (_resolveVariable('_ENV')) {
      case LuaBytecodeStructuredResolvedVariable(
        kind: LuaBytecodeStructuredResolvedVariableKind.local,
        register: final register,
      ):
        _emitFieldStore(
          tableRegister: register!,
          fieldName: name,
          sourceRegister: sourceRegister,
        );
        return;
      case LuaBytecodeStructuredResolvedVariable(
        kind: LuaBytecodeStructuredResolvedVariableKind.upvalue,
      ):
        break;
      default:
        throw UnsupportedError(
          'lua_bytecode emitter requires an accessible _ENV binding for global stores',
        );
    }

    final constantIndex = _prototype.addStringConstant(name);
    if (_fitsShortStringOperand(constantIndex)) {
      _prototype.emitSetTabUp(
        upvalue: _environmentUpvalueIndex,
        constantIndex: constantIndex,
        source: sourceRegister,
      );
      return;
    }

    final tempBase = _reserveTempBlock(2);
    _prototype.emitGetUpvalue(
      target: tempBase,
      upvalue: _environmentUpvalueIndex,
    );
    _prototype.emitLoadLiteral(target: tempBase + 1, literal: name);
    _prototype.emitSetTable(
      table: tempBase,
      key: tempBase + 1,
      source: sourceRegister,
    );
    _releaseTempBlock(tempBase, 2);
  }

  void _emitCheckGlobalUndefined(String name) {
    final constantIndex = _prototype.addStringConstant(name);
    switch (_resolveVariable('_ENV')) {
      case LuaBytecodeStructuredResolvedVariable(
        kind: LuaBytecodeStructuredResolvedVariableKind.local,
        register: final register,
      ):
        _prototype.emitCheckGlobal(
          envRegister: register!,
          constantIndex: constantIndex,
        );
        return;
      case LuaBytecodeStructuredResolvedVariable(
        kind: LuaBytecodeStructuredResolvedVariableKind.upvalue,
        upvalueIndex: final upvalueIndex,
      ):
        final scratch = _reserveTempBlock(1);
        _prototype.emitGetUpvalue(target: scratch, upvalue: upvalueIndex!);
        _prototype.emitCheckGlobal(
          envRegister: scratch,
          constantIndex: constantIndex,
        );
        _releaseTempBlock(scratch, 1);
        return;
      default:
        throw UnsupportedError(
          'lua_bytecode emitter requires an accessible _ENV binding for '
          'global declarations',
        );
    }
  }

  void _emitSelfLookup({
    required int receiverRegister,
    required String methodName,
    required int targetRegister,
  }) {
    final constantIndex = _prototype.addStringConstant(methodName);
    if (_fitsShortStringOperand(constantIndex)) {
      _prototype.emitSelf(
        target: targetRegister,
        receiver: receiverRegister,
        constantIndex: constantIndex,
      );
      return;
    }

    _prototype.emitMove(target: targetRegister + 1, source: receiverRegister);
    _emitFieldAccessToRegister(
      tableRegister: receiverRegister,
      fieldName: methodName,
      targetRegister: targetRegister,
    );
  }

  void _emitUnaryExpression(String op, AstNode expr, int targetRegister) {
    if (!_supportedUnaryOps.contains(op)) {
      throw UnsupportedError(
        'lua_bytecode emitter does not support unary operator $op',
      );
    }

    final operandRegister = _reserveTempBlock(1);
    _emitExpressionToRegister(expr, operandRegister);
    final opcode = switch (op) {
      '-' => 'UNM',
      '~' => 'BNOT',
      'not' => 'NOT',
      '#' => 'LEN',
      _ => throw UnsupportedError(
        'lua_bytecode emitter does not support unary operator $op',
      ),
    };
    _prototype.emitAbc(opcode, a: targetRegister, b: operandRegister, c: 0);
    _releaseTempBlock(operandRegister, 1);
  }

  void _emitVarArgExpression(int targetRegister, {int resultCount = 1}) {
    _ensureVarargAvailable();
    _prototype.emitVararg(target: targetRegister, resultCount: resultCount);
  }

  void _emitLogicalBinaryExpression(
    AstNode left,
    String op,
    AstNode right,
    int targetRegister,
  ) {
    final unwrappedLeft = _unwrapExpression(left);
    final unwrappedRight = _unwrapExpression(right);
    if (op == 'and' &&
        unwrappedLeft is BinaryExpression &&
        unwrappedRight is BinaryExpression &&
        _isOrderingComparisonOperator(unwrappedLeft.op) &&
        _isOrderingComparisonOperator(unwrappedRight.op)) {
      final operandBase = _reserveTempBlock(2);
      try {
        final leftTrueJumpPc = _emitComparisonJumpOnTrue(
          unwrappedLeft.left,
          unwrappedLeft.op,
          unwrappedLeft.right,
          operandBase,
        );
        _prototype.emitLoadLiteral(target: targetRegister, literal: false);
        final leftFalseEndJumpPc = _prototype.emitJumpPlaceholder();
        final rightStartPc = _prototype.currentPc;
        _prototype.patchJumpTarget(
          instructionPc: leftTrueJumpPc,
          targetPc: rightStartPc,
        );

        final rightTrueJumpPc = _emitComparisonJumpOnTrue(
          unwrappedRight.left,
          unwrappedRight.op,
          unwrappedRight.right,
          operandBase,
        );
        _prototype.emitLoadLiteral(target: targetRegister, literal: false);
        final rightFalseEndJumpPc = _prototype.emitJumpPlaceholder();
        final truePc = _prototype.currentPc;
        _prototype.patchJumpTarget(
          instructionPc: rightTrueJumpPc,
          targetPc: truePc,
        );
        _prototype.emitLoadLiteral(target: targetRegister, literal: true);
        final endPc = _prototype.currentPc;
        _prototype.patchJumpTarget(
          instructionPc: leftFalseEndJumpPc,
          targetPc: endPc,
        );
        _prototype.patchJumpTarget(
          instructionPc: rightFalseEndJumpPc,
          targetPc: endPc,
        );
      } finally {
        _releaseTempBlock(operandBase, 2);
      }
      return;
    }

    _emitExpressionToRegister(left, targetRegister);
    _prototype.emitTest(register: targetRegister, kFlag: op == 'or');
    final jumpPc = _prototype.emitJumpPlaceholder();
    _emitExpressionToRegister(right, targetRegister);
    _prototype.patchJumpTarget(
      instructionPc: jumpPc,
      targetPc: _prototype.currentPc,
    );
  }

  void _emitBinaryExpression(
    BinaryExpression expression,
    AstNode left,
    String op,
    AstNode right,
    int targetRegister,
  ) {
    if (_isComparisonOperator(op)) {
      _emitComparisonExpression(left, op, right, targetRegister);
      return;
    }
    if (!_supportedBinaryOps.contains(op)) {
      throw UnsupportedError(
        'lua_bytecode emitter does not support binary operator $op',
      );
    }
    if (op == '..') {
      _emitConcatExpression(BinaryExpression(left, op, right), targetRegister);
      return;
    }
    if (_leftLinearBinaryOps.contains(op)) {
      final operands = <AstNode>[];
      _collectLeftLinearBinaryOperands(
        BinaryExpression(left, op, right),
        op,
        operands,
      );
      if (operands.length > 2) {
        _emitLeftLinearBinaryChain(operands, op, targetRegister);
        return;
      }
    }

    // luac55-style: evaluate left into the destination, right into one
    // scratch, then ARITH dest,dest,scratch (no temp result + MOVE).
    // Safe when the destination is not live in [right] as a source that
    // must be read after left overwrites it — for the common `s = s + x`
    // / `t = s + x` shapes left is fully evaluated first (Lua order).
    final operatorLine = _multilineBinaryOperatorLine(expression);
    if (_unwrapExpression(right) case NumberLiteral(value: final int n)
        when op == '+' &&
            operatorLine == null &&
            LuaBytecodeInstructionLayout.fitsSignedArgC(n)) {
      final source = _emitOperandRegister(left, targetRegister);
      _prototype.emitAbc(
        'ADDI',
        a: targetRegister,
        b: source,
        c: n + LuaBytecodeInstructionLayout.offsetSC,
      );
      _prototype.emitAbc(
        'MMBINI',
        a: source,
        b: n + LuaBytecodeInstructionLayout.offsetSB,
        c: _binaryMetamethodEventFor(op),
      );
      return;
    }
    _withStickySourceLine(
      operatorLine,
      () => _emitExpressionToRegister(
        left,
        targetRegister,
        lineOverride: operatorLine,
      ),
    );
    final scratch = _reserveTempBlock(1);
    try {
      final rightRegister = _emitOperandRegister(right, scratch);
      _withSourceLine(operatorLine, () {
        _prototype.emitAbc(
          _binaryOpcodeFor(op),
          a: targetRegister,
          b: targetRegister,
          c: rightRegister,
        );
        _prototype.emitAbc(
          'MMBIN',
          a: targetRegister,
          b: rightRegister,
          c: _binaryMetamethodEventFor(op),
        );
      });
    } finally {
      _releaseTempBlock(scratch, 1);
    }
  }

  void _collectLeftLinearBinaryOperands(
    AstNode node,
    String op,
    List<AstNode> operands,
  ) {
    switch (_unwrapExpression(node)) {
      case BinaryExpression(
            left: final left,
            op: final nestedOp,
            right: final right,
          )
          when nestedOp == op:
        _collectLeftLinearBinaryOperands(left, op, operands);
        operands.add(_unwrapExpression(right));
      case final expr:
        operands.add(expr);
    }
  }

  void _emitLeftLinearBinaryChain(
    List<AstNode> operands,
    String op,
    int targetRegister,
  ) {
    _emitExpressionToRegister(operands.first, targetRegister);
    final scratch = _reserveTempBlock(1);
    try {
      for (final operand in operands.skip(1)) {
        final rightRegister = _emitOperandRegister(operand, scratch);
        _prototype.emitAbc(
          _binaryOpcodeFor(op),
          a: targetRegister,
          b: targetRegister,
          c: rightRegister,
        );
        _prototype.emitAbc(
          'MMBIN',
          a: targetRegister,
          b: rightRegister,
          c: _binaryMetamethodEventFor(op),
        );
      }
    } finally {
      _releaseTempBlock(scratch, 1);
    }
  }

  void _emitComparisonExpression(
    AstNode left,
    String op,
    AstNode right,
    int targetRegister,
  ) {
    final operandBase = _reserveTempBlock(2);
    _emitComparisonTest(left, op, right, operandBase);
    _prototype.emitJump(1);
    _prototype.emitAbc('LFALSESKIP', a: targetRegister, b: 0, c: 0);
    _prototype.emitAbc('LOADTRUE', a: targetRegister, b: 0, c: 0);
    _releaseTempBlock(operandBase, 2);
  }

  void _emitComparisonTest(
    AstNode left,
    String op,
    AstNode right,
    int operandBase, {
    bool invert = false,
  }) {
    if (_unwrapExpression(right) case NumberLiteral(value: final int n)) {
      final encoded = n + LuaBytecodeInstructionLayout.offsetSB;
      if (n >= -LuaBytecodeInstructionLayout.offsetSB &&
          n <=
              LuaBytecodeInstructionLayout.maxArgB -
                  LuaBytecodeInstructionLayout.offsetSB) {
        _prototype.emitAbc(
          switch (op) {
            '==' || '~=' => 'EQI',
            '<' => 'LTI',
            '<=' => 'LEI',
            '>' => 'GTI',
            '>=' => 'GEI',
            _ => throw UnsupportedError('unsupported comparison $op'),
          },
          a: _emitOperandRegister(left, operandBase),
          b: encoded,
          c: 0,
          k: (op != '~=') != invert,
        );
        return;
      }
    }
    final comparison = _comparisonPlanFor(op);
    final firstOperand = comparison.$1 ? right : left;
    final secondOperand = comparison.$1 ? left : right;
    final firstRegister = _emitOperandRegister(firstOperand, operandBase);
    final secondRegister = _emitOperandRegister(
      secondOperand,
      firstRegister == operandBase ? operandBase + 1 : operandBase,
    );
    _prototype.emitAbc(
      comparison.$2,
      a: firstRegister,
      b: secondRegister,
      c: 0,
      k: comparison.$3 != invert,
    );
  }

  int _emitOperandRegister(AstNode node, int targetRegister) {
    if (_unwrapExpression(node) case Identifier(name: final name)) {
      final resolved = _resolveVariable(name);
      if (resolved.kind == LuaBytecodeStructuredResolvedVariableKind.local) {
        return resolved.register!;
      }
    }
    _emitExpressionToRegister(node, targetRegister);
    return targetRegister;
  }

  int _emitComparisonJumpOnTrue(
    AstNode left,
    String op,
    AstNode right,
    int operandBase,
  ) {
    _emitComparisonTest(left, op, right, operandBase);
    return _prototype.emitJumpPlaceholder();
  }

  void _emitConcatExpression(AstNode node, int targetRegister) {
    final operands = <AstNode>[];
    _collectConcatOperands(_unwrapExpression(node), operands);
    final operandBase = _reserveTempBlock(operands.length);
    for (var index = 0; index < operands.length; index++) {
      _emitExpressionToRegister(operands[index], operandBase + index);
    }
    _prototype.emitAbc('CONCAT', a: operandBase, b: operands.length, c: 0);
    if (operandBase != targetRegister) {
      _prototype.emitMove(target: targetRegister, source: operandBase);
    }
    _releaseTempBlock(operandBase, operands.length);
  }

  void _collectConcatOperands(AstNode node, List<AstNode> operands) {
    switch (_unwrapExpression(node)) {
      case BinaryExpression(left: final left, op: '..', right: final right):
        _collectConcatOperands(left, operands);
        _collectConcatOperands(right, operands);
      case final expr:
        operands.add(expr);
    }
  }

  void _emitTableFieldAccess(
    AstNode table,
    String fieldName,
    int targetRegister,
  ) {
    if (_emitVirtualVarargFieldAccess(table, fieldName, targetRegister)) {
      return;
    }
    _emitExpressionToRegister(table, targetRegister);
    _emitFieldAccessToRegister(
      tableRegister: targetRegister,
      fieldName: fieldName,
      targetRegister: targetRegister,
    );
  }

  void _emitTableIndexAccess(AstNode table, AstNode index, int targetRegister) {
    if (_emitVirtualVarargIndexAccess(table, index, targetRegister)) {
      return;
    }
    _emitExpressionToRegister(table, targetRegister);
    final immediateIndex = _immediateIndex(index);
    if (immediateIndex != null) {
      _prototype.emitGetI(
        target: targetRegister,
        table: targetRegister,
        index: immediateIndex,
      );
      return;
    }

    final keyRegister = _reserveTempBlock(1);
    _emitExpressionToRegister(index, keyRegister);
    _prototype.emitGetTable(
      target: targetRegister,
      table: targetRegister,
      key: keyRegister,
    );
    _releaseTempBlock(keyRegister, 1);
  }

  bool _emitVirtualVarargFieldAccess(
    AstNode table,
    String fieldName,
    int targetRegister,
  ) {
    if (_unwrapExpression(table) case Identifier(
      name: final name,
    ) when name == _virtualVarargName && _lookupLocal(name) == null) {
      return _emitVirtualVarargKeyAccess(
        literalKey: fieldName,
        targetRegister: targetRegister,
      );
    }
    return false;
  }

  bool _emitVirtualVarargIndexAccess(
    AstNode table,
    AstNode index,
    int targetRegister,
  ) {
    if (_unwrapExpression(table) case Identifier(
      name: final name,
    ) when name == _virtualVarargName && _lookupLocal(name) == null) {
      final immediateIndex = _immediateIndex(index);
      if (immediateIndex != null) {
        return _emitVirtualVarargKeyAccess(
          literalKey: immediateIndex,
          targetRegister: targetRegister,
        );
      }

      return _emitVirtualVarargKeyAccess(
        keyExpression: index,
        targetRegister: targetRegister,
      );
    }
    return false;
  }

  bool _emitVirtualVarargKeyAccess({
    Object? literalKey,
    AstNode? keyExpression,
    required int targetRegister,
  }) {
    final tempBase = _reserveTempBlock(2);
    final keyRegister = tempBase == targetRegister ? tempBase + 1 : tempBase;
    try {
      if (keyExpression != null) {
        _emitExpressionToRegister(keyExpression, keyRegister);
      } else {
        _prototype.emitLoadLiteral(target: keyRegister, literal: literalKey);
      }
      _prototype.emitAbc('GETVARG', a: targetRegister, b: 0, c: keyRegister);
      return true;
    } finally {
      _releaseTempBlock(tempBase, 2);
    }
  }

  void _emitLegacyTableAccess(
    AstNode table,
    AstNode index,
    int targetRegister,
  ) {
    if (_unwrapExpression(index) case Identifier(name: final name)) {
      _emitTableFieldAccess(table, name, targetRegister);
      return;
    }
    _emitTableIndexAccess(table, index, targetRegister);
  }

  void _emitTableConstructor(List<TableEntry> entries, int targetRegister) {
    final arrayEntryCount = entries.whereType<TableEntryLiteral>().length;
    final trailingOpenEntry = _trailingOpenResultConstructorEntry(entries);
    final needsSetList = arrayEntryCount > 0;
    if (!needsSetList) {
      _prototype.emitNewTable(target: targetRegister, arraySize: 0);
      _emitTableConstructorKeyedEntries(entries, targetRegister);
      return;
    }

    final workingWidth = math.max(
      _maxConstructorArrayBatchWidth(entries),
      trailingOpenEntry == null
          ? 0
          : _pendingWidthBeforeTrailingOpen(entries) +
                _callRegisterWidth(trailingOpenEntry),
    );
    final reuseTargetRegister = targetRegister + 1 >= _nextTemp;
    final tempBase = reuseTargetRegister
        ? _reserveTempBlock(workingWidth)
        : _reserveTempBlock(workingWidth + 1);
    final tableRegister = reuseTargetRegister ? targetRegister : tempBase;
    final valueBase = reuseTargetRegister ? tempBase : tempBase + 1;
    _prototype.emitNewTable(target: tableRegister, arraySize: arrayEntryCount);

    final pendingArrayEntries = <AstNode>[];
    var nextArrayIndex = 1;

    void flushPendingArrayEntries() {
      if (pendingArrayEntries.isEmpty) {
        return;
      }

      var offset = 0;
      while (offset < pendingArrayEntries.length) {
        final chunkEnd = math.min(
          offset + LuaBytecodeInstructionLayout.maxArgVB,
          pendingArrayEntries.length,
        );
        final chunk = pendingArrayEntries.sublist(offset, chunkEnd);
        for (var index = 0; index < chunk.length; index++) {
          _emitExpressionToRegister(chunk[index], valueBase + index);
        }
        _prototype.emitSetList(
          table: tableRegister,
          count: chunk.length,
          startIndex: nextArrayIndex,
        );
        nextArrayIndex += chunk.length;
        offset = chunkEnd;
      }

      pendingArrayEntries.clear();
    }

    try {
      for (var index = 0; index < entries.length; index++) {
        final entry = entries[index];
        switch (entry) {
          case TableEntryLiteral(expr: final expr):
            final isLastEntry = index == entries.length - 1;
            final openExpression = isLastEntry ? _unwrapExpression(expr) : null;
            if (openExpression != null &&
                _isOpenResultExpression(openExpression)) {
              final pendingPrefixCount = pendingArrayEntries.length;
              for (
                var pendingIndex = 0;
                pendingIndex < pendingPrefixCount;
                pendingIndex++
              ) {
                _emitExpressionToRegister(
                  pendingArrayEntries[pendingIndex],
                  valueBase + pendingIndex,
                );
              }
              pendingArrayEntries.clear();
              _emitOpenResultExpression(
                openExpression,
                baseRegister: valueBase + pendingPrefixCount,
              );
              _prototype.emitSetList(
                table: tableRegister,
                count: 0,
                startIndex: nextArrayIndex,
              );
              nextArrayIndex += pendingPrefixCount + 1;
              continue;
            }

            pendingArrayEntries.add(expr);
            if (pendingArrayEntries.length ==
                LuaBytecodeInstructionLayout.maxArgVB) {
              flushPendingArrayEntries();
            }
          case KeyedTableEntry(key: final key, value: final value):
            flushPendingArrayEntries();
            final field = _unwrapExpression(key);
            if (field is! Identifier) {
              throw UnsupportedError(
                'lua_bytecode emitter only supports identifier keyed table entries',
              );
            }
            final valueRegister = _reserveTempBlock(1);
            _emitExpressionToRegister(value, valueRegister);
            _emitFieldStore(
              tableRegister: tableRegister,
              fieldName: field.name,
              sourceRegister: valueRegister,
            );
            _releaseTempBlock(valueRegister, 1);
          case IndexedTableEntry(key: final key, value: final value):
            flushPendingArrayEntries();
            final valueRegister = _reserveTempBlock(1);
            _emitExpressionToRegister(value, valueRegister);
            _emitTableIndexStore(
              tableRegister: tableRegister,
              index: key,
              sourceRegister: valueRegister,
            );
            _releaseTempBlock(valueRegister, 1);
        }
      }

      flushPendingArrayEntries();
      if (tableRegister != targetRegister) {
        _prototype.emitMove(target: targetRegister, source: tableRegister);
      }
    } finally {
      _releaseTempBlock(
        tempBase,
        reuseTargetRegister ? workingWidth : workingWidth + 1,
      );
    }
  }

  int _maxConstructorArrayBatchWidth(List<TableEntry> entries) {
    var maxWidth = 0;
    var currentRun = 0;
    for (final entry in entries) {
      switch (entry) {
        case TableEntryLiteral():
          currentRun += 1;
          if (currentRun >= LuaBytecodeInstructionLayout.maxArgVB) {
            maxWidth = LuaBytecodeInstructionLayout.maxArgVB;
            currentRun = 0;
          } else {
            maxWidth = math.max(maxWidth, currentRun);
          }
        case KeyedTableEntry() || IndexedTableEntry():
          maxWidth = math.max(maxWidth, currentRun);
          currentRun = 0;
      }
    }
    return math.max(maxWidth, currentRun);
  }

  int _pendingWidthBeforeTrailingOpen(List<TableEntry> entries) {
    if (_trailingOpenResultConstructorEntry(entries) == null) {
      return 0;
    }

    var currentRun = 0;
    for (var index = 0; index < entries.length - 1; index++) {
      switch (entries[index]) {
        case TableEntryLiteral():
          currentRun += 1;
        case KeyedTableEntry() || IndexedTableEntry():
          currentRun = 0;
      }
    }
    return currentRun;
  }

  void _emitTableConstructorKeyedEntries(
    List<TableEntry> entries,
    int tableRegister,
  ) {
    for (final entry in entries) {
      switch (entry) {
        case TableEntryLiteral():
          throw UnsupportedError(
            'lua_bytecode emitter expected array entries for setlist-backed constructors',
          );
        case KeyedTableEntry(key: final key, value: final value):
          final field = _unwrapExpression(key);
          if (field is! Identifier) {
            throw UnsupportedError(
              'lua_bytecode emitter only supports identifier keyed table entries',
            );
          }
          final valueRegister = _reserveTempBlock(1);
          _emitExpressionToRegister(value, valueRegister);
          _emitFieldStore(
            tableRegister: tableRegister,
            fieldName: field.name,
            sourceRegister: valueRegister,
          );
          _releaseTempBlock(valueRegister, 1);
        case IndexedTableEntry(key: final key, value: final value):
          final valueRegister = _reserveTempBlock(1);
          _emitExpressionToRegister(value, valueRegister);
          _emitTableIndexStore(
            tableRegister: tableRegister,
            index: key,
            sourceRegister: valueRegister,
          );
          _releaseTempBlock(valueRegister, 1);
      }
    }
  }

  Call? _trailingOpenResultConstructorEntry(List<TableEntry> entries) {
    if (entries.isEmpty) {
      return null;
    }
    final lastEntry = entries.last;
    if (lastEntry case TableEntryLiteral(expr: final expr)) {
      final normalized = _unwrapExpression(expr);
      if (normalized is Call) {
        return normalized;
      }
    }
    return null;
  }

  void _emitFunctionBodyToRegister(
    FunctionBody body,
    int targetRegister, {
    AstNode? debugNode,
    bool implicitSelf = false,
    Set<String> declaredGlobals = const <String>{},
    int? closureLine,
  }) {
    if (body.implicitSelf && !implicitSelf) {
      throw UnsupportedError(
        'lua_bytecode emitter does not support implicit-self function bodies',
      );
    }
    final parameterList = <Identifier>[...?body.parameters];
    if (implicitSelf &&
        (parameterList.isEmpty || parameterList.first.name != 'self')) {
      parameterList.insert(0, Identifier('self'));
    }
    final needsVarargTable = needsMaterializedVarargTable(body);
    final flags =
        (body.isVararg ? LuaBytecodePrototypeFlags.hasHiddenVarargs : 0) |
        (needsVarargTable ? LuaBytecodePrototypeFlags.hasVarargTable : 0);
    final functionStartNode = debugNode ?? body;
    final lineDefined = _startLine(functionStartNode);
    final childPrototype = LuaBytecodePrototypeBuilder(
      lineDefined: lineDefined,
      lastLineDefined: _endLine(functionStartNode),
      parameterCount: parameterList.length,
      flags: flags,
      source: _prototype.source,
    );
    final childCompiler = LuaBytecodeStructuredCompiler.nested(
      childPrototype,
      this,
      parameters: parameterList,
      declaredGlobals: declaredGlobals,
      virtualVarargName: !needsVarargTable ? body.varargName?.name : null,
      foldingResult: foldingResult,
    );
    if (needsVarargTable) {
      final varargName = body.varargName;
      if (varargName != null) {
        final register = childCompiler._allocateRegisters(1);
        childCompiler._bindSyntheticLocal(
          varargName.name,
          register: register,
          startPc: 1,
        );
      }
    }
    childCompiler.compileFunctionBody(body.body);
    final firstInstructionLine = childPrototype.firstInstructionLine;
    if (childPrototype.lineDefined <= 0 &&
        firstInstructionLine != null &&
        firstInstructionLine > 0) {
      childPrototype.lineDefined = firstInstructionLine;
    }
    final childIndex = _prototype.addChildPrototype(childPrototype);
    _withSourceLine(
      closureLine,
      () => _prototype.emitClosure(
        target: targetRegister,
        childIndex: childIndex,
      ),
    );
  }

  static bool needsMaterializedVarargTable(FunctionBody body) {
    final varargName = body.varargName?.name;
    if (varargName == null) {
      return false;
    }
    if (varargName == '_ENV') {
      return true;
    }

    var needsTable = false;
    var nestedDepth = 0;

    bool nestedFunctionShadows(FunctionBody nestedBody) {
      for (final parameter in nestedBody.parameters ?? const <Identifier>[]) {
        if (parameter.name == varargName) {
          return true;
        }
      }
      return nestedBody.varargName?.name == varargName;
    }

    void visitNode(
      AstNode? node, {
      AstNode? parent,
      bool assignmentTarget = false,
    }) {
      if (node == null || needsTable) {
        return;
      }

      switch (_unwrapExpression(node)) {
        case Identifier(name: final name) when name == varargName:
          final isReadonlyVirtualAccess =
              !assignmentTarget &&
              ((parent is TableIndexAccess && identical(parent.table, node)) ||
                  (parent is TableFieldAccess &&
                      identical(parent.table, node)) ||
                  (parent is TableAccessExpr && identical(parent.table, node)));
          if (!isReadonlyVirtualAccess || nestedDepth != 0) {
            needsTable = true;
          }
        case Identifier():
          return;
        case Program(statements: final statements):
          for (final statement in statements) {
            visitNode(statement);
          }
        case DoBlock(body: final statements):
          for (final statement in statements) {
            visitNode(statement);
          }
        case Assignment(targets: final targets, exprs: final exprs):
          for (final target in targets) {
            visitNode(target, assignmentTarget: true);
          }
          for (final expr in exprs) {
            visitNode(expr);
          }
        case LocalDeclaration(exprs: final exprs):
          for (final expr in exprs) {
            visitNode(expr);
          }
        case GlobalDeclaration(exprs: final exprs):
          for (final expr in exprs) {
            visitNode(expr);
          }
        case IfStatement(
          cond: final cond,
          thenBlock: final thenBlock,
          elseIfs: final elseIfs,
          elseBlock: final elseBlock,
        ):
          visitNode(cond);
          for (final clause in elseIfs) {
            visitNode(clause);
          }
          for (final statement in thenBlock) {
            visitNode(statement);
          }
          for (final statement in elseBlock) {
            visitNode(statement);
          }
        case ElseIfClause(cond: final cond, thenBlock: final thenBlock):
          visitNode(cond);
          for (final statement in thenBlock) {
            visitNode(statement);
          }
        case WhileStatement(cond: final cond, body: final statements):
          visitNode(cond);
          for (final statement in statements) {
            visitNode(statement);
          }
        case ForLoop(
          start: final start,
          endExpr: final endExpr,
          stepExpr: final stepExpr,
          body: final statements,
        ):
          visitNode(start);
          visitNode(endExpr);
          visitNode(stepExpr);
          for (final statement in statements) {
            visitNode(statement);
          }
        case ForInLoop(iterators: final iterators, body: final statements):
          for (final expr in iterators) {
            visitNode(expr);
          }
          for (final statement in statements) {
            visitNode(statement);
          }
        case RepeatUntilLoop(body: final statements, cond: final cond):
          for (final statement in statements) {
            visitNode(statement);
          }
          visitNode(cond);
        case FunctionDef(name: final name, body: final nestedBody):
          visitNode(name.first);
          if (!nestedFunctionShadows(nestedBody)) {
            nestedDepth++;
            for (final statement in nestedBody.body) {
              visitNode(statement);
            }
            nestedDepth--;
          }
        case LocalFunctionDef(funcBody: final nestedBody) ||
            FunctionLiteral(funcBody: final nestedBody):
          if (!nestedFunctionShadows(nestedBody)) {
            nestedDepth++;
            for (final statement in nestedBody.body) {
              visitNode(statement);
            }
            nestedDepth--;
          }
        case ReturnStatement(expr: final values):
          for (final value in values) {
            visitNode(value);
          }
        case ExpressionStatement(expr: final expr):
          visitNode(expr);
        case YieldStatement(expr: final args):
          for (final arg in args) {
            visitNode(arg);
          }
        case BinaryExpression(left: final left, right: final right):
          visitNode(left);
          visitNode(right);
        case UnaryExpression(expr: final expr):
          visitNode(expr);
        case GroupedExpression(expr: final expr):
          visitNode(expr);
        case TableAccessExpr(table: final table, index: final index):
          visitNode(table, parent: node, assignmentTarget: assignmentTarget);
          visitNode(index);
        case TableFieldAccess(table: final table):
          visitNode(table, parent: node, assignmentTarget: assignmentTarget);
        case TableIndexAccess(table: final table, index: final index):
          visitNode(table, parent: node, assignmentTarget: assignmentTarget);
          visitNode(index);
        case FunctionCall(name: final name, args: final args):
          visitNode(name);
          for (final arg in args) {
            visitNode(arg);
          }
        case MethodCall(
          prefix: final object,
          methodName: final method,
          args: final args,
        ):
          visitNode(object);
          visitNode(method);
          for (final arg in args) {
            visitNode(arg);
          }
        case TableConstructor(entries: final entries):
          for (final entry in entries) {
            visitNode(entry);
          }
        case KeyedTableEntry(key: final key, value: final value):
          visitNode(key);
          visitNode(value);
        case IndexedTableEntry(key: final index, value: final value):
          visitNode(index);
          visitNode(value);
        case TableEntryLiteral(expr: final value):
          visitNode(value);
        case AssignmentIndexAccessExpr(
          target: final table,
          index: final index,
          :final value,
        ):
          visitNode(table, parent: node, assignmentTarget: assignmentTarget);
          visitNode(index);
          visitNode(value);
        case Break() ||
            Goto() ||
            Label() ||
            NilValue() ||
            NumberLiteral() ||
            StringLiteral() ||
            BooleanLiteral() ||
            VarArg() ||
            FunctionName():
          return;
        default:
          needsTable = true;
      }
    }

    for (final statement in body.body) {
      visitNode(statement);
      if (needsTable) {
        break;
      }
    }
    return needsTable;
  }

  void _storeRegisterToFunctionNamePath(FunctionName name, int sourceRegister) {
    late final String fieldName;
    final tablePath = <Identifier>[name.first];

    if (name.method != null) {
      fieldName = name.method!.name;
      tablePath.addAll(name.rest);
    } else {
      fieldName = name.rest.last.name;
      tablePath.addAll(name.rest.take(name.rest.length - 1));
    }

    final tableRegister = _reserveTempBlock(1);
    _emitQualifiedTablePathToRegister(tablePath, tableRegister);
    _emitFieldStore(
      tableRegister: tableRegister,
      fieldName: fieldName,
      sourceRegister: sourceRegister,
    );
    _releaseTempBlock(tableRegister, 1);
  }

  void _emitQualifiedTablePathToRegister(
    List<Identifier> path,
    int targetRegister,
  ) {
    if (path.isEmpty) {
      throw UnsupportedError(
        'lua_bytecode emitter requires a non-empty function target path',
      );
    }

    _emitIdentifierToRegister(path.first.name, targetRegister);
    for (final segment in path.skip(1)) {
      _emitFieldAccessToRegister(
        tableRegister: targetRegister,
        fieldName: segment.name,
        targetRegister: targetRegister,
      );
    }
  }

  void _emitTableIndexStore({
    required int tableRegister,
    required AstNode index,
    required int sourceRegister,
  }) {
    final immediateIndex = _immediateIndex(index);
    if (immediateIndex != null) {
      _prototype.emitSetI(
        table: tableRegister,
        index: immediateIndex,
        source: sourceRegister,
      );
      return;
    }

    final keyRegister = _reserveTempBlock(1);
    _emitExpressionToRegister(index, keyRegister);
    _prototype.emitSetTable(
      table: tableRegister,
      key: keyRegister,
      source: sourceRegister,
    );
    _releaseTempBlock(keyRegister, 1);
  }

  void _emitSingleResultCall(Call call, {required int targetRegister}) {
    final emitted = _emitCallToTemporary(call, resultCount: 1);
    if (emitted.base != targetRegister) {
      _prototype.emitMove(target: targetRegister, source: emitted.base);
    }
    _releaseTempBlock(emitted.base, emitted.width);
  }

  ({int base, int width}) _emitCallToTemporary(
    Call call, {
    required int resultCount,
  }) {
    final width = math.max(_callRegisterWidth(call), math.max(resultCount, 1));
    final base = _reserveTempBlock(width);
    _emitFixedResultCall(call, baseRegister: base, resultCount: resultCount);
    return (base: base, width: width);
  }

  void _emitDiscardedCall(Call call) {
    final width = _callRegisterWidth(call);
    final base = _reserveTempBlock(width);
    _emitNoResultCall(call, baseRegister: base);
    _releaseTempBlock(base, width);
  }

  void _emitOpenResultCall(Call call, {required int baseRegister}) {
    final callLine = _multilineCallLine(call);
    switch (call) {
      case FunctionCall(name: final name, args: final args):
        _emitExpressionToRegister(name, baseRegister);
        final openArgs = _hasTrailingOpenExpression(args);
        final fixedArgs = openArgs ? args.length - 1 : args.length;
        for (var index = 0; index < fixedArgs; index++) {
          _emitExpressionToRegister(args[index], baseRegister + index + 1);
        }
        if (openArgs) {
          _emitOpenResultExpression(
            args.last,
            baseRegister: baseRegister + args.length,
          );
          _withSourceLine(
            callLine,
            () => _prototype.emitCallWithOpenArgumentsAndResults(
              baseRegister: baseRegister,
            ),
          );
        } else {
          _withSourceLine(
            callLine,
            () => _prototype.emitCallWithOpenResults(
              baseRegister: baseRegister,
              argumentCount: args.length,
            ),
          );
        }
      case MethodCall(
        prefix: final prefix,
        methodName: final methodName,
        args: final args,
      ):
        final method = _unwrapExpression(methodName);
        if (method is! Identifier) {
          throw UnsupportedError(
            'lua_bytecode emitter only supports identifier method names',
          );
        }
        _emitExpressionToRegister(prefix, baseRegister);
        _emitSelfLookup(
          receiverRegister: baseRegister,
          methodName: method.name,
          targetRegister: baseRegister,
        );
        final openArgs = _hasTrailingOpenExpression(args);
        final fixedArgs = openArgs ? args.length - 1 : args.length;
        for (var index = 0; index < fixedArgs; index++) {
          _emitExpressionToRegister(args[index], baseRegister + index + 2);
        }
        if (openArgs) {
          _emitOpenResultExpression(
            args.last,
            baseRegister: baseRegister + args.length + 1,
          );
          _withSourceLine(
            callLine,
            () => _prototype.emitCallWithOpenArgumentsAndResults(
              baseRegister: baseRegister,
            ),
          );
        } else {
          _withSourceLine(
            callLine,
            () => _prototype.emitCallWithOpenResults(
              baseRegister: baseRegister,
              argumentCount: args.length + 1,
            ),
          );
        }
    }
  }

  void _emitFixedResultCall(
    Call call, {
    required int baseRegister,
    required int resultCount,
  }) {
    final callLine = _multilineCallLine(call);
    switch (call) {
      case FunctionCall(name: final name, args: final args):
        _emitExpressionToRegister(name, baseRegister);
        final openArgs = _hasTrailingOpenExpression(args);
        final fixedArgs = openArgs ? args.length - 1 : args.length;
        for (var index = 0; index < fixedArgs; index++) {
          _emitExpressionToRegister(args[index], baseRegister + index + 1);
        }
        if (openArgs) {
          _emitOpenResultExpression(
            args.last,
            baseRegister: baseRegister + args.length,
          );
          _withSourceLine(
            callLine,
            () => _prototype.emitCallWithOpenArguments(
              baseRegister: baseRegister,
              resultCount: resultCount,
            ),
          );
        } else {
          _withSourceLine(
            callLine,
            () => _prototype.emitCall(
              baseRegister: baseRegister,
              argumentCount: args.length,
              resultCount: resultCount,
            ),
          );
        }
      case MethodCall(
        prefix: final prefix,
        methodName: final methodName,
        args: final args,
      ):
        final method = _unwrapExpression(methodName);
        if (method is! Identifier) {
          throw UnsupportedError(
            'lua_bytecode emitter only supports identifier method names',
          );
        }
        _emitExpressionToRegister(prefix, baseRegister);
        _emitSelfLookup(
          receiverRegister: baseRegister,
          methodName: method.name,
          targetRegister: baseRegister,
        );
        final openArgs = _hasTrailingOpenExpression(args);
        final fixedArgs = openArgs ? args.length - 1 : args.length;
        for (var index = 0; index < fixedArgs; index++) {
          _emitExpressionToRegister(args[index], baseRegister + index + 2);
        }
        if (openArgs) {
          _emitOpenResultExpression(
            args.last,
            baseRegister: baseRegister + args.length + 1,
          );
          _withSourceLine(
            callLine,
            () => _prototype.emitCallWithOpenArguments(
              baseRegister: baseRegister,
              resultCount: resultCount,
            ),
          );
        } else {
          _withSourceLine(
            callLine,
            () => _prototype.emitCall(
              baseRegister: baseRegister,
              argumentCount: args.length + 1,
              resultCount: resultCount,
            ),
          );
        }
    }
  }

  void _emitNoResultCall(Call call, {required int baseRegister}) {
    _emitFixedResultCall(call, baseRegister: baseRegister, resultCount: 0);
  }

  void _emitFixedResultExpression(
    AstNode node, {
    required int baseRegister,
    required int resultCount,
  }) {
    switch (_unwrapExpression(node)) {
      case final Call call:
        _emitFixedResultCall(
          call,
          baseRegister: baseRegister,
          resultCount: resultCount,
        );
      case VarArg():
        _emitVarArgExpression(baseRegister, resultCount: resultCount);
      case final expr:
        throw UnsupportedError(
          'lua_bytecode emitter does not support open-result '
          '${expr.runtimeType} expressions',
        );
    }
  }

  void _emitOpenResultExpression(AstNode node, {required int baseRegister}) {
    switch (_unwrapExpression(node)) {
      case final Call call:
        _emitOpenResultCall(call, baseRegister: baseRegister);
      case VarArg():
        _emitVarArgExpression(baseRegister, resultCount: 0);
      case final expr:
        throw UnsupportedError(
          'lua_bytecode emitter does not support open-result '
          '${expr.runtimeType} expressions',
        );
    }
  }

  void _emitTailCall(Call call, {required int baseRegister}) {
    final callLine = _multilineCallLine(call);
    switch (call) {
      case FunctionCall(name: final name, args: final args):
        _emitExpressionToRegister(name, baseRegister);
        final openArgs = _hasTrailingOpenExpression(args);
        final fixedArgs = openArgs ? args.length - 1 : args.length;
        for (var index = 0; index < fixedArgs; index++) {
          _emitExpressionToRegister(args[index], baseRegister + index + 1);
        }
        if (openArgs) {
          _emitOpenResultExpression(
            args.last,
            baseRegister: baseRegister + args.length,
          );
          _withSourceLine(
            callLine,
            () => _prototype.emitTailCallWithOpenArguments(
              baseRegister: baseRegister,
            ),
          );
        } else {
          _withSourceLine(
            callLine,
            () => _prototype.emitTailCall(
              baseRegister: baseRegister,
              argumentCount: args.length,
            ),
          );
        }
      case MethodCall(
        prefix: final prefix,
        methodName: final methodName,
        args: final args,
      ):
        final method = _unwrapExpression(methodName);
        if (method is! Identifier) {
          throw UnsupportedError(
            'lua_bytecode emitter only supports identifier method names',
          );
        }
        _emitExpressionToRegister(prefix, baseRegister);
        _emitSelfLookup(
          receiverRegister: baseRegister,
          methodName: method.name,
          targetRegister: baseRegister,
        );
        final openArgs = _hasTrailingOpenExpression(args);
        final fixedArgs = openArgs ? args.length - 1 : args.length;
        for (var index = 0; index < fixedArgs; index++) {
          _emitExpressionToRegister(args[index], baseRegister + index + 2);
        }
        if (openArgs) {
          _emitOpenResultExpression(
            args.last,
            baseRegister: baseRegister + args.length + 1,
          );
          _withSourceLine(
            callLine,
            () => _prototype.emitTailCallWithOpenArguments(
              baseRegister: baseRegister,
            ),
          );
        } else {
          _withSourceLine(
            callLine,
            () => _prototype.emitTailCall(
              baseRegister: baseRegister,
              argumentCount: args.length + 1,
            ),
          );
        }
    }
  }

  bool _shouldDeoptTailCall(Call call) => switch (_unwrapExpression(call)) {
    FunctionCall(name: Identifier(name: final name))
        when name == 'pcall' || name == 'xpcall' =>
      true,
    _ => false,
  };

  int _callRegisterWidth(Call call) => switch (call) {
    FunctionCall(args: final args) when _hasTrailingOpenExpression(args) =>
      args.length + _openResultRegisterWidth(args.last),
    FunctionCall(args: final args) => args.length + 1,
    MethodCall(args: final args) when _hasTrailingOpenExpression(args) =>
      args.length + 1 + _openResultRegisterWidth(args.last),
    MethodCall(args: final args) => args.length + 2,
    _ => throw UnsupportedError(
      'lua_bytecode emitter does not support ${call.runtimeType} call expressions',
    ),
  };

  LuaBytecodeStructuredResolvedVariable _resolveVariable(String name) {
    final currentFunctionBinding = _resolveCurrentFunctionBinding(name);
    if (currentFunctionBinding != null) {
      return currentFunctionBinding;
    }

    if (_declaredGlobals.contains(name)) {
      return LuaBytecodeStructuredResolvedVariable.global(name: name);
    }

    final capture = _provideCapture(name);
    if (capture != null) {
      return LuaBytecodeStructuredResolvedVariable.upvalue(
        name: name,
        upvalueIndex: capture.index,
      );
    }

    if (_inheritedDeclaredGlobals.contains(name)) {
      return LuaBytecodeStructuredResolvedVariable.global(name: name);
    }

    return LuaBytecodeStructuredResolvedVariable.global(name: name);
  }

  LuaBytecodeStructuredResolvedVariable? _resolveCurrentFunctionBinding(
    String name,
  ) {
    for (final scope in _scopes.reversed) {
      for (final local in scope.reversed) {
        if (local.hasStorage && local.name == name) {
          return LuaBytecodeStructuredResolvedVariable.local(
            name: name,
            register: local.register,
          );
        }
      }
      for (final local in scope.reversed) {
        if (!local.hasStorage && local.name == name) {
          return LuaBytecodeStructuredResolvedVariable.global(name: name);
        }
      }
    }
    return null;
  }

  LuaBytecodeStructuredStoreTarget _resolveStoreTarget(AstNode node) {
    final target = _unwrapExpression(node);
    switch (target) {
      case Identifier(name: final name):
        final resolved = _resolveVariable(name);
        return switch (resolved.kind) {
          LuaBytecodeStructuredResolvedVariableKind.local => (() {
            final local = _lookupLocal(name)!;
            if (_isImmutableLocalAttribute(local.attribute)) {
              throw UnsupportedError(
                ':${_startLine(target)}: attempt to assign to const variable '
                "'$name'",
              );
            }
            return LuaBytecodeStructuredStoreTarget.local(
              register: resolved.register!,
            );
          })(),
          LuaBytecodeStructuredResolvedVariableKind.upvalue => (() {
            final capturedLocal = _lookupCapturedLocalInAncestors(name);
            if (capturedLocal != null &&
                _isImmutableLocalAttribute(capturedLocal.attribute)) {
              throw UnsupportedError(
                ':${_startLine(target)}: attempt to assign to const variable '
                "'$name'",
              );
            }
            return LuaBytecodeStructuredStoreTarget.upvalue(
              upvalueIndex: resolved.upvalueIndex!,
            );
          })(),
          LuaBytecodeStructuredResolvedVariableKind.global =>
            LuaBytecodeStructuredStoreTarget.global(name: resolved.name!),
        };
      case TableFieldAccess(table: final table, fieldName: final fieldName):
        final tableRegister = _reserveTempBlock(1);
        _emitExpressionToRegister(table, tableRegister);
        return LuaBytecodeStructuredStoreTarget.field(
          tableRegister: tableRegister,
          fieldName: fieldName.name,
          tempWidth: 1,
        );
      case TableIndexAccess(table: final table, index: final index):
        final immediateIndex = _immediateIndex(index);
        if (immediateIndex != null) {
          final tableRegister = _reserveTempBlock(1);
          _emitExpressionToRegister(table, tableRegister);
          return LuaBytecodeStructuredStoreTarget.immediateIndex(
            tableRegister: tableRegister,
            index: immediateIndex,
            tempWidth: 1,
          );
        }
        final tempBase = _reserveTempBlock(2);
        _emitExpressionToRegister(table, tempBase);
        _emitExpressionToRegister(index, tempBase + 1);
        return LuaBytecodeStructuredStoreTarget.computedIndex(
          tableRegister: tempBase,
          keyRegister: tempBase + 1,
          tempWidth: 2,
        );
      case TableAccessExpr(table: final table, index: final index):
        if (_unwrapExpression(index) case Identifier(name: final name)) {
          final tableRegister = _reserveTempBlock(1);
          _emitExpressionToRegister(table, tableRegister);
          return LuaBytecodeStructuredStoreTarget.field(
            tableRegister: tableRegister,
            fieldName: name,
            tempWidth: 1,
          );
        }
        return _resolveStoreTarget(TableIndexAccess(table, index));
      default:
        throw UnsupportedError(
          'lua_bytecode emitter does not support ${target.runtimeType} assignment targets',
        );
    }
  }

  void _storeRegisterToTarget(
    int sourceRegister,
    LuaBytecodeStructuredStoreTarget target,
  ) {
    switch (target.kind) {
      case LuaBytecodeStructuredStoreTargetKind.local:
        if (target.register != sourceRegister) {
          _prototype.emitMove(target: target.register!, source: sourceRegister);
        }
      case LuaBytecodeStructuredStoreTargetKind.upvalue:
        _prototype.emitSetUpvalue(
          source: sourceRegister,
          upvalue: target.upvalueIndex!,
        );
      case LuaBytecodeStructuredStoreTargetKind.global:
        _emitGlobalStore(target.name!, sourceRegister);
      case LuaBytecodeStructuredStoreTargetKind.field:
        _emitFieldStore(
          tableRegister: target.tableRegister!,
          fieldName: target.name!,
          sourceRegister: sourceRegister,
        );
      case LuaBytecodeStructuredStoreTargetKind.immediateIndex:
        _prototype.emitSetI(
          table: target.tableRegister!,
          index: target.index!,
          source: sourceRegister,
        );
      case LuaBytecodeStructuredStoreTargetKind.keyedIndex:
        _prototype.emitSetTable(
          table: target.tableRegister!,
          key: target.keyRegister!,
          source: sourceRegister,
        );
    }
  }

  void _releaseStoreTargetTemps(LuaBytecodeStructuredStoreTarget target) {
    final width = target.tempWidth;
    if (width == null || width == 0) {
      return;
    }
    _releaseTempBlock(target.tableRegister!, width);
  }

  LuaBytecodeStructuredCapture? _provideCapture(String name) {
    final local = _lookupLocal(name);
    if (local != null) {
      _capturedLocals.add(local);
      return LuaBytecodeStructuredCapture(index: local.register, inStack: true);
    }

    final existing = _upvaluesByName[name];
    if (existing != null) {
      return LuaBytecodeStructuredCapture(
        index: existing.index,
        inStack: false,
      );
    }

    if (_parent == null) {
      if (name == '_ENV') {
        return const LuaBytecodeStructuredCapture(index: 0, inStack: false);
      }
      return null;
    }

    final parentCapture = _parent._provideCapture(name);
    if (parentCapture == null) {
      return null;
    }

    final index = _prototype.upvalues.length;
    _prototype.addUpvalue(
      LuaBytecodeUpvalueDescriptor(
        inStack: parentCapture.inStack,
        index: parentCapture.index,
        kind: name == '_ENV'
            ? LuaBytecodeUpvalueKind.globalRegister
            : LuaBytecodeUpvalueKind.localRegister,
        name: name,
      ),
    );
    _upvaluesByName[name] = LuaBytecodeStructuredUpvalue(
      name: name,
      index: index,
    );
    return LuaBytecodeStructuredCapture(index: index, inStack: false);
  }

  int get _environmentUpvalueIndex => _provideCapture('_ENV')!.index;

  bool get _prototypeHasVarargs =>
      (_prototype.flags & LuaBytecodePrototypeFlags.hasHiddenVarargs) != 0;

  void _ensureVarargAvailable() {
    if (_isTopLevel || _prototypeHasVarargs) {
      return;
    }
    throw UnsupportedError(
      'lua_bytecode emitter cannot use vararg expressions outside a '
      'vararg function',
    );
  }

  LuaBytecodeStructuredLocal? _lookupLocal(String name) {
    final candidates = _localsByName[name];
    if (candidates == null || candidates.isEmpty) {
      return null;
    }
    return candidates.last;
  }

  LuaBytecodeStructuredLocal? _lookupCapturedLocalInAncestors(String name) {
    if (_parent == null) {
      return null;
    }
    final local = _parent._lookupLocal(name);
    return local ?? _parent._lookupCapturedLocalInAncestors(name);
  }

  bool _isImmutableLocalAttribute(String attribute) =>
      attribute == 'const' || attribute == 'close';

  LuaBytecodeStructuredLocal _prepareLocal(
    String name, {
    required int statementIndex,
    required String attribute,
  }) {
    final register = _allocateRegisters(1);
    return LuaBytecodeStructuredLocal(
      name: name,
      register: register,
      startPc: _prototype.currentPc + 1,
      statementIndex: statementIndex,
      attribute: attribute,
      hasStorage: true,
      sequence: -1,
    );
  }

  void _activatePreparedLocal(
    LuaBytecodeStructuredLocal local, {
    required int startPc,
  }) {
    _bindAllocatedRegister(
      local.name,
      register: local.register,
      statementIndex: local.statementIndex,
      attribute: local.attribute,
      startPc: startPc,
    );
  }

  void _declareParameter(String name, {required int register}) {
    _bindAllocatedRegister(
      name,
      register: register,
      statementIndex: -1,
      attribute: '',
      startPc: 1,
    );
  }

  void _bindAllocatedRegister(
    String name, {
    required int register,
    required int statementIndex,
    required String attribute,
    required int startPc,
  }) {
    final local = LuaBytecodeStructuredLocal(
      name: name,
      register: register,
      startPc: startPc,
      statementIndex: statementIndex,
      attribute: attribute,
      hasStorage: true,
      sequence: _nextLocalSequence++,
    );
    _scopes.last.add(local);
    (_localsByName[name] ??= <LuaBytecodeStructuredLocal>[]).add(local);
    if (_isTopLevel && statementIndex >= 0) {
      _factLocals.add(
        LuaBytecodeLocalFact(
          name: name,
          register: register,
          statementIndex: statementIndex,
          attribute: attribute,
        ),
      );
    }
  }

  void _bindSyntheticLocal(
    String name, {
    required int register,
    required int startPc,
    String attribute = '',
  }) {
    _bindAllocatedRegister(
      name,
      register: register,
      statementIndex: -1,
      attribute: attribute,
      startPc: startPc,
    );
  }

  void _bindScopeBarrier(String name, {required int startPc}) {
    _scopes.last.add(
      LuaBytecodeStructuredLocal(
        name: name,
        register: -1,
        startPc: startPc,
        statementIndex: -1,
        attribute: '',
        hasStorage: false,
        sequence: _nextLocalSequence++,
      ),
    );
  }

  int _allocateRegisters(int count) {
    final base = _nextRegister;
    _nextRegister += count;
    _nextTemp = math.max(_nextTemp, _nextRegister);
    _prototype.ensureStack(_nextRegister);
    return base;
  }

  int _reserveTempBlock(int count) {
    _nextTemp = math.max(_nextTemp, _nextRegister);
    final base = _nextTemp;
    _nextTemp += count;
    _prototype.ensureStack(_nextTemp);
    return base;
  }

  void _releaseTempBlock(int base, int count) {
    final expectedTop = base + count;
    if (_nextTemp != expectedTop) {
      throw StateError(
        'lua_bytecode emitter temp release order mismatch: '
        'expected $expectedTop, found $_nextTemp',
      );
    }
    _nextTemp = base;
  }

  void _enterScope() {
    _scopes.add(<LuaBytecodeStructuredLocal>[]);
    _scopesInsideToBeClosed.add(_isInsideToBeClosedScope);
    _labelScopes.add(<LuaBytecodeStructuredLabel>[]);
    _scopeIds.add(_nextScopeId++);
  }

  void _exitScope({required int endPc, bool emitCloseInstruction = true}) {
    final locals = _scopes.last;
    final scopePath = List<int>.from(_scopeIds);
    final scopeLocals = Set<LuaBytecodeStructuredLocal>.from(locals);
    final scopeCloseFrom = _minimumCloseRegisterForLocals(locals);
    final emittedCloseFrom = emitCloseInstruction ? scopeCloseFrom : null;
    if (emittedCloseFrom != null) {
      _prototype.emitClose(fromRegister: emittedCloseFrom);
      endPc += 1;
    }

    for (final pending in _pendingGotos) {
      if (pending.scopePath.length != scopePath.length) {
        continue;
      }
      var matchesScope = true;
      for (var index = 0; index < scopePath.length; index++) {
        if (pending.scopePath[index] != scopePath[index]) {
          matchesScope = false;
          break;
        }
      }
      if (!matchesScope) {
        continue;
      }
      if (scopeCloseFrom != null) {
        pending.closeFrom = pending.closeFrom == null
            ? scopeCloseFrom
            : math.min(pending.closeFrom!, scopeCloseFrom);
      }
      pending.scopePath = List<int>.from(scopePath)..removeLast();
      pending.scopeDepth -= 1;
      pending.visibleLocals = pending.visibleLocals.difference(scopeLocals);
    }

    final labels = _labelScopes.removeLast();
    for (final label in labels.reversed) {
      final bindings = _labelsByName[label.name]!;
      bindings.removeLast();
      if (bindings.isEmpty) {
        _labelsByName.remove(label.name);
      }
    }

    _scopeIds.removeLast();
    _scopesInsideToBeClosed.removeLast();
    final leavingLocals = _scopes.removeLast();
    for (final local in leavingLocals) {
      if (!local.hasStorage) {
        continue;
      }
      _prototype.addLocalVariable(
        name: local.name,
        startPc: local.startPc,
        endPc: endPc,
        register: local.register,
      );
    }
    for (final local in leavingLocals.reversed) {
      if (!local.hasStorage) {
        continue;
      }
      final bindings = _localsByName[local.name]!;
      bindings.removeLast();
      if (bindings.isEmpty) {
        _localsByName.remove(local.name);
      }
    }
    _nextRegister = _activeRegisterTop();
    _nextTemp = _nextRegister;
  }

  Set<LuaBytecodeStructuredLocal> _visibleLocals() {
    return <LuaBytecodeStructuredLocal>{for (final scope in _scopes) ...scope};
  }

  bool get _isInsideToBeClosedScope =>
      _scopesInsideToBeClosed.isNotEmpty && _scopesInsideToBeClosed.last;

  bool get _hasVisibleCloseOrCapturedLocals =>
      _minimumCloseRegisterForLocals(_visibleLocals()) != null;

  void _markCurrentScopeInsideToBeClosed() {
    if (_scopesInsideToBeClosed.isEmpty || _scopesInsideToBeClosed.last) {
      return;
    }
    _scopesInsideToBeClosed[_scopesInsideToBeClosed.length - 1] = true;
  }

  int _activeRegisterTop() {
    var top = _prototype.parameterCount;
    for (final scope in _scopes) {
      for (final local in scope) {
        if (!local.hasStorage) {
          continue;
        }
        top = math.max(top, local.register + 1);
      }
    }
    return top;
  }

  void _resolvePendingGotos(String name) {
    final labels = _labelsByName[name];
    if (labels == null || labels.isEmpty) {
      return;
    }
    final label = labels.last;
    for (var index = 0; index < _pendingGotos.length;) {
      final pending = _pendingGotos[index];
      if (pending.label != name) {
        index += 1;
        continue;
      }
      final resolution = _resolveGotoToLabelResult(pending, label);
      switch (resolution) {
        case LuaBytecodeGotoResolution.noMatch:
          index += 1;
          continue;
        case LuaBytecodeGotoResolution.jumpsIntoScope:
          final missing = label.visibleLocals
              .difference(pending.visibleLocals)
              .reduce(
                (best, local) => local.sequence < best.sequence ? local : best,
              );
          throw UnsupportedError(
            "<goto ${pending.label}> at line ${pending.line} jumps into the "
            "scope of '${missing.name}'",
          );
        case LuaBytecodeGotoResolution.match:
          break;
      }
      _patchResolvedGoto(pending, label);
      _pendingGotos.removeAt(index);
    }
  }

  void _patchResolvedGoto(
    LuaBytecodeStructuredPendingGoto pending,
    LuaBytecodeStructuredLabel label,
  ) {
    final visibilityCloseFrom = _minimumCloseRegisterForVisibilityExit(
      pending.visibleLocals,
      label.visibleLocals,
    );
    final closeFrom = switch ((pending.closeFrom, visibilityCloseFrom)) {
      (final int pendingClose, final int visibleClose) => math.min(
        pendingClose,
        visibleClose,
      ),
      (final int pendingClose, null) => pendingClose,
      (null, final int visibleClose) => visibleClose,
      _ => null,
    };
    if (closeFrom == null) {
      _prototype.patchJumpTarget(
        instructionPc: pending.jumpPc,
        targetPc: label.targetPc,
      );
      return;
    }
    _prototype.overwriteClose(
      instructionPc: pending.jumpPc,
      fromRegister: closeFrom,
    );
    _prototype.overwriteJump(
      instructionPc: pending.closePc,
      targetPc: label.targetPc,
    );
  }

  LuaBytecodeGotoResolution _resolveGotoToLabelResult(
    LuaBytecodeStructuredPendingGoto pending,
    LuaBytecodeStructuredLabel label,
  ) {
    if (label.scopeDepth > pending.scopeDepth) {
      return LuaBytecodeGotoResolution.noMatch;
    }
    if (label.scopePath.length > pending.scopePath.length) {
      return LuaBytecodeGotoResolution.noMatch;
    }
    for (var index = 0; index < label.scopePath.length; index++) {
      if (label.scopePath[index] != pending.scopePath[index]) {
        return LuaBytecodeGotoResolution.noMatch;
      }
    }
    for (final local in label.visibleLocals) {
      if (!pending.visibleLocals.contains(local)) {
        return LuaBytecodeGotoResolution.jumpsIntoScope;
      }
    }
    return LuaBytecodeGotoResolution.match;
  }

  void _ensureResolvedGotos() {
    if (_pendingGotos.isEmpty) {
      return;
    }
    final pending = _pendingGotos.first;
    throw UnsupportedError(
      "no visible label '${pending.label}' for <goto> at line ${pending.line}",
    );
  }

  int _startLine(AstNode node) {
    final span = node.getSpan();
    return span != null ? span.start.line + 1 : 0;
  }

  int? _multilineBinaryOperatorLine(BinaryExpression expression) {
    final leftSpan = expression.left.getSpan();
    final rightSpan = expression.right.getSpan();
    final operatorLine = expression.operatorLine;
    if (operatorLine == null) {
      return null;
    }
    final leftLine = leftSpan?.start.line;
    final rightLine = rightSpan?.start.line;
    if (leftLine == operatorLine && rightLine == operatorLine) {
      return null;
    }
    return operatorLine + 1;
  }

  int? _multilineBinaryRightLine(BinaryExpression expression) {
    if (_multilineBinaryOperatorLine(expression) == null) {
      return null;
    }
    return _startLine(expression.right);
  }

  int? _multilineCallLine(Call call) => switch (call) {
    FunctionCall(name: final name, args: final args) =>
      _multilineCallCalleeLine(call, name, args),
    MethodCall(prefix: final prefix, args: final args) =>
      _multilineCallCalleeLine(call, prefix, args),
    _ => null,
  };

  int? _multilineCallCalleeLine(Call call, AstNode callee, List<AstNode> args) {
    final calleeLine = _startLine(callee);
    if (calleeLine <= 0) {
      return null;
    }
    final openingParenLine = _multilineCallOpeningParenLine(call, callee, args);
    if (openingParenLine != null && openingParenLine > calleeLine) {
      return openingParenLine;
    }
    if (args.isNotEmpty && _startLine(args.first) > calleeLine) {
      return calleeLine;
    }
    return null;
  }

  int? _multilineCallOpeningParenLine(
    Call call,
    AstNode callee,
    List<AstNode> args,
  ) {
    final callSpan = call.getSpan();
    final calleeSpan = callee.getSpan();
    if (callSpan is! FileSpan || calleeSpan == null) {
      return null;
    }
    final searchStart = calleeSpan.end.offset;
    final firstArgSpan = args.firstOrNull?.getSpan();
    final searchEnd =
        firstArgSpan != null && firstArgSpan.start.offset > searchStart
        ? firstArgSpan.start.offset
        : callSpan.end.offset;
    if (searchEnd <= searchStart) {
      return null;
    }
    final between = callSpan.file.getText(searchStart, searchEnd);
    final parenIndex = between.indexOf('(');
    if (parenIndex < 0) {
      return null;
    }
    return calleeSpan.end.line +
        1 +
        '\n'.allMatches(between.substring(0, parenIndex)).length;
  }

  int _endLine(AstNode node) {
    final span = node.getSpan();
    if (span == null) {
      return 0;
    }
    final end = span.end;
    final endLine = end.line;
    final start = span.start;
    if (endLine <= start.line) return endLine + 1;
    if (end.column == 0) return endLine;

    // A statement span may include indentation on the following line.
    final units = span is FileSpan ? span.file.codeUnits : span.text.codeUnits;
    final first = span is FileSpan ? start.offset : 0;
    var index = span is FileSpan ? end.offset : units.length;
    while (index > first) {
      final unit = units[--index];
      if (unit == 0x0a) return endLine;
      if (unit != 0x20 && unit != 0x09) break;
    }
    return endLine + 1;
  }

  int _definitionEndLine(AstNode node) {
    final span = node.getSpan();
    return span != null ? span.end.line + 1 : 0;
  }

  int? _minimumCloseRegisterForLocals(
    Iterable<LuaBytecodeStructuredLocal> locals,
  ) {
    int? closeFrom;
    for (final local in locals) {
      if (!local.hasStorage) {
        continue;
      }
      if (local.attribute != 'close' && !_capturedLocals.contains(local)) {
        continue;
      }
      closeFrom = closeFrom == null
          ? local.register
          : math.min(closeFrom, local.register);
    }
    return closeFrom;
  }

  int? _minimumCloseRegisterForVisibilityExit(
    Set<LuaBytecodeStructuredLocal> from,
    Set<LuaBytecodeStructuredLocal> to,
  ) {
    int? closeFrom;
    for (final local in from) {
      if (to.contains(local)) {
        continue;
      }
      if (!local.hasStorage) {
        continue;
      }
      if (local.attribute != 'close' && !_capturedLocals.contains(local)) {
        continue;
      }
      closeFrom = closeFrom == null
          ? local.register
          : math.min(closeFrom, local.register);
    }
    return closeFrom;
  }
}

final class LuaBytecodeStructuredLocal {
  const LuaBytecodeStructuredLocal({
    required this.name,
    required this.register,
    required this.startPc,
    required this.statementIndex,
    required this.attribute,
    required this.hasStorage,
    required this.sequence,
  });

  final String name;
  final int register;
  final int startPc;
  final int statementIndex;
  final String attribute;
  final bool hasStorage;
  final int sequence;
}

final class LuaBytecodeStructuredUpvalue {
  const LuaBytecodeStructuredUpvalue({required this.name, required this.index});

  final String name;
  final int index;
}

final class LuaBytecodeStructuredCapture {
  const LuaBytecodeStructuredCapture({
    required this.index,
    required this.inStack,
  });

  final int index;
  final bool inStack;
}

final class LuaBytecodeStructuredLabel {
  const LuaBytecodeStructuredLabel({
    required this.name,
    required this.targetPc,
    required this.scopeDepth,
    required this.scopePath,
    required this.loopDepth,
    required this.visibleLocals,
  });

  final String name;
  final int targetPc;
  final int scopeDepth;
  final List<int> scopePath;
  final int loopDepth;
  final Set<LuaBytecodeStructuredLocal> visibleLocals;
}

final class LuaBytecodeStructuredPendingGoto {
  LuaBytecodeStructuredPendingGoto({
    required this.label,
    required this.jumpPc,
    required this.closePc,
    required this.line,
    required this.scopeDepth,
    required this.scopePath,
    required this.loopDepth,
    required this.visibleLocals,
    required this.closeFrom,
  });

  final String label;
  final int jumpPc;
  final int closePc;
  final int line;
  int scopeDepth;
  List<int> scopePath;
  final int loopDepth;
  Set<LuaBytecodeStructuredLocal> visibleLocals;
  int? closeFrom;
}

enum LuaBytecodeGotoResolution { noMatch, jumpsIntoScope, match }

enum LuaBytecodeStructuredResolvedVariableKind { local, upvalue, global }

final class LuaBytecodeStructuredResolvedVariable {
  const LuaBytecodeStructuredResolvedVariable.local({
    required String name,
    required int register,
  }) : this._(
         kind: LuaBytecodeStructuredResolvedVariableKind.local,
         name: name,
         register: register,
       );

  const LuaBytecodeStructuredResolvedVariable.upvalue({
    required String name,
    required int upvalueIndex,
  }) : this._(
         kind: LuaBytecodeStructuredResolvedVariableKind.upvalue,
         name: name,
         upvalueIndex: upvalueIndex,
       );

  const LuaBytecodeStructuredResolvedVariable.global({required String name})
    : this._(
        kind: LuaBytecodeStructuredResolvedVariableKind.global,
        name: name,
      );

  const LuaBytecodeStructuredResolvedVariable._({
    required this.kind,
    this.name,
    this.register,
    this.upvalueIndex,
  });

  final LuaBytecodeStructuredResolvedVariableKind kind;
  final String? name;
  final int? register;
  final int? upvalueIndex;
}

enum LuaBytecodeStructuredStoreTargetKind {
  local,
  upvalue,
  global,
  field,
  immediateIndex,
  keyedIndex,
}

final class LuaBytecodeStructuredStoreTarget {
  const LuaBytecodeStructuredStoreTarget.local({required int register})
    : this._(
        kind: LuaBytecodeStructuredStoreTargetKind.local,
        register: register,
      );

  const LuaBytecodeStructuredStoreTarget.upvalue({required int upvalueIndex})
    : this._(
        kind: LuaBytecodeStructuredStoreTargetKind.upvalue,
        upvalueIndex: upvalueIndex,
      );

  const LuaBytecodeStructuredStoreTarget.global({required String name})
    : this._(kind: LuaBytecodeStructuredStoreTargetKind.global, name: name);

  const LuaBytecodeStructuredStoreTarget.field({
    required int tableRegister,
    required String fieldName,
    required int tempWidth,
  }) : this._(
         kind: LuaBytecodeStructuredStoreTargetKind.field,
         tableRegister: tableRegister,
         name: fieldName,
         tempWidth: tempWidth,
       );

  const LuaBytecodeStructuredStoreTarget.immediateIndex({
    required int tableRegister,
    required int index,
    required int tempWidth,
  }) : this._(
         kind: LuaBytecodeStructuredStoreTargetKind.immediateIndex,
         tableRegister: tableRegister,
         index: index,
         tempWidth: tempWidth,
       );

  const LuaBytecodeStructuredStoreTarget.computedIndex({
    required int tableRegister,
    required int keyRegister,
    required int tempWidth,
  }) : this._(
         kind: LuaBytecodeStructuredStoreTargetKind.keyedIndex,
         tableRegister: tableRegister,
         keyRegister: keyRegister,
         tempWidth: tempWidth,
       );

  const LuaBytecodeStructuredStoreTarget._({
    required this.kind,
    this.register,
    this.upvalueIndex,
    this.name,
    this.tableRegister,
    this.keyRegister,
    this.index,
    this.tempWidth,
  });

  final LuaBytecodeStructuredStoreTargetKind kind;
  final int? register;
  final int? upvalueIndex;
  final String? name;
  final int? tableRegister;
  final int? keyRegister;
  final int? index;
  final int? tempWidth;
}

AstNode _unwrapExpression(AstNode node) => switch (node) {
  GroupedExpression(expr: final expr) => _unwrapExpression(expr),
  _ => node,
};

bool _isCallExpression(AstNode node) => _unwrapExpression(node) is Call;

bool _isOpenResultExpression(AstNode node) {
  if (node is GroupedExpression) {
    return false;
  }
  return switch (_unwrapExpression(node)) {
    Call() || VarArg() => true,
    _ => false,
  };
}

bool _hasTrailingOpenExpression(List<AstNode> args) =>
    args.isNotEmpty && _isOpenResultExpression(args.last);

int _openResultRegisterWidth(AstNode node) => switch (_unwrapExpression(node)) {
  FunctionCall(args: final args) when _hasTrailingOpenExpression(args) =>
    args.length + _openResultRegisterWidth(args.last),
  FunctionCall(args: final args) => args.length + 1,
  MethodCall(args: final args) when _hasTrailingOpenExpression(args) =>
    args.length + 1 + _openResultRegisterWidth(args.last),
  MethodCall(args: final args) => args.length + 2,
  VarArg() => 1,
  final expr => throw UnsupportedError(
    'lua_bytecode emitter does not support open-result '
    '${expr.runtimeType} expressions',
  ),
};

bool _isComparisonOperator(String op) => switch (op) {
  '==' || '~=' || '<' || '<=' || '>' || '>=' => true,
  _ => false,
};

String _binaryOpcodeFor(String op) => switch (op) {
  '+' => 'ADD',
  '-' => 'SUB',
  '*' => 'MUL',
  '%' => 'MOD',
  '^' => 'POW',
  '/' => 'DIV',
  '//' => 'IDIV',
  '&' => 'BAND',
  '|' => 'BOR',
  '~' => 'BXOR',
  '<<' => 'SHL',
  '>>' => 'SHR',
  _ => throw UnsupportedError(
    'lua_bytecode emitter does not support binary operator $op',
  ),
};

int _binaryMetamethodEventFor(String op) => switch (op) {
  '+' => 6,
  '-' => 7,
  '*' => 8,
  '%' => 9,
  '^' => 10,
  '/' => 11,
  '//' => 12,
  '&' => 13,
  '|' => 14,
  '~' => 15,
  '<<' => 16,
  '>>' => 17,
  _ => throw UnsupportedError(
    'lua_bytecode emitter does not support binary operator $op',
  ),
};

(bool, String, bool) _comparisonPlanFor(String op) => switch (op) {
  '==' => (false, 'EQ', true),
  '~=' => (false, 'EQ', false),
  '<' => (false, 'LT', true),
  '<=' => (false, 'LE', true),
  '>' => (true, 'LT', true),
  '>=' => (true, 'LE', true),
  _ => throw UnsupportedError(
    'lua_bytecode emitter does not support comparison operator $op',
  ),
};

bool _isOrderingComparisonOperator(String op) =>
    op == '<' || op == '<=' || op == '>' || op == '>=';

int? _immediateIndex(AstNode node) {
  final expr = _unwrapExpression(node);
  final value = switch (expr) {
    NumberLiteral(value: final int value) => value,
    NumberLiteral(value: final BigInt value)
        when value >= BigInt.zero &&
            value <= BigInt.from(LuaBytecodeInstructionLayout.maxArgC) =>
      value.toInt(),
    _ => null,
  };
  if (value == null || value < 0) {
    return null;
  }
  if (!LuaBytecodeInstructionLayout.fitsUnsignedArgC(value)) {
    return null;
  }
  return value;
}

bool _fitsShortStringOperand(int constantIndex) {
  return LuaBytecodeInstructionLayout.fitsUnsignedArgC(constantIndex);
}

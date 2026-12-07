@Tags(['ir'])
library;

import 'package:lualike/lualike.dart';
import 'package:lualike/src/lua_bytecode/chunk.dart';
import 'package:lualike/src/lua_bytecode/opcode.dart';
import 'package:lualike/src/lua_bytecode/parser.dart';
import 'package:test/test.dart';

const _rootEnv = <LualikeIrUpvalueDescriptor>[
  LualikeIrUpvalueDescriptor(inStack: 1, index: 0),
];

LualikeIrPrototype _prototype({
  required List<LualikeIrInstruction> instructions,
  int registerCount = 1,
  List<LualikeIrConstant> constants = const <LualikeIrConstant>[],
}) {
  return LualikeIrPrototype(
    registerCount: registerCount,
    paramCount: 0,
    isVararg: false,
    upvalueDescriptors: _rootEnv,
    instructions: instructions,
    constants: constants,
    prototypes: const <LualikeIrPrototype>[],
    lineDefined: 0,
    lastLineDefined: 0,
    debugInfo: const LualikeIrDebugInfo(
      lineInfo: <int>[],
      upvalueNames: <String>['_ENV'],
      absoluteSourcePath: '=(lowering-audit)',
    ),
    registerConstFlags: List<bool>.filled(registerCount, false),
    constSealPoints: const <int, List<int>>{},
  );
}

LuaBytecodePrototype _lower(LualikeIrPrototype prototype) {
  return lowerIrChunkToLuaBytecodeChunk(
    LualikeIrChunk(
      flags: const LualikeIrChunkFlags(),
      mainPrototype: prototype,
    ),
  ).mainPrototype;
}

void main() {
  group('IR bytecode lowering contract', () {
    test('conditional returns retain a valid fallthrough target', () {
      for (final body in [
        'if n > 0 then return n, f(n-1) end',
        'if n > 0 then return n else return -n end',
        'while n > 0 do return n end',
      ]) {
        final artifact = CompilePipeline(
          config: CompilePipelineConfig.luaBytecodeOptimized(),
        ).compileSource('local function f(n) $body end; return f(0)');
        final child = const LuaBytecodeParser()
            .parse(artifact.serializedBytes)
            .mainPrototype
            .prototypes
            .single;
        for (var pc = 0; pc < child.code.length; pc++) {
          final word = child.code[pc];
          if (word.opcode == Opcode.jmp) {
            expect(
              pc + 1 + word.sJ,
              inInclusiveRange(0, child.code.length - 1),
              reason: body,
            );
          }
        }
      }
    });

    test('fixed-arity short returns carry canonical result counts', () {
      final artifact = CompilePipeline(
        config: CompilePipelineConfig.luaBytecodeOptimized(),
      ).compileSource('return function(a,b) return a+b end');
      final child = const LuaBytecodeParser()
          .parse(artifact.serializedBytes)
          .mainPrototype
          .prototypes
          .single;
      final returned = child.code.singleWhere(
        (w) => w.opcode == Opcode.return1,
      );
      expect(returned.b, 2);
      expect(returned.c, 0);
    });

    test('returns close stack captures in non-vararg parent functions', () {
      final artifact = CompilePipeline(
        config: CompilePipelineConfig.luaBytecodeOptimized(),
      ).compileSource('return function(x) return function() return x end end');
      final parent = const LuaBytecodeParser()
          .parse(artifact.serializedBytes)
          .mainPrototype
          .prototypes
          .single;
      final returned = parent.code.singleWhere(
        (w) => w.opcode == Opcode.return_,
      );
      expect(returned.kFlag, isTrue);
      expect(returned.b, 2);
      expect(returned.c, 0);
    });

    test('NEWTABLE always emits the Lua 5.5 extra word, including zero', () {
      for (final source in ['local t = {}; return t', 'return {1, 2, 3}']) {
        final artifact = CompilePipeline(
          config: CompilePipelineConfig.luaBytecodeOptimized(),
        ).compileSource(source);
        final code = const LuaBytecodeParser()
            .parse(artifact.serializedBytes)
            .mainPrototype
            .code;
        final pc = code.indexWhere((word) => word.opcode == Opcode.newTable);
        expect(pc, greaterThanOrEqualTo(0));
        expect(code[pc].kFlag, isFalse);
        expect(code[pc + 1].opcode, Opcode.extraArg);
        expect(code[pc + 1].ax, 0);
      }
    });

    test('main chunks use Lua 5.5 vararg and return frame markers', () {
      final artifact = CompilePipeline(
        config: CompilePipelineConfig.luaBytecodeOptimized(),
      ).compileSource('return 42');
      final main = const LuaBytecodeParser()
          .parse(artifact.serializedBytes)
          .mainPrototype;
      final prologue = main.code.singleWhere(
        (word) => word.opcode == Opcode.varArgPrep,
      );
      final returned = main.code.singleWhere(
        (word) => word.opcode == Opcode.return_,
      );

      expect(prologue.a, equals(0));
      expect(returned.a, equals(0));
      expect(returned.b, equals(2));
      expect(returned.c, equals(1));
    });

    test('vararg child prologues keep Lua 5.5 A field zero', () {
      final artifact = CompilePipeline(
        config: CompilePipelineConfig.luaBytecodeOptimized(),
      ).compileSource('return function(x, ...) return 42 end');
      final main = const LuaBytecodeParser()
          .parse(artifact.serializedBytes)
          .mainPrototype;
      final child = main.prototypes.single;
      final prologue = child.code.singleWhere(
        (word) => word.opcode == Opcode.varArgPrep,
      );
      final returned = child.code.singleWhere(
        (word) => word.opcode == Opcode.return_,
      );

      expect(child.parameterCount, equals(1));
      expect(prologue.a, equals(0));
      expect(returned.b, equals(2));
      expect(returned.c, equals(2));
    });

    test('named varargs use the fixed-parameter slot for GETVARG', () {
      final artifact =
          CompilePipeline(
            config: CompilePipelineConfig.luaBytecodeOptimized(),
          ).compileSource('''
return function(i, ...args) return args[i] end,
       function(...args) return function(i) return args[i] end end
''');
      final children = const LuaBytecodeParser()
          .parse(artifact.serializedBytes)
          .mainPrototype
          .prototypes;
      final lookup = children.first;
      expect(lookup.needsVarargTable, isFalse);
      expect(lookup.hasHiddenVarargs, isTrue);
      expect(lookup.code.singleWhere((w) => w.opcode == Opcode.getVarArg).b, 1);
      expect(children.last.needsVarargTable, isTrue);
    });

    test('vararg child open returns carry their hidden-frame count', () {
      final artifact = CompilePipeline(
        config: CompilePipelineConfig.luaBytecodeOptimized(),
      ).compileSource('return function(x, ...) return ... end');
      final main = const LuaBytecodeParser()
          .parse(artifact.serializedBytes)
          .mainPrototype;
      final child = main.prototypes.single;
      final returned = child.code.singleWhere(
        (word) => word.opcode == Opcode.return_,
      );

      expect(child.parameterCount, equals(1));
      expect(returned.b, equals(0));
      expect(returned.c, equals(2));
    });

    test('compiler records root _ENV before lowering', () {
      final ir = LualikeIrCompiler().compile(parse('return 1'));

      expect(ir.mainPrototype.upvalueDescriptors, hasLength(1));
      expect(ir.mainPrototype.upvalueDescriptors.single.inStack, equals(1));
      expect(ir.mainPrototype.upvalueDescriptors.single.index, equals(0));
      expect(ir.mainPrototype.debugInfo?.upvalueNames, equals(['_ENV']));
    });

    test('lowering rejects a main prototype without root _ENV', () {
      final prototype = LualikeIrPrototype(
        registerCount: 0,
        paramCount: 0,
        isVararg: false,
        upvalueDescriptors: const <LualikeIrUpvalueDescriptor>[],
        instructions: const <LualikeIrInstruction>[],
        constants: const <LualikeIrConstant>[],
        prototypes: const <LualikeIrPrototype>[],
        lineDefined: 0,
        lastLineDefined: 0,
        registerConstFlags: const <bool>[],
        constSealPoints: const <int, List<int>>{},
      );

      expect(
        () => _lower(prototype),
        throwsA(
          isA<StateError>().having(
            (error) => error.message,
            'message',
            contains('must declare _ENV'),
          ),
        ),
      );
    });

    test('lowering rejects malformed root _ENV metadata', () {
      final prototype = LualikeIrPrototype(
        registerCount: 0,
        paramCount: 0,
        isVararg: false,
        upvalueDescriptors: const <LualikeIrUpvalueDescriptor>[
          LualikeIrUpvalueDescriptor(inStack: 0, index: 1),
        ],
        instructions: const <LualikeIrInstruction>[],
        constants: const <LualikeIrConstant>[],
        prototypes: const <LualikeIrPrototype>[],
        lineDefined: 0,
        lastLineDefined: 0,
        debugInfo: const LualikeIrDebugInfo(
          lineInfo: <int>[],
          upvalueNames: <String>['not_env'],
          absoluteSourcePath: '=(malformed-env)',
        ),
        registerConstFlags: const <bool>[],
        constSealPoints: const <int, List<int>>{},
      );

      expect(
        () => _lower(prototype),
        throwsA(
          isA<StateError>().having(
            (error) => error.message,
            'message',
            contains('upvalue 0 must be _ENV'),
          ),
        ),
      );
    });

    test('reserves only scratch slots used by expansions', () {
      final direct = _lower(
        _prototype(
          registerCount: 3,
          instructions: const <LualikeIrInstruction>[
            ABCInstruction(opcode: LualikeIrOpcode.return0, a: 0, b: 0, c: 0),
          ],
        ),
      );
      final oneScratch = _lower(
        _prototype(
          registerCount: 3,
          instructions: const <LualikeIrInstruction>[
            ABCInstruction(opcode: LualikeIrOpcode.shlI, a: 0, b: 0, c: 3),
          ],
        ),
      );
      final twoScratch = _lower(
        _prototype(
          registerCount: 3,
          constants: List<LualikeIrConstant>.generate(
            257,
            (index) => IntegerConstant(index),
          ),
          instructions: const <LualikeIrInstruction>[
            ABCInstruction(
              opcode: LualikeIrOpcode.setTabUp,
              a: 0,
              b: 256,
              c: 0,
            ),
          ],
        ),
      );

      expect(direct.maxStackSize, equals(3));
      expect(oneScratch.maxStackSize, equals(4));
      expect(twoScratch.maxStackSize, equals(5));
    });

    test('lowers arithmetic fallback operands with Lua 5.5 layout', () {
      final lowered = _lower(
        _prototype(
          registerCount: 2,
          constants: const <LualikeIrConstant>[
            IntegerConstant(200),
            IntegerConstant(300),
            IntegerConstant(2),
          ],
          instructions: const <LualikeIrInstruction>[
            ABCInstruction(
              opcode: LualikeIrOpcode.addI,
              a: 1,
              b: 0,
              c: 2,
              k: true,
            ),
            ABCInstruction(
              opcode: LualikeIrOpcode.subI,
              a: 1,
              b: 0,
              c: 2,
              k: true,
            ),
            ABCInstruction(
              opcode: LualikeIrOpcode.addK,
              a: 1,
              b: 0,
              c: 0,
              k: true,
            ),
            ABCInstruction(
              opcode: LualikeIrOpcode.subK,
              a: 1,
              b: 0,
              c: 1,
              k: true,
            ),
            ABCInstruction(
              opcode: LualikeIrOpcode.divK,
              a: 1,
              b: 0,
              c: 2,
              k: true,
            ),
          ],
        ),
      );
      final code = lowered.code;
      var start = 0;

      void expectPair({
        required String opcode,
        required String companion,
        required int event,
        int? immediate,
        int? constantIndex,
      }) {
        final primaryIndex = code.indexWhere(
          (word) => word.opcode.luaName == opcode,
          start,
        );
        expect(primaryIndex, isNonNegative, reason: opcode);
        final primary = code[primaryIndex];
        final followup = code[primaryIndex + 1];
        expect(followup.opcode.luaName, equals(companion));
        expect(followup.a, equals(primary.b));
        expect(followup.c, equals(event));
        expect(followup.kFlag, isFalse);
        if (immediate != null) {
          expect(followup.signedB, equals(immediate));
        }
        if (constantIndex != null) {
          expect(followup.b, equals(constantIndex));
        }
        start = primaryIndex + 2;
      }

      expectPair(opcode: 'ADDI', companion: 'MMBINI', event: 6, immediate: 2);
      expectPair(opcode: 'ADDI', companion: 'MMBINI', event: 7, immediate: 2);
      expectPair(
        opcode: 'ADDK',
        companion: 'MMBINK',
        event: 6,
        constantIndex: 0,
      );
      expectPair(
        opcode: 'SUBK',
        companion: 'MMBINK',
        event: 7,
        constantIndex: 1,
      );
      expectPair(
        opcode: 'DIVK',
        companion: 'MMBINK',
        event: 11,
        constantIndex: 2,
      );
    });

    test('spilled high-index arithmetic constants use unflipped MMBIN', () {
      final lowered = _lower(
        _prototype(
          registerCount: 2,
          constants: List<LualikeIrConstant>.generate(
            257,
            (index) => IntegerConstant(index),
          ),
          instructions: const <LualikeIrInstruction>[
            ABCInstruction(
              opcode: LualikeIrOpcode.subK,
              a: 1,
              b: 0,
              c: 256,
              k: true,
            ),
          ],
        ),
      );
      final arithmeticIndex = lowered.code.indexWhere(
        (word) => word.opcode == Opcode.sub,
      );
      expect(arithmeticIndex, isNonNegative);
      final arithmetic = lowered.code[arithmeticIndex];
      final companion = lowered.code[arithmeticIndex + 1];

      expect(companion.opcode, Opcode.mmBin);
      expect(companion.a, equals(arithmetic.b));
      expect(companion.b, equals(arithmetic.c));
      expect(companion.c, equals(7));
      expect(companion.kFlag, isFalse);
    });

    test('high constant table writes preserve constant-value k bit', () {
      final constants = List<LualikeIrConstant>.generate(
        257,
        (index) => IntegerConstant(index),
      );
      final setField = _lower(
        _prototype(
          constants: constants,
          instructions: const <LualikeIrInstruction>[
            ABCInstruction(
              opcode: LualikeIrOpcode.setField,
              a: 0,
              b: 256,
              c: 0,
              k: true,
            ),
          ],
        ),
      );
      final setTabUp = _lower(
        _prototype(
          constants: constants,
          instructions: const <LualikeIrInstruction>[
            ABCInstruction(
              opcode: LualikeIrOpcode.setTabUp,
              a: 0,
              b: 256,
              c: 0,
              k: true,
            ),
          ],
        ),
      );

      expect(
        setField.code
            .singleWhere((word) => word.opcode == Opcode.setTable)
            .kFlag,
        isTrue,
      );
      expect(
        setTabUp.code
            .singleWhere((word) => word.opcode == Opcode.setTable)
            .kFlag,
        isTrue,
      );
    });

    test('high Kst value on SETFIELD k=true spills via LOADK', () {
      // C is a constant index when k=true; indices > 255 must not be stuffed
      // into the 8-bit C field (large table-literal regression).
      final constants = List<LualikeIrConstant>.generate(
        260,
        (index) => IntegerConstant(index),
      );
      final lowered = _lower(
        _prototype(
          constants: constants,
          instructions: const <LualikeIrInstruction>[
            ABCInstruction(
              opcode: LualikeIrOpcode.setField,
              a: 0,
              b: 1,
              c: 257,
              k: true,
            ),
          ],
        ),
      );

      expect(lowered.code.any((w) => w.opcode == Opcode.loadK), isTrue);
      final store = lowered.code.singleWhere(
        (w) => w.opcode == Opcode.setField || w.opcode == Opcode.setTable,
      );
      expect(store.kFlag, isFalse);
      expect(store.c, lessThanOrEqualTo(255));
    });

    test('left-shift immediate remains a semantic value', () {
      final lowered = _lower(
        _prototype(
          instructions: const <LualikeIrInstruction>[
            ABCInstruction(opcode: LualikeIrOpcode.shlI, a: 0, b: 0, c: 511),
          ],
        ),
      );

      expect(lowered.code.first.opcode, Opcode.loadI);
      expect(lowered.code.first.sBx, equals(511));
    });

    test('signed C boundary 128 lowers without a scratch register', () {
      final lowered = _lower(
        _prototype(
          registerCount: 2,
          instructions: const <LualikeIrInstruction>[
            ABCInstruction(opcode: LualikeIrOpcode.eqI, a: 0, b: 1, c: 128),
          ],
        ),
      );

      expect(lowered.maxStackSize, equals(2));
      expect(lowered.code.first.opcode, Opcode.eqI);
      expect(lowered.code.first.signedB, equals(128));
    });

    test('empty code safely ignores otherwise populated debug lines', () {
      final lowered = _lower(
        LualikeIrPrototype(
          registerCount: 0,
          paramCount: 0,
          isVararg: false,
          upvalueDescriptors: _rootEnv,
          instructions: const <LualikeIrInstruction>[],
          constants: const <LualikeIrConstant>[],
          prototypes: const <LualikeIrPrototype>[],
          lineDefined: 0,
          lastLineDefined: 0,
          debugInfo: const LualikeIrDebugInfo(
            lineInfo: <int>[1],
            upvalueNames: <String>['_ENV'],
            absoluteSourcePath: '=(empty-debug)',
          ),
          registerConstFlags: const <bool>[],
          constSealPoints: const <int, List<int>>{},
        ),
      );

      expect(lowered.code, isEmpty);
      expect(lowered.lineInfo, isEmpty);
      expect(lowered.absoluteLineInfo, isEmpty);
    });

    test('rejects jumps outside the finalized IR instruction stream', () {
      expect(
        () => _lower(
          _prototype(
            instructions: const <LualikeIrInstruction>[
              AsJInstruction(opcode: LualikeIrOpcode.jmp, sJ: 1),
            ],
          ),
        ),
        throwsA(
          isA<StateError>().having(
            (error) => error.message,
            'message',
            contains('invalid JMP target'),
          ),
        ),
      );
    });

    test('rejects malformed finalized table and concat shapes', () {
      final malformed = <LualikeIrInstruction>[
        const ABCInstruction(
          opcode: LualikeIrOpcode.newTable,
          a: 0,
          b: -1,
          c: 0,
        ),
        const ABCInstruction(opcode: LualikeIrOpcode.setList, a: 0, b: 0, c: 0),
        const ABCInstruction(opcode: LualikeIrOpcode.concat, a: 0, b: 2, c: 1),
      ];

      for (final instruction in malformed) {
        expect(
          () => _lower(_prototype(instructions: [instruction])),
          throwsA(isA<StateError>()),
          reason: '${instruction.opcode.name} must not be normalized',
        );
      }
    });
  });
}

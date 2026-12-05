import 'dart:io';
import 'dart:typed_data';

import 'package:lualike/lualike.dart';
import 'package:lualike_rt/lualike_rt.dart';
import 'package:test/test.dart';

void main() {
  test('executes register arithmetic emitted by the Dart compiler', () {
    final artifact = CompilePipeline(
      config: CompilePipelineConfig.luaBytecodeOptimized(),
    ).compileSource('local left = 40; local right = 2; return left + right');
    final session = NativeLuaSession();
    try {
      expect(
        session.executeBytecode(Uint8List.fromList(artifact.serializedBytes)),
        42,
      );
    } finally {
      session.close();
    }
  });

  test('executes Dart-emitted ADDK and Lua-sign modulo', () {
    final pipeline = CompilePipeline(
      config: CompilePipelineConfig.luaBytecodeOptimized(),
    );
    final sources = <String, num>{
      'local x = 40; return x + 200': 240,
      'local x = 40; return x + 2': 42,
      'local x = 40; return x - 2': 38,
      'local x = 40; return x - 200': -160,
      'local x = 40; return x / 2': 20,
      'local x = 5; local y = -3; return x % y': -1,
    };
    for (final item in sources.entries) {
      final artifact = pipeline.compileSource(item.key);
      final session = NativeLuaSession();
      try {
        expect(
          session.executeBytecode(Uint8List.fromList(artifact.serializedBytes)),
          item.value,
          reason: item.key,
        );
      } finally {
        session.close();
      }
    }
  });

  test('executes an upstream luac55 chunk', () async {
    final bytes = await File('test/fixtures/upstream_return_42.luac')
        .readAsBytes();
    final session = NativeLuaSession();
    try {
      expect(session.executeBytecode(Uint8List.fromList(bytes)), 42);
    } finally {
      session.close();
    }
  });

  test('executes upstream constant arithmetic and negative modulo', () async {
    for (final fixture in <String, num>{
      'upstream_add_k_240.luac': 240,
      'upstream_add_i_42.luac': 42,
      'upstream_sub_i_38.luac': 38,
      'upstream_mod_negative.luac': -1,
      'upstream_addi_flipped_42.luac': 42,
      'upstream_addk_flipped_240.luac': 240,
      'upstream_mulk_flipped_8000.luac': 8000,
    }.entries) {
      final bytes = await File('test/fixtures/${fixture.key}').readAsBytes();
      final session = NativeLuaSession();
      try {
        expect(
          session.executeBytecode(Uint8List.fromList(bytes)),
          fixture.value,
          reason: fixture.key,
        );
      } finally {
        session.close();
      }
    }
  });

  test(
    'accepts upstream source-line metadata above the chunk-size cap',
    () async {
      final bytes = await File('test/fixtures/upstream_high_line_nested.luac')
          .readAsBytes();
      final session = NativeLuaSession();
      try {
        expect(
          () => session.executeBytecode(Uint8List.fromList(bytes)),
          throwsA(
            isA<NativeLuaException>().having(
              (error) => error.message,
              'message',
              'UnsupportedOpcode',
            ),
          ),
        );
      } finally {
        session.close();
      }
    },
  );

  test('executes Dart-emitted Lua 5.5 register bytecode natively', () {
    final artifact = CompilePipeline(
      config: CompilePipelineConfig.luaBytecodeOptimized(),
    ).compileSource('return 40 + 2', chunkName: '=zig-native-test');
    final session = NativeLuaSession();
    try {
      expect(
        session.executeBytecode(Uint8List.fromList(artifact.serializedBytes)),
        42,
      );
    } finally {
      session.close();
    }
  });

  test('rejects malformed bytecode without source fallback', () {
    final session = NativeLuaSession();
    try {
      expect(
        () => session.executeBytecode(Uint8List.fromList([0x1b, 0x4c])),
        throwsA(isA<NativeLuaException>()),
      );
    } finally {
      session.close();
    }
  });

  test('rejects oversized bytecode before making the FFI input copy', () {
    final session = NativeLuaSession();
    try {
      expect(
        () => session.executeBytecode(Uint8List(16 * 1024 * 1024 + 1)),
        throwsA(
          isA<NativeLuaException>().having(
            (error) => error.message,
            'message',
            'ChunkLimitExceeded',
          ),
        ),
      );
    } finally {
      session.close();
    }
  });

  test(
    'rejects unimplemented opcodes rather than entering source execution',
    () {
      final artifact = CompilePipeline(
        config: CompilePipelineConfig.luaBytecodeOptimized(),
      ).compileSource('return print("not called")');
      final session = NativeLuaSession();
      try {
        expect(
          () => session.executeBytecode(
            Uint8List.fromList(artifact.serializedBytes),
          ),
          throwsA(
            isA<NativeLuaException>().having(
              (error) => error.message,
              'message',
              'UnsupportedOpcode',
            ),
          ),
        );
      } finally {
        session.close();
      }
    },
  );

  test(
    'rejects integer constants outside the ABI safe-integer range',
    () async {
      final session = NativeLuaSession();
      try {
        for (final source in <String>[
          'return 9007199254740992',
          'return 9223372036854775807',
        ]) {
          final artifact = CompilePipeline(
            config: CompilePipelineConfig.luaBytecodeOptimized(),
          ).compileSource(source);
          expect(
            () => session.executeBytecode(
              Uint8List.fromList(artifact.serializedBytes),
            ),
            throwsA(
              isA<NativeLuaException>().having(
                (error) => error.message,
                'message',
                'UnsupportedIntegerPrecision',
              ),
            ),
            reason: source,
          );
        }
        final upstreamInteger = await File(
          'test/fixtures/upstream_integer_max.luac',
        ).readAsBytes();
        expect(
          () => session.executeBytecode(Uint8List.fromList(upstreamInteger)),
          throwsA(
            isA<NativeLuaException>().having(
              (error) => error.message,
              'message',
              'UnsupportedIntegerPrecision',
            ),
          ),
        );
      } finally {
        session.close();
      }
    },
  );
}

import 'dart:typed_data';

import 'package:lualike/src/lua_string.dart';
import 'package:lualike/src/lua_error.dart';
import 'package:lualike/src/runtime/lua_runtime.dart';
import 'package:lualike/src/runtime/lua_slot.dart';
import 'package:lualike/src/value.dart';

List<int>? compiledArtifactSourceBytes(Value source) {
  return switch (rawLuaSlot(source)) {
    final LuaString luaString => luaString.bytes,
    final String text => text.codeUnits,
    final List<int> bytes => bytes,
    _ => null,
  };
}

Future<({LuaChunkLoadRequest request, LuaChunkLoadResult? failure})>
normalizeChunkLoadRequest(
  LuaRuntime runtime,
  LuaChunkLoadRequest request,
) async {
  final source = request.source;
  final raw = rawLuaSlot(source);
  if (raw is String || raw is LuaString || raw is List<int>) {
    return (request: request, failure: null);
  }
  if (!source.isCallable()) {
    return (request: request, failure: null);
  }

  final materialized = await _materializeReaderSource(
    runtime,
    source,
    request.mode,
  );
  if (materialized.errorMessage case final errorMessage?) {
    return (
      request: request,
      failure: LuaChunkLoadResult.failure(errorMessage),
    );
  }

  return (
    request: LuaChunkLoadRequest(
      source: materialized.source!,
      chunkName: request.chunkName,
      mode: request.mode,
      environment: request.environment,
    ),
    failure: null,
  );
}

Future<({Value? source, String? errorMessage})> _materializeReaderSource(
  LuaRuntime runtime,
  Value reader,
  String mode,
) async {
  bool? binaryReader;
  final textChunks = <String>[];
  final byteChunks = <List<int>>[];

  while (true) {
    Object? chunk;
    try {
      chunk = await runtime.callFunction(reader, const []);
    } catch (error) {
      final errorMessage = switch (error) {
        final LuaError luaError => luaError.message,
        _ => error.toString(),
      };
      return (source: null, errorMessage: errorMessage);
    }
    if (chunk == null) {
      break;
    }
    if (chunk is! Value) {
      return (
        source: null,
        errorMessage: 'reader function must return a string',
      );
    }

    final raw = rawLuaSlot(chunk);
    if (raw == null) {
      break;
    }
    if (raw case final LuaString luaString when luaString.bytes.isEmpty) {
      break;
    }
    if (raw case final String text when text.isEmpty) {
      break;
    }

    if (binaryReader == null) {
      final firstByte = switch (raw) {
        LuaString string => string.bytes.first,
        String text => text.codeUnitAt(0),
        _ => null,
      };
      if (firstByte == null) {
        return (
          source: null,
          errorMessage: 'reader function must return a string',
        );
      }
      binaryReader = firstByte == 0x1B;
      if (!mode.contains(binaryReader ? 'b' : 't')) {
        final kind = binaryReader ? 'binary' : 'text';
        return (
          source: null,
          errorMessage: "attempt to load a $kind chunk (mode is '$mode')",
        );
      }
    }

    switch (raw) {
      case LuaString():
        if (binaryReader) {
          byteChunks.add(raw.bytes);
        } else {
          textChunks.add(raw.toLatin1String());
        }
      case String():
        if (binaryReader) {
          try {
            byteChunks.add(Uint8List.fromList(raw.codeUnits));
          } on RangeError {
            return (
              source: null,
              errorMessage: 'reader function must return byte strings',
            );
          }
        } else {
          textChunks.add(raw);
        }
      default:
        return (
          source: null,
          errorMessage: 'reader function must return a string',
        );
    }
  }

  final Value sourceValue;
  if (binaryReader ?? false) {
    final bytes = BytesBuilder(copy: false);
    for (final chunk in byteChunks) {
      bytes.add(chunk);
    }
    sourceValue = runtime.constantStringValue(bytes.takeBytes());
  } else {
    sourceValue = runtime.constantDartStringValue(textChunks.join());
  }

  return (source: sourceValue, errorMessage: null);
}

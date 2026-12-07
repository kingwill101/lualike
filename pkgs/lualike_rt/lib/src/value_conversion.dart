import 'dart:typed_data';

import 'package:lualike/lualike.dart' show LuaString, Value;

/// Unwraps a Dart Lua value for a native call. Session handles retain their
/// identity so that the receiving session can check ownership and lifetime.
extension NativeValueConversion on Value {
  Object? toNativeValue() {
    final raw = rawObject;
    return raw is LuaString ? raw.bytes : raw;
  }
}

/// Wraps a decoded native result for the existing Dart host-function API.
/// Lua strings contain arbitrary bytes, including embedded NULs.
extension DartValueConversion on Object? {
  Value toDartValue() {
    final raw = this;
    return Value(raw is Uint8List ? LuaString(raw) : raw);
  }
}

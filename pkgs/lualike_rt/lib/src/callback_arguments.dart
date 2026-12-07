import '../lualike_rt.dart' show NativeLuaHandle;

/// The callback takes ownership once all of its arguments have been decoded.
List<Object?> decodeCallbackArguments(int count, Object? Function(int) decode) {
  final args = List<Object?>.filled(count, null, growable: true);
  try {
    for (var index = 0; index < count; index++) {
      args[index] = decode(index);
    }
    return args;
  } catch (_) {
    for (final arg in args) {
      if (arg is NativeLuaHandle) arg.release();
    }
    rethrow;
  }
}

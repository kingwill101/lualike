import 'package:lualike/lualike.dart';
import 'package:lualike_rt/lualike_rt.dart';

Future<void> main() async {
  final runtime = ZigLuaRuntime();
  try {
    final lua = LuaLike(runtime: runtime);
    print(await lua.execute('return 6 * 7')); // 42
  } finally {
    await runtime.close();
  }
}

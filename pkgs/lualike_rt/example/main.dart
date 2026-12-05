import 'package:lualike_rt/lualike_rt.dart';

void main() {
  final session = NativeLuaSession();
  try {
    print(session.execute('return 6 * 7'));
  } finally {
    session.close();
  }
}

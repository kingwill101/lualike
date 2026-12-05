import 'package:hooks/hooks.dart';
import 'package:native_toolchain_zig/native_toolchain_zig.dart';

Future<void> main(List<String> arguments) async {
  await build(arguments, (input, output) async {
    await ZigBuilder(
      assetName: 'src/bindings.g.dart',
      libraryName: 'lualike_rt_native',
      zigDir: './',
      extraArguments: ['-Dllvm=true'],
    ).run(input: input, output: output);
  });
}

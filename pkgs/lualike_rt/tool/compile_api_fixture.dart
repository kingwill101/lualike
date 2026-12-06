// Run from pkgs/lualike_rt: dart run tool/compile_api_fixture.dart
// Regeneration only: the pinned Zig test itself never invokes Dart.
import 'dart:io';

import 'package:lualike/lualike.dart';

void main() {
  const sourcePath = '../lualike/luascripts/test/api.lua';
  final artifact =
      CompilePipeline(config: CompilePipelineConfig.luaBytecodeOptimized())
          .compileSource(
            File(sourcePath).readAsStringSync(),
            chunkName: '@$sourcePath',
          );
  File('test/fixtures/checked_in_api.luac')
      .writeAsBytesSync(artifact.serializedBytes);
}

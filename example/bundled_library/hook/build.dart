import 'package:native_prebuilt/hooks.dart';

Future<void> main(List<String> args) => nativePrebuiltBuild(
  args,
  bundledDirectory: 'binary',
  skipUndeclaredTargets: true,
  sourceDependencies: (input) => [input.packageRoot.resolve('src/add.zig')],
);

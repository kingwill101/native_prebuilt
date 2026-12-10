import 'dart:convert';
import 'dart:io';

import 'package:code_assets/code_assets.dart';
import 'package:hooks/hooks.dart';
import 'package:native_prebuilt/hooks.dart';
import 'package:test/test.dart';

void main() {
  test('bundles the release matrix and selects binaries or source in the hook', () async {
    final root = await Directory.systemTemp.createTemp('bundled_workflow_');
    addTearDown(() => root.delete(recursive: true));
    File fixture(String path) => File.fromUri(root.uri.resolve(path));
    await IOOverrides.runZoned(() async {
      fixture('pubspec.yaml').writeAsStringSync('name: demo\n');
      fixture('native_prebuilt.yaml').writeAsStringSync('''
schema: 2
package: demo
asset_name: demo.dart
library_stem: demo
source: {type: local, paths: ['.']}
artifacts: [linux-x64, windows-arm64]
build:
  options: {backend: default}
  recipes:
    - target: {}
      steps:
        - id: export
          type: export_artifact
          artifact: demo
          primary: "{{ target.label }}-{{ options.backend }}.bin"
''');
      fixture('linux-x64-default.bin').writeAsStringSync('linux');
      final windows = fixture('windows-arm64-default.bin');
      final linuxBinary = fixture('binary/linux-x64/libdemo.so');
      linuxBinary.parent.createSync(recursive: true);
      linuxBinary.writeAsStringSync('old');
      await expectLater(
        runNativePrebuiltCli([
          'bundle',
          '--output',
          root.uri.resolve('binary/').toFilePath(),
        ]),
        throwsStateError,
      );
      expect(linuxBinary.readAsStringSync(), 'old');

      final matrixJob = root.uri.resolve('matrix-job/').toFilePath();
      await runNativePrebuiltCli([
        'bundle',
        '--target',
        'linux-x64',
        '--output',
        matrixJob,
      ]);
      expect(
        fixture('matrix-job/linux-x64/libdemo.so').readAsStringSync(),
        'linux',
      );
      expect(
        fixture('matrix-job/windows-arm64/demo.dll').existsSync(),
        isFalse,
      );
      await expectLater(
        runNativePrebuiltCli([
          'bundle',
          '--target',
          'windows-x64',
          '--output',
          matrixJob,
        ]),
        throwsA(
          predicate((e) => e.toString().contains('Unknown bundle target')),
        ),
      );

      windows.writeAsStringSync('windows');
      await runNativePrebuiltCli([
        'bundle',
        '--output',
        root.uri.resolve('binary/').toFilePath(),
      ]);
      expect(linuxBinary.readAsStringSync(), 'linux');
      expect(
        fixture('binary/windows-arm64/demo.dll').readAsStringSync(),
        'windows',
      );

      final custom = fixture('linux-x64-poll.bin')..writeAsStringSync('custom');
      Future<BuildOutput> hook({String? backend, OS? os}) async {
        final input = BuildInputBuilder()
          ..setupShared(
            packageRoot: root.uri,
            packageName: 'demo',
            outputFile: root.uri.resolve('output.json'),
            outputDirectoryShared: root.uri.resolve('shared/'),
            userDefines: PackageUserDefines(
              workspacePubspec: PackageUserDefinesSource(
                defines: {if (backend != null) 'backend': backend},
                basePath: root.uri,
              ),
            ),
          )
          ..setupBuildInput()
          ..config.setupBuild(linkingEnabled: false);
        CodeAssetExtension(
          targetOS: os ?? OS.linux,
          targetArchitecture: Architecture.x64,
          linkModePreference: LinkModePreference.dynamic,
        ).setupBuildInput(input);
        fixture('input.json').writeAsStringSync(jsonEncode(input.build().json));
        await nativePrebuiltBuild(
          ['--config', fixture('input.json').path],
          bundledDirectory: 'binary',
          skipUndeclaredTargets: true,
          sourceBuildDefines: {'backend'},
          sourceDependencies: (_) => [custom.absolute.uri],
        );
        return BuildOutput(
          jsonDecode(fixture('output.json').readAsStringSync())
              as Map<String, Object?>,
        );
      }

      await runNativePrebuiltCli(['doctor']);
      await expectLater(
        runNativePrebuiltCli(['fetch', '--platform', 'linux-x64']),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('requires a release section'),
          ),
        ),
      );
      final bundled = await hook();
      expect(bundled.dependencies, contains(linuxBinary.absolute.uri));
      expect(
        File.fromUri(bundled.assets.code.single.file!).readAsStringSync(),
        'linux',
      );
      final override = await hook(backend: 'poll');
      expect(override.dependencies, contains(custom.absolute.uri));
      expect(
        File.fromUri(override.assets.code.single.file!).readAsStringSync(),
        'custom',
      );
      expect((await hook(os: OS.windows)).assets.code, isEmpty);
      linuxBinary.deleteSync();
      expect(
        File.fromUri((await hook()).assets.code.single.file!)
            .readAsStringSync(),
        'linux',
      );

      final config = fixture('native_prebuilt.yaml');
      final binaryOnly = config
          .readAsStringSync()
          .split('build:')
          .first
          .replaceAll("source: {type: local, paths: ['.']}\n", '');
      config.writeAsStringSync(binaryOnly);
      final missingBinary = throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          contains(linuxBinary.absolute.path),
        ),
      );
      await expectLater(hook(), missingBinary);

      // Release metadata must not turn a bundled hook into a Git source build.
      config.writeAsStringSync(
        "${binaryOnly}release: {provider: github, repository: example/demo, tag: v1}\nbuild: {system: cmake, target: demo}\n",
      );
      await expectLater(hook(), missingBinary);
    }, getCurrentDirectory: () => root);
  });
}

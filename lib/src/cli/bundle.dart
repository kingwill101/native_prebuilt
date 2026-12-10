import 'dart:io';

import 'package:artisanal/args.dart';
import 'package:code_assets/code_assets.dart';
import 'package:path/path.dart' as p;

import '../binary/library_name.dart';
import '../build/native_project.dart';
import '../build/native_project_executor.dart';
import '../build/native_artifact_model.dart';
import '../manifest/prebuilt_artifact.dart';
import 'shared.dart';

/// Builds the configured release matrix into the package's binary directory.
class BundleCommand extends Command<void> {
  BundleCommand({required this.project}) {
    argParser.addOption(
      'target',
      abbr: 't',
      help: 'Build only this configured target (for a CI matrix job).',
    );
    argParser.addOption(
      'output',
      abbr: 'o',
      defaultsTo: 'binary',
      help: 'Package directory for bundled libraries.',
    );
  }

  final NativeProject project;

  @override
  String get name => 'bundle';

  @override
  String get description =>
      'Build one library per configured artifact target for publication.';

  @override
  Future<void> run() async {
    final matrix = project.prebuilts.artifacts;
    if (matrix.isEmpty) {
      throw UsageException(
        'bundle requires configured artifact targets.',
        usage,
      );
    }
    final selected = option('target') as String?;
    if (selected != null && !matrix.containsKey(selected)) {
      throw StateError(
        'Unknown bundle target "$selected". Configured targets: ${matrix.keys.join(', ')}.',
      );
    }
    final labels = selected == null ? matrix.keys : [selected];
    final output = Directory(option('output') as String);
    await output.parent.create(recursive: true);
    final scratch = await output.absolute.parent.createTemp(
      '.native_prebuilt_bundle_',
    );
    final executor = NativeProjectExecutor(
      project: project.copyWith(
        prebuiltPolicy: PrebuiltPolicy.forceSourceBuild,
      ),
    );
    final staged = <File, File>{};
    try {
      for (final label in labels) {
        final target = targetFromPlatformLabel(label);
        final payload = matrix[label]!.payload;
        final name = canonicalLibraryName(
          target: target,
          libraryStem: project.asset.libraryStem,
          payload: payload,
        );
        print('Building ${target.label}...');
        final result = await executor.build(
          target: target,
          outputDir: Directory(p.join(scratch.path, 'build', target.label)),
          linkMode: payload is StaticLibraryPayload
              ? StaticLinking()
              : DynamicLoadingBundled(),
        );
        final kind = payload is StaticLibraryPayload
            ? NativeArtifactKind.staticLibrary
            : NativeArtifactKind.dynamicLibrary;
        if (result.artifacts.length != 1 ||
            result.artifacts.single.kind != kind ||
            result.artifacts.single.companions.isNotEmpty) {
          throw StateError(
            'Bundling ${target.label} requires one standalone ${kind.name}.',
          );
        }
        final file = File(p.join(scratch.path, 'bundle', target.label, name));
        await file.parent.create(recursive: true);
        await File(result.artifacts.single.primary.source.path).copy(file.path);
        staged[file] = File(p.join(output.path, target.label, name));
      }
      for (final entry in staged.entries) {
        await entry.value.parent.create(recursive: true);
        await entry.key.rename(entry.value.path);
      }
    } finally {
      await scratch.delete(recursive: true);
    }
  }
}

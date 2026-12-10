import 'dart:io';

import 'package:archive/archive.dart';
import 'package:code_assets/code_assets.dart';
import 'package:crypto/crypto.dart';
import 'package:hooks/hooks.dart';
import 'package:path/path.dart' as p;
import 'package:yaml/yaml.dart';

import '../../build.dart';
import '../archive/archive_entry.dart';
import '../archive/archive_reader.dart';
import '../binary/library_name.dart';
import '../download/http_downloader.dart';
import '../manifest/prebuilt_artifact.dart';
import '../manifest/prebuilt_manifest.dart';
import '../manifest/release_source.dart';
import '../config/native_prebuilt_config.dart';

/// Compute a project-scoped cache key for a target.
///
/// Uses SHA-256 over the resolved project definition and target identity so
/// distinct projects/configurations do not share a cache directory.
String computeCacheKey(NativeProject project, NativeTarget target) {
  final buffer = StringBuffer()
    ..write(project.toJson())
    ..write('|')
    ..write(target.label);
  return sha256
      .convert(buffer.toString().codeUnits)
      .toString()
      .substring(0, 16);
}

Iterable<NativeTarget> supportedTargets(NativeProject project) sync* {
  for (final os in OS.values) {
    final iosSdks = os == OS.iOS ? IOSSdk.values : const <IOSSdk?>[null];
    for (final sdk in iosSdks) {
      for (final architecture in Architecture.values) {
        final target = NativeTarget(
          os: os,
          architecture: architecture,
          iOSSdk: sdk,
        );
        if (project.build.recipeFor(target) != null) {
          yield target;
        }
      }
    }
  }
}

List<String> supportedTargetLabels(NativeProject project) {
  final labels = supportedTargets(project).map((t) => t.label).toSet().toList();
  labels.sort();
  return labels;
}

/// Expected library filename for a given [target] and library [stem].
///
/// Uses [target] to determine the platform-specific naming convention
/// and [stem] as the library's base name (e.g., `tdjson`).
String expectedLibraryName({
  required NativeTarget target,
  required String stem,
}) {
  return canonicalLibraryName(
    target: target,
    libraryStem: stem,
    payload: DynamicLibraryPayload(libraryStem: stem),
  );
}

/// Parse a target label into a NativeTarget.
NativeTarget? parseTarget(String label) {
  try {
    return targetFromPlatformLabel(label);
  } on FormatException {
    return null;
  }
}

/// Reads the `build_from_source` user-defined flag from [input].
///
/// Returns `true` if the user has set `hooks.user_defines.<package>.build_from_source`
/// to `true`, or `false` otherwise.
bool shouldBuildFromSource(HookInput input) {
  final buildFromSource = input.userDefines['build_from_source'];
  if (buildFromSource is bool) {
    return buildFromSource;
  }
  return false;
}

Future<PrebuiltManifest> generateManifest({
  required NativePrebuiltConfig config,
  required String tag,
  required bool allowMissing,
  Directory? builtLibraryDir,
  Directory? releaseAssetsDir,
  bool toleratePartialBuiltLibrary = false,
  bool strict = false,
  void Function(String message)? logger,
}) async {
  final release = config.requireRelease().toReleaseSource().withTag(tag);
  final downloader = HttpDownloader();
  final archiveReader = ArchiveReader();
  final tempDir = await Directory.systemTemp.createTemp(
    'native_prebuilt_manifest_',
  );
  if (releaseAssetsDir != null) {
    releaseAssetsDir.createSync(recursive: true);
  }
  try {
    final payloadHashes = <String, String>{};
    final artifacts = <String, PrebuiltArtifact>{};

    for (final entry in config.artifacts.entries) {
      final platform = entry.key;
      final artifactConfig = entry.value;
      final target = targetFromPlatformLabel(platform);
      final payload = artifactConfig.payload.toArtifactPayload(
        config.libraryStem,
      );
      final canonicalName = canonicalLibraryName(
        target: target,
        libraryStem: config.libraryStem,
        payload: payload,
      );

      final archiveFile = File(
        p.join((releaseAssetsDir ?? tempDir).path, artifactConfig.archive),
      );
      if (builtLibraryDir != null) {
        final searchResult = findBuiltLibraryFileWithMeta(
          builtLibraryDir: builtLibraryDir,
          platform: platform,
          canonicalName: canonicalName,
        );

        if (searchResult == null) {
          if (allowMissing || toleratePartialBuiltLibrary) continue;

          throw StateError(
            'Missing built library for $platform. Checked:\n'
            '  ${p.join(builtLibraryDir.path, platform, canonicalName)}\n'
            '  ${p.join(builtLibraryDir.path, canonicalName)}\n'
            '  ${p.join(builtLibraryDir.path, platform)}/**/$canonicalName',
          );
        }
        if (searchResult.isFlatFallback) {
          if (strict) {
            throw StateError(
              'Strict mode: rejected flat layout for $platform at ${searchResult.file.path}. '
              'Expected ${p.join(builtLibraryDir.path, platform, canonicalName)}',
            );
          }
          (logger ?? print)(
            'Warning: using flat layout for $platform at ${searchResult.file.path}; '
            'prefer ${p.join(builtLibraryDir.path, platform, canonicalName)}',
          );
        }

        await packageBuiltLibrary(
          builtFile: searchResult.file,
          archiveFile: archiveFile,
        );
      } else {
        try {
          await downloader.downloadReleaseArtifact(
            source: release,
            archiveName: artifactConfig.archive,
            targetPath: archiveFile,
          );
        } catch (e) {
          if (allowMissing) continue;
          rethrow;
        }
      }

      final archiveHash = await ArchiveReader.sha256Hash(archiveFile);

      final extractedDir = Directory(p.join(tempDir.path, 'extract_$platform'))
        ..createSync(recursive: true);
      final extracted = archiveReader.extractMatchingEntry(
        archiveFile: archiveFile,
        outputDir: extractedDir,
        selection: ArchiveSelectionContext(
          canonicalName: canonicalName,
          acceptVersionedNames: payload is DynamicLibraryPayload,
        ),
      );
      if (extracted == null) {
        if (allowMissing) continue;
        throw StateError('No payload found for $platform');
      }
      payloadHashes[platform] = await ArchiveReader.sha256Hash(extracted);

      artifacts[platform] = PrebuiltArtifact(
        archiveName: artifactConfig.archive,
        archiveSha256: archiveHash,
        payloadSha256: payloadHashes[platform]!,
        payload: payload,
      );
    }

    return PrebuiltManifest(
      schemaVersion: config.schema,
      release: release,
      artifacts: artifacts,
    );
  } finally {
    tempDir.deleteSync(recursive: true);
  }
}

String renderManifest(
  NativePrebuiltConfig config,
  PrebuiltManifest manifest,
  String tag,
) {
  final b = StringBuffer()
    ..writeln('// GENERATED CODE - DO NOT MODIFY BY HAND.')
    ..writeln(
      '// ignore_for_file: constant_identifier_names, depend_on_referenced_packages',
    )
    ..writeln()
    ..writeln("import 'package:native_prebuilt/native_prebuilt.dart';")
    ..writeln()
    ..writeln('const ${config.package}Prebuilts = PrebuiltManifest(')
    ..writeln('  schemaVersion: ${manifest.schemaVersion},')
    ..writeln(
      '  release: ${renderReleaseSource(config.requireRelease().toReleaseSource().withTag(tag))},',
    )
    ..writeln('  artifacts: {');

  for (final entry in manifest.artifacts.entries) {
    final platform = entry.key;
    final artifact = entry.value;
    b.writeln("    '$platform': PrebuiltArtifact(");
    b.writeln("      archiveName: '${artifact.archiveName}',");
    b.writeln("      archiveSha256: '${artifact.archiveSha256}',");
    b.writeln("      payloadSha256: '${artifact.payloadSha256}',");
    b.writeln('      payload: ${renderPayload(artifact.payload)},');
    b.writeln('    ),');
  }

  b
    ..writeln('  },')
    ..writeln(');')
    ..writeln();
  return b.toString();
}

String renderLockManifest(PrebuiltManifest manifest) {
  final release =
      manifest.release ??
      (throw StateError(
        'A release is required to generate a release lock manifest.',
      ));
  final b = StringBuffer()
    ..writeln('# GENERATED CODE - DO NOT MODIFY BY HAND.')
    ..writeln('schema: ${manifest.schemaVersion}')
    ..writeln('release:')
    ..writeln("  tag: '${release.tag}'")
    ..writeln('artifacts:');

  for (final entry in manifest.artifacts.entries) {
    final platform = entry.key;
    final artifact = entry.value;
    b.writeln("  '$platform':");
    b.writeln("    archive_sha256: '${artifact.archiveSha256}'");
    b.writeln("    payload_sha256: '${artifact.payloadSha256}'");
  }

  b.writeln();
  return b.toString();
}

String renderManifestOutput(
  NativePrebuiltConfig config,
  PrebuiltManifest manifest,
  String tag,
  String outputPath,
) {
  return isLockManifestOutput(outputPath)
      ? renderLockManifest(manifest)
      : renderManifest(config, manifest, tag);
}

bool isLockManifestOutput(String outputPath) {
  return outputPath.endsWith('.lock.yaml') || outputPath.endsWith('.lock.yml');
}

Future<void> packageBuiltLibrary({
  required File builtFile,
  required File archiveFile,
}) async {
  final archive = Archive()
    ..addFile(
      ArchiveFile.bytes(
          p.basename(builtFile.path),
          await builtFile.readAsBytes(),
        )
        ..lastModTime = 0
        ..mode = 0x1a4,
    );
  final tarBytes = TarEncoder().encodeBytes(archive);
  final gzipBytes = GZipEncoder().encodeBytes(tarBytes);
  archiveFile.parent.createSync(recursive: true);
  await archiveFile.writeAsBytes(gzipBytes, flush: true);
}

// ignore: unused_element - retained for API compat
File? _findBuiltLibraryFile({
  required Directory builtLibraryDir,
  required String platform,
  required String canonicalName,
}) {
  final result = findBuiltLibraryFileWithMeta(
    builtLibraryDir: builtLibraryDir,
    platform: platform,
    canonicalName: canonicalName,
  );
  return result?.file;
}

/// A built library discovered in a platform-specific or legacy flat layout.
final class BuiltLibrarySearchResult {
  BuiltLibrarySearchResult(this.file, this.isFlatFallback);

  /// The discovered native library.
  final File file;

  /// Whether the file came from the legacy flat layout.
  final bool isFlatFallback;
}

/// Finds [canonicalName] below the platform directory, including nested build
/// output directories, and optionally the legacy flat layout.
BuiltLibrarySearchResult? findBuiltLibraryFileWithMeta({
  required Directory builtLibraryDir,
  required String platform,
  required String canonicalName,
}) {
  final platformDir = Directory(p.join(builtLibraryDir.path, platform));

  final platformCandidate = File(p.join(platformDir.path, canonicalName));
  if (platformCandidate.existsSync()) {
    return BuiltLibrarySearchResult(platformCandidate, false);
  }

  final flatCandidate = File(p.join(builtLibraryDir.path, canonicalName));
  if (flatCandidate.existsSync()) {
    return BuiltLibrarySearchResult(flatCandidate, true);
  }

  if (!platformDir.existsSync()) {
    return null;
  }

  final recursiveMatches =
      platformDir
          .listSync(recursive: true, followLinks: false)
          .whereType<File>()
          .where((file) => p.basename(file.path) == canonicalName)
          .toList()
        ..sort((a, b) => a.path.compareTo(b.path));

  if (recursiveMatches.isEmpty) return null;
  return BuiltLibrarySearchResult(recursiveMatches.first, false);
}

/// Hashes recorded for one platform in a generated or lock manifest.
final class ManifestArtifactHashes {
  const ManifestArtifactHashes({
    this.archiveName,
    required this.archiveSha256,
    required this.payloadSha256,
  });

  /// The archive filename, when present in a generated Dart manifest.
  final String? archiveName;

  /// The SHA-256 hash of the release archive.
  final String archiveSha256;

  /// The SHA-256 hash of the extracted native payload.
  final String payloadSha256;
}

/// The integrity fields decoded from a generated Dart or lock manifest.
final class ManifestSnapshot {
  const ManifestSnapshot({required this.releaseTag, required this.artifacts});

  /// The exact release tag recorded by the manifest.
  final String releaseTag;

  /// Integrity records keyed by canonical platform label.
  final Map<String, ManifestArtifactHashes> artifacts;
}

/// Decodes a generated manifest file without searching arbitrary text.
ManifestSnapshot readManifestSnapshot(File file) {
  return parseManifestSnapshot(file.readAsStringSync(), path: file.path);
}

/// Decodes manifest [content] using [path] to select the lock or Dart format.
ManifestSnapshot parseManifestSnapshot(String content, {required String path}) {
  if (path.endsWith('.yaml') || path.endsWith('.yml')) {
    return _decodeLockManifest(content, path);
  }
  return _decodeDartManifest(content, path);
}

ManifestSnapshot _decodeLockManifest(String content, String path) {
  final document = loadYaml(content);
  if (document is! YamlMap) {
    throw FormatException('Manifest $path must contain a YAML mapping.');
  }
  final release = document['release'];
  final tag = release is YamlMap ? release['tag'] : null;
  if (tag is! String || tag.isEmpty) {
    throw FormatException('Manifest $path does not contain a release tag.');
  }
  final artifacts = <String, ManifestArtifactHashes>{};
  final entries = document['artifacts'];
  if (entries is YamlMap) {
    for (final entry in entries.entries) {
      final value = entry.value;
      if (value is! YamlMap) continue;
      final archiveHash = value['archive_sha256'];
      final payloadHash = value['payload_sha256'];
      if (archiveHash is! String || payloadHash is! String) {
        throw FormatException(
          'Manifest $path has incomplete hashes for ${entry.key}.',
        );
      }
      artifacts[entry.key.toString()] = ManifestArtifactHashes(
        archiveSha256: archiveHash,
        payloadSha256: payloadHash,
      );
    }
  }
  return ManifestSnapshot(releaseTag: tag, artifacts: artifacts);
}

ManifestSnapshot _decodeDartManifest(String content, String path) {
  final tagMatch = RegExp(r"release:\s+[^\n]*tag: '([^']*)'\),")
      .firstMatch(content);
  if (tagMatch == null) {
    throw FormatException('Manifest $path does not contain a release tag.');
  }
  final artifacts = <String, ManifestArtifactHashes>{};
  final artifactPattern = RegExp(
    r"^\s*'([^']+)': PrebuiltArtifact\(\s*"
    r"archiveName: '([^']*)',\s*"
    r"archiveSha256: '([^']*)',\s*"
    r"payloadSha256: '([^']*)',",
    multiLine: true,
  );
  for (final match in artifactPattern.allMatches(content)) {
    artifacts[match.group(1)!] = ManifestArtifactHashes(
      archiveName: match.group(2),
      archiveSha256: match.group(3)!,
      payloadSha256: match.group(4)!,
    );
  }
  return ManifestSnapshot(releaseTag: tagMatch.group(1)!, artifacts: artifacts);
}

String renderPayload(ArtifactPayload payload) => switch (payload) {
  DynamicLibraryPayload(:final libraryStem, :final acceptVersionedNames) =>
    'DynamicLibraryPayload(libraryStem: \'$libraryStem\', acceptVersionedNames: $acceptVersionedNames)',
  StaticLibraryPayload(:final libraryStem) =>
    'StaticLibraryPayload(libraryStem: \'$libraryStem\')',
};

String renderReleaseSource(ReleaseSource source) => switch (source) {
  GitHubReleaseSource(:final owner, :final repository, :final tag) =>
    'GitHubReleaseSource(owner: \'$owner\', repository: \'$repository\', tag: \'$tag\')',
  GitLabReleaseSource(:final projectPath, :final tag) =>
    'GitLabReleaseSource(projectPath: \'$projectPath\', tag: \'$tag\')',
};

NativeTarget targetFromPlatformLabel(String label) {
  final parts = label.split('-');
  if (label.startsWith('ios-sim-') && parts.length == 3) {
    return NativeTarget(
      os: OS.iOS,
      architecture: Architecture.fromString(parts[2]),
      iOSSdk: IOSSdk.iPhoneSimulator,
    );
  }
  if (parts.length != 2) {
    throw FormatException('Unsupported platform label: $label');
  }
  return NativeTarget(
    os: OS.fromString(parts[0]),
    architecture: Architecture.fromString(parts[1]),
  );
}

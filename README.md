# native_prebuilt

Reusable infrastructure for Dart packages that build, cache, and ship native libraries through Dart hooks.

## Table of contents

- [Three API paths](#three-api-paths)
  - [1. Hooks Builder integration (simple packages)](#1-hooks-builder-integration-simple-packages)
  - [2. Managed build recipes (complex packages)](#2-managed-build-recipes-complex-packages)
  - [3. Declarative manifest (recommended for most release builds)](#3-declarative-manifest-recommended-for-most-release-builds)
- [Comparison](#comparison)
- [Install](#install)
- [Ship binaries inside the package](#ship-binaries-inside-the-package)
- [Source fallback pipeline](#source-fallback-pipeline)
- [Build steps](#build-steps)
- [JSON schema](#json-schema)
- [CLI commands](#cli-commands)
- [Publish CI-built binaries to pub.dev](#publish-ci-built-binaries-to-pubdev)
  - [Migrate an existing release workflow](#migrate-an-existing-release-workflow)
  - [Example migration for TDLib-style build matrices](#example-migration-for-tdlib-style-build-matrices)
- [Platform toolchains](#platform-toolchains)
- [Presets and dependencies](#presets-and-dependencies)
- [Caching](#caching)
- [License](#license)

## Three API paths

### 1. Hooks Builder integration (simple packages)

Use this `hook/build.dart` when the package already compiles C with `CBuilder`. It expects `src/native/my_package.c` in the package and bindings in `lib/src/my_package.dart`. The empty artifact map makes this a source-build example. To try release archives first, pass a manifest containing the release and per-target hashes, as in the [callback example](example/callback_source_builder/hook/build.dart).

```dart
import 'package:code_assets/code_assets.dart';
import 'package:hooks/hooks.dart';
import 'package:native_prebuilt/native_prebuilt.dart';
import 'package:native_toolchain_c/native_toolchain_c.dart';

void main(List<String> args) async {
  await build(args, (input, output) async {
    if (!input.config.buildCodeAssets) return;
    await PrebuiltCodeAssetBuilder(
      assetName: 'src/my_package.dart',
      libraryStem: 'my_package',
      manifest: const PrebuiltManifest(schemaVersion: 1, artifacts: {}),
      linkModeResolver: (_) => DynamicLoadingBundled(),
      sourceFallback: SourceFallback(
        sources: [LocalSource(paths: ['.'])],
        builder: HookBuilderSourceBuilder.factory(
          (input, source) => CBuilder.library(
            name: 'my_package',
            packageName: input.packageName,
            assetName: 'src/my_package.dart',
            sources: const ['src/native/my_package.c'],
          ),
        ),
      ),
    ).run(input: input, output: output, logger: null);
  });
}
```

### 2. Managed build recipes (complex packages)

Use a Dart project when the package needs to construct its build steps in code. This Linux hook expects a package-root `CMakeLists.txt` defining a shared library target named `example_add`. The export step identifies the file the hook registers for bindings in `lib/example_add.dart`.

```dart
import 'package:code_assets/code_assets.dart';
import 'package:native_prebuilt/hooks.dart';

final project = NativeProject(
  name: 'example_add',
  asset: NativeAssetSpec(
    assetName: 'example_add.dart',
    libraryStem: 'example_add',
    linkMode: DynamicLoadingBundled(),
  ),
  prebuilts: const PrebuiltManifest(schemaVersion: 1, artifacts: {}),
  sources: [LocalSource(paths: ['.'])],
  build: NativeBuildDefinition(recipes: [
    NativeTargetRecipe(
      pattern: const NativeTargetPattern(os: OS.linux),
      recipe: StepBuildRecipe(steps: [
        CmakeConfigureStep(sourceDirectory: '.', buildDirectory: 'build'),
        CmakeBuildStep(buildDirectory: 'build', targets: ['example_add']),
        const ExportArtifactStep(
          id: 'export',
          declaration: NativeArtifactDeclaration(
            id: 'example_add',
            kind: NativeArtifactKind.dynamicLibrary,
            primaryPath: 'build/libexample_add.so',
          ),
        ),
      ]),
    ),
  ]),
);

Future<void> main(List<String> args) => nativePrebuiltBuild(args, project: project);
```

See the [multi-platform project](example/managed_build/lib/src/hook/managed_build_project.dart) for macOS and Windows recipes.

### 3. Declarative manifest (recommended for most release builds)

For a package that downloads its Linux x64 library from a GitHub release, put this `native_prebuilt.yaml` beside `pubspec.yaml`. Replace the owner, repository, tag, and archive name with the values from your release.

```yaml
schema: 2
package: example_add
asset_name: example_add.dart
library_stem: example_add
release:
  provider: github
  owner: your-org
  repository: example_add
  tag: v1.0.0
artifacts:
  linux-x64:
    archive: example_add-linux-x64.tar.gz
    payload:
      type: dynamic_library
```

Use this entire `hook/build.dart` to load the configuration from the installed package:

```dart
import 'package:native_prebuilt/hooks.dart';

Future<void> main(List<String> args) => nativePrebuiltBuild(args);
```

The binding lives at `lib/example_add.dart`. The Linux library is `libexample_add.so`, and the release asset is the archive containing it. Generate and ship `native_prebuilt.lock.yaml` alongside the manifest so the hook can verify the archive and payload hashes. The [managed YAML example](example/managed_build/native_prebuilt.yaml) also defines per-platform CMake recipes for building from source.

To ship the library **inside the pub package**, use the target list and package-relative hook directory in [Ship binaries inside the package](#ship-binaries-inside-the-package).

## Comparison

| Capability | Hooks Builder callback | Managed recipe |
|------------|----------------------:|---------------:|
| Prebuilt resolution | Yes | Yes |
| Source fallback | Yes | Yes |
| Standard hook caching | Yes | Yes |
| Existing hooks builders | Yes | Not required |
| Step-level native cache | No | Yes |
| Multi-stage graph | Manual | Yes |
| Standalone CI build | Limited | Yes |
| Central artifact validation | After registration | Yes |

## Install

```yaml
dependencies:
  native_prebuilt: ^0.6.1
```

## Ship binaries inside the package

The [bundled library example](example/bundled_library/README.md) includes
the compiled files, hook, Dart FFI binding, and a runnable demo.

For a package that ships binaries in its repository, omit `release`. List the
supported dynamic-library targets directly in `native_prebuilt.yaml`:

```yaml
schema: 2
package: example_add
asset_name: example_add.dart
library_stem: example_add
artifacts: [linux-x64, linux-arm64, macos-arm64]
```

With `bundledDirectory: 'binary'`, the hook resolves, for example,
`binary/linux-x64/libexample_add.so` relative to the package root. That lookup
never downloads a release artifact. Without a configured source build, a
missing binary produces an error naming the target and expected path.
The matching minimal `hook/build.dart` is:

```dart
import 'package:native_prebuilt/hooks.dart';

Future<void> main(List<String> args) =>
    nativePrebuiltBuild(args, bundledDirectory: 'binary');
```

For an offline fallback, explicitly declare a local source and keep recipe
inputs local.
An explicitly configured Git or archive source, or a recipe that downloads
dependencies, still needs network access.

To enable source fallback and regenerate the binaries with the CLI, use
`source: {type: local, paths: ['.']}` to build from the checkout and define
a recipe that exports one standalone library per target. Run this command
from the package root before publishing:

```sh
dart run native_prebuilt bundle
```

The command builds the configured targets from source and installs their
libraries under `binary/<target>/<platform-library-name>` after every build
succeeds. Use `--output` to select another directory. Files outside the
configured target outputs are preserved. Check `dart pub publish --dry-run`
to confirm that the intended binaries are in the package.

A Zig package can use this hook with its build recipes:

```dart
import 'dart:io';
import 'package:native_prebuilt/hooks.dart';

Future<void> main(List<String> args) => nativePrebuiltBuild(
  args,
  bundledDirectory: 'binary',
  skipUndeclaredTargets: true,
  sourceBuildDefines: {'core', 'backend'},
  sourceDependencies: (input) => [
    input.packageRoot.resolve('build.zig'),
    input.packageRoot.resolve('build.zig.zon'),
    ...Directory.fromUri(input.packageRoot.resolve('src/'))
        .listSync(recursive: true)
        .whereType<File>()
        .map((file) => file.uri),
  ],
);
```

The hook reads a packaged binary directly from the target directory and tracks
the original file for rebuilds. A missing binary or a listed user-define
selects the source recipe. A set define overrides the corresponding recipe
option, such as `{{ options.backend }}`. The package controls allowed values,
Zig flags and any additional source dependencies, including local Zig packages
referenced by its build. On undeclared targets this example emits no code asset.

## Source fallback pipeline

When no prebuilt is available, you can let `native_prebuilt` resolve source and build from it.

Resolution order:
1. `hooks.user_defines` override
2. Local `.prebuilt/` directory
3. Shared cache / release download (only when `release` is configured)
4. Source build using recipe or callback

`native_prebuilt build` executes declarative YAML recipes, and falls back to
`hook/build.dart` when no recipe is declared. If the manifest has an artifact
entry for the target, that entry is used to standardize the staged payload name.

## Build steps

Recipe values are Liquid templates rendered with:

- `source.path`, `source.origin`, and `source.revision`
- `work`, `output`, `cache`, and the equivalent `directories.*` paths
- `env.*`
- `target.label`, `target.os`, `target.architecture`, `target.sdk`
- `target.rust_target`, `target.zig_target`, and target OS booleans
- `library.name`, `library.dynamic_name`, `library.static_name`,
  `library.versioned_name`, and `library.extension`
- `hook.*`, `project.*`, and custom `build.options.*` values

The manifest-level `variables` map defines shared Liquid values. Variables can
refer to the standard recipe values and to one another:

```yaml
variables:
  cargo_manifest: "{{ source.path }}/rust/Cargo.toml"
  cargo_target: "{{ target.rust_target }}"

build:
  recipes:
    - target: {os: linux, architecture: x64}
      steps:
        - id: build
          type: command
          commands:
            - [cargo, build, --manifest-path, "{{ variables.cargo_manifest }}", --target, "{{ variables.cargo_target }}"]
```

YAML anchors can still share complete step lists. Dynamic artifact payloads are
the default; specify `payload: {type: static_library}` only for static targets.

Example:

```yaml
variables:
  openssl_version: OpenSSL_1_1_1w
  android_api: "24"

source_directory: "{{ source.path }}/example/android"
build_directory: "{{ work }}/build"
# Toolchain auto-injected for Android/iOS when omitted:
# ANDROID_ABI, ANDROID_STL, ANDROID_PLATFORM, CMAKE_TOOLCHAIN_FILE(NDK)
```

Every step has these common YAML keys:

- `type` (required)
- `id` (required)
- `needs` (optional list of step ids)
- `execution` (optional `host`|`target`, default `target`) — use `host` for code-gen steps like `prepare_cross_compiling`

| type | Required keys | Optional keys |
|------|---------------|---------------|
| `cmake_configure` | `source_directory`, `build_directory` | `needs`, `generator`, `toolchain_file`, `definitions` |
| `cmake_build` | `build_directory` | `needs`, `targets`, `parallel`, `environment` |
| `command` | `commands` | `needs`, `working_directory`, `environment` |
| `download_archive` | `url` | `needs`, `sha256`, `output_directory` |
| `git_checkout` | `repository`, `revision` | `needs`, `target_directory`, `submodules` |
| `git_apply_patch` | `patch_path` | `needs`, `target_directory` |
| `copy` | `source_path`, `destination_path` | `needs`, `recursive` |
| `strip` | `input_path`, `output_path` | `needs`, `strip_all` |
| `export_artifact` | `artifact`, `primary` | `needs`, `kind` |

## JSON schema

Export the checked-in schema copy with:

```bash
dart run native_prebuilt schema export
```

This writes `schema/native_prebuilt.schema.json`. Point editors at that file,
for example in VS Code:

```json
{
  "yaml.schemas": {
    "./schema/native_prebuilt.schema.json": "native_prebuilt.yaml"
  }
}
```

## CLI commands

`bundle`, `doctor`, and local binary inspection work without `release`.
Configure `release` for remote archive operations such as `fetch`,
`manifest update`, and release verification. Existing archive maps remain
supported for per-target payload settings and custom archive names.

| Command | Description |
|---------|-------------|
| `init` | Generate an initial `native_prebuilt.yaml` scaffold from `pubspec.yaml` |
| `bundle [--target <label>] [--output <dir>]` | Build the configured release targets for inclusion in the pub package |
| `plan --target <platform>` | Show build plan and recipe steps |
| `build --target <platform> --output <dir>` | Build native library from declarative recipes |
| `cache-key --target <platform>` | Show cache key |
| `explain-cache --target <platform>` | Explain cache state |
| `verify --target <platform>` | Verify built artifact (legacy); also `verify --ref <tag> [--config] [--manifest] [--release-assets-dir] [--ephemeral] [--target]` for isolated download + triple check |
| `manifest update [--strict]` | Generate/refresh Dart manifest or lock YAML. `--strict` rejects flat `built-library/<name>` layout |
| `manifest verify` | Verify manifest hashes |
| `manifest verify-release` | Verify `release-assets/` and `built-library/` hashes + binary triple vs lock/g.dart |
| `schema export` | Write the JSON schema copy used by editors |
| `fetch` | Download prebuilt artifacts |
| `doctor [--manifest] [--built-library-dir] [--release-assets-dir] [--target] [--strict]` | Summary + drift/hash/triple checks. Exit 2 on drift with `manifest update --tag` hint |
| `workflow init` | Generate GitHub/GitLab CI workflows (Node24: `checkout@v5`, `upload@v6`, `download@v7`, `gh-release@v3`) |

`init` creates a manifest without overwriting an existing file unless `--force`
is passed. Use `--package`, `--library-stem`, `--asset-name`, `--platform`, and
source/release options to make the scaffold non-interactive. Add the declarative
`build.recipes` for the native source build, then use `dart run native_prebuilt`
for build, manifest, and workflow commands.

For release-backed manifests, `workflow init` writes 5 GitHub workflow files (now with `merge` + `doctor` + `verify-consumer` → `update-manifest` → `release` and `concurrency: native-prebuilt-release`), or 8 GitLab files by default. A GitHub manifest without `release` defaults to the single bundled publish workflow. Use `--gitlab --platform ...` to filter GitLab outputs to selected platforms. The GitHub `prebuilt.yml` now uses `--strict` by default, uploads `merged-built-library`, and verifies archives before release.

`manifest update` prefers `built-library/<platform>/<canonicalName>` with recursive `platform/**/*` fallback; flat `built-library/<name>` emits `Warning: using flat layout…` and fails under `--strict`.

## Publish CI-built binaries to pub.dev

From the repository root, generate and commit a GitHub Actions publish workflow.
For a package using the example’s Zig recipe, run:

```sh
dart run native_prebuilt workflow init --bundle --zig-version 0.16.0
```

On a version tag such as `v1.2.3`, `.github/workflows/publish.yml` checks out
the tagged source, installs Dart and Zig, runs `dart run native_prebuilt bundle`,
creates the pub package archive, compares its `binary/` directory against the
build output, and publishes that **exact archive**. Missing or changed
libraries stop the job before upload. The files
created in `binary/` go into that version’s pub.dev archive. Only the workflow
and build inputs need to be committed. This workflow uses one Ubuntu runner,
so its recipes must be able to build every declared target there.

- Enable automated publishing in the package’s pub.dev Admin settings for
  the GitHub repository and tag pattern `v{{version}}`. Push a matching tag
  after setting that version in `pubspec.yaml`. [Dart automated publishing](https://dart.dev/tools/pub/automated-publishing)
- If Git ignores the generated libraries, put a `.pubignore` at the package
  root. Copy the relevant exclusions from `.gitignore` and remove any rules
  excluding `binary/` or its library extensions. Check that the publish
  dry-run lists the libraries for every target. [Pub package file selection](https://dart.dev/tools/pub/publishing#what-files-are-published)
- For a nested package, pass `--config path/to/package/native_prebuilt.yaml`
  from the repository root. For other compilers, omit `--zig-version` and
  add the toolchain setup needed by your recipes to the generated workflow.
  Review an existing `publish.yml` before replacing it with `--force`.

### Migrate an existing release workflow

The release-backed templates build platform archives under `release-assets/`.
Their separate tag-triggered `publish.yml` publishes a fresh checkout. That job
can publish a package without the CI-built libraries. To preview the bundled
workflow alongside your current configuration, run:

```sh
dart run native_prebuilt workflow init --bundle --zig-version 0.16.0 --output .dart_tool/bundled-workflow
```

Merge the toolchain setup, bundle, archive verification, and publish steps from
the preview into the existing pub.dev job. Preserve its tag filters, deployment
environment, approvals, and required checks. Keep one pub.dev upload per
package version. A GitHub Release job can still publish release notes or assets
independently. If you remove `release` from the manifest, retire the old
`manifest update` and `manifest verify-release` jobs for that package since
they require release metadata. For targets that need native runners, retain the
build matrix and collect the libraries under `binary/<target>/` in the
publishing job before creating and verifying the pub archive.

### Example migration for TDLib-style build matrices

Keep the reusable build workflow, runner selection, and toolchain setup. For
each matrix entry, replace the per-target `build` invocation with:

```sh
dart run native_prebuilt bundle --target "$TARGET" --output binary
dart run native_prebuilt verify --target "$TARGET" --input "binary/$TARGET"
```

This produces `binary/<target>/<canonical-library-name>` even when CMake
installed its output in `build/` or `install/bin/`. Keep project-specific
validation (such as Android NDK ABI checks) and point it at the new path.
Upload the **parent** directory so the artifact retains its target directory:

```yaml
# Inside the reusable job. Each call has a fresh checkout and one target.
- uses: actions/upload-artifact@v6
  with:
    name: bundle-${{ inputs.target }}
    path: binary/
    if-no-files-found: error
```

Run that matrix on the pub version tag. In the same workflow run, have a single
tag-only publish job depend on the complete matrix (`needs: build`). After
checkout, download the artifacts into the package root's `binary/`:

```yaml
- uses: actions/download-artifact@v7
  with:
    pattern: bundle-*
    merge-multiple: true
    path: binary/
```

Start the assembly with an empty `binary/` directory and verify each expected
target from the release matrix exists. Then use the archive comparison and
publish steps in the bundled workflow preview. This replaces its single-runner
`bundle` step. For a repo with a separate tag-triggered publisher, move that
publisher into the matrix workflow or have it call the reusable build jobs
itself. GitHub Actions' default artifact download reads the current run.

On the Dart side, keep the existing `asset_name` and native binding URI.
Select `bundledDirectory: 'binary'` in the hook. Keep an explicitly pinned
`source` only if consumers should build from it on a miss. Retire old release
manifest generation and lock-file commits for bundle-only packages. For
distributions that ignore `*.so`, `*.dylib`, and `*.dll` in Git, copy the
root ignore rules to `.pubignore` and append `!/binary/` and `!/binary/**`.
Smoke-test loading the published layout on clean target runners, including
native runtime dependencies of the primary library.

## Platform toolchains

Auto-detected from environment via `NativeToolchainResolver`:
- **Android NDK** — `ANDROID_NDK_HOME`/`ANDROID_NDK`/`ANDROID_HOME/ndk/*` → auto `android.toolchain.cmake`, `ANDROID_ABI`/`STL`/`PLATFORM`, `llvm-strip` from `toolchains/llvm/prebuilt/<host>/bin/`
- **Apple SDK** — `xcrun strip` for `ios`/`macos`
- **MSVC** — Visual Studio installation (strip fallback chain)
- **vcpkg** — `VCPKG_ROOT`

Omit `toolchain_file`/`ANDROID_ABI` in YAML to rely on auto-injection; override only when custom.

## Presets and dependencies

For simple libraries, use the preset instead of listing every step:

```yaml
build:
  system: cmake
  source_directory: "{{ source.path }}"
  target: foo        # becomes cmake_configure + cmake_build(foo) + export_artifact
```

The CMake preset is currently the only supported preset. Other build systems should use `build.recipes[].steps` and `execution: host|target` for multi-stage builds (e.g., `prepare_cross_compiling` as `host`). Dependencies build independently and are cached:

```yaml
dependencies:
  openssl:
    source: {type: git, repository: https://github.com/openssl/openssl, revision: OpenSSL_1_1_1w}
    build: {preset: openssl}
    targets: inherit
# then: OPENSSL_ROOT_DIR: "{{ dependencies.openssl.prefix }}"
```

Use `expect: {targets: [tdjson]}` on `cmake_configure` to fail fast when CMake does not generate the required target (surfaces `Could NOT find OpenSSL` instead of later `unknown target tdjson`).

`init` now scans `CMakeLists.txt`/`Cargo.toml`/`meson.build`/`*.c`/`@Native` to suggest platforms and a build strategy. The CMake preset is the only supported `build.system` value; other detected build systems should be described with declarative `build.recipes`.

## Caching

Build steps are cached using content-based fingerprints (including `execution`/`expectTargets`):
- Same inputs → cache hit (skip build)
- Changed source/toolchain → cache miss (rebuild)
- Cache stored in `.dart_tool/native_prebuilt/build-cache/`
- Host steps (`execution: host`) cached separately from target steps

## License

MIT

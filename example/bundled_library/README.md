# Ship a native library in the repository

This package includes the compiled libraries in `binary/`. On a supported
desktop, run the demo from this directory with Dart 3.13 or later:

```sh
dart pub get
dart run bin/demo.dart
```

The demo prints `20 + 22 = 42`. Zig is only needed to regenerate the libraries
or build from source when the target's binary is missing.

## How the binary is referenced

1. In [hook/build.dart](hook/build.dart), `bundledDirectory: 'binary'` is
   relative to **this package's root**, including when another Dart application
   depends on the package. The hook picks the file for the build target.
2. In [native_prebuilt.yaml](native_prebuilt.yaml), `library_stem: example_add`
   determines the platform filename. For example, a Linux x64 build uses
   [binary/linux-x64/libexample_add.so](binary/linux-x64/libexample_add.so).
   macOS arm64 uses `binary/macos-arm64/libexample_add.dylib`, and Windows x64
   uses `binary/windows-x64/example_add.dll`. All three OSes include both x64
   and arm64. The manifest lists those target labels under `artifacts`.
   No `release` section or archive filenames are needed. If a binary is
   missing, the explicit local source and Zig recipe build it from
   `src/add.zig`. If you ship only binaries, omit `source` and `build`:
   a missing library then reports the target and expected path.
3. The hook registers the chosen file under the code asset ID
   `package:bundled_library_example/bundled_library_example.dart`. This ID
   combines the package name with `asset_name: bundled_library_example.dart`.
   It matches the package URI of [the Dart binding](lib/bundled_library_example.dart),
   so its `@Native` annotation can use the default asset ID. The annotation's
   `symbol: 'example_add'` names the exported function inside that library.

If you move the binding into a different Dart library, either update
`asset_name` to match its new package-relative path under `lib/`, or set
`assetId: 'package:bundled_library_example/bundled_library_example.dart'`
explicitly on `@Native` to keep using the registered ID.

Application code only imports the Dart binding:

```dart
import 'package:bundled_library_example/bundled_library_example.dart';

void main() => print(add(20, 22));
```

## Refresh the committed libraries

After changing [src/add.zig](src/add.zig), run the following from this directory
with Zig 0.16.0 on your PATH:

```sh
dart pub get
dart run native_prebuilt bundle
dart run bin/demo.dart
git add src/add.zig binary/
```

Commit the source and binaries together. Keep `binary/` included when packaging
your own library. Run `dart pub publish --dry-run` in your publishable package
and check that the archive lists each target file.

## Generate binaries during publication

For a publishable package using this recipe, generate the GitHub Actions workflow
with `dart run native_prebuilt workflow init --bundle --zig-version 0.16.0`.
The publish job regenerates all six libraries and includes them in the pub.dev
package. This example itself uses `publish_to: none`.
[CI setup and package inclusion rules](../../README.md#publish-ci-built-binaries-to-pubdev)

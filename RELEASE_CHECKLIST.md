# Release checklist

## Before publishing

- [ ] Bump `pubspec.yaml` version (alpha starts at `0.0.1`)
- [ ] Run `dart analyze`
- [ ] Run `dart test` (expect `All tests passed!`)
- [ ] Run `dart run native_prebuilt manifest verify-release --config example/managed_build/native_prebuilt.yaml --release-assets-dir example/managed_build/release-assets` if release assets are present
- [ ] Run `dart run native_prebuilt doctor --config example/bundled_library/native_prebuilt.yaml --strict` (exit 0)
- [ ] Run `dart run bin/native_prebuilt.dart --help`
- [ ] Run `dart pub publish --dry-run`
- [ ] Verify README install snippets (`native_prebuilt: ^<version>`) and public URLs
- [ ] Verify example package builds locally (if applicable)
- [ ] Regenerate `schema/native_prebuilt.schema.json` via `dart run build_runner build` if `build_step_config.dart` changed

## Publish

- [ ] `git tag v<version>`
- [ ] `git push origin main --tags`
- [ ] `dart pub publish`

## After publish

- [ ] Update the e2e repo dependency to `native_prebuilt: ^<version>`
- [ ] `dart pub get` in the e2e repo
- [ ] Run the e2e hook build / smoke tests
- [ ] Create the first GitHub release in the private e2e repo
- [ ] Confirm prebuilt resolution works from pub.dev

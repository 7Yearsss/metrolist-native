# iOS Native Redesign Handoff

## Checkout and baseline

This worktree was cloned from `https://github.com/MetrolistGroup/Metrolist` at upstream commit `e009c9a0e678687ff0869134ebffb219325c7b00` (2026-12-30). The checkout is isolated under `metrolist`; no upstream branch or remote was modified.

The iOS Swift host mounts `MainViewController()` through `ComposeView` in `iosApp/iosApp.swift`; the home and all non-player pages remain the shared Compose `MobileApp`. The actual playback contract is `PlaybackController.state: StateFlow<PlaybackUiState>` in `shared/src/commonMain/kotlin/com/metrolist/shared/ui/playback/PlaybackController.kt`; `IosPlaybackController` owns playback state and commands. `IosNativeMiniPlayerBridge` is bound to that controller for the Compose host lifetime. It exposes a read-only snapshot and play/pause, previous/next, and seek commands.

Compose still measures and reserves its mini-player slot, so its bottom navigation and page layout remain in control. When native presentation is on, Compose hides its mini-player content and expanded sheet; SwiftUI places the native mini-player at the measured Compose slot coordinates. A Compose visibility callback hides the native bar on routes where Compose hides its own mini player. The full native player replaces that surface, and its “Use Compose player” control returns to the existing Compose mini/full player. AVPlayer, queue persistence, background audio, widgets, media session, and account/network/database behavior remain on the existing path.

The full panel uses a dark artwork-backed gradient. A downward drag on the dedicated handle moves the whole panel with the finger and springs back on release, or collapses past the threshold; Slider gestures stay separate. Scrubbing previews locally and commits once on release. The bridge checks the song ID again before seeking, so a stale scrub cannot seek a replacement track. iOS 15-compatible SwiftUI APIs are used. Artwork retains the URL from the existing `SongItem`; SwiftUI `AsyncImage` loads it through `URLSession` and does not reuse Coil’s in-app image loader/cache. That is an additional artwork request path, although URLSession may serve cached responses.

This Linux environment has no Xcode, `xcodebuild`, `xcrun`, or Swift compiler. The native slice and Kotlin bridge are candidate source code based on the actual controller API; they have not been Apple-compiled or exercised in a simulator. `scripts/test_ios_native_player_contract.py` checks source-level wiring only. No IPA is produced here.

## Manual macOS build

The added `manual-ios-ipa.yml` is independent of the upstream reusable workflow and its Blacksmith runner. It is scoped to `push` on `swiftui-native-player` plus optional manual dispatch, uses the standard GitHub-hosted `xcode-27` arm64 label, checks the actual Xcode/SDK, uses the repo’s checksum-pinned Java 25 setup and Gradle’s official setup action, builds the release framework, and runs `./scripts/build_ios.sh --ipa`. It verifies the IPA ZIP, app bundle identifier, and ad-hoc signature. The artifact contains only the IPA, SHA256 file, build metadata, and build log; no signing account, secrets, Sentry upload, release publication, or third-party runner is configured. GitHub documents `xcode-27` as a standard macOS arm64 runner label; standard hosted runner usage for public repositories is free under GitHub’s current runner policy ([runner reference](https://docs.github.com/en/actions/reference/runners/github-hosted-runners)). The workflow was not pushed or dispatched here.

For a local macOS checkout with Xcode and the project’s required toolchain:

```sh
git checkout e009c9a0e678687ff0869134ebffb219325c7b00
# Apply the desired source changes and this branch's workflow/docs.
./gradlew :shared:linkReleaseFrameworkIosArm64 --no-configuration-cache
./scripts/build_ios.sh --ipa
unzip -tq dist/Metrolist.ipa
shasum -a 256 dist/Metrolist.ipa
```

The existing `build_ios.sh --ipa` path archives an arm64 device build, validates the app metadata and architecture, ad-hoc signs nested app extensions/frameworks with resolved entitlements, verifies the signature, packages `Payload/Metrolist.app`, checks the ZIP central directory size, and writes `dist/Metrolist.ipa`. Inspect `Payload/Metrolist.app/Info.plist`, nested frameworks/extensions, and `codesign --verify --deep --strict` on macOS before distributing. An ad-hoc signature is not an App Store or developer-account signature; the recipient must re-sign for their device.

## Validation record

- Repository baseline: commit `e009c9a0e678687ff0869134ebffb219325c7b00`.
- `make ios-test`: the Python source-contract check passed, then Swift parsing was blocked at `xcrun: No such file or directory` (Linux host).
- `python3 scripts/test_ios_native_player_contract.py`: passed (`iOS native player source contract checks passed`).
- `./gradlew :shared:desktopTest --no-daemon`: the default wrapper cache path `/home/agent/.gradle` is read-only. Retrying with `GRADLE_USER_HOME=/tmp/metrolist-gradle` reached the wrapper download, which failed with `Connection refused`; the JVM test task did not start.
- `bash -n scripts/build_ios.sh && python3 scripts/test_build_ios.py`: passed (`iOS build configuration checks passed`).
- `./scripts/build_ios.sh --ipa`: necessarily blocked by the script’s `xcodebuild is not available on this environment` guard.
- SwiftUI/Kotlin compilation, measured-coordinate alignment, playback interaction, simulator behavior, accessibility runtime behavior, and IPA packaging remain unverified pending macOS/Xcode. The Python contract test checks source wiring and workflow scope only; it is not a compiler or runtime test.

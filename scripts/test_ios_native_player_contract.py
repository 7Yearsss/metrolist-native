#!/usr/bin/env python3
"""Source-level contract checks for the optional SwiftUI iOS player bridge."""

from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
bridge = (ROOT / "shared/src/iosMain/kotlin/com/metrolist/shared/playback/IosNativeMiniPlayerBridge.kt").read_text()
controller_host = (ROOT / "shared/src/iosMain/kotlin/com/metrolist/shared/MainViewController.kt").read_text()
swift_host = (ROOT / "iosApp/iosApp.swift").read_text()
mobile_app = (ROOT / "shared/src/commonMain/kotlin/com/metrolist/shared/ui/mobile/MobileApp.kt").read_text()
workflow = (ROOT / ".github/workflows/manual-ios-ipa.yml").read_text()

for field in ("hasSong", "songId", "title", "artist", "artworkUrl", "positionMs", "durationMs", "isPlaying", "canSkipNext", "canSkipPrevious", "boundsX", "boundsY", "boundsWidth", "boundsHeight", "isNativePresented", "isMiniPlayerVisible"):
    assert f"val {field}:" in bridge, f"missing snapshot field: {field}"
    assert f"snapshot.{field}" in swift_host, f"SwiftUI does not read snapshot field: {field}"

for command in ("togglePlayback", "skipNext", "skipPrevious", "commitSeek"):
    assert f"fun {command}(" in bridge, f"missing bridge command: {command}"
    assert f"IosNativeMiniPlayerBridge.shared.{command}" in swift_host, f"SwiftUI does not call command: {command}"

assert "IosNativeMiniPlayerBridge.bind(playbackController)" in controller_host
assert "IosNativeMiniPlayerBridge.unbind(playbackController)" in controller_host
assert "controller?.state?.value" in bridge
assert "active.state.value.currentSong?.id != songId" in bridge
assert "active.seekTo(positionMs.coerceIn" in bridge
assert bridge.index("active.state.value.currentSong?.id != songId") < bridge.index("active.seekTo(positionMs.coerceIn")
assert "nativePlayerPresentation = IosNativeMiniPlayerBridge.nativePresentation" in controller_host
assert "onNativePlayerBoundsChanged = IosNativeMiniPlayerBridge::updateMiniPlayerBounds" in controller_host
assert "onNativePlayerVisibilityChanged = IosNativeMiniPlayerBridge::setMiniPlayerVisible" in controller_host
assert "onNativePlayerBoundsChanged" in mobile_app
assert "onNativePlayerVisibilityChanged" in mobile_app
assert "&& !nativePlayerPresentationActive" in mobile_app
assert "if (nativePlayerPresentationActive) setPlayerVisible(false)" in mobile_app
assert "snapshot.boundsX + snapshot.boundsWidth / 2" in swift_host
assert "Use Compose player" in swift_host
assert "scrubbingSongID == snapshot.songId" in swift_host
assert "scrubbingSongID = nil" in swift_host
assert "commitSeek(songId: songID, positionMs: target)" in swift_host
assert swift_host.count("commitSeek(songId: songID, positionMs: target)") == 1
assert "set: { seekPosition = $0 }" in swift_host
assert ".onChange(of: snapshot.songId) { _ in scrubbingSongID = nil }" in swift_host
assert "accessibilityReduceMotion" in swift_host
assert ".gesture(DragGesture(minimumDistance: 8)" in swift_host
assert ".offset(y: dismissOffset)" in swift_host
assert "simultaneousGesture" not in swift_host
assert "boundsWidth > 1, snapshot.boundsHeight > 1" in swift_host
assert "runs-on: xcode-27" in workflow
assert "branches:\n      - swiftui-native-player" in workflow
assert "workflow_dispatch:" in workflow
assert "reusable-ios-build.yml" not in workflow
assert "blacksmith" not in workflow.lower()
assert "secrets." not in workflow
assert "persist-credentials: false" in workflow
assert "retention-days: 7" in workflow
assert "dist/ipa-build.log" in workflow

print("iOS native player source contract checks passed")

# DJConnect Native App Entrypoints

This folder contains the SwiftUI `@main` entrypoints for the native app targets:

- `DJConnectIOS/DJConnectIOSApp.swift`
- `DJConnectMac/DJConnectMacApp.swift`
- `DJConnectWatch/DJConnectWatchApp.swift`

iOS and macOS use the shared `DJConnectUI` package product, which keeps UI
screens separate from the `DJConnectCore` HTTP/client contract. watchOS uses a
compact standalone SwiftUI surface backed directly by `DJConnectCore`.

Ask DJ is the rich Apple-side chat/PTT experience across iOS, macOS, and
watchOS. Do not add a separate Now Playing DJ request surface; voice and text DJ
requests belong in Ask DJ.

## Apple build capability checks

`Tools/release/apple_build_capabilities.py source` verifies the generated
Xcode project's Debug and Release settings and their capability plists for
iPhone/iPad, macOS, Watch and the three widget extensions. CI and unsigned
packaging verify the processed bundle metadata again, including the privacy
usage descriptions, local network and Cast declarations, Live Activities,
Watch companion identity and embedded WidgetKit targets.

Internal signing, TestFlight and public Mac packaging check the entitlements
on each signed executable before accepting the product. Development and
TestFlight require their selected APNs environment and matching App Group.
The Mac widget requires its own outgoing network entitlement. The Mac host
carries the microphone, file access and local listener rights. Watch App
Attest is required for the separately qualified Watch signing route.
Provisioning preflight rejects profiles missing permissions used by the
selected distribution route. Public Developer ID Mac verifies matching APNs
grants if the export carries them.

A passing build verifies the configuration and signature. Users grant
notification, microphone, speech, camera and local network access at runtime.
Provider registration and delivery have their own acceptance tests.

## Native App Integration Notes

- iOS home-screen quick actions and widgets route through the shared
  `DJConnectHomeScreenAction` / `djconnect://` navigation path. Keep shortcut
  item types, widget URLs and root-view tab handling in sync when adding a new
  destination.
- The iOS QR pairing scanner is the only pre-pairing permission flow. Show the
  camera explanation sheet before requesting camera access; microphone, speech
  recognition and other app permissions are requested later from inside the app
  after pairing.
- iOS must keep `NSCameraUsageDescription` in both `Apps/DJConnectIOS/Info.plist`
  and `project.yml`, because the QR scanner uses `AVCaptureDevice` directly.
- Demo mode still writes widget snapshots for Now Playing, Queue, Playlists,
  Track Insight and Ask DJ so widgets can refresh without a Home Assistant
  backend.
- Music DNA navigation uses the outline `heart` icon on iOS, macOS, and
  watchOS. Filled hearts are reserved for favorite/save-track actions.
- Now Playing output selection on iOS and macOS should stay inline and
  Watch-like: rows for `Geen`/`None` plus real backend outputs, with no
  separate drill-in page for the ordinary selection flow.
- Track Insight and VibeCast visualizers are expected to animate smoothly while
  playback is active; avoid periodic one-second timers for in-app visual scenes.

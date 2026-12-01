# Setup and build

## Requirements

- Flutter 3.44 or later (last built with 3.50.1)
- Android: JDK 17, Android SDK 36. The first build also downloads Gradle and NDK 28.2
- iOS: a Mac with Xcode, a paid developer account (App Groups), and a real device. Broadcasts do not work in the simulator

## 1. Android

The Android project is in the repo, with `minSdk = 29`. Permissions, the service and the WebRTC dependency come from the plugin. Keep `targetSdk` at 36 or lower until you have read the Android 17 notes in [restrictions](04-os-restrictions.md).

```bash
flutter pub get
flutter run
```

To build an installable file: `flutter build apk --debug`, which writes `build/app/outputs/flutter-apk/app-debug.apk`.

For smaller release builds, one per processor type:

```bash
flutter build apk --release --split-per-abi
```

Most phones need `app-arm64-v8a-release.apk`. Release builds are still signed with the debug key; set up your own signing config before publishing. They are also code-shrunk, so cast once from a release build after changing the WebRTC version (see `packages/kastora_engine/android/consumer-rules.pro`).

## 2. iOS

Generate the iOS shell first. This keeps the existing `ios/KastoraBroadcast/` files:

```bash
flutter create --platforms=ios --org com.kastora --project-name kastora .
```

Delete the generated `test/widget_test.dart`, which refers to the template app. Then open `ios/Runner.xcworkspace`.

1. Set the app bundle identifier to `com.kastora.app` and the deployment target to iOS 17.
2. Add a target: **Broadcast Upload Extension** named `KastoraBroadcast`, without a UI extension, bundle identifier `com.kastora.app.broadcast` (it must be the app identifier plus `.broadcast`).
3. Replace the generated files with those in `ios/KastoraBroadcast/` (Swift files, `Info.plist`, entitlements).
4. Add to the **extension target only**: `AppGroup.swift` and `NetworkInterfaces.swift` from `packages/kastora_engine/ios/Classes/Shared/`. The app gets them through the plugin.
5. Add `receiver/index.html`, `receiver.js` and `receiver.css` to the extension's **Copy Bundle Resources**.
6. Add the Swift package `https://github.com/webrtc-sdk/Specs`, exact version `150.7871.09`, to the extension target, and embed the framework in the app. (CocoaPods trunk does not carry current builds.)
7. Add the **App Groups** capability to both targets with `group.com.kastora.app`. If you use another identifier, change `AppGroup.identifier` too.
8. Add to the app's `Info.plist`:

```xml
<key>NSLocalNetworkUsageDescription</key>
<string>Kastora sends your screen to a TV on your local network.</string>
<key>NSMicrophoneUsageDescription</key>
<string>Add your voice while casting.</string>
<key>NSBonjourServices</key>
<array>
  <string>_kastora._tcp</string>
  <string>_kastora-rx._tcp</string>
  <string>_googlecast._tcp</string>
  <string>_airplay._tcp</string>
</array>
```

For the HDMI test card, add this entry inside the existing `UIApplicationSceneManifest` → `UISceneConfigurations` dictionary:

```xml
<key>UIWindowSceneSessionRoleExternalDisplayNonInteractive</key>
<array>
  <dict>
    <key>UISceneConfigurationName</key>
    <string>External</string>
    <key>UISceneDelegateClassName</key>
    <string>KastoraExternalSceneDelegate</string>
  </dict>
</array>
```

## 3. Test the receiver without a phone

```bash
node --test tools/mock-phone/server.test.mjs
node tools/mock-phone/server.mjs
```

To try a real TV, add `--host 0.0.0.0` and open `http://<pc-ip>:8080` on it. The sender page stays limited to this PC.

## Verified on an emulator

Android 14 emulator, December 2026, with a PC browser as the receiver (reached through a TCP relay).

| Checked | Result |
| --- | --- |
| Permission prompts, capture prompt, foreground service | Works, including a second session |
| Server binds only to the chosen address | Confirmed for Wi-Fi and hotspot |
| WebRTC video in Wi-Fi mode, rotation, stop from the app | Works |
| MJPEG fallback, including the automatic switch | Works |
| Hotspot detection | Found `wlan0` at `192.168.243.249`; only that address was offered to the receiver |
| "Open hotspot settings" | Opens the system screen |
| External display detection and test card | Works with a simulated 1080p display |

## Still to check on real devices

- [ ] **H.264:** the emulator has no hardware encoder, so video used VP8. Confirm H.264 is offered and used
- [ ] Frame rate and latency, measured with a camera filming phone and TV together. Emulator figures (a few fps, sometimes over 1 s) say nothing about phones
- [ ] Android audio is audible: internal only, mic only, both, neither
- [ ] Android: stop from the notification and the system chip; lock the screen
- [ ] Android hotspot: a real TV joins, WebRTC video plays with mobile data off
- [ ] Discovery lists real TVs
- [ ] iOS: everything. Nothing on iOS has been compiled
- [ ] iOS 27: whether the broadcast extension still runs
- [ ] A real USB-C or Lightning display
- [ ] At least one real Samsung, LG and Android TV browser

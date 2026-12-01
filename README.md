# Kastora

Mirror an Android or iOS phone's screen and audio to a TV, monitor or projector, over a cable, over Wi-Fi, or over the phone's own hotspot.

## Status

| Part | State |
| --- | --- |
| TV receiver web page (`receiver/`) | Runs against the mock phone in `tools/mock-phone/` |
| Mock phone server and protocol tests | `node --test tools/mock-phone/server.test.mjs` passes (7 tests) |
| Android app (Kotlin and Dart) | Debug APK builds and casts to a PC browser from an Android 14 emulator. [What was checked](docs/SETUP.md#verified-on-an-emulator). Not yet run on a real phone or TV |
| iOS plugin and broadcast extension (Swift) | Source only. Never compiled; needs a Mac and Xcode |

`flutter analyze` reports no errors; it does flag the `material.dart` import as deprecated in Flutter 3.50.

## Read in this order

1. [Tech stack and why](docs/01-tech-stack.md)
2. [System architecture and packet flow](docs/02-architecture.md)
3. [Project folder structure](docs/03-project-structure.md)
4. Core code
   - Hotspot IP detection: [Android](packages/kastora_engine/android/src/main/kotlin/com/kastora/engine/network/NetworkInterfaces.kt), [iOS](packages/kastora_engine/ios/Classes/Shared/NetworkInterfaces.swift)
   - Local streaming server: [Android](packages/kastora_engine/android/src/main/kotlin/com/kastora/engine/network/LocalServer.kt), [iOS](ios/KastoraBroadcast/LocalServer.swift)
   - [Android MediaProjection foreground service](packages/kastora_engine/android/src/main/kotlin/com/kastora/engine/capture/CastForegroundService.kt)
   - [iOS ReplayKit broadcast extension](ios/KastoraBroadcast)
   - [HTML5 TV receiver page](receiver)
5. [OS restrictions and workarounds](docs/04-os-restrictions.md)

Also: [setup and build](docs/SETUP.md), [signaling protocol](docs/protocol.md).

## Try the TV receiver without a phone

```bash
node tools/mock-phone/server.mjs
```

Open the printed sender URL in one browser tab and the receiver URL in another, then enter the PIN.

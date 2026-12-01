# 1. Recommended tech stack

**Flutter for the interface, native Kotlin and Swift for everything that touches pixels, audio or sockets.**

| Layer | Choice |
| --- | --- |
| UI | Flutter (Material 3, light theme) |
| Bridge | A local Flutter plugin, `packages/kastora_engine`, with a method channel for commands and an event channel for status |
| Android capture | MediaProjection in a foreground service |
| Android encode and transport | libwebrtc (`io.github.webrtc-sdk:android`), which drives hardware `MediaCodec` H.264 |
| iOS capture | ReplayKit Broadcast Upload Extension (iOS 17 to 26). See the iOS 27 note below |
| iOS encode and transport | libwebrtc (`WebRTC-SDK` pod), VideoToolbox H.264 |
| Local server | A small HTTP + WebSocket server in each platform's native code, no third-party dependency |
| Fallback video | MJPEG over HTTP for TV browsers without usable WebRTC |
| TV receiver | Plain HTML, CSS and ES5 JavaScript served by the phone |
| Discovery | Android `NsdManager` plus SSDP; iOS `NWBrowser` (Bonjour) |
| Wired | Android `DisplayManager` / `Presentation`; iOS `UIScreen` and the audio route |

## Why Flutter plus native, not React Native

- The hard parts (screen capture, encoding, background services, extensions) are native in either framework. The framework only decides how the settings screens are built.
- Frames never cross the Dart bridge. Dart sends "start with these settings" and receives status once a second, so bridge speed does not affect latency.
- Flutter draws the same UI on both platforms and a local plugin keeps native code, manifest entries and dependencies in one place.
- React Native with TurboModules would work equally well. Choose it if the team already knows React.

## Why libwebrtc instead of raw MediaCodec plus a custom protocol

- It already uses the hardware encoder, and it adds congestion control, retransmission, jitter buffering and A/V sync. Writing those by hand is where mirroring apps usually gain latency.
- Smart TV browsers can play it with no install.
- The cost is binary size, and on iOS, careful memory use inside the extension.

## Latency expectations

These are design targets, **not measurements**. Nothing here has been timed on hardware.

| Path | Expected glass-to-glass |
| --- | --- |
| HDMI cable | Near zero (system mirroring) |
| WebRTC on a good 5 GHz network or hotspot | Roughly 80 to 250 ms; TV browsers are the largest variable |
| MJPEG fallback | Roughly 200 to 600 ms, lower frame rate, **no audio** |

## Three requests that need adjusting

1. **iOS engine placement.** The app is suspended once the user leaves it, so a streaming server in the app would stop. On iOS the server and WebRTC run **inside the broadcast extension**. The App Group carries settings and status, not frames.
2. **iOS 27.** Apple's SDK marks the ReplayKit broadcast classes deprecated in iOS 27 and points to ScreenCaptureKit. This repo implements ReplayKit as requested. The ScreenCaptureKit path is **not implemented yet**; see [restrictions](04-os-restrictions.md).
3. **HDMI aspect ratio.** Neither OS lets a third-party app reshape system-wide mirroring. The app detects the display, checks compatibility and can drive its own full-screen 16:9 picture while it is in the foreground.

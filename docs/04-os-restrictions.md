# 5. OS restrictions and workarounds

Checked December 2026. Items marked **verify** come from implementation experience or secondary sources and should be confirmed on real devices.

## Android 14 and later

| Restriction | Workaround in this repo |
| --- | --- |
| The capture prompt appears for every session; a grant cannot be reused | Ask on each start. The service returns `START_NOT_STICKY` |
| A foreground service of type `mediaProjection` (with its permission) must be running before the projection is created | The plugin gets consent, then starts the service, which calls `startForeground` first |
| A callback must be registered, and `createVirtualDisplay` may be called only once per projection | `ScreenCapturerAndroid` registers it; rotation calls `resize`; MJPEG taps the same frames |
| The user may share one app instead of the screen (14 QPR2 and later) | `onCapturedContentResize` resizes the stream |
| Android 15 QPR1+: a status bar chip can stop sharing, and projection ends when the screen locks | Handled as a normal stop. Tell users to keep the screen on; do not try to bypass it |
| Android 15: notification content, one-time codes and password entry are hidden from the capture | Expected. A developer option can disable this for testing only |
| `FLAG_SECURE` windows and DRM video appear black | No workaround |
| Apps can opt out of audio capture; call audio is not capturable | Video continues; the settings sheet says so |
| WebRTC records through the microphone path even when the mic is off, so the **microphone indicator shows** and the permission is needed for internal audio | The mic samples are zeroed in `AudioMixer`. Removing the indicator needs a custom audio device module |
| With phone audio and mic both on, the mic also hears the speaker | Use headphones, or turn the mic off |
| **Android 17, targeting SDK 37:** `ACCESS_LOCAL_NETWORK` is required for incoming TCP, UDP and mDNS | Stay on target 36 for now. Before moving to 37, add the manifest permission; the plugin already requests it. **Verify** hotspot behaviour, which the documentation does not cover |
| Manufacturer battery managers may kill long sessions | Foreground service and wake lock; ask users to exempt the app if needed |

### Android hotspot

- No public API turns on the normal hotspot. Open the settings screen. (`startLocalOnlyHotspot` is an alternative with a system-chosen name and password.)
- Interface names and subnets differ between vendors. The app detects them. **Verify** the name ranking in `NetworkInterfaces.kt` on each target device.
- mDNS advertising on the tethering interface is device dependent. **Verify**. The URL and PIN always work without discovery.
- Some phones switch the hotspot off when idle, and many TVs only join 2.4 GHz. Check both settings.
- A VPN, especially "block connections without VPN", can stop the TV reaching the phone.

### Android wired output

- There is no API that says whether a phone supports USB-C DisplayPort Alt Mode. Many mid-range phones do not. The compatibility check relies on evidence (a display appears, or a USB billboard device reports failure).
- DisplayLink adapters need Synaptics' DisplayLink Presenter app, which uses screen capture, so Kastora cannot cast at the same time.
- Some newer devices offer a desktop mode on external displays in place of mirroring. The choice is in system settings.
- A `Presentation` lives only while Kastora is visible. Drawing over other apps would need the overlay permission and is not implemented.

## iOS 17 to 26

| Restriction | Workaround in this repo |
| --- | --- |
| Only the user can start a system-wide broadcast | The app presses the button inside `RPSystemBroadcastPickerView`. That is undocumented; fall back to showing the picker view if it breaks |
| The app is suspended in the background | Server, signaling and WebRTC run in the extension |
| The extension is killed at about 50 MB of memory (**verify**; Apple publishes no figure) | Never queue frames, scale down, one viewer, default to 720p. Test 1080p at 60 fps carefully |
| An extension can only end itself with an error alert | "Stop casting" sends a Darwin notification; the alert says casting stopped |
| Locking the phone ends or pauses the broadcast | Keep the screen on |
| No frames while the screen is still | The last frame is repeated every second or so |
| Local network access needs user permission | The app browses Bonjour before the first broadcast, which raises the prompt |
| SSDP multicast needs an Apple-granted entitlement | Bonjour only on iOS |
| Protected video, and some apps' audio, are not captured | No workaround |

### iOS hotspot

- Apps cannot turn on Personal Hotspot, and the option depends on the carrier plan allowing it.
- The `bridge100` interface typically appears only after a client joins (**verify**). Connect the TV first.
- Enable **Maximize Compatibility** for 2.4 GHz TVs.
- The address is normally in `172.20.10.0/28`, but the app reads it rather than assuming.
- Streaming uses no mobile data, but the TV may use it for its own traffic.

### iOS wired output

- Video over USB-C: iPhone 15 models, iPhone 16 and 17 models except the e variants, and iPhone 18 Pro and iPhone Duo. iPhone Air is not on Apple's list. See [Apple's article](https://support.apple.com/en-us/105099).
- Lightning iPhones need Apple's Lightning Digital AV Adapter.
- DisplayLink does not work on iPhone.
- iOS decides how the mirrored picture is shaped. The app can only show its own window while in front.

## iOS 27: act on this before shipping

Apple's SDK marks [`RPBroadcastSampleHandler`](https://developer.apple.com/documentation/replaykit/rpbroadcastsamplehandler) and `RPSystemBroadcastPickerView` deprecated in iOS 27. The replacement is [ScreenCaptureKit](https://developer.apple.com/documentation/screencapturekit), new to iOS in version 27: the app itself captures through `SCContentSharingPicker` and needs a screen-recording usage description and a background mode, with no extension.

- Reports differ on whether broadcast extensions still work on current iOS 27 releases. **Test on an iOS 27 device first.**
- **This repo does not implement ScreenCaptureKit.** The planned shape: for iOS 27+, move `BroadcastStreamer`, `LocalServer` and `SignalingHub` into the app and feed them from an `SCStream`; keep the extension for iOS 17 to 26. See [LiveKit's notes](https://github.com/livekit/client-sdk-swift/blob/main/Docs/ios-screen-sharing.md) on a working approach.
- Apps built with the iOS 27 SDK must use the `UIScene` lifecycle. Use a Flutter release that supports it.

## Smart TV browsers

- WebRTC support varies by model and year. The receiver falls back to MJPEG after 10 seconds without a picture.
- Many TVs decode H.264 reliably but not every codec; H.264 is preferred. On Android it is offered only when the phone has a hardware H.264 encoder, otherwise VP8 is used (seen on the emulator).
- Browsers often block autoplay with sound. The receiver starts muted and offers a button.
- Some TVs have no browser. Use HDMI, or a companion receiver app (not part of this repo yet).
- Discovery only lists nearby devices. A phone cannot open a web page on an arbitrary TV.

## Sources

- [Android local network permission](https://developer.android.com/privacy-and-security/local-network-permission)
- [Android 15 behaviour changes](https://developer.android.com/about/versions/15/behavior-changes-all)
- [ReplayKit](https://developer.apple.com/documentation/replaykit) and [ScreenCaptureKit](https://developer.apple.com/documentation/screencapturekit)
- [iPhone USB-C and displays](https://support.apple.com/en-us/105099)

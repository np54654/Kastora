# 2. System architecture and packet flow

## Components

```
Flutter UI ── method channel (commands) ──▶ Native engine
Flutter UI ◀─ event channel (status) ───── Native engine

Android engine (foreground service, app process)
  MediaProjection → VirtualDisplay → libwebrtc → H.264 / Opus
  LocalServer (HTTP + WebSocket + MJPEG) ── SignalingHub (PIN, one viewer)

iOS engine (broadcast extension process)
  ReplayKit sample buffers → libwebrtc → H.264 / Opus
  LocalServer + SignalingHub
  App ⇄ extension: App Group defaults (settings, status) + Darwin notifications (changed, stop)
```

The phone is always the server **and** the WebRTC sender. There is no cloud, no STUN and no TURN: both ends are on the same subnet, so only host candidates are used.

## Mode A: HDMI cable

1. The OS negotiates DisplayPort Alt Mode (USB-C) or talks to the Lightning AV adapter.
2. The engine hears about the new display (`DisplayManager.DisplayListener`; `UIScreen.didConnectNotification`).
3. The OS mirrors the phone screen and routes audio over HDMI. **No app code is in the pixel path.**
4. The app shows the display's resolution and refresh rate. "Show test card" draws a full-screen picture on the TV to check scaling while the app is open.
5. If no display appears, the compatibility check explains what is known (see restrictions).

## Mode B: Wi-Fi

1. The engine reads the IPv4 address of the Wi-Fi (or Ethernet) interface.
2. The user starts casting and grants the capture prompt. The server binds to that address, port 8080 (next free port up to 8089).
3. The phone advertises `_kastora._tcp` and browses for receivers.
4. TV browser: `GET /` returns the receiver page.
5. TV opens `WS /ws` and sends `hello` with the PIN.
6. Phone checks the PIN, replies `welcome`, creates a peer connection and sends `offer`.
7. TV replies `answer`; both sides trickle `candidate`.
8. ICE picks the direct host pair. DTLS handshake derives SRTP keys.

Video packet path:

```
screen pixels
 → VirtualDisplay surface (Android) / CVPixelBuffer (iOS)
 → scale to 720p or 1080p, drop to 30 or 60 fps
 → hardware H.264 encoder
 → RTP packets → SRTP → UDP → Wi-Fi router → TV
 → jitter buffer → TV hardware decoder → <video>
```

Audio packet path:

```
Android: AudioPlaybackCapture (app audio) + AudioRecord (mic) → mixed in AudioMixer
iOS:     ReplayKit .audioApp + .audioMic → mixed in BroadcastAudioDevice
 → Opus → SRTP → UDP → TV
```

Feedback path: TV sends RTCP (loss, bandwidth) to the phone, which adapts the bitrate. The TV also sends a `stats` message once a second, which drives the latency figure in the phone's banner.

## Mode C: Hotspot direct cast

```
┌──────────── Phone ────────────┐          ┌──── Smart TV ────┐
│ capture → encoder → WebRTC    │  Wi-Fi   │ browser          │
│ server bound to hotspot IP    │◀────────▶│ http://IP:8080   │
│ interface ap0 / wlan1 / bridge│          │                  │
└──────── cellular (unused) ────┘          └──────────────────┘
```

1. User turns on the hotspot. Apps cannot do this for them; Android can open the settings screen.
2. TV joins the hotspot as an ordinary Wi-Fi client and gets a DHCP address from the phone.
3. The engine finds the hotspot interface:
   - List IPv4 interfaces that are up and not loopback or point-to-point.
   - **Android:** discard any interface that belongs to a `ConnectivityManager` network (Wi-Fi client, cellular, VPN). A tethering interface is not one of those. Rank the rest by name (`ap`, `softap`, `swlan`, `wlan`).
   - **iOS:** take the `bridge*` interface (normally `bridge100`, `172.20.10.1`). It typically appears only after a device has joined.
4. The address is **read, never assumed**. `192.168.43.1` was the old Android default; newer versions can pick another subnet.
5. The server binds to that address only, so it is not reachable from cellular or other networks.
6. The phone shows the URL in large type, the PIN, and a QR code containing both.
7. Signaling and media follow Mode B steps 4 to 8, but packets go phone → TV directly with no router.
8. WebRTC's network monitor is disabled, because on Android it only reports `ConnectivityManager` networks and would miss the hotspot interface. ICE then enumerates interfaces itself, and the engine sends only candidates on the bound address.
9. No packet needs the internet. Mobile data can be off. If it is on, the **TV** may use it for its own updates and apps.

## Fallback: MJPEG

1. If the TV has no WebRTC, or no picture arrives within 10 seconds, the receiver reconnects with `transport: "mjpeg"`.
2. It loads `GET /stream.mjpg?token=…` in an `<img>`.
3. The engine converts captured frames to JPEG at up to 12 fps, only while such a viewer is connected.
4. TCP delivers them. A slow TV causes frames to be dropped at the phone, not queued. No audio.

## Security model

- A 4-digit PIN is generated for every session. Five wrong tries lock that address for 60 seconds; 20 wrong tries in a session block all further attempts until casting restarts.
- One viewer at a time. A new connection from the same address replaces the old one.
- WebRTC media is encrypted. The **web page, signaling and MJPEG stream are plain HTTP**: someone able to intercept traffic on the network could read the PIN or tamper with signaling. Use a trusted network or the hotspot (with a strong password).

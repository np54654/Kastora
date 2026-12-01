# Signaling protocol (version 1)

Implemented three times: `SignalingHub.kt`, `SignalingHub.swift`, and `tools/mock-phone/hub.mjs`. Change all three and `receiver/receiver.js` together.

## HTTP (port 8080 to 8089)

| Route | Response |
| --- | --- |
| `GET /`, `/receiver.js`, `/receiver.css` | The receiver page |
| `GET /api/info` | `{"app":"Kastora","protocol":1,"name":"<device name>"}` |
| `GET /stream.mjpg?token=T` | `multipart/x-mixed-replace; boundary=kastora`; 403 without the current token |
| `GET /ws` | WebSocket upgrade. 403 if an `Origin` header does not match `Host` |

## WebSocket messages

JSON text frames. Maximum 256 KB.

### TV to phone

| type | fields | notes |
| --- | --- | --- |
| `hello` | `pin`, `name`, `transport` (`webrtc` or `mjpeg`) | Must be first |
| `answer` | `sdp` | |
| `candidate` | `candidate`, `sdpMid`, `sdpMLineIndex` | |
| `ping` | `t` | Sent every 2 s; the phone closes sockets idle for 30 s |
| `stats` | `latencyMs`, `width`, `height`, `fps` | Once a second |

### Phone to TV

| type | fields |
| --- | --- |
| `welcome` | `token`, `transport`, `settings` (`width`, `height`, `fps`, `audio`) |
| `offer` | `sdp` |
| `candidate` | `candidate`, `sdpMid`, `sdpMLineIndex` |
| `pong` | `t` |
| `error` | `code`: `bad_pin`, `locked`, `busy`, `protocol`. The phone then closes |
| `bye` | `reason`: `stopped`, `replaced`. The phone then closes |

## Latency figure

An **estimate**, computed on the TV: half the network round trip, plus the average jitter-buffer delay and decode time over the last second. It does not include capture, encode or the TV panel. For MJPEG it is only half the round trip.

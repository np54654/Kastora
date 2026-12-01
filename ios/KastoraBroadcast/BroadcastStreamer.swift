// ReplayKit frames → VideoToolbox H.264 (through libwebrtc) → one WebRTC viewer.
// The extension has a hard memory limit of about 50 MB, so frames are never queued.
import CoreImage
import Foundation
import ImageIO
import ReplayKit
import WebRTC

final class BroadcastStreamer: NSObject {
    var onSignal: (([String: Any]) -> Void)?
    var onJpegFrame: ((Data) -> Void)?
    var onSizeChanged: ((Int, Int) -> Void)?

    let audio: BroadcastAudioDevice?

    private let config: CastConfig
    private let localIP: String
    private let rtc = DispatchQueue(label: "com.kastora.rtc")
    private let factory: RTCPeerConnectionFactory
    private let videoSource: RTCVideoSource
    private let videoTrack: RTCVideoTrack
    private let audioTrack: RTCAudioTrack?
    private let capturer: RTCVideoCapturer

    private var peer: RTCPeerConnection?
    private var pendingCandidates: [RTCIceCandidate] = []
    private var remoteReady = false

    // Guarded by `videoLock`: written by ReplayKit's thread and the heartbeat.
    private let videoLock = NSLock()
    private var lastBuffer: CVPixelBuffer?
    private var lastRotation = RTCVideoRotation._0
    private var lastSentNs: Int64 = 0
    private var lastJpegNs: Int64 = 0
    private var outputSize = (width: 0, height: 0)
    private var jpegWanted = false

    private let jpegQueue = DispatchQueue(label: "com.kastora.jpeg")
    private var jpegBusy = false
    private lazy var imageContext = CIContext(options: [.cacheIntermediates: false])

    var wantsJpeg: Bool {
        get { videoLock.withLock { jpegWanted } }
        set { videoLock.withLock { jpegWanted = newValue } }
    }

    init(config: CastConfig, localIP: String) {
        self.config = config
        self.localIP = localIP

        let encoders = RTCDefaultVideoEncoderFactory()
        if let h264 = RTCDefaultVideoEncoderFactory.supportedCodecs().first(where: { $0.name == "H264" }) {
            encoders.preferredCodec = h264
        }
        let decoders = RTCDefaultVideoDecoderFactory()

        // Locals first: Swift forbids reading own properties before super.init().
        let device: BroadcastAudioDevice? = config.internalAudio || config.mic
            ? BroadcastAudioDevice(useAppAudio: config.internalAudio, useMicrophone: config.mic)
            : nil
        let peers = device.map {
            RTCPeerConnectionFactory(encoderFactory: encoders, decoderFactory: decoders, audioDevice: $0)
        } ?? RTCPeerConnectionFactory(encoderFactory: encoders, decoderFactory: decoders)

        // Let ICE list interfaces itself so the hotspot bridge is included.
        let options = RTCPeerConnectionFactoryOptions()
        options.disableNetworkMonitor = true
        peers.setOptions(options)

        let source = peers.videoSource(forScreenCast: true)
        audio = device
        factory = peers
        videoSource = source
        capturer = RTCVideoCapturer(delegate: source)
        videoTrack = peers.videoTrack(with: source, trackId: "screen")
        audioTrack = device == nil
            ? nil
            : peers.audioTrack(with: peers.audioSource(with: nil), trackId: "audio")
        super.init()
    }

    // MARK: - Video

    func push(video sample: CMSampleBuffer) {
        guard let pixels = CMSampleBufferGetImageBuffer(sample) else { return }
        let seconds = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sample))
        let timeNs = Int64(seconds * 1_000_000_000)
        let orientation = (CMGetAttachment(sample, key: RPVideoSampleOrientationKey as CFString,
                                           attachmentModeOut: nil) as? NSNumber)
            .flatMap { CGImagePropertyOrientation(rawValue: $0.uint32Value) } ?? .up

        videoLock.lock()
        // ReplayKit delivers up to the screen refresh rate; drop to the chosen rate.
        let interval = Int64(900_000_000 / config.fps)
        guard timeNs - lastSentNs >= interval else { return videoLock.unlock() }
        lastSentNs = timeNs
        lastBuffer = pixels
        switch orientation {
        case .down: lastRotation = ._180
        case .left: lastRotation = ._90
        case .right: lastRotation = ._270
        default: lastRotation = ._0
        }
        let rotation = lastRotation
        let size = scaled(width: CVPixelBufferGetWidth(pixels), height: CVPixelBufferGetHeight(pixels))
        let resized = size != outputSize
        outputSize = size
        let encodeJpeg = jpegWanted && !jpegBusy && timeNs - lastJpegNs >= 100_000_000
        if encodeJpeg {
            jpegBusy = true
            lastJpegNs = timeNs
        }
        videoLock.unlock()

        if resized {
            videoSource.adaptOutputFormat(toWidth: Int32(size.width), height: Int32(size.height), fps: Int32(config.fps))
            let turned = rotation == ._90 || rotation == ._270
            onSizeChanged?(turned ? size.height : size.width, turned ? size.width : size.height)
        }
        send(pixels, rotation: rotation, timeNs: timeNs)
        if encodeJpeg { encode(pixels, orientation: orientation, size: size) }
    }

    /// ReplayKit stops sending frames while the screen is still. Repeating the last one
    /// gives a newly connected viewer a picture.
    func repeatLastFrameIfIdle() {
        let now = Int64(CMTimeGetSeconds(CMClockGetTime(CMClockGetHostTimeClock())) * 1_000_000_000)
        let frame: (CVPixelBuffer, RTCVideoRotation)? = videoLock.withLock {
            guard let buffer = lastBuffer, now - lastSentNs > 1_000_000_000 else { return nil }
            lastSentNs = now
            return (buffer, lastRotation)
        }
        if let frame { send(frame.0, rotation: frame.1, timeNs: now) }
    }

    private func send(_ pixels: CVPixelBuffer, rotation: RTCVideoRotation, timeNs: Int64) {
        let frame = RTCVideoFrame(buffer: RTCCVPixelBuffer(pixelBuffer: pixels),
                                  rotation: rotation, timeStampNs: timeNs)
        videoSource.capturer(capturer, didCapture: frame)
    }

    /// Fits inside the 16:9 box of the chosen quality, in multiples of 8.
    private func scaled(width: Int, height: Int) -> (width: Int, height: Int) {
        let long = Double(max(width, height)), short = Double(min(width, height))
        let box = Double(config.shortSide)
        let scale = min(1, box / short, box * 16 / 9 / long)
        func align(_ value: Int) -> Int { max(16, Int(Double(value) * scale) / 8 * 8) }
        return (align(width), align(height))
    }

    private func encode(_ pixels: CVPixelBuffer, orientation: CGImagePropertyOrientation,
                        size: (width: Int, height: Int)) {
        jpegQueue.async { [weak self] in
            guard let self else { return }
            defer { self.videoLock.withLock { self.jpegBusy = false } }
            autoreleasepool {
                let scale = CGFloat(size.width) / CGFloat(CVPixelBufferGetWidth(pixels))
                let image = CIImage(cvPixelBuffer: pixels)
                    .transformed(by: CGAffineTransform(scaleX: scale, y: scale))
                    .oriented(orientation)
                let quality = CIImageRepresentationOption(
                    rawValue: kCGImageDestinationLossyCompressionQuality as String)
                if let data = self.imageContext.jpegRepresentation(
                    of: image, colorSpace: CGColorSpaceCreateDeviceRGB(), options: [quality: 0.6]) {
                    self.onJpegFrame?(data)
                }
            }
        }
    }

    // MARK: - Peer connection

    func connectViewer() {
        rtc.async { [self] in
            closePeer()
            let configuration = RTCConfiguration()
            configuration.sdpSemantics = .unifiedPlan
            configuration.iceServers = [] // same subnet: host candidates only
            let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
            guard let connection = factory.peerConnection(
                with: configuration, constraints: constraints, delegate: self) else { return }
            peer = connection

            let sendOnly = RTCRtpTransceiverInit()
            sendOnly.direction = .sendOnly
            sendOnly.streamIds = ["kastora"]
            if let video = connection.addTransceiver(with: videoTrack, init: sendOnly) {
                limit(video.sender)
            }
            if let audioTrack {
                _ = connection.addTransceiver(with: audioTrack, init: sendOnly)
            }
            connection.setBweMinBitrateBps(
                NSNumber(value: 300_000),
                currentBitrateBps: NSNumber(value: min(config.bitrateKbps, 4000) * 1000),
                maxBitrateBps: NSNumber(value: config.bitrateKbps * 1000))

            connection.offer(for: constraints) { [weak self] offer, _ in
                guard let offer else { return }
                connection.setLocalDescription(offer) { error in
                    if error == nil { self?.onSignal?(["type": "offer", "sdp": offer.sdp]) }
                }
            }
        }
    }

    func setAnswer(_ sdp: String) {
        rtc.async { [self] in
            guard let connection = peer else { return }
            connection.setRemoteDescription(RTCSessionDescription(type: .answer, sdp: sdp)) { [weak self] error in
                guard error == nil else { return }
                self?.rtc.async {
                    guard let self, self.peer === connection else { return }
                    self.remoteReady = true
                    self.pendingCandidates.forEach { connection.add($0) { _ in } }
                    self.pendingCandidates = []
                }
            }
        }
    }

    func addCandidate(_ candidate: String, sdpMid: String, sdpMLineIndex: Int32) {
        rtc.async { [self] in
            let ice = RTCIceCandidate(sdp: candidate, sdpMLineIndex: sdpMLineIndex, sdpMid: sdpMid)
            if let connection = peer, remoteReady {
                connection.add(ice) { _ in }
            } else {
                pendingCandidates.append(ice)
            }
        }
    }

    func disconnectViewer() {
        rtc.async { [self] in closePeer() }
    }

    func close() {
        rtc.sync { closePeer() }
        videoLock.withLock { lastBuffer = nil }
    }

    private func closePeer() {
        peer?.close()
        peer = nil
        pendingCandidates = []
        remoteReady = false
    }

    private func limit(_ sender: RTCRtpSender) {
        let parameters = sender.parameters
        for encoding in parameters.encodings {
            encoding.maxBitrateBps = NSNumber(value: config.bitrateKbps * 1000)
            encoding.maxFramerate = NSNumber(value: config.fps)
        }
        sender.parameters = parameters
    }
}

extension BroadcastStreamer: RTCPeerConnectionDelegate {
    func peerConnection(_ peerConnection: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {
        // Offer only the address we serve on, never cellular or VPN addresses.
        let fields = candidate.sdp.split(separator: " ")
        guard fields.count > 4, fields[4] == localIP else { return }
        onSignal?(["type": "candidate", "candidate": candidate.sdp,
                   "sdpMid": candidate.sdpMid ?? "", "sdpMLineIndex": Int(candidate.sdpMLineIndex)])
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didChange stateChanged: RTCSignalingState) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didAdd stream: RTCMediaStream) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove stream: RTCMediaStream) {}
    func peerConnectionShouldNegotiate(_ peerConnection: RTCPeerConnection) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceConnectionState) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceGatheringState) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {}
}

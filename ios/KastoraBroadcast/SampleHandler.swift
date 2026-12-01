// Entry point of the broadcast upload extension. The whole casting engine runs here,
// because iOS suspends the app as soon as the user switches to something else.
//
// ReplayKit broadcast APIs are marked deprecated in iOS 27; see docs/04-os-restrictions.md.
import ReplayKit
import UIKit

final class SampleHandler: RPBroadcastSampleHandler {
    private let queue = DispatchQueue(label: "com.kastora.cast")
    private let hub = SignalingHub()
    private var config = CastConfig.fallback
    private var address: LocalAddress?
    private var server: LocalServer?
    private var streamer: BroadcastStreamer?
    private var stopObserver: DarwinObserver?
    private var heartbeat: DispatchSourceTimer?
    private var status = CastStatus(state: "starting")

    override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        config = AppGroup.loadConfig() ?? .fallback
        status.mode = config.mode
        publishStatus()

        guard let local = NetworkInterfaces.find(mode: config.mode) else {
            return fail(config.mode == "hotspot"
                ? "No hotspot found. Turn on Personal Hotspot, connect the TV to it, then start again."
                : "Not connected to Wi-Fi.")
        }
        address = local

        let streamer = BroadcastStreamer(config: config, localIP: local.ip)
        self.streamer = streamer
        streamer.onSignal = { [weak self] message in
            self?.queue.async { self?.hub.sendToViewer(message) }
        }
        streamer.onJpegFrame = { [weak self] frame in
            self?.queue.async { self?.server?.publish(frame: frame) }
        }
        streamer.onSizeChanged = { [weak self] width, height in
            self?.queue.async {
                self?.status.width = width
                self?.status.height = height
                self?.publishStatus()
            }
        }

        hub.delegate = self
        hub.settings = { [weak self] in
            guard let self else { return [:] }
            return ["width": self.status.width, "height": self.status.height,
                    "fps": self.config.fps, "audio": self.config.internalAudio || self.config.mic]
        }

        let server = LocalServer(
            ip: local.ip, deviceName: UIDevice.current.name, hub: hub, queue: queue,
            asset: { name in
                // The receiver files are resources of this extension target.
                let url = Bundle(for: SampleHandler.self).url(forResource: name, withExtension: nil)
                return url.flatMap { try? Data(contentsOf: $0) }
            })
        self.server = server

        queue.async {
            server.start { [weak self] result in
                guard let self else { return }
                switch result {
                case .success(let port):
                    self.status.state = "waiting"
                    self.status.url = "http://\(local.ip):\(port)"
                    self.status.pin = self.hub.pin
                    self.status.interfaceName = local.interfaceName
                    self.status.fps = self.config.fps
                    self.publishStatus()
                case .failure(let error):
                    self.fail("The local server could not start: \(error.localizedDescription)")
                }
            }
        }

        stopObserver = DarwinObserver(.stopRequested) { [weak self] in
            self?.queue.async { self?.fail("Casting stopped from Kastora.", isError: false) }
        }
        startHeartbeat()
    }

    override func processSampleBuffer(_ sampleBuffer: CMSampleBuffer, with sampleBufferType: RPSampleBufferType) {
        guard let streamer, CMSampleBufferDataIsReady(sampleBuffer) else { return }
        switch sampleBufferType {
        case .video:
            streamer.push(video: sampleBuffer)
        case .audioApp:
            streamer.audio?.push(sampleBuffer, source: .app)
        case .audioMic:
            streamer.audio?.push(sampleBuffer, source: .microphone)
        @unknown default:
            break
        }
    }

    override func broadcastFinished() {
        shutDown()
        AppGroup.save(status: CastStatus())
        // The process may exit as soon as this returns; let the TV hear "bye" first.
        Thread.sleep(forTimeInterval: 0.2)
    }

    private func startHeartbeat() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 2, repeating: 2)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            if NetworkInterfaces.find(mode: self.config.mode) != self.address {
                return self.fail("The network changed. Start casting again.")
            }
            self.streamer?.repeatLastFrameIfIdle()
            self.publishStatus()
        }
        timer.resume()
        heartbeat = timer
    }

    private func publishStatus() {
        status.updatedAt = Date().timeIntervalSince1970
        AppGroup.save(status: status)
    }

    /// The only way an extension can end its own broadcast. iOS shows `reason` in an alert.
    private func fail(_ reason: String, isError: Bool = true) {
        var final = CastStatus(state: isError ? "error" : "idle")
        final.mode = config.mode
        final.message = isError ? reason : nil
        shutDown()
        AppGroup.save(status: final)
        finishBroadcastWithError(NSError(
            domain: "com.kastora.broadcast", code: 1,
            userInfo: [NSLocalizedFailureReasonErrorKey: reason]))
    }

    private func shutDown() {
        stopObserver = nil
        heartbeat?.cancel()
        heartbeat = nil
        // `streamer` stays set: ReplayKit's thread may still be reading it.
        let hub = self.hub, server = self.server, streamer = self.streamer
        self.server = nil
        queue.async {
            hub.delegate = nil // keep the final status from being overwritten
            hub.stop()
            // Let the "bye" message leave before the sockets close.
            self.queue.asyncAfter(deadline: .now() + 0.1) {
                server?.stop()
                streamer?.close()
            }
        }
    }
}

extension SampleHandler: SignalingDelegate {
    func viewerJoined(transport: String, name: String) {
        if transport == "webrtc" {
            streamer?.connectViewer()
        } else {
            streamer?.disconnectViewer()
            streamer?.wantsJpeg = true
        }
        status.state = "streaming"
        status.viewer = name
        publishStatus()
    }

    func viewerAnswer(sdp: String) {
        streamer?.setAnswer(sdp)
    }

    func viewerCandidate(_ candidate: String, sdpMid: String, sdpMLineIndex: Int32) {
        streamer?.addCandidate(candidate, sdpMid: sdpMid, sdpMLineIndex: sdpMLineIndex)
    }

    func viewerStats(latencyMs: Int?, width: Int, height: Int, fps: Int) {
        status.latencyMs = latencyMs
        status.width = width
        status.height = height
        status.fps = fps
        publishStatus()
    }

    func viewerLeft() {
        streamer?.disconnectViewer()
        streamer?.wantsJpeg = false
        server?.endStreams()
        guard status.state == "streaming" else { return }
        status.state = "waiting"
        status.viewer = nil
        status.latencyMs = nil
        publishStatus()
    }
}

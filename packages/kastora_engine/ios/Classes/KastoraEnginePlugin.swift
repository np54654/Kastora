// App side of the iOS engine: starts and stops the broadcast extension and mirrors
// its status to Flutter. No video passes through this process.
import AVFoundation
import Flutter
import ReplayKit
import UIKit

public class KastoraEnginePlugin: NSObject, FlutterPlugin, FlutterStreamHandler {
    private static let staleAfter: TimeInterval = 8

    private var sink: FlutterEventSink?
    private var statusObserver: DarwinObserver?
    private var poll: Timer?
    private let displays = ExternalDisplays()
    private let discovery = Discovery()

    public static func register(with registrar: FlutterPluginRegistrar) {
        let plugin = KastoraEnginePlugin()
        let methods = FlutterMethodChannel(name: "kastora/engine", binaryMessenger: registrar.messenger())
        registrar.addMethodCallDelegate(plugin, channel: methods)
        FlutterEventChannel(name: "kastora/events", binaryMessenger: registrar.messenger())
            .setStreamHandler(plugin)
    }

    public func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
        sink = events
        statusObserver = DarwinObserver(.statusChanged) { [weak self] in
            DispatchQueue.main.async { self?.emitStatus() }
        }
        // Also poll: a killed extension sends no notification.
        poll = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.emitStatus() }
        displays.start { [weak self] report in self?.sink?(report) }
        emitStatus()
        events(displays.report())
        return nil
    }

    public func onCancel(withArguments arguments: Any?) -> FlutterError? {
        poll?.invalidate()
        statusObserver = nil
        displays.stop()
        discovery.stop()
        sink = nil
        return nil
    }

    public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        let arguments = call.arguments as? [String: Any] ?? [:]
        switch call.method {
        case "getNetwork":
            let local = NetworkInterfaces.find(mode: arguments["mode"] as? String ?? "wifi")
            result(local.map { ["ip": $0.ip, "interfaceName": $0.interfaceName] })
        case "startCast":
            startCast(arguments, result: result)
        case "stopCast":
            AppGroup.post(.stopRequested)
            result(nil)
        case "openHotspotSettings":
            result(FlutterError(
                code: "unsupported",
                message: "Open Settings, then Personal Hotspot, and turn it on.", details: nil))
        case "getDisplayReport":
            result(displays.report())
        case "showTestCard":
            result(displays.showTestCard(arguments["show"] as? Bool ?? false))
        case "startDiscovery":
            discovery.start { [weak self] devices in self?.sink?(["type": "devices", "devices": devices]) }
            result(nil)
        case "stopDiscovery":
            discovery.stop()
            result(nil)
        default:
            result(FlutterMethodNotImplemented)
        }
    }

    private func startCast(_ arguments: [String: Any], result: @escaping FlutterResult) {
        guard AppGroup.isAvailable else {
            return result(FlutterError(
                code: "app_group", message: "The App Group is not configured for this build.", details: nil))
        }
        let config = CastConfig(
            mode: arguments["mode"] as? String ?? "wifi",
            shortSide: arguments["shortSide"] as? Int ?? 720,
            fps: arguments["fps"] as? Int ?? 30,
            bitrateKbps: arguments["bitrateKbps"] as? Int ?? 4000,
            internalAudio: arguments["internalAudio"] as? Bool ?? true,
            mic: arguments["mic"] as? Bool ?? false)
        AppGroup.save(config: config)
        AppGroup.save(status: CastStatus())

        let showPicker = { [weak self] in
            DispatchQueue.main.async {
                self?.showBroadcastPicker(microphone: config.mic)
                result(nil)
            }
        }
        if config.mic {
            AVAudioApplication.requestRecordPermission { _ in showPicker() }
        } else {
            showPicker()
        }
    }

    /// iOS lets only the user start a system broadcast. This opens the system sheet by
    /// pressing the picker's internal button, which is not a documented API: if it stops
    /// working, place the RPSystemBroadcastPickerView in the UI as a platform view.
    private func showBroadcastPicker(microphone: Bool) {
        let picker = RPSystemBroadcastPickerView(frame: CGRect(x: 0, y: 0, width: 44, height: 44))
        picker.preferredExtension = (Bundle.main.bundleIdentifier ?? "") + ".broadcast"
        picker.showsMicrophoneButton = microphone
        picker.subviews.compactMap { $0 as? UIButton }.first?.sendActions(for: .touchUpInside)
    }

    private func emitStatus() {
        var status = AppGroup.loadStatus()
        let live = ["starting", "waiting", "streaming"].contains(status.state)
        if live && Date().timeIntervalSince1970 - status.updatedAt > Self.staleAfter {
            status = CastStatus(state: "error")
            status.message = "The broadcast ended unexpectedly. iOS may have stopped it for using too much memory."
        }
        let fields: [String: Any?] = [
            "type": "status", "state": status.state, "mode": status.mode, "url": status.url,
            "pin": status.pin, "interfaceName": status.interfaceName, "width": status.width,
            "height": status.height, "fps": status.fps, "latencyMs": status.latencyMs,
            "viewer": status.viewer, "message": status.message,
        ]
        sink?(fields.compactMapValues { $0 })
    }
}

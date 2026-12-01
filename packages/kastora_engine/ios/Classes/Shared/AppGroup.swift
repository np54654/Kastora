// Compiled into BOTH the app (through this pod) and the broadcast extension.
// The two processes share settings and status here. Video never crosses between them.
import Foundation

public struct CastConfig: Codable {
    public var mode: String
    public var shortSide: Int
    public var fps: Int
    public var bitrateKbps: Int
    public var internalAudio: Bool
    public var mic: Bool

    public static let fallback = CastConfig(
        mode: "wifi", shortSide: 720, fps: 30, bitrateKbps: 4000, internalAudio: true, mic: false)

    public init(mode: String, shortSide: Int, fps: Int, bitrateKbps: Int, internalAudio: Bool, mic: Bool) {
        self.mode = mode == "hotspot" ? "hotspot" : "wifi"
        self.shortSide = shortSide == 1080 ? 1080 : 720
        self.fps = fps == 60 ? 60 : 30
        self.bitrateKbps = min(max(bitrateKbps, 1000), 20000)
        self.internalAudio = internalAudio
        self.mic = mic
    }
}

public struct CastStatus: Codable {
    public var state = "idle" // idle, starting, waiting, streaming, error
    public var mode: String?
    public var url: String?
    public var pin: String?
    public var interfaceName: String?
    public var width = 0
    public var height = 0
    public var fps = 0
    public var latencyMs: Int?
    public var viewer: String?
    public var message: String?
    /// The extension refreshes this every 2 s. A stale value means it was killed.
    public var updatedAt = Date().timeIntervalSince1970

    public init(state: String = "idle") {
        self.state = state
    }
}

public enum AppGroup {
    /// Must match the App Group capability of both targets.
    public static let identifier = "group.com.kastora.app"

    private static var defaults: UserDefaults? { UserDefaults(suiteName: identifier) }

    public static var isAvailable: Bool {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: identifier) != nil
    }

    public static func save(config: CastConfig) { save(config, key: "config") }
    public static func loadConfig() -> CastConfig? { load(key: "config") }

    public static func save(status: CastStatus) {
        save(status, key: "status")
        post(.statusChanged)
    }

    public static func loadStatus() -> CastStatus { load(key: "status") ?? CastStatus() }

    private static func save<T: Encodable>(_ value: T, key: String) {
        defaults?.set(try? JSONEncoder().encode(value), forKey: key)
    }

    private static func load<T: Decodable>(key: String) -> T? {
        guard let data = defaults?.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }

    // MARK: - Cross-process notifications

    public enum Signal: String {
        case statusChanged = "com.kastora.status"
        case stopRequested = "com.kastora.stop"
    }

    public static func post(_ signal: Signal) {
        CFNotificationCenterPostNotification(
            CFNotificationCenterGetDarwinNotifyCenter(),
            CFNotificationName(signal.rawValue as CFString), nil, nil, true)
    }
}

/// Darwin notifications carry no data; they only say "look at the App Group again".
public final class DarwinObserver {
    private let handler: () -> Void

    public init(_ signal: AppGroup.Signal, handler: @escaping () -> Void) {
        self.handler = handler
        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(),
            Unmanaged.passUnretained(self).toOpaque(),
            { _, observer, _, _, _ in
                guard let observer else { return }
                Unmanaged<DarwinObserver>.fromOpaque(observer).takeUnretainedValue().handler()
            },
            signal.rawValue as CFString, nil, .deliverImmediately)
    }

    deinit {
        CFNotificationCenterRemoveEveryObserver(
            CFNotificationCenterGetDarwinNotifyCenter(), Unmanaged.passUnretained(self).toOpaque())
    }
}

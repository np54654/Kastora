// Wired mode. iOS mirrors to an external display on its own; the app can observe it
// and, while in the foreground, replace the mirror with its own full-screen window.
import AVFoundation
import UIKit

/// Declared in Info.plist for the external-display scene role (see docs/SETUP.md).
/// With no window attached, the system keeps mirroring the phone.
@objc(KastoraExternalSceneDelegate)
final class ExternalSceneDelegate: UIResponder, UIWindowSceneDelegate {
    static weak var scene: UIWindowScene?
    static let changed = Notification.Name("KastoraExternalSceneChanged")

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession,
               options connectionOptions: UIScene.ConnectionOptions) {
        Self.scene = scene as? UIWindowScene
        NotificationCenter.default.post(name: Self.changed, object: nil)
    }

    func sceneDidDisconnect(_ scene: UIScene) {
        Self.scene = nil
        NotificationCenter.default.post(name: Self.changed, object: nil)
    }
}

final class ExternalDisplays {
    private var observers: [NSObjectProtocol] = []
    private var testCard: UIWindow?

    func start(onChange: @escaping ([String: Any]) -> Void) {
        stop()
        let names = [UIScreen.didConnectNotification, UIScreen.didDisconnectNotification,
                     AVAudioSession.routeChangeNotification, ExternalSceneDelegate.changed]
        observers = names.map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                guard let self else { return }
                if ExternalSceneDelegate.scene == nil { self.testCard = nil }
                onChange(self.report())
            }
        }
    }

    func stop() {
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers = []
        testCard = nil
    }

    func report() -> [String: Any] {
        // UIScreen.screens is deprecated since iOS 16 but still the way to see a mirrored display.
        var screens = Array(UIScreen.screens.dropFirst())
        if screens.isEmpty, let scene = ExternalSceneDelegate.scene { screens = [scene.screen] }
        let airPlay = AVAudioSession.sharedInstance().currentRoute.outputs.contains { $0.portType == .airPlay }
        let model = Self.videoOutput()

        let support: String
        let advice: String
        if !screens.isEmpty {
            support = "connected"
            advice = airPlay
                ? "iOS is mirroring over AirPlay."
                : "iOS is mirroring to the display. Turn the phone sideways to fill a TV."
        } else {
            switch model {
            case .lightning:
                support = "adapter"
                advice = "This iPhone has Lightning. Use Apple's Lightning Digital AV Adapter."
            case .displayPort:
                support = "adapter"
                advice = "This iPhone supports video over USB-C. Use a USB-C to HDMI adapter or cable."
            case .none:
                support = "unsupported"
                advice = "This iPhone's USB-C port has no video output, and DisplayLink adapters do not work "
                    + "on iPhone. Use AirPlay, Wi-Fi Cast or Hotspot Cast."
            case .unknown:
                support = "unknown"
                advice = "Check Apple's specifications for DisplayPort support on this model."
            }
        }

        return [
            "type": "display", "support": support, "advice": advice,
            "displays": screens.map { screen in
                [
                    "name": airPlay ? "AirPlay display" : "External display",
                    "width": Int(screen.nativeBounds.width),
                    "height": Int(screen.nativeBounds.height),
                    "refreshHz": Double(screen.maximumFramesPerSecond),
                ] as [String: Any]
            },
        ]
    }

    func showTestCard(_ show: Bool) -> Bool {
        testCard?.isHidden = true
        testCard = nil
        guard show, let scene = ExternalSceneDelegate.scene else { return false }
        let controller = UIViewController()
        controller.view.backgroundColor = .black
        controller.view.layer.borderColor = UIColor.white.cgColor
        controller.view.layer.borderWidth = 4 // shows whether the TV crops the edges
        let label = UILabel()
        let size = scene.screen.nativeBounds.size
        label.text = "Kastora · \(Int(size.width)) × \(Int(size.height))"
        label.textColor = .white
        label.font = .systemFont(ofSize: 48, weight: .semibold)
        label.translatesAutoresizingMaskIntoConstraints = false
        controller.view.addSubview(label)
        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: controller.view.centerXAnchor),
            label.centerYAnchor.constraint(equalTo: controller.view.centerYAnchor),
        ])
        let window = UIWindow(windowScene: scene)
        window.rootViewController = controller
        window.isHidden = false
        testCard = window
        return true
    }

    private enum VideoOutput { case lightning, displayPort, none, unknown }

    /// Apple has no capability API, so this reads the hardware identifier. Based on
    /// Apple support article 105099; newer models report "unknown" until added here.
    private static func videoOutput() -> VideoOutput {
        var info = utsname()
        uname(&info)
        let identifier = withUnsafeBytes(of: &info.machine) {
            String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
        }
        guard identifier.hasPrefix("iPhone") else { return .unknown }
        switch identifier {
        case "iPhone15,4", "iPhone15,5", "iPhone16,1", "iPhone16,2", // 15 family
             "iPhone17,1", "iPhone17,2", "iPhone17,3", "iPhone17,4", // 16 family
             "iPhone18,1", "iPhone18,2", "iPhone18,3": // 17, 17 Pro
            return .displayPort
        case "iPhone17,5", "iPhone18,4", "iPhone18,5": // 16e, Air, 17e
            return .none
        default:
            let major = Int(identifier.dropFirst(6).prefix { $0 != "," }) ?? 0
            return major > 0 && major <= 15 ? .lightning : .unknown
        }
    }
}

// Lists TVs announced over Bonjour. Running this from the app also triggers the local
// network permission prompt before the broadcast extension needs it.
// SSDP is left out: iOS needs a special multicast entitlement for it.
import Foundation
import Network

final class Discovery {
    private static let types = [
        ("_kastora-rx._tcp", "kastora"),
        ("_googlecast._tcp", "cast"),
        ("_airplay._tcp", "airplay"),
    ]

    private var browsers: [NWBrowser] = []
    private var found: [String: [[String: String]]] = [:]

    func start(onChange: @escaping ([[String: String]]) -> Void) {
        stop()
        for (type, kind) in Self.types {
            let browser = NWBrowser(for: .bonjour(type: type, domain: nil), using: .tcp)
            browser.browseResultsChangedHandler = { [weak self] results, _ in
                guard let self else { return }
                self.found[kind] = results.compactMap { result in
                    guard case let .service(name, _, _, _) = result.endpoint else { return nil }
                    return ["name": name, "kind": kind]
                }
                onChange(Self.types.flatMap { self.found[$0.1] ?? [] })
            }
            browser.start(queue: .main)
            browsers.append(browser)
        }
    }

    func stop() {
        browsers.forEach { $0.cancel() }
        browsers = []
        found = [:]
    }
}

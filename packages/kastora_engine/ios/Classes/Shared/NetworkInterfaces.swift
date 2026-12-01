// Compiled into both the app and the broadcast extension.
import Foundation

public struct LocalAddress: Equatable {
    public let ip: String
    public let interfaceName: String
}

public enum NetworkInterfaces {
    /// Reads the address to serve from. Never assume 172.20.10.1.
    ///
    /// Personal Hotspot appears as `bridge100` (or another `bridge*`), typically only
    /// once a device has joined. Wi-Fi is `en0`; wired adapters are `en2` and up.
    public static func find(mode: String) -> LocalAddress? {
        let all = privateIPv4()
        if mode == "hotspot" {
            return all.filter { $0.interfaceName.hasPrefix("bridge") }
                .min { $0.interfaceName > $1.interfaceName } // prefers bridge100 over bridge0
        }
        return all.first { $0.interfaceName == "en0" }
            ?? all.first { $0.interfaceName.hasPrefix("en") }
    }

    private static func privateIPv4() -> [LocalAddress] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0 else { return [] }
        defer { freeifaddrs(head) }

        var result: [LocalAddress] = []
        for pointer in sequence(first: head, next: { $0?.pointee.ifa_next }) {
            guard let entry = pointer?.pointee, let address = entry.ifa_addr,
                  address.pointee.sa_family == UInt8(AF_INET) else { continue }
            let flags = Int32(entry.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_RUNNING != 0,
                  flags & (IFF_LOOPBACK | IFF_POINTOPOINT) == 0 else { continue }

            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count),
                              nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let ip = String(cString: host)
            if isPrivate(ip) {
                result.append(LocalAddress(ip: ip, interfaceName: String(cString: entry.ifa_name)))
            }
        }
        return result
    }

    static func isPrivate(_ ip: String) -> Bool {
        let parts = ip.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4 else { return false }
        return parts[0] == 10
            || (parts[0] == 172 && (16...31).contains(parts[1]))
            || (parts[0] == 192 && parts[1] == 168)
    }
}

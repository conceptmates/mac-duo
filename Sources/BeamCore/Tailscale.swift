import Foundation
import Network

/// The other way in when the Macs are far apart: the person's own Tailscale network.
/// We only use the addresses Tailscale gives each Mac; nothing here talks to Tailscale itself.
public enum Tailscale {
    /// 100.64.0.0/10 or fd7a:115c:a1e0::/48, the ranges Tailscale hands out.
    public static func isAddress(_ host: NWEndpoint.Host) -> Bool {
        switch host {
        case .ipv4(let a): return isV4(a)
        case .ipv6(let a):
            if let v4 = a.asIPv4 { return isV4(v4) }
            return a.rawValue.starts(with: [0xfd, 0x7a, 0x11, 0x5c, 0xa1, 0xe0])
        default: return false
        }
    }

    public static func isAddress(_ text: String) -> Bool { isAddress(NWEndpoint.Host(text)) }

    public static func isPeer(_ endpoint: NWEndpoint) -> Bool {
        if case .hostPort(let h, _) = endpoint { return isAddress(h) }
        return false
    }

    private static func isV4(_ a: IPv4Address) -> Bool {
        let b = [UInt8](a.rawValue)
        return b.count == 4 && b[0] == 100 && b[1] & 0xc0 == 64
    }

    /// The Tailscale address behind a typed name ("mini", "mini.tail1234.ts.net") or address; nil if
    /// there is none. May wait for the network, so not on a queue that is needed.
    public static func resolve(_ text: String) -> String? {
        if isAddress(text) { return text }
        var hints = addrinfo(), list: UnsafeMutablePointer<addrinfo>?
        hints.ai_socktype = SOCK_STREAM
        guard getaddrinfo(text, nil, &hints, &list) == 0 else { return nil }
        defer { freeaddrinfo(list) }
        var found: [String] = []
        var next = list
        while let i = next?.pointee {
            next = i.ai_next
            if let a = numeric(i.ai_addr), isAddress(a) { found.append(a) }
        }
        return found.first { !$0.contains(":") } ?? found.first
    }

    private static func numeric(_ sa: UnsafeMutablePointer<sockaddr>) -> String? {
        var text = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        guard getnameinfo(sa, socklen_t(sa.pointee.sa_len), &text, socklen_t(text.count), nil, 0, NI_NUMERICHOST) == 0 else { return nil }
        return String(cString: text)
    }

    /// This Mac's own Tailscale addresses, IPv4 first. Empty = Tailscale is off or not installed.
    public static func localAddresses() -> [String] {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return [] }
        defer { freeifaddrs(list) }
        var found: [(iface: String, address: String)] = []
        var next = list
        while let i = next?.pointee {
            next = i.ifa_next
            let name = String(cString: i.ifa_name)
            guard name.hasPrefix("utun"), Int32(i.ifa_flags) & IFF_UP != 0, let sa = i.ifa_addr,
                  [AF_INET, AF_INET6].contains(Int32(sa.pointee.sa_family)) else { continue }
            if let address = numeric(sa), isAddress(address) { found.append((name, address)) }
        }
        // Other VPNs use 100.64/10 too. Tailscale's IPv6 range is its own, so prefer that interface.
        if let sure = found.first(where: { $0.address.contains(":") })?.iface { found.removeAll { $0.iface != sure } }
        return found.map(\.address).sorted { !$0.contains(":") && $1.contains(":") }
    }
}

/// host → view, right after connecting: how to reach this Mac when it isn't nearby.
public struct HostAddress {
    public var name: String
    public var port: UInt16
    public var tailscale: [String]

    public init(name: String, port: UInt16, tailscale: [String]) {
        self.name = name; self.port = port; self.tailscale = tailscale
    }

    public var data: Data {
        Data(([name.replacingOccurrences(of: "\n", with: " "), "\(port)"] + tailscale).joined(separator: "\n").utf8)
    }

    public init?(_ data: Data) {
        let lines = String(decoding: data, as: UTF8.self).components(separatedBy: "\n")
        guard lines.count >= 2, let port = UInt16(lines[1]), port > 0 else { return nil }
        self.init(name: lines[0], port: port, tailscale: lines.dropFirst(2).filter(Tailscale.isAddress))
    }
}

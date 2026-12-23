import Foundation
@preconcurrency import Network

/// Which of this Mac's addresses are on the tailnet, and whether a peer is.
enum TailnetInterface {
    /// The addresses to bind: this Mac's own tailnet addresses, without duplicates,
    /// in a stable order so a rescan that finds the same addresses changes nothing.
    static func bindHosts(from candidates: [NWEndpoint.Host]) -> [NWEndpoint.Host] {
        var seen = Set<String>()
        return candidates
            .filter { isTailnetHost($0, allowIPv4Mapped: false) }
            .filter { seen.insert("\($0)").inserted }
            .sorted { "\($0)" < "\($1)" }
    }

    /// Every address on an interface that is up, as reported by `getifaddrs`.
    static func interfaceAddresses() -> [NWEndpoint.Host] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return [] }
        defer { freeifaddrs(head) }
        var hosts: [NWEndpoint.Host] = []
        for entry in sequence(first: first, next: { $0.pointee.ifa_next }) {
            guard entry.pointee.ifa_flags & UInt32(IFF_UP) != 0, let address = entry.pointee.ifa_addr else { continue }
            switch Int32(address.pointee.sa_family) {
            case AF_INET:
                let raw = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
                let bytes = withUnsafeBytes(of: raw, { Data($0) })
                if let ipv4 = IPv4Address(bytes) { hosts.append(.ipv4(ipv4)) }
            case AF_INET6:
                let raw = address.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee.sin6_addr }
                let bytes = withUnsafeBytes(of: raw, { Data($0) })
                if let ipv6 = IPv6Address(bytes) { hosts.append(.ipv6(ipv6)) }
            default:
                continue
            }
        }
        return hosts
    }

    /// Whether a peer is on the tailnet. A receiver drops every other connection before
    /// it can occupy a slot.
    static func isTailnetAddress(_ endpoint: NWEndpoint) -> Bool {
        guard case .hostPort(let host, _) = endpoint else { return false }
        return isTailnetHost(host, allowIPv4Mapped: true)
    }

    private static func isTailnetHost(_ host: NWEndpoint.Host, allowIPv4Mapped: Bool) -> Bool {
        switch host {
        case .ipv4(let address):
            return isTailnetIPv4([UInt8](address.rawValue))
        case .ipv6(let address):
            let bytes = [UInt8](address.rawValue)
            guard bytes.count == 16 else { return false }
            let isIPv4Mapped = bytes[0..<10].allSatisfy { $0 == 0 } && bytes[10] == 0xff && bytes[11] == 0xff
            if isIPv4Mapped { return allowIPv4Mapped && isTailnetIPv4(Array(bytes[12..<16])) }
            return Array(bytes[0..<6]) == [0xfd, 0x7a, 0x11, 0x5c, 0xa1, 0xe0]
        default:
            return false
        }
    }

    private static func isTailnetIPv4(_ bytes: [UInt8]) -> Bool {
        bytes.count == 4 && bytes[0] == 100 && bytes[1] & 0xc0 == 64
    }
}

import Darwin
import Foundation

/// Explicit local IPv4 bind choice: loopback, private LAN, link-local or Tailscale 100.64/10.
struct PadLinkLocalAddress: Identifiable, Equatable, Sendable {
    enum Scope: String, Sendable {
        case lan
        case tailscale
        case linkLocal
        case loopback

        var label: String {
            switch self {
            case .lan:
                "Local network"
            case .tailscale:
                "Tailscale"
            case .linkLocal:
                "Link-local"
            case .loopback:
                "This Mac only"
            }
        }

        fileprivate var sortRank: Int {
            switch self {
            case .lan:
                0
            case .tailscale:
                1
            case .linkLocal:
                2
            case .loopback:
                3
            }
        }
    }

    struct Candidate: Equatable, Sendable {
        let interfaceName: String
        let address: String
        let isUp: Bool
    }

    let interfaceName: String
    let address: String
    let scope: Scope

    var id: String { "\(interfaceName)/\(address)" }
    var detail: String { "\(interfaceName) · \(scope.label)" }

    /// Filters candidates to explicit, up, local IPv4 addresses in the allowed share scopes.
    static func eligible(from candidates: [Candidate]) -> [PadLinkLocalAddress] {
        var seen = Set<String>()
        var addresses: [PadLinkLocalAddress] = []

        for candidate in candidates where candidate.isUp {
            guard !candidate.interfaceName.isEmpty,
                  let scope = scope(forIPv4: candidate.address) else { continue }
            let id = "\(candidate.interfaceName)/\(candidate.address)"
            guard seen.insert(id).inserted else { continue }
            addresses.append(
                PadLinkLocalAddress(
                    interfaceName: candidate.interfaceName,
                    address: candidate.address,
                    scope: scope
                )
            )
        }

        return addresses.sorted { left, right in
            if left.scope.sortRank != right.scope.sortRank {
                return left.scope.sortRank < right.scope.sortRank
            }
            if left.interfaceName != right.interfaceName {
                return left.interfaceName < right.interfaceName
            }
            return left.address < right.address
        }
    }

    static func current() -> [PadLinkLocalAddress] {
        var candidates: [Candidate] = []
        var interfaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaces) == 0 else { return [] }
        defer { freeifaddrs(interfaces) }

        var cursor = interfaces
        while let pointer = cursor {
            defer { cursor = pointer.pointee.ifa_next }
            guard let addressPointer = pointer.pointee.ifa_addr,
                  addressPointer.pointee.sa_family == UInt8(AF_INET) else { continue }

            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let result = getnameinfo(
                addressPointer,
                socklen_t(addressPointer.pointee.sa_len),
                &host,
                socklen_t(host.count),
                nil,
                0,
                NI_NUMERICHOST
            )
            guard result == 0 else { continue }

            let hostAddress = String(
                decoding: host.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) },
                as: UTF8.self
            )
            let flags = Int32(pointer.pointee.ifa_flags)
            candidates.append(
                Candidate(
                    interfaceName: String(cString: pointer.pointee.ifa_name),
                    address: hostAddress,
                    isUp: (flags & IFF_UP) != 0
                )
            )
        }
        return eligible(from: candidates)
    }

    /// Returns nil for wildcard, public, multicast, malformed and IPv6 addresses.
    static func scope(forIPv4 address: String) -> Scope? {
        var raw = in_addr()
        guard address.withCString({ inet_pton(AF_INET, $0, &raw) }) == 1 else { return nil }

        let host = UInt32(bigEndian: raw.s_addr)
        let first = UInt8((host >> 24) & 0xFF)
        let second = UInt8((host >> 16) & 0xFF)

        if first == 127 {
            return .loopback
        }
        if first == 10
            || (first == 172 && (16...31).contains(second))
            || (first == 192 && second == 168) {
            return .lan
        }
        if first == 169 && second == 254 {
            return .linkLocal
        }
        if first == 100 && (64...127).contains(second) {
            return .tailscale
        }
        return nil
    }
}

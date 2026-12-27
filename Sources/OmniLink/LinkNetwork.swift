import Darwin
import Foundation
import Network

/// Where a linked Mac can be dialled.
public struct LinkAddress: Codable, Sendable, Hashable {
    public var host: String
    public var port: UInt16
    public init(host: String, port: UInt16) { self.host = host; self.port = port }

    init?(_ endpoint: NWEndpoint?) {
        guard case .hostPort(let h, let p)? = endpoint else { return nil }
        self.init(host: "\(h)", port: p.rawValue)   // a link-local address keeps its interface scope
    }

    var endpoint: NWEndpoint? {
        guard port > 0, !host.isEmpty else { return nil }
        return .hostPort(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!)
    }
}

/// This Mac's own addresses, and whether another one is on a network this Mac is on
/// (docs/notes/link.md, "On more than one network").
enum LinkNetwork {
    struct Interface: Equatable {
        var name: String
        /// 4 bytes or 16, in network order.
        var address: [UInt8]
        var mask: [UInt8]
        var loopback = false
        /// A VPN's tunnel (utun, ppp): what is at its other end is somewhere else.
        var tunnel = false
    }

    static func interfaces() -> [Interface] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0 else { return [] }
        defer { freeifaddrs(head) }
        var out: [Interface] = []
        for p in sequence(first: head, next: { $0?.pointee.ifa_next }) {
            guard let i = p?.pointee, i.ifa_flags & UInt32(IFF_UP) != 0,
                  let address = bytes(i.ifa_addr), let mask = bytes(i.ifa_netmask, family: i.ifa_addr.pointee.sa_family),
                  address.count == mask.count else { continue }
            out.append(Interface(name: String(cString: i.ifa_name), address: address, mask: mask,
                                 loopback: i.ifa_flags & UInt32(IFF_LOOPBACK) != 0,
                                 tunnel: i.ifa_flags & UInt32(IFF_POINTOPOINT) != 0))
        }
        return out
    }

    /// `family`: a netmask's own can be left at 0.
    private static func bytes(_ sa: UnsafeMutablePointer<sockaddr>?, family: sa_family_t? = nil) -> [UInt8]? {
        guard let sa else { return nil }
        switch Int32(family ?? sa.pointee.sa_family) {
        case AF_INET:
            return sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { withUnsafeBytes(of: $0.pointee.sin_addr) { Array($0) } }
        case AF_INET6:
            return sa.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { withUnsafeBytes(of: $0.pointee.sin6_addr) { Array($0) } }
        default: return nil
        }
    }

    /// Whether `endpoint` is this Mac, or on a network one of its interfaces is on. A tunnel's other end
    /// is not, whatever its address, and neither is what cannot be told: this decides what a linked Mac
    /// may do from there (`LinkPeer.allowElsewhere`).
    static func isHere(_ endpoint: NWEndpoint?) -> Bool { isHere(endpoint, among: interfaces()) }

    static func isHere(_ endpoint: NWEndpoint?, among interfaces: [Interface]) -> Bool {
        guard case .hostPort(let host, _)? = endpoint else { return false }
        let raw: [UInt8]
        var scope: String?
        switch host {
        case .ipv4(let a):
            if a.isLoopback { return true }
            raw = Array(a.rawValue)
        case .ipv6(let a):
            if a.isLoopback { return true }
            if let v4 = a.asIPv4 {
                if v4.isLoopback { return true }
                raw = Array(v4.rawValue)
            } else {
                raw = Array(a.rawValue)
                // The same on every link: only its interface says which one it is on.
                if a.isLinkLocal {
                    guard let name = a.interface?.name else { return false }
                    scope = name
                }
            }
        default: return false
        }
        if let scope { return interfaces.contains { $0.name == scope && !$0.tunnel } }
        return interfaces.contains { i in
            !i.tunnel && !i.loopback && i.address.count == raw.count
                && i.mask.contains { $0 != 0 }
                && zip(zip(i.address, raw), i.mask).allSatisfy { ($0.0 & $1) == ($0.1 & $1) }
        }
    }

    /// How this Mac is connected with what is at the other end of `path`.
    static func way(_ endpoint: NWEndpoint?, _ path: NWPath?, here: Bool) -> LinkWay {
        guard case .hostPort(let host, _)? = endpoint else { return .elsewhere }
        switch host {
        case .ipv6(let a):
            if let i = a.interface, LinkWiFi.isDirect(i) { return .wifi }
            if a.isLoopback || a.asIPv4?.isLoopback == true { return .elsewhere }
        case .ipv4(let a) where a.isLoopback: return .elsewhere
        default: break
        }
        if let i = path?.availableInterfaces.first, path?.availableInterfaces.count == 1, LinkWiFi.isDirect(i) { return .wifi }
        return here ? .network : .elsewhere
    }

    /// The addresses another Mac may reach this one at, a VPN's among them: told to every linked Mac, so
    /// that one linked at home is still found when only the VPN joins the two.
    static func own() -> [String] { own(among: interfaces()) }

    static func own(among interfaces: [Interface]) -> [String] {
        var out: [String] = []
        for i in interfaces where !i.loopback {
            guard let host = Self.host(i.address), dialable(host), !out.contains(host) else { continue }
            out.append(host)
        }
        return out.sorted()
    }

    private static func host(_ raw: [UInt8]) -> String? {
        raw.count == 4 ? IPv4Address(Data(raw)).map { "\($0)" } : IPv6Address(Data(raw)).map { "\($0)" }
    }

    /// An address, and one that can mean the same Mac from another one: no name, no loopback, no
    /// link-local.
    private static func dialable(_ host: String) -> Bool {
        if let a = IPv4Address(host) { return !(a.isLoopback || a.isLinkLocal || a.isMulticast || a == .any || a == .broadcast) }
        if let a = IPv6Address(host) { return !(a.isLoopback || a.isLinkLocal || a.isMulticast || a == .any) && a.interface == nil }
        return false
    }

    static let maxReported = 16

    /// What a linked Mac said its addresses are, as far as they are worth keeping: it says where this one
    /// will connect.
    static func accepted(_ reported: [LinkAddress]?) -> [LinkAddress]? {
        reported.map { Array($0.filter { $0.port > 0 && dialable($0.host) }.prefix(maxReported)) }
    }
}

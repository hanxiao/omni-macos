import Foundation
import Network

/// How two linked Macs are connected now.
public enum LinkWay: Hashable, Sendable {
    /// On a network both are on.
    case network
    /// From one Mac's Wi-Fi straight to the other's, no network between them.
    case wifi
    /// At an address on another network, or one that something on this Mac forwards: a VPN, an SSH tunnel.
    case elsewhere
    /// Another linked Mac carries it (LinkRelay).
    case through(String)
}

/// THE DIRECT WI-FI LINK between two Macs in range of each other: Apple's peer-to-peer Wi-Fi, which AirDrop and Sidecar
/// use, by Network.framework's `includePeerToPeer`. It needs no network in common, and works where the Wi-Fi both are
/// on keeps its clients apart (an office's, a building's), which is where two Macs on one desk did not find each other.
///
/// IT SHARES THE RADIO, so it is up only while it is wanted (`LinkNode.tendWiFi`). Measured on two Macs (docs/notes/link.md,
/// "Straight from Mac to Mac"): normal Wi-Fi loses nothing, and one packet in ten waits 60-90 ms more, while Omni
/// only looks as much as while it copies.
///
/// A Bonjour type of its own: an Omni from before this browses the other one, and would see each Mac twice.
/// On the node's queue.
final class LinkWiFi: @unchecked Sendable {
    static let serviceType = "_omni-near._tcp"

    struct Found { var name: String; var model: String?; var endpoint: NWEndpoint; var interface: NWInterface }

    private(set) var found: [String: Found] = [:]
    private var listener: NWListener?
    private var browser: NWBrowser?
    private var service: NWListener.Service?
    var isOn: Bool { listener != nil }
    /// Ids that were not there before.
    var onFound: (([String]) -> Void)?
    var onLog: ((String) -> Void)?

    /// `path` runs on the direct link: the interface is Apple's, by its name, since its type is Wi-Fi like any other.
    static func isDirect(_ i: NWInterface) -> Bool { i.name.hasPrefix("awdl") || i.name.hasPrefix("llw") }

    func on(_ parameters: NWParameters, service: NWListener.Service, own id: String, queue: DispatchQueue, accept: @escaping @Sendable (NWConnection) -> Void) {
        self.service = service
        if let listener { listener.service = service; return }
        guard let l = try? NWListener(using: parameters) else { return }
        listener = l
        l.service = service
        l.newConnectionHandler = { accept($0) }
        l.stateUpdateHandler = { [weak self, weak l] s in
            if case .failed(let e) = s, let self, let l, self.listener === l { self.onLog?("direct Wi-Fi: \(e)"); self.off() }
        }
        l.start(queue: queue)
        onLog?("direct Wi-Fi up")
        let near = NWParameters.tcp
        near.includePeerToPeer = true
        let b = NWBrowser(for: .bonjourWithTXTRecord(type: Self.serviceType, domain: nil), using: near)
        browser = b
        b.browseResultsChangedHandler = { [weak self, weak b] results, _ in
            guard let self, let b, self.browser === b else { return }
            var next: [String: Found] = [:]
            for r in results {
                guard case .service(let name, _, _, _) = r.endpoint, case .bonjour(let txt) = r.metadata, let who = txt["id"], who != id,
                      let i = r.interfaces.first(where: Self.isDirect) else { continue }
                next[who] = Found(name: name, model: txt["m"], endpoint: r.endpoint, interface: i)
            }
            let new = next.keys.filter { self.found[$0] == nil }
            self.found = next
            self.onFound?(new)
        }
        b.start(queue: queue)
    }

    func off() {
        if isOn { onLog?("direct Wi-Fi down") }
        listener?.cancel(); listener = nil
        browser?.cancel(); browser = nil
        found = [:]
    }
}

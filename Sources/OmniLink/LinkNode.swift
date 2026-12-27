import Foundation
import Network

/// What this Mac answers a linked Mac with. Implemented by the app (search, thumbnails, files). Only
/// called for a linked peer that this Mac lets search it; `fetchMethods` additionally need the
/// peer's "open files" grant. The peer passed in is read at the moment of the call, so a grant
/// switched off takes effect on the next request.
public protocol LinkService: Sendable {
    func serve(_ method: String, _ msg: LinkMessage, peer: LinkPeer) async throws -> LinkMessage
    /// Moves whenever what `serve` answers from changes (an engine arrived, a model switched): a
    /// linked Mac sees it in the ping's reply and asks again what it learned from this one.
    var serviceGeneration: Int { get }
}

public extension LinkService {
    var serviceGeneration: Int { 0 }
}

/// One Mac on the link: listens, advertises itself over Bonjour, keeps a connection to every Mac
/// it is linked with, and runs both sides of pairing.
///
/// IT IS SILENT UNLESS USED. Nothing listens, advertises or browses while this Mac has no linked
/// Mac and its Link window is closed (`active`): Omni works with the network cable pulled, and an
/// update must not start announcing every user's Mac on their network.
///
/// All mutable state lives on `queue`. Callbacks fire on `queue`; the app hops to its own actor.
public final class LinkNode: @unchecked Sendable {
    public static let serviceType = "_omni-link._tcp"
    public static let defaultPort: UInt16 = 51298
    /// Methods that hand out file contents, and so need the "open files" grant on top of search.
    public static let fetchMethods: Set<String> = ["fetch", "shots", "shot"]
    /// Liveness: a ping every `pingInterval` s, and a Mac that does not answer within `pingTimeout`
    /// is dropped. Variables so the tests can run them in a second rather than half a minute.
    nonisolated(unsafe) static var pingInterval: Double = 15
    nonisolated(unsafe) static var pingTimeout: Double = 5
    /// How long a connection gets to come up (TCP and TLS).
    nonisolated(unsafe) static var connectTimeout: Double = 10
    /// A client that sent `pair.begin` has this long to reveal, and an honest one takes milliseconds.
    /// It holds the one pairing slot meanwhile.
    nonisolated(unsafe) static var pairingBeginTimeout: Double = 30
    /// A key this Mac does not know, not pairing, keeps its connection this long. Anyone on the LAN
    /// can make one, so they are also capped: the oldest gives way to a new one past `maxStrangers`.
    nonisolated(unsafe) static var strangerTimeout: Double = 10
    nonisolated(unsafe) static var maxStrangers = 16
    /// Requests it is answered while the Link window is open (pairing takes two). With the window
    /// closed it is one: what an Omni that was unlinked while away needs to hear.
    static let strangerAnswers = 16
    /// Connections part-way through their handshake, the oldest giving way.
    nonisolated(unsafe) static var maxHandshakes = 32
    /// Between one address of a linked Mac's and the next, all of them tried at once from there
    /// (RFC 8305's delay): one that does not answer costs this, not its timeout.
    static let addressStagger: Double = 0.25
    /// How often a row that says Unlinked asks again. Trust can come back with no pairing on this
    /// side (the other Mac's file restored), and that Mac may not be able to dial this one.
    nonisolated(unsafe) static var unlinkedRetry: Double = 300
    /// A Mac's own addresses get this long before another Mac is asked to carry the connection.
    nonisolated(unsafe) static var relayHeadStart: Double = 1
    /// Not on a network with it, the other ways to a Mac are measured again this often.
    nonisolated(unsafe) static var wayRetry: Double = 300
    /// After it has come online, or a way to it has turned up, before that.
    nonisolated(unsafe) static var wayDelay: Double = 2
    /// Whatever turns up, a connection's ways are not measured more often than this.
    nonisolated(unsafe) static var wayPause: Double = 60
    /// The direct Wi-Fi link is up this long after something changed, and then this long in every minute, by the
    /// clock, so that both Macs look at the same time.
    static let wifiAfterChange: Double = 60
    static let wifiInMinute: Double = 8
    /// A Mac that says hello and cannot be dialled back in this time is used on its own connection.
    nonisolated(unsafe) static var adoptDelay: Double = 1
    /// Between two tries to link a Mac by itself.
    nonisolated(unsafe) static var autoLinkRetry: Double = 60

    public enum PeerState: Equatable, Sendable {
        case offline
        case connecting
        case online
        /// The other Mac no longer knows this one (it was unlinked there).
        case unlinked
    }

    /// A Mac found on the network with its Link window open.
    public struct Discovered: Equatable, Sendable, Identifiable {
        public let id: String
        public let name: String
        public let endpoint: NWEndpoint
        public var model: String?
        /// Over the direct Wi-Fi link, and nowhere else.
        var wifi: NWInterface?
        public var way: LinkWay { wifi == nil ? .network : .wifi }
    }

    /// A Mac this one is not linked with, that a linked Mac can connect it with.
    public struct Offer: Equatable, Sendable, Identifiable {
        public let id: String
        public let name: String
        public let model: String
        /// The linked Mac in the middle.
        public let via: String
        /// Not Now, or unlinked: listed, and not asked about.
        public let refused: Bool
    }

    /// What the app shows of the link, read at one moment.
    public struct Snapshot: Sendable {
        public var states: [String: PeerState] = [:]
        public var generations: [String: Int] = [:]
        /// How each connected one is reached.
        public var ways: [String: LinkWay] = [:]
        /// The Macs each linked Mac can connect this one with.
        public var relays: [String: [RelayMac]] = [:]
        public var offers: [Offer] = []
        public var available: [Discovered] = []
        public var discoveryIssue: String?
        public var port: UInt16?
    }

    public struct Config: Sendable {
        public var name: String
        public var model: String
        public var version: String
        public var port: UInt16
        /// Advertise and browse with Bonjour. Off, a Mac is reached by address only (an isolated
        /// test instance on loopback, which local network privacy does not cover).
        public var bonjour: Bool
        /// Use the direct link between two Macs' Wi-Fi where they have no network in common (LinkWiFi).
        public var wifi = false
        /// Whether an address is on this Mac's network, and what this Mac's own are (the tests, on one
        /// Mac, say so instead).
        public var isHere: @Sendable (NWEndpoint?) -> Bool = { LinkNetwork.isHere($0) }
        public var ownAddresses: @Sendable () -> [String] = { LinkNetwork.own() }
        /// This Mac carries connections between Macs linked with it.
        public var relays = false
        /// A Mac that a linked Mac offers is linked without a code, on that Mac's word for who it is.
        public var linksOffered = false
        public init(name: String, model: String, version: String, port: UInt16 = LinkNode.defaultPort, bonjour: Bool = true) {
            self.name = name; self.model = model; self.version = version; self.port = port; self.bonjour = bonjour
        }
    }

    public let identity: LinkIdentity
    public let peers: LinkPeerStore
    public let queue = DispatchQueue(label: "omni.link")
    private let service: LinkService
    private var config: Config

    // Callbacks (fire on `queue`).
    public var onChange: (@Sendable () -> Void)?
    public var onPairingRequest: (@Sendable (IncomingPairing) -> Void)?
    public var onLog: (@Sendable (String) -> Void)?
    /// A link typed for on this Mac could not be saved.
    public var onStorageFailure: (@Sendable (String) -> Void)?

    private var listener: NWListener?
    private var browser: NWBrowser?
    private var listening: UInt16?
    private var windowOpen = false
    private var running = false
    /// Stopped for good: this node's folder is no longer the link's (the index moved), and nothing
    /// may start it again or write through it.
    private var retired = false
    private var discovered: [String: Discovered] = [:]       // by peer id; every Omni seen, open window or not
    private var conns: [String: PeerConn] = [:]              // outgoing, by peer id
    private var incoming: [ObjectIdentifier: LinkChannel] = [:]
    private let relay = LinkRelay()
    private let wifi = LinkWiFi()
    private var wifiUntil = Date.distantPast
    private var wifiTend: DispatchSourceTimer?
    private let refusals: LinkRefusals
    /// Macs being linked by themselves, and when each may be tried again.
    private var linking: [String: Date] = [:]
    /// Connections from a key this Mac does not know, and since when.
    private var strangers: [ObjectIdentifier: Date] = [:]
    /// Connections whose handshake is not done, oldest first.
    private var handshakes: [NWConnection] = []
    /// Tells when this Mac's networks change: a Mac on another network is not announced by Bonjour.
    private var paths: NWPathMonitor?
    private var networks: [String]?
    /// The channel holding the one pairing slot. Whose it is, not just that it is taken: a close used
    /// to free the slot whoever held it by then.
    private var pairingOwner: ObjectIdentifier?
    /// The channels of the Macs asking that a linked Mac vouches for, by id: these are known one from another, so
    /// each has a slot of its own.
    private var vouchedPairings: [String: ObjectIdentifier] = [:]
    static let maxVouchedPairings = 16
    private func isPairing(_ oid: ObjectIdentifier) -> Bool { pairingOwner == oid || vouchedPairings.values.contains(oid) }
    /// Pairings this Mac started and has not finished. Two Macs that ask each other at once would
    /// each hide the code the other needs behind its request, so while one is going a request hears
    /// this Mac is busy.
    private var outgoingPairings = 0
    /// The offered Macs this one is asking.
    private var askingOffered: Set<String> = []

    private final class PeerConn {
        var state: PeerState = .offline
        var channel: LinkChannel?
        var attempt: Task<Void, Never>?
        var backoff: Double = 2
        var retry: DispatchWorkItem?
        var ping: DispatchSourceTimer?
        var generation = 0
        var wasOnline = false
        /// What the other Mac's `serviceGeneration` last was, from a ping's reply.
        var serviceGeneration: Int?
        /// The Macs it can connect this one with, from its hello, its pings and its grants.
        var relays: [RelayMac] = []
        /// The other ways to it, being measured while one is in use.
        var trial: Task<Void, Never>?
        var tried = DispatchTime.now()
        var wifiTried = Date.distantPast
        var putOff = 0
        /// Connected since the ways were last measured.
        var fresh = false
        var due: DispatchWorkItem?
    }

    public init(identity: LinkIdentity, peers: LinkPeerStore, config: Config, service: LinkService) {
        self.identity = identity
        self.peers = peers
        self.config = config
        self.service = service
        refusals = LinkRefusals(url: peers.url.deletingLastPathComponent().appendingPathComponent("refused.json"))
    }

    // MARK: - Public surface

    /// Whether the link should be up at all: some Mac is linked, or the Link window is open.
    public var active: Bool { queue.sync { windowOpen || !peers.all.isEmpty } }

    /// The port actually listened on (nil while down).
    public var port: UInt16? { queue.sync { listening } }

    public func state(of id: String) -> PeerState { queue.sync { conns[id]?.state ?? .offline } }
    /// What a linked Mac last reported as its service generation. nil: not yet, or a Mac before this
    /// release, which reports none.
    public func serviceGeneration(of id: String) -> Int? { queue.sync { conns[id]?.serviceGeneration } }
    /// The linked Mac that carries the connection to this one, or nil.
    public func via(_ id: String) -> String? { queue.sync { conns[id]?.channel?.via } }
    public func way(_ id: String) -> LinkWay? { queue.sync { conns[id]?.channel?.way } }
    public var offers: [Offer] { queue.sync { offersLocked() } }
    /// Connections between other Macs that this one carries now.
    public var carried: Int { queue.sync { relay.carried } }

    public var snapshot: Snapshot {
        queue.sync {
            Snapshot(states: conns.mapValues(\.state), generations: conns.compactMapValues(\.serviceGeneration),
                     ways: conns.compactMapValues { $0.channel?.way }, relays: conns.compactMapValues { $0.relays.isEmpty ? nil : $0.relays },
                     offers: offersLocked(), available: availableLocked(), discoveryIssue: discoveryBlocked, port: listening)
        }
    }

    /// Macs with their Link window open that are not linked yet, nearest name first.
    public var available: [Discovered] { queue.sync { availableLocked() } }

    private func availableLocked() -> [Discovered] {
        let linked = Set(peers.all.map(\.id))
        // On the network and over the direct link, it is one Mac, and the network is the way to it.
        let near = wifi.found.filter { discovered[$0.key].map { $0.name == $0.id } ?? true }
            .map { Discovered(id: $0.key, name: $0.value.name, endpoint: $0.value.endpoint, model: $0.value.model, wifi: $0.value.interface) }
        return (Array(discovered.values) + near)
            .filter { $0.id != identity.id && !linked.contains($0.id) && $0.name != $0.id }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    private func offersLocked() -> [Offer] {
        let linked = Set(peers.all.map(\.id))
        var out: [String: Offer] = [:]
        for (via, c) in conns where c.state == .online {
            for m in c.relays where m.online && m.id != identity.id && !linked.contains(m.id) && out[m.id] == nil {
                out[m.id] = Offer(id: m.id, name: m.name, model: m.model, via: via, refused: refusals[m.id] != nil)
            }
        }
        return out.values.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// Whether this Mac carries connections between Macs linked with it. Off, the ones it carries end.
    public func setRelays(_ on: Bool) {
        queue.async { [self] in
            guard config.relays != on else { return }
            config.relays = on
            if !on { relay.endCarried() }
            tellRelays()
        }
    }

    /// Whether a Mac that a linked Mac offers is linked without a code.
    public func setLinksOffered(_ on: Bool) {
        queue.async { [self] in
            guard config.linksOffered != on else { return }
            config.linksOffered = on
            linking = [:]
            linkOffered(justSet: true)
            notify()
        }
    }

    /// Not Now: this Mac is not asked about that one again.
    public func refuse(_ id: String) {
        queue.async { [self] in refusals[id] = .here; notify() }
    }

    /// How this Mac reaches a linked one (`LinkPeer.route`). It is reached that way now.
    public func setRoute(_ id: String, _ route: String?) {
        queue.async { [self] in
            guard let p = peers.peer(id), p.route != route else { return }
            peers.update(id) { $0.route = route }
            if let c = conns[id], c.state != .unlinked {
                let old = c.channel, keep = old.map { allowed($0.via, by: route) } ?? false
                if !keep {
                    letGo(c)
                    old?.close()
                    dial(id)
                }
            }
            notify()
        }
    }

    private func allowed(_ via: String?, by route: String?) -> Bool {
        route == nil || (route == LinkPeer.directly ? via == nil : via == route)
    }

    public func setName(_ name: String) {
        queue.async { [self] in
            guard config.name != name else { return }
            config.name = name
            advertise()
        }
    }

    /// Bring the link up or down to match `active`. Call after anything that changes it.
    public func reconcile() {
        queue.async { [self] in reconcileLocked() }
    }

    /// Open or close the Link window: while open this Mac advertises its name and accepts pairing.
    public func setPairingWindow(_ open: Bool) {
        queue.async { [self] in
            guard windowOpen != open else { return }
            windowOpen = open
            // What came while the window was open and is not pairing has no more business here.
            if !open { for id in strangers.keys where !isPairing(id) { incoming[id]?.close() } }
            reconcileLocked()
            advertise()
            notify()
            wantWiFi()
        }
    }

    public func stop() {
        queue.sync { stopLocked() }
    }

    /// Stop for good. A pair or an unlink still in flight on this node ended in `reconcile`, which
    /// started it again whenever peers existed, with the change going to the old folder's file and a
    /// second listener pushing the new node off the fixed port.
    public func retire() {
        queue.sync {
            retired = true
            stopLocked()
        }
    }

    /// Call `method` on a linked Mac. Fails at once when it is not connected: a search never waits
    /// for a Mac to come back.
    public func call(_ id: String, _ method: String, _ msg: LinkMessage = LinkMessage(), timeout: Double) async throws -> LinkMessage {
        let ch: LinkChannel? = queue.sync { conns[id]?.state == .online ? conns[id]?.channel : nil }
        guard let ch else { throw LinkError.refused("offline") }
        return try await ch.call(method, msg, timeout: timeout)
    }

    /// Reconnect now (a Mac reappeared, or the user asked).
    public func retry(_ id: String) {
        queue.async { [self] in
            guard let c = conns[id], c.state == .offline || c.state == .unlinked else { return }
            if c.state == .unlinked { c.state = .offline }
            dial(id)
        }
    }

    /// Forget a linked Mac, and tell it so if it is reachable, so it forgets this one too.
    public func unlink(_ id: String) async {
        let ch: LinkChannel? = queue.sync { conns[id]?.channel }
        if let ch { _ = try? await ch.call("unlink", timeout: 3) }
        queue.sync {
            guard !retired else { return }
            refusals[id] = .here
            dropConn(id)
            peers.remove(id)
            reconcileLocked()
            notify()
        }
    }

    /// Pair with a Mac whose Link window is open. `showCode` is called with the six digits to show,
    /// and that Mac's name, while its user types them; returns once they did (or it failed).
    /// `alsoShare`: let that Mac search (and open files on) this one as well.
    public func pair(_ endpoint: NWEndpoint, alsoShare: Bool,
                     showCode: @escaping @Sendable (_ code: String, _ name: String) -> Void) async throws -> LinkPeer {
        try await pair(endpoint, via: nil, key: nil, alsoShare: alsoShare, showCode: showCode)
    }

    public func pair(_ mac: Discovered, alsoShare: Bool,
                     showCode: @escaping @Sendable (_ code: String, _ name: String) -> Void) async throws -> LinkPeer {
        try await pair(mac.endpoint, via: nil, key: nil, wifi: mac.wifi, alsoShare: alsoShare, showCode: showCode)
    }

    /// Link with a Mac that a linked Mac offers: by itself where both are set to, by the same code otherwise.
    public func pair(offered id: String, alsoShare: Bool,
                     showCode: @escaping @Sendable (_ code: String, _ name: String) -> Void) async throws -> LinkPeer {
        let found: (RelayMac, String, Bool)? = queue.sync {
            guard let o = offersLocked().first(where: { $0.id == id }), let m = conns[o.via]?.relays.first(where: { $0.id == id }) else { return nil }
            return (m, o.via, config.linksOffered)
        }
        guard let (mac, via, auto) = found else { throw LinkError.refused("offline") }
        if refusals[id] == .here { refusals[id] = nil; queue.async { self.notify() } }
        if auto, let peer = try? await linkVouched(mac, via: via) { return peer }
        let endpoint = try await through(via, to: id)
        do {
            return try await pair(endpoint, via: via, key: mac.publicKey, alsoShare: alsoShare, showCode: showCode)
        } catch LinkError.remote(Self.declinedHere) {
            refusals[id] = .there
            queue.async { self.notify() }
            throw LinkError.remote(Self.declinedHere)
        }
    }

    /// `key`: the one that Mac must have, when it is known.
    private func pair(_ endpoint: NWEndpoint, via: String?, key: Data?, wifi: NWInterface? = nil, alsoShare: Bool,
                      showCode: @escaping @Sendable (_ code: String, _ name: String) -> Void) async throws -> LinkPeer {
        // Checked at each step: a cancel while connecting used to be lost, and the begin and the
        // reveal still went out, opening the other Mac's sheet asking for a code nobody could see.
        func stillWanted() throws { if Task.isCancelled { throw LinkError.cancelled } }
        try stillWanted()
        guard !queue.sync(execute: { retired }) else { throw LinkError.closed }
        let offered = key.map(LinkIdentity.id(of:))
        queue.sync { if let offered { _ = askingOffered.insert(offered) } else { outgoingPairings += 1 } }
        defer { queue.async { if let offered { self.askingOffered.remove(offered) } else { self.outgoingPairings -= 1 } } }
        let seen = Locked<Data?>(nil)
        let params = LinkTLS.parameters(identity: identity, queue: queue, wifi: wifi != nil, on: wifi) { k in seen.set(k); return key == nil || k == key }
        let conn = NWConnection(to: endpoint, using: params)
        let ch = try await connect(conn, timeout: 10, via: via)
        defer { ch.close() }
        try stillWanted()
        guard let serverKey = LinkTLS.peerKey(conn) ?? seen.get() else { throw LinkError.protocolViolation("no server key") }
        guard serverKey != identity.publicKey else { throw LinkError.refused("That's this Mac.") }
        guard let exporter = LinkTLS.exporter(conn) else { throw LinkError.protocolViolation("no exporter") }
        let nonce = LinkPairing.nonce()
        let begin = try await ch.call("pair.begin", .json(PairBegin(name: config.name, model: config.model,
                                                                   commit: LinkPairing.commitment(nonce),
                                                                   share: alsoShare)), timeout: 10)
            .decode(PairBeginReply.self)
        let code = LinkPairing.code(exporter: exporter, clientKey: identity.publicKey, serverKey: serverKey,
                                    clientNonce: nonce, serverNonce: begin.nonce)
        showCode(code, begin.name)
        let result = try await ch.call("pair.reveal", .json(PairReveal(nonce: nonce)), timeout: (offered == nil ? IncomingPairing.lifetime : IncomingPairing.offeredLifetime) + 10)
            .decode(PairResult.self)
        guard result.ok else { throw LinkError.refused(result.reason ?? "Wrong code.") }
        let typed = LinkAddress(endpoint)   // nil for a Mac picked from the list
        // Linked from another network, that is where it is meant to work.
        let peer = LinkPeer(id: LinkIdentity.id(of: serverKey), publicKey: serverKey, name: begin.name,
                            model: begin.model, host: typed?.host, port: typed?.port, typed: typed,
                            allowSearch: alsoShare, allowFetch: alsoShare, allowElsewhere: ch.here ? nil : alsoShare,
                            theyAllowSearch: true, theyAllowFetch: true)
        try keep(peer)
        return peer
    }

    /// A Mac this one just linked with.
    private func keep(_ peer: LinkPeer) throws {
        guard !queue.sync(execute: { retired }) else { throw LinkError.closed }
        try peers.put(peer)
        refusals[peer.id] = nil
        queue.async { [self] in
            relinkedLocked(peer.id)
            reconcileLocked()
            dial(peer.id)
            notify()
        }
    }

    // MARK: - Through another Mac (LinkRelay)

    /// The connection to or from a linked Mac that is its own: what a stream may go on.
    private func direct(_ id: String) -> LinkChannel? {
        if let ch = conns[id]?.channel, ch.via == nil, !ch.isClosedOnQueue { return ch }
        guard let key = peers.peer(id)?.publicKey else { return nil }
        return incoming.values.first { $0.peerKey == key && $0.via == nil && !$0.isClosedOnQueue }
    }

    /// What this Mac tells `peer` it can connect it with. nil: nothing, and an Omni from before this says the same.
    private func offered(to peer: LinkPeer, _ ch: LinkChannel) -> [RelayMac]? {
        guard config.relays, ch.via == nil, peer.mayRelay(here: ch.here) else { return nil }
        return peers.all.filter { $0.id != peer.id && $0.takesRelay == true }.map { p in
            let way = direct(p.id)
            return RelayMac(id: p.id, publicKey: p.publicKey, name: p.name, model: p.model, online: way.map { p.mayRelay(here: $0.here) } ?? false,
                            searches: p.allowSearch, searched: p.theyAllowSearch)
        }
    }

    /// Tell every linked Mac what this one can connect it with, now rather than at its next ping. Once for
    /// what changes together.
    private var telling = false
    private func tellRelays() {
        guard !telling else { return }
        telling = true
        queue.asyncAfter(deadline: .now() + 0.2) { [self] in
            telling = false
            for p in peers.all where p.takesRelay == true { pushGrantsLocked(p) }
        }
    }

    private func noteRelays(_ macs: [RelayMac]?, from id: String) {
        guard let c = conns[id] else { return }
        let now = (macs ?? []).prefix(64).filter { $0.id != identity.id && LinkIdentity.id(of: $0.publicKey) == $0.id }
        guard now != c.relays else { linkOffered(); return }
        let before = Set(c.relays.filter(\.online).map(\.id))
        c.relays = now
        notify()
        // A linked Mac that could not be reached can be now, or another way.
        for m in now where m.online && !before.contains(m.id) {
            if let to = conns[m.id], to.state == .offline { to.backoff = 2; dial(m.id) }
            lookForBetter(m.id)
        }
        linkOffered()
    }

    /// Link what is offered, where this Mac is set to do that by itself. One of the two asks, the one whose id is
    /// lower, and the one that was just set to: it may be what the other waited for.
    private func linkOffered(justSet: Bool = false) {
        guard config.linksOffered, running else { return }
        for o in offersLocked() where !o.refused && (justSet || identity.id < o.id) && linking[o.id].map({ $0 < Date() }) ?? true {
            guard let mac = conns[o.via]?.relays.first(where: { $0.id == o.id }) else { continue }
            linking[o.id] = Date().addingTimeInterval(Self.autoLinkRetry)
            Task { [weak self] in
                guard let self else { return }
                do { _ = try await self.linkVouched(mac, via: o.via) } catch {
                    self.log("\(o.id): not linked by itself: \(error)")
                    // That Mac's answer, not a connection that failed: it asks when it is set to.
                    if case LinkError.remote(Self.takesACode) = error {
                        self.queue.async { self.linking[o.id] = Date().addingTimeInterval(Self.autoLinkRetry * 60) }
                    }
                }
            }
        }
    }

    /// Link with `mac` on the word of `via` for whose key it is. That Mac does the same, or refuses, and then it
    /// takes a code. What each may do on the other is what the Mac in the middle may.
    private func linkVouched(_ mac: RelayMac, via: String) async throws -> LinkPeer {
        guard let middle = peers.peer(via) else { throw LinkError.closed }
        let name = queue.sync { config.name }, model = queue.sync { config.model }
        let endpoint = try await through(via, to: mac.id)
        let ch = try await connect(NWConnection(to: endpoint, using: LinkTLS.parameters(identity: identity, queue: queue) { $0 == mac.publicKey }),
                                   timeout: 10, via: via)
        defer { ch.close() }
        let r: PairVouchedReply
        do {
            r = try await ch.call("pair.vouched", .json(PairVouched(name: name, model: model, share: middle.allowSearch, files: middle.allowFetch)), timeout: 10)
                .decode(PairVouchedReply.self)
        } catch LinkError.remote(let why) {
            if why == Self.declinedHere { refusals[mac.id] = .there; queue.async { self.notify() } }
            throw LinkError.remote(why)
        }
        let peer = Self.vouched(mac.id, mac.publicKey, r.name, r.model, middle, theyShare: r.share, theirFiles: r.files)
        try keep(peer)
        queue.async { self.log("\(mac.id): linked through \(via)") }
        return peer
    }

    private static func vouched(_ id: String, _ key: Data, _ name: String, _ model: String, _ middle: LinkPeer,
                                theyShare: Bool, theirFiles: Bool) -> LinkPeer {
        var p = LinkPeer(id: id, publicKey: key, name: name, model: model, allowSearch: middle.allowSearch, allowFetch: middle.allowFetch,
                         allowElsewhere: middle.allowSearch, theyAllowSearch: theyShare, theyAllowFetch: theirFiles)
        p.takesRelay = true
        return p
    }

    /// An address on this Mac whose connection comes out at the Mac `id`, by way of the linked Mac `via`.
    private func through(_ via: String, to id: String) async throws -> NWEndpoint {
        guard let ch = queue.sync(execute: { direct(via) }) else { throw LinkError.refused("offline") }
        let stream = try await ch.call("relay.open", .json(RelayOpen(to: id)), timeout: 10).decode(RelayOpened.self).stream
        return try await LinkDoor.open(.tcp, queue) { [weak self] conn in
            guard let self, let conn else { ch.carry(.end(stream)); return }
            self.relay.attach(conn, to: ch, stream: stream, queue: self.queue)
        }
    }

    /// In the middle: `peer`, on `ch`, asks for a connection to another linked Mac.
    private func carry(_ peer: LinkPeer, _ ch: LinkChannel, to id: String) async throws -> UInt64 {
        let (far, near, on) = try queue.sync { () throws -> (LinkChannel, UInt64, UInt64) in
            guard config.relays, ch.via == nil, peer.mayRelay(here: ch.here) else { throw LinkError.refused("Not a relay.") }
            guard id != peer.id, let p = peers.peer(id), p.takesRelay == true, let far = direct(id), p.mayRelay(here: far.here) else { throw LinkError.refused("offline") }
            guard relay.streams(on: ch) < LinkRelay.maxStreams, relay.streams(on: far) < LinkRelay.maxStreams else { throw LinkError.refused("Too many connections.") }
            let (near, on) = relay.join(ch, far)
            return (far, near, on)
        }
        do {
            _ = try await far.call("relay.in", .json(RelayIn(stream: on, from: peer.id, key: peer.publicKey)), timeout: 10)
        } catch {
            queue.async { self.relay.end(far, on) }
            throw error
        }
        return near
    }

    /// At the far end: a connection from `r.from`, carried by the linked Mac on `ch`. It arrives as any other does.
    private func arrive(_ r: RelayIn, _ ch: LinkChannel, _ via: String) async throws {
        try queue.sync {
            guard running, ch.via == nil, relay.streams(on: ch) < LinkRelay.maxStreams else { throw LinkError.refused("Too many connections.") }
        }
        let known = LinkIdentity.id(of: r.key) == r.from ? r.key : nil
        let params = LinkTLS.parameters(identity: identity, queue: queue) { _ in true }
        let door = try await LinkDoor.open(params, queue) { [weak self] conn in
            if let conn { self?.accept(conn, via: via, vouched: known) }
        }
        queue.async { [self] in relay.attach(NWConnection(to: door, using: .tcp), to: ch, stream: r.stream, queue: queue) }
    }

    /// An endpoint for an address the user typed: "host", "host:port", "[v6]:port".
    public static func endpoint(forAddress raw: String) -> NWEndpoint? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        var port = defaultPort
        if s.hasPrefix("[") , let close = s.firstIndex(of: "]") {
            let host = String(s[s.index(after: s.startIndex) ..< close])
            let rest = s[s.index(after: close)...]
            if rest.hasPrefix(":"), let p = UInt16(rest.dropFirst()) { port = p }
            return .hostPort(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!)
        }
        if s.filter({ $0 == ":" }).count == 1, let colon = s.lastIndex(of: ":") {
            guard let p = UInt16(s[s.index(after: colon)...]), p > 0 else { return nil }
            port = p
            s = String(s[..<colon])
        }
        guard !s.isEmpty, let p = NWEndpoint.Port(rawValue: port) else { return nil }
        return .hostPort(host: NWEndpoint.Host(s), port: p)
    }

    // MARK: - Up and down

    private func reconcileLocked() {
        guard !retired else { return }
        let want = windowOpen || !peers.all.isEmpty
        if want && !running { startLocked() }
        if !want && running { stopLocked() }
        guard running else { return }
        // Dial every linked Mac not already connected; drop connections to Macs no longer linked.
        let ids = Set(peers.all.map(\.id))
        for id in conns.keys where !ids.contains(id) { dropConn(id) }
        for id in ids where conns[id] == nil { conns[id] = PeerConn(); dial(id) }
    }

    private func startLocked() {
        running = true
        startListener(port: config.port)
        if config.bonjour { startBrowser() }
        let monitor = NWPathMonitor()
        paths = monitor
        monitor.pathUpdateHandler = { [weak self, weak monitor] path in   // on `queue`
            guard let self, let monitor, self.paths === monitor else { return }
            // The direct Wi-Fi link's own coming and going is one of these too, and would have kept itself up.
            let networks = path.status == .satisfied ? self.config.ownAddresses() : nil
            guard networks != self.networks else { return }
            self.networks = networks
            guard networks != nil else { return }
            // Another network: no Bonjour says that a Mac can be reached from here, so ask, rather than
            // at the end of a minute's backoff.
            for (id, c) in self.conns where c.state == .offline { c.backoff = 2; self.dial(id) }
            for id in self.conns.keys { self.lookForBetter(id) }
            self.wantWiFi()
        }
        monitor.start(queue: queue)
        wifi.onLog = { [weak self] in self?.log($0) }
        wifi.onFound = { [weak self] new in
            guard let self else { return }
            for id in new where self.conns[id]?.state == .offline || self.conns[id]?.state == .unlinked { self.revive(id) }
            // It comes and goes each minute: what it was measured at still holds.
            for id in new where self.conns[id].map({ $0.wifiTried.timeIntervalSinceNow < -Self.wayRetry }) ?? false { self.lookForBetter(id) }
            self.notify()
        }
        wantWiFi()
    }

    // MARK: - The direct Wi-Fi link

    /// Something changed that it may be the answer to: up for a minute.
    private func wantWiFi() {
        wifiUntil = Date().addingTimeInterval(Self.wifiAfterChange)
        tendWiFi()
    }

    /// Up or down, and when to look again. For a linked Mac that is not on a network with this one, and for
    /// whoever the Link window may find. AND WHILE A CONNECTION IS ON IT: taken down once connected, the radio link
    /// went with it, and every connection ended 20 s later, when its keepalives had gone unanswered.
    private func tendWiFi() {
        wifiTend?.cancel(); wifiTend = nil
        let used = conns.values.contains { $0.channel?.way == .wifi } || incoming.values.contains { $0.way == .wifi }
        let wanted = config.wifi && running && (windowOpen || used || peers.all.contains { p in
            guard p.takesWiFi == true, p.route == nil || p.route == LinkPeer.directly else { return false }
            let way = conns[p.id].flatMap { $0.state == .online ? $0.channel?.way : nil }
            return way != .network && way != .wifi
        })
        guard wanted else { if wifi.isOn { wifi.off(); notify() }; return }
        let now = Date(), second = now.timeIntervalSince1970.truncatingRemainder(dividingBy: 60)
        let kept = windowOpen || used || now < wifiUntil, up = kept || second < Self.wifiInMinute
        if up {
            wifi.on(LinkTLS.parameters(identity: identity, queue: queue, wifi: true) { _ in true }, service: wifiService(), own: identity.id, queue: queue) { [weak self] in self?.accept($0) }
        } else if wifi.isOn { wifi.off(); notify() }
        let next = kept ? (windowOpen || used ? 60 : wifiUntil.timeIntervalSince(now)) : up ? Self.wifiInMinute - second : 60 - second
        // Exact: a timer that macOS puts off by seconds has the two Macs looking past each other.
        let t = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
        t.schedule(wallDeadline: .now() + max(0.2, next + 0.05), leeway: .milliseconds(100))
        t.setEventHandler { [weak self] in self?.tendWiFi() }
        t.resume()
        wifiTend = t
    }

    private func wifiService() -> NWListener.Service {
        NWListener.Service(name: windowOpen ? config.name : identity.id, type: LinkWiFi.serviceType, domain: nil, txtRecord: txt())
    }

    private func stopLocked() {
        running = false
        paths?.cancel(); paths = nil; networks = nil
        listener?.cancel(); listener = nil; listening = nil
        browser?.cancel(); browser = nil
        discovered = [:]
        relay.endAll()
        linking = [:]
        wifiTend?.cancel(); wifiTend = nil
        wifi.off()
        for id in conns.keys { dropConn(id) }
        for ch in incoming.values { ch.close() }
        incoming = [:]
        for c in handshakes { c.cancel() }
        handshakes = []
        notify()
    }

    private func startListener(port: UInt16, fallback: Bool = true) {
        let params = LinkTLS.parameters(identity: identity, queue: queue) { _ in true }
        params.allowLocalEndpointReuse = true
        let l: NWListener
        do {
            l = try port == 0 ? NWListener(using: params) : NWListener(using: params, on: NWEndpoint.Port(rawValue: port)!)
        } catch {
            log("listener: \(error)")
            if fallback { startListener(port: 0, fallback: false) }
            return
        }
        listener = l
        if config.bonjour { l.service = bonjourService() }
        l.stateUpdateHandler = { [weak self, weak l] state in
            guard let self, let l, self.listener === l else { return }
            switch state {
            case .ready:
                self.listening = l.port?.rawValue
                self.log("listening on \(self.listening ?? 0)")
                self.notify()
            case .failed(let e):
                self.log("listener failed: \(e)")
                l.cancel()
                self.listener = nil; self.listening = nil
                // The fixed port is taken (a second copy of Omni, say): any port still works over
                // Bonjour, and the Link window shows which one for typing an address.
                if fallback, self.running { self.startListener(port: 0, fallback: false) }
                self.notify()
            default: break
            }
        }
        l.newConnectionHandler = { [weak self] c in self?.accept(c) }
        l.start(queue: queue)
    }

    private func bonjourService() -> NWListener.Service {
        NWListener.Service(name: windowOpen ? config.name : identity.id, type: Self.serviceType, domain: nil, txtRecord: txt())
    }

    /// The model, for its picture, only while the name is told too.
    private func txt() -> NWTXTRecord {
        var t = ["id": identity.id, "v": "1"]
        if windowOpen { t["m"] = config.model }
        return NWTXTRecord(t)
    }

    private func advertise() {
        guard config.bonjour else { return }
        listener?.service = bonjourService()
    }

    private func startBrowser() {
        let b = NWBrowser(for: .bonjourWithTXTRecord(type: Self.serviceType, domain: nil), using: .tcp)
        browser = b
        b.browseResultsChangedHandler = { [weak self, weak b] results, _ in
            guard let self, let b, self.browser === b else { return }
            var next: [String: Discovered] = [:]
            for r in results {
                guard case .service(let name, _, _, _) = r.endpoint,
                      case .bonjour(let txt) = r.metadata, let id = txt["id"], id != self.identity.id else { continue }
                // One Mac shows up once per interface; keep the first.
                if next[id] == nil { next[id] = Discovered(id: id, name: name, endpoint: r.endpoint, model: txt["m"]) }
            }
            let appeared = Set(next.keys).subtracting(self.discovered.keys)
            self.discovered = next
            // A linked Mac that just appeared is dialled now, not at the end of its backoff.
            for id in appeared where self.conns[id]?.state == .offline || self.conns[id]?.state == .unlinked { self.revive(id) }
            for id in appeared { self.lookForBetter(id) }
            self.notify()
        }
        b.stateUpdateHandler = { [weak self] s in
            guard let self else { return }
            if case .failed(let e) = s { self.log("browser failed: \(e)") }
            let problem = Self.discoveryProblem(s)
            if problem != self.discoveryBlocked { self.discoveryBlocked = problem; self.notify() }
        }
        b.start(queue: queue)
    }

    /// WHY NO MAC NEARBY CAN SHOW UP, when it is not "none is open". With Local Network access denied
    /// the browser waits with a policy error for good, and the sheet spun on "Open Link a Mac on the
    /// other Mac" with nothing anyone could open to end it. Only `.failed` was looked at.
    static func discoveryProblem(_ state: NWBrowser.State) -> String? {
        switch state {
        case .ready, .setup, .cancelled: return nil
        case .waiting(let e), .failed(let e):
            if case .dns(let code) = e, code == DNSServiceErrorType(kDNSServiceErr_PolicyDenied) {
                return "Local Network access is off for Omni. Turn it on in System Settings > Privacy & Security > Local Network."
            }
            return "Macs nearby can't be listed right now (\(e.localizedDescription))."
        @unknown default: return nil
        }
    }
    /// What the sheet says for a denied Local Network (a test seam shows it without the prompt).
    public static var localNetworkDenied: String { discoveryProblem(.waiting(.dns(DNSServiceErrorType(kDNSServiceErr_PolicyDenied)))) ?? "" }
    private var discoveryBlocked: String?
    /// Why nearby Macs cannot be listed, or nil (`discoveryProblem`).
    public var discoveryIssue: String? { queue.sync { discoveryBlocked } }

    // MARK: - Outgoing: one connection per linked Mac

    private func dial(_ id: String) {
        guard running, let peer = peers.peer(id) else { return }
        let c = conns[id] ?? { let n = PeerConn(); conns[id] = n; return n }()
        guard c.state == .offline else { return }
        c.retry?.cancel(); c.retry = nil
        let ways = self.ways(peer).flatMap(\.ways)
        // Nowhere to dial until Bonjour sees it, or it comes to this Mac.
        guard !ways.isEmpty else { _ = adopt(id); return }
        c.state = .connecting
        c.generation += 1
        let gen = c.generation
        notify()
        let key = peer.publicKey
        c.attempt = Task { [weak self, ways] in
            guard let self else { return }
            do {
                let ch = try await self.reach(ways, id, key: key)
                do {
                    let hello = try await ch.call("hello", .json(self.queue.sync { self.helloLocked() }), timeout: 10).decode(HelloReply.self)
                    self.queue.async { self.connected(id, gen: gen, channel: ch, hello: hello) }
                } catch {
                    ch.close()
                    throw error
                }
            } catch {
                self.queue.async {
                    guard let c = self.conns[id], c.generation == gen else { return }
                    c.attempt = nil
                    if case LinkError.remote(let text) = error, text == Self.notLinked {
                        c.state = .unlinked
                        self.log("\(id): unlinked on the other Mac")
                        self.notify()
                        let item = DispatchWorkItem { [weak self] in self?.revive(id) }
                        c.retry?.cancel()
                        c.retry = item
                        self.queue.asyncAfter(deadline: .now() + Self.unlinkedRetry, execute: item)
                        return
                    }
                    if !self.adopt(id) { self.failed(id, why: "\(error)") }
                }
            }
        }
    }

    /// Where to dial a linked Mac: an address, its Wi-Fi, or another linked Mac.
    private enum Way { case at(NWEndpoint), wifi(NWEndpoint, NWInterface), through(String) }

    /// The ways to a linked Mac that the user allows, by kind. This network first: what that Mac allows can hang on
    /// where it is reached from.
    private func ways(_ peer: LinkPeer) -> [(kind: LinkWay, ways: [Way])] {
        var out: [(kind: LinkWay, ways: [Way])] = []
        if peer.route == nil || peer.route == LinkPeer.directly {
            let known = peer.addresses.compactMap(\.endpoint), isHere = config.isHere
            let here = [discovered[peer.id]?.endpoint].compactMap { $0 } + known.filter { isHere($0) && LinkNetwork.way($0, nil, here: true) == .network }
            let away = known.filter { LinkNetwork.way($0, nil, here: isHere($0)) == .elsewhere }
            if !here.isEmpty { out.append((.network, here.map { .at($0) })) }
            if !away.isEmpty { out.append((.elsewhere, away.map { .at($0) })) }
            if let f = wifi.found[peer.id] { out.append((.wifi, [.wifi(f.endpoint, f.interface)])) }
        }
        for (via, m) in conns.sorted(by: { $0.key < $1.key }) where m.state == .online && m.channel?.via == nil && (peer.route == nil || peer.route == via)
            && m.relays.contains(where: { $0.id == peer.id && $0.online }) {
            out.append((.through(via), [.through(via)]))
        }
        return out
    }

    /// ONE CONNECTION IS ENOUGH. Each Mac dialled the other and asked only on the connection it had opened, so a Mac
    /// that could reach this one and not be reached (a café's network, an SSH tunnel with one port) was offline here
    /// with its connection up. Where this Mac's own does not come up, it uses that one.
    private func adopt(_ id: String) -> Bool {
        guard running, let c = conns[id], c.state != .online, let peer = peers.peer(id),
              let ch = incoming.values.filter({ $0.peerKey == peer.publicKey && !$0.isClosedOnQueue && allowed($0.via, by: peer.route) })
                .min(by: { ($0.via == nil ? 0 : 1) < ($1.via == nil ? 0 : 1) }) else { return false }
        c.retry?.cancel(); c.retry = nil
        c.attempt?.cancel()
        c.state = .connecting
        c.generation += 1
        let gen = c.generation
        c.attempt = Task { [weak self] in
            guard let self else { return }
            do {
                let hello = try await ch.call("hello", .json(self.queue.sync { self.helloLocked() }), timeout: 10).decode(HelloReply.self)
                self.queue.async { self.connected(id, gen: gen, channel: ch, hello: hello, theirs: true) }
            } catch {
                self.queue.async {
                    guard let c = self.conns[id], c.generation == gen else { return }
                    c.attempt = nil
                    self.failed(id, why: "\(error)")
                }
            }
        }
        return true
    }

    /// The first of `ways` where the Mac `id`, with `key`, answers. They start one after another,
    /// `addressStagger` apart, and run together from there, so an address that is no longer that Mac's
    /// (another network's, a VPN that is off) does not hold up the one that is. Another Mac is asked to
    /// carry the connection only once its own addresses have had a moment.
    private func reach(_ ways: [Way], _ id: String, key: Data) async throws -> LinkChannel {
        try await withThrowingTaskGroup(of: Result<LinkChannel, Error>.self) { group in
            let own = ways.contains { if case .through = $0 { false } else { true } }
            for (i, way) in ways.enumerated() {
                var wait = Double(i) * Self.addressStagger
                if case .through = way, own { wait += Self.relayHeadStart }
                group.addTask { [wait] in
                    if wait > 0 { try? await Task.sleep(for: .seconds(wait)) }
                    if Task.isCancelled { return .failure(LinkError.cancelled) }
                    do {
                        let endpoint: NWEndpoint
                        var via: String?, wifi: NWInterface?
                        switch way {
                        case .at(let e): endpoint = e
                        case .wifi(let e, let i): endpoint = e; wifi = i
                        case .through(let v): endpoint = try await self.through(v, to: id); via = v
                        }
                        let conn = NWConnection(to: endpoint, using: LinkTLS.parameters(identity: self.identity, queue: self.queue, wifi: wifi != nil, on: wifi) { $0 == key })
                        return .success(try await self.connect(conn, timeout: Self.connectTimeout, via: via))
                    } catch { return .failure(error) }
                }
            }
            var won: LinkChannel?, why: Error?
            for try await r in group {
                switch r {
                case .success(let ch):
                    if won == nil { won = ch; group.cancelAll() } else { ch.close() }
                case .failure(let e):
                    if why == nil { why = e }
                }
            }
            if let won { return won }
            throw why ?? LinkError.closed
        }
    }

    /// This connection is no longer the link's, and neither is its close.
    private func letGo(_ c: PeerConn) {
        c.generation += 1
        c.attempt?.cancel(); c.attempt = nil
        c.ping?.cancel(); c.ping = nil
        c.channel = nil
        c.state = .offline
    }

    // MARK: - The best way

    /// THE BEST WAY TO A LINKED MAC IS THE ONE THAT MEASURES BEST, not a kind's rank: the first to answer is used at
    /// once, and the others are then tried beside it, one after another, with a request and a small file's worth of
    /// bytes each. On a network with it there is nothing better to find.
    private func lookForBetter(_ id: String) {
        guard let c = conns[id], c.state == .online, c.due == nil else { return }
        let item = DispatchWorkItem { [weak self] in
            self?.conns[id]?.due = nil
            self?.measureWays(id)
        }
        c.due = item
        let since = Double(DispatchTime.now().uptimeNanoseconds - c.tried.uptimeNanoseconds) / 1e9
        queue.asyncAfter(deadline: .now() + max(Self.wayDelay, c.fresh ? 0 : Self.wayPause - since), execute: item)
    }

    private struct Measured { var channel: LinkChannel; var hello: HelloReply; var cost: Double }

    private func measureWays(_ id: String) {
        guard let c = conns[id], c.state == .online, let now = c.channel, c.trial == nil, let peer = peers.peer(id) else { return }
        let shares = peer.theyAllowSearch
        guard now.way != .network || !shares else { return }
        // A file on its way would make the way it is on look slow, and be slowed. One Mac that never stops asking
        // is measured all the same.
        if now.isBusy, c.putOff < 15 { c.putOff += 1; c.fresh = true; lookForBetter(id); return }
        c.putOff = 0
        c.fresh = false
        let others = ways(peer).filter { $0.kind != now.way }
        c.tried = .now()
        if now.way == .wifi || others.contains(where: { $0.kind == .wifi }) { c.wifiTried = Date() }
        guard !others.isEmpty else { return }
        let gen = c.generation, key = peer.publicKey
        c.trial = Task { [weak self] in
            guard let self else { return }
            let current = await self.cost(now)
            var best: Measured?
            for (kind, ways) in others {
                guard !Task.isCancelled, let ch = try? await self.reach(ways, id, key: key) else { continue }
                guard let hello = try? await ch.call("hello", .json(self.queue.sync { self.helloLocked() }), timeout: 10).decode(HelloReply.self),
                      let cost = await self.cost(ch),
                      Self.better(cost, hello.allowSearch, ch.way, than: best?.cost ?? current, best?.hello.allowSearch ?? shares, best?.channel.way ?? now.way) else {
                    ch.close(); continue
                }
                best?.channel.close()
                best = Measured(channel: ch, hello: hello, cost: cost)
                if kind == .network { break }
            }
            self.queue.async { [best] in
                self.log("\(id): ways measured: \(Self.name(now.way)) \(Self.ms(current))\(best.map { ", \(Self.name($0.channel.way)) \(Self.ms($0.cost)) is better" } ?? ", nothing better of \(others.map { Self.name($0.kind) })")")
                guard let c = self.conns[id] else { best?.channel.close(); return }
                c.trial = nil
                guard let best else { return }
                guard c.generation == gen, c.state == .online else { best.channel.close(); return }
                self.letGo(c)
                self.connected(id, gen: c.generation, channel: best.channel, hello: best.hello, measured: true)
                // What was asked on the old one is still answered there. One that Mac opened is that Mac's to close.
                if self.incoming[ObjectIdentifier(now)] == nil { self.queue.asyncAfter(deadline: .now() + 30) { now.close() } }
            }
        }
    }

    /// Seconds that a request and 256 KB take on it: the middle one of five pings, and the bytes. An Omni that has
    /// no "measure" is compared by its pings. nil: it does not answer, or not in ten seconds.
    private func cost(_ ch: LinkChannel) async -> Double? {
        func seconds(_ method: String, _ m: LinkMessage) async -> Double? {
            let t = DispatchTime.now().uptimeNanoseconds
            do { _ = try await ch.call(method, m, timeout: 10) } catch LinkError.remote { return 0 } catch { return nil }
            return Double(DispatchTime.now().uptimeNanoseconds - t) / 1e9
        }
        var pings: [Double] = []
        for _ in 0 ..< 5 { guard let s = await seconds("ping", LinkMessage()) else { return nil }; pings.append(s) }
        guard let ask = try? LinkMessage.json(Measure(bytes: Self.measured)), let bytes = await seconds("measure", ask) else { return nil }
        return pings.sorted()[2] + bytes
    }
    private static let measured = 256 << 10
    /// Not zeros: SSH can compress what it forwards.
    private static let noise = LinkMessage(blob: Data((0 ..< measured).map { _ in UInt8.random(in: 0 ... 255) }))

    /// A way on which it shares beats one on which it does not. Then the quicker by a third, so that two alike do not
    /// take turns; and the direct Wi-Fi link has to win by more, because all else on either Mac's Wi-Fi pays for it.
    static func better(_ a: Double, _ aShares: Bool, _ aWay: LinkWay, than b: Double?, _ bShares: Bool, _ bWay: LinkWay) -> Bool {
        guard aShares == bShares else { return aShares }
        guard let b else { return true }
        return a * (aWay == .wifi ? 1.5 : 1) < 0.7 * b * (bWay == .wifi ? 1.5 : 1)
    }

    private static func name(_ w: LinkWay) -> String {
        switch w { case .network: "network"; case .wifi: "direct Wi-Fi"; case .elsewhere: "elsewhere"; case .through(let id): "through \(id.prefix(6))" }
    }
    private static func ms(_ s: Double?) -> String { s.map { String(format: "%.0f ms", $0 * 1000) } ?? "no answer" }

    /// A new pairing replaces whatever the old link had come to. `.unlinked` outlived it, because a
    /// dial only starts from `.offline`: the sheet said linked and the row said Unlinked until someone
    /// pressed Reconnect.
    private func relinkedLocked(_ id: String) {
        guard let c = conns[id] else { return }
        // A dial from before the pairing: its "not linked" is about the old link, and landing after
        // this it parked the row at Unlinked again.
        if c.state == .connecting {
            c.generation += 1
            c.attempt?.cancel(); c.attempt = nil
            c.state = .offline
        }
        guard c.state == .unlinked else { return }
        c.retry?.cancel(); c.retry = nil
        c.state = .offline
        c.backoff = 2
    }

    /// Dial a Mac that may trust this one again. `.unlinked` had no way back but Reconnect, because a
    /// dial only starts from `.offline`.
    private func revive(_ id: String) {
        guard let c = conns[id], c.state == .unlinked || c.state == .offline else { return }
        if c.state == .unlinked { relinkedLocked(id) }
        dial(id)
    }

    /// `theirs`: that Mac opened it (`adopt`), so it is served already, and its port is no address of that Mac's.
    private func connected(_ id: String, gen: Int, channel ch: LinkChannel, hello: HelloReply, theirs: Bool = false, measured: Bool = false) {
        guard let c = conns[id], c.generation == gen, running else { if !theirs { ch.close() }; return }
        c.attempt = nil
        c.channel = ch
        c.state = .online
        c.wasOnline = true
        c.backoff = 2
        peers.update(id) { p in
            p.name = hello.name
            p.model = hello.model
            p.theyAllowSearch = hello.allowSearch
            p.theyAllowFetch = hello.allowFetch
            p.theyAllowHereOnly = hello.hereOnly
            p.theyAllowClipboard = hello.clipboard
            p.theyAllowElsewhere = hello.elsewhere
            p.takesRelay = hello.relay
            p.takesWiFi = hello.wifi
            if !theirs, ch.way != .wifi, let a = LinkAddress(ch.connection.currentPath?.remoteEndpoint) { p.host = a.host; p.port = a.port }
            p.reported = LinkNetwork.accepted(hello.addresses) ?? p.reported
        }
        if !theirs {
            ch.setHandler(handler(forLinked: id, channel: ch))
            setCarrier(ch)
        }
        ch.onClose { [weak self] _ in
            guard let self else { return }
            self.queue.async {
                guard let c = self.conns[id], c.generation == gen else { return }
                c.channel = nil
                c.ping?.cancel(); c.ping = nil
                c.state = .offline
                // That Mac moved to a better way: its new connection is here before the old one goes.
                if !(theirs && self.adopt(id)) { self.failed(id, why: "closed") }
                self.tellRelays()
            }
        }
        // A frozen Mac keeps its TCP connection up - the kernel answers for it - so liveness is a
        // request it has to answer, not the socket.
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + Self.pingInterval, repeating: Self.pingInterval)
        let timeout = Self.pingTimeout
        t.setEventHandler { [weak self, weak ch] in
            guard let ch else { return }
            let asked = DispatchTime.now()
            Task {
                do {
                    let reply = try await ch.call("ping", timeout: timeout)
                    self?.pinged(id, gen: gen, reply)
                } catch {
                    // Its answer can be behind a file on a slow line. While anything comes, it is there.
                    ch.queue.async { if ch.heard < asked { ch.close() } }
                }
            }
            if let self, let c = self.conns[id], ch.way != .network,
               Double(asked.uptimeNanoseconds - c.tried.uptimeNanoseconds) / 1e9 > Self.wayRetry { self.lookForBetter(id) }
        }
        t.resume()
        c.ping = t
        log("\(id): online, \(Self.name(ch.way))\(theirs ? ", on its own connection" : "")")
        notify()
        c.fresh = !measured
        if !measured { lookForBetter(id) }
        tendWiFi()
        noteRelays(hello.macs, from: id)
        tellRelays()
    }

    private func setCarrier(_ ch: LinkChannel) {
        guard ch.via == nil else { return }
        ch.setCarrier { [weak self, weak ch] f in if let self, let ch { self.relay.handle(f, from: ch) } }
        ch.onClose { [weak self, weak ch] _ in
            guard let self, let ch else { return }
            self.queue.async { [relay = self.relay] in relay.closed(ch) }
        }
    }

    /// A ping's reply is also what that Mac grants now and its service generation, so a grants push
    /// that was lost, or a model it switched since, is put right within a ping. The reply from a Mac
    /// before this release has no body, and its pings ignore this one's.
    private func pinged(_ id: String, gen: Int, _ reply: LinkMessage) {
        guard !reply.body.isEmpty, let r = try? reply.decode(PingReply.self) else { return }
        queue.async { [self] in
            guard let c = conns[id], c.generation == gen else { return }
            let before = peers.peer(id)
            let after = peers.update(id) { p in
                p.theyAllowSearch = r.allowSearch; p.theyAllowFetch = r.allowFetch; p.theyAllowHereOnly = r.hereOnly
                p.theyAllowClipboard = r.clipboard
                p.theyAllowElsewhere = r.elsewhere
                p.reported = LinkNetwork.accepted(r.addresses) ?? p.reported
            }
            let moved = c.serviceGeneration != r.generation
            c.serviceGeneration = r.generation
            if moved || before != after { notify() }
            if before?.reported != after?.reported || before?.theyAllowSearch != after?.theyAllowSearch { lookForBetter(id) }
            noteRelays(r.macs, from: id)
        }
    }

    private func failed(_ id: String, why: String) {
        guard let c = conns[id] else { return }
        c.state = .offline
        c.channel = nil
        c.serviceGeneration = nil
        c.relays = []
        notify()
        guard running else { return }
        if c.wasOnline { c.wasOnline = false; wantWiFi() }
        let delay = c.backoff
        c.backoff = min(c.backoff * 2, 60)
        let item = DispatchWorkItem { [weak self] in self?.dial(id) }
        c.retry = item
        queue.asyncAfter(deadline: .now() + delay, execute: item)
        log("\(id): offline (\(why)); retry in \(Int(delay)) s")
    }

    private func dropConn(_ id: String) {
        guard let c = conns.removeValue(forKey: id) else { return }
        c.generation += 1
        c.retry?.cancel()
        c.ping?.cancel()
        c.attempt?.cancel()
        c.trial?.cancel()
        c.due?.cancel()
        c.channel?.close()
    }

    private func helloLocked() -> Hello {
        Hello(name: config.name, model: config.model, version: config.version, proto: 1, port: listening, addresses: addressesLocked(), relay: true, wifi: config.wifi ? true : nil)
    }

    /// This Mac's addresses, as a linked Mac is told them.
    private func addressesLocked() -> [LinkAddress] {
        guard let port = listening else { return [] }
        return config.ownAddresses().map { LinkAddress(host: $0, port: port) }
    }

    /// What `peer` may do on this connection, as it is told: a grant it cannot use from there is none,
    /// which an Omni from before `hereOnly` shows as not sharing.
    /// On `queue`.
    private func grants(_ peer: LinkPeer, _ ch: LinkChannel) -> Grants {
        Grants(allowSearch: peer.maySearch(here: ch.here), allowFetch: peer.mayFetch(here: ch.here),
               hereOnly: peer.allowSearch && !peer.maySearch(here: ch.here) ? true : nil,
               clipboard: peer.maySeeClipboard(here: ch.here) ? true : nil, elsewhere: peer.allowElsewhere == true, macs: offered(to: peer, ch))
    }

    /// Bring `conn` to ready and wrap it, or throw. TLS 1.3 lets the client report ready before
    /// the server has judged its certificate; a refused client then sees its first request fail.
    func connect(_ conn: NWConnection, timeout: Double, via: String? = nil) async throws -> LinkChannel {
        let q = queue
        if Task.isCancelled { throw LinkError.cancelled }
        let isHere = q.sync { config.isHere }
        let ch: LinkChannel
        do {
            ch = try await withTaskCancellationHandler {
                try await bringUp(conn, timeout: timeout, q, via, isHere)
            } onCancel: {
                conn.cancel()
            }
        } catch {
            throw Task.isCancelled ? LinkError.cancelled : error
        }
        ch.start()
        return ch
    }

    private func bringUp(_ conn: NWConnection, timeout: Double, _ q: DispatchQueue, _ via: String?,
                         _ isHere: @escaping @Sendable (NWEndpoint?) -> Bool) async throws -> LinkChannel {
        try await withCheckedThrowingContinuation { cont in
            let done = Locked(false)
            @Sendable func finish(_ r: Result<LinkChannel, Error>) {
                guard !done.get() else { return }
                done.set(true)
                cont.resume(with: r)
            }
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    guard let key = LinkTLS.peerKey(conn) else { finish(.failure(LinkError.protocolViolation("no peer key"))); return }
                    let end = conn.currentPath?.remoteEndpoint, here = via == nil && isHere(end)
                    finish(.success(LinkChannel(connection: conn, peerKey: key, queue: q, here: here,
                                                way: via.map { .through($0) } ?? LinkNetwork.way(end, conn.currentPath, here: here)) { _, _ in
                        throw LinkError.refused("not serving on this connection")
                    }))
                case .failed(let e): finish(.failure(e))
                case .waiting(let e): conn.cancel(); finish(.failure(e))
                case .cancelled: finish(.failure(LinkError.closed))
                default: break
                }
            }
            // Only a connection that has NOT come up is cut: this used to cancel unconditionally, so
            // every link died `timeout` seconds after it connected.
            q.asyncAfter(deadline: .now() + timeout) { [weak conn] in
                guard !done.get() else { return }
                conn?.cancel()
                finish(.failure(LinkError.timeout))
            }
            conn.start(queue: q)
        }
    }

    // MARK: - Incoming

    /// `via` carries it, and says the Mac with the key `vouched` is at its other end.
    private func accept(_ conn: NWConnection, via: String? = nil, vouched: Data? = nil) {
        guard running else { conn.cancel(); return }
        conn.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.handshakes.removeAll { $0 === conn }
                guard let key = LinkTLS.peerKey(conn) else { conn.cancel(); return }
                let known = self.peers.peer(key: key)
                let answers = self.windowOpen || key == vouched ? Self.strangerAnswers : 1
                let end = conn.currentPath?.remoteEndpoint ?? conn.endpoint, here = via == nil && self.config.isHere(end)
                let ch = LinkChannel(connection: conn, peerKey: key, queue: self.queue, here: here,
                                     way: via.map { .through($0) } ?? LinkNetwork.way(end, conn.currentPath, here: here), vouched: key == vouched, allowance: known == nil ? .init(answers: answers) : nil) { _, _ in throw LinkError.closed }
                let oid = ObjectIdentifier(ch)
                self.incoming[oid] = ch
                if let peer = known {
                    // A Mac this one still trusts can pair again: it may have unlinked this one
                    // while this one was away, and a new code replaces the old link.
                    let linked = self.handler(forLinked: peer.id, channel: ch), pairing = self.pairingHandler(ch)
                    ch.setHandler { m, msg in m.hasPrefix("pair.") ? try await pairing(m, msg) : try await linked(m, msg) }
                    self.setCarrier(ch)
                } else {
                    ch.setHandler(self.pairingHandler(ch))
                    self.admitStranger(oid, ch)
                }
                ch.onClose { [weak self] _ in
                    guard let self else { return }
                    self.queue.async {
                        self.incoming[oid] = nil
                        self.strangers[oid] = nil
                        if ch.way == .wifi { self.tendWiFi() }
                        if self.pairingOwner == oid { self.pairingOwner = nil }
                        self.vouchedPairings = self.vouchedPairings.filter { $0.value != oid }
                    }
                }
                ch.start()
            case .failed, .cancelled:
                self.handshakes.removeAll { $0 === conn }
            case .waiting:
                conn.cancel()
            default: break
            }
        }
        // A client that connects and never finishes its handshake does not hold the socket, and many of
        // them do not hold many.
        if handshakes.count >= Self.maxHandshakes { handshakes.removeFirst().cancel() }
        handshakes.append(conn)
        // Weakly: a cancelled connection still in its handshake keeps its socket until it is let go of.
        queue.asyncAfter(deadline: .now() + 15) { [weak conn] in
            if let conn, conn.state != .ready { conn.cancel() }
        }
        conn.start(queue: queue)
    }

    /// A key this Mac does not know gets a connection for free, so it does not get to keep it: a
    /// time limit while it is not the one pairing, and a cap with the oldest giving way, so that
    /// nobody can fill the Mac with sockets or keep an honest pairing out.
    private func admitStranger(_ oid: ObjectIdentifier, _ ch: LinkChannel) {
        if strangers.count >= Self.maxStrangers,
           let oldest = strangers.filter({ !isPairing($0.key) }).min(by: { $0.value < $1.value })?.key {
            incoming[oldest]?.close()
            strangers[oldest] = nil
        }
        strangers[oid] = Date()
        scheduleStrangerCheck(oid, ch)
    }

    private func scheduleStrangerCheck(_ oid: ObjectIdentifier, _ ch: LinkChannel) {
        queue.asyncAfter(deadline: .now() + Self.strangerTimeout) { [weak self, weak ch] in
            guard let self, let ch, self.strangers[oid] != nil else { return }
            if self.isPairing(oid) { self.scheduleStrangerCheck(oid, ch); return }   // pairing: bounded by its own timers
            self.log("closing an idle connection from an unknown key")
            ch.close()
        }
    }

    static let notLinked = "not linked"
    static let windowClosed = "Open Link a Mac on that Mac first."
    static let declinedHere = "Declined on that Mac."
    static let takesACode = "That Mac asks for a code."

    private func handler(forLinked id: String, channel ch: LinkChannel) -> LinkChannel.Handler {
        { [weak self, weak ch] method, msg in
            guard let self, let ch else { throw LinkError.closed }
            guard let peer = self.peers.peer(id), peer.publicKey == ch.peerKey else { throw LinkError.remote(Self.notLinked) }
            switch method {
            case "hello":
                let h = try msg.decode(Hello.self)
                // An address on the direct Wi-Fi link is made anew each time, and answers nobody later.
                let remote = ch.way == .wifi ? nil : LinkAddress(ch.connection.currentPath?.remoteEndpoint)
                self.peers.update(id) { p in
                    p.name = h.name; p.model = h.model
                    if let port = h.port, let remote { p.host = remote.host; p.port = port }
                    p.reported = LinkNetwork.accepted(h.addresses) ?? p.reported
                    p.takesRelay = h.relay
                    p.takesWiFi = h.wifi
                }
                // A Mac that paired by coming to this one is only now reachable from here: dial it back.
                // Also from Unlinked: a Mac that says hello trusts this one (its file came back).
                self.queue.async {
                    self.revive(id)
                    self.notify()
                    self.tellRelays()
                    self.queue.asyncAfter(deadline: .now() + Self.adoptDelay) { _ = self.adopt(id) }
                }
                let (c, addresses, g) = self.queue.sync { (self.config, self.addressesLocked(), self.grants(peer, ch)) }
                return try .json(HelloReply(name: c.name, model: c.model, version: c.version, proto: 1,
                                            allowSearch: g.allowSearch, allowFetch: g.allowFetch, hereOnly: g.hereOnly,
                                            clipboard: g.clipboard, elsewhere: g.elsewhere, addresses: addresses, relay: true, wifi: c.wifi ? true : nil, macs: g.macs))
            case "ping":
                let (g, addresses) = self.queue.sync { (self.grants(peer, ch), self.addressesLocked()) }
                return try .json(PingReply(allowSearch: g.allowSearch, allowFetch: g.allowFetch, hereOnly: g.hereOnly, clipboard: g.clipboard, elsewhere: g.elsewhere,
                                           generation: self.service.serviceGeneration,
                                           addresses: addresses, macs: g.macs))
            case "grants":
                // The other Mac changed what it lets this one do.
                let g = try msg.decode(Grants.self)
                self.peers.update(id) { p in
                    p.theyAllowSearch = g.allowSearch; p.theyAllowFetch = g.allowFetch; p.theyAllowHereOnly = g.hereOnly
                    p.theyAllowClipboard = g.clipboard
                    p.theyAllowElsewhere = g.elsewhere
                }
                self.queue.async { self.notify(); if ch.via == nil { self.noteRelays(g.macs, from: id) } }
                return LinkMessage()
            case "measure":
                return LinkMessage(blob: Self.noise.blob.prefix(max(0, try msg.decode(Measure.self).bytes)))
            case "relay.open":
                return try .json(RelayOpened(stream: try await self.carry(peer, ch, to: msg.decode(RelayOpen.self).to)))
            case "relay.in":
                try await self.arrive(msg.decode(RelayIn.self), ch, id)
                return LinkMessage()
            case "unlink":
                self.queue.async {
                    guard !self.retired else { return }
                    self.log("\(id): unlinked by the other Mac")
                    self.refusals[id] = .there
                    self.dropConn(id)
                    self.peers.remove(id)
                    self.reconcileLocked()
                    self.notify()
                }
                return LinkMessage()
            default:
                guard peer.allowSearch else { throw LinkError.refused("Not sharing with \(peer.name).") }
                guard peer.maySearch(here: ch.here) else { throw LinkError.refused("Not sharing with \(peer.name) from another network.") }
                if Self.fetchMethods.contains(method), !peer.mayFetch(here: ch.here) {
                    throw LinkError.refused("Opening files is off.")
                }
                return try await self.service.serve(method, msg, peer: peer)
            }
        }
    }

    /// Tell a linked Mac what this one now grants it (after a switch in the sidebar).
    public func pushGrants(_ id: String) {
        guard let p = peers.peer(id) else { return }
        queue.sync {
            pushGrantsLocked(p)
            tellRelays()    // whether it may search this Mac is on the others' map
        }
    }

    private func pushGrantsLocked(_ p: LinkPeer) {
        guard let ch = incoming.values.first(where: { $0.peerKey == p.publicKey && !$0.isClosedOnQueue }) ?? conns[p.id]?.channel else { return }
        let g = grants(p, ch)
        Task { _ = try? await ch.call("grants", .json(g), timeout: 5) }
    }

    // MARK: - Pairing, server side

    /// One connection's walk through pairing. Each frame runs in its own task, so all of it is read
    /// and written on `queue`: a client that sent frames without waiting could overlap them.
    private final class ServerPairing: @unchecked Sendable {
        enum Stage {
            case idle
            case begun(PairBegin, nonce: Data, attempt: Int)
            case waitingForCode
        }
        var stage = Stage.idle
        var attempts = 0
    }

    /// Give back the slot, if `owner` holds it. `stage` ends with it. On `queue`.
    private func endPairing(_ st: ServerPairing, owner: ObjectIdentifier) {
        st.stage = .idle
        if pairingOwner == owner { pairingOwner = nil }
        vouchedPairings = vouchedPairings.filter { $0.value != owner }
    }

    private func pairingHandler(_ ch: LinkChannel) -> LinkChannel.Handler {
        let st = ServerPairing()
        let owner = ObjectIdentifier(ch)
        return { [weak self, weak ch] method, msg in
            guard let self, let ch else { throw LinkError.closed }
            switch method {
            case "pair.begin":
                // BEFORE THE SLOT. A begin that does not decode held it with no release installed:
                // every later request heard "busy" until the app was relaunched.
                let b = try msg.decode(PairBegin.self)
                let nonce = LinkPairing.nonce()
                let c: Config = try self.queue.sync {
                    // Without this Mac's name: anyone who can connect is told this.
                    // A Mac that a linked one vouches for may ask with the window closed, until it is refused.
                    if !self.windowOpen, !ch.vouched { throw LinkError.refused(Self.windowClosed) }
                    if !self.windowOpen, self.refusals[ch.peerID] == .here { throw LinkError.refused(Self.declinedHere) }
                    if ch.vouched {
                        // Both users pressed Link: the Mac whose id is lower asks, and the other types.
                        let id = ch.peerID
                        if self.vouchedPairings[id] != nil || self.askingOffered.contains(id) && self.identity.id < id || self.vouchedPairings.count >= Self.maxVouchedPairings {
                            throw LinkError.refused("\(self.config.name) is asking already.")
                        }
                        self.vouchedPairings[id] = owner
                    } else {
                        if self.pairingOwner != nil || self.outgoingPairings > 0 {
                            throw LinkError.refused("\(self.config.name) is busy linking another Mac.")
                        }
                        self.pairingOwner = owner
                    }
                    st.attempts += 1
                    let attempt = st.attempts
                    st.stage = .begun(b, nonce: nonce, attempt: attempt)
                    // A client that begins and goes silent must not hold the slot for as long as it
                    // stays connected. Its close frees the slot too (see accept).
                    self.queue.asyncAfter(deadline: .now() + Self.pairingBeginTimeout) { [weak self, weak ch] in
                        guard let self, case .begun(_, _, let a) = st.stage, a == attempt else { return }
                        self.log("pairing: no reveal in time")
                        self.endPairing(st, owner: owner)
                        ch?.close()
                    }
                    return self.config
                }
                return try .json(PairBeginReply(name: c.name, model: c.model, nonce: nonce))
            case "pair.reveal":
                // One reveal per begin, whatever it holds: anything wrong with it gives the slot back.
                let begun: (PairBegin, Data)? = self.queue.sync {
                    guard case .begun(let b, let nonce, _) = st.stage else { return nil }
                    st.stage = .waitingForCode
                    return (b, nonce)
                }
                guard let (b, nonce) = begun else { throw LinkError.protocolViolation("reveal before begin") }
                func refuse(_ e: LinkError) -> LinkError { self.queue.async { self.endPairing(st, owner: owner) }; return e }
                guard let r = try? msg.decode(PairReveal.self) else {
                    throw refuse(.protocolViolation("\(PairReveal.self) did not decode"))
                }
                guard LinkPairing.commitment(r.nonce) == b.commit else { throw refuse(.refused("Pairing failed.")) }
                // The window again: nobody pops a sheet on a Mac that is not pairing, and a client
                // that began while it was open could otherwise do so at any later time.
                let (open, myName) = self.queue.sync { (self.windowOpen, self.config.name) }
                guard open || ch.vouched else { throw refuse(.refused(Self.windowClosed)) }
                guard let exporter = LinkTLS.exporter(ch.connection) else { throw refuse(.protocolViolation("no exporter")) }
                let code = LinkPairing.code(exporter: exporter, clientKey: ch.peerKey, serverKey: self.identity.publicKey,
                                            clientNonce: r.nonce, serverNonce: nonce)
                let req = IncomingPairing(name: b.name, model: b.model, code: code, from: ch.peerID, lifetime: ch.vouched ? IncomingPairing.offeredLifetime : IncomingPairing.lifetime)
                ch.onClose { _ in req.finish(.cancelled) }
                self.queue.async { self.onPairingRequest?(req) }
                let outcome = await req.wait()
                self.queue.async { self.endPairing(st, owner: owner) }
                switch outcome {
                case .linked:
                    let peer = LinkPeer(id: LinkIdentity.id(of: ch.peerKey), publicKey: ch.peerKey, name: b.name, model: b.model,
                                        allowSearch: true, allowFetch: true, allowElsewhere: ch.here ? nil : true,   // as in `pair`
                                        theyAllowSearch: b.share, theyAllowFetch: b.share)
                    guard !self.queue.sync(execute: { self.retired }) else { return try .json(PairResult(ok: false, reason: "Pairing failed.")) }
                    do {
                        try self.peers.put(peer)
                        self.refusals[peer.id] = nil
                    } catch {
                        // The asking Mac must not trust a link this one will have forgotten.
                        self.log("pairing: \(error)")
                        self.queue.async { self.onStorageFailure?("\(error)") }
                        return try .json(PairResult(ok: false, reason: "\(myName) could not save the link."))
                    }
                    self.queue.async { self.relinkedLocked(peer.id); self.reconcileLocked(); self.notify() }
                    return try .json(PairResult(ok: true, reason: nil))
                case .wrong:
                    return try .json(PairResult(ok: false, reason: "Wrong code."))
                case .cancelled:
                    return try .json(PairResult(ok: false, reason: "Declined on \(self.queue.sync { self.config.name })."))
                }
            case "pair.vouched":
                let v = try msg.decode(PairVouched.self)
                let id = ch.peerID
                let (c, middle) = try self.queue.sync { () throws -> (Config, LinkPeer) in
                    guard ch.vouched, let via = ch.via, let middle = self.peers.peer(via), !self.retired else { throw LinkError.remote(Self.notLinked) }
                    guard self.refusals[id] != .here else { throw LinkError.refused(Self.declinedHere) }
                    guard self.config.linksOffered else { throw LinkError.refused(Self.takesACode) }
                    return (self.config, middle)
                }
                // Linked already, it stays as it is set.
                var peer = Self.vouched(id, ch.peerKey, v.name, v.model, middle, theyShare: v.share, theirFiles: v.files)
                if let known = self.peers.peer(id) { peer = known }
                try self.peers.put(peer)
                self.refusals[id] = nil
                self.queue.async {
                    self.log("\(id): linked through \(middle.id)")
                    self.relinkedLocked(id); self.reconcileLocked(); self.notify()
                }
                return try .json(PairVouchedReply(name: c.name, model: c.model, share: peer.allowSearch, files: peer.allowFetch))
            default:
                throw LinkError.remote(Self.notLinked)
            }
        }
    }

    private func notify() { onChange?() }
    private func log(_ s: String) { onLog?(s) }
}

/// A Mac asking to link, while this Mac's Link window is open. The UI shows `name` and asks for the
/// code shown on that Mac; three wrong tries end it.
public final class IncomingPairing: @unchecked Sendable, Identifiable {
    public enum Outcome: Sendable { case linked, wrong, cancelled }
    public enum Submit: Sendable, Equatable { case linked, wrong(triesLeft: Int), over }
    public static let lifetime: Double = 180
    /// Several can be linked in one go, and somebody walks from one to the next.
    public static let offeredLifetime: Double = 600
    public static let tries = 3

    public let id = UUID()
    public let name: String
    public let model: String
    /// The asking Mac's id.
    public let from: String
    let code: String   // internal: the tests compare it with what the other Mac showed
    private let lock = NSLock()
    private var left = IncomingPairing.tries
    private var outcome: Outcome?
    private var waiter: CheckedContinuation<Outcome, Never>?
    private var onEndHandler: (@Sendable (Outcome) -> Void)?
    /// Called once when the request ends for any reason (so the sheet closes), at once if it already
    /// has: one that ended before the main actor presented it left a sheet nothing could dismiss,
    /// with Decline a no-op and Link answering "Wrong code." for good.
    public var onEnd: (@Sendable (Outcome) -> Void)? {
        get { lock.withLock { onEndHandler } }
        set {
            let ended: Outcome? = lock.withLock {
                if let outcome { return outcome }
                onEndHandler = newValue
                return nil
            }
            if let ended { newValue?(ended) }
        }
    }
    public var isOver: Bool { lock.withLock { outcome != nil } }

    init(name: String, model: String, code: String, from: String = "", lifetime: Double = IncomingPairing.lifetime) {
        self.name = name; self.model = model; self.code = code; self.from = from
        DispatchQueue.global().asyncAfter(deadline: .now() + lifetime) { [weak self] in self?.finish(.cancelled) }
    }

    public func submit(_ typed: String) -> Submit {
        let result: Submit = lock.withLock {
            guard outcome == nil else { return .over }
            if LinkPairing.matches(typed, code) { return .linked }
            left -= 1
            return left > 0 ? .wrong(triesLeft: left) : .over
        }
        switch result {
        case .linked: finish(.linked)
        case .over: finish(.wrong)
        case .wrong: break
        }
        return result
    }

    public func cancel() { finish(.cancelled) }

    func finish(_ o: Outcome) {
        let (w, end): (CheckedContinuation<Outcome, Never>?, (@Sendable (Outcome) -> Void)?) = lock.withLock {
            guard outcome == nil else { return (nil, nil) }
            outcome = o
            defer { waiter = nil }
            return (waiter, onEndHandler)
        }
        w?.resume(returning: o)
        end?(o)
    }

    func wait() async -> Outcome {
        await withCheckedContinuation { c in
            let done: Outcome? = lock.withLock {
                if let o = outcome { return o }
                waiter = c
                return nil
            }
            if let done { c.resume(returning: done) }
        }
    }
}

// MARK: - Messages

struct PairBegin: Codable { var name: String; var model: String; var commit: Data; var share: Bool }
struct PairBeginReply: Codable { var name: String; var model: String; var nonce: Data }
struct PairReveal: Codable { var nonce: Data }
struct PairResult: Codable { var ok: Bool; var reason: String? }
struct Hello: Codable {
    var name: String; var model: String; var version: String; var proto: Int
    /// The port this Mac listens on, so the other one can dial back without Bonjour (a VPN).
    var port: UInt16?
    /// Where else this Mac can be dialled. Optional, as every field since 0.24.1 is: an older Omni sends
    /// none and reads past it.
    var addresses: [LinkAddress]?
    /// This Mac takes connections that another one carries.
    var relay: Bool?
    /// And looks for others over the direct Wi-Fi link.
    var wifi: Bool?
}
struct HelloReply: Codable {
    var name: String; var model: String; var version: String; var proto: Int
    var allowSearch: Bool; var allowFetch: Bool
    var hereOnly: Bool?
    var clipboard: Bool?
    var elsewhere: Bool?
    var addresses: [LinkAddress]?
    var relay: Bool?
    var wifi: Bool?
    var macs: [RelayMac]?
}
/// What the asking Mac may do from where it is. `hereOnly`: nothing, and it could on this Mac's network.
/// `macs`: what the answering Mac can connect it with.
struct Grants: Codable { var allowSearch: Bool; var allowFetch: Bool; var hereOnly: Bool?; var clipboard: Bool?; var elsewhere: Bool?; var macs: [RelayMac]? }
struct PingReply: Codable {
    var allowSearch: Bool; var allowFetch: Bool
    var hereOnly: Bool?
    var clipboard: Bool?
    var elsewhere: Bool?
    var generation: Int
    var addresses: [LinkAddress]?
    var macs: [RelayMac]?
}

/// `bytes` of noise, to time the way they take.
struct Measure: Codable { var bytes: Int }

final class Locked<T>: @unchecked Sendable {
    private var v: T
    private let l = NSLock()
    init(_ v: T) { self.v = v }
    func get() -> T { l.lock(); defer { l.unlock() }; return v }
    func set(_ n: T) { l.lock(); v = n; l.unlock() }
    func lock<R>(_ f: (inout T) -> R) -> R { l.lock(); defer { l.unlock() }; return f(&v) }
}

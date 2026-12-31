import AppKit
import Foundation
import Network
import OmniKit
import OmniLink

/// Linked Macs on this Mac (docs/notes/link.md): owns the LinkNode, keeps the state the sidebar,
/// the Link window and Settings show, and asks linked Macs for searches, listings and passages on
/// behalf of AppModel.
///
/// NOTHING HERE WAITS ON A LINKED MAC FROM THE MAIN ACTOR. Every request is an async call that
/// fails at once for a Mac that is not connected, and the node's own work runs on its queue. The
/// rest of the app sees a linked Mac only through results arriving late, or not at all.
@MainActor @Observable
final class LinkController {
    static private(set) var shared: LinkController!

    /// One Mac being linked, a row of the sheet. SEVERAL AT ONCE, IN ONE SHEET (Han, 2026-12-26): "in one dialog user
    /// can configure all, not popup multiple times to solve one by one".
    struct Pairing: Identifiable, Equatable {
        enum State: Equatable {
            case connecting
            /// This Mac asked: the digits that go in there.
            case code(String)
            /// That Mac asked, and its digits go in here.
            case typing
            case linked
            case failed(String)
        }
        /// The Mac's id, or the address typed.
        let id: String
        var name: String
        var model: String
        var state: State
        /// It came to this Mac, rather than this Mac to it.
        var came = false
        var isOver: Bool { switch state { case .linked, .failed: true; default: false } }
    }

    /// A Mac that can be linked: seen from here, or offered by a linked one.
    struct Candidate: Identifiable, Equatable {
        let id: String
        var name: String
        var model: String
        var way: LinkWay
    }

    private(set) var peers: [LinkPeer] = []
    private(set) var states: [String: LinkNode.PeerState] = [:]
    /// How each connected Mac is reached.
    private(set) var ways: [String: LinkWay] = [:]
    /// The Macs each linked Mac can connect this one with, and the ones of them not linked yet.
    private(set) var relays: [String: [RelayMac]] = [:]
    private(set) var offers: [LinkNode.Offer] = []
    /// The ones the sheet asks about, by id.
    private(set) var asking: [String] = []
    /// The sheet came up by itself, or for a Mac on the map: about those, and over when they are. The Link window
    /// otherwise, which also shows whoever is near.
    private(set) var aboutOffers = false
    /// Every Mac being linked, in the order it began.
    private(set) var pairings: [Pairing] = []
    @ObservationIgnored private var requests: [String: IncomingPairing] = [:]
    @ObservationIgnored private var tasks: [String: Task<Void, Never>] = [:]
    /// This Mac carries connections between Macs linked with it.
    static let relayKey = "omni.link.relay"
    /// A Mac that a linked Mac offers is linked without a code.
    static let autoKey = "omni.link.auto"
    var relaysForOthers = UserDefaults.standard.bool(forKey: LinkController.relayKey) {
        didSet { UserDefaults.standard.set(relaysForOthers, forKey: Self.relayKey); node?.setRelays(relaysForOthers) }
    }
    var linksOffered = UserDefaults.standard.bool(forKey: LinkController.autoKey) {
        didSet {
            UserDefaults.standard.set(linksOffered, forKey: Self.autoKey)
            node?.setLinksOffered(linksOffered)
            if linksOffered, !windowOpen { asking = [] }
        }
    }
    private(set) var available: [LinkNode.Discovered] = []
    /// Why `available` cannot fill, or nil (LinkNode.discoveryProblem).
    private(set) var discoveryIssue: String?
    /// TEST: what the browser says with Local Network access denied (PerfScript).
    var discoveryIssueForTest: String? { didSet { discoveryIssue = discoveryIssueForTest ?? node?.discoveryIssue } }
    private(set) var port: UInt16?
    private(set) var windowOpen = false
    /// Whether this Mac is in the same vector space as each linked Mac (nil until known). Same
    /// space: its hits mix into this Mac's list by score. Otherwise they are a group of their own.
    private(set) var mixable: [String: Bool] = [:]
    /// Whether each linked Mac embeds pictures and sounds as this one does: a file's results then rank
    /// with this Mac's, where a text query's need only `mixable`.
    private(set) var sharesMedia: [String: Bool] = [:]
    /// The linked Macs that embed a picture sent to them (`Space.pictures`).
    private(set) var takesPictures: Set<String> = []
    /// What each linked Mac says its pictures are embedded in, which is what a vector sent to it alone is
    /// said to be (`SearchRequest.media`).
    private(set) var mediaClaim: [String: String] = [:]
    /// Whether each linked Mac fuses a text query's vector with its text (`Space.fusesText`), so a
    /// text search can carry the vector this Mac already holds instead of making it embed again.
    private(set) var fusesText: [String: Bool] = [:]
    /// Each linked Mac's sources, as it last reported them.
    private(set) var sources: [String: [LinkWire.Source]] = [:] { didSet { LinkedPlaces.set(sources) } }
    /// Why Linked Macs cannot start, while they cannot (no index folder, a key file that will not
    /// read). The Link window says so; Link used to do nothing with no word why.
    private(set) var startFailure: String?
    /// Why the last scoped search reached nothing: "no results" and "could not ask" are not the same.
    var scopeFailure: String?
    var showWindow = false
    /// Grant the Macs this one links with search (and file access) on this Mac too.
    var alsoShare = true
    let name: String
    let model: String

    @ObservationIgnored let responder = LinkResponder()
    /// The linked Macs for whoever asks off the main actor: served searches, and the reply cache.
    nonisolated let served = LinkServed()
    @ObservationIgnored private var node: LinkNode?
    @ObservationIgnored private var refreshQueued = false
    /// A linked Mac's facts being learned; each ends known, or gives up only when the Mac goes
    /// offline or stops sharing, and is started again by what ended that.
    @ObservationIgnored private var learning: [String: Task<Void, Never>] = [:]
    /// The other Mac's service generation when its facts were learned.
    @ObservationIgnored private var learnedGeneration: [String: Int] = [:]
    /// Which fetch the status line is about (AppModel.withRemoteCopy). A path alone cannot tell a
    /// fetch from the one started after its Cancel.
    @ObservationIgnored var remoteOpenToken = 0
    /// Called when a linked Mac has come online and its vector space is known: AppModel re-runs
    /// the visible search, so a Mac that comes back joins the results without a keystroke.
    @ObservationIgnored var onPeerReady: ((String) -> Void)?
    /// A linked Mac left the list (unlinked on either side).
    @ObservationIgnored var onPeerGone: ((String) -> Void)?
    /// The local index's space probe, read by AppModel when the index opens.
    @ObservationIgnored var localSpace: (dim: Int, probe: [Float]?, media: ModelGeneration) = (0, nil, .v5)

    init() {
        // The computer's name, as Finder and AirDrop show it; `omni.link.name` overrides it (two
        // test instances on one Mac would otherwise both be called the same thing).
        name = UserDefaults.standard.string(forKey: "omni.link.name").flatMap { $0.isEmpty ? nil : $0 }
            ?? Host.current().localizedName ?? "Mac"
        model = UserDefaults.standard.string(forKey: "omni.link.model") ?? Self.hardwareModel()
        LinkController.shared = self
        start(force: false)
        // A Mac offered while the main window was closed is asked about once it is there.
        NotificationCenter.default.addObserver(forName: NSWindow.didBecomeMainNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { LinkController.shared?.askAboutOffers() }
        }
    }

    static func hardwareModel() -> String {
        var size = 0
        sysctlbyname("hw.model", nil, &size, nil, 0)
        var buf = [CChar](repeating: 0, count: max(size, 1))
        sysctlbyname("hw.model", &buf, &size, nil, 0)
        return String(cString: buf)
    }

    static func linkDirectory() -> URL? {
        if let custom = UserDefaults.standard.string(forKey: "omni.link.dir"), !custom.isEmpty {
            return URL(fileURLWithPath: custom, isDirectory: true)
        }
        return (try? AppModel.indexURL())?.deletingLastPathComponent().appendingPathComponent("link", isDirectory: true)
    }

    /// Where the link folder stayed when the index moved before moves carried it along: the folder
    /// the app's index starts in. A test passes `-omni.link.legacyDir`; any other isolated run has no
    /// such place, and must never read the real one.
    private static var legacyDirectory: URL? {
        let args = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
        if let p = args["omni.link.legacyDir"] as? String, !p.isEmpty { return URL(fileURLWithPath: p, isDirectory: true) }
        guard !AppModel.isolatedByLaunchArgument,
              let base = try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                      appropriateFor: nil, create: false) else { return nil }
        return base.appendingPathComponent("Omni/link", isDirectory: true)
    }

    static var configuredPort: UInt16 {
        let p = UserDefaults.standard.integer(forKey: "omni.link.port")
        return p > 0 && p < 65536 ? UInt16(p) : LinkNode.defaultPort
    }

    /// Bring the node up if this Mac has linked Macs (or `force`, for the Link window). A Mac that
    /// never linked anything never creates an identity, never listens, never browses.
    private func start(force: Bool) {
        guard node == nil else { return }
        guard let dir = Self.linkDirectory() else {
            startFailure = String(localized: "The index folder is not available.", comment: "Link a Mac sheet: why linking cannot start (the disk holding Omni's index is not there)")
            return
        }
        // An index moved before moves carried this folder left the key and the peers behind, and the
        // next launch found neither: cut off from every linked Mac, with nothing to say why.
        if let old = Self.legacyDirectory, LinkFile.adopt(from: old, to: dir) {
            omniPerfLog("link: adopted the link folder left at \(old.path)")
        }
        let peersURL = dir.appendingPathComponent("peers.json")
        let store = LinkPeerStore(url: peersURL)
        if let why = store.readFailure { omniPerfLog("link: peers: \(why)") }
        guard force || !store.all.isEmpty else { startFailure = nil; return }
        do {
            let identity = try LinkIdentity.loadOrCreate(at: dir.appendingPathComponent("identity"))
            let version = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "dev"
            var config = LinkNode.Config(name: name, model: model, version: version, port: Self.configuredPort,
                                         bonjour: UserDefaults.standard.object(forKey: "omni.link.bonjour") == nil
                                             || UserDefaults.standard.bool(forKey: "omni.link.bonjour"))
            config.relays = relaysForOthers
            config.linksOffered = linksOffered
            config.wifi = config.bonjour && UserDefaults.standard.object(forKey: "omni.link.wifi") as? Bool ?? true
            // TEST: every other Mac is on another network, which two copies on one Mac never are; and a Mac that
            // tells no address, so that only one that it dialled reaches it.
            let test = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
            if test["omni.link.elsewhere"] as? String == "YES" { config.isHere = { _ in false } }
            if test["omni.link.tellsAddresses"] as? String == "NO" { config.ownAddresses = { [] } }
            let n = LinkNode(identity: identity, peers: store, config: config, service: responder)
            n.onChange = { [weak self] in Task { @MainActor in self?.scheduleRefresh() } }
            n.onLog = { line in if omniPerfEnabled { omniPerfLog("link \(line)") } }
            n.onPairingRequest = { [weak self] req in Task { @MainActor in self?.present(req) } }
            n.onStorageFailure = { [weak self] why in Task { @MainActor in self?.saveFailed(why) } }
            setNode(n)
            startFailure = nil
            n.reconcile()
            // The sheet is open already: a node that arrives under it (the folder came back, the
            // index moved) has to know, or requests hear "Open Link a Mac first" with it on screen.
            if open { n.setPairingWindow(true) }
            refresh()
        } catch {
            startFailure = LinkController.describe(error, localized: true)
            omniPerfLog("link: identity failed: \(error)")
        }
    }

    /// The index is here now. `start` runs at init, when the folder may not have been: a volume not
    /// mounted yet at launch left the node down for the session.
    func startIfItCanNow() { start(force: windowOpen) }

    /// The index moved and this folder with it (IndexRelocation.companionFolders). The running node
    /// would go on writing the peers to the old place, and the next launch would read the new one.
    func reopenAfterIndexMove() {
        forgetPairings()
        node?.retire()
        setNode(nil)
        // `windowOpen`, not `showWindow`: that is a pulse ContentView has already turned back to false.
        start(force: windowOpen)
    }

    private func setNode(_ n: LinkNode?) {
        node = n
        served.attach(n)
        RemoteFiles.shared.attach(n)
    }

    var thisID: String? { node?.identity.id }

    private func scheduleRefresh() {
        guard !refreshQueued else { return }
        refreshQueued = true
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                self?.refreshQueued = false
                self?.refresh()
            }
        }
    }

    private func refresh() {
        guard let node else { return }
        let p = node.peers.all.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        let now = node.snapshot
        let s = now.states
        let generations = now.generations
        // What is known of a linked Mac changes on more than the online edge: a grant switched on, or
        // its service moving under a link that stays up (an engine arriving, a model switch).
        let before = peers
        let wentOnline = p.map(\.id).filter { s[$0] == .online && states[$0] != .online }
        let granted = p.filter { q in q.theyAllowSearch && s[q.id] == .online && before.first { $0.id == q.id }?.theyAllowSearch == false }.map(\.id)
        // Its clipboard history, given or taken back: another list of places, and no copy or answer kept from it.
        let clipboard = p.filter { q in before.first { $0.id == q.id }.map { $0.theyAllowClipboard != q.theyAllowClipboard } ?? false }
        for q in clipboard where q.theyAllowClipboard != true {
            RemoteFiles.shared.forget(peer: q.id)
            served.forgetReplies(peer: q.id)
        }
        let moved = p.map(\.id).filter { id in
            guard s[id] == .online, let g = generations[id], let known = learnedGeneration[id] else { return false }
            return g != known
        }
        if peers != p { peers = p }
        if states != s { states = s }
        if ways != now.ways { ways = now.ways }
        if relays != now.relays { relays = now.relays }
        if offers != now.offers { offers = now.offers }
        if available != now.available { available = now.available }
        let issue = discoveryIssueForTest ?? now.discoveryIssue
        if discoveryIssue != issue { discoveryIssue = issue }
        if port != now.port { port = now.port }
        askAboutOffers()
        for id in Set(wentOnline + granted + clipboard.map(\.id).filter { s[$0] == .online }) { learn(id) }
        for id in moved where learning[id] == nil { learn(id) }
        let left = Set(before.map(\.id)).subtracting(p.map(\.id))
        let gone = Set(mixable.keys).union(left).subtracting(p.map(\.id))
        for id in gone {
            mixable[id] = nil; sharesMedia[id] = nil; mediaClaim[id] = nil; takesPictures.remove(id); fusesText[id] = nil; sources[id] = nil
            learning.removeValue(forKey: id)?.cancel(); learnedGeneration[id] = nil
            RemoteFiles.shared.forget(peer: id)
        }
        for id in left { onPeerGone?(id) }
    }

    func state(_ id: String) -> LinkNode.PeerState { states[id] ?? .offline }
    func isOnline(_ id: String) -> Bool { states[id] == .online }
    func peer(_ id: String) -> LinkPeer? { peers.first { $0.id == id } }
    func name(of id: String) -> String { peer(id)?.name ?? String(localized: "Linked Mac", comment: "Stands in for a linked Mac's name when it is not known (a Mac that was just unlinked)") }
    /// Its model identifier, for its icon (LinkedMacIcon).
    func model(of id: String) -> String { peer(id)?.model ?? "" }

    /// Files on the Macs this one may search right now, as their sources last reported them.
    var searchableFiles: Int {
        searchable().reduce(0) { n, p in n + (sources[p.id] ?? []).reduce(0) { $0 + $1.files } }
    }

    /// Macs this one may search right now.
    func searchable(only: String? = nil) -> [LinkPeer] {
        peers.filter { $0.theyAllowSearch && isOnline($0.id) && (only == nil || $0.id == only) }
    }

    /// The other Mac's vector space (mix or group?) and its sources (the sidebar), until they are
    /// known. A failure was dropped, so "still starting" or one slow answer lasted as long as the
    /// link did: no mixing, no folder rows, and that Mac embedding every query itself.
    private func learn(_ id: String) {
        guard let node else { return }
        learning[id]?.cancel()
        learning[id] = Task { [weak self] in
            defer { if !Task.isCancelled { self?.learning[id] = nil } }   // cancelled: a newer run holds the entry
            var wait: Double = 2
            while !Task.isCancelled {
                guard let self, self.isOnline(id), self.peer(id)?.theyAllowSearch != false else { return }
                do {
                    let r = try await node.call(id, "space", timeout: 10)
                    let sp = try r.decode(LinkWire.Space.self)
                    guard !Task.isCancelled else { return }
                    self.noteSpace(id, sp)
                    try await self.loadSources(id)
                    return
                } catch {
                    guard !Task.isCancelled else { return }
                    omniPerfLog("link \(id): facts not learned (\(LinkController.describe(error))); again in \(Int(wait)) s")
                    // Not `try? await Task.sleep` as a wait that guards anything: a cancel ends it at
                    // once, and the loop's head then leaves.
                    try? await Task.sleep(for: .seconds(wait))
                    wait = min(wait * 2, 60)
                }
            }
        }
    }

    private func noteSpace(_ id: String, _ sp: LinkWire.Space) {
        let mine = localSpace
        var same = false
        if sp.dim == mine.dim, let a = sp.probe, let b = mine.probe, a.count == b.count {
            var dot: Float = 0, na: Float = 0, nb: Float = 0
            for i in 0 ..< a.count { dot += a[i] * b[i]; na += a[i] * a[i]; nb += b[i] * b[i] }
            same = dot / max((na * nb).squareRoot(), 1e-12) >= 0.999
        }
        let theirs = sp.pictures ?? sp.media ?? ModelGeneration.v5.rawValue
        let media = same && theirs == mine.media.rawValue
        if sharesMedia[id] != media { sharesMedia[id] = media }
        if takesPictures.contains(id) != (sp.pictures != nil) { takesPictures.formSymmetricDifference([id]) }
        if mediaClaim[id] != theirs { mediaClaim[id] = theirs }
        responder.noteMedia(theirs, of: id)
        // A reply cached under the old space ranks on the wrong scale.
        if mixable[id] != same || learnedGeneration[id] != sp.generation { served.forgetReplies(peer: id) }
        if mixable[id] != same { mixable[id] = same }
        if fusesText[id] != (sp.fusesText == true) { fusesText[id] = sp.fusesText == true }
        served.vectors(for: id, same && sp.fusesText == true)
        learnedGeneration[id] = sp.generation
        omniPerfLog("link \(id): space dim=\(sp.dim) model=\(sp.model) mixable=\(same) media=\(media) pictures=\(sp.pictures ?? "-")")
        onPeerReady?(id)
    }

    /// Re-check every linked Mac's space (this Mac's index or model changed).
    func localSpaceChanged() { for p in peers where isOnline(p.id) { learn(p.id) } }

    func reloadSources(_ id: String) async { try? await loadSources(id) }

    private func loadSources(_ id: String) async throws {
        guard let node else { return }
        let s = try await node.call(id, "sources", .json(LinkWire.SourcesRequest(own: true)), timeout: 10).decode(LinkWire.Sources.self)
        if sources[id] != s.sources { sources[id] = s.sources }
    }

    // MARK: - The Link window and pairing

    func openWindow() {
        start(force: true)
        // The sheet hangs off the main window, and a closed window runs nothing that would show it:
        // File > Link a Mac did nothing, with no sheet and the window flag still false 2 s later.
        if NSApp.windows.first(where: { $0.toolbar != nil })?.isVisible != true { AppDelegate.showMainWindow() }
        if !windowOpen { aboutOffers = false }
        showWindow = true
    }

    /// The Link window's list is, or was, on screen: this Mac can be seen by, and asked by, any Mac on its network. A
    /// sheet that came up by itself, about one Mac, opens nothing.
    @ObservationIgnored private var open = false
    func openToOthers() {
        guard windowOpen, !open else { return }
        open = true
        node?.setPairingWindow(true)
    }

    /// Called by the sheet as it appears and disappears.
    func setWindowOpen(_ up: Bool) {
        guard windowOpen != up else { return }
        windowOpen = up
        if !up {
            open = false
            node?.setPairingWindow(false)
            asking = []; aboutOffers = false
            forgetPairings()
            // Another one may be waiting for its turn. After the sheet is gone, not from its closing.
            DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { self?.askAboutOffers() } }
        }
    }

    private func forgetPairings() {
        for t in tasks.values { t.cancel() }
        tasks = [:]
        for r in requests.values { r.cancel() }
        requests = [:]
        pairings = []
    }

    // MARK: - Macs that can be linked

    /// Nearby, and through a linked Mac; one that is both is reached the first way. The sheet's list.
    var candidates: [Candidate] {
        let near = available.map { Candidate(id: $0.id, name: $0.name, model: $0.model ?? "", way: $0.way) }
        return near + offers.filter { o in !near.contains { $0.id == o.id } }
            .map { Candidate(id: $0.id, name: $0.name, model: $0.model, way: .through($0.via)) }
    }

    /// The rows not begun: what the sheet is asking about, or everything there is.
    var listed: [Candidate] {
        candidates.filter { c in (!aboutOffers || asking.contains(c.id)) && !pairings.contains { $0.id == c.id } }
    }

    /// Asked about, or being linked, since launch. What the node keeps (`refuse`) arrives here a moment after the
    /// sheet has closed, and one that ended without a link is not to come straight back.
    @ObservationIgnored private var asked: Set<String> = []
    @ObservationIgnored private var gathering = false

    /// Ask about the Macs that can be linked now, ALL IN ONE SHEET and once each: they are told of within a moment of
    /// each other, so it waits for that, and one that turns up while the sheet is there joins it. Only over a main
    /// window that is there to ask in, and never in front of another app.
    func askAboutOffers() {
        let still = asking.filter { id in offers.contains { $0.id == id } || pairings.contains { $0.id == id } }
        if still != asking { asking = still }
        let new = offers.filter { !$0.refused && !asked.contains($0.id) }.map(\.id)
        guard !linksOffered, !new.isEmpty else { return }
        if windowOpen {
            if aboutOffers { asked.formUnion(new); asking += new }
            return
        }
        guard !showWindow, !gathering else { return }
        gathering = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.gathering = false
                let new = self.offers.filter { !$0.refused && !self.asked.contains($0.id) }.map(\.id)
                guard !self.linksOffered, !new.isEmpty, !self.windowOpen, !self.showWindow,
                      NSApp?.windows.first(where: { $0.toolbar != nil })?.isVisible == true else { return }
                self.asked.formUnion(new)
                self.asking = new
                self.aboutOffers = true
                self.showWindow = true
            }
        }
    }

    /// Not Now, for these.
    func decline(_ ids: some Sequence<String>) {
        for id in ids { asked.insert(id); node?.refuse(id) }
        asking.removeAll { ids.contains($0) }
    }

    /// The map's Link.
    func link(_ offer: LinkNode.Offer) {
        if !windowOpen {
            aboutOffers = true
            asking = [offer.id]
            if NSApp.windows.first(where: { $0.toolbar != nil })?.isVisible != true { AppDelegate.showMainWindow() }
            showWindow = true
        }
        link([offer.id])
    }

    func setRoute(_ id: String, _ route: String?) {
        guard let node else { return }
        node.setRoute(id, route)
        refresh()
    }

    /// The linked Macs that can connect this one with `id`.
    func relays(for id: String) -> [LinkPeer] {
        peers.filter { p in relays[p.id]?.contains { $0.id == id } == true }
    }

    /// Link these, all at once.
    func link(_ ids: some Sequence<String>) {
        let share = alsoShare
        for id in ids {
            guard let c = candidates.first(where: { $0.id == id }) else { continue }
            asked.insert(id)
            // Through a linked Mac where there is one: that Mac vouches for it, and it needs no Link window open.
            if offers.contains(where: { $0.id == id }) {
                begin(id, c.name, c.model) { node, show in try await node.pair(offered: id, alsoShare: share, showCode: show) }
            } else if let mac = available.first(where: { $0.id == id }) {
                begin(id, c.name, c.model) { node, show in try await node.pair(mac, alsoShare: share, showCode: show) }
            }
        }
    }

    func link(address: String) {
        guard let ep = LinkNode.endpoint(forAddress: address) else {
            put(Pairing(id: address, name: address, model: "", state: .failed(String(localized: "Not an address.", comment: "Link a Mac sheet: what was typed in \"Name or address\" cannot be read as one"))))
            return
        }
        let share = alsoShare
        begin(address, address, "") { node, show in try await node.pair(ep, alsoShare: share, showCode: show) }
    }

    /// The row's Try Again.
    func tryAgain(_ id: String) {
        remove(id)
        if candidates.contains(where: { $0.id == id }) { link([id]) } else { link(address: id) }
    }

    private func put(_ p: Pairing) {
        if let i = pairings.firstIndex(where: { $0.id == p.id }) { pairings[i] = p } else { pairings.append(p) }
    }

    private func change(_ id: String, _ f: (inout Pairing) -> Void) {
        if let i = pairings.firstIndex(where: { $0.id == id }) { f(&pairings[i]) }
    }

    /// Off the sheet, whatever it had come to.
    func remove(_ id: String) {
        tasks.removeValue(forKey: id)?.cancel()
        requests.removeValue(forKey: id)?.cancel()
        pairings.removeAll { $0.id == id }
    }

    /// Back to the list, or shut.
    func clearPairings() { for p in pairings { remove(p.id) } }

    private func begin(_ id: String, _ name: String, _ model: String,
                       _ start: @escaping @Sendable (LinkNode, @escaping @Sendable (String, String) -> Void) async throws -> LinkPeer) {
        remove(id)
        guard let node else {
            put(Pairing(id: id, name: name, model: model,
                        state: .failed(startFailure ?? String(localized: "Linked Macs could not start.", comment: "Link a Mac sheet: linking failed before it began. \"Linked Macs\" is the feature's name"))))
            return
        }
        put(Pairing(id: id, name: name, model: model, state: .connecting))
        // Each row is changed by its own task alone: one taken off the sheet is cancelled, and writes no more.
        tasks[id] = Task { [weak self] in
            do {
                let peer = try await start(node) { code, name in
                    Task { @MainActor in self?.change(id) { if $0.state == .connecting { $0.state = .code(code); $0.name = name } } }
                }
                guard !Task.isCancelled, let self else { return }
                self.tasks[id] = nil
                self.refresh()
                self.change(id) { $0.state = .linked; $0.name = peer.name; $0.model = peer.model }
            } catch {
                guard !Task.isCancelled, let self else { return }
                self.tasks[id] = nil
                // That Mac asks this one meanwhile, or did and is linked.
                self.change(id) { if !$0.came { $0.state = .failed(Self.describe(error, localized: true)) } }
            }
        }
    }

    private func present(_ req: IncomingPairing) {
        // It can end between the reveal and here: the other Mac cancelled, or lost the network. A
        // row for it would have nothing that could ever end it.
        guard !req.isOver else { return }
        let id = req.from
        requests.removeValue(forKey: id)?.cancel()
        requests[id] = req
        asked.insert(id)
        put(Pairing(id: id, name: req.name, model: req.model, state: .typing, came: true))
        if !windowOpen {
            aboutOffers = true
            showWindow = true
            // From a Mac that a linked one offered it comes with no Link window open, and this one may be closed or
            // behind: the Dock says so, and nobody's typing is taken for it.
            if !NSApp.isActive { NSApp.requestUserAttention(.informationalRequest) }
        }
        req.onEnd = { [weak self] outcome in
            Task { @MainActor in
                guard let self, self.requests[id]?.id == req.id else { return }
                self.requests[id] = nil
                switch outcome {
                case .linked: self.change(id) { $0.state = .linked }
                case .wrong: self.change(id) { $0.state = .failed(String(localized: "Wrong code.", comment: "Link a Mac sheet: the six digits typed did not match, and no try is left")) }
                case .cancelled: self.pairings.removeAll { $0.id == id }
                }
                self.refresh()
            }
        }
    }

    /// The code typed for the Mac `id`. Returns what to tell the user, or nil when linked.
    func submit(_ typed: String, for id: String) -> String? {
        guard let req = requests[id] else { return nil }
        switch req.submit(typed) {
        case .linked: return nil
        case .wrong(let left): return String(localized: "Wrong code. \(left) tries left.", comment: "Plural. One: \"Wrong code. 1 try left.\". Link a Mac sheet, under the code field. Placeholder: how many more times the code may be typed")
        case .over: return String(localized: "Wrong code.", comment: "Link a Mac sheet: the six digits typed did not match, and no try is left")
        }
    }

    /// The code sheet's Decline.
    func declineRequest(_ id: String) {
        // Offered, it could ask again at once.
        if offers.contains(where: { $0.id == id }) { decline([id]) }
        remove(id)
    }

    /// `localized`: for a window on this Mac, in the app's language. Without it the English, which is what an agent, the
    /// command line and a log are told (AppModel.servedLinkedSearch, servedFetch).
    nonisolated static func describe(_ error: Error, localized: Bool = false) -> String {
        switch error {
        case let e as LinkError:
            switch e {
            case .refused(let s), .remote(let s), .storage(let s), .identity(let s): return s
            case .timeout: return localized ? String(localized: "No answer.", comment: "Linked Macs: the other Mac did not answer in time") : "No answer."
            case .closed: return localized ? String(localized: "Connection closed.", comment: "Linked Macs: the connection to the other Mac ended before it answered") : "Connection closed."
            default: return e.description
            }
        case let e as NWError:
            switch e {
            case .posix(let code) where code == .ECONNREFUSED:
                return localized ? String(localized: "Open Link a Mac on that Mac first.", comment: "Link a Mac sheet: the other Mac refused the connection. \"Link a Mac\" is the name of Omni's window for linking and must match its translation")
                                 : "Open Link a Mac on that Mac first."
            case .posix(let code) where code == .ETIMEDOUT: return localized ? String(localized: "No answer.", comment: "Linked Macs: the other Mac did not answer in time") : "No answer."
            case .dns: return localized ? String(localized: "Not found.", comment: "Link a Mac sheet: no Mac has the name or address that was typed") : "Not found."
            default: return e.localizedDescription
            }
        default:
            return error.localizedDescription
        }
    }

    // MARK: - Grants and unlinking

    func setAllowSearch(_ id: String, _ on: Bool) {
        guard let node else { return }
        node.peers.update(id) { p in
            p.allowSearch = on
            if !on { p.allowFetch = false; p.allowClipboard = nil }
        }
        node.pushGrants(id)
        refresh()
        reportUnsaved(node)
    }

    func setAllowFetch(_ id: String, _ on: Bool) {
        guard let node else { return }
        node.peers.update(id) { p in p.allowFetch = on && p.allowSearch }
        node.pushGrants(id)
        refresh()
        reportUnsaved(node)
    }

    /// This Mac's clipboard history, in that Mac's window: its searches, and a place in its sidebar.
    func setAllowClipboard(_ id: String, _ on: Bool) {
        guard let node else { return }
        node.peers.update(id) { p in p.allowClipboard = on && p.allowSearch ? true : nil }
        node.pushGrants(id)
        refresh()
        reportUnsaved(node)
    }

    /// Search and open files from a network this Mac is not on, as far as those two are on.
    func setAllowElsewhere(_ id: String, _ on: Bool) {
        guard let node else { return }
        node.peers.update(id) { p in p.allowElsewhere = on }
        node.pushGrants(id)
        refresh()
        reportUnsaved(node)
    }

    func unlink(_ id: String) {
        guard let node else { return }
        Task {
            await node.unlink(id)
            RemoteFiles.shared.forget(peer: id)
            await MainActor.run {
                self.refresh()
                self.reportUnsaved(node)
            }
        }
    }

    /// A change the disk did not take holds until Omni quits, and then comes back: the user who just
    /// revoked a grant is told, and the store goes on trying (every later write, and here).
    private func reportUnsaved(_ node: LinkNode) {
        guard let why = node.peers.saveFailure else { return }
        saveFailed(why)
        Task { [weak self] in
            for _ in 0 ..< 40 {
                try? await Task.sleep(for: .seconds(30))
                guard self?.node === node else { return }
                if node.peers.retrySave() { return }
            }
        }
    }

    private func saveFailed(_ why: String) {
        omniPerfLog("link: \(why)")
        AppModel.shared?.remoteError = String(localized: "Linked Macs could not be saved. This change lasts until Omni quits. \(why)", comment: "Alert: the list of linked Macs could not be written to disk. Placeholder: the system's reason, a sentence of its own")
    }

    func retry(_ id: String) { node?.retry(id) }

    // MARK: - Asking linked Macs

    nonisolated func search(_ req: LinkWire.SearchRequest, picture: Data = Data(), peer: String, timeout: Double) async throws -> [SearchHit] {
        try await served.search(req, picture: picture, peer: peer, timeout: timeout).hits
    }

    func similar(_ remote: String) async throws -> (hits: [SearchHit], vector: [Float]?) {
        guard let node, let (peer, path) = RemotePath.parse(remote) else { throw LinkError.refused("off") }
        let r = try await node.call(peer, "similar", .json(LinkWire.PathRequest(path: path, clipboard: true)), timeout: 30)
            .decode(LinkWire.Similar.self)
        return (r.hits.map { $0.hit(peer: peer) }, r.vector)
    }

    func passages(_ remote: String, query: String?, vector: [Float]?) async -> [ChunkHit] {
        guard let node, let (peer, path) = RemotePath.parse(remote) else { return [] }
        let v = mixable[peer] == true ? vector : nil
        guard let r = try? await node.call(peer, "passages",
                                           .json(LinkWire.PathRequest(path: path, query: query, vector: v, media: mediaClaim[peer], clipboard: true)), timeout: 30)
            .decode(LinkWire.Passages.self) else { return [] }
        return r.passages.map { ChunkHit.make(chunkIndex: $0.chunk, score: $0.score, snippet: $0.snippet, locator: $0.loc) }
    }

    func list(_ peer: String, folder: String) async throws -> [LinkWire.Child] {
        guard let node else { throw LinkError.refused("off") }
        return try await node.call(peer, "list", .json(LinkWire.PathRequest(path: folder, clipboard: true)), timeout: 30)
            .decode(LinkWire.Listing.self).children
    }

    /// Where a linked Mac's file lives, for a result row: "Studio › ~/Documents/Taxes".
    func location(_ remote: String) -> String {
        guard let (peer, path) = RemotePath.parse(remote) else { return remote }
        if let place = LinkedPlaces.of(remote) { return "\(name(of: peer)) \u{203A} \(place.name)" }
        var dir = (path as NSString).deletingLastPathComponent
        if PhotoLibrary.isPhotoPath(path) {
            dir = String(localized: "Photos", comment: "Where a linked Mac's photo lives, in a result row after that Mac's name: its Photos library")
        } else {
            let parts = dir.split(separator: "/", omittingEmptySubsequences: false)
            if parts.count >= 3, parts[1] == "Users" {
                dir = "~" + (parts.count > 3 ? "/" + parts[3...].joined(separator: "/") : "")
            }
        }
        return "\(name(of: peer)) \u{203A} \(dir)"
    }
}

/// The linked Macs as code off the main actor sees them, read straight from the node: its peers are
/// behind a lock, and its connection states on a queue that never waits on anything remote.
///
/// NOTHING PER SERVED REQUEST WAITS ON THE MAIN ACTOR. A default MCP or `omni` search asks every
/// linked Mac, so it hopped through AppModel on every request, with no linked Mac at all and even
/// after the sources snapshot had been taken off the main thread: 5.2 s for a served search under a
/// main thread held for 6 s, 19 ms once it was free.
final class LinkServed: @unchecked Sendable {
    private let lock = NSLock()
    private var node: LinkNode?
    private var cache: [String: (at: Date, reply: Reply)] = [:]

    /// One linked Mac's answer: its hits under this Mac's keys for them, what it said of the ones
    /// that are its screenshots (by path on that Mac), and whether it answered a listing as one.
    struct Reply: Sendable {
        var hits: [SearchHit]
        var shots: [String: ScreenHints.Moment] = [:]
        var listed = false
    }

    /// The linked Macs a text query's vector can go to, and this Mac's model that makes it (LinkController.mixable).
    private var takeVectors = Set<String>()
    private var embed: (@Sendable (String) -> [Float])?
    func vectors(for peer: String, _ taken: Bool) { lock.withLock { if taken { takeVectors.insert(peer) } else { takeVectors.remove(peer) } } }
    func embeds(with f: (@Sendable (String) -> [Float])?) { lock.withLock { embed = f } }

    /// The vector of `q`, for those of `peers` it can go to: such a Mac embeds nothing, and on one asleep in the background, on
    /// its efficiency cores, that was the longest part of its answer. This Mac needs it anyway, and holds it from here on.
    func vector(of q: String, for peers: [String]) -> [Float]? {
        let f = lock.withLock { q.isEmpty || takeVectors.isDisjoint(with: peers) ? nil : embed }
        return f?(q)
    }
    func takesVector(_ peer: String) -> Bool { lock.withLock { takeVectors.contains(peer) } }

    func attach(_ n: LinkNode?) { lock.withLock { node = n; cache = [:] } }

    /// That Mac's model or index moved: what it answered before ranks on another scale.
    func forgetReplies(peer: String) {
        lock.withLock { cache = cache.filter { !$0.key.hasPrefix(peer + "\u{1}") } }
    }

    fileprivate var current: LinkNode? { lock.withLock { node } }
    var peers: [LinkPeer] { current?.peers.all ?? [] }
    func isOnline(_ id: String) -> Bool { current?.state(of: id) == .online }

    /// A day of a linked Mac's screen history, and when the shot asked for by its path was taken.
    func shots(_ peer: String, day: Date?, display: UInt32?, path: String?) async throws -> (listing: ShotListing, at: Double?) {
        guard let node = current else { throw LinkError.refused("off") }
        let ask = LinkWire.ShotsRequest(zone: TimeZone.current.identifier, day: day?.timeIntervalSince1970, display: display, path: path)
        let reply = try await node.call(peer, "shots", .json(ask), timeout: 30).decode(LinkWire.ShotsReply.self)
        guard let listing = reply.listing else { throw LinkError.protocolViolation("shots") }
        return (listing, reply.at)
    }

    /// The picture of one of them, as it was sent.
    func shot(_ peer: String, _ s: ScreenHistory.Shot) async throws -> Data {
        guard let node = current else { throw LinkError.refused("off") }
        let ask = LinkWire.ShotRequest(time: s.time, display: s.display, segment: s.segment, index: s.index)
        return try await node.call(peer, "shot", .json(ask), timeout: 30).blob
    }

    /// Search one linked Mac. A repeat of the same request within a few seconds is answered from
    /// the last reply: a live refresh of this Mac's results (its index changed, not the other's)
    /// must not send the other Mac the same search again.
    func search(_ req: LinkWire.SearchRequest, picture: Data = Data(), peer: String, timeout: Double) async throws -> Reply {
        guard let node = current else { throw LinkError.refused("off") }
        let key = peer + "\u{1}" + ((try? JSONEncoder().encode(req)).map { String(decoding: $0, as: UTF8.self) } ?? "")
        let hit: Reply? = lock.withLock {
            guard let c = cache[key], Date().timeIntervalSince(c.at) < 20 else { return nil }
            return c.reply
        }
        if let hit { return hit }
        let wire = try await node.call(peer, "search", .json(req, blob: picture), timeout: timeout).decode(LinkWire.SearchReply.self)
        let reply = Reply(hits: wire.hits.map { $0.hit(peer: peer) }, shots: wire.shots ?? [:], listed: wire.listed == true)
        lock.withLock {
            if cache.count > 64 { cache = cache.filter { Date().timeIntervalSince($0.value.at) < 20 } }
            cache[key] = (Date(), reply)
        }
        return reply
    }
}

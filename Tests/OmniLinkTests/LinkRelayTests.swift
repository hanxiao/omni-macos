import CryptoKit
import Network
import XCTest
@testable import OmniLink

/// Two linked Macs joined by a third (LinkRelay): B is always the one in the middle.
final class LinkRelayTests: XCTestCase, @unchecked Sendable {
    private var saved: [Double] = []
    /// A node let go of stops: `let (a, _, c)` ended the Mac in the middle.
    private var nodes: [Node] = []
    override func setUp() {
        saved = [LinkNode.pingInterval, LinkNode.relayHeadStart, LinkNode.wayRetry, LinkNode.adoptDelay, LinkNode.autoLinkRetry, LinkNode.wayDelay, LinkNode.wayPause]
        LinkNode.relayHeadStart = 0.2; LinkNode.adoptDelay = 0.3; LinkNode.wayDelay = 0.2; LinkNode.wayPause = 0.3
    }
    override func tearDown() {
        nodes = []
        LinkNode.pingInterval = saved[0]; LinkNode.relayHeadStart = saved[1]; LinkNode.wayRetry = saved[2]
        LinkNode.adoptDelay = saved[3]; LinkNode.autoLinkRetry = saved[4]; LinkNode.wayDelay = saved[5]; LinkNode.wayPause = saved[6]
    }

    private func until(_ what: String, timeout: Double = 10, _ cond: () -> Bool, line: UInt = #line) {
        let end = Date().addingTimeInterval(timeout)
        while !cond() && Date() < end { usleep(20_000) }
        XCTAssertTrue(cond(), what, line: line)
    }
    private func never(_ what: String, for s: Double = 1.5, _ cond: () -> Bool, line: UInt = #line) {
        let end = Date().addingTimeInterval(s)
        while !cond() && Date() < end { usleep(20_000) }
        XCTAssertFalse(cond(), what, line: line)
    }

    /// Types on `b` what the other Mac shows.
    private func typing<T: Sendable>(on b: Node, _ body: (_ show: @escaping @Sendable (String, String) -> Void) async throws -> T) async throws -> T {
        let shown = Locked<String?>(nil), had = b.requests.get().count
        let typer = Task.detached {
            for _ in 0 ..< 500 {
                if b.requests.get().count > had, let code = shown.get() { _ = b.requests.get().last!.submit(code); return }
                try? await Task.sleep(for: .milliseconds(20))
            }
        }
        defer { typer.cancel() }
        return try await body { code, _ in shown.set(code) }
    }

    private func pair(_ a: Node, _ b: Node, share: Bool = true) async throws {
        b.node.setPairingWindow(true)
        until("listens") { b.node.port != nil }
        _ = try await typing(on: b) { try await a.node.pair(b.endpoint, alsoShare: share, showCode: $0) }
        b.node.setPairingWindow(false)
        until("both online") { a.node.state(of: b.id) == .online && b.node.state(of: a.id) == .online }
    }

    /// A and C linked with B, which carries for them, and not with each other. None tells an address: they are on one
    /// Mac, and only `direct` may say so.
    private func three(auto: (Bool, Bool) = (false, false), relays: Bool = true, share: Bool = true) async throws -> (Node, Node, Node) {
        let quiet: (inout LinkNode.Config) -> Void = { $0.ownAddresses = { [] } }
        let a = try Node("A", bonjour: false, quiet), b = try Node("B", bonjour: false, quiet), c = try Node("C", bonjour: false, quiet)
        nodes += [a, b, c]
        a.node.setLinksOffered(auto.0); c.node.setLinksOffered(auto.1); b.node.setRelays(relays)
        try await pair(a, b, share: share); try await pair(c, b, share: share)
        return (a, b, c)
    }
    private func linkedByCode() async throws -> (Node, Node, Node) {
        let (a, b, c) = try await three()
        until("offered") { a.node.offers.contains { $0.id == c.id } }
        _ = try await typing(on: c) { try await a.node.pair(offered: c.id, alsoShare: true, showCode: $0) }
        until("both online") { a.node.state(of: c.id) == .online && c.node.state(of: a.id) == .online }
        return (a, b, c)
    }
    private func said(_ a: Node, _ to: Node, _ method: String = "echo") async -> String? {
        do { _ = try await a.node.call(to.id, method, timeout: 5); return nil } catch LinkError.remote(let t) { return t } catch { return "\(error)" }
    }

    // MARK: - Linking

    /// The six digits, typed with no Link window open on the far Mac, and then each is served as itself.
    func testTwoMacsLinkThroughAThirdWithACode() async throws {
        let (a, b, c) = try await three()
        until("each is offered the other") { a.node.offers.first?.id == c.id && c.node.offers.first?.id == a.id }
        XCTAssertEqual(a.node.offers.first, .init(id: c.id, name: "C", model: "Mac15,14", via: b.id, refused: false))
        never("nothing is linked by itself") { a.node.peers.peer(c.id) != nil || !c.requests.get().isEmpty }

        let peer = try await typing(on: c) { try await a.node.pair(offered: c.id, alsoShare: true, showCode: $0) }
        XCTAssertEqual(peer.publicKey, c.node.identity.publicKey)
        XCTAssertEqual(c.requests.get().last?.from, a.id)
        until("both online") { a.node.state(of: c.id) == .online && c.node.state(of: a.id) == .online }
        XCTAssertEqual(a.node.via(c.id), b.id); XCTAssertEqual(c.node.via(a.id), b.id)
        XCTAssertNil(a.node.via(b.id))
        until("no longer offered") { a.node.offers.isEmpty && c.node.offers.isEmpty }

        let r = try await a.node.call(c.id, "echo", LinkMessage(body: Data("hi".utf8), blob: Data([1, 2])), timeout: 5)
        XCTAssertEqual(r.body, Data("hi".utf8)); XCTAssertEqual(r.blob, Data([1, 2]))
        XCTAssertEqual(c.service.calls.last?.1, a.id, "C answers A, not B")
        XCTAssertTrue(b.service.calls.isEmpty, "B serves nothing of it")

        // C's switches are for A by name, and it comes from elsewhere.
        c.node.peers.update(a.id) { $0.allowElsewhere = nil }
        var why = await said(a, c)
        XCTAssertTrue(why?.contains("another network") == true, why ?? "answered")
        c.node.peers.update(a.id) { $0.allowElsewhere = true; $0.allowFetch = false }
        why = await said(a, c, "fetch")
        XCTAssertEqual(why, "Opening files is off.")
        why = await said(a, c)
        XCTAssertNil(why)
    }

    /// Four Macs round one, linked in one go: every code is out at the same time, on both sides of a pair too.
    func testSeveralAreLinkedAtOnce() async throws {
        let (a, b, c) = try await three()
        let d = try Node("D", bonjour: false) { $0.ownAddresses = { [] } }, e = try Node("E", bonjour: false) { $0.ownAddresses = { [] } }
        nodes += [d, e]
        try await pair(d, b); try await pair(e, b)
        until("all offered") { a.node.offers.count == 3 }
        let codes = Locked<[String: String]>([:])
        async let linked = withThrowingTaskGroup(of: LinkPeer.self) { g in
            for x in [c, d, e] { g.addTask { try await a.node.pair(offered: x.id, alsoShare: true) { code, name in codes.lock { $0[name] = code } } } }
            return try await g.reduce(into: []) { $0.append($1.id) }
        }
        until("three codes on A, one request on each") { codes.get().count == 3 && [c, d, e].allSatisfy { $0.requests.get().count == 1 } }
        // D asks C meanwhile: C has two requests, and tells them apart.
        let dc = Task { try await d.node.pair(offered: c.id, alsoShare: true) { code, _ in codes.lock { $0["C from D"] = code } } }
        until("C has both") { c.requests.get().count == 2 && codes.get()["C from D"] != nil }
        XCTAssertEqual(Set(c.requests.get().map(\.from)), [a.id, d.id])
        for (x, name) in [(d, "D"), (e, "E")] { XCTAssertEqual(x.requests.get()[0].submit(codes.get()[name]!), .linked) }
        for r in c.requests.get() { XCTAssertEqual(r.submit(codes.get()[r.from == a.id ? "C" : "C from D"]!), .linked) }
        let ids = try await linked; _ = try await dc.value
        XCTAssertEqual(Set(ids), [c.id, d.id, e.id])
        until("all online") { [c, d, e].allSatisfy { a.node.state(of: $0.id) == .online } && c.node.state(of: d.id) == .online }
    }

    /// Both users press Link: one asks and the other types, and they are linked once.
    func testBothPressLinkAtOnce() async throws {
        let (a, _, c) = try await three()
        until("offered") { !a.node.offers.isEmpty && !c.node.offers.isEmpty }
        let (low, high) = a.id < c.id ? (a, c) : (c, a)
        let code = Locked<String?>(nil)
        async let first = low.node.pair(offered: high.id, alsoShare: true) { k, _ in code.set(k) }
        async let second: String = { do { _ = try await high.node.pair(offered: low.id, alsoShare: true) { _, _ in }; return "linked" } catch { return "\(error)" } }()
        until("the higher is asked") { high.requests.get().count == 1 && code.get() != nil }
        XCTAssertEqual(high.requests.get()[0].submit(code.get()!), .linked)
        _ = try await first
        let other = await second
        XCTAssertTrue(other.contains("asking already") || other == "linked", other)
        XCTAssertLessThanOrEqual(low.requests.get().count, 1)
        until("online") { a.node.state(of: c.id) == .online && c.node.state(of: a.id) == .online }
    }

    /// Set to, on both, they link at once and nobody is asked. Each gives the other what it gives the Mac between.
    func testTwoMacsLinkByThemselves() async throws {
        let (a, b, c) = try await three(auto: (true, true))
        until("linked and online") { a.node.state(of: c.id) == .online && c.node.state(of: a.id) == .online }
        XCTAssertTrue(a.requests.get().isEmpty && c.requests.get().count == 0, "no code")
        XCTAssertEqual(a.node.peers.peer(c.id)?.publicKey, c.node.identity.publicKey)
        XCTAssertEqual(c.node.peers.peer(a.id)?.publicKey, a.node.identity.publicKey)
        for (x, y) in [(a, c), (c, a)] {
            let p = try XCTUnwrap(x.node.peers.peer(y.id))
            XCTAssertTrue(p.allowSearch && p.allowFetch && p.allowElsewhere == true && p.allowClipboard == nil)
            let why = await said(x, y, "fetch"); XCTAssertNil(why)
        }
        XCTAssertEqual(a.node.via(c.id), b.id)
        let kept = LinkPeerStore(url: a.dir.appendingPathComponent("peers.json"))
        XCTAssertNotNil(kept.peer(c.id), "on disk")
    }

    /// Neither A nor C lets B search it: B's word does not give the other more.
    func testLinkedByThemselvesTheyGetWhatTheMacBetweenHas() async throws {
        let (a, _, c) = try await three(auto: (true, true), share: false)
        until("linked and online") { a.node.state(of: c.id) == .online && c.node.state(of: a.id) == .online }
        for (x, y) in [(a, c), (c, a)] {
            XCTAssertEqual(x.node.peers.peer(y.id)?.allowSearch, false)
            let why = await said(x, y)
            XCTAssertTrue(why?.contains("Not sharing") == true, why ?? "answered")
        }
    }

    /// One of them wants a code: it is linked with one, or not at all.
    func testACodeIsAskedForUnlessBothSayNot() async throws {
        for auto in [(true, false), (false, true)] {
            let (a, _, c) = try await three(auto: auto)
            until("offered") { !a.node.offers.isEmpty && !c.node.offers.isEmpty }
            never("linked by itself") { a.node.peers.peer(c.id) != nil || c.node.peers.peer(a.id) != nil }
            XCTAssertEqual(a.node.offers.first?.refused, false); XCTAssertEqual(c.node.offers.first?.refused, false)
            _ = try await typing(on: c) { try await a.node.pair(offered: c.id, alsoShare: true, showCode: $0) }
            XCTAssertEqual(c.requests.get().count, 1, "a code was asked for")
        }
    }

    /// Whichever of the two is set to last, they link then, and not at the next round.
    func testSetToLinkByThemselvesLater() async throws {
        for last in [0, 1] {
            let (a, _, c) = try await three(auto: (last == 1, last == 0))
            until("offered") { !a.node.offers.isEmpty && !c.node.offers.isEmpty }
            never("linked", for: 0.6) { a.node.peers.peer(c.id) != nil }
            (last == 0 ? a : c).node.setLinksOffered(true)
            until("linked", timeout: 5) { a.node.state(of: c.id) == .online && c.node.state(of: a.id) == .online }
            XCTAssertEqual(a.node.peers.peer(c.id)?.theyAllowElsewhere, true)
        }
    }

    /// Unlinked, it does not come back by itself; asked for, it does, and the other Mac has not refused it.
    func testAnUnlinkedMacStaysUnlinkedUntilAskedFor() async throws {
        LinkNode.autoLinkRetry = 0.2; LinkNode.pingInterval = 0.3
        let (a, _, c) = try await three(auto: (true, true))
        until("linked") { a.node.state(of: c.id) == .online && c.node.state(of: a.id) == .online }
        await a.node.unlink(c.id)
        until("gone on both") { a.node.peers.peer(c.id) == nil && c.node.peers.peer(a.id) == nil }
        never("back by itself", for: 2) { a.node.peers.peer(c.id) != nil || c.node.peers.peer(a.id) != nil }
        until("listed, as refused") { a.node.offers.first?.refused == true && c.node.offers.first?.refused == true }
        // The Mac that was unlinked cannot undo that.
        do { _ = try await c.node.pair(offered: a.id, alsoShare: true) { _, _ in }; XCTFail("linked") } catch LinkError.remote(let t) {
            XCTAssertEqual(t, LinkNode.declinedHere)
        }
        // The one that did can, with no code, both being set to that.
        _ = try await a.node.pair(offered: c.id, alsoShare: true) { _, _ in XCTFail("a code") }
        until("linked again") { a.node.state(of: c.id) == .online && c.node.state(of: a.id) == .online }
    }

    func testNotNowIsKeptAndRefusesARequest() async throws {
        let (a, _, c) = try await three()
        until("offered") { !a.node.offers.isEmpty && !c.node.offers.isEmpty }
        c.node.refuse(a.id)
        until("marked") { c.node.offers.first?.refused == true }
        XCTAssertEqual(LinkRefusals(url: c.dir.appendingPathComponent("refused.json"))[a.id], .here, "on disk")
        do { _ = try await a.node.pair(offered: c.id, alsoShare: true) { _, _ in }; XCTFail("linked") } catch LinkError.remote(let t) {
            XCTAssertEqual(t, LinkNode.declinedHere)
        }
        XCTAssertTrue(c.requests.get().isEmpty, "no sheet on C")
        XCTAssertEqual(a.node.offers.first?.refused, true, "and A does not ask its own user about it again")
        // C's own Link takes it back.
        _ = try await typing(on: a) { try await c.node.pair(offered: a.id, alsoShare: true, showCode: $0) }
        until("linked") { a.node.state(of: c.id) == .online && c.node.state(of: a.id) == .online }
    }

    // MARK: - What the Mac in the middle can and cannot do

    /// Off, it offers nothing and carries nothing, and what it carried ends.
    func testAMacThatIsNoRelayCarriesNothing() async throws {
        LinkNode.pingInterval = 0.3
        let (a, b, c) = try await three(relays: false)
        never("offered") { !a.node.offers.isEmpty || !c.node.offers.isEmpty }
        do { _ = try await a.node.call(b.id, "relay.open", .json(RelayOpen(to: c.id)), timeout: 5); XCTFail("opened") } catch LinkError.remote {}
        b.node.setRelays(true)
        until("offered") { !a.node.offers.isEmpty }
        _ = try await typing(on: c) { try await a.node.pair(offered: c.id, alsoShare: true, showCode: $0) }
        until("online") { a.node.state(of: c.id) == .online }
        b.node.setRelays(false)
        until("offline") { a.node.state(of: c.id) != .online && c.node.state(of: a.id) != .online }
        never("back") { a.node.state(of: c.id) == .online }
        b.node.setRelays(true)
        until("back once it carries again") { a.node.state(of: c.id) == .online && c.node.state(of: a.id) == .online }
    }

    /// Its word is about the Mac that is there: a key that is not the caller's makes the caller a stranger.
    func testAVouchedKeyIsTheCallers() async throws {
        let (a, b, c) = try await three(auto: (true, true), relays: false)
        // On B's connection, somebody who is not A comes as A.
        let me = try LinkIdentity(key: P256.Signing.PrivateKey())
        let q = DispatchQueue(label: "posing"), relay = LinkRelay()
        let raw = try await rawPeer(of: c, key: b.node.identity, queue: q)
        defer { raw.close() }
        q.sync { raw.setCarrier { [weak raw] f in if let raw { relay.handle(f, from: raw) } } }
        _ = try await raw.call("relay.in", .json(RelayIn(stream: 7, from: a.id, key: a.node.identity.publicKey)), timeout: 5)
        let door = try await LinkDoor.open(.tcp, q) { conn in if let conn { relay.attach(conn, to: raw, stream: 7, queue: q) } }
        let conn = NWConnection(to: door, using: LinkTLS.parameters(identity: me, queue: q) { $0 == c.node.identity.publicKey })
        let ready = Locked(false)
        conn.stateUpdateHandler = { if case .ready = $0 { ready.set(true) } }
        conn.start(queue: q)
        until("reached C") { ready.get() }
        let ch = LinkChannel(connection: conn, peerKey: c.node.identity.publicKey, queue: q) { _, _ in throw LinkError.closed }
        ch.start()
        do { _ = try await ch.call("pair.vouched", .json(PairVouched(name: "A", model: "", share: true, files: true)), timeout: 5); XCTFail("linked") } catch LinkError.remote(let t) {
            XCTAssertEqual(t, LinkNode.notLinked)
        }
        XCTAssertNil(c.node.peers.peer(me.id))
    }

    /// One Mac in the middle and no more: what comes through B is not offered on.
    func testNothingIsCarriedTwice() async throws {
        let (a, b, c) = try await linkedByCode()
        let d = try Node("D", bonjour: false) { $0.ownAddresses = { [] } }
        c.node.setRelays(true)
        try await pair(d, c)
        until("D is offered B, which C reaches itself") { d.node.offers.map(\.id) == [b.id] }
        never("and A, which it does not") { d.node.offers.contains { $0.id == a.id } }
        do { _ = try await d.node.call(c.id, "relay.open", .json(RelayOpen(to: a.id)), timeout: 5); XCTFail("opened") } catch LinkError.remote {}
    }

    // MARK: - Ways

    /// Its own address first, and back to it when it answers again.
    func testDirectlyWhereThatWorks() async throws {
        LinkNode.pingInterval = 0.3; LinkNode.wayRetry = 0.5
        let (a, b, c) = try await linkedByCode()
        XCTAssertEqual(a.node.via(c.id), b.id)
        // C now has an address A can use.
        let port = c.node.port!
        let vpn = try FlipProxy(to: port)
        a.node.peers.update(c.id) { $0.typed = LinkAddress(host: "127.0.0.1", port: vpn.port) }
        until("directly") { a.node.via(c.id) == nil && a.node.state(of: c.id) == .online }
        let why = await said(a, c); XCTAssertNil(why)
        // It goes away: through B again.
        LinkNode.wayRetry = 300
        vpn.stop()
        a.node.peers.update(c.id) { $0.host = nil; $0.port = nil; $0.typed = LinkAddress(host: "127.0.0.1", port: 9) }
        a.node.stop(); a.node.reconcile()
        until("through B again", timeout: 15) { a.node.state(of: c.id) == .online && a.node.via(c.id) == b.id }
    }

    /// What was asked while the way changed is answered.
    func testChangingTheWayLosesNoRequest() async throws {
        LinkNode.pingInterval = 0.3; LinkNode.wayRetry = 0.5
        let (a, _, c) = try await linkedByCode()
        let fails = Locked<[String]>([]), done = Locked(0), stop = Locked(false)
        let asking = Task.detached {
            while !stop.get() {
                do { _ = try await a.node.call(c.id, "echo", LinkMessage(blob: Data(count: 200_000)), timeout: 5); done.set(done.get() + 1) } catch { fails.set(fails.get() + ["\(error)"]) }
            }
        }
        let vpn = try FlipProxy(to: c.node.port!)
        defer { vpn.stop() }
        a.node.peers.update(c.id) { $0.typed = LinkAddress(host: "127.0.0.1", port: vpn.port) }
        until("directly") { a.node.via(c.id) == nil && a.node.state(of: c.id) == .online }
        try await Task.sleep(for: .milliseconds(300))
        stop.set(true); await asking.value
        XCTAssertEqual(fails.get(), []); XCTAssertGreaterThan(done.get(), 10)
    }

    /// The way that measures best, whatever its kind: its own address where that is quick, and through B where its own
    /// is slow, though its own answers first.
    func testTheQuickerWayIsTaken() async throws {
        let (a, b, c) = try await linkedByCode()
        let line = try FlipProxy(to: c.node.port!)
        defer { line.stop() }
        line.delay.set(0.15)
        a.node.stop()
        a.node.peers.update(c.id) { $0.typed = LinkAddress(host: "127.0.0.1", port: line.port); $0.host = nil; $0.port = nil }
        LinkNode.relayHeadStart = 2     // its own address is up first
        a.node.reconcile()
        until("online at its own address") { a.node.state(of: c.id) == .online && a.node.way(c.id) == .elsewhere }
        until("then through B", timeout: 15) { a.node.way(c.id) == .through(b.id) && a.node.state(of: c.id) == .online }
        let carried = line.bytes.get()
        let why = await said(a, c); XCTAssertNil(why)
        never("back to the slow one", for: 1) { a.node.way(c.id) == .elsewhere }
        // The line is good again, and is found so at the next look.
        line.delay.set(0); LinkNode.wayRetry = 0.5; LinkNode.pingInterval = 0.3
        a.node.stop(); a.node.reconcile()
        until("its own address", timeout: 15) { a.node.way(c.id) == .elsewhere && a.node.state(of: c.id) == .online }
        never("through B", for: 1.5) { a.node.way(c.id) != .elsewhere }
        XCTAssertGreaterThan(line.bytes.get(), carried)
    }

    func testWhichWayIsBetter() {
        let m = LinkNode.self
        XCTAssertTrue(m.better(0.02, true, .network, than: 0.05, true, .elsewhere))
        XCTAssertFalse(m.better(0.045, true, .elsewhere, than: 0.05, true, .through("b")), "alike: stay")
        XCTAssertFalse(m.better(0.03, true, .wifi, than: 0.05, true, .elsewhere), "the direct link has to win by more")
        XCTAssertTrue(m.better(0.02, true, .wifi, than: 0.05, true, .elsewhere))
        XCTAssertTrue(m.better(0.05, true, .network, than: 0.05, true, .wifi), "and gives way to a network as quick")
        XCTAssertTrue(m.better(9, true, .elsewhere, than: 0.01, false, .network), "where it shares, at any speed")
        XCTAssertFalse(m.better(0.01, false, .network, than: 9, true, .elsewhere))
        XCTAssertTrue(m.better(9, true, .elsewhere, than: nil, true, .network), "the one in use does not answer")
    }

    func testWhatKindOfWayItIs() throws {
        func way(_ h: String, here: Bool) -> LinkWay { LinkNetwork.way(.hostPort(host: NWEndpoint.Host(h), port: 1), nil, here: here) }
        XCTAssertEqual(way("192.168.1.4", here: true), .network)
        XCTAssertEqual(way("100.64.0.9", here: false), .elsewhere)
        for h in ["127.0.0.1", "::1", "::ffff:127.0.0.1"] { XCTAssertEqual(way(h, here: true), .elsewhere, "forwarded by something here: \(h)") }
        XCTAssertEqual(LinkNetwork.way(.unix(path: "/x"), nil, here: false), .elsewhere)
        try XCTSkipUnless(LinkNetwork.interfaces().contains { $0.name == "awdl0" }, "this Mac's Wi-Fi has no direct link")
        XCTAssertEqual(way("fe80::1%awdl0", here: true), .wifi)
    }

    func testTheUsersChoiceOfWay() async throws {
        let (a, b, c) = try await linkedByCode()
        a.node.setRoute(c.id, LinkPeer.directly)
        until("no way of its own") { a.node.state(of: c.id) != .online }
        never("through B all the same") { a.node.state(of: c.id) == .online }
        a.node.setRoute(c.id, b.id)
        until("through B") { a.node.state(of: c.id) == .online && a.node.via(c.id) == b.id }
        a.node.setRoute(c.id, nil)
        until("on disk") { LinkPeerStore(url: a.dir.appendingPathComponent("peers.json")).peer(c.id).map { $0.route == nil } ?? false }
    }

    /// B goes, and comes back.
    func testTheMacInTheMiddleGoesAndComesBack() async throws {
        let (a, b, c) = try await linkedByCode()
        let t0 = Date()
        let asked = Task { try await a.node.call(c.id, "sleep", timeout: 25) }
        until("C is at it") { c.service.lock.withLock { c.service.calls.last?.0 == "sleep" } }
        b.node.stop()
        do { _ = try await asked.value; XCTFail("answered") } catch { XCTAssertLessThan(-t0.timeIntervalSinceNow, 5, "\(error)") }
        until("C dropped it") { c.service.lock.withLock { c.service.cancelled } == 1 }
        until("offline") { a.node.state(of: c.id) != .online }
        b.node.reconcile()
        until("back", timeout: 20) { a.node.state(of: c.id) == .online && c.node.state(of: a.id) == .online }
        let why = await said(a, c); XCTAssertNil(why)
    }

    // MARK: - Bytes

    /// Much at once in both directions, whole, and nothing left behind.
    func testLargeThingsBothWaysAtOnce() async throws {
        let (a, b, c) = try await linkedByCode()
        let big = Data((0 ..< 3_000_000).map { UInt8(truncatingIfNeeded: $0 &* 2_654_435_761 >> 13) })
        try await withThrowingTaskGroup(of: Void.self) { g in
            for i in 0 ..< 12 {
                let (x, y) = i % 2 == 0 ? (a, c) : (c, a)
                g.addTask {
                    let r = try await x.node.call(y.id, "echo", LinkMessage(body: Data("\(i)".utf8), blob: big), timeout: 30)
                    XCTAssertEqual(r.body, Data("\(i)".utf8)); XCTAssertEqual(SHA256.hash(data: r.blob), SHA256.hash(data: big))
                }
            }
            try await g.waitForAll()
        }
        a.node.stop()
        until("B carries nothing any more") { b.node.carried == 0 }
        let left = try FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path).filter { $0.hasPrefix("omni-link-") }
        XCTAssertEqual(left, [], "no socket left behind")
    }

    /// An end that sends past its window ends its stream, and nothing else on that link.
    func testAnEndThatSendsTooMuchIsCutOff() async throws {
        let (a, b, c) = try await three()
        a.node.stop()
        until("A gone") { b.node.state(of: a.id) != .online }
        let q = DispatchQueue(label: "greedy"), raw = try await rawPeer(of: b, key: a.node.identity, queue: q)
        defer { raw.close() }
        let ended = Locked(false), taken = Locked(0)
        q.sync { raw.setCarrier { f in
            switch f { case .end: ended.set(true); case .taken(_, let n): taken.set(taken.get() + n); case .bytes: break }
        } }
        _ = try await raw.call("hello", .json(Hello(name: "A", model: "m", version: "t", proto: 1, port: nil, addresses: nil, relay: true)), timeout: 5)
        let stream = try await raw.call("relay.open", .json(RelayOpen(to: c.id)), timeout: 5).decode(RelayOpened.self).stream
        XCTAssertEqual(b.node.carried, 1)
        q.sync { for _ in 0 ..< 64 { raw.carry(.bytes(stream, Data(count: LinkRelay.window / 8))) } }
        until("ended") { ended.get() }
        until("B holds nothing for it") { b.node.carried == 0 }
        _ = try await raw.call("ping", timeout: 5)
        XCTAssertEqual(b.node.state(of: c.id), .online)
    }

    // MARK: - One connection is enough

    /// A linked Mac that can reach B and that B cannot reach: B asks it on the connection it opened.
    func testAMacThatCannotBeDialledIsAskedOnItsOwnConnection() async throws {
        let b = try Node("B", bonjour: false), me = try LinkIdentity(key: P256.Signing.PrivateKey())
        try b.node.peers.put(LinkPeer(id: me.id, publicKey: me.publicKey, name: "cafe", model: "", allowSearch: true, allowFetch: true,
                                      theyAllowSearch: false, theyAllowFetch: false))
        b.node.reconcile()
        until("listens") { b.node.port != nil }
        XCTAssertEqual(b.node.state(of: me.id), .offline)
        let q = DispatchQueue(label: "cafe"), raw = try await rawPeer(of: b, key: me, queue: q)
        // An Omni of before this: it answers hello and ping on its connection, and says nothing of relays.
        raw.setHandler { m, msg in
            switch m {
            case "hello": return LinkMessage(body: Data(#"{"name":"cafe","model":"m","version":"0.24.3","proto":1,"allowSearch":true,"allowFetch":true}"#.utf8))
            case "ping": return LinkMessage(body: Data(#"{"allowSearch":true,"allowFetch":true,"generation":1}"#.utf8))
            default: return msg
            }
        }
        _ = try await raw.call("hello", LinkMessage(body: Data(#"{"name":"cafe","model":"m","version":"0.24.3","proto":1}"#.utf8)), timeout: 5)
        until("online") { b.node.state(of: me.id) == .online }
        let r = try await b.node.call(me.id, "echo", LinkMessage(body: Data("x".utf8)), timeout: 5)
        XCTAssertEqual(r.body, Data("x".utf8))
        XCTAssertNil(b.node.peers.peer(me.id)?.host, "the port it came from is no address of its")
        XCTAssertNil(b.node.peers.peer(me.id)?.takesRelay)
        raw.close()
        until("offline with it") { b.node.state(of: me.id) == .offline }
    }

    /// A ping's answer behind a slow file is not a Mac that is gone; silence is.
    func testAMacThatIsStillSendingIsNotDropped() async throws {
        let timeout = LinkNode.pingTimeout
        LinkNode.pingInterval = 0.3; LinkNode.pingTimeout = 0.4
        defer { LinkNode.pingTimeout = timeout }
        let b = try Node("B", bonjour: false), me = try LinkIdentity(key: P256.Signing.PrivateKey())
        try b.node.peers.put(LinkPeer(id: me.id, publicKey: me.publicKey, name: "slow", model: "", allowSearch: true, allowFetch: true,
                                      theyAllowSearch: false, theyAllowFetch: false))
        b.node.reconcile()
        until("listens") { b.node.port != nil }
        let q = DispatchQueue(label: "slow"), raw = try await rawPeer(of: b, key: me, queue: q)
        defer { raw.close() }
        raw.setHandler { m, msg in
            if m == "hello" { return LinkMessage(body: Data(#"{"name":"slow","model":"m","version":"0.24.3","proto":1,"allowSearch":true,"allowFetch":true}"#.utf8)) }
            try await Task.sleep(for: .seconds(60)); return msg
        }
        _ = try await raw.call("hello", LinkMessage(body: Data(#"{"name":"slow","model":"m","version":"0.24.3","proto":1}"#.utf8)), timeout: 5)
        until("online") { b.node.state(of: me.id) == .online }
        let end = Date().addingTimeInterval(2)
        while Date() < end { _ = try await raw.call("ping", timeout: 5); try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertEqual(b.node.state(of: me.id), .online)
        until("dropped once it is silent", timeout: 3) { b.node.state(of: me.id) == .offline }
    }

    /// Omnis before this read what this one says, and are never offered.
    func testAnOlderOmniIsNotOffered() async throws {
        let (a, b, c) = try await three()
        until("offered") { !a.node.offers.isEmpty }
        b.node.queue.sync { _ = b.node.peers.update(c.id) { $0.takesRelay = nil } }
        b.node.pushGrants(a.id)
        until("no longer") { a.node.offers.isEmpty }
        do { _ = try await a.node.call(b.id, "relay.open", .json(RelayOpen(to: c.id)), timeout: 5); XCTFail("opened") } catch LinkError.remote {}
        struct Old: Codable { var allowSearch: Bool; var allowFetch: Bool; var hereOnly: Bool?; var clipboard: Bool?; var generation: Int }
        let now = PingReply(allowSearch: true, allowFetch: true, generation: 3, macs: [RelayMac(id: "x", publicKey: Data(), name: "n", model: "m", online: true, searches: true, searched: true)])
        XCTAssertEqual(try LinkMessage.json(now).decode(Old.self).generation, 3)
        XCTAssertNil(try LinkMessage(body: Data(#"{"allowSearch":true,"allowFetch":true,"generation":3}"#.utf8)).decode(PingReply.self).macs)
    }

    /// A connection to `b` as the holder of `key`, with no node behind it.
    private func rawPeer(of b: Node, key: LinkIdentity, queue: DispatchQueue) async throws -> LinkChannel {
        let conn = NWConnection(to: b.endpoint, using: LinkTLS.parameters(identity: key, queue: queue) { _ in true })
        let ready = Locked(false)
        conn.stateUpdateHandler = { if case .ready = $0 { ready.set(true) } }
        conn.start(queue: queue)
        until("connected") { ready.get() }
        let ch = LinkChannel(connection: conn, peerKey: b.node.identity.publicKey, queue: queue) { _, _ in throw LinkError.closed }
        ch.start()
        return ch
    }
}

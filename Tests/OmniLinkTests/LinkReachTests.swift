import CryptoKit
import Network
import XCTest
@testable import OmniLink

/// Linked Macs on more than one network: which addresses are kept and tried, what a Mac this one does
/// not know can take from it, and what a linked Mac may do from somewhere else.
final class LinkReachTests: XCTestCase, @unchecked Sendable {
    private func until(_ what: String, timeout: Double = 10, _ cond: () -> Bool) {
        let end = Date().addingTimeInterval(timeout)
        while !cond() && Date() < end { usleep(20_000) }
        XCTAssertTrue(cond(), what)
    }

    private func pair(_ a: Node, _ b: Node, at endpoint: NWEndpoint? = nil) async throws -> LinkPeer {
        b.node.setPairingWindow(true)
        until("B listens") { b.node.port != nil }
        let shown = Locked<String?>(nil)
        let typer = Task.detached {
            for _ in 0 ..< 500 {
                if let req = b.requests.get().last, let code = shown.get() { _ = req.submit(code); return }
                try? await Task.sleep(for: .milliseconds(20))
            }
        }
        defer { typer.cancel(); b.node.setPairingWindow(false) }
        return try await a.node.pair(endpoint ?? b.endpoint, alsoShare: true) { code, _ in shown.set(code) }
    }

    /// B up with its Link window closed, as every linked Mac is almost all the time.
    private func quietNode(_ name: String) throws -> Node {
        let b = try Node(name, bonjour: false)
        try b.node.peers.put(LinkPeer(id: "x", publicKey: Data([1]), name: "x", model: "", allowSearch: false,
                                      allowFetch: false, theyAllowSearch: false, theyAllowFetch: false))
        b.node.reconcile()
        until("\(name) listens") { b.node.port != nil }
        return b
    }

    private func stranger(_ port: UInt16) async throws -> LinkChannel {
        let me = try LinkIdentity(key: P256.Signing.PrivateKey())
        let q = DispatchQueue(label: "stranger")
        let conn = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!,
                                using: LinkTLS.parameters(identity: me, queue: q) { _ in true })
        let ready = Locked(false)
        conn.stateUpdateHandler = { if case .ready = $0 { ready.set(true) } }
        conn.start(queue: q)
        until("stranger connected") { ready.get() }
        let ch = LinkChannel(connection: conn, peerKey: LinkTLS.peerKey(conn)!, queue: q) { _, _ in throw LinkError.closed }
        ch.start()
        return ch
    }

    // MARK: - A Mac this one does not know

    /// With the Link window closed a stranger gets one short answer, without this Mac's name, and no more.
    func testAStrangerGetsOneAnswerWithNoNameInIt() async throws {
        let b = try quietNode("Han's Secret Mac")
        for method in ["pair.begin", "hello", "search"] {
            let ch = try await stranger(b.node.port!)
            defer { ch.close() }
            let begin = PairBegin(name: "S", model: "", commit: LinkPairing.commitment(LinkPairing.nonce()), share: true)
            do { _ = try await ch.call(method, .json(begin), timeout: 5); XCTFail("\(method) answered") } catch LinkError.remote(let t) {
                XCTAssertFalse(t.contains("Secret"), "\(method) told a stranger this Mac's name: \(t)")
            }
            until("\(method): closed after its answer", timeout: 3) { ch.isClosed }
        }
        XCTAssertTrue(b.service.calls.isEmpty)
    }

    /// A stranger cannot make this Mac hold a file's worth of bytes for it: a frame larger than a pairing
    /// needs is refused at its length, before it is buffered, window open or closed.
    func testAStrangersLargeFrameIsRefusedAtItsLength() async throws {
        for open in [false, true] {
            let b = try quietNode("B")
            if open { b.node.setPairingWindow(true) }
            let ch = try await stranger(b.node.port!)
            defer { ch.close() }
            var head = Data(); withUnsafeBytes(of: UInt32(20 << 20).bigEndian) { head.append(contentsOf: $0) }
            ch.connection.send(content: head + Data(repeating: 0, count: 1 << 20), completion: .contentProcessed { _ in })
            until("closed on the length (window \(open ? "open" : "closed"))", timeout: 3) { ch.isClosed }
        }
    }

    // MARK: - Addresses

    /// The address the user typed (a VPN's) outlives the two Macs meeting on the same network: with only
    /// the last one kept, the link ended when they parted. The proxy stands for the VPN's address.
    func testATypedAddressIsStillThereAfterAnotherOneWorked() async throws {
        let a = try Node("A", bonjour: false), b = try Node("B", bonjour: false)
        b.node.setPairingWindow(true)
        until("B listens") { b.node.port != nil }
        let vpn = try FlipProxy(to: b.node.port!)
        defer { vpn.stop() }
        let typed = NWEndpoint.hostPort(host: "localhost", port: NWEndpoint.Port(rawValue: vpn.port)!)
        _ = try await pair(a, b, at: typed)
        until("online") { a.node.state(of: b.id) == .online }
        // They meet at home: the last address that worked is B's own there. Then A leaves, and that
        // one answers no more.
        let dead = try FlipProxy(to: b.node.port!); let gone = dead.port; dead.stop()
        a.node.stop()
        a.node.peers.update(b.id) { $0.host = "127.0.0.1"; $0.port = gone }
        a.node.reconcile()
        until("A reaches B at the address that was typed", timeout: 15) { a.node.state(of: b.id) == .online }
    }

    /// Each Mac tells the other its addresses, so one linked at home is found over a VPN later without
    /// its address ever being typed. Only addresses that can mean a Mac are kept.
    func testEachMacKeepsTheAddressesTheOtherSaysItHas() async throws {
        let ofB = Locked(["192.0.2.7"])
        let a = try Node("A", bonjour: false) { $0.ownAddresses = { ["198.51.100.3"] } }
        let b = try Node("B", bonjour: false) { $0.ownAddresses = { ofB.get() } }
        let saved = LinkNode.pingInterval
        LinkNode.pingInterval = 0.3
        defer { LinkNode.pingInterval = saved }
        _ = try await pair(a, b)
        until("both online") { a.node.state(of: b.id) == .online && b.node.state(of: a.id) == .online }
        XCTAssertEqual(a.node.peers.peer(b.id)?.reported, [LinkAddress(host: "192.0.2.7", port: b.node.port!)])
        XCTAssertEqual(b.node.peers.peer(a.id)?.reported, [LinkAddress(host: "198.51.100.3", port: a.node.port!)])
        // A VPN that came up later is told with the next ping.
        ofB.set(["100.64.0.9", "192.0.2.7"])
        until("A hears of it", timeout: 3) { a.node.peers.peer(b.id)?.reported?.map(\.host) == ["100.64.0.9", "192.0.2.7"] }
        let kept = LinkPeerStore(url: a.dir.appendingPathComponent("peers.json")).peer(b.id)
        XCTAssertEqual(kept?.reported?.count, 2, "on disk, for the next launch")
        XCTAssertEqual(kept?.addresses.first?.host, "127.0.0.1", "the one that worked goes first")
    }

    func testOnlyAddressesThatCanMeanAMacAreAccepted() {
        let said = ["100.101.102.103", "127.0.0.1", "169.254.3.4", "0.0.0.0", "224.0.0.251", "255.255.255.255", "router.local", "",
                    "fe80::1", "::1", "::", "ff02::fb", "fd7a:115c:a1e0::1", "2001:db8::5"].map { LinkAddress(host: $0, port: 51298) }
        XCTAssertEqual(LinkNetwork.accepted(said)?.map(\.host), ["100.101.102.103", "fd7a:115c:a1e0::1", "2001:db8::5"])
        XCTAssertEqual(LinkNetwork.accepted([LinkAddress(host: "192.0.2.1", port: 0)]), [])
        let many = (1 ... 200).map { LinkAddress(host: "192.0.2.\($0)", port: 1) }
        XCTAssertEqual(LinkNetwork.accepted(many)?.count, LinkNetwork.maxReported)
        XCTAssertNil(LinkNetwork.accepted(nil), "an older Omni says nothing, which is not that it has none")
    }

    // MARK: - From another network

    private let interfaces = [
        LinkNetwork.Interface(name: "lo0", address: [127, 0, 0, 1], mask: [255, 0, 0, 0], loopback: true),
        LinkNetwork.Interface(name: "en0", address: [192, 168, 6, 20], mask: [255, 255, 252, 0]),
        LinkNetwork.Interface(name: "en0", address: Array(IPv6Address("2001:db8:1:2::10")!.rawValue), mask: Array(repeating: 255, count: 8) + Array(repeating: 0, count: 8)),
        LinkNetwork.Interface(name: "en7", address: [10, 0, 0, 5], mask: [0, 0, 0, 0]),
        LinkNetwork.Interface(name: "utun4", address: [100, 101, 102, 103], mask: [255, 255, 255, 255], tunnel: true),
        LinkNetwork.Interface(name: "utun5", address: [10, 8, 0, 2], mask: [255, 255, 255, 0], tunnel: true),
    ]

    /// The rule on its own: this Mac, or on an interface's own network; never through a tunnel.
    func testWhichAddressesAreOnThisNetwork() {
        func here(_ host: String) -> Bool { LinkNetwork.isHere(.hostPort(host: NWEndpoint.Host(host), port: 1), among: interfaces) }
        for yes in ["127.0.0.1", "::1", "192.168.4.1", "192.168.6.20", "::ffff:192.168.5.9", "2001:db8:1:2::99"] {
            XCTAssertTrue(here(yes), yes)
        }
        for no in ["192.168.8.1", "192.168.3.255", "100.101.102.103", "100.64.0.1", "10.8.0.9", "10.0.0.6", "8.8.8.8",
                   "2001:db8:1:3::1", "fd7a:115c:a1e0::1", "fe80::1", "a-name.local"] {
            XCTAssertFalse(here(no), no)
        }
        XCTAssertFalse(LinkNetwork.isHere(nil, among: interfaces), "what cannot be told is not here")
        XCTAssertFalse(LinkNetwork.isHere(.unix(path: "/x"), among: interfaces))
        XCTAssertEqual(LinkNetwork.own(among: interfaces), ["10.0.0.5", "10.8.0.2", "100.101.102.103", "192.168.6.20", "2001:db8:1:2::10"])
    }

    /// On this Mac's real interfaces: its own addresses, minus the tunnels', are here.
    func testThisMacsOwnInterfacesRead() {
        let all = LinkNetwork.interfaces()
        XCTAssertTrue(all.contains { $0.loopback && $0.address == [127, 0, 0, 1] })
        XCTAssertTrue(all.allSatisfy { $0.address.count == $0.mask.count })
        for i in all where i.address.count == 4 && !i.tunnel {
            let host = IPv4Address(Data(i.address))!
            XCTAssertTrue(LinkNetwork.isHere(.hostPort(host: .ipv4(host), port: 1)), "\(i.name) \(host)")
        }
    }

    /// The rule on real connections: over every address this Mac has on a network (not a tunnel's), the
    /// scoped link-local ones too, the other end reads as here on both sides.
    func testOverThisMacsRealAddressesTheOtherEndIsHere() async throws {
        let hosts = LinkNetwork.interfaces().filter { $0.name.hasPrefix("en") && !$0.tunnel }.compactMap { i -> String? in
            guard i.address.count == 16 else { return IPv4Address(Data(i.address)).map { "\($0)" } }
            var raw = i.address
            let linkLocal = raw[0] == 0xfe && raw[1] & 0xc0 == 0x80
            if linkLocal { raw[2] = 0; raw[3] = 0 }   // where the kernel keeps the interface's number
            return IPv6Address(Data(raw)).map { "\($0)" + (linkLocal ? "%\(i.name)" : "") }
        }
        try XCTSkipIf(hosts.isEmpty, "this Mac is on no network")
        for host in Set(hosts) {
            let a = try Node("A", bonjour: false), b = try Node("B", bonjour: false)
            b.node.setPairingWindow(true)
            until("B listens") { b.node.port != nil }
            let at = NWEndpoint.hostPort(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: b.node.port!)!)
            _ = try await pair(a, b, at: at)
            XCTAssertNil(a.node.peers.peer(b.id)?.allowElsewhere, host)
            XCTAssertNil(b.node.peers.peer(a.id)?.allowElsewhere, host)
            print("here over \(host)")
        }
    }

    /// Two linked Macs, B seeing A come from where `here` says.
    private func linked(here: Locked<Bool>, bonjour: Bool = false) async throws -> (Node, Node) {
        let a = try Node("A", bonjour: bonjour) { $0.isHere = { _ in here.get() } }
        let b = try Node("B", bonjour: false) { $0.isHere = { _ in here.get() } }
        _ = try await pair(a, b)
        until("online") { a.node.state(of: b.id) == .online }
        return (a, b)
    }

    private func redial(_ a: Node, _ b: Node) {
        a.node.stop(); a.node.reconcile()
        until("online again", timeout: 15) { a.node.state(of: b.id) == .online }
    }

    private func refused(_ a: Node, _ b: Node, _ method: String) async -> String? {
        do { _ = try await a.node.call(b.id, method, timeout: 5); return nil } catch LinkError.remote(let t) { return t } catch { return "\(error)" }
    }

    /// Linked at home, A reaches B from somewhere else: nothing, until B's user says so; and what each
    /// side hears of it.
    func testFromAnotherNetworkALinkedMacGetsNothingUntilAllowed() async throws {
        let here = Locked(true)
        let (a, b) = try await linked(here: here)
        let atHome = await refused(a, b, "echo")
        XCTAssertNil(atHome)
        XCTAssertNil(b.node.peers.peer(a.id)?.allowElsewhere, "linked at home: not asked for")

        here.set(false)
        redial(a, b)
        let served = b.service.lock.withLock { b.service.calls.count }
        for m in ["echo", "fetch"] {
            let why = await refused(a, b, m)
            XCTAssertTrue(why?.contains("another network") == true, "\(m): \(why ?? "answered")")
        }
        XCTAssertEqual(b.service.lock.withLock { b.service.calls.count }, served, "the service never ran")
        var seen = a.node.peers.peer(b.id)
        XCTAssertEqual(seen?.theyAllowSearch, false, "what an older Omni reads: not sharing")
        XCTAssertEqual(seen?.theyAllowHereOnly, true, "and why")

        // B's switch, told at once.
        b.node.peers.update(a.id) { $0.allowElsewhere = true }
        b.node.pushGrants(a.id)
        until("A is told") { a.node.peers.peer(b.id)?.theyAllowSearch == true }
        seen = a.node.peers.peer(b.id)
        XCTAssertNil(seen?.theyAllowHereOnly)
        XCTAssertEqual(seen?.theyAllowFetch, true)
        for m in ["echo", "fetch"] { let why = await refused(a, b, m); XCTAssertNil(why, m) }

        // It adds nothing to what is off everywhere, and off again it ends.
        b.node.peers.update(a.id) { $0.allowFetch = false }
        let fetch = await refused(a, b, "fetch")
        XCTAssertNotNil(fetch, "opening files is off everywhere")
        b.node.peers.update(a.id) { $0.allowElsewhere = nil }
        let echo = await refused(a, b, "echo")
        XCTAssertNotNil(echo)
    }

    /// Linked over a VPN, it works over that VPN: whoever typed the code agreed to a Mac somewhere else.
    func testAMacLinkedFromAnotherNetworkIsAllowedFromThere() async throws {
        let (a, b) = try await linked(here: Locked(false))
        XCTAssertEqual(b.node.peers.peer(a.id)?.allowElsewhere, true)
        XCTAssertEqual(a.node.peers.peer(b.id)?.allowElsewhere, true)
        let why = await refused(a, b, "fetch")
        XCTAssertNil(why)
    }

    /// Back home with the VPN's connection still up: Bonjour sees the other Mac, and it is reached here,
    /// where it shares.
    func testAMacThatSharesOnlyAtHomeIsReachedThereOnceSeen() async throws {
        let here = Locked(true)
        let (a, b) = try await linked(here: here, bonjour: true)
        here.set(false)
        redial(a, b)
        until("not shared from there") { a.node.peers.peer(b.id)?.theyAllowHereOnly == true }
        here.set(true)
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(a.node.peers.peer(b.id)?.theyAllowSearch, false, "the connection from there is still the one up")
        // B's own advertisement, made here: B is a node without Bonjour, so A saw none until now.
        let ad = try FlipProxy(to: b.node.port!)
        defer { ad.stop() }
        ad.listener.service = NWListener.Service(name: b.id, type: LinkNode.serviceType, domain: nil,
                                                 txtRecord: NWTXTRecord(["id": b.id, "v": "1"]))
        until("A reaches B at home", timeout: 15) { a.node.peers.peer(b.id)?.theyAllowSearch == true && a.node.state(of: b.id) == .online }
        let why = await refused(a, b, "echo")
        XCTAssertNil(why)
    }

    /// A peers file from before these fields, and one from now read by code that does not know them.
    func testPeersFromAnOlderOmniRead() throws {
        let old = """
        [{"id":"p","publicKey":"AQID","name":"P","model":"m","host":"192.168.1.4","port":51298,"allowSearch":true,"allowFetch":true,
          "theyAllowSearch":true,"theyAllowFetch":true,"linkedAt":0}]
        """
        let p = try XCTUnwrap(try JSONDecoder().decode([LinkPeer].self, from: Data(old.utf8)).first)
        XCTAssertEqual(p.addresses, [LinkAddress(host: "192.168.1.4", port: 51298)])
        XCTAssertTrue(p.maySearch(here: true))
        XCTAssertFalse(p.maySearch(here: false), "off until its user says so")
        let reply = try JSONDecoder().decode(HelloReply.self, from: Data(#"{"name":"n","model":"m","version":"0.24.1","proto":1,"allowSearch":true,"allowFetch":true}"#.utf8))
        XCTAssertNil(reply.addresses); XCTAssertNil(reply.hereOnly); XCTAssertNil(reply.clipboard)
    }

    /// Connections that never finish their handshake do not pile up, and a linked Mac still gets in.
    func testUnfinishedHandshakesAreCapped() async throws {
        let saved = LinkNode.maxHandshakes
        LinkNode.maxHandshakes = 4
        defer { LinkNode.maxHandshakes = saved }
        let b = try quietNode("B")
        let q = DispatchQueue(label: "silent")
        let closed = Locked(0)
        let silent = (0 ..< 12).map { _ in NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: b.node.port!)!, using: .tcp) }
        defer { silent.forEach { $0.cancel() } }
        for c in silent {
            c.stateUpdateHandler = { if case .ready = $0 { c.receive(minimumIncompleteLength: 1, maximumLength: 1) { _, _, done, err in
                if done || err != nil { q.async { closed.set(closed.get() + 1) } }
            } } }
            c.start(queue: q)
            usleep(30_000)
        }
        until("all but the last four gave way", timeout: 5) { closed.get() == 8 }
        let a = try Node("A", bonjour: false)
        let peer = try await pair(a, b)
        XCTAssertEqual(peer.id, b.id)
    }
}

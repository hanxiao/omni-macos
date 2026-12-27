import Foundation
import Network

/// A Mac that a linked Mac can connect this one with, as that Mac tells it.
public struct RelayMac: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var publicKey: Data
    public var name: String
    public var model: String
    /// The Mac in the middle has it on a connection now.
    public var online: Bool
    /// Between it and the Mac in the middle: may it search that one, and the other way.
    public var searches: Bool
    public var searched: Bool
}

/// TWO LINKED MACS THAT DO NOT REACH EACH OTHER, JOINED BY ONE THAT REACHES BOTH (docs/notes/link.md, "Through another
/// Mac"). What it carries is a whole connection of theirs: their own TLS 1.3, each end's key checked by the other, so
/// the Mac in the middle holds bytes it cannot read or change, and a relayed Mac is served, granted and refused as
/// itself. At most one Mac is in the middle: a stream is only taken from, and only put on, a direct connection.
///
/// A stream's bytes are "d" frames on the two links. Each end may have `window` of them on the way and is given more as
/// the other end takes them ("w"), so neither the Mac in the middle nor a slow end holds more than that for it.
///
/// Everything here runs on the node's queue.
final class LinkRelay: @unchecked Sendable {
    static let window = 1 << 20
    /// Told in lumps of this, not for each piece as it is taken: 128 MB/s against 90 on one Mac.
    static let told = window / 4
    static let chunk = 128 << 10
    /// Streams on one connection. Two linked Macs use two.
    static let maxStreams = 32

    private struct Key: Hashable { let channel: ObjectIdentifier; let id: UInt64 }
    /// In the middle: where a stream goes on, and what went that way and is not taken yet.
    private struct Leg { let to: LinkChannel; let id: UInt64; var onTheWay = 0; var key: Key { Key(channel: ObjectIdentifier(to), id: id) } }

    private var legs: [Key: Leg] = [:]
    private var ends: [Key: RelayEnd] = [:]

    var carried: Int { legs.count / 2 }

    func streams(on ch: LinkChannel) -> Int {
        let c = ObjectIdentifier(ch)
        return legs.keys.count { $0.channel == c } + ends.keys.count { $0.channel == c }
    }

    /// In the middle: join a stream on `a` with one on `b`. Returns their ids. Random, because either end of a
    /// connection may be the one in the middle for some stream on it.
    func join(_ a: LinkChannel, _ b: LinkChannel) -> (UInt64, UInt64) {
        let x = UInt64.random(in: 1 ... .max), y = UInt64.random(in: 1 ... .max)
        legs[Key(channel: ObjectIdentifier(a), id: x)] = Leg(to: b, id: y)
        legs[Key(channel: ObjectIdentifier(b), id: y)] = Leg(to: a, id: x)
        return (x, y)
    }

    /// An end: `local` is this Mac's own socket, whose bytes are the stream's.
    func attach(_ local: NWConnection, to ch: LinkChannel, stream: UInt64, queue: DispatchQueue) {
        let key = Key(channel: ObjectIdentifier(ch), id: stream)
        guard !ch.isClosedOnQueue, ends[key] == nil else { local.cancel(); return }
        let end = RelayEnd(local, ch, stream) { [weak self] in self?.ends[key] = nil }
        ends[key] = end
        end.start(queue)
    }

    func handle(_ f: LinkChannel.Carried, from ch: LinkChannel) {
        let c = ObjectIdentifier(ch)
        switch f {
        case .bytes(let id, let d):
            let key = Key(channel: c, id: id)
            if var leg = legs[key] {
                leg.onTheWay += d.count
                guard leg.onTheWay <= Self.window else { end(ch, id); return }
                legs[key] = leg
                leg.to.carry(.bytes(leg.id, d))
            } else {
                ends[key]?.received(d)
            }
        case .taken(let id, let n):
            let key = Key(channel: c, id: id)
            if let back = legs[key] {
                guard n > 0, n <= legs[back.key]?.onTheWay ?? 0 else { end(ch, id); return }
                legs[back.key]?.onTheWay -= n
                back.to.carry(.taken(back.id, n))
            } else {
                ends[key]?.taken(n)
            }
        case .end(let id):
            let key = Key(channel: c, id: id)
            if let leg = legs.removeValue(forKey: key) {
                legs[leg.key] = nil
                leg.to.carry(.end(leg.id))
            } else {
                ends[key]?.close(tell: false)
            }
        }
    }

    /// End a stream this Mac is in the middle of, or an end of, on both sides.
    func end(_ ch: LinkChannel, _ id: UInt64) {
        let key = Key(channel: ObjectIdentifier(ch), id: id)
        if let leg = legs.removeValue(forKey: key) {
            legs[leg.key] = nil
            leg.to.carry(.end(leg.id))
            ch.carry(.end(id))
        } else {
            ends[key]?.close(tell: true)
        }
    }

    func closed(_ ch: LinkChannel) {
        let c = ObjectIdentifier(ch)
        for key in legs.keys where key.channel == c {
            guard let leg = legs.removeValue(forKey: key) else { continue }
            legs[leg.key] = nil
            leg.to.carry(.end(leg.id))
        }
        for (key, end) in ends where key.channel == c { end.close(tell: false) }
    }

    /// This Mac carries nothing for anybody any more.
    func endCarried() {
        while let (key, leg) = legs.first {
            legs[key] = nil
            let back = legs.removeValue(forKey: leg.key)
            leg.to.carry(.end(leg.id))
            back?.to.carry(.end(key.id))
        }
    }

    func endAll() {
        endCarried()
        for end in ends.values { end.close(tell: true) }
    }
}

/// One end of a stream: bytes between this Mac's own socket and the link that carries them. On the node's queue.
private final class RelayEnd: @unchecked Sendable {
    private let local: NWConnection
    private let link: LinkChannel
    private let id: UInt64
    private let onEnd: () -> Void
    /// Bytes this end may still send.
    private var credit = LinkRelay.window
    /// Bytes received and not yet taken by the local socket, and those taken that the other end is not told of yet.
    private var held = 0, untold = 0
    private var reading = false, over = false

    init(_ local: NWConnection, _ link: LinkChannel, _ id: UInt64, onEnd: @escaping () -> Void) {
        self.local = local; self.link = link; self.id = id; self.onEnd = onEnd
    }

    func start(_ queue: DispatchQueue) {
        local.stateUpdateHandler = { [weak self] s in
            switch s {
            case .ready: self?.read()
            case .failed, .waiting, .cancelled: self?.close(tell: true)
            default: break
            }
        }
        local.start(queue: queue)
    }

    private func read() {
        guard !over, !reading, credit > 0 else { return }
        reading = true
        local.receive(minimumIncompleteLength: 1, maximumLength: min(credit, LinkRelay.chunk)) { [weak self] d, _, done, err in
            guard let self else { return }
            self.reading = false
            guard !self.over else { return }
            if let d, !d.isEmpty { self.credit -= d.count; self.link.carry(.bytes(self.id, d)) }
            if done || err != nil { self.close(tell: true) } else { self.read() }
        }
    }

    func received(_ d: Data) {
        held += d.count
        guard !over, held <= LinkRelay.window else { close(tell: true); return }
        local.send(content: d, completion: .contentProcessed { [weak self] err in
            guard let self, !self.over else { return }
            self.held -= d.count
            self.untold += d.count
            if err != nil { self.close(tell: true) } else if self.untold >= LinkRelay.told {
                self.link.carry(.taken(self.id, self.untold))
                self.untold = 0
            }
        })
    }

    func taken(_ n: Int) {
        guard n > 0, credit + n <= LinkRelay.window else { close(tell: true); return }
        credit += n
        read()
    }

    func close(tell: Bool) {
        guard !over else { return }
        over = true
        if tell { link.carry(.end(id)) }
        // What the other end sent last is still on its way into the socket: let it out before the socket goes.
        local.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [local] _ in local.cancel() })
        onEnd()
    }
}

/// A socket in this Mac's temporary folder that takes one connection and is gone. Network.framework runs TLS over an
/// address and nothing else, so a carried stream is given one that only this Mac's user can open.
final class LinkDoor: @unchecked Sendable {
    static let timeout: Double = 10
    private let queue: DispatchQueue
    private let listener: NWListener
    private let path: String
    private var opened: CheckedContinuation<NWEndpoint, Error>?
    private var taker: ((NWConnection?) -> Void)?

    /// `take` runs on `queue`, once: with the connection, or nil when none came.
    private init(_ parameters: NWParameters, _ queue: DispatchQueue, _ take: @escaping (NWConnection?) -> Void) throws {
        self.queue = queue
        let name = "omni-link-" + String(UInt64.random(in: 0 ... .max), radix: 36)
        let own = FileManager.default.temporaryDirectory.appendingPathComponent(name).path
        path = own.utf8.count < 104 ? own : "/private/tmp/" + name      // the longest a socket's path can be
        parameters.requiredLocalEndpoint = .unix(path: path)
        listener = try NWListener(using: parameters)
        taker = take
    }

    static func open(_ parameters: NWParameters, _ queue: DispatchQueue, _ take: @escaping @Sendable (NWConnection?) -> Void) async throws -> NWEndpoint {
        let door = try LinkDoor(parameters, queue, take)
        return try await withCheckedThrowingContinuation { cont in
            queue.async {
                door.opened = cont
                door.listener.newConnectionHandler = { conn in door.end(conn) }
                door.listener.stateUpdateHandler = { s in
                    switch s {
                    case .ready: door.answer(.success(.unix(path: door.path)))
                    case .failed(let e), .waiting(let e): door.answer(.failure(e)); door.end(nil)
                    default: break
                    }
                }
                door.listener.start(queue: queue)
                queue.asyncAfter(deadline: .now() + timeout) { door.end(nil) }
            }
        }
    }

    private func answer(_ r: Result<NWEndpoint, Error>) {
        opened?.resume(with: r)
        opened = nil
    }

    private func end(_ conn: NWConnection?) {
        guard let taker else { conn?.cancel(); return }
        self.taker = nil
        answer(.failure(LinkError.timeout))
        listener.cancel()
        listener.newConnectionHandler = nil
        listener.stateUpdateHandler = nil
        unlink(path)
        taker(conn)
    }
}

struct RelayOpen: Codable { var to: String }
struct RelayOpened: Codable { var stream: UInt64 }
/// `key`: the asking Mac's, as the one in the middle knows it.
struct RelayIn: Codable { var stream: UInt64; var from: String; var key: Data }
struct PairVouched: Codable { var name: String; var model: String; var share: Bool; var files: Bool }
struct PairVouchedReply: Codable { var name: String; var model: String; var share: Bool; var files: Bool }

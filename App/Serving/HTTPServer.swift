import Foundation
import Network
import os

/// Minimal in-process HTTP/1.1 server on Network.framework. Pure transport: it knows
/// nothing about embeddings or routing. All connection callbacks fire on a dedicated
/// serial DispatchQueue (matching Network.framework's model), so there is zero actor-hop
/// overhead on the hot path. Per-request work is dispatched into a detached Task that
/// awaits the async handler; only the LogEntry callback crosses to the main actor (the
/// controller coalesces it).
final class HTTPServer: @unchecked Sendable {
    static let log = Logger(subsystem: "io.hanxiao.omni", category: "serving")

    typealias Handler = @Sendable (HTTPRequest) async -> HTTPResponse

    /// Whether a request, judged by its head alone, may send a body past the default 8 MB cap.
    /// Checked BEFORE the body is buffered, so a caller without the token cannot make the server
    /// hold 48 MB per connection on the LAN scope just by declaring it.
    var admitsLargeBody: @Sendable (HTTPRequest) -> Bool = { _ in false }

    /// Called when the listener fails to come up or dies (e.g. port in use). The
    /// controller installs this to flip its state. Always invoked on `queue`.
    var onFailure: (@Sendable (String) -> Void)?
    /// Called once the listener is actually accepting. Until then the port is NOT known to be
    /// ours: `start` returning only means the listener object was created.
    var onReady: (@Sendable () -> Void)?

    private var handler: Handler
    private let handlerLock = NSLock()
    private let onLog: @Sendable (LogEntry) -> Void
    private let queue = DispatchQueue(label: "omni.serving.http")
    private let maxBody = HTTPParse.maxBody // 8 MB hard cap -> 413
    private let receiveChunk = 64 * 1024
    /// A client that connects and trickles (or sends nothing) must not hold an fd forever.
    private let idleTimeout: TimeInterval = 60
    /// A response gets this long to be taken by the client. Measured: a client that sends and then
    /// reads nothing held its connection past the idle limit with no end in sight (5,244 pipelined
    /// requests, nothing read, still open 70 s later), since that timer is off while a request is
    /// answered, and a send does not complete until the client reads.
    private let writeTimeout: TimeInterval = 120
    /// Accept cap: each connection can hold up to an 8MB buffer, so unbounded accepts are a
    /// memory/fd DoS on the LAN scope. Excess connections are refused at accept.
    private let maxConnections = 64

    private var listener: NWListener?
    /// Accepted live connections (queue-owned), so stop() can close keep-alive sockets instead of
    /// leaking their fds; and a cancelled flag so a stranded read loop stops re-arming work that would
    /// keep driving the GPU gate after the UI shows the server stopped.
    private var conns: [ObjectIdentifier: NWConnection] = [:]
    /// Connections with a request being answered. The rest are kept alive between requests, and one
    /// of those is what gives way when a new connection arrives at the cap.
    private var inFlight: Set<ObjectIdentifier> = []
    /// When each connection last finished a request (or was accepted): the idle one closed first.
    private var lastActive: [ObjectIdentifier: DispatchTime] = [:]
    private var idleTimers: [ObjectIdentifier: DispatchSourceTimer] = [:]
    private var cancelled = false
    /// Local scope: the listener is on the loopback interface only, and any connection whose peer
    /// is not loopback is dropped as well.
    private var loopbackOnly = false

    init(handler: @escaping Handler, onLog: @escaping @Sendable (LogEntry) -> Void) {
        self.handler = handler
        self.onLog = onLog
    }

    /// What answers from now on, with the listener and its connections left alone: a new engine
    /// or store (a model switch) has nothing to do with the port. A restart cut every served
    /// connection for it: `omni` exited 2 with "sent no response", and a long OCR lost its client
    /// while its decode ran on.
    func setHandler(_ h: @escaping Handler) { handlerLock.withLock { handler = h } }

    /// Bind and start accepting. Throws if NWListener can't be created. Runtime bind
    /// failures (port in use) arrive asynchronously via `onFailure`.
    func start(host: String, port: UInt16) throws {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            throw HTTPError.badRequest
        }
        loopbackOnly = (host == "127.0.0.1")

        // NWListener(using:on:) with a port. requiredLocalEndpoint with a port throws EINVAL here;
        // what does work is requiring the LOOPBACK INTERFACE, so in local scope the port is not
        // open on the network at all (it was: every interface, with non-loopback peers dropped in
        // accept() - a LAN scan saw the port answer a TCP handshake). The accept() check stays.
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        if loopbackOnly { params.requiredInterfaceType = .loopback }

        let l = try NWListener(using: params, on: nwPort)
        self.listener = l

        l.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                Self.log.info("serving listener ready on port \(port, privacy: .public)")
                self.onReady?()
            case .failed(let error):
                Self.log.error("serving listener failed: \(String(describing: error), privacy: .public)")
                self.onFailure?(self.describe(error))
            case .waiting(let error):
                // A listener that cannot bind can WAIT rather than fail, and waits for good. It is
                // not serving, so it is a failure as far as anyone watching is concerned.
                Self.log.error("serving listener waiting: \(String(describing: error), privacy: .public)")
                self.onFailure?(self.describe(error))
            case .cancelled:
                break
            default:
                break
            }
        }

        l.newConnectionHandler = { [weak self] conn in
            self?.accept(conn)
        }

        l.start(queue: queue)
    }

    /// Serve on a Unix domain socket at `path` - the `omni` command line's way in (CLI.md). The
    /// same parsing, limits and router as the TCP listener; only the transport differs. The file
    /// is owner-only (0600: connecting needs write permission on it), so no token is asked for,
    /// and it is removed on stop. A path left by a crash is the caller's to clear first.
    func start(unixPath path: String) throws {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.unix(path: path)
        let l = try NWListener(using: params)
        self.listener = l
        unixPath = path
        l.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                chmod(path, 0o600)
                Self.log.info("serving socket ready at \(path, privacy: .public)")
                self.onReady?()
            case .failed(let error), .waiting(let error):
                Self.log.error("serving socket failed: \(String(describing: error), privacy: .public)")
                self.onFailure?(self.describe(error))
            default:
                break
            }
        }
        l.newConnectionHandler = { [weak self] conn in self?.accept(conn) }
        l.start(queue: queue)
    }

    /// Set by start(unixPath:), so stop() removes the socket file - a listener's cancel leaves it.
    private var unixPath: String?

    /// True if the connection's peer is the loopback interface (127.0.0.1 / ::1 / localhost).
    private func isLoopback(_ conn: NWConnection) -> Bool {
        guard case .hostPort(let host, _) = conn.endpoint else { return false }
        switch host {
        case .ipv4(let a): return a.isLoopback || a == .loopback
        case .ipv6(let a): return a.isLoopback || a == .loopback
        case .name(let n, _): return n == "localhost"
        @unknown default: return false
        }
    }

    func stop() {
        // The socket file goes NOW, on the caller's thread, not on `queue` with the rest: a restart
        // binds the same path straight after, and a late unlink would delete the new socket.
        if let path = unixPath { unlink(path); unixPath = nil }
        // Tear down on the serving queue (which owns listener/conns): cancel the listener AND every
        // accepted connection (idle keep-alives leak fds otherwise), and flag cancellation so any
        // in-flight read loop stops re-arming and stops feeding the GPU gate after "Stopped".
        queue.async {
            self.cancelled = true
            self.listener?.cancel()
            self.listener = nil
            for t in self.idleTimers.values { t.cancel() }
            self.idleTimers.removeAll()
            for c in self.conns.values { c.cancel() }
            self.conns.removeAll()
            self.inFlight.removeAll()
            self.lastActive.removeAll()
        }
    }

    // MARK: - Connection handling

    private func accept(_ conn: NWConnection) {
        // Refuse new connections once stopped, over the cap, or non-loopback peers in local scope.
        if cancelled || (loopbackOnly && !isLoopback(conn)) {
            conn.cancel()
            return
        }
        // AT THE CAP, an idle kept-alive connection gives way - the one idle longest - and only a
        // full house of connections each mid-request refuses. Refusing outright meant one client
        // more than the cap was reset on every attempt while others sat open with nothing to say:
        // 64 keep-alive agents and a 65th got 9,742 resets in 20 s.
        if conns.count >= maxConnections {
            let idle = conns.keys.filter { !inFlight.contains($0) }
                .min { (lastActive[$0]?.uptimeNanoseconds ?? 0) < (lastActive[$1]?.uptimeNanoseconds ?? 0) }
            guard let victim = idle, let old = conns.removeValue(forKey: victim) else { conn.cancel(); return }
            idleTimers.removeValue(forKey: victim)?.cancel()
            lastActive[victim] = nil
            old.cancel()
        }
        conns[ObjectIdentifier(conn)] = conn   // track for teardown (accept runs on `queue`)
        lastActive[ObjectIdentifier(conn)] = .now()
        conn.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                self?.touchIdle(conn)
                self?.readRequest(on: conn, buffer: ReadBuffer())
            case .failed, .cancelled:
                self?.idleTimers.removeValue(forKey: ObjectIdentifier(conn))?.cancel()
                self?.conns[ObjectIdentifier(conn)] = nil
                self?.inFlight.remove(ObjectIdentifier(conn))
                self?.lastActive[ObjectIdentifier(conn)] = nil
                conn.cancel()
            default:
                break
            }
        }
        conn.start(queue: queue)
    }

    /// A kept-alive connection's response is out: it is idle until its next request (runs on `queue`).
    private func answered(_ conn: NWConnection) {
        inFlight.remove(ObjectIdentifier(conn))
        guard conns[ObjectIdentifier(conn)] != nil else { return }   // closed while it was answered
        lastActive[ObjectIdentifier(conn)] = .now()
    }

    /// (Re)arm the per-connection idle deadline. Fires on `queue`; a connection that has not
    /// received bytes for `idleTimeout` is closed (slowloris / abandoned keep-alive protection).
    private func touchIdle(_ conn: NWConnection, after limit: TimeInterval? = nil) {
        let key = ObjectIdentifier(conn)
        idleTimers.removeValue(forKey: key)?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + (limit ?? idleTimeout))
        timer.setEventHandler { [weak self, weak conn] in
            guard let self, let conn else { return }
            self.idleTimers.removeValue(forKey: key)?.cancel()
            self.conns[key] = nil
            conn.cancel()
        }
        timer.resume()
        idleTimers[key] = timer
    }

    /// Accumulate bytes until a full request is buffered, then service it. Drains
    /// pipelined requests already sitting in `buffer` before reading more.
    private func readRequest(on conn: NWConnection, buffer: ReadBuffer) {
        if cancelled { conn.cancel(); return }   // server stopped: stop the read loop / GPU feed
        // First, try to satisfy from what we already have (handles pipelining and the
        // case where the head+body arrived in one receive).
        if drain(on: conn, buffer: buffer.data) { return }

        conn.receive(minimumIncompleteLength: 1, maximumLength: receiveChunk) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            self.touchIdle(conn)
            if let data, !data.isEmpty {
                buffer.data.append(data)
                // Part of a request is here: this client is not idle, it is mid-upload, and at the
                // connection cap it does not give way. `answered` clears it with the rest.
                self.inFlight.insert(ObjectIdentifier(conn))
            }

            if error != nil {
                conn.cancel()
                return
            }

            // Parse BEFORE the size check: the cap is on the body, and a complete request whose
            // head takes the buffer a few bytes past it was being refused.
            if self.drain(on: conn, buffer: buffer.data) { return }

            if buffer.data.count > self.maxBody && !self.mayBuffer(buffer.data) {
                self.write(HTTPResponse.json(["error": ["message": "payload too large: the body is over \(self.maxBody / 1_048_576) MB", "type": "invalid_request_error"]], status: 413), to: conn, keepAlive: false) {
                    conn.cancel()
                }
                return
            }

            if isComplete {
                // Peer closed without a complete request.
                conn.cancel()
                return
            }

            self.answerContinue(conn, buffer)
            // Need more bytes.
            self.readRequest(on: conn, buffer: buffer)
        }
    }

    /// `Expect: 100-continue`, answered once the head is in. curl sends it for any body over a
    /// megabyte and then waits a full second for this line before sending the body, so every inline
    /// document upload paid a second for nothing. Sent only for a body the server would accept;
    /// anything else goes on to its 413.
    private func answerContinue(_ conn: NWConnection, _ buffer: ReadBuffer) {
        guard !buffer.continued, let (head, bodyStart, length) = try? HTTPParse.parseHead(buffer.data),
              head.headers["expect"]?.lowercased() == "100-continue",
              buffer.data.distance(from: bodyStart, to: buffer.data.endIndex) < length else { return }
        buffer.continued = true
        guard length <= maxBody || admitsLargeBody(head) else { return }
        conn.send(content: Data("HTTP/1.1 100 Continue\r\n\r\n".utf8), completion: .contentProcessed { _ in })
    }

    /// A buffer past the default cap may keep growing only for a route that takes documents, from a
    /// caller the router would admit, and only up to what its head declared.
    private func mayBuffer(_ buf: Data) -> Bool {
        guard buf.count <= HTTPParse.maxAnyBody + receiveChunk,
              let parsed = try? HTTPParse.parseHead(buf) else { return false }
        let (head, bodyStart, length) = parsed
        guard HTTPParse.bodyCap(forTarget: head.path) > maxBody, admitsLargeBody(head) else { return false }
        return buf.distance(from: bodyStart, to: buf.endIndex) <= length + receiveChunk
    }

    /// Attempt to parse and service exactly one request from `buffer`. Returns true if a
    /// request was found and handled (the continuation owns the next read), false if more
    /// bytes are needed (caller should read on).
    private func drain(on conn: NWConnection, buffer: Data) -> Bool {
        let parsed: (HTTPRequest, Int)?
        do {
            parsed = try HTTPParse.tryParse(buffer)
        } catch HTTPError.payloadTooLarge {
            write(HTTPResponse.json(["error": ["message": "payload too large: the body is over \(self.maxBody / 1_048_576) MB", "type": "invalid_request_error"]], status: 413), to: conn, keepAlive: false) {
                conn.cancel()
            }
            return true
        } catch {
            write(HTTPResponse.json(["error": "bad request"], status: 400), to: conn, keepAlive: false) {
                conn.cancel()
            }
            return true
        }

        guard let (req, consumed) = parsed else { return false }
        inFlight.insert(ObjectIdentifier(conn))

        let residual = consumed < buffer.count
            ? buffer.subdata(in: buffer.index(buffer.startIndex, offsetBy: consumed)..<buffer.endIndex)
            : Data()
        let client = self.remoteDescription(conn)
        let wantsKeepAlive = req.wantsKeepAlive
        let started = DispatchTime.now()
        // The idle deadline is for a client that SENDS nothing. While the handler works the client
        // is waiting on us, and an OCR request runs for minutes - the timer used to close the
        // socket under it at 60 s. Re-armed once the response is out.
        idleTimers.removeValue(forKey: ObjectIdentifier(conn))?.cancel()

        // Hand off the (thread-safe) handler to a detached Task. The engine/store are
        // documented thread-safe, so they are called directly off the main actor here.
        let caller = ServedClient { [weak self] c in self?.queue.async { self?.watchForClose(conn, c) } }
        Task { [weak self] in
            guard let self else { return }
            let answer = self.handlerLock.withLock { self.handler }
            let resp = await ServedClient.$current.withValue(caller) { await answer(req) }
            // The watch has a receive of its own outstanding on this connection, which would take the
            // next request's bytes. Such a request is long by nature; the client connects again.
            let keepAlive = wantsKeepAlive && !caller.isWatched
            // A streamed body is only seen as it goes out, so its first bytes are kept for the log.
            let tap = BodyTap()
            let finish: @Sendable () -> Void = {
                let ms = Double(DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 1_000_000.0
                let streamed = resp.stream != nil
                self.onLog(LogEntry(time: Date(), method: req.method, path: req.routePath,
                                    status: resp.status, ms: ms, client: client,
                                    target: LogEntry.redact(req.path),
                                    userAgent: req.headers["user-agent"] ?? "",
                                    request: LogEntry.summarize(req.body, type: req.headers["content-type"]),
                                    response: streamed
                                        ? LogEntry.summarize(tap.head, type: resp.headers["Content-Type"], total: tap.total)
                                        : LogEntry.summarize(resp.body, type: resp.headers["Content-Type"])))
            }

            if let produce = resp.stream {
                let alive = await self.streamBody({ send in
                    await produce { payload in tap.add(payload); return await send(payload) }
                }, head: resp, to: conn, keepAlive: keepAlive)
                finish()
                self.queue.async {
                    if keepAlive && alive {
                        self.answered(conn)
                        self.touchIdle(conn)
                        self.readRequest(on: conn, buffer: ReadBuffer(residual))
                    } else {
                        conn.cancel()
                    }
                }
                return
            }
            finish()

            // SERIALIZED HERE, on the handler's task: the network queue is one queue for every
            // connection's reads and accepts, and gzip over an answer that carries a sheet of
            // pictures held all of them for as long as it took.
            let bytes = resp.serialize(keepAlive: keepAlive, acceptEncoding: req.headers["accept-encoding"])
            // Hop back to the network queue to write and continue the loop.
            self.queue.async {
                self.send(bytes, to: conn) {
                    if keepAlive {
                        self.answered(conn)
                        self.touchIdle(conn)
                        self.readRequest(on: conn, buffer: ReadBuffer(residual))
                    } else {
                        conn.cancel()
                    }
                }
            }
        }
        return true
    }

    /// Read this connection for its close while a long request runs. Only a request that asks: the
    /// read loop is otherwise off during a handler, so nothing would see a client go, and a posted
    /// receive per search would be a cost on the hot path for nothing. On `queue`.
    private func watchForClose(_ conn: NWConnection, _ client: ServedClient) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: receiveChunk) { [weak self] _, _, complete, error in
            if complete || error != nil { client.setLeft(); return }
            self?.watchForClose(conn, client)
        }
    }

    /// Write a streamed response: the head, then one chunk per `send`, then the terminator.
    /// Returns false if the client went away part-way, in which case the connection is not reused.
    private func streamBody(_ produce: @Sendable (@escaping @Sendable (Data) async -> Bool) async -> Void,
                            head: HTTPResponse, to conn: NWConnection, keepAlive: Bool) async -> Bool {
        let broken = Flag()
        let send: @Sendable (Data) async -> Bool = { bytes in
            if broken.isSet { return false }
            // Limited only while this send is out: between chunks a stream may wait minutes on a decode.
            let ok = await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
                self.queue.async {
                    self.touchIdle(conn, after: self.writeTimeout)
                    conn.send(content: bytes, completion: .contentProcessed { error in
                        self.idleTimers.removeValue(forKey: ObjectIdentifier(conn))?.cancel()
                        c.resume(returning: error == nil)
                    })
                }
            }
            if !ok { broken.set() }
            return ok
        }
        // The producer runs EVEN IF the head could not be sent. It may hold something only its own
        // run gives back - an OCR job holds the decode slot from before the response began - so
        // skipping it here leaked that slot and stalled OCR and indexing until the app restarted.
        // With the client gone every send is false, which is the producer's cue to stop at once.
        _ = await send(head.serializeStreamHead(keepAlive: keepAlive))
        await produce { payload in
            guard !payload.isEmpty else { return !broken.isSet }
            return await send(HTTPResponse.chunk(payload))
        }
        return await send(HTTPResponse.chunk(Data()))
    }

    private func write(_ resp: HTTPResponse, to conn: NWConnection, keepAlive: Bool,
                       acceptEncoding: String? = nil, completion: @escaping () -> Void) {
        send(resp.serialize(keepAlive: keepAlive, acceptEncoding: acceptEncoding), to: conn, completion: completion)
    }

    /// A serialized response onto the connection. On `queue`.
    private func send(_ bytes: Data, to conn: NWConnection, completion: @escaping () -> Void) {
        touchIdle(conn, after: writeTimeout)
        conn.send(content: bytes, completion: .contentProcessed { _ in
            completion()
        })
    }

    // MARK: - Helpers

    private func remoteDescription(_ conn: NWConnection) -> String {
        switch conn.endpoint {
        case .hostPort(let host, _):
            return "\(host)"
        case .unix:
            return "omni cli"
        default:
            return "\(conn.endpoint)"
        }
    }

    private func describe(_ error: NWError) -> String {
        switch error {
        case .posix(let code) where code == .EADDRINUSE:
            return "port in use"
        case .posix(let code):
            return "posix \(code.rawValue)"
        default:
            return "\(error)"
        }
    }
}

/// The caller of a request being answered, for work long enough that the caller may give up on it. An
/// agent's tool timeout closes its socket, and a non-streaming OCR request then decoded on, up to 200
/// pages with the decode slot held and indexing stood down, for nobody. A handler that runs for that
/// long calls `watch()`; reading `hasLeft` is then one lock.
///
/// A client that half-closes its socket after sending reads as gone: TCP cannot tell the two apart
/// without writing to it, and no HTTP client this serves does that.
final class ServedClient: @unchecked Sendable {
    @TaskLocal static var current: ServedClient?
    private let lock = NSLock()
    private var left = false
    private var watched = false
    private let startWatch: @Sendable (ServedClient) -> Void

    init(startWatch: @escaping @Sendable (ServedClient) -> Void) { self.startWatch = startWatch }

    var hasLeft: Bool { lock.withLock { left } }
    var isWatched: Bool { lock.withLock { watched } }
    func setLeft() { lock.withLock { left = true } }

    func watch() {
        let first = lock.withLock { () -> Bool in
            defer { watched = true }
            return !watched
        }
        if first { startWatch(self) }
    }
}

/// The first bytes of a streamed response, and how many went out in all.
private final class BodyTap: @unchecked Sendable {
    private let lock = NSLock()
    private var bytes = Data()
    private var count = 0
    var head: Data { lock.withLock { bytes } }
    var total: Int { lock.withLock { count } }
    func add(_ d: Data) {
        lock.withLock {
            count += d.count
            if bytes.count < LogEntry.bodyLimit { bytes.append(d.prefix(LogEntry.bodyLimit - bytes.count)) }
        }
    }
}

/// A one-way latch readable from any thread.
private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.withLock { value } }
    func set() { lock.withLock { value = true } }
}

/// A connection's unread bytes, appended in place. A `Data` handed down the read loop by value was
/// copied whole on every 64 KB receive, which is quadratic in the body: about 18 GB of copying to
/// take in one 48 MB document. Only ever touched on the server's queue.
private final class ReadBuffer {
    var data: Data
    /// This request's `100 Continue` has been dealt with.
    var continued = false
    init(_ data: Data = Data()) { self.data = data }
}

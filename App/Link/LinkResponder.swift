import AppKit
import Foundation
import ImageIO
import OmniKit
import OmniLink
import UniformTypeIdentifiers

/// What this Mac answers a linked Mac with: searches over its own index on its own GPU, thumbnails,
/// file contents, its sources and folder listings. LinkNode has already checked that the asker is
/// linked and allowed to search (and, for `fetch`, to open files).
///
/// ONLY WHAT THE INDEX HOLDS. Every path a request names is checked against this Mac's index before
/// anything is read: a linked Mac can reach the files Omni indexed here and nothing else - not an
/// arbitrary path, not a file in an excluded folder. The screenshots Omni took here are files of the
/// index like any other, and a linked Mac finds them as this Mac's own surfaces do; one that may open
/// files sees the whole timeline too (`shots`, `shot`).
///
/// THE CLIPBOARD HISTORY NEEDS BOTH: "Allow Clipboard History" for that Mac here, and a request that says
/// it is from a window (`clipboard`). No agent is given it, here or there (AppModel.unsharedFolders).
final class LinkResponder: LinkService, @unchecked Sendable {
    private let lock = NSLock()
    private var engine: OmniEngine?
    private var store: VectorStore?
    private var modelName = ""
    private let lanes = SearchLanes()
    private var generation = 0
    private var heldForBenchmark = false

    /// What these answers come from, moved each time that changes: linked Macs see it in the ping's
    /// reply and learn this Mac's vector space and sources again. There was nothing to tell them, so
    /// a model switch here left them mixing this Mac's scores by a space it no longer had, and an
    /// engine that arrived after they connected left them on "still starting" until the link flapped.
    var serviceGeneration: Int { lock.withLock { generation } }

    /// What the app knows, as these answers need it. NOTHING PER SERVED REQUEST WAITS ON THE MAIN
    /// ACTOR, and `space`, `sources` and `list` each did: a Mac whose main thread was held past the
    /// asking Mac's 10 s lost its link's facts for good.
    private struct Facts: Sendable {
        var files = 0
        var sources: [LinkWire.Source] = []
        var folders: [String] = []
        var photos: [PhotoLibrary.Source] = []
        var clipboard: LinkWire.Source?
        var screenshots: LinkWire.Source?
    }

    private let facts = RecentValue<Facts> { await MainActor.run { LinkResponder.readFacts() } }

    @MainActor private static func readFacts() -> Facts {
        guard let m = AppModel.shared else { return Facts() }
        let clip = AppModel.clipboardDirectory.path
        let roots = m.roots.filter { $0.path != clip }
        let folders = roots.map {
            LinkWire.Source(key: $0.path, name: $0.lastPathComponent, kind: "folder", files: m.folderFileCounts[$0.path] ?? 0)
        }
        let photos = m.photoSources.map {
            LinkWire.Source(key: $0.key, name: $0.title, kind: "photos", files: m.folderFileCounts[$0.key] ?? 0)
        }
        let shots = AppModel.screenshotsDirectory.path
        return Facts(files: m.indexedFiles, sources: folders + photos, folders: roots.map(\.path), photos: m.photoSources,
                     clipboard: m.clipboardHasClips ? .init(key: clip, name: "Clipboard", kind: "clipboard", files: m.folderFileCounts[clip] ?? 0) : nil,
                     screenshots: m.screenshotsHasShots ? .init(key: shots, name: "Screenshots", kind: "screenshots", files: m.folderFileCounts[shots] ?? 0) : nil)
    }

    @MainActor func attach(engine: OmniEngine, store: VectorStore, modelName: String) {
        facts.seed(Self.readFacts())
        lock.withLock { self.engine = engine; self.store = store; self.modelName = modelName; generation += 1 }
    }

    /// What a linked Mac's sidebar lists of this one moved: a folder added, the first clip or screenshot, and at
    /// a launch the counts and Omni's own places, which arrive after the engine. Asked in between, this Mac
    /// answered with less than it has, and the other kept that until the link next dropped.
    private var places: [String] = []
    @MainActor func placesMayHaveMoved() {
        let f = Self.readFacts()
        let now = ([f.clipboard, f.screenshots].compactMap { $0 } + f.sources).map { $0.key + ($0.files > 0 ? " +" : "") }
        let moved = lock.withLock { () -> Bool in
            guard places != now else { return false }
            places = now
            generation += 1
            return true
        }
        if moved { facts.seed(f) }
    }

    func detach() { lock.withLock { engine = nil; store = nil; generation += 1 } }

    /// Each linked Mac's model generation, which its `space` is answered with (LinkWire.Space.media).
    private var mediaOf: [String: String] = [:]

    /// Learned from that Mac. An answer already given said otherwise: the service generation moves, and
    /// it asks again.
    func noteMedia(_ media: String, of peer: String) {
        lock.withLock {
            let told = mediaOf[peer] ?? engine?.generation.rawValue
            mediaOf[peer] = media
            if told != media { generation += 1 }
        }
    }

    /// A benchmark run has the engine to itself: a linked Mac's search would share it with every case.
    func holdForBenchmark(_ held: Bool) { lock.withLock { heldForBenchmark = held } }

    private func backend() throws -> (OmniEngine, VectorStore, String) {
        let held = lock.withLock { heldForBenchmark }
        if held { throw LinkError.refused("Omni on that Mac is running its benchmark.") }
        guard let (e, s, m) = lock.withLock({ () -> (OmniEngine, VectorStore, String)? in
            guard let engine, let store else { return nil }
            return (engine, store, modelName)
        }) else { throw LinkError.refused("Omni on that Mac is still starting.") }
        return (e, s, m)
    }

    func serve(_ method: String, _ msg: LinkMessage, peer: LinkPeer) async throws -> LinkMessage {
        ServedAwake.stay()
        switch method {
        case "space": return try await space(for: peer.id)
        case "search": return try await search(msg.decode(LinkWire.SearchRequest.self), picture: msg.blob, peer: peer)
        case "similar": return try await similar(path(msg, peer))
        case "passages": return try await passages(path(msg, peer))
        case "thumb": return try await thumb(path(msg, peer))
        case "fetch": return try await fetch(path(msg, peer))
        case "sources": return try await sources(own: (try? msg.decode(LinkWire.SourcesRequest.self))?.own == true, peer)
        case "list": return try await list(path(msg, peer))
        case "shots": return try await shots(msg.decode(LinkWire.ShotsRequest.self))
        case "shot": return try await shot(msg.decode(LinkWire.ShotRequest.self))
        default: throw LinkError.refused("Unknown request.")
        }
    }

    /// The request, its `clipboard` true only where this Mac allows it too.
    private func path(_ msg: LinkMessage, _ peer: LinkPeer) throws -> LinkWire.PathRequest {
        var req = try msg.decode(LinkWire.PathRequest.self)
        req.clipboard = Self.sees(req.clipboard, peer)
        return req
    }

    private static func sees(_ asked: Bool?, _ peer: LinkPeer) -> Bool { asked == true && peer.allowClipboard == true }

    // MARK: - Requests

    /// The loaded model's embedding of the space probe text: two Macs whose models give the same
    /// vector (cosine >= 0.999) rank on one scale. The index's stored probe is not used - a new
    /// index has none until its first pass - and an index built by other weights is already
    /// obsolete on its own Mac (AppModel.vectorSpaceDiffers).
    private func space(for peer: String) async throws -> LinkMessage {
        let (engine, _, model) = try backend()
        let generation = serviceGeneration
        let probe = try await offPool { LinkResponder.probe(engine) }
        let files = await facts.get().files
        return try .json(LinkWire.Space(dim: engine.dim, probe: probe, model: model, files: files, fusesText: true,
                                        generation: generation, pictures: engine.generation.rawValue,
                                        media: lock.withLock { mediaOf[peer] } ?? engine.generation.rawValue))
    }

    /// The engine keeps it: one forward per encoder, shared with the model stamp.
    static func probe(_ engine: OmniEngine) -> [Float] {
        engine.vectorSpaceProbe(AppModel.vectorSpaceProbeText)
    }

    /// One search per linked Mac at a time. A Mac typing "b", "be", "bea" cancels the ones it no longer
    /// wants (AppModel.resetRemote), so they end here before they reach this Mac's GPU. The newest used
    /// to win whoever asked: an agent's three searches sent together came back with one Mac's
    /// results and two "superseded", and took the window's own from under it.
    private func search(_ req: LinkWire.SearchRequest, picture: Data, peer: LinkPeer) async throws -> LinkMessage {
        if AppModel.servedIndexObsolete.isOn { throw LinkError.refused("Omni on that Mac is rebuilding its index for its current model.") }
        let (engine, store, _) = try backend()
        await lanes.enter(peer.id)
        defer { Task { await lanes.leave(peer.id) } }
        guard !Task.isCancelled else { throw LinkError.refused("superseded") }
        var f = req.filter.searchFilter
        if !Self.sees(req.clipboard, peer) { f.excludeFolders += AppModel.unsharedFolders }
        let filter = f
        let topK = max(1, min(req.topK, VectorStore.shippedTopK))
        let exclude = Set(req.exclude ?? [])
        let t0 = DispatchTime.now().uptimeNanoseconds
        if req.isListing {
            // The served listing itself (screenshots left out unless their folder is named).
            let (hits, shots) = try await offPool { () -> ([SearchHit], [String: ScreenHints.Moment]) in
                let hits = EngineServingBackend.list(store, filter: filter, topK: topK)
                return (hits, ScreenHints.moments(hits))
            }
            let ms = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6
            return try .json(LinkWire.SearchReply(hits: hits.map(LinkWire.Hit.init), ms: ms,
                                                  shots: shots.isEmpty ? nil : shots, listed: true))
        }
        let (hits, shots): ([SearchHit], [String: ScreenHints.Moment]) = try await offPool {
            let hits = try Self.ranked(req, picture, engine, store, filter: filter, topK: topK, extra: exclude.count)
            let kept = Array(hits.filter { !exclude.contains($0.path) }.prefix(topK))
            // A screenshot Omni took here: when, and the stretch of work around it, from this
            // Mac's screen history. Read with the search, on the served work queue.
            return (kept, ScreenHints.moments(kept))
        }
        let ms = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6
        return try .json(LinkWire.SearchReply(hits: hits.map(LinkWire.Hit.init), ms: ms, shots: shots.isEmpty ? nil : shots))
    }

    /// A picture sent to be searched with, embedded by this Mac's model as its own index's are. Kept with
    /// the query vectors, so the same picture under another filter is not embedded again. nil: not a
    /// picture, or this Mac's pictures are off.
    private static func pictureVector(_ req: LinkWire.SearchRequest, _ picture: Data, _ engine: OmniEngine) -> [Float]? {
        guard let digest = req.picture, digest == QueryPicture.digest(picture) else { return nil }
        let similar = req.similar == true, key = "\u{1}picture \(similar) \(digest)"
        if let v = engine.cachedQueryVector(key) { return v }
        let generation = engine.encoderGeneration
        guard let image = QueryPicture.decode(picture), let v = engine.embedImageQuery(image, asDocument: similar) else { return nil }
        engine.rememberQueryVector(key, v, since: generation)
        return v
    }

    private static func ranked(_ req: LinkWire.SearchRequest, _ picture: Data, _ engine: OmniEngine, _ store: VectorStore,
                               filter: SearchFilter, topK: Int, extra: Int) throws -> [SearchHit] {
        let q = req.query.flatMap { $0.isEmpty ? nil : $0 }
        // A vector alone is taken from any Mac of this width: an Omni from before pictures were sent has
        // nothing else to ask with, and v5's and v5.1's find the same things (link.md).
        if let v = pictureVector(req, picture, engine) ?? req.vector {
            guard v.count == engine.dim else { throw LinkError.refused("Not from this Mac's model.") }
            return store.search(v, filter: filter, topK: topK + extra, textQuery: q)
        }
        if req.picture != nil { throw LinkError.refused("Omni on that Mac could not use the picture.") }
        guard let q else { return [] }
        if let v = engine.cachedQueryVector(q) { return store.search(v, filter: filter, topK: topK, textQuery: q) }
        let generation = engine.encoderGeneration
        if let g = engine.queryVectorGraph(q) {
            let (hits, v) = store.search(queryGraph: g, filter: filter, topK: topK, textQuery: q)
            engine.rememberQueryVector(q, v, since: generation)
            return hits
        }
        return store.search(engine.embedQuery(q), filter: filter, topK: topK, textQuery: q)
    }

    private func similar(_ req: LinkWire.PathRequest) async throws -> LinkMessage {
        let (_, store, _) = try backend()
        let path = Self.local(req.path)
        let (hits, vec): ([SearchHit], [Float]?) = try await offPool {
            try self.servable(req, store)
            guard let v = store.fileVector(path) else { return ([], nil) }
            var f = SearchFilter()
            if req.clipboard != true { f.excludeFolders = AppModel.unsharedFolders }
            return (store.search(v, filter: f, topK: VectorStore.shippedTopK + 1).filter { $0.path != path }, v)
        }
        return try .json(LinkWire.Similar(hits: hits.map(LinkWire.Hit.init), vector: vec))
    }

    private func passages(_ req: LinkWire.PathRequest) async throws -> LinkMessage {
        let (engine, store, _) = try backend()
        let path = Self.local(req.path)
        let found: [ChunkHit] = try await offPool {
            try self.servable(req, store)
            let vec: [Float]
            if let v = req.vector, v.count == engine.dim { vec = v }
            else if let q = req.query, !q.isEmpty { vec = engine.embedQuery(q) }
            else { return [] }
            return store.rankChunks(vec, path: path)
        }
        return try .json(LinkWire.Passages(passages: found.map {
            LinkWire.Passage(chunk: $0.chunkIndex, score: $0.score, snippet: $0.snippet, loc: $0.locator)
        }))
    }

    private func thumb(_ req: LinkWire.PathRequest) async throws -> LinkMessage {
        let (_, store, _) = try backend()
        let path = Self.local(req.path)
        try await offPool { try self.servable(req, store) }
        let px = max(32, min(req.px ?? 256, 1024))
        guard let cg = await Thumbnail.render(path: path, maxPixel: px, side: CGFloat(px) / 2, scale: 2),
              let jpeg = Self.jpeg(cg) else { return LinkMessage() }
        return LinkMessage(body: Data(), blob: jpeg)
    }

    /// A slice of the file (`length` 0 asks for its size and date only). Photos assets are exported
    /// first, exactly as Quick Look on this Mac would.
    static let maxSlice = 4 << 20

    private func fetch(_ req: LinkWire.PathRequest) async throws -> LinkMessage {
        let (_, store, _) = try backend()
        let path = Self.local(req.path)
        // Asked for by its link (an agent's get_linked_file), a shot's copy is named by the link,
        // with no spaces; asked for by its path (the other Mac's window), as its path is.
        let linkName = ScreenShots.isLink(req.path)
            ? req.path.dropFirst(ScreenHistory.linkScheme.count + 1).replacingOccurrences(of: "/", with: "-") + ".heic" : nil
        return try await offPool {
            try self.servable(req, store)
            // CONTENT THAT IS ONLY IN ICLOUD IS NOT WAITED FOR HERE. The Mac asking gives up after 30 s,
            // and a download held one of the four places served requests run in for as long as it took.
            // It goes on by itself, and the next try finds the file.
            // (Another provider's file that is not here is read as before: only iCloud takes the request.)
            if FileExtractor.isDataless(path), (try? FileManager.default.startDownloadingUbiquitousItem(at: URL(fileURLWithPath: path))) != nil {
                throw LinkError.refused("The file is in iCloud and is being downloaded on that Mac. Try again in a moment.")
            }
            guard let url = PhotoActions.materialize(path, limit: 20) else {
                throw LinkError.refused(PhotoLibrary.isPhotoPath(path) ? "The photo is not on that Mac yet. Try again in a moment." : "The file is gone.")
            }
            let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
            let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
            let modified = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
            let info = LinkWire.FileInfo(size: size, modified: modified, name: linkName ?? url.lastPathComponent)
            let offset = max(0, req.offset ?? 0)
            let length = max(0, min(req.length ?? Self.maxSlice, Self.maxSlice))
            guard length > 0, offset < size else { return try .json(info) }
            let fh = try FileHandle(forReadingFrom: url)
            defer { try? fh.close() }
            try fh.seek(toOffset: UInt64(offset))
            let data = try fh.read(upToCount: length) ?? Data()
            return try .json(info, blob: data)
        }
    }

    /// Omni's own places first, as the sidebar has them.
    private func sources(own: Bool, _ peer: LinkPeer) async throws -> LinkMessage {
        _ = try backend()
        let known = await facts.get()
        let places = own ? [Self.sees(true, peer) ? known.clipboard : nil, peer.allowFetch ? known.screenshots : nil].compactMap { $0 } : []
        return try .json(LinkWire.Sources(sources: places + known.sources))
    }

    /// A day of this Mac's screen history, for that Mac's timeline.
    private func shots(_ req: LinkWire.ShotsRequest) async throws -> LinkMessage {
        _ = try backend()
        return try await offPool {
            var calendar = Calendar.current
            if let zone = TimeZone(identifier: req.zone) { calendar.timeZone = zone }
            let history = AppModel.screenHistory
            let target = req.path.flatMap { history.shot(atPath: $0) }
            let day = target.map { calendar.startOfDay(for: Date(timeIntervalSince1970: $0.time)) } ?? req.day.map(Date.init(timeIntervalSince1970:))
            let listing = ShotListing.read(history, day: day, display: target?.display ?? req.display, calendar: calendar)
            return try .json(LinkWire.ShotsReply(listing, at: target?.time))
        }
    }

    /// One shot's frame, all of its pixels. LOOKED UP, not opened by what the request names: its segment is a
    /// file name off the wire.
    private func shot(_ req: LinkWire.ShotRequest) async throws -> LinkMessage {
        _ = try backend()
        return try await offPool {
            let history = AppModel.screenHistory
            guard let shot = history.shots(from: req.time, to: req.time)
                .first(where: { $0.display == req.display && $0.segment == req.segment && $0.index == req.index }),
                let pixels = history.pixels(shot), let jpeg = ScreenCodec.cgImage(pixels).flatMap({ Self.jpeg($0) })
            else { throw LinkError.refused("The screenshot is gone.") }
            return LinkMessage(body: Data(), blob: jpeg)
        }
    }

    /// A folder's indexed children, or a Photos source's assets. Only inside this Mac's sources.
    private func list(_ req: LinkWire.PathRequest) async throws -> LinkMessage {
        let (_, store, _) = try backend()
        let folder = req.path
        let clips = AppModel.isUnshared(folder)
        guard !clips || req.clipboard == true else { throw LinkError.refused("Not shared.") }
        let known = await facts.get()
        let photo = known.photos.first { $0.key == folder }
        guard photo != nil || clips || known.folders.contains(where: { folder == $0 || folder.hasPrefix($0 + "/") }) else {
            throw LinkError.refused("Not a shared folder.")
        }
        if let photo {
            var f = SearchFilter()
            f.folderPrefix = photo.key
            let filter = f
            let hits = try await offPool { store.listMatching(filter: filter, topK: 1000) }
            return try .json(LinkWire.Listing(children: hits.map {
                LinkWire.Child(path: $0.path, folder: false, kind: $0.kind, modified: $0.modified, size: $0.size, files: 0)
            }))
        }
        let kids = try await offPool { store.indexedChildrenDetailed(ofFolder: folder, aggregates: true) }
        return try .json(LinkWire.Listing(children: kids.map {
            LinkWire.Child(path: $0.path, folder: $0.isDirectory, kind: $0.kind, modified: $0.modified,
                           size: $0.size, files: $0.fileCount)
        }))
    }

    // MARK: - Helpers

    /// The path the index holds for what the other Mac asked about: a screenshot's link (an agent
    /// there copied it from a search answer) read back to its shot; anything else as it came.
    static func local(_ asked: String) -> String {
        ScreenShots.isLink(asked) ? ScreenShots.path(forLink: asked) ?? asked : asked
    }

    /// Throws unless the request is for a file this Mac's index holds, and one of the clipboard history
    /// only where that is allowed (`path`). It reads the store, so it runs on the served work queue, not
    /// on the pool thread of the request's task.
    private func servable(_ req: LinkWire.PathRequest, _ store: VectorStore) throws {
        let path = Self.local(req.path)
        guard path.hasPrefix("/") || PhotoLibrary.isPhotoPath(path), req.clipboard == true || !AppModel.isUnshared(path),
              store.fileStatus(paths: [path])[path] != nil
        else { throw LinkError.refused("Not in that Mac's index.") }
    }

    /// Blocking engine and store work, off the cooperative pool (the same rule Thumbnail's decode
    /// gate keeps: a search must not starve the threads every other task runs on). On the served
    /// work queue, which bounds it with the HTTP and socket surfaces' work, instead of a global
    /// queue that answers blocked work with more threads.
    private func offPool<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await ServedWork.run(work)
    }

    static func jpeg(_ cg: CGImage, quality: Double = 0.8) -> Data? {
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, cg, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        return CGImageDestinationFinalize(dest) ? out as Data : nil
    }
}

/// Per-peer search lanes: one search at a time per linked Mac.
actor SearchLanes {
    private var busy: Set<String> = []
    private var waiting: [String: [CheckedContinuation<Void, Never>]] = [:]

    func enter(_ peer: String) async {
        if busy.contains(peer) {
            await withCheckedContinuation { waiting[peer, default: []].append($0) }
        }
        busy.insert(peer)
    }

    func leave(_ peer: String) {
        if var w = waiting[peer], !w.isEmpty {
            let next = w.removeFirst()
            waiting[peer] = w
            next.resume()     // stays busy: handed straight to the next
        } else {
            busy.remove(peer)
        }
    }
}

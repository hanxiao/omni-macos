import AppKit
import Foundation
import OmniKit
import OmniLink
import os

/// Linked Macs in the window (docs/notes/link.md): a search also goes to every linked Mac that
/// lets this one search it, and their hits join this Mac's as they arrive.
///
/// THIS MAC'S SEARCH NEVER WAITS FOR ANOTHER ONE. The local search runs exactly as before and its
/// results go on screen when they are ready; a linked Mac's reply is merged in when (and if) it
/// comes. A Mac that is off, asleep or frozen costs a request that fails at once, or one that times
/// out on its own with nothing waiting on it.
extension AppModel {
    /// The search is scoped to a linked Mac (its row in the sidebar), or to a folder on it.
    struct LinkedScope: Equatable {
        var peer: String
        var folder: String?
    }

    /// How long a linked Mac gets to answer one search. Nothing waits on it: past this its results
    /// are simply not part of this query.
    static let remoteSearchTimeout: Double = 10

    /// Whether a search with the current filters can include linked Macs. A scope to a folder on
    /// THIS Mac (or this Mac's Recents, its clipboard, a Photos source) is a question about this
    /// Mac only.
    var searchesLinkedMacs: Bool {
        linkedScope != nil || (filterFolders.isEmpty && filterFolderNames.isEmpty && !filterRecents && browsedPhotoSource == nil)
    }

    /// Start the linked Macs' half of a search. Called by `search()` after it bumps the token.
    /// `text`: a text query, embedded by each Mac's own model. `file`: what is searched with instead,
    /// `vector` being this Mac's for it: a picture goes to be embedded there too (FileQueryRoute).
    func fanOutRemote(text: String?, file: FileQuery? = nil, vector: [Float]?, filter: SearchFilter, token: Int) {
        guard searchesLinkedMacs else { return }
        let targets = link.searchable(only: linkedScope?.peer)
        guard !targets.isEmpty else { return }
        let folders = linkedScope?.folder.map { [$0] }
        let picture = file.flatMap { $0.kind == .image ? QueryPicture($0.url) : nil }
        for peer in targets {
            let mixable = link.mixable[peer.id] == true
            if let file { askWithFile(file, picture, vector: vector, filter: filter, folders: folders, peer: peer.id, token: token); continue }
            // A text query's vector rides beside the text to a Mac in the same space that fuses the
            // two, which then embeds nothing; any other Mac embeds the text with its own model.
            let v = mixable && link.fusesText[peer.id] == true ? vector : nil
            let req = LinkWire.SearchRequest(query: text, vector: v,
                                             filter: LinkWire.Filter(filter, folders: folders),
                                             topK: Self.searchTopK, clipboard: true)
            launchRemote(peer.id, token: token) { [link] in
                try await link.search(req, peer: peer.id, timeout: Self.remoteSearchTimeout)
                    .filter { !filter.rejectsByExtension($0.path) }
            }
        }
    }

    private func askWithFile(_ file: FileQuery, _ picture: QueryPicture?, vector: [Float]?, filter: SearchFilter,
                             folders: [String]?, peer: String, token: Int) {
        let mixable = link.mixable[peer] == true, sameModel = link.sharesMedia[peer] == true
        let here = file.sourcePath.flatMap { RemotePath.parse($0) }.flatMap { $0.peer == peer ? $0.path : nil }
        // Find Similar on a file of a Mac with another model: that Mac has its own vector for it.
        if here != nil, !sameModel, let remote = file.sourcePath {
            launchRemote(peer, token: token) { [link] in try await link.similar(remote).hits }
            return
        }
        let route = FileQueryRoute.to(sameModel: sameModel, sameText: mixable, takesPictures: link.takesPictures.contains(peer),
                                      isPicture: picture != nil)
        guard route != .nothing else { return }
        let ask = LinkWire.SearchRequest(query: nil, vector: mixable ? vector : nil, filter: LinkWire.Filter(filter, folders: folders),
                                         topK: Self.searchTopK, similar: file.similar ? true : nil, media: link.mediaClaim[peer],
                                         exclude: here.map { [$0] }, clipboard: true)
        launchRemote(peer, token: token) { [link] in
            var req = ask, bytes = Data()
            if route == .picture {
                if let p = picture?.encoded() { req.picture = p.digest; bytes = p.bytes }
                else if req.vector == nil { return [] }   // the picture is gone, and there is nothing else to ask with
            }
            return try await link.search(req, picture: bytes, peer: peer, timeout: Self.remoteSearchTimeout)
                .filter { !filter.rejectsByExtension($0.path) }
        }
    }

    private func launchRemote(_ peer: String, token: Int, _ work: @escaping @Sendable () async throws -> [SearchHit]) {
        remoteInFlight.insert(peer)
        let t = Task { [weak self] in
            let hits: [SearchHit]?
            var why: String?
            do { hits = try await work() } catch { hits = nil; why = LinkController.describe(error, localized: true) }
            guard !Task.isCancelled else { return }
            await MainActor.run { self?.remoteArrived(peer, hits, failure: why, token: token) }
        }
        remoteTasks.append(t)
    }

    /// A new search: the previous one's remote requests are cancelled (each linked Mac is told, and
    /// drops the work if it has not started it) and their results forgotten.
    func resetRemote() {
        for t in remoteTasks { t.cancel() }
        remoteTasks = []
        remoteHits = [:]
        remoteInFlight = []
        localLanded = false
        if link.scopeFailure != nil { link.scopeFailure = nil }
    }

    private func remoteArrived(_ peer: String, _ hits: [SearchHit]?, failure: String? = nil, token: Int) {
        guard token == currentSearchToken else { return }
        if omniPerfEnabled {
            omniPerfLog(String(format: "remote %@ hits=%d since-search=%.1fms local-landed=%@", peer, hits?.count ?? -1,
                               -searchStartedAt.timeIntervalSinceNow * 1000, localLanded ? "yes" : "no"))
        }
        remoteInFlight.remove(peer)
        if let hits { remoteHits[peer] = hits }
        if linkedScope != nil {
            // Scoped to a linked Mac: there is no local half, so its reply IS the result set. One
            // that could not be had is not an empty one: a timeout read as nothing found on that Mac.
            if let failure, link.scopeFailure != failure { link.scopeFailure = failure }
            guard remoteInFlight.isEmpty else { return }
            finishScopedSearch(token: token)
            return
        }
        guard localLanded, hits != nil else { return }
        // With the passages already filled: a reply later than the fill (600 ms after results land,
        // and not run again) put the stored snippets back on every local row.
        let combined = withPassages(combinedHits(), resolved: resolvedQuery)
        if rawResults != combined { rawResults = combined }
    }

    /// The scoped search's end: an empty local half, the linked Mac's hits.
    private func finishScopedSearch(token: Int) {
        guard token == currentSearchToken else { return }
        if searching { searching = false }
        applyScopedResults()
    }

    /// This Mac's hits with the linked Macs' joined: mixed in by score from a Mac in the same vector
    /// space, after them as a group of their own from one that is not. Exactly the local list, in
    /// its own order, when no linked Mac contributed.
    func combinedHits() -> [SearchHit] {
        guard !remoteHits.isEmpty else { return localHits }
        var main = localHits
        var mixedIn = false
        var groups: [[SearchHit]] = []
        for peer in remoteHits.keys.sorted(by: { link.name(of: $0) < link.name(of: $1) }) {
            let hits = remoteHits[peer] ?? []
            if hits.isEmpty { continue }
            if mixes(peer) { main += hits; mixedIn = true } else { groups.append(hits) }
        }
        if mixedIn {
            // Stable: equal scores keep this Mac's hit first.
            main = main.enumerated().sorted { a, b in
                a.element.score != b.element.score ? a.element.score > b.element.score : a.offset < b.offset
            }.map(\.element)
        }
        return main + groups.flatMap { $0 }
    }

    /// Whether that Mac's scores for this search rank with this Mac's: a file's vector also needs the
    /// two to embed pictures and sounds alike.
    private func mixes(_ peer: String) -> Bool { (fileQuery != nil ? link.sharesMedia : link.mixable)[peer] == true }

    /// Is this hit in a group of its own (a linked Mac in another vector space)?
    func isGroupedRemote(_ path: String) -> String? {
        guard let peer = RemotePath.peer(of: path), !mixes(peer) else { return nil }
        return peer
    }

    // MARK: - Scope

    /// Browse and search a linked Mac, or one of its folders.
    func enterLinkedMac(_ peer: String, folder: String? = nil) {
        showsClipboardOff = false
        showsScreenshotsOff = false
        selectFolderForVisualization(nil)
        browsedPhotoSource = nil
        clearLocalScopeQuietly()
        let scope = LinkedScope(peer: peer, folder: folder)
        if linkedScope != scope { linkedScope = scope }
        if hasQuery || fileQuery != nil { search() } else { clearResultsQuietly() }
    }

    func leaveLinkedScope() {
        guard linkedScope != nil else { return }
        linkedScope = nil
        if hasQuery { search() }
    }

    // MARK: - Acting on a linked Mac's file

    /// Fetch, then hand the local copy to `then`. While it fetches the window says so.
    func withRemoteCopy(_ remote: String, _ then: @escaping @MainActor (URL) -> Void) {
        guard remoteOpening != remote else { return }
        remoteOpening = remote
        // A token, not the path: after Cancel and a new click the old task's guard passed on the path,
        // it reported "cancelled" as an error, and its `defer` cleared the new fetch's claim, so the
        // new fetch opened nothing.
        link.remoteOpenToken += 1
        let token = link.remoteOpenToken
        Task { @MainActor in
            defer { if link.remoteOpenToken == token { remoteOpening = nil } }
            do {
                let url = try await RemoteFiles.shared.fetch(remote)
                // Cancelled, or a newer one took over: the copy stays cached, and nothing opens.
                guard link.remoteOpenToken == token else { return }
                then(url)
            } catch {
                guard link.remoteOpenToken == token else { return }   // cancelled by a newer one
                let name = (remote as NSString).lastPathComponent
                remoteError = String(localized: "Couldn\u{2019}t open \u{201C}\(name)\u{201D}. \(LinkController.describe(error, localized: true))",
                                     comment: "Alert when a linked Mac's file could not be fetched; the file's name, then a sentence that says why")
            }
        }
    }

    /// The status line's Cancel: the fetch stops, and what it was for does not happen.
    func cancelRemoteOpen() {
        guard let remote = remoteOpening else { return }
        remoteOpening = nil
        link.remoteOpenToken += 1
        RemoteFiles.shared.cancel(remote)
    }

    /// A shot opens the timeline at its moment, as one of this Mac's does.
    func openRemote(_ remote: String) {
        if let place = LinkedPlaces.of(remote), place.kind == "screenshots", let (peer, path) = RemotePath.parse(remote),
           link.peer(peer)?.theyAllowFetch == true, link.isOnline(peer) {
            linkedShotTarget = path
            clearSearch()
            enterLinkedMac(peer, folder: place.key)
            screenshotTargetTick &+= 1
            return
        }
        let h = searchHit(for: remote)
        withRemoteCopy(remote) { url in
            if let h { OpenAtHit.open(url.path, locator: h.locator, snippet: h.snippet) }
            else { NSWorkspace.shared.openAsync(url) }
        }
    }

    /// What a linked Mac's clip holds, onto this Mac's clipboard: its text, or its picture.
    func copyRemoteClip(_ remote: String) {
        withRemoteCopy(remote) { url in
            Task { @MainActor in
                let data = await Task.detached(priority: .userInitiated) { try? Data(contentsOf: url) }.value
                guard let data else { NSSound.beep(); return }
                if url.pathExtension.lowercased() == "png" { OmniPasteboard.copyImage(png: data) }
                else { OmniPasteboard.copy(String(decoding: data, as: UTF8.self)) }
            }
        }
    }

    func previewRemote(_ remote: String) {
        withRemoteCopy(remote) { [weak self] url in
            // Still the file the user is looking at: arrowing on while it fetched moved the preview on.
            guard let self, self.selection == remote || self.selection == nil else { return }
            self.showPreview(url)
        }
    }

    func searchBySimilarRemote(_ remote: String) {
        withRemoteCopy(remote) { [weak self] url in
            self?.setFileQuery(url, similar: true, transient: true, sourcePath: remote)
        }
    }

    func passagesRemote(_ remote: String) async -> [ChunkHit] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return await link.passages(remote, query: q.isEmpty ? nil : q, vector: lastQueryVectorForLink)
    }
}

// MARK: - Served search (the MCP tool's `macs`, and `omni search --macs`)

extension LinkServed {
    /// The same search on the named linked Macs ("all" for every one), each answering from its own
    /// index. Paths come back as paths on that Mac. A folder scope is a folder on THIS Mac, which
    /// means nothing on another, so a scoped search does not go out. No query and a time range is
    /// a listing there too: the files that Mac changed in the range.
    func servedSearch(_ q: String, filter: SearchFilter, topK: Int, macs: [String], explicit: Bool) async -> [LinkedSearchAnswer] {
        let everyone = macs.contains { $0.caseInsensitiveCompare("all") == .orderedSame }
        let linked = self.peers
        let peers = linked.filter { p in
            everyone || macs.contains { $0.caseInsensitiveCompare(p.name) == .orderedSame || $0 == p.id }
        }
        var out: [LinkedSearchAnswer] = []
        for name in macs where !everyone && !linked.contains(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame || $0.id == name }) {
            let known = linked.map(\.name).joined(separator: ", ")
            out.append(LinkedSearchAnswer(mac: name, hits: [], note: known.isEmpty
                ? "no Mac is linked with this one (File > Link a Mac)"
                : "no linked Mac is called \(name); linked: \(known)"))
        }
        guard filter.folderPrefixes.isEmpty else {
            return explicit ? out + peers.map { LinkedSearchAnswer(mac: $0.name, hits: [], note: "a folder scope applies to this Mac only") } : out
        }
        let reachable = peers.filter { isOnline($0.id) && $0.theyAllowSearch }.map(\.id)
        let v = await ServedWork.run { self.vector(of: q, for: reachable) }
        await withTaskGroup(of: LinkedSearchAnswer.self) { group in
            for p in peers {
                let online = isOnline(p.id), shared = p.theyAllowSearch
                let closed = p.theyAllowHereOnly == true ? "shares its files only on the same network" : "does not share its files with this Mac"
                let req = LinkWire.SearchRequest(query: q.isEmpty ? nil : q, vector: takesVector(p.id) ? v : nil, filter: LinkWire.Filter(filter, folders: nil),
                                                 topK: topK, exclude: nil)
                group.addTask {
                    guard online else { return LinkedSearchAnswer(mac: p.name, hits: [], note: "offline") }
                    guard shared else { return LinkedSearchAnswer(mac: p.name, hits: [], note: closed) }
                    do {
                        let reply = try await self.search(req, peer: p.id, timeout: Self.servedRemoteTimeout)
                        // An Omni from before listings answers one with nothing, which is not "no file".
                        guard !req.isListing || reply.listed else {
                            return LinkedSearchAnswer(mac: p.name, hits: [], note: "its Omni is older and cannot list files by time")
                        }
                        let hits = reply.hits.filter { !filter.rejectsByExtension($0.path) }
                        return LinkedSearchAnswer(mac: p.name, hits: hits.map { h in
                            SearchHit.make(path: RemotePath.parse(h.path)?.path ?? h.path, score: h.score, snippet: h.snippet,
                                           kind: h.kind, chunkIndex: h.chunkIndex, modified: h.modified, width: h.width,
                                           height: h.height, duration: h.duration, size: h.size, locator: h.locator,
                                           chunkCount: h.chunkCount)
                        }, note: nil, canOpen: p.theyAllowFetch, shots: reply.shots)
                    } catch {
                        return LinkedSearchAnswer(mac: p.name, hits: [], note: LinkController.describe(error))
                    }
                }
            }
            for await a in group { out.append(a) }
        }
        return out.sorted { $0.mac.localizedCaseInsensitiveCompare($1.mac) == .orderedAscending }
    }

    /// An agent waits for the answer, so a served search gives linked Macs less time than the
    /// window, which never waits at all. Replies measured ~80 ms on a LAN-less loopback pair.
    static let servedRemoteTimeout: Double = 3

    /// `get_linked_file`: copy a linked Mac's file (a path from its search results) here, read-only,
    /// and return where. The same fetch Open and Quick Look use, under the same grant.
    func servedFetch(_ mac: String, path: String) async -> (path: String?, error: String?) {
        let linked = self.peers
        guard let p = linked.first(where: { $0.name.caseInsensitiveCompare(mac) == .orderedSame || $0.id == mac }) else {
            let known = linked.map(\.name).joined(separator: ", ")
            return (nil, known.isEmpty ? "no Mac is linked with this one" : "no linked Mac is called \(mac); linked: \(known)")
        }
        guard isOnline(p.id) else { return (nil, "\(p.name) is offline") }
        guard p.theyAllowFetch else { return (nil, "\(p.name) does not allow opening its files") }
        do {
            return (try await RemoteFiles.shared.fetch(RemotePath.make(peer: p.id, path: path), served: true).path, nil)
        } catch {
            return (nil, LinkController.describe(error))
        }
    }
}

/// Omni's own places on the linked Macs, by the keys of what is in them: a row there is named, placed and
/// opened as one of this Mac's is. Read from row bodies: a lock and a prefix compare, and nothing at all
/// for a path on this Mac.
enum LinkedPlaces {
    struct Place: Sendable, Equatable { var key: String; var name: String; var kind: String }
    private static let state = OSAllocatedUnfairLock(initialState: [(prefix: String, place: Place)]())

    static func set(_ sources: [String: [LinkWire.Source]]) {
        let all = sources.flatMap { peer, list in
            list.filter { $0.kind == "clipboard" || $0.kind == "screenshots" }
                .map { (RemotePath.make(peer: peer, path: $0.key) + "/", Place(key: $0.key, name: $0.name, kind: $0.kind)) }
        }
        state.withLock { $0 = all }
    }

    static func of(_ path: String) -> Place? {
        guard RemotePath.isRemote(path) else { return nil }
        return state.withLock { $0.first { path.hasPrefix($0.prefix) }?.place }
    }
}

/// "Is this result a file on this Mac?" in one place: a Photos asset, a linked Mac's file and a
/// shot of the screen history are not.
enum ResultPath {
    static func isRemote(_ p: String) -> Bool { RemotePath.isRemote(p) }
    /// A shot of the screen history: a frame of its video, with a path in the index and no file.
    static func isShot(_ p: String) -> Bool { ScreenShots.isShotPath(p) }
    /// The same, or a linked Mac's: what a row is named and described as.
    static func showsShot(_ p: String) -> Bool { isShot(p) || LinkedPlaces.of(p)?.kind == "screenshots" }
    /// Not a file on this Mac's disk: a Photos asset, a linked Mac's file or a shot.
    static func isVirtual(_ p: String) -> Bool { PhotoLibrary.isPhotoPath(p) || RemotePath.isRemote(p) || isShot(p) }

    /// What a result row calls a path: its file name, and for a shot its moment and window
    /// ("00:12:34 Home X"; the date before it when not today). A shot's path is the name 0.20.2's
    /// HEIC had, which no file carries now; cut in the middle, four shots of one window read the
    /// same and the time that tells them apart was what went. `modified` is the shot's time.
    /// Lexical, as ResultRow.fileName must be: read from row bodies. `today`: AppModel.calendarDay,
    /// for a shot; a list left open over midnight then gives yesterday's shots their date.
    static func name(_ p: String, modified: Double, today: Date) -> String {
        let file = (p as NSString).lastPathComponent
        guard showsShot(p), file.utf8.count > 20 else { return file }
        var subject = String((file as NSString).deletingPathExtension.dropFirst(20))   // "2026-11-16 00.12.34 "
        if let dash = subject.range(of: " - ") { subject = String(subject[dash.upperBound...]) }
        let date = Date(timeIntervalSince1970: modified)
        let when = SidebarFolds.daysBack(date, from: today) == 0 ? date.formatted(shotTime) : date.formatted(shotDayTime)
        return subject.isEmpty ? when : when + "  " + subject
    }
    private static let shotTime = Date.FormatStyle().hour().minute().second()
    private static let shotDayTime = Date.FormatStyle().month(.abbreviated).day().hour().minute().second()
}

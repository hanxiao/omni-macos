import Foundation
import OmniKit

/// WHAT OMNI INDEXES, over HTTP: list it, add to it, pause it, remove from it.
///
/// The one rule this file exists to keep: **every operation here is the sidebar's operation.**
/// Adding a folder through the API and dropping one on the sidebar reach the same AppModel method,
/// so an API-added folder is canonicalized, persisted, watched, queued and preempted exactly like a
/// hand-added one, and there is no second code path to keep in step. The closures below are the
/// whole seam - Serving still knows nothing about AppModel, for the same reason ServingBackend
/// exists.
///
/// Mutating routes are deliberately all POST. A DELETE carrying a body is awkward for clients and
/// for the tiny server here, and the four verbs read as what they are: the four things the sidebar
/// can do.

// MARK: - The seam

/// One thing Omni indexes: a folder, or a slice of the Photos library.
struct ServedSource: Sendable {
    let key: String        // absolute folder path, or "photos://<id>"
    let kind: String       // "folder" | "photos"
    let name: String       // what the sidebar shows
    let paused: Bool
    let indexing: Bool     // a pass is working on it right now
    let queued: Bool       // added, waiting its turn
    let indexedFiles: Int  // rows the store holds under it
    let done: Int          // live pass progress; 0/0 when idle
    let total: Int
}

/// A Photos album the caller could add but has not. Returned alongside the sources so an agent can
/// go from "what can I add" to "add it" without a second round trip - the album's identifier is
/// not guessable, so listing it is the only way to name it.
struct ServedAlbum: Sendable {
    let id: String
    let title: String
    let count: Int
    let smart: Bool
}

struct SourcesSnapshot: Sendable {
    let sources: [ServedSource]
    /// The Photos albums not added yet. Read from Photos off the main actor, after the rest.
    var albums: [ServedAlbum]
    let photosAuthorized: Bool
    let indexing: Bool
    /// The user paused indexing in the app (File > Pause Indexing).
    var paused = false
    /// Why queued file changes are not being indexed (AppModel.fsChangesHeldBy), or nil.
    var heldBy: String? = nil
    /// File changes queued and not yet indexed, and since when. A new file that file_status cannot
    /// find is usually one of these, and "NOT indexed" sent agents off to say it was not on the Mac.
    var waitingChanges = 0
    var waitingSince: Date? = nil
    /// The queued paths and the running reconcile's batch: what file_status checks a path against.
    /// The sets themselves, not one made of them on the main actor for every snapshot.
    var waiting: [Set<String>] = []
    /// The rules a crawl goes by, so a file they leave out is not said to be on its way.
    var ignore = OmniIgnore(text: "")
    /// What a caller gets before the model is ready - not an error, just nothing indexed yet.
    static let empty = SourcesSnapshot(sources: [], albums: [], photosAuthorized: false, indexing: false)

    /// One line on queued changes that are not searchable yet, or nil when there are none and
    /// nothing is paused. list_sources leads with it; search only says it when indexing is held.
    var waitingLine: String? {
        let since = waitingSince.map { " since " + Self.clock($0) } ?? ""
        let changes = "\(waitingChanges.formatted()) file change\(waitingChanges == 1 ? "" : "s")\(since)"
        if paused {
            return waitingChanges > 0
                ? "Indexing is PAUSED in Omni: \(changes) are not indexed or searchable yet. The user resumes it in the app (File > Resume Indexing)."
                : "Indexing is PAUSED in Omni: new and changed files are not indexed until the user resumes it in the app (File > Resume Indexing)."
        }
        guard waitingChanges > 0 else { return nil }
        if let heldBy { return "Indexing is waiting (\(heldBy)): \(changes) are not indexed or searchable yet." }
        return "\(changes) queued for indexing, not searchable yet."
    }

    /// "17:53 (2h 4m ago)": the clock time a user would recognise, and the age an agent can act on.
    static func clock(_ d: Date) -> String {
        let s = Int(max(0, -d.timeIntervalSinceNow))
        let age = s < 60 ? "\(s)s" : s < 3600 ? "\(s / 60)m" : "\(s / 3600)h \(s % 3600 / 60)m"
        return d.formatted(date: .omitted, time: .shortened) + " (\(age) ago)"
    }
}

/// The outcome of a mutation. `error` non-nil means nothing changed.
struct SourceMutation: Sendable {
    let key: String?
    let error: String?
    /// Done, but not what the verb says: a folder added inside one already indexed starts no
    /// indexing of its own, and the caller must not read "now indexing <parent>" as its answer.
    var note: String? = nil
    static func ok(_ key: String) -> SourceMutation { .init(key: key, error: nil) }
    static func fail(_ message: String) -> SourceMutation { .init(key: nil, error: message) }
}

/// Async closures supplied by AppModel. Every one hops to the main actor on its own side.
struct SourcesControl: Sendable {
    var snapshot: @Sendable () async -> SourcesSnapshot
    /// The same snapshot, at most a second old and never waited for once there is one: what served
    /// SEARCH reports index state from. It hopped to the main actor on every request, so an agent's
    /// search waited for whatever the main thread was doing - with the sidebar redrawing for each
    /// served query, that was seconds (index.md, "Served search under load"). `list_sources`, which
    /// is ABOUT the sources, still takes `snapshot`.
    var recentSnapshot: @Sendable () async -> SourcesSnapshot
    var addFolder: @Sendable (String) async -> SourceMutation
    var addAlbum: @Sendable (String) async -> SourceMutation
    var setPaused: @Sendable (String, Bool) async -> SourceMutation
    var remove: @Sendable (String) async -> SourceMutation
    /// The search tool's `macs`: the same search on linked Macs (docs/notes/link.md), by name or
    /// "all". Each answers from its own index. `explicit`: the caller named them (an unnamed
    /// default stays quiet about Macs a folder scope rules out). nil when the app has not wired it.
    var linkedSearch: (@Sendable (_ query: String, _ filter: SearchFilter, _ topK: Int, _ macs: [String], _ explicit: Bool) async -> [LinkedSearchAnswer])? = nil
    /// `get_linked_file`: a linked Mac's file copied here; the local path, or why not.
    var linkedFetch: (@Sendable (_ mac: String, _ path: String) async -> (path: String?, error: String?))? = nil
}

/// Stale-while-revalidate over app state on the main actor (`SourcesControl.snapshot`, the linked
/// responder's facts): the first caller waits for a snapshot, unless one was seeded; after that every
/// caller gets the last one at once, and one that finds it over a second old starts a single refresh
/// in the background.
final class RecentValue<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value?
    private var at = Date.distantPast
    private var refreshing = false
    private let fetch: @Sendable () async -> Value

    init(_ fetch: @escaping @Sendable () async -> Value) { self.fetch = fetch }

    /// A value older than this is another moment's, and is not handed out while a fresh one can be
    /// had. Requests come in bursts: the first of a burst found the value the LAST burst left,
    /// minutes old, and file_status said "Omni is indexing Papers now (16 of 16)" of an index that
    /// had long finished. That one caller waits for a fresh value (one hop to the main actor, which
    /// a search rides beside its scan); the rest of its burst get the old one meanwhile, as before.
    static var maxAge: TimeInterval { 5 }

    func get() async -> Value {
        let (cached, refresh, wait) = lock.withLock { () -> (Value?, Bool, Bool) in
            guard value != nil else { return (nil, false, true) }
            let age = -at.timeIntervalSinceNow
            guard age > 1, !refreshing else { return (value, false, false) }
            refreshing = true
            return (value, true, age > Self.maxAge)
        }
        if let cached, !wait {
            if refresh { Task { self.store(await self.fetch()) } }
            return cached
        }
        let s = await fetch()
        store(s)
        return s
    }

    /// A value already in hand, so that no caller has to wait for the first one.
    func seed(_ v: Value) { store(v) }

    private func store(_ s: Value) {
        lock.withLock { value = s; at = Date(); refreshing = false }
    }
}

/// One linked Mac's answer to a served search: its hits (paths on THAT Mac), or why there are none.
struct LinkedSearchAnswer: Sendable {
    let mac: String
    let hits: [SearchHit]
    let note: String?
    /// That Mac lets this one open its files, so `get_linked_file` will work on these paths.
    var canOpen = false
    /// What that Mac said of the hits that are its screenshots, by path there.
    var shots: [String: ScreenHints.Moment] = [:]
}

// MARK: - HTTP

enum SourcesAdapter {

    static func handle(_ req: HTTPRequest, route: String, _ control: SourcesControl?) async -> HTTPResponse {
        guard let control else {
            return error("indexing control is unavailable (the index is still loading)", status: 503)
        }
        switch (req.method, route) {
        case ("GET", "/v1/sources"):
            return json(snapshotBody(await control.snapshot()))

        case ("POST", "/v1/sources/add"):
            guard let body = jsonBody(req) else { return error("body must be a JSON object") }
            let path = string(body["path"])
            let album = string(body["album"])
            // Exactly one of the two: a request naming both is a caller bug, and guessing which it
            // meant would silently index the wrong thing.
            switch (path, album) {
            case (let p?, nil): return await mutation(await control.addFolder(p), control)
            case (nil, let a?): return await mutation(await control.addAlbum(a), control)
            case (nil, nil): return error("'path' (a folder) or 'album' (\"all\", or an album id from GET /v1/sources) is required")
            default: return error("give 'path' or 'album', not both")
            }

        case ("POST", "/v1/sources/pause"):
            guard let body = jsonBody(req), let key = string(body["key"]) else {
                return error("'key' is required (from GET /v1/sources)")
            }
            // Default true so `{"key": ...}` pauses; resuming is the explicit one.
            let paused = (body["paused"] as? Bool) ?? true
            return await mutation(await control.setPaused(key, paused), control)

        case ("POST", "/v1/sources/remove"):
            guard let body = jsonBody(req), let key = string(body["key"]) else {
                return error("'key' is required (from GET /v1/sources)")
            }
            return await mutation(await control.remove(key), control)

        default:
            return error("no route for \(req.method) \(route)", status: 404)
        }
    }

    /// Routes this adapter owns, so the Router can dispatch without repeating the list.
    static func owns(_ route: String) -> Bool {
        route == "/v1/sources" || route.hasPrefix("/v1/sources/")
    }

    // MARK: Shaping

    private static func jsonBody(_ req: HTTPRequest) -> [String: Any]? {
        guard !req.body.isEmpty,
              let obj = try? JSONSerialization.jsonObject(with: req.body),
              let dict = obj as? [String: Any] else { return nil }
        return dict
    }

    private static func string(_ v: Any?) -> String? {
        guard let s = v as? String else { return nil }
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }

    /// Also the sources tools' structuredContent for the `omni` command line (MCPAdapter).
    static func snapshotBody(_ s: SourcesSnapshot) -> [String: Any] {
        [
            "indexing": s.indexing,
            "indexing_paused": s.paused,
            "held_by": s.heldBy.map { $0 as Any } ?? NSNull(),
            "waiting_changes": s.waitingChanges,
            "waiting_since": s.waitingSince.map { ISO8601DateFormatter().string(from: $0) as Any } ?? NSNull(),
            "photos_authorized": s.photosAuthorized,
            "sources": s.sources.map { src -> [String: Any] in
                var row: [String: Any] = [
                    "key": src.key,
                    "kind": src.kind,
                    "name": src.name,
                    "paused": src.paused,
                    "indexing": src.indexing,
                    "queued": src.queued,
                    "indexed_files": src.indexedFiles,
                ]
                // Only while a pass is actually counting this source - a stale 0/0 on an idle row
                // reads as "nothing here", which is what the sidebar's own progress rules avoid.
                if src.total > 0 { row["progress"] = ["done": src.done, "total": src.total] }
                return row
            },
            "available_photo_albums": s.albums.map {
                ["id": $0.id, "title": $0.title, "count": $0.count, "smart": $0.smart]
            },
        ]
    }

    /// A mutation answers with the FULL new state, not just an ack: the caller's next question is
    /// always "so what is indexed now", and a source's key is canonicalized on the way in (a
    /// symlinked path, a nested folder absorbed by its parent), so echoing the request back would
    /// often be a lie.
    private static func mutation(_ m: SourceMutation, _ control: SourcesControl) async -> HTTPResponse {
        if let err = m.error { return error(err) }
        var body = snapshotBody(await control.snapshot())
        body["changed"] = m.key ?? ""
        return json(body)
    }

    private static func json(_ body: [String: Any]) -> HTTPResponse { HTTPResponse.json(body) }

    private static func error(_ message: String, status: Int = 400) -> HTTPResponse {
        HTTPResponse.json(["error": ["message": message, "type": "invalid_request_error"]], status: status)
    }
}

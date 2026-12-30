import Foundation
import OmniKit
import OmniLink

/// What two copies of Omni say to each other over the link (docs/notes/link.md). JSON bodies; file
/// bytes and thumbnails travel in the message's blob. Every path in here is a path on the Mac that
/// ANSWERS - the asking Mac turns it into an `omni-link://` key only when it shows it.
enum LinkWire {
    /// The search filter, as the asking Mac's window expresses it. Folders are folders on the
    /// answering Mac (a linked Mac's folder scope), never this Mac's.
    struct Filter: Codable, Sendable, Hashable {
        var kinds: [String]?
        var folders: [String]?
        var ext: String?
        var since: Double?
        var until: Double?
        var filename: String?
        var tags: [String]?
        var excludeTags: [String]?
        var recents: Int?
        /// Optional, so a peer from before `-ext:` decodes the request and ignores it; the asking
        /// side re-applies it to what comes back (see `linkedSearch`).
        var excludeExts: [String]?

        init(_ f: SearchFilter, folders: [String]?) {
            kinds = f.kinds.isEmpty ? nil : f.kinds.sorted()
            self.folders = folders?.isEmpty == false ? folders : nil
            ext = f.ext
            since = f.since
            until = f.until
            filename = f.filenameQuery
            tags = f.tagTerms.isEmpty ? nil : f.tagTerms
            excludeTags = f.tagExcludeTerms.isEmpty ? nil : f.tagExcludeTerms
            recents = f.recentsLimit
            excludeExts = f.excludeExts.isEmpty ? nil : f.excludeExts
        }

        var searchFilter: SearchFilter {
            var f = SearchFilter()
            f.kinds = Set(kinds ?? [])
            f.folderPrefixes = folders ?? []
            f.ext = ext
            f.since = since
            f.until = until
            f.filenameQuery = filename
            f.tagTerms = tags ?? []
            f.tagExcludeTerms = excludeTags ?? []
            f.recentsLimit = recents.map { Swift.max(0, Swift.min($0, 100_000)) }
            f.excludeExts = excludeExts ?? []
            return f
        }
    }

    struct Hit: Codable, Sendable {
        var path: String
        var score: Float
        var snippet: String
        var kind: String
        var chunk: Int
        var modified: Double
        var w: Int
        var h: Int
        var dur: Double
        var size: Int
        var loc: String
        var chunks: Int
        /// What the answering Mac multiplied the score by (a media hit of a text query, on the text
        /// scale) and the scale its kind scores on there, so this Mac's relevance floor and fold read
        /// the hit as the answering Mac does. Absent from a Mac before 0.17.2 (and for an unlifted
        /// hit): then 1, and the kind's default scale. Optional, so either side ignores what the other
        /// does not send.
        var lift: Double?
        var scale: Double?

        /// Snippets are capped: a row shows a line of one, and a page of 120 long passages would
        /// otherwise be most of the reply.
        static let snippetCap = 600

        init(_ s: SearchHit) {
            path = s.path; score = s.score; snippet = String(s.snippet.prefix(Self.snippetCap)); kind = s.kind
            chunk = s.chunkIndex; modified = s.modified; w = s.width; h = s.height; dur = s.duration
            size = s.size; loc = s.locator; chunks = s.chunkCount
            lift = s.lift == 1 ? nil : s.lift; scale = s.modelScale
        }

        /// The hit as this Mac shows it: the path becomes the peer's key. ITS NUMBERS ARE ANOTHER MAC'S WORD: a
        /// length in seconds becomes an Int where a row shows it, and one no file has is none.
        func hit(peer: String) -> SearchHit {
            let length = dur.isFinite && dur > 0 && dur < ChunkPreview.longest ? dur : 0
            var out = SearchHit.make(path: RemotePath.make(peer: peer, path: path), score: score.isFinite ? score : 0, snippet: snippet, kind: kind,
                                     chunkIndex: Swift.max(0, chunk), modified: modified.isFinite ? modified : 0, width: Swift.max(0, w), height: Swift.max(0, h),
                                     duration: length, size: Swift.max(0, size), locator: loc, chunkCount: Swift.max(0, chunks))
            out.lift = lift ?? 1
            out.modelScale = scale
            return out
        }
    }

    struct SearchRequest: Codable, Sendable, Hashable {
        /// Text, embedded by the answering Mac's own model; or a vector, sent only to a Mac in the
        /// same vector space (a file query, Find Similar); or both, a text query with the vector the
        /// asking Mac already holds for it, sent to a Mac whose `Space.fusesText` says it uses the
        /// two together, which then embeds nothing.
        var query: String?
        var vector: [Float]?
        var filter: Filter
        var topK: Int
        /// The picture searched with, as the message's blob, by its SHA-256: the answering Mac embeds it
        /// with its own model. Sent to a Mac whose `Space.pictures` says it does, with this Mac's vector
        /// beside it when that would do for a Mac whose own pictures are off.
        var picture: String?
        /// Find Similar: a file is what it is compared with, not a question about files.
        var similar: Bool?
        /// For 0.22.0 alone, which refuses a vector sent without words unless this is its own model
        /// generation: so it is that Mac's (`LinkController.mediaClaim`).
        var media: String?
        /// Paths (on the answering Mac) never to return: the file a Find Similar started from.
        var exclude: [String]?
        /// From the window, which may show the answering Mac's clipboard history when that Mac allows it. An
        /// agent's search never says so, and neither does an Omni from before the question.
        var clipboard: Bool?
        /// Neither a query nor a vector, and a time range in the filter: a listing (`SearchReply.listed`).
        var isListing: Bool { (query ?? "").isEmpty && vector == nil && (filter.since != nil || filter.until != nil) }
    }

    struct SearchReply: Codable, Sendable {
        var hits: [Hit]
        var ms: Double
        /// For the hits that are screenshots the answering Mac's Omni took, by path there: when, what
        /// was in front, and the stretch of work around it (ScreenHints), read from that Mac's screen
        /// history. Optional both ways: a Mac before screenshots sends none and ignores these.
        var shots: [String: ScreenHints.Moment]?
        /// The request had no query and no vector, and this is its listing: the files last modified
        /// in the filter's time range, newest first. A Mac from before listings answers such a
        /// request with no hits and without this, which is how the asking Mac tells "nothing changed
        /// then" from "cannot say".
        var listed: Bool?
    }

    /// The answering Mac's vector space: the probe its index was stamped with (AppModel's
    /// `space_probe`), so the asking Mac can tell whether scores are comparable.
    struct Space: Codable, Sendable {
        var dim: Int
        var probe: [Float]?
        var model: String
        var files: Int
        /// This Mac's search takes a request's vector AND its text (the lexical and name fusion still
        /// read the text). Absent from older Macs, which would drop the text beside a vector.
        var fusesText: Bool?
        /// The answering Mac's service generation at this reply (LinkService). A later ping that
        /// reports another one means this reply is out of date. Absent from older Macs.
        var generation: Int?
        /// The model generation its pictures and sounds are embedded in (ModelGeneration), and that it
        /// embeds a picture sent to it (`SearchRequest.picture`). v5.1 kept v5's text vectors, so the
        /// probe reads the two as one space. Absent before 0.22.1.
        var pictures: String?
        /// 0.22.0's word for the generation, which it compares with its own before it sends a picture's
        /// vector: answered as the asking Mac's own, once known (`LinkResponder.noteMedia`), since the
        /// vector serves. Read only from a Mac that says no `pictures`; absent from one before that, v5.
        var media: String?
    }

    struct PathRequest: Codable, Sendable {
        var path: String
        var px: Int?
        var offset: Int64?
        var length: Int?
        var query: String?
        var vector: [Float]?
        /// As SearchRequest.media.
        var media: String?
        /// As SearchRequest.clipboard.
        var clipboard: Bool?
    }

    /// One day of the answering Mac's screen history, for the timeline (ShotListing).
    struct ShotsRequest: Codable, Sendable {
        /// The asking Mac's time zone: its days are the ones listed.
        var zone: String
        var day: Double?
        var display: UInt32?
        /// Open at this shot, by its path in the answering Mac's index: its day, its display.
        var path: String?
    }

    /// In columns, each name once: a day is thousands of shots of a few windows.
    struct ShotsReply: Codable, Sendable {
        var days: [Double]
        var day: Double?
        var displays: [UInt32]
        var display: UInt32?
        /// When the shot asked for by its path was taken.
        var at: Double?
        var names: [String] = []
        var times: [Double] = []
        var apps: [Int] = []
        var titles: [Int] = []
        var segments: [Int] = []
        var index: [Int] = []
        /// Which of the shots are in the index, by place.
        var indexed: [Int] = []

        init(_ l: ShotListing, at: Double?) {
            days = l.days.map(\.timeIntervalSince1970); day = l.day?.timeIntervalSince1970
            displays = l.displays; display = l.display; self.at = at
            var known: [String: Int] = [:]
            func name(_ s: String) -> Int {
                if let i = known[s] { return i }
                known[s] = names.count
                names.append(s)
                return names.count - 1
            }
            for (i, s) in l.shots.enumerated() {
                times.append(s.time); apps.append(name(s.app)); titles.append(name(s.title))
                segments.append(name(s.segment)); index.append(s.index)
                if s.indexed { indexed.append(i) }
            }
        }

        /// nil when the columns do not make a listing: it came from another Mac.
        var listing: ShotListing? {
            let n = times.count
            guard [apps, titles, segments, index].allSatisfy({ $0.count == n }), n == 0 || display != nil,
                  [apps, titles, segments].allSatisfy({ $0.allSatisfy(names.indices.contains) }),
                  // In the order of time, as the track and the day's span take a listing to be.
                  times.allSatisfy(\.isFinite), zip(times, times.dropFirst()).allSatisfy({ $0 <= $1 }) else { return nil }
            let marked = Set(indexed)
            return ShotListing(days: days.map(Date.init(timeIntervalSince1970:)), day: day.map(Date.init(timeIntervalSince1970:)),
                               displays: displays, display: display, shots: (0 ..< n).map { i in
                ScreenHistory.Shot(time: times[i], display: display ?? 0, indexed: marked.contains(i), app: names[apps[i]],
                                   title: names[titles[i]], segment: names[segments[i]], index: index[i])
            })
        }
    }

    /// One shot's picture, as listed.
    struct ShotRequest: Codable, Sendable {
        var time: Double
        var display: UInt32
        var segment: String
        var index: Int
    }

    struct FileInfo: Codable, Sendable {
        var size: Int64
        var modified: Double
        var name: String
    }

    struct Source: Codable, Sendable, Hashable, Identifiable {
        var key: String
        var name: String
        var kind: String     // "folder" | "photos" | "clipboard" | "screenshots"
        var files: Int
        var id: String { key }
    }

    struct Sources: Codable, Sendable { var sources: [Source] }

    /// `own`: Omni's own places too, the clipboard history (where allowed) and the screenshots. An Omni that
    /// does not ask would draw them as folders it cannot open.
    struct SourcesRequest: Codable, Sendable { var own: Bool? }

    struct Child: Codable, Sendable, Hashable {
        var path: String
        var folder: Bool
        var kind: String
        var modified: Double
        var size: Int
        var files: Int
    }

    struct Listing: Codable, Sendable { var children: [Child] }

    struct Passage: Codable, Sendable {
        var chunk: Int
        var score: Float
        var snippet: String
        var loc: String
    }

    struct Passages: Codable, Sendable { var passages: [Passage] }

    struct Similar: Codable, Sendable {
        var hits: [Hit]
        var vector: [Float]?
    }
}

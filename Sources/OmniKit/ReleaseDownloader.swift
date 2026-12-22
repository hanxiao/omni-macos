import CryptoKit
import Foundation

/// Fetches a model's files into its folder: the transport under the embedding, OCR and decision
/// models' downloads (`ModelDownloader`, `OCRModelDownloader`, `DecisionModelDownloader`).
///
/// A DOWNLOAD GOES ON WHERE IT STOPPED, whatever stopped it. The bytes are written as they arrive
/// to `<file>.partial` beside where the file goes, and every request asks for what is not there yet
/// (Range, with If-Range so an asset published again since starts over): a dropped connection goes on
/// by itself, and Cancel, a quit or a crash cost nothing when it is asked for again. A download task
/// kept its bytes in a file of URLSession's, and only its own process, told of the error, could ask for
/// the rest: Cancel at 1.8 of 1.9 GB was 1.8 GB.
public class ReleaseDownloader: NSObject, URLSessionDataDelegate, @unchecked Sendable {

    /// The WHOLE download, not the file in flight: how the weights are packaged is not the reader's
    /// business. `total` is 0 until the manifest is read.
    public struct Progress: Sendable {
        public let received: Int64
        public let total: Int64
        /// No network: it goes on when there is one.
        public var waiting = false
    }

    private var session: URLSession!
    private let lock = NSLock()
    private var cancelled = false
    private var currentTask: URLSessionTask?
    private var transfer: Transfer?
    private var onProgress: (@Sendable (Progress) -> Void)?
    /// Bytes of the files already in place, what the whole download weighs, and when it was last told.
    private var completedBytes: Int64 = 0
    private var total: Int64 = 0
    private var toldAt = 0.0
    var isCancelled: Bool { lock.withLock { cancelled } }

    /// `configuration`: a test's protocol stub.
    init(configuration config: URLSessionConfiguration) {
        super.init()
        config.urlCache = nil
        config.httpAdditionalHeaders = ["Accept-Encoding": "identity"]   // a range is of the file's own bytes
        session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }

    public convenience override init() {
        let config = URLSessionConfiguration.default
        config.waitsForConnectivity = true
        self.init(configuration: config)
    }

    public func cancel() {
        let task = lock.withLock { cancelled = true; return currentTask }
        task?.cancel()
    }

    /// Done with: a session keeps its delegate, this, until it is told so.
    public func close() { session.finishTasksAndInvalidate() }

    // MARK: What a model's downloader calls

    /// A download of `total` bytes from here on (0: not known yet), of which `missing` are still to
    /// come: refused when the disk cannot hold them.
    func expect(_ total: Int64, missing: Int64 = 0, at destination: URL, onProgress: @escaping @Sendable (Progress) -> Void) throws {
        lock.withLock { completedBytes = 0; self.total = total; toldAt = 0; self.onProgress = onProgress }
        guard missing > 0, let free = try? destination.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage, free < missing + 1_000_000_000 else { return }
        throw OmniError.model(String(format: "needs %.0f GB free on this disk", Double(missing) / 1e9 + 1))
    }

    /// The bytes of `file` that are in `destination`: whole, or as far as an earlier attempt got.
    static func bytesThere(_ file: String, in destination: URL) -> Int64 {
        size(destination.appendingPathComponent(file)) ?? size(partial(destination.appendingPathComponent(file))) ?? 0
    }

    static func size(_ url: URL) -> Int64? {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value
    }

    private static func partial(_ target: URL) -> URL { target.appendingPathExtension("partial") }

    /// One file into `destination`, unless `complete` says the one there will do. `parts`: the assets it
    /// is made of, in order, all but the last `partBytes` long (a release asset is at most 2 GiB).
    /// `bytes`: its size, where the manifest says. `check` sees the whole file before it takes its
    /// place, and throws to refuse it.
    func fetch(_ file: String, from parts: [URL?], partBytes: Int64 = .max, bytes: Int64? = nil, into destination: URL,
               attempts: Int = attemptsAllowed, complete: (Int64) -> Bool, check: (URL) throws -> Void = { _ in }) async throws {
        let target = destination.appendingPathComponent(file), partial = Self.partial(target)
        let fm = FileManager.default
        if let size = Self.size(target), complete(size) {
            lock.withLock { completedBytes += size }
            tell(always: true)
            return
        }
        let urls = parts.compactMap { $0 }
        guard !urls.isEmpty, urls.count == parts.count else { throw OmniError.model("bad address for \(file)") }
        if !fm.fileExists(atPath: partial.path) { fm.createFile(atPath: partial.path, contents: nil) }
        do {
            let out = try FileHandle(forUpdating: partial)
            defer { try? out.close() }
            try await fill(out, from: urls, partBytes: partBytes, bytes: bytes, attempts: attempts)
            try out.synchronize()
        } catch {
            if Self.size(partial) == 0 { try? fm.removeItem(at: partial) }
            throw error
        }
        do { try check(partial) } catch { try? fm.removeItem(at: partial); throw error }
        try? fm.removeItem(at: target)
        try fm.moveItem(at: partial, to: target)
        removexattr(target.path, Self.originName, 0)
        lock.withLock { completedBytes += Self.size(target) ?? 0; transfer = nil }
        tell(always: true)
    }

    /// Tries in a row, none of them bringing a byte, before a download is given up.
    static let attemptsAllowed = 6

    private func fill(_ out: FileHandle, from parts: [URL], partBytes: Int64, bytes: Int64?, attempts: Int) async throws {
        var have = Int64(try out.seekToEnd())
        // What is there must be these parts' bytes: of the part it stops in, or of the one before when it
        // stops between two.
        if have > 0 {
            let k = Int(have / partBytes), within = have % partBytes
            let last = within > 0 ? k : k - 1
            if last >= parts.count || Self.origin(of: out)?.url != parts[last].absoluteString {
                try out.truncate(atOffset: 0)
                have = 0
            }
        }
        var tries = 0
        while true {
            if have == bytes { return }
            let k = Int(have / partBytes)
            if k >= parts.count { return }
            let before = have
            do {
                try await run(Transfer(out: out, url: parts[k], base: Int64(k) * partBytes, from: have))
                have = Int64(try out.seekToEnd())
                // A part done and another to go; the last one done is the file.
                if k == parts.count - 1 { return }
                guard have == Int64(k + 1) * partBytes else { throw OmniError.model("part \(k + 1) is not \(partBytes) bytes") }
                tries = 0
            } catch {
                have = Int64(try out.seekToEnd())
                tries = have > before ? 1 : tries + 1
                guard !isCancelled, Self.isPassing(error), tries < attempts else { throw error }
                try await Task.sleep(for: .seconds(tries))
            }
        }
    }

    /// What another try may get past: a connection lost, or a server with too much to do.
    private static func isPassing(_ error: Error) -> Bool {
        if let e = error as? HTTPStatus { return e.code >= 500 || e.code == 429 || e.code == 408 }
        guard let e = error as? URLError else { return false }
        return e.code != .cancelled
    }

    struct HTTPStatus: LocalizedError { let code: Int; var errorDescription: String? { "HTTP \(code)" } }

    static func sha256(_ url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hash = SHA256()
        while let part = try handle.read(upToCount: 8 << 20), !part.isEmpty { hash.update(data: part) }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    // MARK: Where a partial file's bytes came from

    /// On the file itself, so it cannot outlive or be parted from the bytes it describes.
    private static let originName = "io.hanxiao.omni.origin"

    private static func origin(of file: FileHandle) -> (url: String, tag: String)? {
        var buffer = [UInt8](repeating: 0, count: 4096)
        let n = fgetxattr(file.fileDescriptor, originName, &buffer, buffer.count, 0, 0)
        guard n > 0 else { return nil }
        let lines = String(decoding: buffer[0 ..< n], as: UTF8.self).components(separatedBy: "\n")
        return lines.count == 2 ? (lines[0], lines[1]) : nil
    }
    private static func origin(of file: FileHandle, set url: URL, tag: String) {
        let bytes = Array("\(url.absoluteString)\n\(tag)".utf8)
        fsetxattr(file.fileDescriptor, originName, bytes, bytes.count, 0, 0)
    }

    // MARK: One request

    /// One asset's bytes from `from` on, written where they go. Its state is the delegate queue's.
    private final class Transfer: @unchecked Sendable {
        let out: FileHandle, url: URL
        /// Where the asset begins in the file, and where the file has been written to.
        let base: Int64
        var at: Int64
        var failure: Error?
        var done: CheckedContinuation<Void, Error>?
        init(out: FileHandle, url: URL, base: Int64, from: Int64) { self.out = out; self.url = url; self.base = base; at = from }
    }

    private func run(_ t: Transfer) async throws {
        var request = URLRequest(url: t.url)
        if t.at > t.base {
            if let from = Self.origin(of: t.out), from.url == t.url.absoluteString, !from.tag.isEmpty {
                request.setValue("bytes=\(t.at - t.base)-", forHTTPHeaderField: "Range")
                request.setValue(from.tag, forHTTPHeaderField: "If-Range")
            }   // else the answer is the whole asset, and it is written from its start
        }
        try await withCheckedThrowingContinuation { done in
            t.done = done
            let task = session.dataTask(with: request)
            // A cancel that landed before the task existed: it knows from the moment it does.
            let stop = lock.withLock { transfer = t; currentTask = task; return cancelled }
            if stop { task.cancel() }
            task.resume()
        }
    }

    private func current(_ task: URLSessionTask) -> Transfer? { lock.withLock { task === currentTask ? transfer : nil } }

    private func tell(always: Bool = false, waiting: Bool = false) {
        let now = CFAbsoluteTimeGetCurrent()
        // Ten times a second is as often as a bar can be read.
        let (say, p) = lock.withLock { () -> ((@Sendable (Progress) -> Void)?, Progress) in
            guard always || now - toldAt >= 0.1 else { return (nil, Progress(received: 0, total: 0)) }
            toldAt = now
            return (onProgress, Progress(received: completedBytes + (transfer?.at ?? 0), total: total, waiting: waiting))
        }
        say?(p)
    }

    // MARK: URLSessionDataDelegate

    public func urlSession(_ session: URLSession, taskIsWaitingForConnectivity task: URLSessionTask) {
        tell(always: true, waiting: true)
    }

    public func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                           completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let t = current(dataTask) else { return completionHandler(.cancel) }
        do {
            guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
            let range = http.value(forHTTPHeaderField: "Content-Range") ?? ""
            switch http.statusCode {
            case 206 where range.hasPrefix("bytes \(t.at - t.base)-"): break
            // From its start: nothing was here, it changed since, or the server does not do ranges.
            case 200: lock.withLock { t.at = t.base }
            case 416 where range.hasSuffix("/\(t.at - t.base)"):   // nothing is left of it: it was all here
                completionHandler(.cancel)
                return
            case 416:   // more here than there is: start over
                try t.out.truncate(atOffset: UInt64(t.base))
                throw URLError(.badServerResponse)
            default: throw HTTPStatus(code: http.statusCode)
            }
            try t.out.truncate(atOffset: UInt64(t.at))
            try t.out.seek(toOffset: UInt64(t.at))
            // A weak tag does not name the bytes, and If-Range refuses it.
            let tag = http.value(forHTTPHeaderField: "ETag").flatMap { $0.hasPrefix("W/") ? nil : $0 }
                ?? http.value(forHTTPHeaderField: "Last-Modified") ?? ""
            Self.origin(of: t.out, set: t.url, tag: tag)
            completionHandler(.allow)
        } catch {
            t.failure = error
            completionHandler(.cancel)
        }
    }

    public func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let t = current(dataTask), t.failure == nil else { return }
        do {
            try t.out.write(contentsOf: data)
            lock.withLock { t.at += Int64(data.count) }
            tell()
        } catch {   // a full disk
            t.failure = error
            dataTask.cancel()
        }
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let t = current(task) else { return }
        let done = t.done
        t.done = nil
        // Cancelled with nothing said and nobody asking: the whole of it was here already (416).
        if let failure = t.failure { done?.resume(throwing: failure) }
        else if let error, isCancelled || (error as? URLError)?.code != .cancelled { done?.resume(throwing: error) }
        else { done?.resume() }
    }
}

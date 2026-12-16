import Foundation

/// Fetches a model's files from a GitHub release into Application Support: the transport under
/// `OCRModelDownloader` and `DecisionModelDownloader` (URLSession download tasks, lock-guarded
/// continuation, progress over the whole download).
///
/// Files already there are skipped, so a download started again goes on at the first shard it lacks;
/// a connection that drops goes on within the shard, by itself.
public class ReleaseDownloader: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {

    public struct Progress: Sendable {
        public let file: String
        public let fileIndex: Int
        public let fileCount: Int
        public let received: Int64
        public let total: Int64          // -1 when the server does not say
        /// The WHOLE download, not the file in flight. Reporting per-file progress meant a bar
        /// that emptied and refilled once per shard, which only made sense next to a "part k of n"
        /// counter - a number about how the weights happen to be packaged, which is not the
        /// reader's business.
        public let documentReceived: Int64
        public let documentTotal: Int64  // 0 until the manifest lands
    }

    private var session: URLSession!
    private let lock = NSLock()
    private var perFile: (@Sendable (Int64, Int64) -> Void)?
    /// Bytes of files already on disk, and what the manifest says the whole download weighs.
    private var completedBytes: Int64 = 0
    private var documentTotal: Int64 = 0
    private var continuation: CheckedContinuation<URL, Error>?
    private var currentTask: URLSessionDownloadTask?
    private var cancelled = false
    /// Bytes the transfer in flight has reached.
    private var reached: Int64 = 0
    var isCancelled: Bool { lock.withLock { cancelled } }

    /// `configuration`: a test's protocol stub.
    init(configuration config: URLSessionConfiguration) {
        super.init()
        session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }

    public convenience override init() {
        let config = URLSessionConfiguration.default
        config.waitsForConnectivity = true
        self.init(configuration: config)
    }

    /// Start counting a download of `total` bytes (0: not known yet).
    func expect(_ total: Int64) { lock.withLock { completedBytes = 0; documentTotal = total } }

    /// One file into `destination`, unless `complete` says the one there will do. `check` sees the
    /// fetched file before it takes its place, and throws to refuse it.
    func fetch(_ file: String, from url: URL?, into destination: URL, index: Int, count: Int,
               complete: (Int64) -> Bool, check: (URL) throws -> Void = { _ in },
               onProgress: @escaping @Sendable (Progress) -> Void) async throws {
        let target = destination.appendingPathComponent(file)
        let fm = FileManager.default
        if let size = try? fm.attributesOfItem(atPath: target.path)[.size] as? Int64, complete(size) {
            let done = lock.withLock { completedBytes += size; return completedBytes }
            let whole = lock.withLock { documentTotal }
            onProgress(Progress(file: file, fileIndex: index, fileCount: count,
                                received: size, total: size,
                                documentReceived: done, documentTotal: whole))
            return
        }
        guard let url else { throw OmniError.model("bad asset URL for \(file)") }
        let base = lock.withLock { completedBytes }
        let whole = lock.withLock { documentTotal }
        lock.withLock {
            perFile = { received, total in
                onProgress(Progress(file: file, fileIndex: index, fileCount: count,
                                    received: received, total: total,
                                    documentReceived: base + received, documentTotal: whole))
            }
        }
        let staged = try await downloadOne(url)
        do { try check(staged) } catch { try? fm.removeItem(at: staged); throw error }
        try? fm.removeItem(at: target)
        try fm.moveItem(at: staged, to: target)
        if let size = try? fm.attributesOfItem(atPath: target.path)[.size] as? Int64 {
            lock.withLock { completedBytes += size }
        }
    }

    /// Drops in a row, none of them bringing a byte, before a download is given up.
    static let dropsAllowed = 5

    /// A dropped connection goes on where it stopped (a shard is up to 1.9 GB): URLSession says what it
    /// has and asks the server for the rest.
    func downloadOne(_ url: URL) async throws -> URL {
        lock.withLock { reached = 0 }
        var partial: Data?, before: Int64 = 0, drops = 0
        while true {
            do { return try await transfer(url, after: partial) } catch {
                let now = lock.withLock { reached }
                drops = now > before ? 1 : drops + 1
                guard !isCancelled, drops <= Self.dropsAllowed, let kept = (error as? URLError)?.downloadTaskResumeData else { throw error }
                partial = kept; before = now
                try await Task.sleep(for: .seconds(drops))
            }
        }
    }

    private func transfer(_ url: URL, after partial: Data?) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            lock.withLock { self.continuation = continuation }
            let task = partial.map { session.downloadTask(withResumeData: $0) } ?? session.downloadTask(with: url)
            // A cancel that landed after the loop's check cancelled the finished task, and the next
            // shard ran to its end. The task knows from the moment it exists.
            let cancelled = lock.withLock { currentTask = task; return self.cancelled }
            if cancelled { task.cancel() }
            task.resume()
        }
    }

    public func cancel() {
        let task = lock.withLock { cancelled = true; return currentTask }
        task?.cancel()
    }

    private func takeContinuation() -> CheckedContinuation<URL, Error>? {
        lock.withLock { let c = continuation; continuation = nil; return c }
    }

    // MARK: URLSessionDownloadDelegate

    public func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                           didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                           totalBytesExpectedToWrite: Int64) {
        let handler = lock.withLock { reached = totalBytesWritten; return perFile }
        handler?(totalBytesWritten, totalBytesExpectedToWrite)
    }

    public func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                           didFinishDownloadingTo location: URL) {
        let staged = FileManager.default.temporaryDirectory
            .appendingPathComponent("omni-model-dl-\(UUID().uuidString)")
        let continuation = takeContinuation()
        do {
            try FileManager.default.moveItem(at: location, to: staged)
            // A release asset that 404s comes back as an HTML page with a 200 on some paths;
            // treat anything but a 200 (a 206 for the rest of a file) as a failure rather than
            // writing the page to disk as if it were a shard.
            if let http = downloadTask.response as? HTTPURLResponse, ![200, 206].contains(http.statusCode) {
                try? FileManager.default.removeItem(at: staged)
                throw OmniError.model("HTTP \(http.statusCode)")
            }
            continuation?.resume(returning: staged)
        } catch {
            continuation?.resume(throwing: error)
        }
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error { takeContinuation()?.resume(throwing: error) }
    }
}

/// An OCR weight variant. The file LIST is not known up front: `omni-ocr.json` is fetched first and
/// names the shards, so a build that is re-sharded later does not need an app update.
public final class OCRModelDownloader: ReleaseDownloader, @unchecked Sendable {
    public func download(variant: OCRModelCatalog.Variant, to destination: URL,
                         onProgress: @escaping @Sendable (Progress) -> Void) async throws {
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        func get(_ file: String, _ index: Int, _ count: Int) async throws {
            try await fetch(file, from: OCRModelCatalog.assetURL(variant: variant, file: file), into: destination,
                            index: index, count: count, complete: { $0 > 0 }, onProgress: onProgress)
        }
        expect(0)
        // The manifest first - it is what names everything else, and what says how big the whole
        // download is.
        try await get(OCRModelCatalog.manifestFile, 0, 1)
        let manifest = try OCRModelCatalog.readManifest(at: destination)
        expect(manifest.bytes)

        for (index, file) in manifest.files.enumerated() where file != OCRModelCatalog.manifestFile {
            if isCancelled { throw URLError(.cancelled) }
            try await get(file, index, manifest.files.count)
        }
    }

    /// Remove an installed variant. Deleting 4 GB is the user's call, so this is only ever
    /// reached from an explicit action.
    public static func remove(_ variant: OCRModelCatalog.Variant) throws {
        guard let dir = OCRModelCatalog.installDir(for: variant) else { return }
        if FileManager.default.fileExists(atPath: dir.path) {
            try FileManager.default.removeItem(at: dir)
        }
    }
}

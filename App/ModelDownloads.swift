import SwiftUI
import OmniKit

/// One model's download as the window shows it, the embedding, OCR and decision models' alike.
@MainActor @Observable
final class ModelDownload {
    private(set) var running = false
    private(set) var fraction = 0.0
    /// "0.42 / 1.90 GB", or what it is waiting for.
    private(set) var amount = ""
    /// Smoothed over the bytes reported: a rate per report swings between 0 and the link's.
    private(set) var speed = ""
    private(set) var failure = ""
    /// Bytes an earlier attempt left (Cancel, a quit): the next one goes on from them.
    private(set) var begun: Int64 = 0
    @ObservationIgnored private var downloader: ReleaseDownloader?
    @ObservationIgnored private var mark: (at: Date, bytes: Int64)?
    @ObservationIgnored private var rate = 0.0

    /// `leftover`: what this model has on disk short of whole (its downloader's `begun`), read again
    /// when the download ends. `finished`: only when it is all there.
    func start<D: ReleaseDownloader>(_ d: D, leftover: @escaping @Sendable () -> Int64,
                                     _ fetch: @escaping (D, @escaping @Sendable (ReleaseDownloader.Progress) -> Void) async throws -> Void,
                                     finished: @escaping () -> Void) {
        guard !running else { return }
        running = true
        fraction = 0; amount = "Preparing\u{2026}"; speed = ""; failure = ""
        mark = nil; rate = 0
        downloader = d
        Task {
            var failed = "", whole = false
            do {
                try await fetch(d) { p in Task { @MainActor in self.note(p) } }
                whole = true
            } catch {
                if (error as? URLError)?.code != .cancelled { failed = "Download failed: \(error.localizedDescription)" }
            }
            d.close()
            let left = await Task.detached { leftover() }.value
            running = false
            amount = ""; speed = ""; failure = failed; begun = left
            downloader = nil
            if whole { finished() }
        }
    }

    func cancel() { downloader?.cancel() }

    /// Ask the disk what an earlier run left. Not while running, which leaves more by the second.
    func refresh(leftover: @escaping @Sendable () -> Int64) {
        Task {
            let left = await Task.detached { leftover() }.value
            if !running, begun != left { begun = left }
        }
    }

    private func note(_ p: ReleaseDownloader.Progress) {
        guard running, p.total > 0 else { return }
        guard !p.waiting else { amount = "Waiting for the network"; speed = ""; mark = nil; return }
        fraction = min(1, Double(p.received) / Double(p.total))
        amount = String(format: "%.2f / %.2f GB", Double(p.received) / 1e9, Double(p.total) / 1e9)
        let now = Date()
        guard let m = mark, p.received >= m.bytes else { mark = (now, p.received); return }
        let elapsed = now.timeIntervalSince(m.at)
        guard elapsed >= 0.5 else { return }
        let r = Double(p.received - m.bytes) / elapsed
        rate = rate == 0 ? r : rate * 0.6 + r * 0.4
        speed = String(format: "%.1f MB/s", rate / 1e6)
        mark = (now, p.received)
    }

    /// A perf script's: the row in a state it is hard to be in on purpose.
    func pose(running: Bool = false, failure: String = "") {
        self.running = running; self.failure = failure
        if running { fraction = 0.4; amount = "1.81 / 4.53 GB"; speed = "31.3 MB/s" }
    }
}

/// A download under way: which, how far, how fast, and a way out.
struct ModelDownloadProgress: View {
    let title: String
    let download: ModelDownload

    var body: some View {
        VStack(spacing: 6) {
            HStack(spacing: 10) {
                Text(title)
                Spacer(minLength: 8)
                Group {
                    Text(download.amount)
                    if !download.speed.isEmpty { Text(download.speed) }
                }
                .monospacedDigit().foregroundStyle(.secondary)
            }
            HStack(spacing: 8) {
                ProgressView(value: download.fraction).accessibilityLabel(title)
                Button { download.cancel() } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                    .help("Cancel").accessibilityLabel("Cancel")
            }
        }
    }
}

/// A model that is not here yet, in the middle of a window: the button that downloads it, and its
/// progress in the button's place, at the same width.
struct ModelDownloadButton: View {
    static let width: CGFloat = 300
    let title: String
    let detail: String
    let bytes: Int64
    let download: ModelDownload
    var installed = false
    var prominent = false
    /// Return presses it: the first run's one decision, and nowhere else.
    var isDefault = false
    let action: () -> Void

    var body: some View {
        if download.running {
            ModelDownloadProgress(title: title, download: download).font(.callout).padding(.vertical, 4)
        } else {
            VStack(spacing: 4) {
                if prominent {
                    Button(action: action) { label }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(isDefault ? .defaultAction : nil)
                } else {
                    Button(action: action) { label }.buttonStyle(.bordered).disabled(installed)
                }
                if !download.failure.isEmpty {
                    Text(download.failure).font(.callout).foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .controlSize(.large)
            // NO FOCUS HALO. The window focuses the first button on open, and the ring drawn around it
            // made it read 6pt taller than its twin (47 against 41 measured, same button underneath).
            // The recommended one is the default button instead, so Return still starts it.
            .focusEffectDisabled()
        }
    }

    private var label: some View {
        HStack {
            Image(systemName: installed ? "checkmark.circle" : "arrow.down.circle")
            VStack(alignment: .leading, spacing: 1) {
                Text("Download " + title).fontWeight(.medium)
                // Smaller than the action it qualifies: a size and a tag are not the decision.
                Text(size).font(.caption).foregroundStyle(.secondary)
            }
        }
        .font(.callout)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var size: String {
        if installed { return "Downloaded" }
        let whole = String(format: "%.1f GB", Double(bytes) / 1e9)
        guard download.begun > 0 else { return detail.isEmpty ? whole : "\(detail), \(whole)" }
        return String(format: "%.1f of ", Double(download.begun) / 1e9) + whole + " downloaded"
    }
}

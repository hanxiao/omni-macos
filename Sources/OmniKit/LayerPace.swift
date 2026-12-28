import Foundation
import MLX

/// A caller's hand-over of the GPU, with a `drain` that waits for what is in flight
/// (OmniEngine.yieldToWaitingQuery).
public typealias GPUYieldPoint = (_ drain: () -> Void) -> Void

/// A FORWARD SUBMITTED A FEW LAYERS AT A TIME: one group running, the next waiting behind it, and a place
/// between two where a search gets the GPU.
///
/// Submitted whole, a batch was the least a search waited for, and it waited in MLX and not for the GPU:
/// a forward is more command buffers than MLX lets be in flight, so `asyncEval` blocks inside its
/// process-wide lock until most of it has run, and everything else of ours that submits work waits for
/// that lock. With text being indexed (v5.1 Small, M3 Ultra) one tiny MLX operation waited 79 ms at the
/// median and the same operation through Metal alone 0.4 (`omni-verify querylat`, `ungated` and `metal`).
/// The graph is the same one cut between layers, so the vectors are the same bits.
///
/// HOW MANY LAYERS IS A MATTER OF TIME. A submission costs the same on every Mac and a layer does not: one
/// at a time cost 9% of Nano's throughput here, groups of 20 ms 0-1% (`embbench`), and on a small GPU
/// one layer is that long. So a group is `quiet` milliseconds of work at the rate this Mac has been
/// seen to run, and short ones while somebody is searching (GPUInteractive.recent), when the wait is
/// what counts. Two wait behind the one running with nobody searching: with one, the GPU stood idle
/// now and then (1.5% of Small's throughput).
///
/// The decision model runs its steps this way (DecisionModel.run); this is the indexing side's.
struct LayerPace {
    /// Seconds of GPU work a group holds: with nobody searching, and around a search.
    static let quiet = 0.020, searching = 0.002
    /// PAPER LEVER (PaperLevers): off, a pass is submitted whole, as it was before this existed.
    /// Moved only by the benchmark, between arms, with no work in flight.
    nonisolated(unsafe) static var enabled = true

    private let every: Int
    private let depth: Int
    private let rows: Int
    private let kind: String
    private let yieldPoint: GPUYieldPoint
    private var n = 0
    private var submitted: [MLXArray] = []
    private var lastDone: UInt64?

    /// `rows`: the positions a layer works through (tokens with their padding, patches). `kind`: whose
    /// layers, since a rate is theirs.
    init(kind: String, rows: Int, yieldPoint: @escaping GPUYieldPoint) {
        self.kind = kind; self.rows = rows; self.yieldPoint = yieldPoint
        let layer = Self.rates.withLock { $0[kind] }.map { $0 * Double(rows) }
        let recent = GPUInteractive.recent && OmniEngine.adaptiveBatch   // the activity window, one switch for both users of it
        let group = recent ? Self.searching : Self.quiet
        // No rate yet: small enough that this forward gives one (two groups have to finish in it).
        every = !Self.enabled ? .max : layer.map { max(1, Int((group / max($0, 1e-6)).rounded())) } ?? 2
        depth = recent || layer == nil ? 2 : 3
    }

    /// After a layer that is not the last, with what the next one starts from.
    mutating func layer(_ h: MLXArray) {
        n += 1
        guard n % every == 0 else { return }
        asyncEval([h])
        submitted.append(h)
        if submitted.count >= depth {
            eval(submitted.removeFirst())
            // Two groups of one forward finishing one after the other: what a group takes when the GPU
            // has nothing else of ours to do.
            let now = DispatchTime.now().uptimeNanoseconds
            if let lastDone {
                let rate = Double(now &- lastDone) / 1e9 / Double(every * max(rows, 1))
                Self.rates.withLock { r in r[kind] = r[kind].map { $0 * 0.8 + rate * 0.2 } ?? rate }
            }
            lastDone = now
        }
        var handedOver = false
        yieldPoint { eval(h); handedOver = true }
        if handedOver { submitted = []; lastDone = nil }   // the time that passed was somebody else's
    }

    /// Seconds a layer takes per row, by whose layer it is, as this process has seen it.
    private static let rates = Locked([String: Double]())
    private final class Locked: @unchecked Sendable {
        private let lock = NSLock(); private var value: [String: Double]
        init(_ v: [String: Double]) { value = v }
        func withLock<T>(_ body: (inout [String: Double]) -> T) -> T { lock.withLock { body(&value) } }
    }
}

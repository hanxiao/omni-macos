import XCTest
@testable import OmniKit

/// Host-side rewrites that must not move a single bit of what they compute.
final class HostPathEquivalenceTests: XCTestCase {
    /// The mel projection over each filter's own span against the sum over every bin.
    func testMelProjectionOverSpansIsBitIdentical() {
        let bins = 201, mels = 128, frames = 300
        var rng = SystemRandomNumberGenerator()
        var power = (0 ..< bins * frames).map { _ in Float.random(in: 0 ..< 50, using: &rng) }
        // Silence and a loud bin, as real spectra have.
        for t in 0 ..< frames { power[7 * frames + t] = 0; power[150 * frames + t] *= 1e6 }
        let sparse = OmniAudioPreprocess.melProjection(power, frames: frames)
        let dense = OmniAudioPreprocess.melProjection(power, frames: frames, dense: true)
        XCTAssertEqual(sparse.feat.count, mels * frames)
        XCTAssertEqual(sparse.feat.map(\.bitPattern), dense.feat.map(\.bitPattern))
        XCTAssertEqual(sparse.rowMax.map(\.bitPattern), dense.rowMax.map(\.bitPattern))
        // A spectrum that is not finite takes every bin, so it is the dense result by construction.
        power[42 * frames + 3] = .nan
        let odd = OmniAudioPreprocess.melProjection(power, frames: frames)
        let oddDense = OmniAudioPreprocess.melProjection(power, frames: frames, dense: true)
        XCTAssertEqual(odd.feat.map(\.bitPattern), oddDense.feat.map(\.bitPattern))
    }

    /// Sorting on lengths counted once gives the order the comparator that counted gave, ties included.
    func testSortByLengthKeepsTheComparatorsOrder() {
        var rng = SystemRandomNumberGenerator()
        for _ in 0 ..< 50 {
            let texts = (0 ..< Int.random(in: 0 ... 80, using: &rng)).map { i in
                (String(repeating: "e\u{301}", count: Int.random(in: 0 ... 12, using: &rng)) + "\(i)")
            }
            var old = texts.enumerated().map { (id: $0.offset, text: $0.element) }
            var new = old
            old.sort { $0.text.count < $1.text.count }
            Indexer.sortByLength(&new) { $0.text }
            XCTAssertEqual(old.map(\.id), new.map(\.id))
        }
    }

    /// The hex the store's keys are written in.
    func testHexMatchesTheFormattedSpelling() {
        let bytes = (0 ..< 256).map { UInt8($0) }
        XCTAssertEqual(StoreSchema.hex(bytes), bytes.map { String(format: "%02x", $0) }.joined())
        XCTAssertEqual(StoreSchema.bytesToHex(Data(bytes)), StoreSchema.hex(bytes))
    }
}

import XCTest
@testable import OmniLink

/// Which Macs a picture, or another file, reaches and as what: every pair of an Omni that takes pictures
/// and one that does not, on the same model, another version of it, and another size.
final class FileQueryRouteTests: XCTestCase {
    private enum Model { case same, otherVersion, otherSize }

    private func route(_ m: Model, takesPictures: Bool, isPicture: Bool = true) -> FileQueryRoute {
        .to(sameModel: m == .same, sameText: m != .otherSize, takesPictures: takesPictures, isPicture: isPicture)
    }

    func testAPictureReachesEveryMacItCan() {
        // The same model gives the same vector: nothing is embedded twice.
        XCTAssertEqual(route(.same, takesPictures: true), .vector)
        XCTAssertEqual(route(.same, takesPictures: false), .vector)
        // Another model embeds the picture itself, where that Omni can.
        XCTAssertEqual(route(.otherVersion, takesPictures: true), .picture)
        XCTAssertEqual(route(.otherSize, takesPictures: true), .picture)
        // An older Omni takes a vector: v5's and v5.1's serve each other, Nano's is no use to Small.
        XCTAssertEqual(route(.otherVersion, takesPictures: false), .vector)
        XCTAssertEqual(route(.otherSize, takesPictures: false), .nothing)
    }

    func testAnyOtherFileGoesByItsVector() {
        for takes in [true, false] {
            XCTAssertEqual(route(.same, takesPictures: takes, isPicture: false), .vector)
            XCTAssertEqual(route(.otherVersion, takesPictures: takes, isPicture: false), .vector)
            XCTAssertEqual(route(.otherSize, takesPictures: takes, isPicture: false), .nothing)
        }
    }
}

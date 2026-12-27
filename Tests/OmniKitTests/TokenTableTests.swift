import MLX
import XCTest
@testable import OmniKit

/// The token table read out of the model's file gives the rows the tensor gave, to the bit.
final class TokenTableTests: XCTestCase {
    private func bits(_ a: MLXArray) -> [UInt16] { eval(a); return a.view(dtype: .uint16).asArray(UInt16.self) }

    func testRowsOutOfTheFileAreTheTensorsRows() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tokens-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("model.safetensors")
        // Another tensor before and after it in the file: the offset is the entry's, not the data's start.
        let table = MLXRandom.normal([300, 48]).asType(.bfloat16)
        eval(table)
        try save(arrays: ["a.first": MLXArray.ones([7]), TokenTable.key: table, "z.last": MLXArray.ones([5])], url: file)

        let mapped = try XCTUnwrap(ModelFile(file).flatMap(TokenTable.init), "the temporary folder is on this Mac's own disk")
        XCTAssertTrue(mapped.isMapped)
        XCTAssertEqual(mapped.rows, 300); XCTAssertEqual(mapped.width, 48)
        let held = TokenTable(table)
        XCTAssertFalse(held.isMapped)
        let ids: [Int32] = [0, 299, 5, 5, 128, 0]
        XCTAssertEqual(mapped.take(ids, shape: [2, 3]).shape, [2, 3, 48])
        XCTAssertEqual(bits(mapped.take(ids, shape: [2, 3])), bits(held.take(ids, shape: [2, 3])))
        // The file may go while the table is read: an upgrade removes the old model's folder.
        try FileManager.default.removeItem(at: file)
        XCTAssertEqual(bits(mapped.take([17], shape: [1])), bits(table[17]))
        // No such row: nothing, not whatever lies behind the table.
        XCTAssertEqual(Set(bits(mapped.take([300, -1], shape: [2]))), [0])
    }

    /// Stored any other way than the backbone computes in, the table is loaded as a tensor.
    func testAnotherTypeIsNotMapped() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("tokens-\(UUID().uuidString).safetensors")
        defer { try? FileManager.default.removeItem(at: file) }
        try save(arrays: [TokenTable.key: MLXArray.ones([4, 4])], url: file)
        XCTAssertNil(ModelFile(file).flatMap(TokenTable.init))
        XCTAssertNil(ModelFile(file.deletingLastPathComponent().appendingPathComponent("not-there.safetensors")))
    }
}

import XCTest
@testable import PenhasEvidence

final class UploadTests: XCTestCase {
    func testUploadRejectsActiveFilesAndIncludesFinalizedOriginal() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try EvidenceStore(root: root)
        let id = try store.begin(owner: "a", session: UUID().uuidString, sequence: 1, sampleRate: 8000)
        try store.append(id, pcm: Data([1, 0, 2, 0]))
        XCTAssertThrowsError(try UploadBody.prepare(store: store, id: id, owner: "a"))
        try store.finish(id)
        XCTAssertThrowsError(try UploadBody.prepare(store: store, id: id, owner: "b"))
        let body = try UploadBody.prepare(store: store, id: id, owner: "a")
        let bytes = try Data(contentsOf: body.file)
        XCTAssertNotNil(bytes.range(of: try store.read(id)))
        XCTAssertNotNil(bytes.range(of: Data("name=\"event_sequence\"\r\n\r\n1".utf8)))
        XCTAssertNotNil(bytes.range(of: Data("filename=\"audio.wav\"".utf8)))
    }
}

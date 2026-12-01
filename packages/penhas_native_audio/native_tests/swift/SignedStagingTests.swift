import XCTest
@testable import PenhasEvidence

final class SignedStagingTests: XCTestCase {
    func testLogoutAndLostCompletionReconcileOnlyUnownedStaging() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let active = UUID().uuidString.lowercased()
        let orphan = UUID().uuidString.lowercased()
        let scope = root.appendingPathComponent("signed/\(String(repeating: "a", count: 64))")
        for session in [active, orphan] {
            let directory = scope.appendingPathComponent(session)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            for name in ["signed-upload.body", "signed-records.json", "delivery-1.json", "sync-state.json", "private-key"] {
                try Data(name.utf8).write(to: directory.appendingPathComponent(name))
            }
        }
        let original = root.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: original, withIntermediateDirectories: true)
        try Data("retained-original".utf8).write(to: original.appendingPathComponent("audio.penc"))
        // Logout/cancellation is requested, but the transport still owns its file.
        try EvidenceStore(root: root).cleanupStaging(activeIDs: ["signed:\(active)"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: scope.appendingPathComponent("\(active)/signed-upload.body").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: scope.appendingPathComponent("\(orphan)/signed-upload.body").path))
        // Inject process death/lost completion: a new instance receives an empty
        // authoritative transport snapshot, without requiring account credentials.
        try EvidenceStore(root: root).cleanupStaging(activeIDs: [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: scope.appendingPathComponent("\(active)/signed-upload.body").path))
        for session in [active, orphan] {
            for name in ["signed-records.json", "delivery-1.json", "sync-state.json", "private-key"] {
                XCTAssertEqual(try Data(contentsOf: scope.appendingPathComponent("\(session)/\(name)")), Data(name.utf8))
            }
        }
        XCTAssertEqual(try Data(contentsOf: original.appendingPathComponent("audio.penc")), Data("retained-original".utf8))
    }
}

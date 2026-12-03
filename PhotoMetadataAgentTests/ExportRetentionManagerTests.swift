import Foundation
import XCTest
#if canImport(PhotoMetadataAgent)
@testable import PhotoMetadataAgent
#else
@testable import PhotoMetadataCore
#endif

final class EphemeralExportManagerTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("EphemeralExportManagerTests-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDownWithError() throws {
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    func testBeginSessionRemovesStaleDataAndCreatesUniqueProtectedWorkspace() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let stale = root.appendingPathComponent("stale-photo.jpg")
        try Data("private".utf8).write(to: stale)

        let manager = EphemeralExportManager(rootDirectory: root)
        try manager.beginSession()
        let first = try manager.currentSessionDirectory()

        XCTAssertFalse(FileManager.default.fileExists(atPath: stale.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: first.path))
        XCTAssertTrue(try first.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)

        manager.endSession()
        XCTAssertFalse(FileManager.default.fileExists(atPath: first.path))

        try manager.beginSession()
        let second = try manager.currentSessionDirectory()
        XCTAssertNotEqual(first, second)
    }

    func testConsumeDeletesOnlyManagedFiles() throws {
        let manager = EphemeralExportManager(rootDirectory: root)
        try manager.beginSession()
        let session = try manager.currentSessionDirectory()
        let managed = session.appendingPathComponent("photo.jsonl")
        try Data("private".utf8).write(to: managed)

        let outside = root.deletingLastPathComponent().appendingPathComponent("outside-\(UUID().uuidString)")
        try Data("keep".utf8).write(to: outside)
        defer { try? FileManager.default.removeItem(at: outside) }

        manager.consume(managed)
        manager.consume(outside)

        XCTAssertFalse(FileManager.default.fileExists(atPath: managed.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: outside.path))
        XCTAssertEqual(try manager.currentSessionDirectory(), session)
        XCTAssertTrue(FileManager.default.fileExists(atPath: session.path))
    }

    func testConsumingLastNestedExportPreservesSessionForLaterJobs() throws {
        let manager = EphemeralExportManager(rootDirectory: root)
        try manager.beginSession()
        let session = try manager.currentSessionDirectory()
        let job = session.appendingPathComponent("photo-images-job", isDirectory: true)
        let images = job.appendingPathComponent("images", isDirectory: true)
        try FileManager.default.createDirectory(at: images, withIntermediateDirectories: true)
        let file = images.appendingPathComponent("0001.jpg")
        try Data("private".utf8).write(to: file)

        manager.consume(file)

        XCTAssertFalse(FileManager.default.fileExists(atPath: job.path))
        XCTAssertEqual(try manager.currentSessionDirectory(), session)
        let laterExport = session.appendingPathComponent("photo-metadata-later.jsonl")
        XCTAssertTrue(FileManager.default.createFile(atPath: laterExport.path, contents: Data()))
    }

    func testEndSessionPurgesCrashLeftoversWithoutAnActiveSession() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let staleSession = root.appendingPathComponent("stale-session", isDirectory: true)
        try FileManager.default.createDirectory(at: staleSession, withIntermediateDirectories: true)
        try Data("private".utf8).write(to: staleSession.appendingPathComponent("photo.jpg"))

        EphemeralExportManager(rootDirectory: root).endSession()

        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
    }

    func testCurrentDirectoryFailsOutsideForegroundSession() {
        let manager = EphemeralExportManager(rootDirectory: root)
        XCTAssertThrowsError(try manager.currentSessionDirectory()) { error in
            XCTAssertEqual(error as? EphemeralExportError, .sessionNotActive)
        }
    }
}

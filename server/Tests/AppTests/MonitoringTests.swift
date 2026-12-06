import Foundation
import Hummingbird
import HummingbirdTesting
import XCTest

@testable import App

/// Step 7: structured logging, schema version label source and the
/// canonical database file name.
final class MonitoringTests: XCTestCase {
    func testCurrentSchemaVersionMatchesMigrations() {
        XCTAssertEqual(
            currentSchemaVersion,
            allMigrations.map(\.version).max()
        )
    }

    func testLogRedactionHidesTokenSegments() {
        XCTAssertEqual(
            LogRedaction.path("/d/secret-page-token/releases/1/artifacts/2"),
            "/d/***/releases/1/artifacts/2"
        )
        XCTAssertEqual(
            LogRedaction.path("/i/v1.1.payload.signature/manifest.plist"),
            "/i/***/manifest.plist"
        )
        XCTAssertEqual(
            LogRedaction.path("/activate/one-time-token"),
            "/activate/***"
        )
        XCTAssertEqual(
            LogRedaction.path("/password-reset/one-time-token"),
            "/password-reset/***"
        )
        XCTAssertEqual(
            LogRedaction.path("/api/distribution-pages/secret-page-token"),
            "/api/distribution-pages/***"
        )
        XCTAssertEqual(LogRedaction.path("/api/apps"), "/api/apps")
        XCTAssertEqual(LogRedaction.path("/healthz"), "/healthz")
    }

    func testLegacyDatabaseFileIsMovedToCanonicalName() throws {
        let dataDir = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("ota-box-legacy-db-\(UUID().uuidString)")
        let dbDir = (dataDir as NSString).appendingPathComponent("db")
        try FileManager.default.createDirectory(
            atPath: dbDir, withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(atPath: dataDir) }

        let config = AppConfig(
            host: "127.0.0.1", port: 0, dataDir: dataDir,
            masterKeyBase64: nil, masterKeyGeneration: 1,
            masterKeyPreviousBase64: nil, masterKeyPreviousGeneration: nil,
            publicBaseURL: "https://ota.example.com",
            timeZoneIdentifier: "Asia/Tokyo",
            smtpHost: nil, smtpPort: 587, smtpUsername: nil, smtpPassword: nil,
            smtpFrom: "ota-box@example.com", smtpSecurity: "none",
            uploadMaxFileBytes: 1, uploadMaxTotalBytes: 1, aapt2Path: nil
        )
        XCTAssertTrue(config.databasePath.hasSuffix("db/ota-box.sqlite3"))

        for suffix in ["", "-wal", "-shm"] {
            try Data("x".utf8).write(
                to: URL(fileURLWithPath: config.legacyDatabasePath + suffix)
            )
        }
        try config.prepareDatabasePath()
        for suffix in ["", "-wal", "-shm"] {
            XCTAssertTrue(
                FileManager.default.fileExists(atPath: config.databasePath + suffix),
                "missing moved file \(suffix)"
            )
            XCTAssertFalse(
                FileManager.default.fileExists(atPath: config.legacyDatabasePath + suffix)
            )
        }

        // When both exist the canonical file wins and nothing moves.
        try Data("legacy".utf8).write(
            to: URL(fileURLWithPath: config.legacyDatabasePath)
        )
        try config.prepareDatabasePath()
        XCTAssertEqual(
            try String(contentsOfFile: config.databasePath, encoding: .utf8), "x"
        )
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: config.legacyDatabasePath)
        )
    }

    func testRequestIDHeaderIsReturned() async throws {
        let env = try await makeAppTestEnv()
        let app = makeTestApp(env)
        try await app.test(.router) { client in
            try await client.execute(uri: "/healthz", method: .get) { response in
                XCTAssertEqual(response.status.code, 200)
                let requestID = response.headers[values: .init("X-Request-ID")!]
                XCTAssertEqual(requestID.count, 1)
                XCTAssertNotNil(UUID(uuidString: requestID[0]))
            }
        }
    }
}

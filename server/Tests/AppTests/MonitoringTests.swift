import Foundation
import Hummingbird
import HummingbirdTesting
import Logging
import NIOCore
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

    /// Captures formatted log lines from a JSONLogHandler sink.
    private final class LogCapture: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: [String] = []
        var lines: [String] {
            lock.lock()
            defer { lock.unlock() }
            return storage
        }
        private var headerStorage: String?
        var headerRequestID: String? {
            lock.lock()
            defer { lock.unlock() }
            return headerStorage
        }
        func setHeaderRequestID(_ value: String?) {
            lock.lock()
            defer { lock.unlock() }
            headerStorage = value
        }
        func append(_ line: String) {
            lock.lock()
            defer { lock.unlock() }
            storage.append(line)
        }
        func parsedLines() throws -> [[String: String]] {
            try lines.map { line in
                XCTAssertFalse(line.contains("\n"), "log output must be one line")
                let object = try JSONSerialization.jsonObject(with: Data(line.utf8))
                return try XCTUnwrap(object as? [String: String])
            }
        }
    }

    private func capturingLogger(_ capture: LogCapture) -> Logger {
        Logger(label: "ota-box-test") { label in
            var handler = JSONLogHandler(label: label) { capture.append($0) }
            handler.metadataProvider = .otaBoxRequestID
            return handler
        }
    }

    func testJSONLogHandlerOutputsOneJSONLine() throws {
        let capture = LogCapture()
        var logger = capturingLogger(capture)
        logger[metadataKey: "hb.request.id"] = .string("hummingbird-id")
        logger.warning("something happened", metadata: ["detail": .string("x")])

        let lines = try capture.parsedLines()
        XCTAssertEqual(lines.count, 1)
        let fields = try XCTUnwrap(lines.first)
        XCTAssertEqual(fields["level"], "warning")
        XCTAssertEqual(fields["message"], "something happened")
        XCTAssertEqual(fields["logger"], "ota-box-test")
        XCTAssertEqual(fields["detail"], "x")
        // Hummingbird's own request ID is normalized to request_id.
        XCTAssertEqual(fields["request_id"], "hummingbird-id")
        XCTAssertNil(fields["hb.request.id"])
        let timestamp = try XCTUnwrap(fields["timestamp"])
        XCTAssertNotNil(
            ISO8601DateFormatter().date(from: timestamp),
            "timestamp is not ISO 8601: \(timestamp)"
        )
    }

    func testRequestLoggingMiddlewareFieldsAndRequestIDPropagation() async throws {
        let capture = LogCapture()
        let logger = capturingLogger(capture)
        let router = Router(context: AppRequestContext.self)
        router.addMiddleware {
            RequestLoggingMiddleware(logger: logger)
        }
        router.get("d/:pageToken/releases") { _, context -> Response in
            // Both the per-request logger and a service-level logger must
            // carry the middleware's request ID.
            context.logger.info("handler log")
            logger.info("service log")
            return Response(
                status: .ok,
                headers: [.contentType: "text/plain; charset=utf-8"],
                body: .init(byteBuffer: ByteBuffer(string: "ok"))
            )
        }
        let app = Application(router: router, logger: logger)
        try await app.test(.router) { client in
            try await client.execute(uri: "/d/secret-token/releases", method: .get) { response in
                XCTAssertEqual(response.status.code, 200)
                capture.setHeaderRequestID(
                    response.headers[values: .init("X-Request-ID")!].first
                )
            }
        }

        let lines = try capture.parsedLines()
        let byMessage = Dictionary(grouping: lines, by: { $0["message"] ?? "" })
        let access = try XCTUnwrap(byMessage["request"]?.first)
        XCTAssertEqual(access["method"], "GET")
        XCTAssertEqual(access["path"], "/d/***/releases")
        XCTAssertEqual(access["status"], "200")
        XCTAssertEqual(access["response_bytes"], "2")
        let duration = try XCTUnwrap(access["duration_ms"].flatMap(Double.init))
        XCTAssertGreaterThanOrEqual(duration, 0)
        let requestID = try XCTUnwrap(access["request_id"])
        XCTAssertNotNil(UUID(uuidString: requestID))
        XCTAssertEqual(capture.headerRequestID, requestID)
        for message in ["handler log", "service log"] {
            let line = try XCTUnwrap(byMessage[message]?.first, "missing \(message)")
            XCTAssertEqual(line["request_id"], requestID, message)
            XCTAssertNil(line["hb.request.id"], message)
        }
    }
}

import Foundation
import Hummingbird
import HummingbirdTesting
import Logging
import NIOCore
import Testing

@testable import App

/// Structured logging (step 7): redaction, request IDs and the
/// JSON log handler.
@Suite struct LoggingTests {

    @Test func testLogRedactionHidesTokenSegments() {
        #expect((LogRedaction.path("/d/secret-page-token/releases/1/artifacts/2")) == ("/d/***/releases/1/artifacts/2"))
        #expect((LogRedaction.path("/i/v1.1.payload.signature/manifest.plist")) == ("/i/***/manifest.plist"))
        #expect((LogRedaction.path("/activate/one-time-token")) == ("/activate/***"))
        #expect((LogRedaction.path("/password-reset/one-time-token")) == ("/password-reset/***"))
        #expect((LogRedaction.path("/api/distribution-pages/secret-page-token")) == ("/api/distribution-pages/***"))
        #expect((LogRedaction.path("/api/apps")) == ("/api/apps"))
        #expect((LogRedaction.path("/healthz")) == ("/healthz"))
    }

    @Test func testRequestIDHeaderIsReturned() async throws {
        let env = try await makeAppTestEnv()
        let app = makeTestApp(env)
        try await app.test(.router) { client in
            try await client.execute(uri: "/healthz", method: .get) { response in
                #expect((response.status.code) == (200))
                let requestID = response.headers[values: .init("X-Request-ID")!]
                #expect((requestID.count) == (1))
                #expect((UUID(uuidString: requestID[0])) != nil)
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
                #expect(!(line.contains("\n")), "log output must be one line")
                let object = try JSONSerialization.jsonObject(with: Data(line.utf8))
                return try #require(object as? [String: String])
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

    @Test func testJSONLogHandlerOutputsOneJSONLine() throws {
        let capture = LogCapture()
        var logger = capturingLogger(capture)
        logger[metadataKey: "hb.request.id"] = .string("hummingbird-id")
        logger.warning("something happened", metadata: ["detail": .string("x")])

        let lines = try capture.parsedLines()
        #expect((lines.count) == (1))
        let fields = try #require(lines.first)
        #expect((fields["level"]) == ("warning"))
        #expect((fields["message"]) == ("something happened"))
        #expect((fields["logger"]) == ("ota-box-test"))
        #expect((fields["detail"]) == ("x"))
        // Hummingbird's own request ID is normalized to request_id.
        #expect((fields["request_id"]) == ("hummingbird-id"))
        #expect((fields["hb.request.id"]) == nil)
        let timestamp = try #require(fields["timestamp"])
        #expect((ISO8601DateFormatter().date(from: timestamp)) != nil, "timestamp is not ISO 8601: \(timestamp)")
    }

    @Test func testRequestLoggingMiddlewareFieldsAndRequestIDPropagation() async throws {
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
                #expect((response.status.code) == (200))
                capture.setHeaderRequestID(
                    response.headers[values: .init("X-Request-ID")!].first
                )
            }
        }

        let lines = try capture.parsedLines()
        let byMessage = Dictionary(grouping: lines, by: { $0["message"] ?? "" })
        let access = try #require(byMessage["request"]?.first)
        #expect((access["method"]) == ("GET"))
        #expect((access["path"]) == ("/d/***/releases"))
        #expect((access["status"]) == ("200"))
        #expect((access["response_bytes"]) == ("2"))
        let duration = try #require(access["duration_ms"].flatMap(Double.init))
        #expect((duration) >= (0))
        let requestID = try #require(access["request_id"])
        #expect((UUID(uuidString: requestID)) != nil)
        #expect((capture.headerRequestID) == (requestID))
        for message in ["handler log", "service log"] {
            let line = try #require(byMessage[message]?.first, "missing \(message)")
            #expect((line["request_id"]) == (requestID), "\(message)")
            #expect((line["hb.request.id"]) == nil, "\(message)")
        }
    }
}

import Foundation
import HTTPTypes
import Hummingbird
import Logging

// Structured JSON logging (step 7, docs/spec.md §10,
// docs/design/infrastructure.md). One JSON object per line on stderr,
// so Docker and the phase-1.5 log pipeline can read it as-is.

/// The request ID of the request currently being handled, if any.
/// `RequestLoggingMiddleware` binds it for the whole handler chain, so
/// logs written through service-level loggers (upload, mail, ...) carry
/// the same `request_id` as the per-request access line, not only logs
/// written through `context.logger`. Background jobs run outside a
/// request and have no request ID.
enum RequestIDContext {
    @TaskLocal static var current: String?
}

extension Logger.MetadataProvider {
    /// Supplies `request_id` from `RequestIDContext` (see above).
    static let otaBoxRequestID = Logger.MetadataProvider {
        guard let requestID = RequestIDContext.current else { return [:] }
        return ["request_id": .string(requestID)]
    }
}

/// A swift-log handler that writes one JSON object per line.
struct JSONLogHandler: LogHandler {
    private let label: String
    /// Receives one formatted line (without the trailing newline).
    /// Injectable so tests can capture the output.
    private let sink: @Sendable (String) -> Void
    var logLevel: Logger.Level = .info
    var metadata: Logger.Metadata = [:]
    var metadataProvider: Logger.MetadataProvider?

    init(
        label: String,
        sink: @escaping @Sendable (String) -> Void = { line in
            JSONLogHandler.writeToStandardError(line)
        }
    ) {
        self.label = label
        self.sink = sink
    }

    subscript(metadataKey key: String) -> Logger.Metadata.Value? {
        get { metadata[key] }
        set { metadata[key] = newValue }
    }

    func log(event: LogEvent) {
        var fields: [String: String] = [
            "timestamp": Timestamp.now(),
            "level": event.level.rawValue,
            "logger": label,
            "message": event.message.description,
        ]
        var merged = metadata
        if let provider = metadataProvider {
            for (key, value) in provider.get() { merged[key] = value }
        }
        if let eventMetadata = event.metadata {
            for (key, value) in eventMetadata { merged[key] = value }
        }
        for (key, value) in merged {
            fields[key] = Self.stringValue(value)
        }
        // Hummingbird tags `context.logger` with its own request ID
        // (`hb.request.id`). Normalize it to `request_id` so every log
        // line uses one field name; when the middleware's ID is already
        // present it wins, as that is the ID returned to the client.
        if let hummingbirdID = fields.removeValue(forKey: "hb.request.id"),
            fields["request_id"] == nil
        {
            fields["request_id"] = hummingbirdID
        }
        if let error = event.error {
            fields["error"] = String(describing: error)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(fields) else { return }
        sink(String(decoding: data, as: UTF8.self))
    }

    private static func stringValue(_ value: Logger.Metadata.Value) -> String {
        switch value {
        case .string(let string):
            return string
        case .stringConvertible(let convertible):
            return convertible.description
        case .dictionary(let dictionary):
            let inner = dictionary.mapValues(stringValue)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            guard let data = try? encoder.encode(inner) else { return "{}" }
            return String(decoding: data, as: UTF8.self)
        case .array(let array):
            return "[" + array.map(stringValue).joined(separator: ",") + "]"
        }
    }

    private static let writeLock = NSLock()

    private static func writeToStandardError(_ line: String) {
        writeLock.lock()
        defer { writeLock.unlock() }
        FileHandle.standardError.write(Data(line.utf8))
        FileHandle.standardError.write(Data("\n".utf8))
    }
}

/// Installs the JSON log handler. Called once from the entry point;
/// tests keep the default handler.
func bootstrapJSONLogging() {
    LoggingSystem.bootstrap(
        { label, metadataProvider in
            var handler = JSONLogHandler(label: label)
            handler.metadataProvider = metadataProvider
            return handler
        },
        metadataProvider: .otaBoxRequestID
    )
}

/// Redacts token-bearing path segments for request logs. Page tokens,
/// download tokens and one-time tokens must not land in the logs
/// (docs/spec.md §10); the query string is never logged.
enum LogRedaction {
    static func path(_ rawPath: String) -> String {
        let segments = rawPath.split(separator: "/", omittingEmptySubsequences: false)
        var result: [String] = []
        var redactNext = false
        for segment in segments {
            if redactNext {
                result.append("***")
                redactNext = false
                continue
            }
            result.append(String(segment))
            // /d/{page_token}/..., /i/{download_token}/...,
            // /activate/{token}, /password-reset/{token},
            // /totp-reset/{token}, /auth/activate/{token}/...,
            // /api/distribution-pages/{page_token}
            if ["d", "i", "activate", "password-reset", "totp-reset", "distribution-pages"]
                .contains(String(segment))
            {
                redactNext = true
            }
        }
        return result.joined(separator: "/")
    }
}

/// Logs one structured line per request and returns the request ID in
/// the `X-Request-ID` response header (docs/spec.md §10). The same ID is
/// put on `context.logger` and bound in `RequestIDContext`, so handler
/// and service logs written while handling the request carry it too.
struct RequestLoggingMiddleware<Context: RequestContext>: RouterMiddleware {
    let logger: Logger

    func handle(
        _ request: Request, context: Context,
        next: (Request, Context) async throws -> Response
    ) async throws -> Response {
        let requestID = UUID().uuidString
        var context = context
        var contextLogger = context.logger
        contextLogger[metadataKey: "request_id"] = .string(requestID)
        context.logger = contextLogger
        let start = ContinuousClock.now
        return try await RequestIDContext.$current.withValue(requestID) {
            do {
                var response = try await next(request, context)
                response.headers.append(
                    HTTPField(
                        name: RouteHeaders.xRequestID, value: requestID
                    ))
                logger.info(
                    "request",
                    metadata: [
                        "request_id": .string(requestID),
                        "method": .string(request.method.rawValue),
                        "path": .string(LogRedaction.path(request.uri.path)),
                        "status": .stringConvertible(response.status.code),
                        "duration_ms": .stringConvertible(Self.durationMS(since: start)),
                        "response_bytes": .stringConvertible(response.body.contentLength ?? 0),
                    ])
                return response
            } catch {
                logger.error(
                    "request failed",
                    metadata: [
                        "request_id": .string(requestID),
                        "method": .string(request.method.rawValue),
                        "path": .string(LogRedaction.path(request.uri.path)),
                        "duration_ms": .stringConvertible(Self.durationMS(since: start)),
                    ])
                throw error
            }
        }
    }

    private static func durationMS(since start: ContinuousClock.Instant) -> Double {
        let duration = ContinuousClock.now - start
        let milliseconds =
            Double(duration.components.seconds) * 1000
            + Double(duration.components.attoseconds) / 1e15
        return (milliseconds * 10).rounded() / 10
    }
}

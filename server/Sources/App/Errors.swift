import Foundation
import Hummingbird
import NIOCore

/// Error responses are JSON: `{ "error": { "code": ..., "message": ... } }`.
struct ErrorBody: ResponseCodable {
    struct Detail: Codable, Sendable {
        let code: String
        let message: String
    }
    let error: Detail
}

/// Converts thrown errors into the JSON error format.
struct JSONErrorMiddleware<Context: RequestContext>: RouterMiddleware {
    func handle(_ request: Request, context: Context, next: (Request, Context) async throws -> Response) async throws -> Response {
        do {
            return try await next(request, context)
        } catch let error as HTTPError {
            // Carry the error's headers (e.g. Retry-After on rate limiting)
            // over to the JSON response instead of dropping them.
            var headers = error.headers
            headers[.contentType] = "application/json"
            return Self.response(
                status: error.status,
                headers: headers,
                code: Self.code(for: error.status),
                message: error.body ?? error.status.reasonPhrase
            )
        } catch {
            context.logger.error("Unhandled error: \(error)")
            return Self.response(status: .internalServerError, code: "internal_error", message: "Internal server error")
        }
    }

    private static func response(
        status: HTTPResponse.Status,
        headers: HTTPFields = [.contentType: "application/json"],
        code: String,
        message: String
    ) -> Response {
        let body = ErrorBody(error: .init(code: code, message: message))
        let data = (try? JSONEncoder().encode(body)) ?? Data()
        return Response(
            status: status,
            headers: headers,
            body: .init(byteBuffer: ByteBuffer(bytes: data))
        )
    }

    private static func code(for status: HTTPResponse.Status) -> String {
        switch status {
        case .badRequest: return "bad_request"
        case .unauthorized: return "unauthorized"
        case .forbidden: return "forbidden"
        case .notFound: return "not_found"
        case .conflict: return "conflict"
        case .tooManyRequests: return "rate_limited"
        case .contentTooLarge: return "payload_too_large"
        default: return "error"
        }
    }
}

import Foundation
import HTTPTypes
import Hummingbird
import NIOCore

// Helpers shared by every route file: JSON responses, request decoding,
// session authentication, CSRF verification and the client address.
// Security checks live here once, so a fix applies to every route.

/// Header names used by the routes, in one place. Names that
/// HTTPTypes provides are re-exported from there; the rest are
/// defined here so call sites do not force-unwrap string literals.
enum RouteHeaders {
    static let forwardedFor = HTTPField.Name("X-Forwarded-For")!
    static let secFetchSite = HTTPField.Name("Sec-Fetch-Site")!
    static let csrfToken = HTTPField.Name("X-CSRF-Token")!
    static let cacheControl = HTTPField.Name.cacheControl
    static let contentDisposition = HTTPField.Name.contentDisposition
    static let contentSecurityPolicy = HTTPField.Name.contentSecurityPolicy
    static let xContentTypeOptions = HTTPField.Name.xContentTypeOptions
    static let referrerPolicy = HTTPField.Name("Referrer-Policy")!
    static let xAccelRedirect = HTTPField.Name("X-Accel-Redirect")!
    static let xRequestID = HTTPField.Name("X-Request-ID")!
}

struct StatusResponse: Encodable {
    let status: String
}

// MARK: - JSON

func jsonResponse<T: Encodable>(_ value: T, status: HTTPResponse.Status = .ok, cookies: [String] = []) -> Response {
    let data = (try? JSONEncoder().encode(value)) ?? Data()
    var headers: HTTPFields = [.contentType: "application/json"]
    for cookie in cookies {
        headers.append(HTTPField(name: .setCookie, value: cookie))
    }
    return Response(status: status, headers: headers, body: .init(byteBuffer: ByteBuffer(bytes: data)))
}

func jsonError(_ status: HTTPResponse.Status, _ code: String, _ message: String, cookies: [String] = []) -> Response {
    jsonResponse(ErrorBody(error: .init(code: code, message: message)), status: status, cookies: cookies)
}

/// Decodes a JSON request body of at most `limit` bytes. A body that does
/// not decode is a 400 with a fixed message.
func decodeBody<T: Decodable>(_ request: Request, as type: T.Type = T.self, limit: Int = 64 * 1024) async throws -> T {
    let buffer = try await request.body.collect(upTo: limit)
    do {
        return try JSONDecoder().decode(T.self, from: Data(buffer.readableBytesView))
    } catch {
        throw HTTPError(.badRequest, message: "リクエストの形式が正しくありません")
    }
}

// MARK: - Request details

func requestCookies(_ request: Request) -> [String: String] {
    guard let header = request.headers[.cookie] else { return [:] }
    var result: [String: String] = [:]
    for part in header.split(separator: ";") {
        let pair = part.trimmingCharacters(in: .whitespaces).split(separator: "=", maxSplits: 1)
        if pair.count == 2 {
            result[String(pair[0])] = String(pair[1])
        }
    }
    return result
}

/// The client IP for this request (docs/spec.md §4): the
/// X-Forwarded-For header is adopted only when the direct connection
/// peer is Caddy's container; otherwise the peer address itself is used.
/// See `ClientAddress.resolve` for the exact rule.
func clientIP(_ request: Request, context: AppRequestContext) -> String {
    ClientAddress.resolve(
        peerAddress: context.peerAddress,
        forwardedFor: request.headers[RouteHeaders.forwardedFor]
    )
}

// MARK: - Session authentication

/// A request authenticated by a session cookie.
struct Authed {
    let user: UserRecord
    let session: SessionRecord
}

func requireAuth(_ request: Request, context: AppContext) async throws -> Authed {
    guard let auth = context.auth else {
        throw HTTPError(.serviceUnavailable, message: "認証が設定されていません")
    }
    let cookies = requestCookies(request)
    guard let raw = cookies[SessionRepository.sessionCookieName],
          let (user, session) = try await auth.authenticateSession(rawID: raw)
    else {
        throw HTTPError(.unauthorized, message: "ログインが必要です")
    }
    return Authed(user: user, session: session)
}

func requireAdmin(_ request: Request, context: AppContext) async throws -> Authed {
    let authed = try await requireAuth(request, context: context)
    guard authed.user.isAdmin else {
        throw HTTPError(.forbidden, message: "管理者権限が必要です")
    }
    return authed
}

// MARK: - CSRF

/// CSRF verification for state-changing requests authorized by a session
/// cookie (docs/design/security.md): the Origin (or Sec-Fetch-Site) must
/// be this site, and the per-session token must match.
func checkCSRF(_ request: Request, session: SessionRecord, config: AppConfig) throws {
    if let origin = request.headers[.origin] {
        // Scheme, host and effective port must all match the public base
        // URL: the same host over plain HTTP, or on another port, is a
        // different origin.
        guard let originURL = URL(string: origin),
              let expectedURL = URL(string: config.publicBaseURL),
              originURL.scheme == expectedURL.scheme,
              originURL.host == expectedURL.host,
              effectivePort(originURL) == effectivePort(expectedURL)
        else {
            throw HTTPError(.forbidden, message: "CSRF検証に失敗しました")
        }
    } else if let fetchSite = request.headers[RouteHeaders.secFetchSite] {
        guard fetchSite == "same-origin" || fetchSite == "none" else {
            throw HTTPError(.forbidden, message: "CSRF検証に失敗しました")
        }
    }
    guard let token = request.headers[RouteHeaders.csrfToken],
          CryptoHelpers.constantTimeEqual(token, session.csrfToken)
    else {
        throw HTTPError(.forbidden, message: "CSRF検証に失敗しました")
    }
}

private func effectivePort(_ url: URL) -> Int? {
    if let port = url.port { return port }
    switch url.scheme {
    case "https": return 443
    case "http": return 80
    default: return nil
    }
}

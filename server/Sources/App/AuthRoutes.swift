import Foundation
import HTTPTypes
import Hummingbird
import NIOCore
import SQLiteNIO

private let forwardedForFieldName = HTTPField.Name("X-Forwarded-For")!
private let secFetchSiteFieldName = HTTPField.Name("Sec-Fetch-Site")!
private let csrfTokenFieldName = HTTPField.Name("X-CSRF-Token")!

// MARK: - Request/response shapes

private struct LoginRequest: Decodable {
    let email: String
    let password: String
}

private struct CodeRequest: Decodable {
    let code: String
}

private struct PasswordRequest: Decodable {
    let password: String
}

private struct EmailRequest: Decodable {
    let email: String
}

private struct PasswordResetRequest: Decodable {
    let password: String
    let code: String
}

private struct ChangePasswordRequest: Decodable {
    let current_password: String
    let new_password: String
    let code: String
}

private struct CreateUserRequest: Decodable {
    let name: String
    let email: String
    let role: String
}

private struct UpdateUserRequest: Decodable {
    let name: String?
    let email: String?
    let role: String?
    let status: String?
}

private struct CreateTokenRequest: Decodable {
    let name: String
    let kind: String
    let app_id: Int
    let expires_at: String?
}

private struct StatusResponse: Encodable {
    let status: String
}

private struct SetupResponse: Encodable {
    let status: String
    let otpauth_url: String
}

private struct RecoveryCodesResponse: Encodable {
    let status: String
    let recovery_codes: [String]
}

private struct UserResponse: Encodable {
    let id: Int
    let name: String
    let email: String
    let role: String
    let status: String
    let created_at: String

    init(_ user: UserRecord) {
        id = user.id
        name = user.name
        email = user.email
        role = user.role
        status = user.status
        created_at = user.createdAt
    }
}

private struct AccountResponse: Encodable {
    let id: Int
    let name: String
    let email: String
    let role: String
    let csrf_token: String
}

private struct LoginSuccessResponse: Encodable {
    let status: String
    let csrf_token: String
    let user: UserResponse
}

private struct SessionResponse: Encodable {
    let id: Int
    let created_at: String
    let last_accessed_at: String
    let expires_at: String
    let ip_address: String?
    let user_agent: String?
    let current: Bool
}

private struct APITokenResponse: Encodable {
    let id: Int
    let name: String
    let kind: String
    let app_id: Int
    let created_at: String
    let expires_at: String?
    let last_used_at: String?
    let revoked_at: String?

    init(_ token: APITokenRecord) {
        id = token.id
        name = token.name
        kind = token.kind
        app_id = token.appID
        created_at = token.createdAt
        expires_at = token.expiresAt
        last_used_at = token.lastUsedAt
        revoked_at = token.revokedAt
    }
}

private struct CreatedAPITokenResponse: Encodable {
    let token: String
    let record: APITokenResponse
}

// MARK: - Helpers

private func jsonResponse<T: Encodable>(_ value: T, status: HTTPResponse.Status = .ok, cookies: [String] = []) -> Response {
    let data = (try? JSONEncoder().encode(value)) ?? Data()
    var headers: HTTPFields = [.contentType: "application/json"]
    for cookie in cookies {
        headers.append(HTTPField(name: .setCookie, value: cookie))
    }
    return Response(status: status, headers: headers, body: .init(byteBuffer: ByteBuffer(bytes: data)))
}

private func jsonError(_ status: HTTPResponse.Status, _ code: String, _ message: String, cookies: [String] = []) -> Response {
    jsonResponse(ErrorBody(error: .init(code: code, message: message)), status: status, cookies: cookies)
}

private func decodeBody<T: Decodable>(_ request: Request, as type: T.Type = T.self) async throws -> T {
    let buffer = try await request.body.collect(upTo: 64 * 1024)
    do {
        return try JSONDecoder().decode(T.self, from: Data(buffer.readableBytesView))
    } catch {
        throw HTTPError(.badRequest, message: "リクエストの形式が正しくありません")
    }
}

/// Translates AuthFlowError into the matching JSON error response.
private func handle(_ body: () async throws -> Response) async throws -> Response {
    do {
        return try await body()
    } catch let error as AuthFlowError {
        switch error {
        case .rateLimited(let seconds):
            var headers: HTTPFields = [.contentType: "application/json"]
            headers.append(HTTPField(name: .retryAfter, value: "\(Int(seconds.rounded(.up)))"))
            let body = ErrorBody(error: .init(code: "rate_limited", message: "しばらく待ってから再試行してください"))
            let data = (try? JSONEncoder().encode(body)) ?? Data()
            return Response(status: .tooManyRequests, headers: headers, body: .init(byteBuffer: ByteBuffer(bytes: data)))
        case .conflict(let message):
            return jsonError(.conflict, "conflict", message)
        case .notFound:
            return jsonError(.notFound, "not_found", "見つかりません")
        case .mailUnavailable:
            return jsonError(.serviceUnavailable, "service_unavailable", "メール送信が設定されていません")
        case .invalidInput(let message):
            return jsonError(.badRequest, "bad_request", message)
        }
    }
}

private func requestCookies(_ request: Request) -> [String: String] {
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

private func setCookieHeader(name: String, value: String, maxAge: Int) -> String {
    "\(name)=\(value); Path=/; Secure; HttpOnly; SameSite=Lax; Max-Age=\(maxAge)"
}

private func clearCookieHeader(name: String) -> String {
    setCookieHeader(name: name, value: "", maxAge: 0)
}

/// The client IP for this request (docs/spec.md §4): the
/// X-Forwarded-For header is adopted only when the direct connection
/// peer is Caddy's container; otherwise the peer address itself is used.
/// See `ClientAddress.resolve` for the exact rule.
private func clientIP(_ request: Request, context: AppRequestContext) -> String {
    ClientAddress.resolve(
        peerAddress: context.peerAddress,
        forwardedFor: request.headers[forwardedForFieldName]
    )
}

private func userAgent(_ request: Request) -> String? {
    request.headers[.userAgent]
}

private struct Authed {
    let user: UserRecord
    let session: SessionRecord
}

private func requireAuth(_ request: Request, context: AppContext) async throws -> Authed {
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

private func requireAdmin(_ request: Request, context: AppContext) async throws -> Authed {
    let authed = try await requireAuth(request, context: context)
    guard authed.user.isAdmin else {
        throw HTTPError(.forbidden, message: "管理者権限が必要です")
    }
    return authed
}

/// CSRF verification for state-changing requests authorized by a session
/// cookie (docs/design/security.md): the Origin (or Sec-Fetch-Site) must
/// be this site, and the per-session token must match.
private func checkCSRF(_ request: Request, session: SessionRecord, config: AppConfig) throws {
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
    } else if let fetchSite = request.headers[secFetchSiteFieldName] {
        guard fetchSite == "same-origin" || fetchSite == "none" else {
            throw HTTPError(.forbidden, message: "CSRF検証に失敗しました")
        }
    }
    guard let token = request.headers[csrfTokenFieldName],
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

private func requireService(_ context: AppContext) throws -> AuthService {
    guard let auth = context.auth else {
        throw HTTPError(.serviceUnavailable, message: "認証が設定されていません")
    }
    return auth
}

// MARK: - Routes

func registerAuthRoutes(router: Router<AppRequestContext>, context: AppContext) {
    // MARK: Authentication

    router.post("auth/login") { request, ctx -> Response in
        let auth = try requireService(context)
        let body: LoginRequest = try await decodeBody(request)
        return try await handle {
            switch try await auth.login(email: body.email, password: body.password, ip: clientIP(request, context: ctx), userAgent: userAgent(request)) {
            case .totpRequired(let created):
                return jsonResponse(
                    StatusResponse(status: "totp_required"),
                    cookies: [setCookieHeader(name: SessionRepository.preAuthCookieName, value: created.rawID, maxAge: Int(SessionRepository.preAuthLifetime))]
                )
            case .totpRegistrationRequired:
                return jsonError(.forbidden, "totp_registration_required", "TOTPの再登録が必要です。送られた再登録リンクを使ってください")
            case .failed:
                return jsonError(.unauthorized, "unauthorized", "メールアドレスまたはパスワードが違います")
            }
        }
    }

    router.post("auth/totp") { request, ctx -> Response in
        let auth = try requireService(context)
        let body: CodeRequest = try await decodeBody(request)
        guard let raw = requestCookies(request)[SessionRepository.preAuthCookieName] else {
            return jsonError(.unauthorized, "unauthorized", "一次認証からやり直してください")
        }
        return try await handle {
            switch try await auth.verifySecondFactor(preAuthRawID: raw, code: body.code, ip: clientIP(request, context: ctx), userAgent: userAgent(request)) {
            case .loggedIn(let created, let user):
                return jsonResponse(
                    LoginSuccessResponse(status: "ok", csrf_token: created.record.csrfToken, user: UserResponse(user)),
                    cookies: [
                        setCookieHeader(
                            name: SessionRepository.sessionCookieName,
                            value: created.rawID,
                            maxAge: Int(SessionRepository.absoluteLifetime(role: user.role))
                        ),
                        clearCookieHeader(name: SessionRepository.preAuthCookieName),
                    ]
                )
            case .failed:
                return jsonError(.unauthorized, "unauthorized", "コードが正しくありません")
            case .preAuthInvalid:
                return jsonError(
                    .unauthorized, "unauthorized", "一次認証からやり直してください",
                    cookies: [clearCookieHeader(name: SessionRepository.preAuthCookieName)]
                )
            }
        }
    }

    router.post("auth/logout") { request, _ -> Response in
        let auth = try requireService(context)
        let cookies = requestCookies(request)
        // With a valid session this is a state-changing request and needs
        // CSRF verification; without one there is nothing to protect and
        // the cookies are simply cleared.
        if let raw = cookies[SessionRepository.sessionCookieName],
           let (_, session) = try await auth.authenticateSession(rawID: raw) {
            try checkCSRF(request, session: session, config: context.config)
        }
        if let raw = cookies[SessionRepository.sessionCookieName] {
            try await auth.logout(rawSessionID: raw)
        }
        if let raw = cookies[SessionRepository.preAuthCookieName] {
            try await auth.logout(rawSessionID: raw)
        }
        return jsonResponse(
            StatusResponse(status: "ok"),
            cookies: [
                clearCookieHeader(name: SessionRepository.sessionCookieName),
                clearCookieHeader(name: SessionRepository.preAuthCookieName),
            ]
        )
    }

    router.post("auth/activate/:token") { request, ctx -> Response in
        let auth = try requireService(context)
        let body: PasswordRequest = try await decodeBody(request)
        let token = ctx.parameters.get("token") ?? ""
        return try await handle {
            switch try await auth.beginActivation(rawToken: token, password: body.password, ip: clientIP(request, context: ctx)) {
            case .setup(let otpauthURL, _):
                return jsonResponse(SetupResponse(status: "totp_setup", otpauth_url: otpauthURL))
            case .invalidToken:
                return jsonError(.badRequest, "invalid_token", "リンクが無効か、有効期限が切れています")
            case .policyError(let message):
                return jsonError(.badRequest, "invalid_password", message)
            }
        }
    }

    router.post("auth/activate/:token/confirm") { request, ctx -> Response in
        let auth = try requireService(context)
        let body: CodeRequest = try await decodeBody(request)
        let token = ctx.parameters.get("token") ?? ""
        return try await handle {
            switch try await auth.confirmActivation(rawToken: token, code: body.code, ip: clientIP(request, context: ctx)) {
            case .confirmed(let codes):
                return jsonResponse(RecoveryCodesResponse(status: "activated", recovery_codes: codes))
            case .invalidToken:
                return jsonError(.badRequest, "invalid_token", "リンクが無効か、有効期限が切れています")
            case .setupMissing:
                return jsonError(.badRequest, "setup_incomplete", "先にパスワードを設定してください")
            case .failed:
                return jsonError(.unauthorized, "unauthorized", "コードが正しくありません")
            }
        }
    }

    router.post("auth/password-reset") { request, ctx -> Response in
        let auth = try requireService(context)
        let body: EmailRequest = try await decodeBody(request)
        return try await handle {
            try await auth.requestPasswordReset(email: body.email, ip: clientIP(request, context: ctx))
            // The response is the same whether or not the email exists.
            return jsonResponse(StatusResponse(status: "ok"))
        }
    }

    router.post("auth/password-reset/:token") { request, ctx -> Response in
        let auth = try requireService(context)
        let body: PasswordResetRequest = try await decodeBody(request)
        let token = ctx.parameters.get("token") ?? ""
        return try await handle {
            switch try await auth.completePasswordReset(rawToken: token, password: body.password, code: body.code, ip: clientIP(request, context: ctx)) {
            case .done:
                return jsonResponse(
                    StatusResponse(status: "ok"),
                    cookies: [
                        clearCookieHeader(name: SessionRepository.sessionCookieName),
                        clearCookieHeader(name: SessionRepository.preAuthCookieName),
                    ]
                )
            case .invalidToken:
                return jsonError(.badRequest, "invalid_token", "リンクが無効か、有効期限が切れています")
            case .failed:
                return jsonError(.unauthorized, "unauthorized", "コードが正しくありません")
            case .policyError(let message):
                return jsonError(.badRequest, "invalid_password", message)
            }
        }
    }

    router.post("auth/totp-reset/:token") { request, ctx -> Response in
        let auth = try requireService(context)
        let body: PasswordRequest = try await decodeBody(request)
        let token = ctx.parameters.get("token") ?? ""
        return try await handle {
            switch try await auth.beginTOTPReset(rawToken: token, password: body.password, ip: clientIP(request, context: ctx)) {
            case .setup(let otpauthURL):
                return jsonResponse(SetupResponse(status: "totp_setup", otpauth_url: otpauthURL))
            case .invalidToken:
                return jsonError(.badRequest, "invalid_token", "リンクが無効か、有効期限が切れています")
            case .failed:
                return jsonError(.unauthorized, "unauthorized", "パスワードが正しくありません")
            }
        }
    }

    router.post("auth/totp-reset/:token/confirm") { request, ctx -> Response in
        let auth = try requireService(context)
        let body: CodeRequest = try await decodeBody(request)
        let token = ctx.parameters.get("token") ?? ""
        return try await handle {
            switch try await auth.confirmTOTPReset(rawToken: token, code: body.code, ip: clientIP(request, context: ctx)) {
            case .confirmed(let codes):
                return jsonResponse(RecoveryCodesResponse(status: "totp_registered", recovery_codes: codes))
            case .invalidToken:
                return jsonError(.badRequest, "invalid_token", "リンクが無効か、有効期限が切れています")
            case .setupMissing:
                return jsonError(.badRequest, "setup_incomplete", "先にパスワードを入力してください")
            case .failed:
                return jsonError(.unauthorized, "unauthorized", "コードが正しくありません")
            }
        }
    }

    // MARK: Account (own session required)

    router.get("account") { request, _ -> Response in
        let authed = try await requireAuth(request, context: context)
        return jsonResponse(AccountResponse(
            id: authed.user.id,
            name: authed.user.name,
            email: authed.user.email,
            role: authed.user.role,
            csrf_token: authed.session.csrfToken
        ))
    }

    router.post("account/password") { request, ctx -> Response in
        let auth = try requireService(context)
        let authed = try await requireAuth(request, context: context)
        try checkCSRF(request, session: authed.session, config: context.config)
        let body: ChangePasswordRequest = try await decodeBody(request)
        return try await handle {
            switch try await auth.changePassword(
                user: authed.user, session: authed.session,
                currentPassword: body.current_password, newPassword: body.new_password,
                code: body.code, ip: clientIP(request, context: ctx), userAgent: userAgent(request)
            ) {
            case .done(let created):
                return jsonResponse(
                    StatusResponse(status: "ok"),
                    cookies: [setCookieHeader(
                        name: SessionRepository.sessionCookieName,
                        value: created.rawID,
                        maxAge: Int(SessionRepository.absoluteLifetime(role: authed.user.role))
                    )]
                )
            case .invalidCurrentPassword:
                return jsonError(.unauthorized, "unauthorized", "現在のパスワードが正しくありません")
            case .invalidCode:
                return jsonError(.unauthorized, "unauthorized", "コードが正しくありません")
            case .policyError(let message):
                return jsonError(.badRequest, "invalid_password", message)
            }
        }
    }

    router.post("account/recovery-codes") { request, ctx -> Response in
        let auth = try requireService(context)
        let authed = try await requireAuth(request, context: context)
        try checkCSRF(request, session: authed.session, config: context.config)
        let body: CodeRequest = try await decodeBody(request)
        return try await handle {
            guard let codes = try await auth.reissueRecoveryCodes(user: authed.user, code: body.code, ip: clientIP(request, context: ctx)) else {
                return jsonError(.unauthorized, "unauthorized", "コードが正しくありません")
            }
            return jsonResponse(RecoveryCodesResponse(status: "ok", recovery_codes: codes))
        }
    }

    router.get("account/sessions") { request, _ -> Response in
        let auth = try requireService(context)
        let authed = try await requireAuth(request, context: context)
        let sessions = try await auth.sessions.listForUser(userID: authed.user.id)
        let response = sessions.filter(\.totpVerified).map { session in
            SessionResponse(
                id: session.id,
                created_at: SessionRepository.format(session.createdAt),
                last_accessed_at: SessionRepository.format(session.lastAccessedAt),
                expires_at: SessionRepository.format(session.expiresAt),
                ip_address: session.ipAddress,
                user_agent: session.userAgent,
                current: session.id == authed.session.id
            )
        }
        return jsonResponse(response)
    }

    router.delete("account/sessions/:id") { request, ctx -> Response in
        let auth = try requireService(context)
        let authed = try await requireAuth(request, context: context)
        try checkCSRF(request, session: authed.session, config: context.config)
        guard let idString = ctx.parameters.get("id"), let id = Int(idString),
              let target = try await auth.sessions.findByID(id), target.userID == authed.user.id
        else {
            return jsonError(.notFound, "not_found", "セッションが見つかりません")
        }
        try await auth.sessions.delete(id: id)
        try await context.audit.record(actor: .user(authed.user.id), action: "session.revoked", targetType: "session", targetId: id)
        var cookies: [String] = []
        if id == authed.session.id {
            cookies.append(clearCookieHeader(name: SessionRepository.sessionCookieName))
        }
        return jsonResponse(StatusResponse(status: "ok"), cookies: cookies)
    }

    router.post("account/sessions/revoke-others") { request, _ -> Response in
        let auth = try requireService(context)
        let authed = try await requireAuth(request, context: context)
        try checkCSRF(request, session: authed.session, config: context.config)
        try await auth.sessions.deleteAllExcept(userID: authed.user.id, keepID: authed.session.id)
        try await context.audit.record(actor: .user(authed.user.id), action: "session.revoked")
        return jsonResponse(StatusResponse(status: "ok"))
    }

    // MARK: User management (admin session required)

    router.get("api/users") { request, _ -> Response in
        let auth = try requireService(context)
        _ = try await requireAdmin(request, context: context)
        let users = try await auth.users.list()
        return jsonResponse(users.map(UserResponse.init))
    }

    router.post("api/users") { request, _ -> Response in
        let auth = try requireService(context)
        let admin = try await requireAdmin(request, context: context)
        try checkCSRF(request, session: admin.session, config: context.config)
        let body: CreateUserRequest = try await decodeBody(request)
        guard !body.name.isEmpty, EmailValidation.isValid(body.email), body.role == "admin" || body.role == "tester" else {
            return jsonError(.badRequest, "bad_request", "入力内容が正しくありません")
        }
        return try await handle {
            let (user, _) = try await auth.createUser(actor: .user(admin.user.id), name: body.name, email: body.email, role: body.role)
            return jsonResponse(UserResponse(user), status: .created)
        }
    }

    router.post("api/users/:id/resend-invitation") { request, ctx -> Response in
        let auth = try requireService(context)
        let admin = try await requireAdmin(request, context: context)
        try checkCSRF(request, session: admin.session, config: context.config)
        guard let idString = ctx.parameters.get("id"), let id = Int(idString) else {
            return jsonError(.badRequest, "bad_request", "入力内容が正しくありません")
        }
        return try await handle {
            _ = try await auth.resendInvitation(actor: .user(admin.user.id), userID: id)
            return jsonResponse(StatusResponse(status: "ok"))
        }
    }

    router.patch("api/users/:id") { request, ctx -> Response in
        let auth = try requireService(context)
        let admin = try await requireAdmin(request, context: context)
        try checkCSRF(request, session: admin.session, config: context.config)
        guard let idString = ctx.parameters.get("id"), let id = Int(idString) else {
            return jsonError(.badRequest, "bad_request", "入力内容が正しくありません")
        }
        let body: UpdateUserRequest = try await decodeBody(request)
        if let role = body.role, role != "admin", role != "tester" {
            return jsonError(.badRequest, "bad_request", "ロールが正しくありません")
        }
        if let status = body.status, status != "active", status != "disabled" {
            return jsonError(.badRequest, "bad_request", "ステータスが正しくありません")
        }
        if let email = body.email, !EmailValidation.isValid(email) {
            return jsonError(.badRequest, "bad_request", "メールアドレスが正しくありません")
        }
        return try await handle {
            let user = try await auth.updateUser(
                actor: .user(admin.user.id), userID: id,
                name: body.name, email: body.email, role: body.role, status: body.status
            )
            return jsonResponse(UserResponse(user))
        }
    }

    router.post("api/users/:id/reset-totp") { request, ctx -> Response in
        let auth = try requireService(context)
        let admin = try await requireAdmin(request, context: context)
        try checkCSRF(request, session: admin.session, config: context.config)
        guard let idString = ctx.parameters.get("id"), let id = Int(idString) else {
            return jsonError(.badRequest, "bad_request", "入力内容が正しくありません")
        }
        return try await handle {
            _ = try await auth.resetTOTP(actor: .user(admin.user.id), userID: id)
            return jsonResponse(StatusResponse(status: "ok"))
        }
    }

    // MARK: API tokens (admin session required)

    router.get("api/tokens") { request, _ -> Response in
        let auth = try requireService(context)
        _ = try await requireAdmin(request, context: context)
        let tokens = try await auth.apiTokens.list()
        return jsonResponse(tokens.map(APITokenResponse.init))
    }

    router.post("api/tokens") { request, _ -> Response in
        let auth = try requireService(context)
        let admin = try await requireAdmin(request, context: context)
        try checkCSRF(request, session: admin.session, config: context.config)
        let body: CreateTokenRequest = try await decodeBody(request)
        guard body.kind == "upload" || body.kind == "version_check", !body.name.isEmpty else {
            return jsonError(.badRequest, "bad_request", "入力内容が正しくありません")
        }
        let appRows = try await context.db.query("SELECT id FROM apps WHERE id = ?", [.integer(body.app_id)])
        guard !appRows.isEmpty else {
            return jsonError(.badRequest, "bad_request", "アプリが存在しません")
        }
        let expiresAt = body.expires_at.flatMap(SessionRepository.parse)
        if body.expires_at != nil, expiresAt == nil {
            return jsonError(.badRequest, "bad_request", "有効期限の形式が正しくありません")
        }
        do {
            let created = try await auth.apiTokens.create(
                name: body.name, kind: body.kind, appID: body.app_id,
                createdByUserID: admin.user.id, expiresAt: expiresAt
            )
            try await context.audit.record(
                actor: .user(admin.user.id), action: "api_token.created",
                targetType: "api_token", targetId: created.record.id
            )
            return jsonResponse(
                CreatedAPITokenResponse(token: created.value, record: APITokenResponse(created.record)),
                status: .created
            )
        } catch APITokenRepository.CreateError.expiryRequired {
            return jsonError(.badRequest, "bad_request", "アップロード用トークンには有効期限が必要です")
        } catch APITokenRepository.CreateError.expiryTooFar {
            return jsonError(.badRequest, "bad_request", "有効期限は最長1年です")
        } catch APITokenRepository.CreateError.expiryInPast {
            return jsonError(.badRequest, "bad_request", "有効期限が過去です")
        }
    }

    router.delete("api/tokens/:id") { request, ctx -> Response in
        let auth = try requireService(context)
        let admin = try await requireAdmin(request, context: context)
        try checkCSRF(request, session: admin.session, config: context.config)
        guard let idString = ctx.parameters.get("id"), let id = Int(idString),
              try await auth.apiTokens.findByID(id) != nil
        else {
            return jsonError(.notFound, "not_found", "トークンが見つかりません")
        }
        try await auth.apiTokens.revoke(id: id)
        try await context.audit.record(
            actor: .user(admin.user.id), action: "api_token.revoked",
            targetType: "api_token", targetId: id
        )
        return jsonResponse(StatusResponse(status: "ok"))
    }
}

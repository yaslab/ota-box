import Foundation
import HTTPTypes
import Hummingbird
import Logging
import NIOCore

// Routes for apps, releases, uploads and devices (step 4,
// docs/spec.md §6.1). App/release/device management requires an admin
// session; uploads require an API token (Bearer) scoped to the app.

private let csrfTokenFieldName = HTTPField.Name("X-CSRF-Token")!
private let secFetchSiteFieldName = HTTPField.Name("Sec-Fetch-Site")!
private let forwardedForFieldName = HTTPField.Name("X-Forwarded-For")!

// MARK: - Request/response shapes

private struct CreateAppRequest: Decodable {
    let name: String
    let platform: String
    let bundle_id: String?
}

private struct UpdateAppRequest: Decodable {
    let name: String?
    let platform: String?
    /// Double optional, decoded by hand: an absent key means "keep the
    /// current value", an explicit null means "clear it". Synthesized
    /// decoding cannot tell the two apart.
    let bundle_id: String??

    private enum CodingKeys: String, CodingKey {
        case name, platform, bundle_id
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        name = try container.decodeIfPresent(String.self, forKey: .name)
        platform = try container.decodeIfPresent(String.self, forKey: .platform)
        if container.contains(.bundle_id) {
            bundle_id = try container.decodeNil(forKey: .bundle_id)
                ? .some(nil)
                : .some(try container.decode(String.self, forKey: .bundle_id))
        } else {
            bundle_id = nil
        }
    }
}

private struct UpdateReleaseRequest: Decodable {
    /// Double optional, decoded by hand like `UpdateAppRequest.bundle_id`:
    /// absent = keep, null = clear.
    let release_notes: String??
    let status: String?
    let is_protected: Bool?

    private enum CodingKeys: String, CodingKey {
        case release_notes, status, is_protected
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if container.contains(.release_notes) {
            release_notes = try container.decodeNil(forKey: .release_notes)
                ? .some(nil)
                : .some(try container.decode(String.self, forKey: .release_notes))
        } else {
            release_notes = nil
        }
        status = try container.decodeIfPresent(String.self, forKey: .status)
        is_protected = try container.decodeIfPresent(Bool.self, forKey: .is_protected)
    }
}

private struct CreateDeviceRequest: Decodable {
    let user_id: Int?
    let udid: String
    let product: String?
    let os_version: String?
}

private struct UpdateDeviceRequest: Decodable {
    let action: String?
    let apple_registration_status: String?
    let user_id: Int?
}

private struct StatusResponse: Encodable {
    let status: String
}

private struct AppResponse: Encodable {
    let id: Int
    let name: String
    let platform: String
    let bundle_id: String?
    let icon_path: String?
    let created_at: String
    let updated_at: String

    init(_ app: AppRecord) {
        id = app.id
        name = app.name
        platform = app.platform
        bundle_id = app.bundleID
        icon_path = app.iconPath
        created_at = app.createdAt
        updated_at = app.updatedAt
    }
}

private struct ArtifactResponse: Encodable {
    let id: Int
    let kind: String
    let abi: String?
    let file_name: String
    let size: Int
    let sha256: String
    let content_type: String
    let profile_type: String?
    let profile_expires_at: String?
    let signing_cert_expires_at: String?

    init(_ artifact: ArtifactRecord) {
        id = artifact.id
        kind = artifact.kind
        abi = artifact.abi
        file_name = artifact.fileName
        size = artifact.size
        sha256 = artifact.sha256
        content_type = artifact.contentType
        profile_type = artifact.profileType
        profile_expires_at = artifact.profileExpiresAt
        signing_cert_expires_at = artifact.signingCertExpiresAt
    }
}

private struct ReleaseResponse: Encodable {
    let id: Int
    let app_id: Int
    let version: String
    let build_number: String
    let release_notes: String?
    let status: String
    let is_protected: Bool
    let created_at: String
    let artifacts: [ArtifactResponse]

    init(_ release: ReleaseRecord, artifacts: [ArtifactRecord]) {
        id = release.id
        app_id = release.appID
        version = release.version
        build_number = release.buildNumber
        release_notes = release.releaseNotes
        status = release.status
        is_protected = release.isProtected
        created_at = release.createdAt
        self.artifacts = artifacts.map(ArtifactResponse.init)
    }
}

private struct DeviceResponse: Encodable {
    let id: Int
    let user_id: Int?
    let udid: String
    let product: String?
    let os_version: String?
    let apple_registration_status: String
    let status: String
    let created_at: String

    init(_ device: DeviceRecord) {
        id = device.id
        user_id = device.userID
        udid = device.udid
        product = device.product
        os_version = device.osVersion
        apple_registration_status = device.appleRegistrationStatus
        status = device.status
        created_at = device.createdAt
    }
}

private struct CSVImportResponse: Encodable {
    struct Line: Encodable {
        let line: Int
        let udid: String
        let outcome: String
        let message: String?
    }
    let results: [Line]
}

// MARK: - Helpers (session auth; the auth routes keep their own copies)

private func jsonResponse<T: Encodable>(_ value: T, status: HTTPResponse.Status = .ok) -> Response {
    let data = (try? JSONEncoder().encode(value)) ?? Data()
    return Response(status: status, headers: [.contentType: "application/json"], body: .init(byteBuffer: ByteBuffer(bytes: data)))
}

private func jsonError(_ status: HTTPResponse.Status, _ code: String, _ message: String) -> Response {
    jsonResponse(ErrorBody(error: .init(code: code, message: message)), status: status)
}

private func decodeBody<T: Decodable>(_ request: Request, as type: T.Type = T.self) async throws -> T {
    let buffer = try await request.body.collect(upTo: 1024 * 1024)
    do {
        return try JSONDecoder().decode(T.self, from: Data(buffer.readableBytesView))
    } catch {
        throw HTTPError(.badRequest, message: "リクエストの形式が正しくありません")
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

/// The client IP for this request (docs/spec.md §4): X-Forwarded-For is
/// adopted only when the direct peer is Caddy's container. See
/// `ClientAddress.resolve`.
private func clientIP(_ request: Request, context: AppRequestContext) -> String {
    ClientAddress.resolve(
        peerAddress: context.peerAddress,
        forwardedFor: request.headers[forwardedForFieldName]
    )
}

private struct AuthedAdmin {
    let user: UserRecord
    let session: SessionRecord
}

private func requireAdmin(_ request: Request, context: AppContext) async throws -> AuthedAdmin {
    guard let auth = context.auth else {
        throw HTTPError(.serviceUnavailable, message: "認証が設定されていません")
    }
    let cookies = requestCookies(request)
    guard let raw = cookies[SessionRepository.sessionCookieName],
          let (user, session) = try await auth.authenticateSession(rawID: raw)
    else {
        throw HTTPError(.unauthorized, message: "ログインが必要です")
    }
    guard user.isAdmin else {
        throw HTTPError(.forbidden, message: "管理者権限が必要です")
    }
    return AuthedAdmin(user: user, session: session)
}

private func checkCSRF(_ request: Request, session: SessionRecord, config: AppConfig) throws {
    if let origin = request.headers[.origin] {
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

// MARK: - Routes

func registerAppRoutes(router: Router<AppRequestContext>, context: AppContext, logger: Logger) {
    let apps = AppRepository(db: context.db)
    let releases = ReleaseRepository(db: context.db)
    let devices = DeviceRepository(db: context.db)

    // MARK: Apps (admin session)

    router.get("api/apps") { request, _ -> Response in
        _ = try await requireAdmin(request, context: context)
        return jsonResponse(try await apps.list().map(AppResponse.init))
    }

    router.post("api/apps") { request, ctx -> Response in
        let admin = try await requireAdmin(request, context: context)
        try checkCSRF(request, session: admin.session, config: context.config)
        let body: CreateAppRequest = try await decodeBody(request)
        guard !body.name.isEmpty, ["ios", "android", "desktop"].contains(body.platform) else {
            return jsonError(.badRequest, "bad_request", "入力内容が正しくありません")
        }
        let app = try await apps.create(name: body.name, platform: body.platform, bundleID: body.bundle_id)
        try await context.audit.record(
            actor: .user(admin.user.id), action: "app.created",
            targetType: "app", targetId: app.id, ipAddress: clientIP(request, context: ctx)
        )
        return jsonResponse(AppResponse(app), status: .created)
    }

    router.get("api/apps/:id") { request, ctx -> Response in
        _ = try await requireAdmin(request, context: context)
        guard let id = ctx.parameters.get("id", as: Int.self),
              let app = try await apps.findByID(id)
        else {
            return jsonError(.notFound, "not_found", "アプリが見つかりません")
        }
        return jsonResponse(AppResponse(app))
    }

    router.patch("api/apps/:id") { request, ctx -> Response in
        let admin = try await requireAdmin(request, context: context)
        try checkCSRF(request, session: admin.session, config: context.config)
        guard let id = ctx.parameters.get("id", as: Int.self),
              try await apps.findByID(id) != nil
        else {
            return jsonError(.notFound, "not_found", "アプリが見つかりません")
        }
        let body: UpdateAppRequest = try await decodeBody(request)
        if let platform = body.platform, !["ios", "android", "desktop"].contains(platform) {
            return jsonError(.badRequest, "bad_request", "プラットフォームが正しくありません")
        }
        if let name = body.name, name.isEmpty {
            return jsonError(.badRequest, "bad_request", "名前が空です")
        }
        let app = try await apps.update(id: id, name: body.name, platform: body.platform, bundleID: body.bundle_id)
        var appChanges: [String: String] = [:]
        if let name = body.name { appChanges["name"] = name }
        if let platform = body.platform { appChanges["platform"] = platform }
        if let bundleID = body.bundle_id {
            appChanges["bundle_id"] = bundleID ?? "(cleared)"
        }
        try await context.audit.record(
            actor: .user(admin.user.id), action: "app.updated",
            targetType: "app", targetId: id, ipAddress: clientIP(request, context: ctx),
            detailsJSON: AuditDetails.json(appChanges)
        )
        return jsonResponse(AppResponse(app!))
    }

    router.get("api/apps/:id/releases") { request, ctx -> Response in
        _ = try await requireAdmin(request, context: context)
        guard let id = ctx.parameters.get("id", as: Int.self),
              try await apps.findByID(id) != nil
        else {
            return jsonError(.notFound, "not_found", "アプリが見つかりません")
        }
        var response: [ReleaseResponse] = []
        for release in try await releases.list(appID: id) {
            response.append(ReleaseResponse(release, artifacts: try await releases.artifacts(releaseID: release.id)))
        }
        return jsonResponse(response)
    }

    // MARK: Upload (API token)

    router.post("api/apps/:id/releases") { request, ctx -> Response in
        guard let id = ctx.parameters.get("id", as: Int.self) else {
            return jsonError(.notFound, "not_found", "アプリが見つかりません")
        }
        // Authentication comes first: without a valid token the response
        // must not reveal whether the app exists (404 vs 401).
        guard let authorization = request.headers[.authorization],
              authorization.hasPrefix("Bearer ")
        else {
            return jsonError(.unauthorized, "unauthorized", "APIトークンが必要です")
        }
        let tokenValue = String(authorization.dropFirst("Bearer ".count))
        let tokenRepository = APITokenRepository(db: context.db)
        guard let token = try await tokenRepository.authenticate(value: tokenValue) else {
            return jsonError(.unauthorized, "unauthorized", "APIトークンが無効です")
        }
        guard let app = try await apps.findByID(id) else {
            return jsonError(.notFound, "not_found", "アプリが見つかりません")
        }
        guard token.kind == "upload", token.appID == app.id else {
            return jsonError(.forbidden, "forbidden", "このトークンではこのアプリにアップロードできません")
        }
        let service = UploadService(context: context, logger: logger)
        let (release, artifacts) = try await service.handleUpload(
            request: request, app: app, token: token, clientIP: clientIP(request, context: ctx)
        )
        return jsonResponse(ReleaseResponse(release, artifacts: artifacts), status: .created)
    }

    // MARK: Release editing (admin session)

    router.patch("api/releases/:id") { request, ctx -> Response in
        let admin = try await requireAdmin(request, context: context)
        try checkCSRF(request, session: admin.session, config: context.config)
        guard let id = ctx.parameters.get("id", as: Int.self),
              try await releases.findByID(id) != nil
        else {
            return jsonError(.notFound, "not_found", "リリースが見つかりません")
        }
        let body: UpdateReleaseRequest = try await decodeBody(request)
        if let status = body.status, status != "active", status != "disabled" {
            return jsonError(.badRequest, "bad_request", "ステータスが正しくありません")
        }
        let release = try await releases.update(
            id: id, releaseNotes: body.release_notes, status: body.status, isProtected: body.is_protected
        )
        var releaseChanges: [String: String] = [:]
        if let status = body.status { releaseChanges["status"] = status }
        if let notes = body.release_notes {
            releaseChanges["release_notes"] = notes == nil ? "(cleared)" : "(changed)"
        }
        if let isProtected = body.is_protected { releaseChanges["is_protected"] = isProtected ? "true" : "false" }
        try await context.audit.record(
            actor: .user(admin.user.id), action: "release.updated",
            targetType: "release", targetId: id, ipAddress: clientIP(request, context: ctx),
            detailsJSON: AuditDetails.json(releaseChanges)
        )
        return jsonResponse(ReleaseResponse(release!, artifacts: try await releases.artifacts(releaseID: id)))
    }

    // MARK: Devices (admin session)

    router.get("api/devices") { request, _ -> Response in
        _ = try await requireAdmin(request, context: context)
        let status = request.uri.queryParameters.get("status")
        if let status, status != "active", status != "pending" {
            return jsonError(.badRequest, "bad_request", "ステータスが正しくありません")
        }
        return jsonResponse(try await devices.list(status: status).map(DeviceResponse.init))
    }

    router.post("api/devices") { request, ctx -> Response in
        let admin = try await requireAdmin(request, context: context)
        try checkCSRF(request, session: admin.session, config: context.config)

        if let contentType = request.headers[.contentType], contentType.lowercased().hasPrefix("text/csv") {
            // CSV bulk import.
            let buffer = try await request.body.collect(upTo: 16 * 1024 * 1024)
            let text = String(decoding: buffer.readableBytesView, as: UTF8.self)
            var results: [CSVImportResponse.Line] = []
            var registered = 0
            var pending = 0
            for row in DeviceCSV.parse(text) {
                if let error = row.error {
                    results.append(.init(line: row.line, udid: row.udid, outcome: "error", message: error))
                    continue
                }
                if let userID = row.userID, try await UserRepository(db: context.db).findByID(userID) == nil {
                    results.append(.init(line: row.line, udid: row.udid, outcome: "error", message: "ユーザーが存在しません"))
                    continue
                }
                switch try await devices.register(userID: row.userID, udid: row.udid, product: row.product, osVersion: row.osVersion) {
                case .registered:
                    registered += 1
                    results.append(.init(line: row.line, udid: DeviceRepository.normalizeUDID(row.udid), outcome: "registered", message: nil))
                case .pending:
                    pending += 1
                    results.append(.init(line: row.line, udid: DeviceRepository.normalizeUDID(row.udid), outcome: "pending", message: nil))
                }
            }
            try await context.audit.record(
                actor: .user(admin.user.id), action: "device.csv_imported",
                ipAddress: clientIP(request, context: ctx),
                detailsJSON: AuditDetails.json(["registered": registered, "pending": pending])
            )
            return jsonResponse(CSVImportResponse(results: results))
        }

        let body: CreateDeviceRequest = try await decodeBody(request)
        guard DeviceRepository.isValidUDID(body.udid) else {
            return jsonError(.badRequest, "bad_request", "UDID の形式が正しくありません")
        }
        if let userID = body.user_id, try await UserRepository(db: context.db).findByID(userID) == nil {
            return jsonError(.badRequest, "bad_request", "ユーザーが存在しません")
        }
        switch try await devices.register(userID: body.user_id, udid: body.udid, product: body.product, osVersion: body.os_version) {
        case .registered(let device):
            try await context.audit.record(
                actor: .user(admin.user.id), action: "device.registered",
                targetType: "device", targetId: device.id, ipAddress: clientIP(request, context: ctx)
            )
            return jsonResponse(DeviceResponse(device), status: .created)
        case .pending(let device):
            try await context.audit.record(
                actor: .user(admin.user.id), action: "device.registration_pending",
                targetType: "device", targetId: device.id, ipAddress: clientIP(request, context: ctx)
            )
            return jsonResponse(DeviceResponse(device), status: .created)
        }
    }

    router.patch("api/devices/:id") { request, ctx -> Response in
        let admin = try await requireAdmin(request, context: context)
        try checkCSRF(request, session: admin.session, config: context.config)
        guard let id = ctx.parameters.get("id", as: Int.self),
              let device = try await devices.findByID(id)
        else {
            return jsonError(.notFound, "not_found", "端末が見つかりません")
        }
        let body: UpdateDeviceRequest = try await decodeBody(request)

        if let action = body.action {
            guard device.status == "pending" else {
                return jsonError(.badRequest, "bad_request", "保留中の登録ではありません")
            }
            switch action {
            case "approve":
                let updated = try await devices.approve(id: id)
                try await context.audit.record(
                    actor: .user(admin.user.id), action: "device.registration_approved",
                    targetType: "device", targetId: id, ipAddress: clientIP(request, context: ctx)
                )
                return jsonResponse(DeviceResponse(updated ?? device))
            case "reject":
                _ = try await devices.reject(id: id)
                try await context.audit.record(
                    actor: .user(admin.user.id), action: "device.registration_rejected",
                    targetType: "device", targetId: id, ipAddress: clientIP(request, context: ctx)
                )
                return jsonResponse(StatusResponse(status: "rejected"))
            default:
                return jsonError(.badRequest, "bad_request", "操作が正しくありません")
            }
        }

        if let status = body.apple_registration_status, status != "registered", status != "unregistered" {
            return jsonError(.badRequest, "bad_request", "Apple登録状態が正しくありません")
        }
        if let userID = body.user_id, try await UserRepository(db: context.db).findByID(userID) == nil {
            return jsonError(.badRequest, "bad_request", "ユーザーが存在しません")
        }
        let updated = try await devices.update(
            id: id,
            appleRegistrationStatus: body.apple_registration_status,
            userID: body.user_id.map { Optional($0) }
        )
        var deviceChanges: [String: String] = [:]
        if let status = body.apple_registration_status { deviceChanges["apple_registration_status"] = status }
        if let userID = body.user_id { deviceChanges["user_id"] = String(userID) }
        try await context.audit.record(
            actor: .user(admin.user.id), action: "device.updated",
            targetType: "device", targetId: id, ipAddress: clientIP(request, context: ctx),
            detailsJSON: AuditDetails.json(deviceChanges)
        )
        return jsonResponse(DeviceResponse(updated ?? device))
    }
}

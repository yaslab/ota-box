import Foundation
import HTTPTypes
import Hummingbird
import Logging
import NIOCore

// Routes for apps, releases, uploads and devices (step 4,
// docs/spec.md §6.1). App/release/device management requires an admin
// session; uploads require an API token (Bearer) scoped to the app,
// or an admin session from the Web UI.

/// JSON bodies here are small, but release notes may be long.
private let jsonBodyLimit = 1024 * 1024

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
            bundle_id =
                try container.decodeNil(forKey: .bundle_id)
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
            release_notes =
                try container.decodeNil(forKey: .release_notes)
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

private struct AppResponse: Encodable {
    let id: Int
    let name: String
    let platform: String
    let bundle_id: String?
    let created_at: String
    let updated_at: String

    init(_ app: AppRecord) {
        id = app.id
        name = app.name
        platform = app.platform
        bundle_id = app.bundleID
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
    let icon_path: String?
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
        icon_path = release.iconPath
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

/// Why `bundleID` cannot be used for an app on `platform`, or nil. iOS
/// and Android apps need a bundle ID / package name: the upload compares
/// the extracted one against it (docs/spec.md §6.1).
private func bundleIDProblem(platform: String, bundleID: String?) -> String? {
    guard platform == "ios" || platform == "android" else { return nil }
    guard let bundleID, !bundleID.trimmingCharacters(in: .whitespaces).isEmpty else {
        return "iOS / Android のアプリには bundle_id（パッケージ名）が必要です"
    }
    return nil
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
        let body: CreateAppRequest = try await decodeBody(request, limit: jsonBodyLimit)
        guard !body.name.isEmpty, ["ios", "android", "desktop"].contains(body.platform) else {
            return jsonError(.badRequest, "bad_request", "入力内容が正しくありません")
        }
        if let message = bundleIDProblem(platform: body.platform, bundleID: body.bundle_id) {
            return jsonError(.badRequest, "bad_request", message)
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
            let current = try await apps.findByID(id)
        else {
            return jsonError(.notFound, "not_found", "アプリが見つかりません")
        }
        let body: UpdateAppRequest = try await decodeBody(request, limit: jsonBodyLimit)
        if let platform = body.platform, !["ios", "android", "desktop"].contains(platform) {
            return jsonError(.badRequest, "bad_request", "プラットフォームが正しくありません")
        }
        if let name = body.name, name.isEmpty {
            return jsonError(.badRequest, "bad_request", "名前が空です")
        }
        // Once an app has a release, its platform is fixed: the existing
        // releases' kinds would no longer match the app (docs/spec.md
        // §6.1). The repository re-checks this in the UPDATE itself.
        let platformChangeMessage = "リリースがあるアプリのプラットフォームは変更できません"
        if let platform = body.platform, platform != current.platform,
            try await apps.hasReleases(appID: id)
        {
            return jsonError(.conflict, "conflict", platformChangeMessage)
        }
        // Validate the app as it will be after the change: switching an
        // app to iOS/Android needs a bundle ID too, not only clearing one.
        if let message = bundleIDProblem(
            platform: body.platform ?? current.platform,
            bundleID: body.bundle_id ?? current.bundleID
        ) {
            return jsonError(.badRequest, "bad_request", message)
        }
        guard
            let app = try await apps.update(
                id: id, name: body.name, platform: body.platform, bundleID: body.bundle_id
            )
        else {
            return jsonError(.notFound, "not_found", "アプリが見つかりません")
        }
        if let platform = body.platform, app.platform != platform {
            return jsonError(.conflict, "conflict", platformChangeMessage)
        }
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
        return jsonResponse(AppResponse(app))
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

    // MARK: Upload (API token, or admin session from the Web UI)

    router.post("api/apps/:id/releases") { request, ctx -> Response in
        guard let id = ctx.parameters.get("id", as: Int.self) else {
            return jsonError(.notFound, "not_found", "アプリが見つかりません")
        }
        let service = UploadService(context: context, logger: logger)
        if let authorization = request.headers[.authorization],
            authorization.hasPrefix("Bearer ")
        {
            // CI upload. Authentication comes first: without a valid
            // token the response must not reveal whether the app exists
            // (404 vs 401).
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
            let (release, artifacts) = try await service.handleUpload(
                request: request, app: app, actor: .apiToken(token),
                clientIP: clientIP(request, context: ctx)
            )
            return jsonResponse(ReleaseResponse(release, artifacts: artifacts), status: .created)
        }
        // Admin upload from the Web UI (docs/spec.md §7): an admin
        // session plus the usual CSRF check. A request with neither a
        // Bearer token nor a session is simply unauthorized.
        let admin: Authed
        do {
            admin = try await requireAdmin(request, context: context)
        } catch let error as HTTPError where error.status == .unauthorized {
            return jsonError(.unauthorized, "unauthorized", "APIトークンまたは管理者ログインが必要です")
        }
        try checkCSRF(request, session: admin.session, config: context.config)
        guard let app = try await apps.findByID(id) else {
            return jsonError(.notFound, "not_found", "アプリが見つかりません")
        }
        let (release, artifacts) = try await service.handleUpload(
            request: request, app: app, actor: .user(admin.user),
            clientIP: clientIP(request, context: ctx)
        )
        return jsonResponse(ReleaseResponse(release, artifacts: artifacts), status: .created)
    }

    // MARK: Release editing (admin session)

    router.patch("api/releases/:id") { request, ctx -> Response in
        let admin = try await requireAdmin(request, context: context)
        try checkCSRF(request, session: admin.session, config: context.config)
        guard let id = ctx.parameters.get("id", as: Int.self),
            let current = try await releases.findByID(id)
        else {
            return jsonError(.notFound, "not_found", "リリースが見つかりません")
        }
        let body: UpdateReleaseRequest = try await decodeBody(request, limit: jsonBodyLimit)
        if let status = body.status, status != "active", status != "disabled" {
            return jsonError(.badRequest, "bad_request", "ステータスが正しくありません")
        }
        // A deleted release has no files left (docs/spec.md §6.1, §10):
        // making it active again would publish a release that cannot be
        // downloaded. The repository re-checks this in the UPDATE itself,
        // in case the retention job deletes the release meanwhile.
        let deletedMessage = "削除済みのリリースは有効/無効を切り替えられません"
        if body.status != nil, current.status == "deleted" {
            return jsonError(.conflict, "conflict", deletedMessage)
        }
        guard
            let release = try await releases.update(
                id: id, releaseNotes: body.release_notes, status: body.status, isProtected: body.is_protected
            )
        else {
            return jsonError(.notFound, "not_found", "リリースが見つかりません")
        }
        if let status = body.status, release.status != status {
            return jsonError(.conflict, "conflict", deletedMessage)
        }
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
        return jsonResponse(ReleaseResponse(release, artifacts: try await releases.artifacts(releaseID: id)))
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
            var existing = 0
            for row in DeviceCSV.parse(text) {
                if let error = row.error {
                    results.append(.init(line: row.line, udid: row.udid, outcome: "error", message: error))
                    continue
                }
                guard let userID = row.userID else {
                    // DeviceCSV.parse already reports this as a row error;
                    // keep the route safe if that ever changes.
                    results.append(.init(line: row.line, udid: row.udid, outcome: "error", message: "user_id が必要です"))
                    continue
                }
                if try await UserRepository(db: context.db).findByID(userID) == nil {
                    results.append(.init(line: row.line, udid: row.udid, outcome: "error", message: "ユーザーが存在しません"))
                    continue
                }
                switch try await devices.register(userID: userID, udid: row.udid, product: row.product, osVersion: row.osVersion) {
                case .registered:
                    registered += 1
                    results.append(.init(line: row.line, udid: DeviceRepository.normalizeUDID(row.udid), outcome: "registered", message: nil))
                case .pending:
                    pending += 1
                    results.append(.init(line: row.line, udid: DeviceRepository.normalizeUDID(row.udid), outcome: "pending", message: nil))
                case .existing, .existingPending:
                    existing += 1
                    results.append(.init(line: row.line, udid: DeviceRepository.normalizeUDID(row.udid), outcome: "existing", message: nil))
                }
            }
            try await context.audit.record(
                actor: .user(admin.user.id), action: "device.csv_imported",
                ipAddress: clientIP(request, context: ctx),
                detailsJSON: AuditDetails.json(["registered": registered, "pending": pending, "existing": existing])
            )
            return jsonResponse(CSVImportResponse(results: results))
        }

        let body: CreateDeviceRequest = try await decodeBody(request, limit: jsonBodyLimit)
        guard DeviceRepository.isValidUDID(body.udid) else {
            return jsonError(.badRequest, "bad_request", "UDID の形式が正しくありません")
        }
        // The owner is required (docs/spec.md §6.1): an ownerless device
        // would not show up in the per-user device checks.
        guard let userID = body.user_id else {
            return jsonError(.badRequest, "bad_request", "user_id が必要です")
        }
        if try await UserRepository(db: context.db).findByID(userID) == nil {
            return jsonError(.badRequest, "bad_request", "ユーザーが存在しません")
        }
        switch try await devices.register(userID: userID, udid: body.udid, product: body.product, osVersion: body.os_version) {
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
        case .existing(let device), .existingPending(let device):
            // Nothing was created, so this is not a new registration:
            // return the existing row without an audit entry.
            return jsonResponse(DeviceResponse(device))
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
        let body: UpdateDeviceRequest = try await decodeBody(request, limit: jsonBodyLimit)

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

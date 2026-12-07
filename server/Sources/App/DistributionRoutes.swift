import Foundation
import HTTPTypes
import Hummingbird
import Logging
import NIOCore

// Routes for distribution pages and file delivery (step 5,
// docs/spec.md §6.1, §6.2). Page management requires an admin session.
// The distribution data and the Android / desktop downloads require a
// session of a user allowed to view the page (admins may view every
// page). The iOS manifest / IPA / icon endpoints take no session: they
// are authorized by the signed download token in the path, because iOS
// fetches them outside the browser session.
//
// File bodies are not streamed by this process. After authorization the
// API answers with an X-Accel-Redirect header naming the file inside
// the builds directory, and Caddy serves it with file_server
// (docs/spec.md §6.2, docs/design/infrastructure.md).

private let jsonBodyLimit = 1024 * 1024

// MARK: - Request/response shapes

private struct CreatePageRequest: Decodable {
    let app_id: Int
    let name: String
    let release_mode: String?
    let pinned_release_id: Int?
    let expires_at: String?
    let user_ids: [Int]?
}

private struct UpdatePageRequest: Decodable {
    let name: String?
    let release_mode: String?
    /// Double optionals, decoded by hand: an absent key means "keep the
    /// current value", an explicit null means "clear it".
    let pinned_release_id: Int??
    let expires_at: String??
    let user_ids: [Int]?

    private enum CodingKeys: String, CodingKey {
        case name, release_mode, pinned_release_id, expires_at, user_ids
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        name = try container.decodeIfPresent(String.self, forKey: .name)
        release_mode = try container.decodeIfPresent(String.self, forKey: .release_mode)
        if container.contains(.pinned_release_id) {
            pinned_release_id = try container.decodeNil(forKey: .pinned_release_id)
                ? .some(nil)
                : .some(try container.decode(Int.self, forKey: .pinned_release_id))
        } else {
            pinned_release_id = nil
        }
        if container.contains(.expires_at) {
            expires_at = try container.decodeNil(forKey: .expires_at)
                ? .some(nil)
                : .some(try container.decode(String.self, forKey: .expires_at))
        } else {
            expires_at = nil
        }
        user_ids = try container.decodeIfPresent([Int].self, forKey: .user_ids)
    }
}

private struct PageResponse: Encodable {
    let id: Int
    let app_id: Int
    let name: String
    let status: String
    let expires_at: String?
    let release_mode: String
    let pinned_release_id: Int?
    let user_ids: [Int]
    let created_at: String
    let updated_at: String
    /// The page token itself, returned only when it is issued (creation
    /// and rotation). Only its hash is stored, so it cannot be shown
    /// again later.
    let page_token: String?
    let page_url: String?

    init(_ page: DistributionPageRecord, pageToken: String? = nil, publicBaseURL: String? = nil) {
        id = page.id
        app_id = page.appID
        name = page.name
        status = page.status
        expires_at = page.expiresAt
        release_mode = page.releaseMode
        pinned_release_id = page.pinnedReleaseID
        user_ids = page.userIDs
        created_at = page.createdAt
        updated_at = page.updatedAt
        page_token = pageToken
        page_url = pageToken.flatMap { token in
            publicBaseURL.map { "\(trimmedBaseURL($0))/d/\(token)" }
        }
    }
}

private struct DistributionAppResponse: Encodable {
    let id: Int
    let name: String
    let platform: String
    let bundle_id: String?

    init(_ app: AppRecord) {
        id = app.id
        name = app.name
        platform = app.platform
        bundle_id = app.bundleID
    }
}

private struct DistributionArtifactResponse: Encodable {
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
    /// Session-authorized download path (Android / desktop). Null for
    /// iOS, which is installed through the manifest instead, and when
    /// the release is not active.
    let download_url: String?
    /// iOS only: the manifest URL and the itms-services install URL.
    let manifest_url: String?
    let install_url: String?

    init(
        _ artifact: ArtifactRecord,
        downloadURL: String?, manifestURL: String?, installURL: String?
    ) {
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
        download_url = downloadURL
        manifest_url = manifestURL
        install_url = installURL
    }
}

private struct DistributionReleaseResponse: Encodable {
    let id: Int
    let app_id: Int
    let version: String
    let build_number: String
    let release_notes: String?
    let status: String
    let is_protected: Bool
    let created_at: String
    let download_available: Bool
    let artifacts: [DistributionArtifactResponse]
}

private struct DeviceCompatibilityResponse: Encodable {
    struct Device: Encodable {
        let id: Int
        let product: String?
        let os_version: String?
        let included: Bool
    }
    let status: String
    let devices: [Device]

    init(_ compatibility: DeviceCompatibility) {
        status = compatibility.status
        devices = compatibility.devices.map {
            Device(id: $0.id, product: $0.product, os_version: $0.osVersion, included: $0.included)
        }
    }
}

private struct DistributionResponse: Encodable {
    let page: PageResponse
    let app: DistributionAppResponse
    let release: DistributionReleaseResponse?
    let history: [DistributionReleaseResponse]
    let icon_url: String
    let device_compatibility: DeviceCompatibilityResponse
}

private struct HomePageResponse: Encodable {
    let page: PageResponse
    let app: DistributionAppResponse
    let release: DistributionReleaseResponse?
    let icon_url: String
    let distribution_url: String
}

private struct HomeResponse: Encodable {
    struct User: Encodable {
        let id: Int
        let name: String
        let email: String
        let role: String
    }
    let user: User
    let csrf_token: String
    let pages: [HomePageResponse]
}

// MARK: - Helpers

private func trimmedBaseURL(_ baseURL: String) -> String {
    var result = baseURL
    while result.hasSuffix("/") { result.removeLast() }
    return result
}

private func deduped(_ ids: [Int]) -> [Int] {
    var seen: Set<Int> = []
    return ids.filter { seen.insert($0).inserted }
}

/// Validates an optional expiry timestamp. Returns the normalized
/// timestamp string, or nil when `raw` is nil. Throws a 400 for a
/// malformed or already-past expiry.
private func validatedExpiry(_ raw: String?) throws -> String? {
    guard let raw else { return nil }
    guard let date = Timestamp.parse(raw), date > Date() else {
        throw HTTPError(.badRequest, message: "有効期限が正しくありません")
    }
    return Timestamp.format(date)
}

/// Resolves the final (releaseMode, pinnedReleaseID) for page creation
/// and update, rejecting contradictory combinations.
private func resolvedReleaseTarget(
    mode: String?, pinnedReleaseID: Int??, current: DistributionPageRecord?
) throws -> (mode: String, pinnedReleaseID: Int?) {
    if let mode, mode != "latest", mode != "pinned" {
        throw HTTPError(.badRequest, message: "対象リリースの指定が正しくありません")
    }
    let finalMode: String
    if let mode {
        finalMode = mode
    } else if let pinnedReleaseID {
        // Naming a pinned release (or clearing it) implies the mode.
        finalMode = pinnedReleaseID == nil ? "latest" : "pinned"
    } else {
        finalMode = current?.releaseMode ?? "latest"
    }
    if finalMode == "latest" {
        if let pinnedReleaseID, pinnedReleaseID != nil {
            throw HTTPError(.badRequest, message: "最新固定のページには対象リリースを指定できません")
        }
        return ("latest", nil)
    }
    let finalPinned: Int?
    if let pinnedReleaseID {
        finalPinned = pinnedReleaseID
    } else {
        finalPinned = current?.pinnedReleaseID
    }
    guard let finalPinned else {
        throw HTTPError(.badRequest, message: "特定リビジョン固定のページには対象リリースが必要です")
    }
    return ("pinned", finalPinned)
}

private func pageAuditDetails(
    appID: Int, releaseMode: String, pinnedReleaseID: Int?, userIDs: [Int]?
) -> String? {
    var details: [String: String] = [
        "app_id": String(appID),
        "release_mode": releaseMode,
    ]
    if let pinnedReleaseID {
        details["pinned_release_id"] = String(pinnedReleaseID)
    }
    if let userIDs {
        details["user_ids"] = userIDs.map(String.init).joined(separator: ",")
    }
    return AuditDetails.json(details)
}

/// Percent-encodes one path segment for the X-Accel-Redirect header.
/// Storage names come from uploaded file names and may contain spaces,
/// `#`, `%` or non-ASCII characters; Caddy decodes the rewritten URI
/// path before opening the file.
private func encodedPathSegment(_ segment: String) -> String {
    var allowed = CharacterSet.alphanumerics
    allowed.insert(charactersIn: "-._~")
    return segment.addingPercentEncoding(withAllowedCharacters: allowed) ?? segment
}

/// The X-Accel-Redirect value for a file inside the builds directory,
/// or nil when the stored path would escape it. Stored paths are
/// written by the upload flow, but they are checked again here so a
/// corrupt row cannot make Caddy serve files outside the builds
/// directory.
func accelRedirectPath(buildsDir: String, storagePath: String) -> String? {
    guard !storagePath.isEmpty, !storagePath.hasPrefix("/") else { return nil }
    let components = storagePath.split(separator: "/", omittingEmptySubsequences: false)
    guard components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { return nil }
    let absolute = (buildsDir as NSString).appendingPathComponent(storagePath)
    let standardizedBuilds = (buildsDir as NSString).standardizingPath
    let standardized = (absolute as NSString).standardizingPath
    guard standardized.hasPrefix(standardizedBuilds + "/") else { return nil }
    return "/" + components.map { encodedPathSegment(String($0)) }.joined(separator: "/")
}

private func fileExists(buildsDir: String, storagePath: String) -> Bool {
    guard accelRedirectPath(buildsDir: buildsDir, storagePath: storagePath) != nil else {
        return false
    }
    let absolute = (buildsDir as NSString).appendingPathComponent(storagePath)
    var isDirectory: ObjCBool = false
    return FileManager.default.fileExists(atPath: absolute, isDirectory: &isDirectory)
        && !isDirectory.boolValue
}

/// Content-Disposition with an ASCII fallback name plus the RFC 5987
/// UTF-8 form, so non-ASCII file names survive.
func contentDisposition(fileName: String) -> String {
    let fallback = fileName.unicodeScalars.map { scalar -> Character in
        if scalar.isASCII, scalar.value >= 0x20, scalar.value != 0x7F,
           scalar != "\"", scalar != "\\" {
            return Character(scalar)
        }
        return "_"
    }
    var allowed = CharacterSet.alphanumerics
    allowed.insert(charactersIn: "!#$&+-.^_`|~")
    let encoded = fileName.addingPercentEncoding(withAllowedCharacters: allowed) ?? "file"
    return "attachment; filename=\"\(String(fallback))\"; filename*=UTF-8''\(encoded)"
}

/// The response that hands file delivery to Caddy: no body, just the
/// headers Caddy needs (docs/design/infrastructure.md). Without Caddy
/// in front (local development) this returns an empty body; production
/// always runs behind Caddy.
private func accelResponse(
    buildsDir: String, storagePath: String,
    contentType: String, fileName: String
) -> Response? {
    guard let redirect = accelRedirectPath(buildsDir: buildsDir, storagePath: storagePath) else {
        return nil
    }
    var headers: HTTPFields = [.contentType: contentType]
    headers.append(HTTPField(
        name: HTTPField.Name("Cache-Control")!, value: "private, no-store"
    ))
    headers.append(HTTPField(
        name: HTTPField.Name("X-Accel-Redirect")!, value: redirect
    ))
    headers.append(HTTPField(
        name: HTTPField.Name("Content-Disposition")!,
        value: contentDisposition(fileName: fileName)
    ))
    return Response(status: .ok, headers: headers, body: .init(byteBuffer: ByteBuffer()))
}

private func fallbackIconResponse(cacheControl: String) -> Response {
    guard let data = FallbackIcon.data() else {
        return jsonError(.internalServerError, "internal_error", "代替画像を読み込めません")
    }
    var headers: HTTPFields = [.contentType: "image/png"]
    headers.append(HTTPField(
        name: HTTPField.Name("Cache-Control")!, value: cacheControl
    ))
    headers.append(HTTPField(
        name: HTTPField.Name("Content-Disposition")!,
        value: contentDisposition(fileName: "icon.png")
    ))
    return Response(
        status: .ok, headers: headers,
        body: .init(byteBuffer: ByteBuffer(bytes: data))
    )
}

private func manifestHeaders() -> HTTPFields {
    var headers: HTTPFields = [.contentType: "text/xml; charset=utf-8"]
    headers.append(HTTPField(
        name: HTTPField.Name("Cache-Control")!, value: "private, no-store"
    ))
    return headers
}

/// Whether this request should be recorded as a file fetch. Range
/// requests after the first byte and HEAD requests are part of the
/// same download, not new install attempts.
private func shouldRecordFileFetch(_ request: Request) -> Bool {
    if request.method == .head { return false }
    guard let range = request.headers[.range] else { return true }
    let value = range.trimmingCharacters(in: .whitespaces).lowercased()
    return value.hasPrefix("bytes=0-") || value.hasPrefix("bytes=-")
}

// MARK: - Routes

func registerDistributionRoutes(router: Router<AppRequestContext>, context: AppContext, logger: Logger) {
    let pages = DistributionPageRepository(db: context.db)
    let apps = AppRepository(db: context.db)
    let releases = ReleaseRepository(db: context.db)
    let installEvents = InstallEventRepository(db: context.db)

    // MARK: Page management (admin session)

    router.get("api/pages") { request, _ -> Response in
        _ = try await requireAdmin(request, context: context)
        let appID = request.uri.queryParameters.get("app_id").flatMap(Int.init)
        return jsonResponse(try await pages.list(appID: appID).map { PageResponse($0) })
    }

    router.post("api/pages") { request, ctx -> Response in
        let admin = try await requireAdmin(request, context: context)
        try checkCSRF(request, session: admin.session, config: context.config)
        let body: CreatePageRequest = try await decodeBody(request, limit: jsonBodyLimit)
        let name = body.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else {
            return jsonError(.badRequest, "bad_request", "名前が空です")
        }
        let target = try resolvedReleaseTarget(
            mode: body.release_mode,
            pinnedReleaseID: body.pinned_release_id.map { Optional($0) },
            current: nil
        )
        let expiresAt = try validatedExpiry(body.expires_at)
        let userIDs = deduped(body.user_ids ?? [])
        // 256-bit page token; only its SHA-256 hash is stored
        // (docs/spec.md §8, docs/design/security.md).
        let pageToken = CryptoHelpers.randomToken(byteCount: 32)
        do {
            let page = try await pages.create(
                appID: body.app_id, name: name,
                accessTokenHash: CryptoHelpers.sha256Hex(pageToken),
                expiresAt: expiresAt,
                releaseMode: target.mode, pinnedReleaseID: target.pinnedReleaseID,
                userIDs: userIDs,
                auditRecord: (
                    actor: .user(admin.user.id),
                    ipAddress: clientIP(request, context: ctx),
                    detailsJSON: pageAuditDetails(
                        appID: body.app_id, releaseMode: target.mode,
                        pinnedReleaseID: target.pinnedReleaseID, userIDs: userIDs
                    )
                )
            )
            return jsonResponse(
                PageResponse(page, pageToken: pageToken, publicBaseURL: context.config.publicBaseURL),
                status: .created
            )
        } catch DistributionRepositoryError.invalidReference {
            return jsonError(.badRequest, "bad_request", "アプリ、対象リリース、またはユーザーが存在しません")
        }
    }

    router.get("api/pages/:id") { request, ctx -> Response in
        _ = try await requireAdmin(request, context: context)
        guard let id = ctx.parameters.get("id", as: Int.self),
              let page = try await pages.findByID(id)
        else {
            return jsonError(.notFound, "not_found", "配布ページが見つかりません")
        }
        return jsonResponse(PageResponse(page))
    }

    router.patch("api/pages/:id") { request, ctx -> Response in
        let admin = try await requireAdmin(request, context: context)
        try checkCSRF(request, session: admin.session, config: context.config)
        guard let id = ctx.parameters.get("id", as: Int.self),
              let current = try await pages.findByID(id)
        else {
            return jsonError(.notFound, "not_found", "配布ページが見つかりません")
        }
        let body: UpdatePageRequest = try await decodeBody(request, limit: jsonBodyLimit)
        let name: String
        if let rawName = body.name {
            name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else {
                return jsonError(.badRequest, "bad_request", "名前が空です")
            }
        } else {
            name = current.name
        }
        let target = try resolvedReleaseTarget(
            mode: body.release_mode, pinnedReleaseID: body.pinned_release_id, current: current
        )
        let expiresAt: String?
        if let rawExpiry = body.expires_at {
            expiresAt = try validatedExpiry(rawExpiry)
        } else {
            expiresAt = current.expiresAt
        }
        let userIDs = body.user_ids.map(deduped)
        do {
            guard let page = try await pages.update(
                id: id, name: name, expiresAt: expiresAt,
                releaseMode: target.mode, pinnedReleaseID: target.pinnedReleaseID,
                userIDs: userIDs,
                auditRecord: (
                    actor: .user(admin.user.id),
                    ipAddress: clientIP(request, context: ctx),
                    detailsJSON: pageAuditDetails(
                        appID: current.appID, releaseMode: target.mode,
                        pinnedReleaseID: target.pinnedReleaseID, userIDs: userIDs
                    )
                )
            ) else {
                return jsonError(.notFound, "not_found", "配布ページが見つかりません")
            }
            return jsonResponse(PageResponse(page))
        } catch DistributionRepositoryError.invalidReference {
            return jsonError(.badRequest, "bad_request", "対象リリース、またはユーザーが存在しません")
        } catch DistributionRepositoryError.revoked {
            return jsonError(.conflict, "conflict", "失効した配布ページは変更できません")
        }
    }

    router.post("api/pages/:id/revoke") { request, ctx -> Response in
        let admin = try await requireAdmin(request, context: context)
        try checkCSRF(request, session: admin.session, config: context.config)
        guard let id = ctx.parameters.get("id", as: Int.self),
              let page = try await pages.revoke(
                id: id,
                auditRecord: (
                    actor: .user(admin.user.id),
                    ipAddress: clientIP(request, context: ctx)
                )
              )
        else {
            return jsonError(.notFound, "not_found", "配布ページが見つかりません")
        }
        return jsonResponse(PageResponse(page))
    }

    router.post("api/pages/:id/rotate-token") { request, ctx -> Response in
        let admin = try await requireAdmin(request, context: context)
        try checkCSRF(request, session: admin.session, config: context.config)
        guard let id = ctx.parameters.get("id", as: Int.self) else {
            return jsonError(.notFound, "not_found", "配布ページが見つかりません")
        }
        let pageToken = CryptoHelpers.randomToken(byteCount: 32)
        do {
            guard let page = try await pages.rotateAccessToken(
                id: id,
                accessTokenHash: CryptoHelpers.sha256Hex(pageToken),
                auditRecord: (
                    actor: .user(admin.user.id),
                    ipAddress: clientIP(request, context: ctx)
                )
            ) else {
                return jsonError(.notFound, "not_found", "配布ページが見つかりません")
            }
            return jsonResponse(PageResponse(
                page, pageToken: pageToken, publicBaseURL: context.config.publicBaseURL
            ))
        } catch DistributionRepositoryError.revoked {
            return jsonError(.conflict, "conflict", "失効した配布ページのトークンは再発行できません")
        }
    }

    // MARK: Distribution data (session)

    /// Checks that the signed-in user may view a page. Admins may view
    /// every page (docs/spec.md §6.2).
    @Sendable func checkPageAccess(
        page: DistributionPageRecord, user: UserRecord
    ) async throws -> AppRecord {
        if page.isRevoked || page.isExpired() {
            throw HTTPError(.gone, message: "この配布ページは利用できません")
        }
        if !user.isAdmin {
            guard try await pages.isUserAllowed(pageID: page.id, userID: user.id) else {
                throw HTTPError(.forbidden, message: "この配布ページを閲覧する権限がありません")
            }
        }
        guard let app = try await apps.findByID(page.appID) else {
            throw HTTPError(.notFound, message: "アプリが見つかりません")
        }
        return app
    }

    /// Loads a page by its token and checks access.
    @Sendable func authorizedPage(
        pageToken: String, user: UserRecord
    ) async throws -> (page: DistributionPageRecord, app: AppRecord) {
        guard let page = try await pages.findByAccessTokenHash(
            CryptoHelpers.sha256Hex(pageToken)
        ) else {
            throw HTTPError(.notFound, message: "配布ページが見つかりません")
        }
        return (page, try await checkPageAccess(page: page, user: user))
    }

    /// Loads a page by ID for the home screen. Page tokens are stored
    /// only as hashes, so a signed-in user's home cannot link to the
    /// token URL of an existing page; it links here instead, with the
    /// same session and access checks (docs/spec.md §7).
    @Sendable func authorizedPage(
        pageID: Int, user: UserRecord
    ) async throws -> (page: DistributionPageRecord, app: AppRecord) {
        guard let page = try await pages.findByID(pageID) else {
            throw HTTPError(.notFound, message: "配布ページが見つかりません")
        }
        return (page, try await checkPageAccess(page: page, user: user))
    }

    /// Builds one release entry with its download/install links. The
    /// download token is issued here, at page display time, per user
    /// and release (docs/spec.md §6.2). The links embed this release,
    /// so a newer release uploaded afterwards does not change what
    /// this page installs.
    @Sendable func makeReleaseResponse(
        page: DistributionPageRecord, app: AppRecord,
        release: ReleaseRecord, user: UserRecord, pageToken: String?
    ) async throws -> DistributionReleaseResponse {
        let artifacts = try await releases.artifacts(releaseID: release.id)
        // Links and download tokens are issued only for a release the
        // page may hand out (docs/spec.md §6.2): a pinned page only its
        // pinned release, a latest page any active release of the app.
        let available = release.status == "active" && page.allows(release: release)
        var manifestURL: String?
        var installURL: String?
        if available, app.platform == "ios",
           artifacts.contains(where: { $0.kind == "ios-ipa" }) {
            guard let keys = context.keys else {
                throw HTTPError(.serviceUnavailable, message: "ダウンロードトークンを発行できません")
            }
            let token = try DownloadToken.issue(
                userID: user.id, pageID: page.id, releaseID: release.id, keys: keys
            )
            let baseURL = trimmedBaseURL(context.config.publicBaseURL)
            manifestURL = "\(baseURL)/i/\(token)/manifest.plist"
            let encoded = manifestURL!.addingPercentEncoding(
                withAllowedCharacters: CharacterSet.alphanumerics.union(
                    CharacterSet(charactersIn: "-._~")
                )
            ) ?? manifestURL!
            installURL = "itms-services://?action=download-manifest&url=\(encoded)"
        }
        let artifactResponses = artifacts.map { artifact in
            DistributionArtifactResponse(
                artifact,
                downloadURL: available && app.platform != "ios"
                    ? (pageToken.map {
                        "/d/\($0)/releases/\(release.id)/artifacts/\(artifact.id)"
                    } ?? "/distribution/\(page.id)/releases/\(release.id)/artifacts/\(artifact.id)")
                    : nil,
                manifestURL: artifact.kind == "ios-ipa" ? manifestURL : nil,
                installURL: artifact.kind == "ios-ipa" ? installURL : nil
            )
        }
        return DistributionReleaseResponse(
            id: release.id, app_id: release.appID, version: release.version,
            build_number: release.buildNumber, release_notes: release.releaseNotes,
            status: release.status, is_protected: release.isProtected,
            created_at: release.createdAt, download_available: available,
            artifacts: artifactResponses
        )
    }

    @Sendable func makeDistributionResponse(
        page: DistributionPageRecord, app: AppRecord,
        user: UserRecord, pageToken: String?
    ) async throws -> DistributionResponse {
        let release = try await pages.displayRelease(page: page)
        var releaseResponse: DistributionReleaseResponse?
        var compatibility = DeviceCompatibility(status: "not_applicable", devices: [])
        if let release {
            releaseResponse = try await makeReleaseResponse(
                page: page, app: app, release: release, user: user, pageToken: pageToken
            )
            let artifacts = try await releases.artifacts(releaseID: release.id)
            compatibility = try await DeviceCompatibilityChecker.check(
                db: context.db, userID: user.id, app: app,
                artifact: artifacts.first { $0.kind == "ios-ipa" }
            )
        }
        // Version history: the releases this page may hand out, newest
        // first (docs/spec.md §6.2, §7) — for a pinned page only the
        // pinned release, so a page pinned for customer review never
        // lists (or issues download tokens for) newer internal builds.
        // Links are issued the same way as for the display-target
        // release.
        var history: [DistributionReleaseResponse] = []
        for past in try await releases.list(appID: app.id)
        where past.status == "active" && page.allows(release: past) {
            history.append(try await makeReleaseResponse(
                page: page, app: app, release: past, user: user, pageToken: pageToken
            ))
        }
        let iconURL: String
        if let release {
            iconURL = pageToken.map {
                "/d/\($0)/releases/\(release.id)/icon.png"
            } ?? "/distribution/\(page.id)/releases/\(release.id)/icon.png"
        } else {
            iconURL = "/assets/fallback-icon.png"
        }
        return DistributionResponse(
            page: PageResponse(page),
            app: DistributionAppResponse(app),
            release: releaseResponse,
            history: history,
            icon_url: iconURL,
            device_compatibility: DeviceCompatibilityResponse(compatibility)
        )
    }

    router.get("api/home") { request, _ -> Response in
        let authed = try await requireAuth(request, context: context)
        var homePages: [HomePageResponse] = []
        for page in try await pages.list() {
            if page.isRevoked || page.isExpired() { continue }
            if !authed.user.isAdmin,
               !(try await pages.isUserAllowed(pageID: page.id, userID: authed.user.id)) {
                continue
            }
            guard let app = try await apps.findByID(page.appID) else { continue }
            let release = try await pages.displayRelease(page: page)
            var releaseResponse: DistributionReleaseResponse?
            if let release {
                // No download links on the home screen; they are issued
                // when the distribution page itself is opened.
                releaseResponse = DistributionReleaseResponse(
                    id: release.id, app_id: release.appID, version: release.version,
                    build_number: release.buildNumber, release_notes: release.releaseNotes,
                    status: release.status, is_protected: release.isProtected,
                    created_at: release.createdAt,
                    download_available: release.status == "active", artifacts: []
                )
            }
            homePages.append(HomePageResponse(
                page: PageResponse(page),
                app: DistributionAppResponse(app),
                release: releaseResponse,
                icon_url: release.map {
                    "/distribution/\(page.id)/releases/\($0.id)/icon.png"
                } ?? "/assets/fallback-icon.png",
                distribution_url: "/distribution/\(page.id)"
            ))
        }
        return jsonResponse(HomeResponse(
            user: .init(
                id: authed.user.id, name: authed.user.name,
                email: authed.user.email, role: authed.user.role
            ),
            csrf_token: authed.session.csrfToken,
            pages: homePages
        ))
    }

    router.get("api/distribution-pages/:pageToken") { request, ctx -> Response in
        let authed = try await requireAuth(request, context: context)
        guard let pageToken = ctx.parameters.get("pageToken") else {
            return jsonError(.notFound, "not_found", "配布ページが見つかりません")
        }
        let (page, app) = try await authorizedPage(pageToken: pageToken, user: authed.user)
        return jsonResponse(try await makeDistributionResponse(
            page: page, app: app, user: authed.user, pageToken: pageToken
        ))
    }

    router.get("api/distribution/:pageID") { request, ctx -> Response in
        let authed = try await requireAuth(request, context: context)
        guard let pageID = ctx.parameters.get("pageID", as: Int.self) else {
            return jsonError(.notFound, "not_found", "配布ページが見つかりません")
        }
        let (page, app) = try await authorizedPage(pageID: pageID, user: authed.user)
        return jsonResponse(try await makeDistributionResponse(
            page: page, app: app, user: authed.user, pageToken: nil
        ))
    }

    // MARK: Session-authorized downloads and icon

    // HEAD is registered alongside GET so download managers probing
    // the file get the same authorization (and headers) without being
    // recorded as an install event (shouldRecordFileFetch).
    //
    // The token path (/d/{page_token}/...) and the home screen's ID
    // path (/distribution/{page_id}/...) share this implementation so
    // the "release this page may hand out" rule (docs/spec.md §6.2)
    // cannot drift between them: a pinned page hands out only its
    // pinned release, a latest page any active release of the app.
    @Sendable func sessionDownload(
        request: Request, ctx: AppRequestContext,
        page: DistributionPageRecord, app: AppRecord,
        releaseID: Int, artifactID: Int, user: UserRecord
    ) async throws -> Response {
        // iOS files are delivered through the download-token endpoints;
        // the session path is for Android / desktop (docs/spec.md §6.2).
        guard app.platform != "ios",
              let release = try await releases.findByID(releaseID),
              release.appID == app.id,
              // An inactive release of a latest page falls through to
              // the 409 below, as does the pinned release itself once
              // disabled; a different release of a pinned page is 404.
              page.releaseMode != "pinned" || page.allows(release: release),
              let artifact = try await releases.artifacts(releaseID: releaseID)
                .first(where: { $0.id == artifactID })
        else {
            return jsonError(.notFound, "not_found", "ファイルが見つかりません")
        }
        guard release.status == "active" else {
            return jsonError(.conflict, "conflict", "このリリースは配布されていません")
        }
        guard fileExists(buildsDir: context.config.buildsDir, storagePath: artifact.storagePath),
              let response = accelResponse(
                buildsDir: context.config.buildsDir, storagePath: artifact.storagePath,
                contentType: artifact.contentType, fileName: artifact.fileName
              )
        else {
            return jsonError(.notFound, "not_found", "ファイルが見つかりません")
        }
        if shouldRecordFileFetch(request) {
            try await installEvents.record(
                pageID: page.id, releaseID: release.id, artifactID: artifact.id,
                userID: user.id, userAgent: request.headers[.userAgent],
                ipAddress: clientIP(request, context: ctx), kind: "file"
            )
        }
        return response
    }

    @Sendable func sessionDownloadByToken(
        request: Request, ctx: AppRequestContext
    ) async throws -> Response {
        let authed = try await requireAuth(request, context: context)
        guard let pageToken = ctx.parameters.get("pageToken"),
              let releaseID = ctx.parameters.get("releaseID", as: Int.self),
              let artifactID = ctx.parameters.get("artifactID", as: Int.self)
        else {
            return jsonError(.notFound, "not_found", "ファイルが見つかりません")
        }
        let (page, app) = try await authorizedPage(pageToken: pageToken, user: authed.user)
        return try await sessionDownload(
            request: request, ctx: ctx, page: page, app: app,
            releaseID: releaseID, artifactID: artifactID, user: authed.user
        )
    }
    router.get("d/:pageToken/releases/:releaseID/artifacts/:artifactID", use: sessionDownloadByToken)
    router.head("d/:pageToken/releases/:releaseID/artifacts/:artifactID", use: sessionDownloadByToken)

    @Sendable func sessionDownloadByID(
        request: Request, ctx: AppRequestContext
    ) async throws -> Response {
        let authed = try await requireAuth(request, context: context)
        guard let pageID = ctx.parameters.get("pageID", as: Int.self),
              let releaseID = ctx.parameters.get("releaseID", as: Int.self),
              let artifactID = ctx.parameters.get("artifactID", as: Int.self)
        else {
            return jsonError(.notFound, "not_found", "ファイルが見つかりません")
        }
        let (page, app) = try await authorizedPage(pageID: pageID, user: authed.user)
        return try await sessionDownload(
            request: request, ctx: ctx, page: page, app: app,
            releaseID: releaseID, artifactID: artifactID, user: authed.user
        )
    }
    router.get(
        "distribution/:pageID/releases/:releaseID/artifacts/:artifactID",
        use: sessionDownloadByID
    )
    router.head(
        "distribution/:pageID/releases/:releaseID/artifacts/:artifactID",
        use: sessionDownloadByID
    )

    /// The icon of one release, shared by the token and ID paths. The
    /// icon follows the same rule as downloads (docs/spec.md §6.2): a
    /// pinned page only its pinned release, a latest page any active
    /// release of the app, so an icon URL issued before a newer
    /// release was uploaded keeps working. A release the page may not
    /// hand out, or one without an extracted icon, gets the fallback
    /// image, not a 404 and not another release's icon.
    @Sendable func sessionIcon(
        page: DistributionPageRecord, app: AppRecord, releaseID: Int
    ) async throws -> Response {
        guard let release = try await releases.findByID(releaseID),
              release.appID == app.id,
              // allows() leaves the active check of a pinned release
              // to the caller; an icon is only handed out for an
              // active release, so a disabled pinned release gets
              // the fallback image (docs/design/api/api.md).
              release.status == "active",
              page.allows(release: release)
        else {
            return fallbackIconResponse(cacheControl: "private, no-store")
        }
        if let iconPath = release.iconPath,
           fileExists(buildsDir: context.config.buildsDir, storagePath: iconPath),
           let response = accelResponse(
            buildsDir: context.config.buildsDir, storagePath: iconPath,
            contentType: "image/png", fileName: "icon.png"
           ) {
            return response
        }
        return fallbackIconResponse(cacheControl: "private, no-store")
    }

    router.get("d/:pageToken/releases/:releaseID/icon.png") { request, ctx -> Response in
        let authed = try await requireAuth(request, context: context)
        guard let pageToken = ctx.parameters.get("pageToken"),
              let releaseID = ctx.parameters.get("releaseID", as: Int.self)
        else {
            return jsonError(.notFound, "not_found", "アイコンが見つかりません")
        }
        let (page, app) = try await authorizedPage(pageToken: pageToken, user: authed.user)
        return try await sessionIcon(page: page, app: app, releaseID: releaseID)
    }

    router.get("distribution/:pageID/releases/:releaseID/icon.png") { request, ctx -> Response in
        let authed = try await requireAuth(request, context: context)
        guard let pageID = ctx.parameters.get("pageID", as: Int.self),
              let releaseID = ctx.parameters.get("releaseID", as: Int.self)
        else {
            return jsonError(.notFound, "not_found", "アイコンが見つかりません")
        }
        let (page, app) = try await authorizedPage(pageID: pageID, user: authed.user)
        return try await sessionIcon(page: page, app: app, releaseID: releaseID)
    }

    // The page icon without a release ID (the display-target release),
    // kept for URLs issued before the release-specific form above.
    router.get("distribution/:pageID/icon.png") { request, ctx -> Response in
        let authed = try await requireAuth(request, context: context)
        guard let pageID = ctx.parameters.get("pageID", as: Int.self) else {
            return jsonError(.notFound, "not_found", "アイコンが見つかりません")
        }
        let (page, app) = try await authorizedPage(pageID: pageID, user: authed.user)
        guard let release = try await pages.displayRelease(page: page) else {
            return fallbackIconResponse(cacheControl: "private, no-store")
        }
        return try await sessionIcon(page: page, app: app, releaseID: release.id)
    }

    router.get("assets/fallback-icon.png") { _, _ -> Response in
        fallbackIconResponse(cacheControl: "public, max-age=86400")
    }

    // MARK: iOS OTA delivery (download token, no session)

    /// Verifies a download token and the current state behind it: the
    /// user must still be active, the page neither revoked nor expired,
    /// the release active, and the user still allowed to view the page
    /// (admins included). Revocation therefore takes effect immediately
    /// even for already-issued tokens (docs/spec.md §6.2). The page's
    /// current target is deliberately not re-checked: a token issued
    /// for a release stays valid for that release (until its 24-hour
    /// expiry) even after the page is re-pinned to another release
    /// (docs/design/security.md).
    @Sendable func authorizedDownload(
        token rawToken: String
    ) async throws -> (token: DownloadToken, page: DistributionPageRecord, app: AppRecord, release: ReleaseRecord, artifact: ArtifactRecord) {
        guard let keys = context.keys,
              let token = DownloadToken.verify(rawToken, keys: keys)
        else {
            throw HTTPError(.unauthorized, message: "ダウンロードトークンが無効です")
        }
        guard let user = try await UserRepository(db: context.db).findByID(token.userID),
              user.isActive,
              let page = try await pages.findByID(token.pageID),
              let app = try await apps.findByID(page.appID),
              let release = try await releases.findByID(token.releaseID),
              release.appID == app.id
        else {
            throw HTTPError(.forbidden, message: "このダウンロードは利用できません")
        }
        if page.isRevoked || page.isExpired() {
            throw HTTPError(.gone, message: "この配布ページは利用できません")
        }
        if !user.isAdmin {
            guard try await pages.isUserAllowed(pageID: page.id, userID: user.id) else {
                throw HTTPError(.forbidden, message: "このダウンロードは利用できません")
            }
        }
        guard app.platform == "ios", release.status == "active",
              let artifact = try await releases.artifacts(releaseID: release.id)
                .first(where: { $0.kind == "ios-ipa" })
        else {
            throw HTTPError(.forbidden, message: "このダウンロードは利用できません")
        }
        return (token, page, app, release, artifact)
    }

    @Sendable func manifest(request: Request, ctx: AppRequestContext) async throws -> Response {
        guard let rawToken = ctx.parameters.get("downloadToken") else {
            return jsonError(.unauthorized, "unauthorized", "ダウンロードトークンが無効です")
        }
        let (token, page, app, release, artifact) = try await authorizedDownload(token: rawToken)
        let baseURL = trimmedBaseURL(context.config.publicBaseURL)
        let plist = ManifestBuilder.plist(
            app: app, release: release,
            ipaURL: "\(baseURL)/i/\(rawToken)/app.ipa",
            iconURL: "\(baseURL)/i/\(rawToken)/icon.png"
        )
        if request.method != .head {
            try await installEvents.record(
                pageID: page.id, releaseID: release.id, artifactID: artifact.id,
                userID: token.userID, userAgent: request.headers[.userAgent],
                ipAddress: clientIP(request, context: ctx), kind: "manifest"
            )
        }
        let response = Response(
            status: .ok,
            headers: manifestHeaders(),
            body: .init(byteBuffer: ByteBuffer(string: plist))
        )
        // A HEAD response must not carry a body: SwiftNIO does not send
        // one, but writing it fails, which can break the keep-alive
        // connection to Caddy. createHeadResponse() keeps the headers
        // (including the Content-Length of the GET response) and drops
        // the body. The IPA and session-download handlers already
        // return an empty body (accelResponse); error responses to
        // HEAD requests are stripped in JSONErrorMiddleware.
        return request.method == .head ? response.createHeadResponse() : response
    }
    router.get("i/:downloadToken/manifest.plist", use: manifest)
    router.head("i/:downloadToken/manifest.plist", use: manifest)

    @Sendable func appIPA(request: Request, ctx: AppRequestContext) async throws -> Response {
        guard let rawToken = ctx.parameters.get("downloadToken") else {
            return jsonError(.unauthorized, "unauthorized", "ダウンロードトークンが無効です")
        }
        let (token, page, _, release, artifact) = try await authorizedDownload(token: rawToken)
        guard fileExists(buildsDir: context.config.buildsDir, storagePath: artifact.storagePath),
              let response = accelResponse(
                buildsDir: context.config.buildsDir, storagePath: artifact.storagePath,
                contentType: artifact.contentType, fileName: artifact.fileName
              )
        else {
            return jsonError(.notFound, "not_found", "ファイルが見つかりません")
        }
        if shouldRecordFileFetch(request) {
            try await installEvents.record(
                pageID: page.id, releaseID: release.id, artifactID: artifact.id,
                userID: token.userID, userAgent: request.headers[.userAgent],
                ipAddress: clientIP(request, context: ctx), kind: "file"
            )
        }
        return response
    }
    router.get("i/:downloadToken/app.ipa", use: appIPA)
    router.head("i/:downloadToken/app.ipa", use: appIPA)

    router.get("i/:downloadToken/icon.png") { _, ctx -> Response in
        guard let rawToken = ctx.parameters.get("downloadToken") else {
            return jsonError(.unauthorized, "unauthorized", "ダウンロードトークンが無効です")
        }
        let (_, _, _, release, _) = try await authorizedDownload(token: rawToken)
        if let iconPath = release.iconPath,
           fileExists(buildsDir: context.config.buildsDir, storagePath: iconPath),
           let response = accelResponse(
            buildsDir: context.config.buildsDir, storagePath: iconPath,
            contentType: "image/png", fileName: "icon.png"
           ) {
            return response
        }
        // No extracted icon: the fallback image, never a 404 and never
        // another release's icon (docs/spec.md §6.2).
        return fallbackIconResponse(cacheControl: "private, no-store")
    }
}

import Foundation
import HTTPTypes
import Hummingbird
import Logging
import NIOCore

// Distribution data and delivery logic (step 5, docs/spec.md §6.2):
// which release a page hands out, download-token issuance, version
// history, session-authorized downloads and icons, and the iOS OTA
// manifest / IPA / icon endpoints. Routes in DistributionRoutes.swift
// only authenticate and assemble responses; the decisions live here
// so they can be tested without the router.
//
// File bodies are not streamed by this process. After authorization
// the API answers with an X-Accel-Redirect header naming the file
// inside the builds directory, and Caddy serves it with file_server
// (docs/spec.md §6.2, docs/design/infrastructure.md).

struct PageResponse: Encodable {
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

struct DistributionAppResponse: Encodable {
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

struct DistributionArtifactResponse: Encodable {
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

struct DistributionReleaseResponse: Encodable {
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

struct DeviceCompatibilityResponse: Encodable {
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

struct DistributionResponse: Encodable {
    let page: PageResponse
    let app: DistributionAppResponse
    let release: DistributionReleaseResponse?
    let history: [DistributionReleaseResponse]
    let icon_url: String
    let device_compatibility: DeviceCompatibilityResponse
}

struct HomePageResponse: Encodable {
    let page: PageResponse
    let app: DistributionAppResponse
    let release: DistributionReleaseResponse?
    let icon_url: String
    let distribution_url: String
}

struct HomeResponse: Encodable {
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

func trimmedBaseURL(_ baseURL: String) -> String {
    var result = baseURL
    while result.hasSuffix("/") { result.removeLast() }
    return result
}

struct DistributionService: Sendable {
    let context: AppContext
    let pages: DistributionPageRepository
    let apps: AppRepository
    let releases: ReleaseRepository
    let installEvents: InstallEventRepository

    init(context: AppContext) {
        self.context = context
        pages = DistributionPageRepository(db: context.db)
        apps = AppRepository(db: context.db)
        releases = ReleaseRepository(db: context.db)
        installEvents = InstallEventRepository(db: context.db)
    }

    // MARK: Distribution data (session)

    /// Checks that the signed-in user may view a page. Admins may view
    /// every page (docs/spec.md §6.2).
    func checkPageAccess(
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
    func authorizedPage(
        pageToken: String, user: UserRecord
    ) async throws -> (page: DistributionPageRecord, app: AppRecord) {
        guard
            let page = try await pages.findByAccessTokenHash(
                CryptoHelpers.sha256Hex(pageToken)
            )
        else {
            throw HTTPError(.notFound, message: "配布ページが見つかりません")
        }
        return (page, try await checkPageAccess(page: page, user: user))
    }

    /// Loads a page by ID for the home screen. Page tokens are stored
    /// only as hashes, so a signed-in user's home cannot link to the
    /// token URL of an existing page; it links here instead, with the
    /// same session and access checks (docs/spec.md §7).
    func authorizedPage(
        pageID: Int, user: UserRecord
    ) async throws -> (page: DistributionPageRecord, app: AppRecord) {
        guard let page = try await pages.findByID(pageID) else {
            throw HTTPError(.notFound, message: "配布ページが見つかりません")
        }
        return (page, try await checkPageAccess(page: page, user: user))
    }

    /// Builds one release entry, with its download/install links when
    /// `includeLinks` is true. The download token is issued here, at
    /// page display time, per user and release (docs/spec.md §6.2).
    /// The links embed this release, so a newer release uploaded
    /// afterwards does not change what this page installs. The home
    /// screen uses the link-less form: links are issued when the
    /// distribution page itself is opened, and the artifact list is
    /// empty in that form even if artifacts are passed in. Callers
    /// that already read the artifacts pass them in so they are read
    /// once.
    func makeReleaseResponse(
        page: DistributionPageRecord, app: AppRecord,
        release: ReleaseRecord, user: UserRecord, pageToken: String?,
        artifacts providedArtifacts: [ArtifactRecord]? = nil,
        includeLinks: Bool = true
    ) async throws -> DistributionReleaseResponse {
        let artifacts: [ArtifactRecord]
        if !includeLinks {
            artifacts = []
        } else if let providedArtifacts {
            artifacts = providedArtifacts
        } else {
            artifacts = try await releases.artifacts(releaseID: release.id)
        }
        // Links and download tokens are issued only for a release the
        // page may hand out (docs/spec.md §6.2): a pinned page only its
        // pinned release, a latest page any active release of the app.
        let available = release.status == "active" && page.allows(release: release)
        var manifestURL: String?
        var installURL: String?
        if includeLinks, available, app.platform == "ios",
            artifacts.contains(where: { $0.kind == "ios-ipa" })
        {
            guard let keys = context.keys else {
                throw HTTPError(.serviceUnavailable, message: "ダウンロードトークンを発行できません")
            }
            let token = try DownloadToken.issue(
                userID: user.id, pageID: page.id, releaseID: release.id, keys: keys
            )
            let baseURL = trimmedBaseURL(context.config.publicBaseURL)
            manifestURL = "\(baseURL)/i/\(token)/manifest.plist"
            let encoded =
                manifestURL!.addingPercentEncoding(
                    withAllowedCharacters: CharacterSet.alphanumerics.union(
                        CharacterSet(charactersIn: "-._~")
                    )
                ) ?? manifestURL!
            installURL = "itms-services://?action=download-manifest&url=\(encoded)"
        }
        let artifactResponses = artifacts.map { artifact in
            DistributionArtifactResponse(
                artifact,
                downloadURL: includeLinks && available && app.platform != "ios"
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

    func makeDistributionResponse(
        page: DistributionPageRecord, app: AppRecord,
        user: UserRecord, pageToken: String?
    ) async throws -> DistributionResponse {
        let release = try await pages.displayRelease(page: page)
        var releaseResponse: DistributionReleaseResponse?
        var compatibility = DeviceCompatibility(status: "not_applicable", devices: [])
        if let release {
            // Read the artifacts once: the release entry and the
            // device-compatibility check both need them.
            let artifacts = try await releases.artifacts(releaseID: release.id)
            releaseResponse = try await makeReleaseResponse(
                page: page, app: app, release: release, user: user,
                pageToken: pageToken, artifacts: artifacts
            )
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
            history.append(
                try await makeReleaseResponse(
                    page: page, app: app, release: past, user: user, pageToken: pageToken
                ))
        }
        let iconURL: String
        if let release {
            iconURL =
                pageToken.map {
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

    func homeResponse(user: UserRecord, csrfToken: String) async throws -> HomeResponse {
        var homePages: [HomePageResponse] = []
        for page in try await pages.list() {
            if page.isRevoked || page.isExpired() { continue }
            if !user.isAdmin,
                !(try await pages.isUserAllowed(pageID: page.id, userID: user.id))
            {
                continue
            }
            guard let app = try await apps.findByID(page.appID) else { continue }
            let release = try await pages.displayRelease(page: page)
            var releaseResponse: DistributionReleaseResponse?
            if let release {
                releaseResponse = try await makeReleaseResponse(
                    page: page, app: app, release: release, user: user,
                    pageToken: nil, includeLinks: false
                )
            }
            homePages.append(
                HomePageResponse(
                    page: PageResponse(page),
                    app: DistributionAppResponse(app),
                    release: releaseResponse,
                    icon_url: release.map {
                        "/distribution/\(page.id)/releases/\($0.id)/icon.png"
                    } ?? "/assets/fallback-icon.png",
                    distribution_url: "/distribution/\(page.id)"
                ))
        }
        return HomeResponse(
            user: .init(
                id: user.id, name: user.name,
                email: user.email, role: user.role
            ),
            csrf_token: csrfToken,
            pages: homePages
        )
    }

    // HEAD is registered alongside GET so download managers probing
    // the file get the same authorization (and headers) without being
    // recorded as an install event (shouldRecordFileFetch).
    //
    // The token path (/d/{page_token}/...) and the home screen's ID
    // path (/distribution/{page_id}/...) share this implementation so
    // the "release this page may hand out" rule (docs/spec.md §6.2)
    // cannot drift between them: a pinned page hands out only its
    // pinned release, a latest page any active release of the app.
    func sessionDownload(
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

    /// The icon of one release, shared by the token and ID paths. The
    /// icon follows the same rule as downloads (docs/spec.md §6.2): a
    /// pinned page only its pinned release, a latest page any active
    /// release of the app, so an icon URL issued before a newer
    /// release was uploaded keeps working. A release the page may not
    /// hand out, or one without an extracted icon, gets the fallback
    /// image, not a 404 and not another release's icon.
    func sessionIcon(
        page: DistributionPageRecord, app: AppRecord, releaseID: Int
    ) async throws -> Response {
        guard let release = try await releases.findByID(releaseID),
            release.appID == app.id,
            // allows() leaves the active check of a pinned release
            // to the caller; without it a disabled pinned release
            // would hand out its real icon instead of the fallback
            // image (docs/design/api/api.md).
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
            )
        {
            return response
        }
        return fallbackIconResponse(cacheControl: "private, no-store")
    }

    /// The page icon without a release ID: the display-target
    /// release's icon, or the fallback image when there is none.
    func pageIcon(page: DistributionPageRecord, app: AppRecord) async throws -> Response {
        guard let release = try await pages.displayRelease(page: page) else {
            return fallbackIconResponse(cacheControl: "private, no-store")
        }
        return try await sessionIcon(page: page, app: app, releaseID: release.id)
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
    func authorizedDownload(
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

    func manifest(
        request: Request, ctx: AppRequestContext, rawToken: String
    ) async throws -> Response {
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

    func appIPA(
        request: Request, ctx: AppRequestContext, rawToken: String
    ) async throws -> Response {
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

    func tokenIcon(rawToken: String) async throws -> Response {
        let (_, _, _, release, _) = try await authorizedDownload(token: rawToken)
        if let iconPath = release.iconPath,
            fileExists(buildsDir: context.config.buildsDir, storagePath: iconPath),
            let response = accelResponse(
                buildsDir: context.config.buildsDir, storagePath: iconPath,
                contentType: "image/png", fileName: "icon.png"
            )
        {
            return response
        }
        // No extracted icon: the fallback image, never a 404 and never
        // another release's icon (docs/spec.md §6.2).
        return fallbackIconResponse(cacheControl: "private, no-store")
    }
}

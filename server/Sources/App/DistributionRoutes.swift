import Foundation
import Hummingbird
import Logging

// Routes for distribution pages and file delivery (step 5,
// docs/spec.md §6.1, §6.2). Page management (admin session) is in
// PageAdminRoutes.swift; the distribution data, downloads and iOS
// OTA delivery logic is in DistributionService.swift, and the file
// delivery helpers in FileDelivery.swift. This file only registers
// routes and authenticates: the distribution data and the Android /
// desktop downloads require a session of a user allowed to view the
// page (admins may view every page), while the iOS manifest / IPA /
// icon endpoints take no session and are authorized by the signed
// download token in the path, because iOS fetches them outside the
// browser session.

func registerDistributionRoutes(router: Router<AppRequestContext>, context: AppContext, logger: Logger) {
    registerPageAdminRoutes(router: router, context: context)
    let service = DistributionService(context: context)

    // MARK: Distribution data (session)

    router.get("api/home") { request, _ -> Response in
        let authed = try await requireAuth(request, context: context)
        return jsonResponse(
            try await service.homeResponse(
                user: authed.user, csrfToken: authed.session.csrfToken
            ))
    }

    router.get("api/distribution-pages/:pageToken") { request, ctx -> Response in
        let authed = try await requireAuth(request, context: context)
        guard let pageToken = ctx.parameters.get("pageToken") else {
            return jsonError(.notFound, "not_found", "配布ページが見つかりません")
        }
        let (page, app) = try await service.authorizedPage(pageToken: pageToken, user: authed.user)
        return jsonResponse(
            try await service.makeDistributionResponse(
                page: page, app: app, user: authed.user, pageToken: pageToken
            ))
    }

    router.get("api/distribution/:pageID") { request, ctx -> Response in
        let authed = try await requireAuth(request, context: context)
        guard let pageID = ctx.parameters.get("pageID", as: Int.self) else {
            return jsonError(.notFound, "not_found", "配布ページが見つかりません")
        }
        let (page, app) = try await service.authorizedPage(pageID: pageID, user: authed.user)
        return jsonResponse(
            try await service.makeDistributionResponse(
                page: page, app: app, user: authed.user, pageToken: nil
            ))
    }

    // MARK: Session-authorized downloads and icon

    // HEAD is registered alongside GET so download managers probing
    // the file get the same authorization (and headers) without being
    // recorded as an install event (shouldRecordFileFetch).
    //
    // The token path (/d/{page_token}/...) and the home screen's ID
    // path (/distribution/{page_id}/...) share the service
    // implementation so the "release this page may hand out" rule
    // (docs/spec.md §6.2) cannot drift between them.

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
        let (page, app) = try await service.authorizedPage(pageToken: pageToken, user: authed.user)
        return try await service.sessionDownload(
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
        let (page, app) = try await service.authorizedPage(pageID: pageID, user: authed.user)
        return try await service.sessionDownload(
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

    router.get("d/:pageToken/releases/:releaseID/icon.png") { request, ctx -> Response in
        let authed = try await requireAuth(request, context: context)
        guard let pageToken = ctx.parameters.get("pageToken"),
            let releaseID = ctx.parameters.get("releaseID", as: Int.self)
        else {
            return jsonError(.notFound, "not_found", "アイコンが見つかりません")
        }
        let (page, app) = try await service.authorizedPage(pageToken: pageToken, user: authed.user)
        return try await service.sessionIcon(page: page, app: app, releaseID: releaseID)
    }

    router.get("distribution/:pageID/releases/:releaseID/icon.png") { request, ctx -> Response in
        let authed = try await requireAuth(request, context: context)
        guard let pageID = ctx.parameters.get("pageID", as: Int.self),
            let releaseID = ctx.parameters.get("releaseID", as: Int.self)
        else {
            return jsonError(.notFound, "not_found", "アイコンが見つかりません")
        }
        let (page, app) = try await service.authorizedPage(pageID: pageID, user: authed.user)
        return try await service.sessionIcon(page: page, app: app, releaseID: releaseID)
    }

    // The page icon without a release ID (the display-target release),
    // kept for URLs issued before the release-specific form above.
    router.get("distribution/:pageID/icon.png") { request, ctx -> Response in
        let authed = try await requireAuth(request, context: context)
        guard let pageID = ctx.parameters.get("pageID", as: Int.self) else {
            return jsonError(.notFound, "not_found", "アイコンが見つかりません")
        }
        let (page, app) = try await service.authorizedPage(pageID: pageID, user: authed.user)
        return try await service.pageIcon(page: page, app: app)
    }

    router.get("assets/fallback-icon.png") { _, _ -> Response in
        fallbackIconResponse(cacheControl: "public, max-age=86400")
    }

    // MARK: iOS OTA delivery (download token, no session)

    // The route extracts the token; a missing parameter cannot
    // happen for a matched route, but answer as an invalid token
    // rather than crashing if it ever does.
    @Sendable func manifest(request: Request, ctx: AppRequestContext) async throws -> Response {
        guard let rawToken = ctx.parameters.get("downloadToken") else {
            return jsonError(.unauthorized, "unauthorized", "ダウンロードトークンが無効です")
        }
        return try await service.manifest(request: request, ctx: ctx, rawToken: rawToken)
    }
    router.get("i/:downloadToken/manifest.plist", use: manifest)
    router.head("i/:downloadToken/manifest.plist", use: manifest)

    @Sendable func appIPA(request: Request, ctx: AppRequestContext) async throws -> Response {
        guard let rawToken = ctx.parameters.get("downloadToken") else {
            return jsonError(.unauthorized, "unauthorized", "ダウンロードトークンが無効です")
        }
        return try await service.appIPA(request: request, ctx: ctx, rawToken: rawToken)
    }
    router.get("i/:downloadToken/app.ipa", use: appIPA)
    router.head("i/:downloadToken/app.ipa", use: appIPA)

    router.get("i/:downloadToken/icon.png") { _, ctx in
        guard let rawToken = ctx.parameters.get("downloadToken") else {
            return jsonError(.unauthorized, "unauthorized", "ダウンロードトークンが無効です")
        }
        return try await service.tokenIcon(rawToken: rawToken)
    }
}

import Foundation
import Hummingbird

// Distribution page management API (admin session, docs/spec.md
// §6.1): create, update, revoke and rotate the page token. The
// distribution data itself is served by DistributionService.

private let pageJSONBodyLimit = 1024 * 1024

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

func registerPageAdminRoutes(router: Router<AppRequestContext>, context: AppContext) {
    let pages = DistributionPageRepository(db: context.db)

    router.get("api/pages") { request, _ -> Response in
        _ = try await requireAdmin(request, context: context)
        let appID = request.uri.queryParameters.get("app_id").flatMap(Int.init)
        return jsonResponse(try await pages.list(appID: appID).map { PageResponse($0) })
    }

    router.post("api/pages") { request, ctx -> Response in
        let admin = try await requireAdmin(request, context: context)
        try checkCSRF(request, session: admin.session, config: context.config)
        let body: CreatePageRequest = try await decodeBody(request, limit: pageJSONBodyLimit)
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
        let body: UpdatePageRequest = try await decodeBody(request, limit: pageJSONBodyLimit)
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
}

import Crypto
import Foundation
import SQLiteNIO

// MARK: - Distribution pages

struct DistributionPageRecord: Sendable {
    let id: Int
    let appID: Int
    let name: String
    let accessTokenHash: String
    let status: String
    let expiresAt: String?
    let releaseMode: String
    let pinnedReleaseID: Int?
    let createdAt: String
    let updatedAt: String
    let userIDs: [Int]

    var isRevoked: Bool { status == "revoked" }

    /// Whether this page may hand out the given release: a pinned page
    /// only its pinned release, a latest page any active release of
    /// the app (docs/spec.md §6.2). Callers still check that the
    /// release belongs to the page's app; for a pinned release the
    /// active check is left to the caller so it can answer 409 /
    /// download-unavailable for the pinned release itself instead of
    /// treating it as a different release.
    func allows(release: ReleaseRecord) -> Bool {
        if releaseMode == "pinned" {
            return release.id == pinnedReleaseID
        }
        return release.status == "active"
    }

    func isExpired(now: Date = Date()) -> Bool {
        guard let expiresAt, let expiry = Timestamp.parse(expiresAt) else { return false }
        return expiry <= now
    }
}

enum DistributionRepositoryError: Error, Equatable {
    /// The app, a user, or the pinned release does not exist, or the
    /// pinned release does not belong to the page's app / is not active.
    case invalidReference
    /// The page has been revoked and can no longer be changed.
    case revoked
}

struct DistributionPageRepository: Sendable {
    let db: Database

    func create(
        appID: Int,
        name: String,
        accessTokenHash: String,
        expiresAt: String?,
        releaseMode: String,
        pinnedReleaseID: Int?,
        userIDs: [Int],
        auditRecord: (actor: AuditActor, ipAddress: String?, detailsJSON: String?)? = nil
    ) async throws -> DistributionPageRecord {
        try await db.transaction {
            try await validateReferences(
                appID: appID, releaseMode: releaseMode,
                pinnedReleaseID: pinnedReleaseID, userIDs: userIDs
            )
            let now = Timestamp.now()
            try await db.execute(
                """
                INSERT INTO distribution_pages
                    (app_id, name, access_token_hash, status, expires_at,
                     release_mode, pinned_release_id, created_at, updated_at)
                VALUES (?, ?, ?, 'active', ?, ?, ?, ?, ?)
                """,
                [
                    .integer(appID), .text(name), .text(accessTokenHash),
                    expiresAt.map(SQLiteData.text) ?? .null,
                    .text(releaseMode),
                    pinnedReleaseID.map(SQLiteData.integer) ?? .null,
                    .text(now), .text(now),
                ]
            )
            let rows = try await db.query("SELECT last_insert_rowid() AS id")
            let pageID = Int(rows.first?.column("id")?.integer ?? 0)
            try await replaceUsers(pageID: pageID, userIDs: userIDs)
            if let auditRecord {
                try await AuditLogRepository(db: db).record(
                    actor: auditRecord.actor, action: "distribution_page.created",
                    targetType: "distribution_page", targetId: pageID,
                    ipAddress: auditRecord.ipAddress,
                    detailsJSON: auditRecord.detailsJSON
                )
            }
            return try await findByID(pageID)!
        }
    }

    func findByID(_ id: Int) async throws -> DistributionPageRecord? {
        let rows = try await db.query(
            "SELECT * FROM distribution_pages WHERE id = ?", [.integer(id)]
        )
        guard let row = rows.first else { return nil }
        return Self.record(from: row, userIDs: try await userIDs(pageID: id))
    }

    func findByAccessTokenHash(_ hash: String) async throws -> DistributionPageRecord? {
        let rows = try await db.query(
            "SELECT * FROM distribution_pages WHERE access_token_hash = ?", [.text(hash)]
        )
        guard let row = rows.first else { return nil }
        let id = Int(row.column("id")?.integer ?? 0)
        return Self.record(from: row, userIDs: try await userIDs(pageID: id))
    }

    func list(appID: Int? = nil) async throws -> [DistributionPageRecord] {
        let rows: [SQLiteRow]
        if let appID {
            rows = try await db.query(
                "SELECT * FROM distribution_pages WHERE app_id = ? ORDER BY id",
                [.integer(appID)]
            )
        } else {
            rows = try await db.query("SELECT * FROM distribution_pages ORDER BY id")
        }
        var pages: [DistributionPageRecord] = []
        for row in rows {
            let id = Int(row.column("id")?.integer ?? 0)
            pages.append(Self.record(from: row, userIDs: try await userIDs(pageID: id)))
        }
        return pages
    }

    func userIDs(pageID: Int) async throws -> [Int] {
        let rows = try await db.query(
            "SELECT user_id FROM distribution_page_users WHERE page_id = ? ORDER BY user_id",
            [.integer(pageID)]
        )
        return rows.map { Int($0.column("user_id")?.integer ?? 0) }
    }

    func isUserAllowed(pageID: Int, userID: Int) async throws -> Bool {
        let rows = try await db.query(
            """
            SELECT COUNT(*) AS c FROM distribution_page_users
            WHERE page_id = ? AND user_id = ?
            """,
            [.integer(pageID), .integer(userID)]
        )
        return Int(rows.first?.column("c")?.integer ?? 0) > 0
    }

    /// Updates a page and, when `userIDs` is given, replaces the set of
    /// users allowed to view it. The page row, the user set and the audit
    /// entry change in one transaction.
    func update(
        id: Int,
        name: String,
        expiresAt: String?,
        releaseMode: String,
        pinnedReleaseID: Int?,
        userIDs: [Int]?,
        auditRecord: (actor: AuditActor, ipAddress: String?, detailsJSON: String?)? = nil
    ) async throws -> DistributionPageRecord? {
        try await db.transaction {
            guard let current = try await findByID(id) else { return nil }
            guard !current.isRevoked else { throw DistributionRepositoryError.revoked }
            // The pinned release is only re-validated when the target
            // changes: after the pinned release has been disabled or
            // deleted, renaming the page or changing its viewers must
            // still work (the page then reports download-unavailable).
            let targetChanged =
                releaseMode != current.releaseMode
                || pinnedReleaseID != current.pinnedReleaseID
            try await validateReferences(
                appID: current.appID, releaseMode: releaseMode,
                pinnedReleaseID: pinnedReleaseID, userIDs: userIDs ?? [],
                validatePinnedRelease: targetChanged
            )
            try await db.execute(
                """
                UPDATE distribution_pages
                SET name = ?, expires_at = ?, release_mode = ?,
                    pinned_release_id = ?, updated_at = ?
                WHERE id = ? AND status = 'active'
                """,
                [
                    .text(name),
                    expiresAt.map(SQLiteData.text) ?? .null,
                    .text(releaseMode),
                    pinnedReleaseID.map(SQLiteData.integer) ?? .null,
                    .text(Timestamp.now()),
                    .integer(id),
                ]
            )
            if let userIDs {
                try await replaceUsers(pageID: id, userIDs: userIDs)
            }
            if let auditRecord {
                try await AuditLogRepository(db: db).record(
                    actor: auditRecord.actor, action: "distribution_page.updated",
                    targetType: "distribution_page", targetId: id,
                    ipAddress: auditRecord.ipAddress,
                    detailsJSON: auditRecord.detailsJSON
                )
            }
            return try await findByID(id)
        }
    }

    /// Revokes a page. Revoking an already revoked page is a no-op and
    /// writes no second audit entry.
    func revoke(
        id: Int,
        auditRecord: (actor: AuditActor, ipAddress: String?)? = nil
    ) async throws -> DistributionPageRecord? {
        try await db.transaction {
            guard let current = try await findByID(id) else { return nil }
            if current.isRevoked { return current }
            try await db.execute(
                """
                UPDATE distribution_pages
                SET status = 'revoked', updated_at = ?
                WHERE id = ? AND status = 'active'
                """,
                [.text(Timestamp.now()), .integer(id)]
            )
            if let auditRecord {
                try await AuditLogRepository(db: db).record(
                    actor: auditRecord.actor, action: "distribution_page.revoked",
                    targetType: "distribution_page", targetId: id,
                    ipAddress: auditRecord.ipAddress
                )
            }
            return try await findByID(id)
        }
    }

    func rotateAccessToken(
        id: Int,
        accessTokenHash: String,
        auditRecord: (actor: AuditActor, ipAddress: String?)? = nil
    ) async throws -> DistributionPageRecord? {
        try await db.transaction {
            guard let current = try await findByID(id) else { return nil }
            guard !current.isRevoked else { throw DistributionRepositoryError.revoked }
            try await db.execute(
                """
                UPDATE distribution_pages
                SET access_token_hash = ?, updated_at = ?
                WHERE id = ? AND status = 'active'
                """,
                [.text(accessTokenHash), .text(Timestamp.now()), .integer(id)]
            )
            if let auditRecord {
                try await AuditLogRepository(db: db).record(
                    actor: auditRecord.actor, action: "distribution_page.token_rotated",
                    targetType: "distribution_page", targetId: id,
                    ipAddress: auditRecord.ipAddress
                )
            }
            return try await findByID(id)
        }
    }

    /// The release a page currently points at: the pinned release, or the
    /// app's newest active release for a latest page. A pinned release is
    /// returned even when it has since been disabled or deleted, so the
    /// caller can report it as unavailable instead of silently pointing
    /// at another release.
    func displayRelease(page: DistributionPageRecord) async throws -> ReleaseRecord? {
        if page.releaseMode == "pinned" {
            guard let pinnedReleaseID = page.pinnedReleaseID else { return nil }
            return try await ReleaseRepository(db: db).findByID(pinnedReleaseID)
        }
        let rows = try await db.query(
            """
            SELECT * FROM releases
            WHERE app_id = ? AND status = 'active'
            ORDER BY created_at DESC, id DESC
            LIMIT 1
            """,
            [.integer(page.appID)]
        )
        return rows.first.map(ReleaseRepository.record(from:))
    }

    private func validateReferences(
        appID: Int, releaseMode: String, pinnedReleaseID: Int?, userIDs: [Int],
        validatePinnedRelease: Bool = true
    ) async throws {
        let appRows = try await db.query(
            "SELECT COUNT(*) AS c FROM apps WHERE id = ?", [.integer(appID)]
        )
        guard Int(appRows.first?.column("c")?.integer ?? 0) > 0 else {
            throw DistributionRepositoryError.invalidReference
        }
        if releaseMode == "pinned" {
            guard let pinnedReleaseID else {
                throw DistributionRepositoryError.invalidReference
            }
            guard validatePinnedRelease else {
                // Unchanged target: skip the existence / app / active
                // check (see update). User references below are still
                // validated.
                for userID in userIDs {
                    try await validateUser(userID)
                }
                return
            }
            let releaseRows = try await db.query(
                """
                SELECT COUNT(*) AS c FROM releases
                WHERE id = ? AND app_id = ? AND status = 'active'
                """,
                [.integer(pinnedReleaseID), .integer(appID)]
            )
            guard Int(releaseRows.first?.column("c")?.integer ?? 0) > 0 else {
                throw DistributionRepositoryError.invalidReference
            }
        } else if pinnedReleaseID != nil {
            throw DistributionRepositoryError.invalidReference
        }
        for userID in userIDs {
            try await validateUser(userID)
        }
    }

    private func validateUser(_ userID: Int) async throws {
        let userRows = try await db.query(
            "SELECT COUNT(*) AS c FROM users WHERE id = ?", [.integer(userID)]
        )
        guard Int(userRows.first?.column("c")?.integer ?? 0) > 0 else {
            throw DistributionRepositoryError.invalidReference
        }
    }

    private func replaceUsers(pageID: Int, userIDs: [Int]) async throws {
        try await db.execute(
            "DELETE FROM distribution_page_users WHERE page_id = ?", [.integer(pageID)]
        )
        for userID in userIDs {
            try await db.execute(
                "INSERT INTO distribution_page_users (page_id, user_id) VALUES (?, ?)",
                [.integer(pageID), .integer(userID)]
            )
        }
    }

    static func record(from row: SQLiteRow, userIDs: [Int]) -> DistributionPageRecord {
        DistributionPageRecord(
            id: Int(row.column("id")?.integer ?? 0),
            appID: Int(row.column("app_id")?.integer ?? 0),
            name: row.column("name")?.string ?? "",
            accessTokenHash: row.column("access_token_hash")?.string ?? "",
            status: row.column("status")?.string ?? "",
            expiresAt: row.column("expires_at")?.string,
            releaseMode: row.column("release_mode")?.string ?? "latest",
            pinnedReleaseID: row.column("pinned_release_id")?.integer.map { Int($0) },
            createdAt: row.column("created_at")?.string ?? "",
            updatedAt: row.column("updated_at")?.string ?? "",
            userIDs: userIDs
        )
    }
}

// MARK: - Install events

struct InstallEventRepository: Sendable {
    let db: Database

    func record(
        pageID: Int,
        releaseID: Int,
        artifactID: Int?,
        userID: Int,
        userAgent: String?,
        ipAddress: String?,
        kind: String
    ) async throws {
        try await db.execute(
            """
            INSERT INTO install_events
                (page_id, release_id, release_artifact_id, user_id,
                 user_agent, ip_address, kind, created_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?)
            """,
            [
                .integer(pageID), .integer(releaseID),
                artifactID.map(SQLiteData.integer) ?? .null,
                .integer(userID),
                userAgent.map(SQLiteData.text) ?? .null,
                ipAddress.map(SQLiteData.text) ?? .null,
                .text(kind), .text(Timestamp.now()),
            ]
        )
    }

    /// Retention: install events are kept for one year (docs/spec.md §5).
    func deleteOlderThanOneYear(now: Date = Date()) async throws {
        let cutoff = Timestamp.format(now.addingTimeInterval(-365 * 24 * 3600))
        try await db.execute(
            "DELETE FROM install_events WHERE created_at < ?", [.text(cutoff)]
        )
    }
}

// MARK: - Device compatibility

struct DeviceCompatibility: Sendable {
    struct Device: Sendable {
        let id: Int
        let product: String?
        let osVersion: String?
        let included: Bool
    }

    /// `included`, `not_included`, `no_devices`, `unlimited`
    /// (In-House), or `not_applicable` (not an iOS Ad Hoc build).
    let status: String
    let devices: [Device]
}

enum DeviceCompatibilityChecker {
    static func check(
        db: Database, userID: Int, app: AppRecord, artifact: ArtifactRecord?
    ) async throws -> DeviceCompatibility {
        guard app.platform == "ios", let artifact, artifact.kind == "ios-ipa" else {
            return DeviceCompatibility(status: "not_applicable", devices: [])
        }
        let deviceRows = try await db.query(
            """
            SELECT * FROM devices
            WHERE user_id = ? AND status = 'active'
            ORDER BY id
            """,
            [.integer(userID)]
        )
        let devices = deviceRows.map(DeviceRepository.record(from:))
        if artifact.profileType == "inhouse" {
            return DeviceCompatibility(
                status: "unlimited",
                devices: devices.map {
                    .init(id: $0.id, product: $0.product, osVersion: $0.osVersion, included: true)
                }
            )
        }
        guard artifact.profileType == "adhoc" else {
            return DeviceCompatibility(status: "not_applicable", devices: [])
        }
        let provisionedRows = try await db.query(
            "SELECT udid FROM release_provisioned_devices WHERE release_artifact_id = ?",
            [.integer(artifact.id)]
        )
        let provisioned = Set(
            provisionedRows.compactMap {
                $0.column("udid")?.string.map(DeviceRepository.normalizeUDID)
            })
        let checked = devices.map { device in
            DeviceCompatibility.Device(
                id: device.id, product: device.product, osVersion: device.osVersion,
                included: provisioned.contains(DeviceRepository.normalizeUDID(device.udid))
            )
        }
        let status: String
        if checked.isEmpty {
            status = "no_devices"
        } else if checked.contains(where: \.included) {
            status = "included"
        } else {
            status = "not_included"
        }
        return DeviceCompatibility(status: status, devices: checked)
    }
}

// MARK: - Download tokens

/// A short-lived signed download token for the iOS OTA endpoints
/// (docs/spec.md §6.2). The token is not stored: it carries the user,
/// page and release IDs plus an expiry, HMAC-SHA256 signed with the
/// download-token key derived from the master key. The master key
/// generation is part of the token so verification can derive the right
/// key across a rotation.
///
/// Format: `v1.<generation>.<base64url payload>.<base64url signature>`,
/// where the payload is JSON `{"u":user,"p":page,"r":release,"exp":epoch}`
/// and the signature covers `v1.<generation>.<base64url payload>`.
struct DownloadToken: Sendable, Equatable {
    let userID: Int
    let pageID: Int
    let releaseID: Int
    let expiresAt: Date

    static let lifetime: TimeInterval = 24 * 3600

    private struct Payload: Codable {
        let u: Int
        let p: Int
        let r: Int
        let exp: Int64
    }

    static func issue(
        userID: Int, pageID: Int, releaseID: Int,
        keys: KeyStore, now: Date = Date()
    ) throws -> String {
        let expiresAt = now.addingTimeInterval(lifetime)
        let payload = Payload(
            u: userID, p: pageID, r: releaseID,
            exp: Int64(expiresAt.timeIntervalSince1970)
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let payloadData = try encoder.encode(payload)
        let signed = "v1.\(keys.currentGeneration).\(CryptoHelpers.base64URLEncode(payloadData))"
        let signature = HMAC<SHA256>.authenticationCode(
            for: Data(signed.utf8),
            using: keys.deriveKey(for: .downloadTokenSigning)
        )
        return "\(signed).\(CryptoHelpers.base64URLEncode(Data(signature)))"
    }

    /// Verifies the signature and expiry. Returns nil for any malformed,
    /// forged, unknown-generation or expired token; the caller still has
    /// to check the current state of the user, page and release in the
    /// database (docs/spec.md §6.2).
    static func verify(_ token: String, keys: KeyStore, now: Date = Date()) -> DownloadToken? {
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4, parts[0] == "v1",
            let generation = Int(parts[1]), generation >= 1,
            let payloadData = strictBase64URLDecode(String(parts[2])),
            let signature = strictBase64URLDecode(String(parts[3])),
            let key = try? keys.signingKey(forGeneration: generation)
        else { return nil }
        let signed = parts[0...2].joined(separator: ".")
        guard
            HMAC<SHA256>.isValidAuthenticationCode(
                signature, authenticating: Data(signed.utf8), using: key
            )
        else { return nil }
        guard let payload = try? JSONDecoder().decode(Payload.self, from: payloadData),
            payload.u > 0, payload.p > 0, payload.r > 0
        else { return nil }
        let expiresAt = Date(timeIntervalSince1970: TimeInterval(payload.exp))
        guard expiresAt > now else { return nil }
        return DownloadToken(
            userID: payload.u, pageID: payload.p,
            releaseID: payload.r, expiresAt: expiresAt
        )
    }

    private static func strictBase64URLDecode(_ string: String) -> Data? {
        guard !string.isEmpty, string.count % 4 != 1,
            string.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") })
        else { return nil }
        return CryptoHelpers.base64URLDecode(string)
    }
}

// MARK: - Manifest

enum ManifestBuilder {
    /// Builds the iOS OTA manifest plist (docs/spec.md §2). Both image
    /// assets point at the same icon URL, which serves the fallback
    /// image when the release has no extracted icon.
    static func plist(
        app: AppRecord, release: ReleaseRecord,
        ipaURL: String, iconURL: String
    ) -> String {
        """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>items</key>
            <array>
                <dict>
                    <key>assets</key>
                    <array>
                        <dict>
                            <key>kind</key>
                            <string>software-package</string>
                            <key>url</key>
                            <string>\(escape(ipaURL))</string>
                        </dict>
                        <dict>
                            <key>kind</key>
                            <string>display-image</string>
                            <key>url</key>
                            <string>\(escape(iconURL))</string>
                        </dict>
                        <dict>
                            <key>kind</key>
                            <string>full-size-image</string>
                            <key>url</key>
                            <string>\(escape(iconURL))</string>
                        </dict>
                    </array>
                    <key>metadata</key>
                    <dict>
                        <key>bundle-identifier</key>
                        <string>\(escape(app.bundleID ?? ""))</string>
                        <key>bundle-version</key>
                        <string>\(escape(release.version))</string>
                        <key>kind</key>
                        <string>software</string>
                        <key>title</key>
                        <string>\(escape(app.name))</string>
                    </dict>
                </dict>
            </array>
        </dict>
        </plist>
        """
    }

    private static func escape(_ value: String) -> String {
        value
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&apos;")
    }
}

// MARK: - Fallback icon

enum FallbackIcon {
    /// The bundled 512x512 fallback image (docs/design/api/api.md
    /// 「代替画像」). The artwork is simple geometric shapes generated
    /// for this repository, so it carries no third-party license.
    static func data() -> Data? {
        guard
            let url = Bundle.module.url(
                forResource: "fallback-icon", withExtension: "png"
            )
        else { return nil }
        return try? Data(contentsOf: url)
    }
}

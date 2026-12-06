import Foundation
import Logging
import SQLiteNIO

// MARK: - Apps

struct AppRecord: Sendable {
    let id: Int
    let name: String
    let platform: String
    let bundleID: String?
    let iconPath: String?
    let createdAt: String
    let updatedAt: String
}

struct AppRepository: Sendable {
    let db: Database

    func create(name: String, platform: String, bundleID: String?) async throws -> AppRecord {
        let now = nowISO8601()
        try await db.execute(
            "INSERT INTO apps (name, platform, bundle_id, created_at, updated_at) VALUES (?, ?, ?, ?, ?)",
            [.text(name), .text(platform), bundleID.map(SQLiteData.text) ?? .null, .text(now), .text(now)]
        )
        let rows = try await db.query("SELECT last_insert_rowid() AS id")
        return try await findByID(Int(rows.first?.column("id")?.integer ?? 0))!
    }

    func findByID(_ id: Int) async throws -> AppRecord? {
        let rows = try await db.query("SELECT * FROM apps WHERE id = ?", [.integer(id)])
        return rows.first.map(Self.record(from:))
    }

    func list() async throws -> [AppRecord] {
        let rows = try await db.query("SELECT * FROM apps ORDER BY id")
        return rows.map(Self.record(from:))
    }

    func update(id: Int, name: String?, platform: String?, bundleID: String??) async throws -> AppRecord? {
        var sets: [String] = []
        var binds: [SQLiteData] = []
        if let name {
            sets.append("name = ?")
            binds.append(.text(name))
        }
        if let platform {
            sets.append("platform = ?")
            binds.append(.text(platform))
        }
        if let bundleID {
            sets.append("bundle_id = ?")
            binds.append(bundleID.map(SQLiteData.text) ?? .null)
        }
        sets.append("updated_at = ?")
        binds.append(.text(nowISO8601()))
        binds.append(.integer(id))
        try await db.execute("UPDATE apps SET \(sets.joined(separator: ", ")) WHERE id = ?", binds)
        return try await findByID(id)
    }

    func setIconPath(id: Int, iconPath: String) async throws {
        try await db.execute(
            "UPDATE apps SET icon_path = ?, updated_at = ? WHERE id = ?",
            [.text(iconPath), .text(nowISO8601()), .integer(id)]
        )
    }

    static func record(from row: SQLiteRow) -> AppRecord {
        AppRecord(
            id: Int(row.column("id")?.integer ?? 0),
            name: row.column("name")?.string ?? "",
            platform: row.column("platform")?.string ?? "",
            bundleID: row.column("bundle_id")?.string,
            iconPath: row.column("icon_path")?.string,
            createdAt: row.column("created_at")?.string ?? "",
            updatedAt: row.column("updated_at")?.string ?? ""
        )
    }
}

// MARK: - Releases and artifacts

struct ReleaseRecord: Sendable {
    let id: Int
    let appID: Int
    let version: String
    let buildNumber: String
    let releaseNotes: String?
    let uploadedByUserID: Int?
    let uploadedByTokenID: Int?
    let status: String
    let isProtected: Bool
    let createdAt: String
}

struct ArtifactRecord: Sendable {
    let id: Int
    let releaseID: Int
    let kind: String
    let abi: String?
    let fileName: String
    let storagePath: String
    let size: Int
    let sha256: String
    let contentType: String
    let profileType: String?
    let profileExpiresAt: String?
    let signingCertExpiresAt: String?
    let createdAt: String
}

/// One artifact to register, produced by the upload flow.
struct NewArtifact: Sendable {
    let kind: String
    let abi: String?
    let fileName: String
    let storagePath: String
    let size: Int
    let sha256: String
    let contentType: String
    let profileType: String?
    let profileExpiresAt: String?
    let signingCertExpiresAt: String?
    let provisionedDevices: [String]
}

struct ReleaseRepository: Sendable {
    let db: Database

    /// Registers a release, its artifacts and the provisioned-device rows
    /// in one transaction. The files must already be at their final
    /// storage locations when this is called (docs/design/api/api.md).
    ///
    /// When `auditRecord` is given, the audit entry is written inside the
    /// same transaction: a failure after the files were moved must not
    /// leave a release registered in the database with neither files nor
    /// an audit trail.
    func create(
        appID: Int,
        version: String,
        buildNumber: String,
        releaseNotes: String?,
        uploadedByUserID: Int?,
        uploadedByTokenID: Int?,
        artifacts: [NewArtifact],
        auditRecord: (actor: AuditActor, action: String, ipAddress: String?, detailsJSON: String?)? = nil
    ) async throws -> (release: ReleaseRecord, artifacts: [ArtifactRecord]) {
        try await db.transaction {
            let now = nowISO8601()
            try await db.execute(
                """
                INSERT INTO releases (app_id, version, build_number, release_notes, uploaded_by_user_id, uploaded_by_token_id, status, is_protected, created_at)
                VALUES (?, ?, ?, ?, ?, ?, 'active', 0, ?)
                """,
                [
                    .integer(appID), .text(version), .text(buildNumber),
                    releaseNotes.map(SQLiteData.text) ?? .null,
                    uploadedByUserID.map(SQLiteData.integer) ?? .null,
                    uploadedByTokenID.map(SQLiteData.integer) ?? .null,
                    .text(now),
                ]
            )
            let releaseRows = try await db.query("SELECT last_insert_rowid() AS id")
            let releaseID = Int(releaseRows.first?.column("id")?.integer ?? 0)
            var created: [ArtifactRecord] = []
            for artifact in artifacts {
                try await db.execute(
                    """
                    INSERT INTO release_artifacts
                        (release_id, kind, abi, file_name, storage_path, size, sha256, content_type,
                         profile_type, profile_expires_at, signing_cert_expires_at, created_at)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                    [
                        .integer(releaseID), .text(artifact.kind),
                        artifact.abi.map(SQLiteData.text) ?? .null,
                        .text(artifact.fileName), .text(artifact.storagePath),
                        .integer(artifact.size), .text(artifact.sha256), .text(artifact.contentType),
                        artifact.profileType.map(SQLiteData.text) ?? .null,
                        artifact.profileExpiresAt.map(SQLiteData.text) ?? .null,
                        artifact.signingCertExpiresAt.map(SQLiteData.text) ?? .null,
                        .text(now),
                    ]
                )
                let artifactRows = try await db.query("SELECT last_insert_rowid() AS id")
                let artifactID = Int(artifactRows.first?.column("id")?.integer ?? 0)
                for udid in artifact.provisionedDevices {
                    try await db.execute(
                        "INSERT OR IGNORE INTO release_provisioned_devices (release_artifact_id, udid) VALUES (?, ?)",
                        [.integer(artifactID), .text(udid)]
                    )
                }
                created.append(ArtifactRecord(
                    id: artifactID, releaseID: releaseID, kind: artifact.kind, abi: artifact.abi,
                    fileName: artifact.fileName, storagePath: artifact.storagePath, size: artifact.size,
                    sha256: artifact.sha256, contentType: artifact.contentType,
                    profileType: artifact.profileType, profileExpiresAt: artifact.profileExpiresAt,
                    signingCertExpiresAt: artifact.signingCertExpiresAt, createdAt: now
                ))
            }
            let release = ReleaseRecord(
                id: releaseID, appID: appID, version: version, buildNumber: buildNumber,
                releaseNotes: releaseNotes, uploadedByUserID: uploadedByUserID,
                uploadedByTokenID: uploadedByTokenID, status: "active", isProtected: false, createdAt: now
            )
            if let auditRecord {
                try await AuditLogRepository(db: db).record(
                    actor: auditRecord.actor, action: auditRecord.action,
                    targetType: "release", targetId: releaseID,
                    ipAddress: auditRecord.ipAddress,
                    detailsJSON: auditRecord.detailsJSON
                )
            }
            return (release, created)
        }
    }

    func findByID(_ id: Int) async throws -> ReleaseRecord? {
        let rows = try await db.query("SELECT * FROM releases WHERE id = ?", [.integer(id)])
        return rows.first.map(Self.record(from:))
    }

    func list(appID: Int) async throws -> [ReleaseRecord] {
        let rows = try await db.query(
            "SELECT * FROM releases WHERE app_id = ? ORDER BY created_at DESC, id DESC",
            [.integer(appID)]
        )
        return rows.map(Self.record(from:))
    }

    func artifacts(releaseID: Int) async throws -> [ArtifactRecord] {
        let rows = try await db.query(
            "SELECT * FROM release_artifacts WHERE release_id = ? ORDER BY id",
            [.integer(releaseID)]
        )
        return rows.map(Self.artifact(from:))
    }

    func update(id: Int, releaseNotes: String??, status: String?, isProtected: Bool?) async throws -> ReleaseRecord? {
        var sets: [String] = []
        var binds: [SQLiteData] = []
        if let releaseNotes {
            sets.append("release_notes = ?")
            binds.append(releaseNotes.map(SQLiteData.text) ?? .null)
        }
        if let status {
            sets.append("status = ?")
            binds.append(.text(status))
        }
        if let isProtected {
            sets.append("is_protected = ?")
            binds.append(.integer(isProtected ? 1 : 0))
        }
        guard !sets.isEmpty else { return try await findByID(id) }
        binds.append(.integer(id))
        // The status of a deleted release never changes (its files are
        // gone). Checked in the statement itself, so a release the
        // retention job deletes concurrently is not revived either; the
        // caller sees the unchanged status in the returned record.
        let guardDeleted = status != nil ? " AND status <> 'deleted'" : ""
        try await db.execute(
            "UPDATE releases SET \(sets.joined(separator: ", ")) WHERE id = ?\(guardDeleted)", binds
        )
        return try await findByID(id)
    }

    static func record(from row: SQLiteRow) -> ReleaseRecord {
        let idValue: Int = row.column("id")?.integer ?? 0
        let appIDValue: Int = row.column("app_id")?.integer ?? 0
        let uploadedByUser: Int? = row.column("uploaded_by_user_id")?.integer
        let uploadedByToken: Int? = row.column("uploaded_by_token_id")?.integer
        let protectedValue: Int = row.column("is_protected")?.integer ?? 0
        return ReleaseRecord(
            id: idValue,
            appID: appIDValue,
            version: row.column("version")?.string ?? "",
            buildNumber: row.column("build_number")?.string ?? "",
            releaseNotes: row.column("release_notes")?.string,
            uploadedByUserID: uploadedByUser,
            uploadedByTokenID: uploadedByToken,
            status: row.column("status")?.string ?? "",
            isProtected: protectedValue != 0,
            createdAt: row.column("created_at")?.string ?? ""
        )
    }

    static func artifact(from row: SQLiteRow) -> ArtifactRecord {
        ArtifactRecord(
            id: Int(row.column("id")?.integer ?? 0),
            releaseID: Int(row.column("release_id")?.integer ?? 0),
            kind: row.column("kind")?.string ?? "",
            abi: row.column("abi")?.string,
            fileName: row.column("file_name")?.string ?? "",
            storagePath: row.column("storage_path")?.string ?? "",
            size: Int(row.column("size")?.integer ?? 0),
            sha256: row.column("sha256")?.string ?? "",
            contentType: row.column("content_type")?.string ?? "",
            profileType: row.column("profile_type")?.string,
            profileExpiresAt: row.column("profile_expires_at")?.string,
            signingCertExpiresAt: row.column("signing_cert_expires_at")?.string,
            createdAt: row.column("created_at")?.string ?? ""
        )
    }
}

// MARK: - Daily maintenance (retention, expiry notification, temp cleanup)

/// The retention policy (docs/spec.md §10): per app, a release is deleted
/// when it is both outside the newest `keepLatest` and older than
/// `maxAgeDays`. Protected releases and each app's newest active release
/// are always excluded. Step 5 adds one more exclusion (releases pinned
/// by a distribution page) through `extraExcludedReleaseIDs`.
struct RetentionPolicy: Sendable {
    var keepLatest = 10
    var maxAgeDays = 90
    var extraExcludedReleaseIDs: Set<Int> = []
}

enum ReleaseMaintenance {
    /// Applies the retention policy: deletes artifact files and marks the
    /// releases `deleted` (rows stay as metadata, docs/spec.md §10).
    /// Returns the deleted release IDs and the freed byte count.
    static func applyRetention(
        db: Database,
        buildsDir: String,
        policy: RetentionPolicy = RetentionPolicy(),
        audit: AuditLogRepository,
        now: Date = Date(),
        logger: Logger
    ) async throws -> (deletedIDs: [Int], freedBytes: Int) {
        let cutoff = SessionRepository.format(now.addingTimeInterval(-Double(policy.maxAgeDays) * 24 * 3600))
        var deletedIDs: [Int] = []
        var freedBytes = 0

        let appRows = try await db.query("SELECT id FROM apps ORDER BY id")
        for appRow in appRows {
            let appID = Int(appRow.column("id")?.integer ?? 0)
            let releases = try await ReleaseRepository(db: db).list(appID: appID)
            let newestActiveID = releases.first { $0.status == "active" }?.id
            for (index, release) in releases.enumerated() {
                guard index >= policy.keepLatest,
                      release.createdAt < cutoff,
                      release.status == "active" || release.status == "disabled",
                      !release.isProtected,
                      release.id != newestActiveID,
                      !policy.extraExcludedReleaseIDs.contains(release.id)
                else { continue }

                let artifacts = try await ReleaseRepository(db: db).artifacts(releaseID: release.id)
                var releaseBytes = 0
                var parentDirs: Set<String> = []
                for artifact in artifacts {
                    let path = (buildsDir as NSString).appendingPathComponent(artifact.storagePath)
                    parentDirs.insert((path as NSString).deletingLastPathComponent)
                    let attributes = try? FileManager.default.attributesOfItem(atPath: path)
                    if let size = attributes?[.size] as? Int {
                        releaseBytes += size
                    }
                    do {
                        try FileManager.default.removeItem(atPath: path)
                    } catch {
                        logger.warning("Retention: could not delete \(path): \(error)")
                    }
                }
                // Remove the release's directory once it is empty, so
                // deleted releases do not leave empty directories behind.
                // (removeItem is only called on directories verified to
                // be empty — it would otherwise delete recursively.)
                for dir in parentDirs {
                    if let contents = try? FileManager.default.contentsOfDirectory(atPath: dir),
                       contents.isEmpty {
                        try? FileManager.default.removeItem(atPath: dir)
                    }
                }
                try await db.execute(
                    "UPDATE releases SET status = 'deleted' WHERE id = ?",
                    [.integer(release.id)]
                )
                deletedIDs.append(release.id)
                freedBytes += releaseBytes
            }
        }

        if !deletedIDs.isEmpty {
            let details = "{\"deleted_release_ids\":[\(deletedIDs.map(String.init).joined(separator: ","))],\"freed_bytes\":\(freedBytes)}"
            try await audit.record(
                actor: .system, action: "release.auto_deleted",
                detailsJSON: details
            )
        }
        return (deletedIDs, freedBytes)
    }

    struct ExpiringItem: Sendable {
        let artifactID: Int
        let appName: String
        let version: String
        let buildNumber: String
        let kind: String // "profile" or "signing_cert"
        let expiresAt: String
    }

    /// iOS artifacts of active releases whose provisioning profile or
    /// signing certificate expires within `days` (docs/spec.md §10).
    static func expiringProfiles(db: Database, days: Int = 30, now: Date = Date()) async throws -> [ExpiringItem] {
        let horizon = SessionRepository.format(now.addingTimeInterval(Double(days) * 24 * 3600))
        let rows = try await db.query(
            """
            SELECT apps.name AS app_name, releases.version AS version, releases.build_number AS build_number,
                   release_artifacts.id AS artifact_id,
                   release_artifacts.profile_expires_at AS profile_expires_at,
                   release_artifacts.signing_cert_expires_at AS signing_cert_expires_at
            FROM release_artifacts
            JOIN releases ON releases.id = release_artifacts.release_id
            JOIN apps ON apps.id = releases.app_id
            WHERE releases.status = 'active' AND release_artifacts.kind = 'ios-ipa'
              AND (release_artifacts.profile_expires_at <= ? OR release_artifacts.signing_cert_expires_at <= ?)
            ORDER BY apps.id, releases.id
            """,
            [.text(horizon), .text(horizon)]
        )
        var items: [ExpiringItem] = []
        for row in rows {
            let artifactID = Int(row.column("artifact_id")?.integer ?? 0)
            if let expires = row.column("profile_expires_at")?.string, expires <= horizon {
                items.append(ExpiringItem(
                    artifactID: artifactID,
                    appName: row.column("app_name")?.string ?? "",
                    version: row.column("version")?.string ?? "",
                    buildNumber: row.column("build_number")?.string ?? "",
                    kind: "profile", expiresAt: expires
                ))
            }
            if let expires = row.column("signing_cert_expires_at")?.string, expires <= horizon {
                items.append(ExpiringItem(
                    artifactID: artifactID,
                    appName: row.column("app_name")?.string ?? "",
                    version: row.column("version")?.string ?? "",
                    buildNumber: row.column("build_number")?.string ?? "",
                    kind: "signing_cert", expiresAt: expires
                ))
            }
        }
        return items
    }

    /// Sends one notification mail per admin about profiles/certificates
    /// expiring within 30 days. Returns the number of mails queued.
    ///
    /// The specification asks for a daily-job notification once an expiry
    /// is within 30 days; it does not ask for the same release to be
    /// mailed about every day until it expires. Each (artifact, kind,
    /// expiry) is therefore announced once and recorded in
    /// `expiry_notifications`; a new artifact or a changed expiry date is
    /// a new announcement.
    static func notifyExpiringProfiles(
        db: Database,
        outbox: EmailOutboxRepository,
        now: Date = Date()
    ) async throws -> Int {
        let items = try await expiringProfiles(db: db, now: now)
        guard !items.isEmpty else { return 0 }
        let admins = try await UserRepository(db: db).activeAdmins()
        guard !admins.isEmpty else { return 0 }
        var fresh: [ExpiringItem] = []
        for item in items {
            let rows = try await db.query(
                """
                SELECT COUNT(*) AS c FROM expiry_notifications
                WHERE artifact_id = ? AND kind = ? AND expires_at = ?
                """,
                [.integer(item.artifactID), .text(item.kind), .text(item.expiresAt)]
            )
            if Int(rows.first?.column("c")?.integer ?? 0) == 0 {
                fresh.append(item)
            }
        }
        guard !fresh.isEmpty else { return 0 }
        var lines = ["配布中の iOS リリースで、プロファイルまたは署名証明書の有効期限が30日以内に切れるものがあります。", ""]
        for item in fresh {
            let label = item.kind == "profile" ? "プロファイル" : "署名証明書"
            lines.append("- \(item.appName) \(item.version) (\(item.buildNumber)): \(label) — \(item.expiresAt)")
        }
        lines.append("")
        lines.append("期限切れのビルドはインストールできなくなります。再ビルドをご検討ください。")
        let body = lines.joined(separator: "\n")
        let freshItems = fresh
        // Queueing the mails and recording that they were announced must
        // succeed or fail together. Otherwise a failure part-way through
        // could leave some admins mailed without a record, and the next
        // daily job would mail those admins again.
        try await db.transaction {
            for admin in admins {
                try await outbox.enqueue(
                    recipient: admin.email, kind: "other",
                    subject: "OTA Box: プロファイル・証明書の有効期限が近づいています", body: body
                )
            }
            for item in freshItems {
                try await db.execute(
                    """
                    INSERT OR IGNORE INTO expiry_notifications (artifact_id, kind, expires_at, notified_at)
                    VALUES (?, ?, ?, ?)
                    """,
                    [.integer(item.artifactID), .text(item.kind), .text(item.expiresAt), .text(nowISO8601())]
                )
            }
        }
        return admins.count
    }

    /// Removes leftover files from the upload temp directory. Called at
    /// startup (everything there is stale: no upload can be in flight yet)
    /// and from the daily job (only files older than the threshold).
    @discardableResult
    static func cleanupUploadTemp(buildsDir: String, olderThan: TimeInterval, now: Date = Date(), logger: Logger) -> Int {
        let tempDir = (buildsDir as NSString).appendingPathComponent(".tmp")
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(atPath: tempDir) else { return 0 }
        var removed = 0
        for entry in entries {
            let path = (tempDir as NSString).appendingPathComponent(entry)
            let attributes = try? fm.attributesOfItem(atPath: path)
            let modified = attributes?[.modificationDate] as? Date ?? now
            if now.timeIntervalSince(modified) >= olderThan {
                do {
                    try fm.removeItem(atPath: path)
                    removed += 1
                } catch {
                    logger.warning("Temp cleanup: could not remove \(path): \(error)")
                }
            }
        }
        return removed
    }
}

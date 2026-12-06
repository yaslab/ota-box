import Foundation
import Logging
import SQLiteNIO

// MARK: - Daily maintenance (retention, expiry notification, temp cleanup)

/// The retention policy (docs/spec.md §10): per app, a release is deleted
/// when it is both outside the newest `keepLatest` and older than
/// `maxAgeDays`. Protected releases and each app's newest active release
/// are always excluded, as are releases pinned by a distribution page
/// that is neither revoked nor expired (docs/spec.md §10).
/// `extraExcludedReleaseIDs` remains as an additional exclusion hook.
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
        let cutoff = Timestamp.format(now.addingTimeInterval(-Double(policy.maxAgeDays) * 24 * 3600))
        // Releases pinned by a distribution page that is still usable
        // are excluded; revoked and expired pages do not protect their
        // pinned release (docs/spec.md §10).
        let pinnedRows = try await db.query(
            """
            SELECT pinned_release_id FROM distribution_pages
            WHERE release_mode = 'pinned'
              AND status = 'active'
              AND (expires_at IS NULL OR expires_at > ?)
              AND pinned_release_id IS NOT NULL
            """,
            [.text(Timestamp.format(now))]
        )
        let pinnedReleaseIDs = Set(pinnedRows.compactMap {
            $0.column("pinned_release_id")?.integer.map { Int($0) }
        })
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
                      !policy.extraExcludedReleaseIDs.contains(release.id),
                      !pinnedReleaseIDs.contains(release.id)
                else { continue }

                let artifacts = try await ReleaseRepository(db: db).artifacts(releaseID: release.id)
                var releaseBytes = 0
                var parentDirs: Set<String> = []
                // The extracted icon is a file of this release too; delete
                // it with the artifacts so the directory can go away.
                var filePaths = artifacts.map(\.storagePath)
                if let iconPath = release.iconPath, !filePaths.contains(iconPath) {
                    filePaths.append(iconPath)
                }
                for storagePath in filePaths {
                    let path = (buildsDir as NSString).appendingPathComponent(storagePath)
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
        let horizon = Timestamp.format(now.addingTimeInterval(Double(days) * 24 * 3600))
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
                    [.integer(item.artifactID), .text(item.kind), .text(item.expiresAt), .text(Timestamp.now())]
                )
            }
        }
        return admins.count
    }

    /// Removes leftover files from the upload temp directory. Called at
    /// startup (everything there is stale: no upload can be in flight yet)
    /// and from the daily job (only files older than the threshold).
    @discardableResult
    static func cleanupUploadTemp(uploadTempDir: String, olderThan: TimeInterval, now: Date = Date(), logger: Logger) -> Int {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(atPath: uploadTempDir) else { return 0 }
        var removed = 0
        for entry in entries {
            let path = (uploadTempDir as NSString).appendingPathComponent(entry)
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

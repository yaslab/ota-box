import Foundation
import SQLiteNIO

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
    let iconPath: String?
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
    // Filled in when the uploaded file is moved into place. The initial
    // empty storagePath is a placeholder and is always overwritten by
    // the move step before registration.
    var fileName: String
    var storagePath: String
    let size: Int
    let sha256: String
    let contentType: String
    let profileType: String?
    let profileExpiresAt: String?
    let signingCertExpiresAt: String?
    let provisionedDevices: [String]
}

enum ReleaseRepositoryError: Error, Equatable {
    /// The app's platform changed after the upload started, so the
    /// artifacts being registered no longer belong to that platform.
    case platformChanged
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
        expectedPlatform: String? = nil,
        version: String,
        buildNumber: String,
        releaseNotes: String?,
        uploadedByUserID: Int?,
        uploadedByTokenID: Int?,
        iconPath: String? = nil,
        artifacts: [NewArtifact],
        auditRecord: (actor: AuditActor, action: String, ipAddress: String?, detailsJSON: String?)? = nil
    ) async throws -> (release: ReleaseRecord, artifacts: [ArtifactRecord]) {
        try await db.transaction {
            // The upload flow reads the app before receiving and
            // extracting the files, which can take a while. If the
            // platform changed in the meantime (possible only while the
            // app still had no releases), registering these artifacts
            // would leave them under the wrong platform, so refuse.
            // Checked inside the transaction so a platform change cannot
            // slip between the check and the INSERT.
            if let expectedPlatform {
                let appRows = try await db.query(
                    "SELECT platform FROM apps WHERE id = ?", [.integer(appID)]
                )
                guard appRows.first?.column("platform")?.string == expectedPlatform else {
                    throw ReleaseRepositoryError.platformChanged
                }
            }
            let now = Timestamp.now()
            try await db.execute(
                """
                INSERT INTO releases (app_id, version, build_number, release_notes, uploaded_by_user_id, uploaded_by_token_id, status, is_protected, icon_path, created_at)
                VALUES (?, ?, ?, ?, ?, ?, 'active', 0, ?, ?)
                """,
                [
                    .integer(appID), .text(version), .text(buildNumber),
                    releaseNotes.map(SQLiteData.text) ?? .null,
                    uploadedByUserID.map(SQLiteData.integer) ?? .null,
                    uploadedByTokenID.map(SQLiteData.integer) ?? .null,
                    iconPath.map(SQLiteData.text) ?? .null,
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
                created.append(
                    ArtifactRecord(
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
                uploadedByTokenID: uploadedByTokenID, status: "active", isProtected: false,
                iconPath: iconPath, createdAt: now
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
            iconPath: row.column("icon_path")?.string,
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

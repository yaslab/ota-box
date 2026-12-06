import Foundation
import SQLiteNIO

struct APITokenRecord: Sendable {
    let id: Int
    let name: String
    let kind: String
    let appID: Int
    let createdByUserID: Int
    let createdAt: String
    let expiresAt: String?
    let lastUsedAt: String?
    let revokedAt: String?
}

/// API tokens for CI uploads and the version-check API (docs/spec.md §6.1,
/// docs/design/security.md). A token is bound to exactly one app and one
/// kind. The value carries an identifying prefix and is shown exactly once;
/// only its SHA-256 hash is stored.
struct APITokenRepository: Sendable {
    let db: Database

    static func prefix(kind: String) -> String {
        kind == "upload" ? "obu_" : "obv_"
    }

    enum CreateError: Error {
        /// Upload tokens must expire, at most one year out.
        case expiryRequired
        case expiryTooFar
        /// An expiry at or before the current time would create a token
        /// that can never be used; reject it instead of storing it.
        case expiryInPast
    }

    struct CreatedToken: Sendable {
        let record: APITokenRecord
        /// The raw token value. Returned once and never stored.
        let value: String
    }

    func create(name: String, kind: String, appID: Int, createdByUserID: Int, expiresAt: Date?, now: Date = Date()) async throws -> CreatedToken {
        if let expiresAt, expiresAt <= now { throw CreateError.expiryInPast }
        if kind == "upload" {
            guard let expiresAt else { throw CreateError.expiryRequired }
            if expiresAt > now.addingTimeInterval(366 * 24 * 3600) { throw CreateError.expiryTooFar }
        }
        let value = Self.prefix(kind: kind) + CryptoHelpers.randomToken()
        let nowString = SessionRepository.format(now)
        let expiresString = expiresAt.map(SessionRepository.format)
        try await db.execute(
            """
            INSERT INTO api_tokens (name, token_hash, kind, app_id, created_by_user_id, created_at, expires_at)
            VALUES (?, ?, ?, ?, ?, ?, ?)
            """,
            [
                .text(name),
                .text(CryptoHelpers.sha256Hex(value)),
                .text(kind),
                .integer(appID),
                .integer(createdByUserID),
                .text(nowString),
                expiresString.map(SQLiteData.text) ?? .null,
            ]
        )
        let rows = try await db.query("SELECT last_insert_rowid() AS id")
        let id = Int(rows.first?.column("id")?.integer ?? 0)
        let record = APITokenRecord(
            id: id, name: name, kind: kind, appID: appID, createdByUserID: createdByUserID,
            createdAt: nowString, expiresAt: expiresString, lastUsedAt: nil, revokedAt: nil
        )
        return CreatedToken(record: record, value: value)
    }

    /// Verifies a presented token value. On success the record is returned
    /// and `last_used_at` is updated. Revoked and expired tokens fail.
    func authenticate(value: String, now: Date = Date()) async throws -> APITokenRecord? {
        let hash = CryptoHelpers.sha256Hex(value)
        let rows = try await db.query("SELECT * FROM api_tokens WHERE token_hash = ?", [.text(hash)])
        guard let row = rows.first,
              let storedHash = row.column("token_hash")?.string,
              CryptoHelpers.constantTimeEqual(storedHash, hash),
              row.column("revoked_at")?.isNull ?? false
        else { return nil }
        if let expiresString = row.column("expires_at")?.string,
           let expires = SessionRepository.parse(expiresString),
           expires <= now {
            return nil
        }
        let record = Self.record(from: row)
        try await db.execute(
            "UPDATE api_tokens SET last_used_at = ? WHERE id = ?",
            [.text(SessionRepository.format(now)), .integer(record.id)]
        )
        return record
    }

    func list() async throws -> [APITokenRecord] {
        let rows = try await db.query("SELECT * FROM api_tokens ORDER BY id")
        return rows.map(Self.record(from:))
    }

    func findByID(_ id: Int) async throws -> APITokenRecord? {
        let rows = try await db.query("SELECT * FROM api_tokens WHERE id = ?", [.integer(id)])
        return rows.first.map(Self.record(from:))
    }

    func revoke(id: Int) async throws {
        try await db.execute(
            "UPDATE api_tokens SET revoked_at = ? WHERE id = ? AND revoked_at IS NULL",
            [.text(nowISO8601()), .integer(id)]
        )
    }

    static func record(from row: SQLiteRow) -> APITokenRecord {
        APITokenRecord(
            id: Int(row.column("id")?.integer ?? 0),
            name: row.column("name")?.string ?? "",
            kind: row.column("kind")?.string ?? "",
            appID: Int(row.column("app_id")?.integer ?? 0),
            createdByUserID: Int(row.column("created_by_user_id")?.integer ?? 0),
            createdAt: row.column("created_at")?.string ?? "",
            expiresAt: row.column("expires_at")?.string,
            lastUsedAt: row.column("last_used_at")?.string,
            revokedAt: row.column("revoked_at")?.string
        )
    }
}

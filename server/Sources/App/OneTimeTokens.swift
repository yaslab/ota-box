import Foundation
import SQLiteNIO

struct OneTimeTokenRecord: Sendable {
    let id: Int
    let userID: Int
    let kind: String
    let expiresAt: Date
    let failedAttempts: Int
}

/// One-time tokens for activation, password reset and TOTP re-registration
/// links (docs/design/security.md). Values are 256-bit random; only the
/// SHA-256 hash is stored. Issuing a new token invalidates unused ones of
/// the same kind for the same user, and five failed attempts invalidate a
/// token whose flow involves password or TOTP input.
struct OneTimeTokenRepository: Sendable {
    let db: Database

    static let maxFailedAttempts = 5

    static func lifetime(kind: String) -> TimeInterval {
        switch kind {
        case "activation": return 72 * 3600
        case "password_reset": return 3600
        case "totp_reset": return 24 * 3600
        default: return 3600
        }
    }

    /// Issues a token and returns the raw value (for the emailed link).
    func issue(userID: Int, kind: String, now: Date = Date()) async throws -> String {
        let raw = CryptoHelpers.randomToken()
        try await db.transaction {
            try await db.execute(
                "DELETE FROM one_time_tokens WHERE user_id = ? AND kind = ? AND used_at IS NULL",
                [.integer(userID), .text(kind)]
            )
            try await db.execute(
                """
                INSERT INTO one_time_tokens (user_id, kind, token_hash, expires_at, failed_attempts, created_at)
                VALUES (?, ?, ?, ?, 0, ?)
                """,
                [
                    .integer(userID),
                    .text(kind),
                    .text(CryptoHelpers.sha256Hex(raw)),
                    .text(SessionRepository.format(now.addingTimeInterval(Self.lifetime(kind: kind)))),
                    .text(SessionRepository.format(now)),
                ]
            )
        }
        return raw
    }

    /// Finds a usable token by its raw value and expected kind.
    func findValid(raw: String, kind: String, now: Date = Date()) async throws -> OneTimeTokenRecord? {
        let rows = try await db.query(
            "SELECT * FROM one_time_tokens WHERE token_hash = ? AND kind = ?",
            [.text(CryptoHelpers.sha256Hex(raw)), .text(kind)]
        )
        guard let row = rows.first,
              row.column("used_at")?.isNull ?? false,
              let expires = SessionRepository.parse(row.column("expires_at")?.string ?? ""),
              expires > now
        else { return nil }
        return OneTimeTokenRecord(
            id: Int(row.column("id")?.integer ?? 0),
            userID: Int(row.column("user_id")?.integer ?? 0),
            kind: kind,
            expiresAt: expires,
            failedAttempts: Int(row.column("failed_attempts")?.integer ?? 0)
        )
    }

    func markUsed(id: Int) async throws {
        try await db.execute(
            "UPDATE one_time_tokens SET used_at = ? WHERE id = ?",
            [.text(nowISO8601()), .integer(id)]
        )
    }

    /// Records a failed password/TOTP attempt against the token and
    /// invalidates it once the limit is reached. Returns the new count.
    @discardableResult
    func recordFailure(id: Int) async throws -> Int {
        try await db.execute(
            "UPDATE one_time_tokens SET failed_attempts = failed_attempts + 1 WHERE id = ?",
            [.integer(id)]
        )
        let rows = try await db.query("SELECT failed_attempts FROM one_time_tokens WHERE id = ?", [.integer(id)])
        let count = Int(rows.first?.column("failed_attempts")?.integer ?? 0)
        if count >= Self.maxFailedAttempts {
            try await db.execute("DELETE FROM one_time_tokens WHERE id = ?", [.integer(id)])
        }
        return count
    }
}

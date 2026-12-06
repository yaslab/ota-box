import Foundation
import SQLiteNIO

struct SessionRecord: Sendable {
    let id: Int
    let userID: Int
    let createdAt: Date
    let lastAccessedAt: Date
    let expiresAt: Date
    let ipAddress: String?
    let userAgent: String?
    let totpVerified: Bool
    let csrfToken: String
}

/// Sessions (docs/design/security.md). The cookie carries a 256-bit random
/// ID; only its SHA-256 hash is stored. The pre-authentication state after
/// the password check is also a session row, with `totpVerified == false`
/// and a five-minute lifetime, under a different cookie name.
struct SessionRepository: Sendable {
    let db: Database

    static let sessionCookieName = "__Host-ota_session"
    static let preAuthCookieName = "__Host-ota_preauth"
    static let preAuthLifetime: TimeInterval = 5 * 60

    /// Idle and absolute lifetimes by role (docs/spec.md §6.2).
    static func idleLifetime(role: String) -> TimeInterval {
        role == "admin" ? 24 * 3600 : 30 * 24 * 3600
    }
    static func absoluteLifetime(role: String) -> TimeInterval {
        role == "admin" ? 7 * 24 * 3600 : 90 * 24 * 3600
    }

    struct CreatedSession: Sendable {
        let record: SessionRecord
        /// The raw session ID for the cookie. Never stored.
        let rawID: String
    }

    func create(userID: Int, role: String, totpVerified: Bool, ipAddress: String?, userAgent: String?, now: Date = Date()) async throws -> CreatedSession {
        let rawID = CryptoHelpers.randomToken()
        let csrf = CryptoHelpers.randomToken()
        let lifetime = totpVerified
            ? min(Self.idleLifetime(role: role), Self.absoluteLifetime(role: role))
            : Self.preAuthLifetime
        let expires = now.addingTimeInterval(lifetime)
        let nowString = Self.format(now)
        try await db.execute(
            """
            INSERT INTO sessions (user_id, session_id_hash, csrf_token, created_at, last_accessed_at, expires_at, ip_address, user_agent, totp_verified)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
            """,
            [
                .integer(userID),
                .text(CryptoHelpers.sha256Hex(rawID)),
                .text(csrf),
                .text(nowString),
                .text(nowString),
                .text(Self.format(expires)),
                ipAddress.map(SQLiteData.text) ?? .null,
                userAgent.map(SQLiteData.text) ?? .null,
                .integer(totpVerified ? 1 : 0),
            ]
        )
        let rows = try await db.query("SELECT last_insert_rowid() AS id")
        let id = Int(rows.first?.column("id")?.integer ?? 0)
        let record = SessionRecord(
            id: id, userID: userID, createdAt: now, lastAccessedAt: now, expiresAt: expires,
            ipAddress: ipAddress, userAgent: userAgent, totpVerified: totpVerified, csrfToken: csrf
        )
        return CreatedSession(record: record, rawID: rawID)
    }

    /// Looks up a session by its raw cookie value and validates expiry.
    /// Full sessions slide: the caller passes the user's role and this
    /// method extends the idle expiry (bounded by the absolute lifetime).
    /// Expired rows are deleted and reported as missing.
    func validate(rawID: String, role: String, now: Date = Date()) async throws -> SessionRecord? {
        let rows = try await db.query(
            "SELECT * FROM sessions WHERE session_id_hash = ?",
            [.text(CryptoHelpers.sha256Hex(rawID))]
        )
        guard let row = rows.first, var record = Self.record(from: row) else { return nil }
        if record.expiresAt <= now {
            try await delete(id: record.id)
            return nil
        }
        if record.totpVerified {
            let newExpiry = min(
                record.createdAt.addingTimeInterval(Self.absoluteLifetime(role: role)),
                now.addingTimeInterval(Self.idleLifetime(role: role))
            )
            if newExpiry <= now {
                try await delete(id: record.id)
                return nil
            }
            try await db.execute(
                "UPDATE sessions SET last_accessed_at = ?, expires_at = ? WHERE id = ?",
                [.text(Self.format(now)), .text(Self.format(newExpiry)), .integer(record.id)]
            )
            record = SessionRecord(
                id: record.id, userID: record.userID, createdAt: record.createdAt,
                lastAccessedAt: now, expiresAt: newExpiry, ipAddress: record.ipAddress,
                userAgent: record.userAgent, totpVerified: record.totpVerified, csrfToken: record.csrfToken
            )
        }
        return record
    }

    /// Looks up a session row by its raw cookie value without expiry
    /// checks or sliding. Used to find the owning user before `validate`.
    func peek(rawID: String) async throws -> SessionRecord? {
        let rows = try await db.query(
            "SELECT * FROM sessions WHERE session_id_hash = ?",
            [.text(CryptoHelpers.sha256Hex(rawID))]
        )
        return rows.first.flatMap(Self.record(from:))
    }

    func findByID(_ id: Int) async throws -> SessionRecord? {
        let rows = try await db.query("SELECT * FROM sessions WHERE id = ?", [.integer(id)])
        return rows.first.flatMap(Self.record(from:))
    }

    func listForUser(userID: Int) async throws -> [SessionRecord] {
        let rows = try await db.query("SELECT * FROM sessions WHERE user_id = ? ORDER BY last_accessed_at DESC", [.integer(userID)])
        return rows.compactMap(Self.record(from:))
    }

    func delete(id: Int) async throws {
        try await db.execute("DELETE FROM sessions WHERE id = ?", [.integer(id)])
    }

    func deleteAll(userID: Int) async throws {
        try await db.execute("DELETE FROM sessions WHERE user_id = ?", [.integer(userID)])
    }

    func deleteAllExcept(userID: Int, keepID: Int) async throws {
        try await db.execute("DELETE FROM sessions WHERE user_id = ? AND id != ?", [.integer(userID), .integer(keepID)])
    }

    static func format(_ date: Date) -> String {
        ISO8601DateFormatter().string(from: date)
    }

    static func parse(_ string: String) -> Date? {
        ISO8601DateFormatter().date(from: string)
    }

    static func record(from row: SQLiteRow) -> SessionRecord? {
        guard let created = parse(row.column("created_at")?.string ?? ""),
              let last = parse(row.column("last_accessed_at")?.string ?? ""),
              let expires = parse(row.column("expires_at")?.string ?? "")
        else { return nil }
        return SessionRecord(
            id: Int(row.column("id")?.integer ?? 0),
            userID: Int(row.column("user_id")?.integer ?? 0),
            createdAt: created,
            lastAccessedAt: last,
            expiresAt: expires,
            ipAddress: row.column("ip_address")?.string,
            userAgent: row.column("user_agent")?.string,
            totpVerified: (row.column("totp_verified")?.integer ?? 0) != 0,
            csrfToken: row.column("csrf_token")?.string ?? ""
        )
    }
}

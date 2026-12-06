import Foundation
import SQLiteNIO

struct UserRecord: Sendable {
    let id: Int
    let name: String
    let email: String
    let passwordHash: String?
    /// TOTP secret, AES-GCM encrypted with the KeyStore (nil before registration).
    let totpSecretEncrypted: Data?
    let totpLastUsedStep: Int?
    let role: String
    let status: String
    let createdAt: String
    let passwordChangedAt: String?

    var isAdmin: Bool { role == "admin" }
    var isActive: Bool { status == "active" }
}

struct UserRepository: Sendable {
    let db: Database

    func create(name: String, email: String, role: String) async throws -> UserRecord {
        let now = Timestamp.now()
        try await db.execute(
            "INSERT INTO users (name, email, role, status, created_at) VALUES (?, ?, ?, 'invited', ?)",
            [.text(name), .text(email), .text(role), .text(now)]
        )
        let rows = try await db.query("SELECT last_insert_rowid() AS id")
        let id = Int(rows.first?.column("id")?.integer ?? 0)
        return UserRecord(
            id: id, name: name, email: email, passwordHash: nil, totpSecretEncrypted: nil,
            totpLastUsedStep: nil, role: role, status: "invited", createdAt: now, passwordChangedAt: nil
        )
    }

    func findByEmail(_ email: String) async throws -> UserRecord? {
        let rows = try await db.query("SELECT * FROM users WHERE email = ? COLLATE NOCASE", [.text(email)])
        return rows.first.map(Self.record(from:))
    }

    func findByID(_ id: Int) async throws -> UserRecord? {
        let rows = try await db.query("SELECT * FROM users WHERE id = ?", [.integer(id)])
        return rows.first.map(Self.record(from:))
    }

    func list() async throws -> [UserRecord] {
        let rows = try await db.query("SELECT * FROM users ORDER BY id")
        return rows.map(Self.record(from:))
    }

    /// Active administrators, for alerts and the last-admin guard.
    func activeAdmins() async throws -> [UserRecord] {
        let rows = try await db.query("SELECT * FROM users WHERE role = 'admin' AND status = 'active' ORDER BY id")
        return rows.map(Self.record(from:))
    }

    func setPasswordHash(userID: Int, hash: String) async throws {
        try await db.execute(
            "UPDATE users SET password_hash = ?, password_changed_at = ? WHERE id = ?",
            [.text(hash), .text(Timestamp.now()), .integer(userID)]
        )
    }

    func setTOTPSecret(userID: Int, encrypted: Data?, lastUsedStep: Int?) async throws {
        try await db.execute(
            "UPDATE users SET totp_secret = ?, totp_last_used_step = ? WHERE id = ?",
            [
                encrypted.map { SQLiteData.blob(ByteBuffer(bytes: $0)) } ?? .null,
                lastUsedStep.map(SQLiteData.integer) ?? .null,
                .integer(userID),
            ]
        )
    }

    /// Atomically claims a TOTP step as used.
    ///
    /// The `WHERE` clause makes the check and the update one statement:
    /// the step is recorded only when it is newer than the step already
    /// stored. `RETURNING` tells the caller whether this request won.
    /// Two concurrent requests presenting the same code can both pass the
    /// cryptographic check, but only one can claim the step.
    func consumeTOTPStep(userID: Int, step: Int) async throws -> Bool {
        let rows = try await db.query(
            """
            UPDATE users SET totp_last_used_step = ?
            WHERE id = ? AND (totp_last_used_step IS NULL OR totp_last_used_step < ?)
            RETURNING id
            """,
            [.integer(step), .integer(userID), .integer(step)]
        )
        return !rows.isEmpty
    }

    func updateProfile(userID: Int, name: String?, email: String?, role: String?, status: String?) async throws {
        if let name {
            try await db.execute("UPDATE users SET name = ? WHERE id = ?", [.text(name), .integer(userID)])
        }
        if let email {
            try await db.execute("UPDATE users SET email = ? WHERE id = ?", [.text(email), .integer(userID)])
        }
        if let role {
            try await db.execute("UPDATE users SET role = ? WHERE id = ?", [.text(role), .integer(userID)])
        }
        if let status {
            try await db.execute("UPDATE users SET status = ? WHERE id = ?", [.text(status), .integer(userID)])
        }
    }

    static func record(from row: SQLiteRow) -> UserRecord {
        UserRecord(
            id: Int(row.column("id")?.integer ?? 0),
            name: row.column("name")?.string ?? "",
            email: row.column("email")?.string ?? "",
            passwordHash: row.column("password_hash")?.string,
            totpSecretEncrypted: row.column("totp_secret")?.blob.map { Data($0.readableBytesView) },
            totpLastUsedStep: row.column("totp_last_used_step")?.integer.map { Int($0) },
            role: row.column("role")?.string ?? "",
            status: row.column("status")?.string ?? "",
            createdAt: row.column("created_at")?.string ?? "",
            passwordChangedAt: row.column("password_changed_at")?.string
        )
    }
}

/// Recovery codes: hashes only, single use (docs/design/security.md).
struct RecoveryCodeRepository: Sendable {
    let db: Database

    /// Replaces all codes of the user with a fresh set of ten and returns
    /// the plaintext codes (shown exactly once, to the user).
    func issue(userID: Int) async throws -> [String] {
        let codes = RecoveryCodes.generate()
        try await db.transaction {
            try await db.execute("DELETE FROM recovery_codes WHERE user_id = ?", [.integer(userID)])
            for code in codes {
                try await db.execute(
                    "INSERT INTO recovery_codes (user_id, code_hash, created_at) VALUES (?, ?, ?)",
                    [.integer(userID), .text(RecoveryCodes.hash(code)), .text(Timestamp.now())]
                )
            }
        }
        return codes
    }

    /// Consumes a code if it matches an unused one. Returns false otherwise.
    ///
    /// The hash is matched in Swift so the comparison stays constant-time,
    /// but the final state change is a conditional update: it succeeds
    /// only while `used_at` is still NULL. If two concurrent requests
    /// present the same code, exactly one update returns a row.
    func consume(userID: Int, code: String) async throws -> Bool {
        let hash = RecoveryCodes.hash(code)
        let rows = try await db.query(
            "SELECT id, code_hash FROM recovery_codes WHERE user_id = ? AND used_at IS NULL",
            [.integer(userID)]
        )
        for row in rows {
            guard let stored = row.column("code_hash")?.string,
                  CryptoHelpers.constantTimeEqual(stored, hash),
                  let id = row.column("id")?.integer
            else { continue }
            let updated = try await db.query(
                """
                UPDATE recovery_codes SET used_at = ?
                WHERE id = ? AND used_at IS NULL
                RETURNING id
                """,
                [.text(Timestamp.now()), .integer(Int(id))]
            )
            return !updated.isEmpty
        }
        return false
    }

    func remainingCount(userID: Int) async throws -> Int {
        let rows = try await db.query(
            "SELECT COUNT(*) AS c FROM recovery_codes WHERE user_id = ? AND used_at IS NULL",
            [.integer(userID)]
        )
        return Int(rows.first?.column("c")?.integer ?? 0)
    }

    func deleteAll(userID: Int) async throws {
        try await db.execute("DELETE FROM recovery_codes WHERE user_id = ?", [.integer(userID)])
    }
}

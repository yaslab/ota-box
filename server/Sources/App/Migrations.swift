import Logging

/// A single schema migration: a version number and the SQL statements to apply, in order.
/// The method itself (versioned SQL applied sequentially) is defined here in code;
/// the schema it produces is designed in docs/design/data-model.md.
struct Migration: Sendable {
    let version: Int
    /// The oldest schema version whose application can still run on a
    /// database that has this migration applied (互換下限, docs/spec.md §4).
    /// Recorded in schema_migrations when the migration is applied; the
    /// deploy script compares an image's schema version against the floor
    /// recorded for the latest applied migration before switching to it.
    let compatibleDownTo: Int
    let statements: [String]
}

let allMigrations: [Migration] = [
    Migration(version: 1, compatibleDownTo: 1, statements: [
        """
        CREATE TABLE audit_logs (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            created_at TEXT NOT NULL,
            actor_type TEXT NOT NULL CHECK (actor_type IN ('user', 'api_token', 'system', 'admin_command')),
            actor_id INTEGER,
            action TEXT NOT NULL,
            target_type TEXT,
            target_id INTEGER,
            ip_address TEXT,
            details TEXT
        )
        """,
        "CREATE INDEX audit_logs_created_at ON audit_logs (created_at)",
        "CREATE INDEX audit_logs_actor ON audit_logs (actor_type, actor_id)",
        """
        CREATE TABLE email_outbox (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            recipient TEXT NOT NULL,
            kind TEXT NOT NULL CHECK (kind IN ('invitation', 'login_notification', 'password_reset', 'totp_reset', 'other')),
            subject TEXT NOT NULL,
            body_encrypted BLOB,
            status TEXT NOT NULL DEFAULT 'pending' CHECK (status IN ('pending', 'sent', 'failed')),
            attempts INTEGER NOT NULL DEFAULT 0,
            next_attempt_at TEXT,
            last_error TEXT,
            created_at TEXT NOT NULL,
            sent_at TEXT
        )
        """,
        "CREATE INDEX email_outbox_status ON email_outbox (status, next_attempt_at)",
    ])
]

extension Database {
    /// Applies pending migrations in version order, each in its own transaction.
    func migrate(logger: Logger) async throws {
        try await execute(
            """
            CREATE TABLE IF NOT EXISTS schema_migrations (
                version INTEGER PRIMARY KEY,
                applied_at TEXT NOT NULL,
                min_compatible_version INTEGER NOT NULL DEFAULT 1
            )
            """
        )
        // Databases created before the compatibility floor was recorded have
        // no column yet; add it so the floor can be stored from now on.
        let columns = try await query("PRAGMA table_info(schema_migrations)")
        if !columns.contains(where: { $0.column("name")?.string == "min_compatible_version" }) {
            try await execute(
                "ALTER TABLE schema_migrations ADD COLUMN min_compatible_version INTEGER NOT NULL DEFAULT 1"
            )
        }
        let appliedRows = try await query("SELECT version FROM schema_migrations")
        let applied = Set(appliedRows.compactMap { $0.column("version")?.integer })
        for migration in allMigrations.sorted(by: { $0.version < $1.version }) where !applied.contains(Int(migration.version)) {
            logger.info("Applying migration \(migration.version)")
            try await transaction {
                for statement in migration.statements {
                    try await execute(statement)
                }
                try await execute(
                    """
                    INSERT INTO schema_migrations (version, applied_at, min_compatible_version)
                    VALUES (?, ?, ?)
                    """,
                    [
                        .integer(Int(migration.version)),
                        .text(nowISO8601()),
                        .integer(Int(migration.compatibleDownTo)),
                    ]
                )
            }
        }
    }

    /// The compatibility floor recorded for the latest applied migration:
    /// the oldest schema version that can run against the current database
    /// (docs/spec.md §4). Nil when no migration has been applied.
    func recordedCompatibilityFloor() async throws -> Int? {
        let rows = try await query(
            "SELECT min_compatible_version FROM schema_migrations ORDER BY version DESC LIMIT 1"
        )
        guard let raw = rows.first?.column("min_compatible_version")?.integer else {
            return nil
        }
        return Int(raw)
    }
}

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
    Migration(
        version: 1, compatibleDownTo: 1,
        statements: [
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
        ]),
    // Step 3 (authentication): users and everything tied to them.
    // The apps table is created here too, ahead of the step 4 endpoints,
    // because api_tokens references it.
    // compatibleDownTo is 1: this migration only adds tables, so the
    // version 1 application (which never touches them) still runs on a
    // database that has this migration applied.
    Migration(
        version: 2, compatibleDownTo: 1,
        statements: [
            """
            CREATE TABLE apps (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                name TEXT NOT NULL,
                platform TEXT NOT NULL CHECK (platform IN ('ios', 'android', 'desktop')),
                bundle_id TEXT,
                icon_path TEXT,
                created_at TEXT NOT NULL,
                updated_at TEXT NOT NULL
            )
            """,
            """
            CREATE TABLE users (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                name TEXT NOT NULL,
                email TEXT COLLATE NOCASE NOT NULL UNIQUE,
                password_hash TEXT,
                totp_secret BLOB,
                totp_last_used_step INTEGER,
                role TEXT NOT NULL CHECK (role IN ('admin', 'tester')),
                status TEXT NOT NULL CHECK (status IN ('invited', 'active', 'disabled')),
                created_at TEXT NOT NULL,
                password_changed_at TEXT
            )
            """,
            """
            CREATE TABLE recovery_codes (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                user_id INTEGER NOT NULL REFERENCES users(id),
                code_hash TEXT NOT NULL,
                used_at TEXT,
                created_at TEXT NOT NULL
            )
            """,
            "CREATE INDEX recovery_codes_user ON recovery_codes (user_id)",
            """
            CREATE TABLE sessions (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                user_id INTEGER NOT NULL REFERENCES users(id),
                session_id_hash TEXT NOT NULL UNIQUE,
                csrf_token TEXT NOT NULL,
                created_at TEXT NOT NULL,
                last_accessed_at TEXT NOT NULL,
                expires_at TEXT NOT NULL,
                ip_address TEXT,
                user_agent TEXT,
                totp_verified INTEGER NOT NULL DEFAULT 0
            )
            """,
            "CREATE INDEX sessions_user ON sessions (user_id)",
            """
            CREATE TABLE one_time_tokens (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                user_id INTEGER NOT NULL REFERENCES users(id),
                kind TEXT NOT NULL CHECK (kind IN ('activation', 'password_reset', 'totp_reset')),
                token_hash TEXT NOT NULL UNIQUE,
                expires_at TEXT NOT NULL,
                used_at TEXT,
                failed_attempts INTEGER NOT NULL DEFAULT 0,
                created_at TEXT NOT NULL
            )
            """,
            "CREATE INDEX one_time_tokens_user ON one_time_tokens (user_id, kind)",
            """
            CREATE TABLE api_tokens (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                name TEXT NOT NULL,
                token_hash TEXT NOT NULL UNIQUE,
                kind TEXT NOT NULL CHECK (kind IN ('upload', 'version_check')),
                app_id INTEGER NOT NULL REFERENCES apps(id),
                created_by_user_id INTEGER NOT NULL REFERENCES users(id),
                created_at TEXT NOT NULL,
                expires_at TEXT,
                last_used_at TEXT,
                revoked_at TEXT
            )
            """,
            "CREATE INDEX api_tokens_app ON api_tokens (app_id)",
        ]),
    // Step 4 (apps and releases): releases, artifacts, provisioned devices, devices.
    // compatibleDownTo is 1: this migration only adds tables, so earlier
    // application versions (which never touch them) still run on a
    // database that has this migration applied.
    Migration(
        version: 3, compatibleDownTo: 1,
        statements: [
            """
            CREATE TABLE releases (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                app_id INTEGER NOT NULL REFERENCES apps(id),
                version TEXT NOT NULL,
                build_number TEXT NOT NULL,
                release_notes TEXT,
                uploaded_by_user_id INTEGER REFERENCES users(id),
                uploaded_by_token_id INTEGER REFERENCES api_tokens(id),
                status TEXT NOT NULL CHECK (status IN ('active', 'disabled', 'deleted')),
                is_protected INTEGER NOT NULL DEFAULT 0,
                created_at TEXT NOT NULL
            )
            """,
            "CREATE INDEX releases_app_created ON releases (app_id, created_at)",
            """
            CREATE TABLE release_artifacts (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                release_id INTEGER NOT NULL REFERENCES releases(id),
                kind TEXT NOT NULL CHECK (kind IN ('ios-ipa', 'android-apk', 'macos', 'windows', 'linux')),
                abi TEXT,
                file_name TEXT NOT NULL,
                storage_path TEXT NOT NULL,
                size INTEGER NOT NULL,
                sha256 TEXT NOT NULL,
                content_type TEXT NOT NULL,
                profile_type TEXT,
                profile_expires_at TEXT,
                signing_cert_expires_at TEXT,
                created_at TEXT NOT NULL
            )
            """,
            "CREATE INDEX release_artifacts_release ON release_artifacts (release_id)",
            """
            CREATE TABLE release_provisioned_devices (
                release_artifact_id INTEGER NOT NULL REFERENCES release_artifacts(id),
                udid TEXT NOT NULL,
                PRIMARY KEY (release_artifact_id, udid)
            )
            """,
            """
            CREATE TABLE devices (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                user_id INTEGER REFERENCES users(id),
                udid TEXT NOT NULL,
                product TEXT,
                os_version TEXT,
                apple_registration_status TEXT NOT NULL CHECK (apple_registration_status IN ('unregistered', 'registered')),
                status TEXT NOT NULL CHECK (status IN ('active', 'pending')),
                created_at TEXT NOT NULL
            )
            """,
            // docs/design/data-model.md says UDID is unique, but a duplicate
            // registration must be storable as a pending row next to the active
            // one (spec §5), so uniqueness is enforced for active rows only.
            "CREATE UNIQUE INDEX devices_active_udid ON devices (udid) WHERE status = 'active'",
            "CREATE INDEX devices_udid ON devices (udid)",
        ]),
    // Step 4 review fix: profile/certificate expiry notifications are
    // sent once per (artifact, kind, expiry) — the daily job records what
    // it has already announced here so the same release is not mailed
    // about every day. Adds a table only, hence compatibleDownTo 1.
    Migration(
        version: 4, compatibleDownTo: 1,
        statements: [
            """
            CREATE TABLE expiry_notifications (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                artifact_id INTEGER NOT NULL REFERENCES release_artifacts(id),
                kind TEXT NOT NULL CHECK (kind IN ('profile', 'signing_cert')),
                expires_at TEXT NOT NULL,
                notified_at TEXT NOT NULL,
                UNIQUE (artifact_id, kind, expires_at)
            )
            """
        ]),
    // Issue #27: icons belong to a release, not to the app, so a page
    // pinned to a release can show that release's icon. The old
    // apps.icon_path column is left in place for now (forward-compatible
    // migration, docs/spec.md §4): the previous application version can
    // still run and keep using it after a rollback, and the column is
    // dropped in a later migration. The current app-level icon is
    // carried over to each app's newest non-deleted release only; older
    // releases get no icon rather than sharing another release's file.
    // The carried-over release keeps pointing at the old app-level path
    // (<app_id>/icon.png, outside the release directory). If the
    // application is rolled back, the previous version may overwrite
    // that same path, so the carried-over release's icon can change to
    // another release's icon; this is accepted for the rollback window.
    Migration(
        version: 5, compatibleDownTo: 1,
        statements: [
            "ALTER TABLE releases ADD COLUMN icon_path TEXT",
            """
            UPDATE releases
            SET icon_path = (SELECT apps.icon_path FROM apps WHERE apps.id = releases.app_id)
            WHERE releases.id = (
                SELECT newest.id FROM releases AS newest
                WHERE newest.app_id = releases.app_id AND newest.status <> 'deleted'
                ORDER BY newest.created_at DESC, newest.id DESC
                LIMIT 1
            )
            AND EXISTS (
                SELECT 1 FROM apps
                WHERE apps.id = releases.app_id AND apps.icon_path IS NOT NULL
            )
            """,
        ]),
    // Step 5 (distribution): distribution pages, their allowed users,
    // and install events. Only adds tables, so earlier application
    // versions still run on a database with this migration applied.
    // The page token itself is never stored, only its SHA-256 hash
    // (docs/design/security.md). Install events carry the client IP
    // address as well as the user agent (docs/spec.md §5, §10).
    Migration(
        version: 6, compatibleDownTo: 1,
        statements: [
            """
            CREATE TABLE distribution_pages (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                app_id INTEGER NOT NULL REFERENCES apps(id),
                name TEXT NOT NULL,
                access_token_hash TEXT NOT NULL UNIQUE,
                status TEXT NOT NULL CHECK (status IN ('active', 'revoked')),
                expires_at TEXT,
                release_mode TEXT NOT NULL CHECK (release_mode IN ('latest', 'pinned')),
                pinned_release_id INTEGER REFERENCES releases(id),
                created_at TEXT NOT NULL,
                updated_at TEXT NOT NULL,
                CHECK (
                    (release_mode = 'latest' AND pinned_release_id IS NULL)
                    OR (release_mode = 'pinned' AND pinned_release_id IS NOT NULL)
                )
            )
            """,
            "CREATE INDEX distribution_pages_app ON distribution_pages (app_id)",
            """
            CREATE TABLE distribution_page_users (
                page_id INTEGER NOT NULL REFERENCES distribution_pages(id),
                user_id INTEGER NOT NULL REFERENCES users(id),
                PRIMARY KEY (page_id, user_id)
            )
            """,
            "CREATE INDEX distribution_page_users_user ON distribution_page_users (user_id)",
            """
            CREATE TABLE install_events (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                page_id INTEGER REFERENCES distribution_pages(id),
                release_id INTEGER REFERENCES releases(id),
                release_artifact_id INTEGER REFERENCES release_artifacts(id),
                user_id INTEGER REFERENCES users(id),
                user_agent TEXT,
                ip_address TEXT,
                kind TEXT NOT NULL CHECK (kind IN ('manifest', 'file')),
                created_at TEXT NOT NULL
            )
            """,
            "CREATE INDEX install_events_created_at ON install_events (created_at)",
            "CREATE INDEX install_events_page ON install_events (page_id, created_at)",
        ]),
]

/// The newest schema version this build migrates to. The binary
/// prints it for the `schema-version` command; CI compares that with
/// the image label it derived from the migrations and fails on a
/// mismatch, and the deploy script compares the label with the
/// database compatibility floor (docs/spec.md §4). Keep it in step
/// with `allMigrations`; a test checks that.
let currentSchemaVersion = 6

/// The database requires a newer schema than this build understands:
/// starting would run old code against an incompatible database.
enum SchemaCompatibilityError: Error, CustomStringConvertible {
    case floorAboveCurrentVersion(floor: Int, current: Int)

    var description: String {
        switch self {
        case .floorAboveCurrentVersion(let floor, let current):
            return "database compatibility floor \(floor) is above this build's schema version \(current); refusing to start"
        }
    }
}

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
        // Refuse to run against a database whose compatibility floor
        // is above this build, even if the deploy script's label check
        // was bypassed (e.g. an old image started by hand after a
        // migration raised the floor).
        if let floor = try await recordedCompatibilityFloor(), floor > currentSchemaVersion {
            throw SchemaCompatibilityError.floorAboveCurrentVersion(
                floor: floor, current: currentSchemaVersion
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
                        .text(Timestamp.now()),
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

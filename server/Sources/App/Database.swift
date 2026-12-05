import Foundation
import Logging
import SQLiteNIO

/// Single-connection database access, serialized through an actor.
/// SQLite allows only one writer at a time; funnelling writes through one
/// connection makes waiting behaviour predictable (docs/design/infrastructure.md).
actor Database {
    private let connection: SQLiteConnection
    private let logger: Logger

    private init(connection: SQLiteConnection, logger: Logger) {
        self.connection = connection
        self.logger = logger
    }

    static func open(path: String, logger: Logger) async throws -> Database {
        let directory = (path as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        let connection = try await SQLiteConnection.open(storage: .file(path: path), logger: logger)
        let db = Database(connection: connection, logger: logger)
        try await db.applyPragmas()
        return db
    }

    /// In-memory database for tests.
    static func openInMemory(logger: Logger) async throws -> Database {
        let connection = try await SQLiteConnection.open(storage: .memory, logger: logger)
        let db = Database(connection: connection, logger: logger)
        try await db.applyPragmas()
        return db
    }

    private func applyPragmas() async throws {
        // Settings from docs/design/infrastructure.md.
        _ = try await connection.query("PRAGMA journal_mode=WAL")
        _ = try await connection.query("PRAGMA busy_timeout=5000")
        _ = try await connection.query("PRAGMA synchronous=NORMAL")
        _ = try await connection.query("PRAGMA foreign_keys=ON")
    }

    func query(_ sql: String, _ binds: [SQLiteData] = []) async throws -> [SQLiteRow] {
        try await connection.query(sql, binds)
    }

    func execute(_ sql: String, _ binds: [SQLiteData] = []) async throws {
        _ = try await connection.query(sql, binds)
    }

    /// Runs `body` inside a transaction, rolling back on error.
    func transaction<T: Sendable>(_ body: @Sendable () async throws -> T) async throws -> T {
        try await execute("BEGIN")
        do {
            let value = try await body()
            try await execute("COMMIT")
            return value
        } catch {
            try? await execute("ROLLBACK")
            throw error
        }
    }

    func close() async throws {
        try await connection.close()
    }
}

/// Current time as an ISO 8601 UTC string, the storage format for all timestamps.
func nowISO8601() -> String {
    ISO8601DateFormatter().string(from: Date())
}

import Foundation
import Logging
import SQLiteNIO

/// A fair (FIFO) asynchronous lock. Waiters are resumed in arrival order.
actor AsyncLock {
    private var locked = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func acquire() async {
        if !locked {
            locked = true
            return
        }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func release() {
        if waiters.isEmpty {
            locked = false
        } else {
            // Ownership passes directly to the next waiter; the lock stays held.
            waiters.removeFirst().resume()
        }
    }
}

enum DatabaseError: Error {
    /// A transaction was started from inside another transaction on the
    /// same database. SQLite has no nested transactions on one connection.
    case nestedTransaction
}

/// Single-connection database access, serialized through an actor.
/// SQLite allows only one writer at a time; funnelling writes through one
/// connection makes waiting behaviour predictable (docs/design/infrastructure.md).
///
/// The actor alone cannot keep a transaction isolated: the transaction body
/// awaits, and at every await other tasks could run statements on the same
/// connection (interleaving into the transaction, or failing on a nested
/// BEGIN). All access therefore also passes through `gate`, a FIFO lock that
/// a transaction holds for its whole duration. Statements issued from inside
/// the transaction body skip the lock (detected with a task-local marker),
/// so the body uses the connection directly while everyone else waits.
actor Database {
    private let connection: SQLiteConnection
    private let logger: Logger
    private let gate = AsyncLock()

    /// Set for the dynamic extent of `transaction` on this database, so the
    /// body's own statements know the gate is already held by this task.
    @TaskLocal private static var activeTransaction: ObjectIdentifier?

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

    /// True when the calling task is already inside this database's
    /// transaction, in which case the gate is already held on its behalf.
    private var insideOwnTransaction: Bool {
        Self.activeTransaction == ObjectIdentifier(self)
    }

    func query(_ sql: String, _ binds: [SQLiteData] = []) async throws -> [SQLiteRow] {
        if insideOwnTransaction {
            return try await connection.query(sql, binds)
        }
        await gate.acquire()
        do {
            let rows = try await connection.query(sql, binds)
            await gate.release()
            return rows
        } catch {
            await gate.release()
            throw error
        }
    }

    func execute(_ sql: String, _ binds: [SQLiteData] = []) async throws {
        _ = try await query(sql, binds)
    }

    /// Runs `body` inside a transaction, rolling back on error. The gate is
    /// held for the whole transaction, so no other task's statements can
    /// interleave on this connection until COMMIT or ROLLBACK.
    ///
    /// The body must not create unstructured tasks (`Task { ... }`): the
    /// task-local marker is inherited by tasks created inside the body, so
    /// such a task could run after the commit while still believing it is
    /// inside the transaction, using the connection without holding the gate.
    func transaction<T: Sendable>(_ body: @Sendable () async throws -> T) async throws -> T {
        if insideOwnTransaction {
            throw DatabaseError.nestedTransaction
        }
        await gate.acquire()
        do {
            let value = try await Self.$activeTransaction.withValue(ObjectIdentifier(self)) {
                _ = try await connection.query("BEGIN")
                do {
                    let value = try await body()
                    _ = try await connection.query("COMMIT")
                    return value
                } catch {
                    do {
                        _ = try await connection.query("ROLLBACK")
                    } catch let rollbackError {
                        // The transaction may still be open; the gate is
                        // released regardless, so later statements could
                        // run inside it. Leave a trace for that case.
                        logger.error("ROLLBACK failed; the connection may still be inside a transaction: \(rollbackError)")
                    }
                    throw error
                }
            }
            await gate.release()
            return value
        } catch {
            await gate.release()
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

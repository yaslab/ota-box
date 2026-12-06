import Foundation
import SQLiteNIO

enum AuditActor: Sendable {
    case user(Int)
    case apiToken(Int)
    case system
    case adminCommand

    var type: String {
        switch self {
        case .user: return "user"
        case .apiToken: return "api_token"
        case .system: return "system"
        case .adminCommand: return "admin_command"
        }
    }

    var id: Int? {
        switch self {
        case .user(let id), .apiToken(let id): return id
        case .system, .adminCommand: return nil
        }
    }
}

/// Builds audit-log `details` values with a real JSON encoder.
///
/// Audit details must never be assembled by interpolating values into a
/// JSON-shaped string: quotes, backslashes and control characters in an
/// email address or other field could otherwise corrupt the JSON or add
/// fields that were not intended to be recorded.
enum AuditDetails {
    static func json(_ fields: [String: String]) -> String? {
        guard !fields.isEmpty else { return nil }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(fields) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    static func json(_ fields: [String: Int]) -> String? {
        guard !fields.isEmpty else { return nil }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(fields) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }
}

/// Append-only audit log (docs/spec.md §10). Nothing in the application
/// updates or deletes rows; the only deletion is the retention job below.
struct AuditLogRepository: Sendable {
    let db: Database

    func record(
        actor: AuditActor,
        action: String,
        targetType: String? = nil,
        targetId: Int? = nil,
        ipAddress: String? = nil,
        detailsJSON: String? = nil
    ) async throws {
        try await db.execute(
            """
            INSERT INTO audit_logs (created_at, actor_type, actor_id, action, target_type, target_id, ip_address, details)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?)
            """,
            [
                .text(nowISO8601()),
                .text(actor.type),
                actor.id.map(SQLiteData.integer) ?? .null,
                .text(action),
                targetType.map(SQLiteData.text) ?? .null,
                targetId.map(SQLiteData.integer) ?? .null,
                ipAddress.map(SQLiteData.text) ?? .null,
                detailsJSON.map(SQLiteData.text) ?? .null,
            ]
        )
    }

    func count() async throws -> Int {
        let rows = try await db.query("SELECT COUNT(*) AS c FROM audit_logs")
        return Int(rows.first?.column("c")?.integer ?? 0)
    }

    /// Retention: audit logs are kept for one year (docs/spec.md §10).
    /// This is the only place audit log rows are deleted.
    func deleteOlderThanOneYear(now: Date = Date()) async throws {
        let cutoff = ISO8601DateFormatter().string(from: now.addingTimeInterval(-365 * 24 * 3600))
        try await db.execute("DELETE FROM audit_logs WHERE created_at < ?", [.text(cutoff)])
    }
}

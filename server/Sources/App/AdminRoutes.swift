import Foundation
import HTTPTypes
import Hummingbird
import NIOCore
import SQLiteNIO

// Admin-only read endpoints used by the Web UI (step 6,
// docs/spec.md §6.1, §7): audit logs, failed mail, profile expiry and
// the device export for Apple bulk registration. Everything here
// requires an admin session;
// UDIDs and mail metadata never leave the admin screens, and a failed
// mail's body is never returned (it is erased on final failure).

private struct AuditLogResponse: Encodable {
    let id: Int
    let created_at: String
    let actor_type: String
    let actor_id: Int?
    let action: String
    let target_type: String?
    let target_id: Int?
    let ip_address: String?
    /// The stored JSON details, as a string. Audit details are built
    /// with a JSON encoder and never contain secrets.
    let details: String?
}

private struct AuditLogListResponse: Encodable {
    let items: [AuditLogResponse]
    let limit: Int
    let offset: Int
}

private struct FailedMailResponse: Encodable {
    let id: Int
    let recipient: String
    let kind: String
    let subject: String
    let attempts: Int
    let last_error: String?
    let created_at: String
}

private struct ProfileExpiryResponse: Encodable {
    let artifact_id: Int
    let app_name: String
    let version: String
    let build_number: String
    /// "profile" or "signing_cert".
    let kind: String
    let expires_at: String
}

/// One field of the tab-delimited device export: tabs and line breaks
/// in a user or product name would shift the columns Apple parses, so
/// they become spaces.
private func tsvField(_ value: String) -> String {
    String(value.map { $0 == "\t" || $0 == "\n" || $0 == "\r" ? " " : $0 })
}

func registerAdminRoutes(router: Router<AppRequestContext>, context: AppContext) {
    // MARK: Audit logs

    router.get("api/audit-logs") { request, _ -> Response in
        _ = try await requireAdmin(request, context: context)
        let query = request.uri.queryParameters
        let limit = min(max(query.get("limit").flatMap(Int.init) ?? 100, 1), 500)
        let offset = max(query.get("offset").flatMap(Int.init) ?? 0, 0)

        var conditions: [String] = []
        var binds: [SQLiteData] = []
        if let action = query.get("action"), !action.isEmpty {
            conditions.append("action = ?")
            binds.append(.text(action))
        }
        if let actorType = query.get("actor_type"), !actorType.isEmpty {
            guard ["user", "api_token", "system", "admin_command"].contains(actorType) else {
                return jsonError(.badRequest, "bad_request", "操作者種別が正しくありません")
            }
            conditions.append("actor_type = ?")
            binds.append(.text(actorType))
        }
        if let actorID = query.get("actor_id") {
            guard let parsed = Int(actorID) else {
                return jsonError(.badRequest, "bad_request", "操作者IDが正しくありません")
            }
            conditions.append("actor_id = ?")
            binds.append(.integer(parsed))
        }
        for (parameter, column, op) in [("from", "created_at", ">="), ("to", "created_at", "<=")] {
            if let raw = query.get(parameter), !raw.isEmpty {
                guard let date = Timestamp.parse(raw) else {
                    return jsonError(.badRequest, "bad_request", "日時の形式が正しくありません")
                }
                conditions.append("\(column) \(op) ?")
                binds.append(.text(Timestamp.format(date)))
            }
        }
        let whereClause = conditions.isEmpty ? "" : "WHERE " + conditions.joined(separator: " AND ")
        binds.append(.integer(limit))
        binds.append(.integer(offset))
        let rows = try await context.db.query(
            """
            SELECT id, created_at, actor_type, actor_id, action,
                   target_type, target_id, ip_address, details
            FROM audit_logs \(whereClause)
            ORDER BY id DESC LIMIT ? OFFSET ?
            """,
            binds
        )
        let items = rows.map { row in
            AuditLogResponse(
                id: Int(row.column("id")?.integer ?? 0),
                created_at: row.column("created_at")?.string ?? "",
                actor_type: row.column("actor_type")?.string ?? "",
                actor_id: row.column("actor_id")?.integer,
                action: row.column("action")?.string ?? "",
                target_type: row.column("target_type")?.string,
                target_id: row.column("target_id")?.integer,
                ip_address: row.column("ip_address")?.string,
                details: row.column("details")?.string
            )
        }
        return jsonResponse(AuditLogListResponse(items: items, limit: limit, offset: offset))
    }

    // MARK: Failed mail

    router.get("api/failed-mail") { request, _ -> Response in
        _ = try await requireAdmin(request, context: context)
        // The body is deliberately not selected: it is erased when a
        // mail finally fails, and the admin screen must not show it.
        let rows = try await context.db.query(
            """
            SELECT id, recipient, kind, subject, attempts, last_error, created_at
            FROM email_outbox WHERE status = 'failed'
            ORDER BY id DESC LIMIT 500
            """
        )
        return jsonResponse(
            rows.map { row in
                FailedMailResponse(
                    id: Int(row.column("id")?.integer ?? 0),
                    recipient: row.column("recipient")?.string ?? "",
                    kind: row.column("kind")?.string ?? "",
                    subject: row.column("subject")?.string ?? "",
                    attempts: Int(row.column("attempts")?.integer ?? 0),
                    last_error: row.column("last_error")?.string,
                    created_at: row.column("created_at")?.string ?? ""
                )
            })
    }

    // MARK: Profile / signing-certificate expiry

    router.get("api/profile-expiry") { request, _ -> Response in
        _ = try await requireAdmin(request, context: context)
        let days = min(max(request.uri.queryParameters.get("days").flatMap(Int.init) ?? 30, 1), 365)
        let items = try await ReleaseMaintenance.expiringProfiles(db: context.db, days: days)
        return jsonResponse(
            items.map {
                ProfileExpiryResponse(
                    artifact_id: $0.artifactID,
                    app_name: $0.appName,
                    version: $0.version,
                    build_number: $0.buildNumber,
                    kind: $0.kind,
                    expires_at: $0.expiresAt
                )
            })
    }

    // MARK: Device export (Apple bulk registration)

    // The plain-text format Apple Developer Account accepts for
    // registering many devices at once: tab-delimited, one device ID,
    // device name and platform name per row, first row ignored as a
    // header (docs/spec.md §6.1; Apple Developer Account Help,
    // "Register multiple devices"). The device name is the owner's
    // name plus the product when known, so the portal list stays
    // recognizable. Only active devices are exported.
    router.get("api/devices/export.txt") { request, _ -> Response in
        _ = try await requireAdmin(request, context: context)
        let devices = try await DeviceRepository(db: context.db).list(status: "active")
        let users = try await UserRepository(db: context.db).list()
        let namesByID = Dictionary(uniqueKeysWithValues: users.map { ($0.id, $0.name) })
        var lines = ["Device ID\tDevice Name\tDevice Platform"]
        for device in devices {
            var name = device.userID.flatMap { namesByID[$0] } ?? ""
            if let product = device.product, !product.isEmpty {
                name = name.isEmpty ? product : "\(name) (\(product))"
            }
            if name.isEmpty { name = "Device" }
            lines.append([tsvField(device.udid), tsvField(name), "ios"].joined(separator: "\t"))
        }
        var headers: HTTPFields = [.contentType: "text/plain; charset=utf-8"]
        headers.append(
            HTTPField(
                name: .contentDisposition,
                value: "attachment; filename=\"devices.txt\""
            ))
        headers.append(
            HTTPField(
                name: .cacheControl, value: "private, no-store"
            ))
        return Response(
            status: .ok, headers: headers,
            body: .init(byteBuffer: ByteBuffer(string: lines.joined(separator: "\r\n") + "\r\n"))
        )
    }
}

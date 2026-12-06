import Foundation
import Logging
import SQLiteNIO

// MARK: - Apps

struct AppRecord: Sendable {
    let id: Int
    let name: String
    let platform: String
    let bundleID: String?
    let iconPath: String?
    let createdAt: String
    let updatedAt: String
}

struct AppRepository: Sendable {
    let db: Database

    func create(name: String, platform: String, bundleID: String?) async throws -> AppRecord {
        let now = nowISO8601()
        try await db.execute(
            "INSERT INTO apps (name, platform, bundle_id, created_at, updated_at) VALUES (?, ?, ?, ?, ?)",
            [.text(name), .text(platform), bundleID.map(SQLiteData.text) ?? .null, .text(now), .text(now)]
        )
        let rows = try await db.query("SELECT last_insert_rowid() AS id")
        return try await findByID(Int(rows.first?.column("id")?.integer ?? 0))!
    }

    func findByID(_ id: Int) async throws -> AppRecord? {
        let rows = try await db.query("SELECT * FROM apps WHERE id = ?", [.integer(id)])
        return rows.first.map(Self.record(from:))
    }

    func list() async throws -> [AppRecord] {
        let rows = try await db.query("SELECT * FROM apps ORDER BY id")
        return rows.map(Self.record(from:))
    }

    func update(id: Int, name: String?, platform: String?, bundleID: String??) async throws -> AppRecord? {
        var sets: [String] = []
        var binds: [SQLiteData] = []
        if let name {
            sets.append("name = ?")
            binds.append(.text(name))
        }
        if let platform {
            sets.append("platform = ?")
            binds.append(.text(platform))
        }
        if let bundleID {
            sets.append("bundle_id = ?")
            binds.append(bundleID.map(SQLiteData.text) ?? .null)
        }
        sets.append("updated_at = ?")
        binds.append(.text(nowISO8601()))
        binds.append(.integer(id))
        try await db.execute("UPDATE apps SET \(sets.joined(separator: ", ")) WHERE id = ?", binds)
        return try await findByID(id)
    }

    func setIconPath(id: Int, iconPath: String) async throws {
        try await db.execute(
            "UPDATE apps SET icon_path = ?, updated_at = ? WHERE id = ?",
            [.text(iconPath), .text(nowISO8601()), .integer(id)]
        )
    }

    static func record(from row: SQLiteRow) -> AppRecord {
        AppRecord(
            id: Int(row.column("id")?.integer ?? 0),
            name: row.column("name")?.string ?? "",
            platform: row.column("platform")?.string ?? "",
            bundleID: row.column("bundle_id")?.string,
            iconPath: row.column("icon_path")?.string,
            createdAt: row.column("created_at")?.string ?? "",
            updatedAt: row.column("updated_at")?.string ?? ""
        )
    }
}

import Foundation
import SQLiteNIO

struct DeviceRecord: Sendable {
    let id: Int
    let userID: Int?
    let udid: String
    let product: String?
    let osVersion: String?
    let appleRegistrationStatus: String
    let status: String
    let createdAt: String
}

/// Device registration (docs/spec.md §5, §6.1). A UDID can have exactly
/// one active row; a registration attempt for a UDID that is already
/// active under another user is stored as a `pending` row instead of
/// overwriting, and an admin approves (transfer) or rejects it.
struct DeviceRepository: Sendable {
    let db: Database

    enum RegisterOutcome: Sendable {
        case registered(DeviceRecord)
        /// The same user already has this UDID active; no row was created.
        case existing(DeviceRecord)
        case pending(DeviceRecord)
        /// The same pending registration already exists; no row was created.
        case existingPending(DeviceRecord)
    }

    /// Normalizes a UDID for storage and comparison: trimmed and
    /// uppercased (UDIDs are hexadecimal, with a dash in the newer format).
    static func normalizeUDID(_ udid: String) -> String {
        udid.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
    }

    /// The UDID formats accepted at registration (JSON and CSV alike):
    /// the legacy 40-hex-digit form, and the current form of 8 hex
    /// digits, a dash, and 16 more hex digits.
    static func isValidUDID(_ udid: String) -> Bool {
        let normalized = normalizeUDID(udid)
        func isHex(_ character: Character) -> Bool {
            character.isASCII && character.isHexDigit
        }
        if normalized.count == 40 {
            return normalized.allSatisfy(isHex)
        }
        let parts = normalized.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 2, parts[0].count == 8, parts[1].count == 16 else { return false }
        return parts.allSatisfy { part in part.allSatisfy(isHex) }
    }

    func register(userID: Int, udid rawUDID: String, product: String?, osVersion: String?) async throws -> RegisterOutcome {
        let udid = Self.normalizeUDID(rawUDID)
        // The check and the insert must be atomic: without the transaction,
        // two concurrent registrations of the same UDID can both see no
        // active row and the second insert then hits the partial unique
        // index instead of becoming a pending registration.
        return try await db.transaction {
            if let active = try await activeDevice(udid: udid) {
                if active.userID == userID {
                    return .existing(active)
                }
                // Duplicate: hold the new registration for an admin decision.
                if let existing = try await pendingDevice(udid: udid, userID: userID) {
                    return .existingPending(existing)
                }
                let record = try await insert(userID: userID, udid: udid, product: product, osVersion: osVersion, status: "pending")
                return .pending(record)
            }
            let record = try await insert(userID: userID, udid: udid, product: product, osVersion: osVersion, status: "active")
            return .registered(record)
        }
    }

    func activeDevice(udid: String) async throws -> DeviceRecord? {
        let rows = try await db.query(
            "SELECT * FROM devices WHERE udid = ? AND status = 'active'",
            [.text(udid)]
        )
        return rows.first.map(Self.record(from:))
    }

    func pendingDevice(udid: String, userID: Int) async throws -> DeviceRecord? {
        let rows = try await db.query(
            "SELECT * FROM devices WHERE udid = ? AND status = 'pending' AND user_id = ?",
            [.text(udid), .integer(userID)]
        )
        return rows.first.map(Self.record(from:))
    }

    private func insert(userID: Int, udid: String, product: String?, osVersion: String?, status: String) async throws -> DeviceRecord {
        try await db.execute(
            """
            INSERT INTO devices (user_id, udid, product, os_version, apple_registration_status, status, created_at)
            VALUES (?, ?, ?, ?, 'unregistered', ?, ?)
            """,
            [
                .integer(userID),
                .text(udid),
                product.map(SQLiteData.text) ?? .null,
                osVersion.map(SQLiteData.text) ?? .null,
                .text(status),
                .text(Timestamp.now()),
            ]
        )
        let rows = try await db.query("SELECT last_insert_rowid() AS id")
        return try await findByID(Int(rows.first?.column("id")?.integer ?? 0))!
    }

    func findByID(_ id: Int) async throws -> DeviceRecord? {
        let rows = try await db.query("SELECT * FROM devices WHERE id = ?", [.integer(id)])
        return rows.first.map(Self.record(from:))
    }

    func list(status: String? = nil) async throws -> [DeviceRecord] {
        let rows: [SQLiteRow]
        if let status {
            rows = try await db.query("SELECT * FROM devices WHERE status = ? ORDER BY id", [.text(status)])
        } else {
            rows = try await db.query("SELECT * FROM devices ORDER BY id")
        }
        return rows.map(Self.record(from:))
    }

    /// Approves a pending registration: ownership of the active row moves
    /// to the pending row's user, and the pending row is removed.
    func approve(id: Int) async throws -> DeviceRecord? {
        guard let pending = try await findByID(id), pending.status == "pending" else { return nil }
        return try await db.transaction {
            if let active = try await activeDevice(udid: pending.udid) {
                try await db.execute(
                    "UPDATE devices SET user_id = ?, product = COALESCE(?, product), os_version = COALESCE(?, os_version) WHERE id = ?",
                    [
                        pending.userID.map(SQLiteData.integer) ?? .null,
                        pending.product.map(SQLiteData.text) ?? .null,
                        pending.osVersion.map(SQLiteData.text) ?? .null,
                        .integer(active.id),
                    ]
                )
                try await db.execute("DELETE FROM devices WHERE id = ?", [.integer(pending.id)])
                return try await findByID(active.id)
            }
            // No active row (should not happen): the pending row becomes active.
            try await db.execute("UPDATE devices SET status = 'active' WHERE id = ?", [.integer(pending.id)])
            return try await findByID(pending.id)
        }
    }

    /// Rejects a pending registration: the pending row is removed.
    func reject(id: Int) async throws -> Bool {
        guard let pending = try await findByID(id), pending.status == "pending" else { return false }
        try await db.execute("DELETE FROM devices WHERE id = ?", [.integer(id)])
        return true
    }

    func update(id: Int, appleRegistrationStatus: String?, userID: Int??) async throws -> DeviceRecord? {
        var sets: [String] = []
        var binds: [SQLiteData] = []
        if let appleRegistrationStatus {
            sets.append("apple_registration_status = ?")
            binds.append(.text(appleRegistrationStatus))
        }
        if let userID {
            sets.append("user_id = ?")
            binds.append(userID.map(SQLiteData.integer) ?? .null)
        }
        guard !sets.isEmpty else { return try await findByID(id) }
        binds.append(.integer(id))
        try await db.execute("UPDATE devices SET \(sets.joined(separator: ", ")) WHERE id = ?", binds)
        return try await findByID(id)
    }

    static func record(from row: SQLiteRow) -> DeviceRecord {
        DeviceRecord(
            id: Int(row.column("id")?.integer ?? 0),
            userID: row.column("user_id")?.integer,
            udid: row.column("udid")?.string ?? "",
            product: row.column("product")?.string,
            osVersion: row.column("os_version")?.string,
            appleRegistrationStatus: row.column("apple_registration_status")?.string ?? "unregistered",
            status: row.column("status")?.string ?? "",
            createdAt: row.column("created_at")?.string ?? ""
        )
    }
}

/// CSV import for devices (docs/spec.md §6.1). Format: one device per
/// line, columns `udid,user_id[,product[,os_version]]`. The owner
/// (`user_id`) is required on every row. A header row
/// whose first column is `udid` (any case) is skipped. Blank lines and
/// lines starting with `#` are ignored.
enum DeviceCSV {
    struct LineResult: Sendable {
        let line: Int
        let udid: String
        let userID: Int?
        let product: String?
        let osVersion: String?
        let error: String?
    }

    /// Parses the CSV text into rows. Rows that cannot be used carry an
    /// `error` message instead of being silently reinterpreted: a
    /// missing or non-numeric `user_id` is a row error (the owner is
    /// required, docs/spec.md §6.1), and so is a malformed UDID.
    static func parse(_ text: String) -> [LineResult] {
        var results: [LineResult] = []
        // Split into physical lines. `components(separatedBy: .newlines)`
        // treats the CR and the LF of a CRLF pair as two separators, which
        // inserted phantom lines and drifted every following line number.
        let normalizedText =
            text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalizedText.components(separatedBy: "\n")
        for (index, rawLine) in lines.enumerated() {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            let columns = splitRow(line).map { $0.trimmingCharacters(in: .whitespaces) }
            guard let first = columns.first, !first.isEmpty else { continue }
            if index == 0, first.lowercased() == "udid" { continue } // header
            var error: String?
            var userID: Int?
            if columns.count > 1, !columns[1].isEmpty {
                if let parsed = Int(columns[1]) {
                    userID = parsed
                } else {
                    error = "user_id が数値ではありません"
                }
            } else {
                error = "user_id が必要です"
            }
            if error == nil, !DeviceRepository.isValidUDID(first) {
                error = "UDID の形式が正しくありません"
            }
            let product = columns.count > 2 && !columns[2].isEmpty ? columns[2] : nil
            let osVersion = columns.count > 3 && !columns[3].isEmpty ? columns[3] : nil
            results.append(LineResult(line: index + 1, udid: first, userID: userID, product: product, osVersion: osVersion, error: error))
        }
        return results
    }

    /// Splits one CSV row, honouring double-quoted fields with commas.
    /// A doubled quote (`""`) inside a quoted field is a literal quote.
    private static func splitRow(_ line: String) -> [String] {
        var fields: [String] = []
        var current = ""
        var inQuotes = false
        var index = line.startIndex
        while index < line.endIndex {
            let ch = line[index]
            let next = line.index(after: index)
            if ch == "\"" {
                if inQuotes, next < line.endIndex, line[next] == "\"" {
                    current.append("\"")
                    index = line.index(after: next)
                } else {
                    inQuotes.toggle()
                    index = next
                }
            } else if ch == ",", !inQuotes {
                fields.append(current)
                current = ""
                index = next
            } else {
                current.append(ch)
                index = next
            }
        }
        fields.append(current)
        return fields
    }
}

import Foundation

/// The one place that decides the timestamp format used throughout the
/// database and API: ISO 8601 in UTC, as produced by
/// `ISO8601DateFormatter` with its default options. Retention and expiry
/// checks compare these strings directly, so every writer and reader
/// must go through here to keep the format identical.
enum Timestamp {
    static func format(_ date: Date) -> String {
        ISO8601DateFormatter().string(from: date)
    }

    static func parse(_ string: String) -> Date? {
        ISO8601DateFormatter().date(from: string)
    }

    /// The current time as a formatted timestamp string (not a `Date`).
    static func now() -> String {
        format(Date())
    }
}

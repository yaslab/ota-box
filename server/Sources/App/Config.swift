import Foundation

/// Configuration errors: an environment variable holds a value that cannot
/// be interpreted. Startup must fail on these instead of silently falling
/// back to a default (a mistyped master key generation, for example, would
/// otherwise make every stored ciphertext undecryptable).
enum ConfigError: Error, CustomStringConvertible {
    case invalidValue(name: String, value: String, reason: String)

    var description: String {
        switch self {
        case .invalidValue(let name, let value, let reason):
            return "\(name)=\(value): \(reason)"
        }
    }
}

/// Application configuration, read from environment variables.
/// See `.env.example` at the repository root.
struct AppConfig: Sendable {
    var host: String
    var port: Int
    /// Directory holding the SQLite database and uploaded builds.
    var dataDir: String
    /// Base64-encoded master key. All other keys are derived from it (HKDF).
    var masterKeyBase64: String?
    /// Generation number of the master key, mixed into HKDF derivation.
    var masterKeyGeneration: Int
    /// Previous master key and its generation, kept while a rotation is in
    /// flight so values written with the old generation stay readable
    /// (docs/spec.md §6.2). Both are nil when no rotation is in progress.
    var masterKeyPreviousBase64: String?
    var masterKeyPreviousGeneration: Int?
    /// Public base URL of this instance, used in mail links and manifests.
    var publicBaseURL: String
    /// IANA time zone identifier (environment variable TZ). Daily jobs run
    /// at 03:00 in this time zone.
    var timeZoneIdentifier: String
    /// SMTP relay host. Nil disables real mail delivery (log transport).
    var smtpHost: String?
    var smtpPort: Int
    var smtpUsername: String?
    var smtpPassword: String?
    /// Sender address, optionally in `Name <address>` form.
    var smtpFrom: String
    /// "starttls" (default), "tls" (implicit), or "none" (local development).
    var smtpSecurity: String
    /// Upload size limits (docs/spec.md §6.1). Configurable because very
    /// large desktop builds may need a higher ceiling; the defaults are
    /// the spec values (2 GB per file, 4 GB per request, decimal).
    var uploadMaxFileBytes: Int
    var uploadMaxTotalBytes: Int
    /// Path to an aapt2 executable. Nil means "look in /usr/local/bin and PATH".
    var aapt2Path: String?

    var databasePath: String {
        (dataDir as NSString).appendingPathComponent("db/ota-box.sqlite3")
    }

    /// The database file name used before step 7. The deploy and backup
    /// scripts have always expected `ota-box.sqlite3`
    /// (docs/design/infrastructure.md), so a database left under the
    /// old name is moved to the canonical one at startup.
    var legacyDatabasePath: String {
        (dataDir as NSString).appendingPathComponent("db/ota-box.sqlite")
    }

    /// Moves a legacy-named database (with its -wal / -shm files) to
    /// the canonical path when only the legacy one exists. When both
    /// exist the canonical one wins and the legacy files are left
    /// untouched for manual inspection.
    func prepareDatabasePath() throws {
        let fileManager = FileManager.default
        guard !fileManager.fileExists(atPath: databasePath),
              fileManager.fileExists(atPath: legacyDatabasePath)
        else { return }
        for suffix in ["", "-wal", "-shm"] {
            let source = legacyDatabasePath + suffix
            if fileManager.fileExists(atPath: source) {
                try fileManager.moveItem(atPath: source, toPath: databasePath + suffix)
            }
        }
    }

    /// Directory holding uploaded build files. Artifact `storage_path`
    /// values are relative to this directory.
    var buildsDir: String {
        (dataDir as NSString).appendingPathComponent("builds")
    }

    /// Directory holding in-flight uploads. It lives inside `buildsDir`
    /// so moving a finished upload into place is a rename on the same
    /// filesystem.
    var uploadTempDir: String {
        (buildsDir as NSString).appendingPathComponent(".tmp")
    }

    var timeZone: TimeZone {
        // The identifier is validated in load(); direct construction in
        // tests passes a valid one as well.
        TimeZone(identifier: timeZoneIdentifier) ?? TimeZone(secondsFromGMT: 0)!
    }

    /// The bare mail address out of `smtpFrom` (envelope sender and From header).
    var smtpFromAddress: String {
        if let start = smtpFrom.firstIndex(of: "<"), let end = smtpFrom.firstIndex(of: ">"), start < end {
            return String(smtpFrom[smtpFrom.index(after: start)..<end])
        }
        return smtpFrom
    }

    /// Reads one environment variable. An empty value counts as unset:
    /// env files conventionally carry empty placeholders (see .env.example),
    /// and an empty string is never a meaningful value for any setting here.
    private static func value(_ environment: [String: String], _ name: String) -> String? {
        guard let raw = environment[name], !raw.isEmpty else { return nil }
        return raw
    }

    /// Loads the configuration, throwing on values that cannot be
    /// interpreted instead of silently substituting defaults.
    static func load(environment: [String: String] = ProcessInfo.processInfo.environment) throws -> AppConfig {
        let port = try parsePort(value(environment, "PORT"), name: "PORT", defaultValue: 8080)
        let generation = try parseGeneration(value(environment, "MASTER_KEY_GENERATION"), name: "MASTER_KEY_GENERATION") ?? 1

        // The previous master key and its generation are a pair: one without
        // the other is a configuration mistake.
        let previousKey = value(environment, "MASTER_KEY_PREVIOUS")
        let previousGenerationRaw = value(environment, "MASTER_KEY_PREVIOUS_GENERATION")
        var previousGeneration: Int?
        if previousKey != nil || previousGenerationRaw != nil {
            guard previousKey != nil, previousGenerationRaw != nil else {
                throw ConfigError.invalidValue(
                    name: "MASTER_KEY_PREVIOUS",
                    value: previousKey ?? previousGenerationRaw ?? "",
                    reason: "MASTER_KEY_PREVIOUS and MASTER_KEY_PREVIOUS_GENERATION must be set together"
                )
            }
            previousGeneration = try parseGeneration(previousGenerationRaw, name: "MASTER_KEY_PREVIOUS_GENERATION")
            if previousGeneration == generation {
                throw ConfigError.invalidValue(
                    name: "MASTER_KEY_PREVIOUS_GENERATION",
                    value: previousGenerationRaw ?? "",
                    reason: "must differ from MASTER_KEY_GENERATION"
                )
            }
        }

        let timeZoneIdentifier = value(environment, "TZ") ?? "Asia/Tokyo"
        guard TimeZone(identifier: timeZoneIdentifier) != nil else {
            throw ConfigError.invalidValue(
                name: "TZ",
                value: timeZoneIdentifier,
                reason: "not an IANA time zone identifier"
            )
        }

        let smtpPort = try parsePort(value(environment, "SMTP_PORT"), name: "SMTP_PORT", defaultValue: 587)

        return AppConfig(
            host: value(environment, "HOST") ?? "0.0.0.0",
            port: port,
            dataDir: value(environment, "DATA_DIR") ?? "./data",
            masterKeyBase64: value(environment, "MASTER_KEY"),
            masterKeyGeneration: generation,
            masterKeyPreviousBase64: previousKey,
            masterKeyPreviousGeneration: previousGeneration,
            publicBaseURL: value(environment, "PUBLIC_BASE_URL") ?? "http://localhost:8080",
            timeZoneIdentifier: timeZoneIdentifier,
            smtpHost: value(environment, "SMTP_HOST"),
            smtpPort: smtpPort,
            smtpUsername: value(environment, "SMTP_USERNAME"),
            smtpPassword: value(environment, "SMTP_PASSWORD"),
            smtpFrom: value(environment, "SMTP_FROM") ?? "ota-box@localhost",
            smtpSecurity: value(environment, "SMTP_SECURITY") ?? "starttls",
            uploadMaxFileBytes: Int(value(environment, "UPLOAD_MAX_FILE_BYTES") ?? "") ?? 2_000_000_000,
            uploadMaxTotalBytes: Int(value(environment, "UPLOAD_MAX_TOTAL_BYTES") ?? "") ?? 4_000_000_000,
            aapt2Path: value(environment, "AAPT2_PATH")
        )
    }

    private static func parsePort(_ raw: String?, name: String, defaultValue: Int) throws -> Int {
        guard let raw else { return defaultValue }
        guard let value = Int(raw), (0...65535).contains(value) else {
            throw ConfigError.invalidValue(name: name, value: raw, reason: "must be an integer between 0 and 65535")
        }
        return value
    }

    private static func parseGeneration(_ raw: String?, name: String) throws -> Int? {
        guard let raw else { return nil }
        // Generations are stored in ciphertext headers as UInt32, so the
        // configured value must fit that range; anything larger would trap
        // when KeyStore writes the header.
        guard let value = Int(raw), value >= 1, value <= Int(UInt32.max) else {
            throw ConfigError.invalidValue(name: name, value: raw, reason: "must be an integer between 1 and \(UInt32.max)")
        }
        return value
    }
}

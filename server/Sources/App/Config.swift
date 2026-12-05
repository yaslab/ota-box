import Foundation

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
    /// Public base URL of this instance, used in mail links and manifests.
    var publicBaseURL: String

    var databasePath: String {
        (dataDir as NSString).appendingPathComponent("db/ota-box.sqlite")
    }

    static func load(environment: [String: String] = ProcessInfo.processInfo.environment) -> AppConfig {
        AppConfig(
            host: environment["HOST"] ?? "0.0.0.0",
            port: Int(environment["PORT"] ?? "8080") ?? 8080,
            dataDir: environment["DATA_DIR"] ?? "./data",
            masterKeyBase64: environment["MASTER_KEY"],
            masterKeyGeneration: Int(environment["MASTER_KEY_GENERATION"] ?? "1") ?? 1,
            publicBaseURL: environment["PUBLIC_BASE_URL"] ?? "http://localhost:8080"
        )
    }
}

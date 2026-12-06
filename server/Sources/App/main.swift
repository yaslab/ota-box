import Foundation

// Production entry point. Unlike buildApplication used as a library (tests
// may assemble an app without a master key, with mail disabled), running the
// server requires valid configuration and a master key: without one, TOTP
// secrets and queued mail bodies cannot be protected at all.
let config: AppConfig
do {
    config = try AppConfig.load()
} catch {
    FileHandle.standardError.write(Data("Invalid configuration: \(error)\n".utf8))
    exit(1)
}
guard let masterKey = config.masterKeyBase64, !masterKey.isEmpty else {
    FileHandle.standardError.write(Data("MASTER_KEY is not set; refusing to start\n".utf8))
    exit(1)
}

let app = try await buildApplication(config: config)
try await app.runService()

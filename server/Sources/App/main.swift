import Foundation

// Production entry point. Unlike buildApplication used as a library (tests
// may assemble an app without a master key, with mail disabled), running the
// server requires valid configuration and a master key: without one, TOTP
// secrets and queued mail bodies cannot be protected at all.
bootstrapJSONLogging()

let config: AppConfig
do {
    config = try AppConfig.load()
} catch {
    FileHandle.standardError.write(Data("Invalid configuration: \(error)\n".utf8))
    exit(1)
}

// Admin commands (docs/spec.md §4 item 9) run instead of the server when
// the first argument names one; anything else starts the server. The
// commands check for the master key themselves.
let arguments = CommandLine.arguments
if arguments.count > 1, arguments[1] == "create-admin" || arguments[1] == "reset-totp" || arguments[1] == "schema-version" {
    let code = await runAdminCommand(arguments: Array(arguments.dropFirst()), config: config)
    exit(code)
}

guard let masterKey = config.masterKeyBase64, !masterKey.isEmpty else {
    FileHandle.standardError.write(Data("MASTER_KEY is not set; refusing to start\n".utf8))
    exit(1)
}

let app = try await buildApplication(config: config)
try await app.runService()

import Foundation
import Logging

/// Admin commands bundled in the server binary (docs/spec.md §4 item 9),
/// run on the VPS through `docker compose exec`:
///   ota-box create-admin --email <email> --name <name>
///   ota-box reset-totp --email <email>
///   ota-box schema-version
///
/// Both go through the same flows as the admin API. When SMTP is not
/// configured, the one-time URL is printed to stdout instead of mailed
/// (create-admin); reset-totp follows the same rule so the emergency path
/// works without mail. Command executions are audit-logged with the
/// `admin_command` actor.
func runAdminCommand(arguments: [String], config: AppConfig) async -> Int32 {
    let logger = Logger(label: "ota-box")
    let command = arguments.first ?? ""

    func option(_ name: String) -> String? {
        guard let index = arguments.firstIndex(of: name), index + 1 < arguments.count else { return nil }
        return arguments[index + 1]
    }
    func printError(_ message: String) {
        FileHandle.standardError.write(Data((message + "\n").utf8))
    }

    // Prints the schema version this build migrates to. CI compares
    // it with the image label; it needs neither the database nor the
    // master key.
    if command == "schema-version" {
        print(currentSchemaVersion)
        return 0
    }

    guard let email = option("--email") else {
        printError("Usage: ota-box \(command) --email <email>\(command == "create-admin" ? " --name <name>" : "")")
        return 2
    }

    do {
        try config.prepareDatabasePath()
        let db = try await Database.open(path: config.databasePath, logger: logger)
        try await db.migrate(logger: logger)
        guard let masterKey = config.masterKeyBase64, !masterKey.isEmpty else {
            printError("MASTER_KEY is not set")
            try await db.close()
            return 1
        }
        let keys = try KeyStore(masterKeyBase64: masterKey, generation: config.masterKeyGeneration)
        let audit = AuditLogRepository(db: db)
        let outbox = EmailOutboxRepository(db: db, keys: keys)
        let auth = AuthService(db: db, keys: keys, config: config, audit: audit, outbox: outbox, logger: logger)
        let mailConfigured = config.smtpHost != nil

        func drainOutbox() async {
            guard mailConfigured, let smtpHost = config.smtpHost else { return }
            let transport = SMTPTransport(
                host: smtpHost,
                port: config.smtpPort,
                username: config.smtpUsername,
                password: config.smtpPassword,
                fromAddress: config.smtpFromAddress,
                fromHeader: config.smtpFrom,
                security: config.smtpSecurity,
                logger: logger
            )
            await MailSender(outbox: outbox, transport: transport, logger: logger).drainOnce()
        }

        switch command {
        case "create-admin":
            guard let name = option("--name") else {
                printError("Usage: ota-box create-admin --email <email> --name <name>")
                try await db.close()
                return 2
            }
            let (user, raw) = try await auth.createUser(actor: .adminCommand, name: name, email: email, role: "admin")
            print("Created admin user: \(user.email) (id=\(user.id))")
            if mailConfigured {
                await drainOutbox()
                print("Invitation mail sent to \(user.email)")
            } else {
                print("Mail is not configured. Activation URL: \(config.publicBaseURL)/activate/\(raw)")
            }
        case "reset-totp":
            guard let user = try await auth.users.findByEmail(email) else {
                printError("User not found: \(email)")
                try await db.close()
                return 1
            }
            let (_, raw) = try await auth.resetTOTP(actor: .adminCommand, userID: user.id)
            print("TOTP reset issued for: \(user.email)")
            if mailConfigured {
                await drainOutbox()
                print("Re-registration mail sent to \(user.email)")
            } else {
                print("Mail is not configured. Re-registration URL: \(config.publicBaseURL)/totp-reset/\(raw)")
            }
        default:
            printError("Unknown command: \(command)")
            try await db.close()
            return 2
        }
        try await db.close()
        return 0
    } catch let error as AuthFlowError {
        switch error {
        case .conflict(let message):
            printError(message)
        default:
            printError("Error: \(error)")
        }
        return 1
    } catch {
        printError("Error: \(error)")
        return 1
    }
}

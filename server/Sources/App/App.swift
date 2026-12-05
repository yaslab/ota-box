import Foundation
import Hummingbird
import Logging
import ServiceLifecycle

struct HealthResponse: ResponseCodable {
    let status: String
    let database: String
}

/// Everything the routes and services share.
struct AppContext: Sendable {
    let config: AppConfig
    let db: Database
    let audit: AuditLogRepository
    let jobs: JobRegistry
    /// Nil when MASTER_KEY is not configured (mail is disabled then).
    let outbox: EmailOutboxRepository?
}

/// Builds the application: opens the database, applies migrations,
/// registers routes and background services.
func buildApplication(config: AppConfig) async throws -> some ApplicationProtocol {
    let logger = Logger(label: "ota-box")

    try FileManager.default.createDirectory(
        atPath: (config.dataDir as NSString).appendingPathComponent("builds"),
        withIntermediateDirectories: true
    )
    let db = try await Database.open(path: config.databasePath, logger: logger)
    try await db.migrate(logger: logger)

    let audit = AuditLogRepository(db: db)
    let jobs = JobRegistry(logger: logger)
    await jobs.register(name: "audit-log-retention") {
        try await audit.deleteOlderThanOneYear()
    }

    var outbox: EmailOutboxRepository?
    // DatabaseCloseService first: the group shuts services down in reverse
    // order, so the connection closes after the other services have stopped.
    var services: [any Service] = [
        DatabaseCloseService(db: db, logger: logger),
        DailyJobService(registry: jobs, logger: logger),
    ]
    if let masterKey = config.masterKeyBase64, !masterKey.isEmpty {
        let keys = try KeyStore(masterKeyBase64: masterKey, generation: config.masterKeyGeneration)
        let repository = EmailOutboxRepository(db: db, keys: keys)
        outbox = repository
        services.append(
            MailSenderService(
                sender: MailSender(outbox: repository, transport: LogMailTransport(logger: logger), logger: logger),
                logger: logger
            )
        )
    } else {
        logger.warning("MASTER_KEY is not set; the mail outbox is disabled")
    }

    let context = AppContext(config: config, db: db, audit: audit, jobs: jobs, outbox: outbox)
    return buildApplication(config: config, context: context, services: services, logger: logger)
}

/// Builds the application around an already-prepared context (used by tests).
func buildApplication(
    config: AppConfig,
    context: AppContext,
    services: [any Service],
    logger: Logger
) -> some ApplicationProtocol {
    let router = Router()
    router.addMiddleware {
        JSONErrorMiddleware()
    }
    router.get("healthz") { _, _ -> HealthResponse in
        _ = try await context.db.query("SELECT 1")
        return HealthResponse(status: "ok", database: "ok")
    }

    var app = Application(
        router: router,
        configuration: .init(address: .hostname(config.host, port: config.port)),
        logger: logger
    )
    app.addServices(services)
    return app
}

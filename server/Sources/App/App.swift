import Foundation
import Hummingbird
import Logging
import NIOCore
import ServiceLifecycle

/// Everything the routes and services share.
struct AppContext: Sendable {
    let config: AppConfig
    let db: Database
    let audit: AuditLogRepository
    let jobs: JobRegistry
    /// Nil when MASTER_KEY is not configured (mail is disabled then).
    let outbox: EmailOutboxRepository?
    /// Nil when MASTER_KEY is not configured.
    let keys: KeyStore?
    /// Nil when MASTER_KEY is not configured (authentication needs the
    /// key store for TOTP secrets).
    let auth: AuthService?
}

/// Builds the application: opens the database, applies migrations,
/// registers routes and background services.
func buildApplication(config: AppConfig) async throws -> some ApplicationProtocol {
    let logger = Logger(label: "ota-box")

    try FileManager.default.createDirectory(
        atPath: config.buildsDir,
        withIntermediateDirectories: true
    )
    try config.prepareDatabasePath()
    let db = try await Database.open(path: config.databasePath, logger: logger)
    try await db.migrate(logger: logger)

    let audit = AuditLogRepository(db: db)
    let jobs = JobRegistry(logger: logger)
    await jobs.register(name: "audit-log-retention") {
        try await audit.deleteOlderThanOneYear()
    }
    await jobs.register(name: "install-event-retention") {
        try await InstallEventRepository(db: db).deleteOlderThanOneYear()
    }
    // Leftover upload temp files: at startup nothing can be in flight, so
    // everything in the temp directory is stale (docs/design/api/api.md).
    ReleaseMaintenance.cleanupUploadTemp(uploadTempDir: config.uploadTempDir, olderThan: 0, logger: logger)
    await jobs.register(name: "release-retention") {
        _ = try await ReleaseMaintenance.applyRetention(
            db: db, buildsDir: config.buildsDir, audit: audit, logger: logger
        )
    }
    await jobs.register(name: "upload-temp-cleanup") {
        ReleaseMaintenance.cleanupUploadTemp(uploadTempDir: config.uploadTempDir, olderThan: 24 * 3600, logger: logger)
    }

    var outbox: EmailOutboxRepository?
    var keys: KeyStore?
    var auth: AuthService?
    // DatabaseCloseService first: the group shuts services down in reverse
    // order, so the connection closes after the other services have stopped.
    var services: [any Service] = [
        DatabaseCloseService(db: db, logger: logger),
        DailyJobService(registry: jobs, logger: logger, timeZone: config.timeZone),
    ]
    if let masterKey = config.masterKeyBase64, !masterKey.isEmpty {
        // Holds the current master key plus the previous one during a
        // rotation, so older ciphertexts stay readable (docs/spec.md §6.2).
        let keyStore = try KeyStore(config: config)
        keys = keyStore
        let repository = EmailOutboxRepository(db: db, keys: keyStore)
        outbox = repository
        await jobs.register(name: "profile-expiry-notification") {
            _ = try await ReleaseMaintenance.notifyExpiringProfiles(db: db, outbox: repository)
        }
        auth = AuthService(
            db: db, keys: keyStore, config: config, audit: audit, outbox: repository, logger: logger
        )
        let transport: any MailTransport
        if let smtpHost = config.smtpHost {
            transport = SMTPTransport(
                host: smtpHost,
                port: config.smtpPort,
                username: config.smtpUsername,
                password: config.smtpPassword,
                fromAddress: config.smtpFromAddress,
                fromHeader: config.smtpFrom,
                security: config.smtpSecurity,
                logger: logger
            )
        } else {
            transport = LogMailTransport(logger: logger)
        }
        services.append(
            MailSenderService(
                sender: MailSender(outbox: repository, transport: transport, logger: logger),
                logger: logger
            )
        )
    } else {
        logger.warning("MASTER_KEY is not set; the mail outbox and authentication are disabled")
    }

    let context = AppContext(config: config, db: db, audit: audit, jobs: jobs, outbox: outbox, keys: keys, auth: auth)
    return buildApplication(config: config, context: context, services: services, logger: logger)
}

/// Builds the application around an already-prepared context (used by tests).
func buildApplication(
    config: AppConfig,
    context: AppContext,
    services: [any Service],
    logger: Logger
) -> some ApplicationProtocol {
    let router = Router(context: AppRequestContext.self)
    router.addMiddleware {
        RequestLoggingMiddleware(logger: logger)
        JSONErrorMiddleware()
    }
    // docs/spec.md §6.5: the body is a fixed short string only; no version
    // or internal state. The database is still checked, and only the status
    // code reflects the outcome.
    router.get("healthz") { _, _ -> Response in
        do {
            _ = try await context.db.query("SELECT 1")
            return Response(
                status: .ok,
                headers: [.contentType: "text/plain; charset=utf-8"],
                body: .init(byteBuffer: ByteBuffer(string: "ok"))
            )
        } catch {
            return Response(
                status: .serviceUnavailable,
                headers: [.contentType: "text/plain; charset=utf-8"],
                body: .init(byteBuffer: ByteBuffer(string: "unavailable"))
            )
        }
    }
    registerAuthRoutes(router: router, context: context)
    registerAppRoutes(router: router, context: context, logger: logger)
    registerDistributionRoutes(router: router, context: context, logger: logger)
    registerAdminRoutes(router: router, context: context)
    registerWebRoutes(router: router)

    var app = Application(
        router: router,
        configuration: .init(address: .hostname(config.host, port: config.port)),
        logger: logger
    )
    app.addServices(services)
    return app
}

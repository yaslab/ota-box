import Foundation
import Logging
import ServiceLifecycle

/// Closes the database connection when the application shuts down.
///
/// `SQLiteConnection` asserts in its deinitializer when it was not closed,
/// so the connection must be closed explicitly before the `Database` is
/// deallocated. Register this service first: the group shuts services down
/// in reverse order, so the connection is closed after the services that
/// use the database have stopped.
struct DatabaseCloseService: Service {
    let db: Database
    let logger: Logger

    func run() async throws {
        try? await gracefulShutdown()
        do {
            try await db.close()
        } catch {
            logger.warning("Failed to close the database connection: \(error)")
        }
    }
}

/// Periodically drains the email outbox (docs/spec.md §6.2).
struct MailSenderService: Service {
    let sender: MailSender
    let logger: Logger

    func run() async throws {
        logger.info("Mail sender service started")
        while !Task.isCancelled {
            await sender.drainOnce()
            do {
                // Wake early on graceful shutdown. The service group signals
                // each service and waits for it to finish, and only cancels
                // tasks after the grace period (which is unset here), so a
                // plain sleep would hang shutdown indefinitely.
                try await cancelWhenGracefulShutdown {
                    try await Task.sleep(for: .seconds(30))
                }
            } catch {
                break // cancelled or shutting down: exit the loop
            }
        }
    }
}

/// Runs the registered daily jobs once a day at 03:00 in the configured
/// time zone (AppConfig.timeZone, from the TZ environment variable,
/// defaulting to Asia/Tokyo). The container's system time zone is not
/// relied on: compose does not propagate the host's zone.
struct DailyJobService: Service {
    let registry: JobRegistry
    let logger: Logger
    let timeZone: TimeZone

    func run() async throws {
        logger.info("Daily job service started")
        while !Task.isCancelled {
            let seconds = Self.secondsUntilNextRun(timeZone: timeZone)
            do {
                // Same as MailSenderService: wake early on graceful shutdown
                // instead of sleeping until 03:00.
                try await cancelWhenGracefulShutdown {
                    try await Task.sleep(for: .seconds(seconds))
                }
            } catch {
                break // cancelled or shutting down: exit the loop
            }
            if Task.isCancelled { break }
            await registry.runAll()
        }
    }

    static func secondsUntilNextRun(now: Date = Date(), timeZone: TimeZone) -> TimeInterval {
        var calendar = Calendar.current
        calendar.timeZone = timeZone
        var components = calendar.dateComponents([.year, .month, .day], from: now)
        components.hour = 3
        components.minute = 0
        components.second = 0
        var next = calendar.date(from: components) ?? now
        if next <= now {
            next = calendar.date(byAdding: .day, value: 1, to: next) ?? now.addingTimeInterval(24 * 3600)
        }
        return next.timeIntervalSince(now)
    }
}

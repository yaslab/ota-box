import Foundation
import Logging

/// Registry for jobs that run once a day (retention, expiry notifications, ...).
/// Each step registers its own jobs; this class is only the mechanism.
actor JobRegistry {
    struct Job: Sendable {
        let name: String
        let run: @Sendable () async throws -> Void
    }

    private var jobs: [Job] = []
    private let logger: Logger

    init(logger: Logger) {
        self.logger = logger
    }

    func register(name: String, run: @escaping @Sendable () async throws -> Void) {
        jobs.append(Job(name: name, run: run))
    }

    /// Runs every registered job once, logging failures without stopping the rest.
    func runAll() async {
        for job in jobs {
            do {
                try await job.run()
                logger.info("Daily job finished: \(job.name)")
            } catch {
                logger.error("Daily job failed: \(job.name): \(error)")
            }
        }
    }

    var jobNames: [String] { jobs.map(\.name) }
}

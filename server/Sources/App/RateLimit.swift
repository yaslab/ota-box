import Foundation

/// In-memory rate limiting (docs/design/security.md). The server is a
/// single process, so counters live in memory. Limits apply per IP address
/// and per account; the account limit is a progressive delay, never a hard
/// lockout, so an attacker cannot lock the legitimate user out.
actor RateLimiter {
    private var failures: [String: [Date]] = [:]
    private var accessesSinceSweep = 0
    private let now: @Sendable () -> Date

    init(now: @escaping @Sendable () -> Date = { Date() }) {
        self.now = now
    }

    /// Failures older than this no longer count.
    private static let window: TimeInterval = 10 * 60
    /// Delay after the n-th consecutive failure: none for the first three,
    /// then 2, 4, 8, ... seconds, capped at 300.
    static func delay(failureCount: Int) -> TimeInterval {
        guard failureCount > 3 else { return 0 }
        return min(300, pow(2.0, Double(failureCount - 3)))
    }

    /// Seconds the caller must still wait before the next attempt for this
    /// key, or 0 when an attempt is allowed now.
    func retryAfter(key: String) -> TimeInterval {
        sweepIfNeeded()
        let attempts = recentFailures(key: key)
        guard let last = attempts.last else { return 0 }
        let wait = Self.delay(failureCount: attempts.count)
        let remaining = last.addingTimeInterval(wait).timeIntervalSince(now())
        return max(0, remaining)
    }

    func recordFailure(key: String) {
        sweepIfNeeded()
        var attempts = recentFailures(key: key)
        attempts.append(now())
        failures[key] = attempts
    }

    func recordSuccess(key: String) {
        failures[key] = nil
    }

    func failureCount(key: String) -> Int {
        recentFailures(key: key).count
    }

    private func recentFailures(key: String) -> [Date] {
        let cutoff = now().addingTimeInterval(-Self.window)
        let kept = (failures[key] ?? []).filter { $0 > cutoff }
        if kept.count != (failures[key] ?? []).count {
            failures[key] = kept.isEmpty ? nil : kept
        }
        return kept
    }

    /// Periodically drops keys whose failures have all aged out of the
    /// window. Access-time filtering already bounds each key's array, but
    /// without a sweep the dictionary itself would keep one (empty) entry
    /// per IP address or account ever seen.
    private func sweepIfNeeded() {
        accessesSinceSweep += 1
        guard accessesSinceSweep >= 256 else { return }
        accessesSinceSweep = 0
        let cutoff = now().addingTimeInterval(-Self.window)
        failures = failures.filter { _, dates in
            dates.contains { $0 > cutoff }
        }
    }
}

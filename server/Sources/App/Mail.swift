import Foundation
import Logging
import SQLiteNIO

struct OutgoingMail: Sendable {
    let recipient: String
    let subject: String
    let body: String
}

/// Delivers one message. Implementations: log output (development/tests) and SMTP.
protocol MailTransport: Sendable {
    func send(_ mail: OutgoingMail) async throws
}

/// Development transport: writes the mail to the log instead of sending it.
/// Bodies are never logged in production paths; this transport exists for
/// local development and tests only.
struct LogMailTransport: MailTransport {
    let logger: Logger
    func send(_ mail: OutgoingMail) async throws {
        logger.info("Mail (not sent, log transport): to=\(mail.recipient) subject=\(mail.subject)")
    }
}

struct PendingMail: Sendable {
    let id: Int
    let mail: OutgoingMail
    let attempts: Int
    let createdAt: String
}

/// The email outbox (docs/spec.md §6.2). Mail is queued here first and sent
/// asynchronously, so a mail failure never blocks the operation that caused it.
/// Bodies are stored encrypted and erased once delivery finishes.
struct EmailOutboxRepository: Sendable {
    let db: Database
    let keys: KeyStore

    func enqueue(recipient: String, kind: String, subject: String, body: String) async throws {
        let encrypted = try keys.encrypt(Data(body.utf8), for: .outboxEncryption)
        try await db.execute(
            """
            INSERT INTO email_outbox (recipient, kind, subject, body_encrypted, status, attempts, next_attempt_at, created_at)
            VALUES (?, ?, ?, ?, 'pending', 0, ?, ?)
            """,
            [
                .text(recipient),
                .text(kind),
                .text(subject),
                .blob(ByteBuffer(bytes: encrypted)),
                .text(nowISO8601()),
                .text(nowISO8601()),
            ]
        )
    }

    /// Mails whose next attempt is due.
    func due(limit: Int = 20) async throws -> [PendingMail] {
        let rows = try await db.query(
            """
            SELECT id, recipient, subject, body_encrypted, attempts, created_at FROM email_outbox
            WHERE status = 'pending' AND (next_attempt_at IS NULL OR next_attempt_at <= ?)
            ORDER BY id LIMIT ?
            """,
            [.text(nowISO8601()), .integer(Int(limit))]
        )
        return try rows.map { row in
            let encrypted = row.column("body_encrypted")?.blob.map { Data($0.readableBytesView) } ?? Data()
            let body = try keys.decrypt(encrypted, for: .outboxEncryption)
            return PendingMail(
                id: row.column("id")?.integer ?? 0,
                mail: OutgoingMail(
                    recipient: row.column("recipient")?.string ?? "",
                    subject: row.column("subject")?.string ?? "",
                    body: String(decoding: body, as: UTF8.self)
                ),
                attempts: Int(row.column("attempts")?.integer ?? 0),
                createdAt: row.column("created_at")?.string ?? ""
            )
        }
    }

    func markSent(id: Int) async throws {
        try await db.execute(
            "UPDATE email_outbox SET status = 'sent', sent_at = ?, body_encrypted = NULL WHERE id = ?",
            [.text(nowISO8601()), .integer(id)]
        )
    }

    /// Records a failed attempt. Retries continue for up to 24 hours after the
    /// mail was queued; after that the mail is marked failed and its body erased.
    func markAttemptFailed(_ mail: PendingMail, error: String, now: Date = Date()) async throws {
        let attempts = mail.attempts + 1
        let created = ISO8601DateFormatter().date(from: mail.createdAt) ?? now
        let isFinal = now.timeIntervalSince(created) > 24 * 3600
        if isFinal {
            try await db.execute(
                """
                UPDATE email_outbox SET status = 'failed', attempts = ?, last_error = ?, body_encrypted = NULL WHERE id = ?
                """,
                [.integer(Int(attempts)), .text(error), .integer(mail.id)]
            )
        } else {
            // Exponential backoff: 1, 2, 4, ... minutes, capped at 60.
            let delayMinutes = min(60.0, pow(2.0, Double(attempts - 1)))
            let next = ISO8601DateFormatter().string(from: now.addingTimeInterval(delayMinutes * 60))
            try await db.execute(
                "UPDATE email_outbox SET attempts = ?, last_error = ?, next_attempt_at = ? WHERE id = ?",
                [.integer(Int(attempts)), .text(error), .text(next), .integer(mail.id)]
            )
        }
    }

    func count(status: String) async throws -> Int {
        let rows = try await db.query("SELECT COUNT(*) AS c FROM email_outbox WHERE status = ?", [.text(status)])
        return Int(rows.first?.column("c")?.integer ?? 0)
    }
}

/// Sends queued mail once. Called periodically by the sender service and
/// directly from tests.
struct MailSender: Sendable {
    let outbox: EmailOutboxRepository
    let transport: any MailTransport
    let logger: Logger

    func drainOnce() async {
        do {
            for mail in try await outbox.due() {
                do {
                    try await transport.send(mail.mail)
                    try await outbox.markSent(id: mail.id)
                } catch {
                    logger.warning("Mail delivery failed (id=\(mail.id)): \(error)")
                    try? await outbox.markAttemptFailed(mail, error: String(describing: error))
                }
            }
        } catch {
            logger.error("Mail outbox drain failed: \(error)")
        }
    }
}

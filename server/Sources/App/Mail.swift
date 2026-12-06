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

/// Why a stored mail body could not be decrypted. The distinction decides
/// what the sender does with the mail (see `MailSender.drainOnce`).
enum MailDecryptionFailure: Sendable {
    /// The configured keys do not open the ciphertext, while the stored
    /// value itself is well-formed. This covers the key for the
    /// ciphertext's generation not being configured (e.g.
    /// MASTER_KEY_PREVIOUS was forgotten while a rotation was in flight)
    /// and AES-GCM authentication failing, which a wrong key — a mistyped
    /// previous key, or the generation numbers of the old and new keys
    /// swapped — causes just as well as corrupt data; the two cannot be
    /// told apart. These are configuration mistakes, not proven bad data:
    /// once the configuration is fixed the mail can be delivered, so the
    /// mail is retried like a delivery failure instead of being failed at
    /// once. The usual 24-hour retry limit still applies, so the body is
    /// guaranteed to be erased eventually.
    case keyMismatch(String)
    /// The stored body is malformed: its header is unreadable, or it is
    /// too short to hold a sealed box. No configuration change can fix
    /// this, so the mail is failed at once.
    case corrupt(String)

    var message: String {
        switch self {
        case .keyMismatch(let message), .corrupt(let message):
            return message
        }
    }
}

/// A queued mail whose delivery is due. `mail` is nil when the stored body
/// could not be decrypted; `decryptionFailure` then says why, so the sender
/// can retry or fail just that one mail without holding up the rest of the
/// queue.
struct DueMail: Sendable {
    let id: Int
    let attempts: Int
    let createdAt: String
    let mail: OutgoingMail?
    let decryptionFailure: MailDecryptionFailure?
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

    /// Mails whose next attempt is due. A body that fails to decrypt does not
    /// fail the whole batch: the row is returned with `mail == nil` and the
    /// classified failure attached, so the sender can handle just that one
    /// mail.
    func due(limit: Int = 20) async throws -> [DueMail] {
        let rows = try await db.query(
            """
            SELECT id, recipient, subject, body_encrypted, attempts, created_at FROM email_outbox
            WHERE status = 'pending' AND (next_attempt_at IS NULL OR next_attempt_at <= ?)
            ORDER BY id LIMIT ?
            """,
            [.text(nowISO8601()), .integer(Int(limit))]
        )
        return rows.map { row in
            let encrypted = row.column("body_encrypted")?.blob.map { Data($0.readableBytesView) } ?? Data()
            let mail: OutgoingMail?
            let decryptionFailure: MailDecryptionFailure?
            do {
                let body = try keys.decrypt(encrypted, for: .outboxEncryption)
                mail = OutgoingMail(
                    recipient: row.column("recipient")?.string ?? "",
                    subject: row.column("subject")?.string ?? "",
                    body: String(decoding: body, as: UTF8.self)
                )
                decryptionFailure = nil
            } catch let error as KeyError {
                mail = nil
                switch error {
                case .unknownGeneration, .authenticationFailed:
                    decryptionFailure = .keyMismatch(String(describing: error))
                default:
                    decryptionFailure = .corrupt(String(describing: error))
                }
            } catch {
                mail = nil
                decryptionFailure = .corrupt(String(describing: error))
            }
            return DueMail(
                id: row.column("id")?.integer ?? 0,
                attempts: Int(row.column("attempts")?.integer ?? 0),
                createdAt: row.column("created_at")?.string ?? "",
                mail: mail,
                decryptionFailure: decryptionFailure
            )
        }
    }

    func markSent(id: Int) async throws {
        try await db.execute(
            "UPDATE email_outbox SET status = 'sent', sent_at = ?, body_encrypted = NULL WHERE id = ?",
            [.text(nowISO8601()), .integer(id)]
        )
    }

    /// Records a failed delivery attempt. Retries continue for up to 24 hours
    /// after the mail was queued; after that the mail is marked failed and
    /// its body erased.
    func markAttemptFailed(_ mail: DueMail, error: String, now: Date = Date()) async throws {
        let attempts = mail.attempts + 1
        let created = ISO8601DateFormatter().date(from: mail.createdAt) ?? now
        let isFinal = now.timeIntervalSince(created) > 24 * 3600
        if isFinal {
            try await markFailed(id: mail.id, attempts: attempts, error: error)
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

    /// Permanently fails a mail and erases its encrypted body. Used when
    /// delivery can never succeed, e.g. the stored body is malformed.
    func markFailed(id: Int, attempts: Int, error: String) async throws {
        try await db.execute(
            "UPDATE email_outbox SET status = 'failed', attempts = ?, last_error = ?, body_encrypted = NULL WHERE id = ?",
            [.integer(attempts), .text(error), .integer(id)]
        )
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
        let due: [DueMail]
        do {
            due = try await outbox.due()
        } catch {
            logger.error("Mail outbox drain failed: \(error)")
            return
        }
        for mail in due {
            guard let outgoing = mail.mail else {
                let message = mail.decryptionFailure?.message ?? "unknown error"
                if case .keyMismatch = mail.decryptionFailure {
                    // The configured keys do not open this mail (a rotation
                    // mistake: the previous key left unset, a wrong value,
                    // or swapped generation numbers). Retry like a delivery
                    // failure, keeping the body: once the configuration is
                    // fixed the mail goes out, and only the usual 24-hour
                    // limit fails it.
                    logger.warning("Mail body cannot be decrypted yet (id=\(mail.id)): \(message)")
                    try? await outbox.markAttemptFailed(mail, error: "body decryption failed: \(message)")
                } else {
                    // Malformed body: retrying can never fix this. Fail the
                    // mail (erasing the body) and keep draining the rest.
                    logger.error("Mail body cannot be decrypted (id=\(mail.id)): \(message)")
                    try? await outbox.markFailed(
                        id: mail.id,
                        attempts: mail.attempts + 1,
                        error: "body decryption failed: \(message)"
                    )
                }
                continue
            }
            do {
                try await transport.send(outgoing)
                try await outbox.markSent(id: mail.id)
            } catch {
                logger.warning("Mail delivery failed (id=\(mail.id)): \(error)")
                try? await outbox.markAttemptFailed(mail, error: String(describing: error))
            }
        }
    }
}

import Foundation
import Logging
import XCTest

@testable import App

final class FoundationTests: XCTestCase {
    private func makeKeyStore(generation: Int = 1) throws -> KeyStore {
        try KeyStore(
            masterKeyBase64: Data(repeating: 3, count: 32).base64EncodedString(),
            generation: generation
        )
    }

    func testKeyDerivationAndEncryptionRoundtrip() throws {
        let keys = try makeKeyStore()
        let plaintext = Data("activation link".utf8)
        let encrypted = try keys.encrypt(plaintext, for: .outboxEncryption)
        XCTAssertNotEqual(encrypted, plaintext)
        XCTAssertEqual(try keys.decrypt(encrypted, for: .outboxEncryption), plaintext)
        // A different purpose derives a different key and must not decrypt.
        XCTAssertThrowsError(try keys.decrypt(encrypted, for: .totpEncryption))
        // A different generation also derives a different key.
        let otherGeneration = try makeKeyStore(generation: 2)
        XCTAssertThrowsError(try otherGeneration.decrypt(encrypted, for: .outboxEncryption))
    }

    func testMissingMasterKeyThrows() {
        XCTAssertThrowsError(try KeyStore(masterKeyBase64: nil, generation: 1))
        XCTAssertThrowsError(try KeyStore(masterKeyBase64: "!!!", generation: 1))
    }

    func testMigrationsAuditAndOutbox() async throws {
        let logger = Logger(label: "test")
        let db = try await Database.openInMemory(logger: logger)
        try await db.migrate(logger: logger)
        // Migrations are idempotent.
        try await db.migrate(logger: logger)

        let audit = AuditLogRepository(db: db)
        try await audit.record(actor: .system, action: "test.event")
        try await audit.record(actor: .user(42), action: "user.created", targetType: "user", targetId: 42)
        let count = try await audit.count()
        XCTAssertEqual(count, 2)

        let keys = try makeKeyStore()
        let outbox = EmailOutboxRepository(db: db, keys: keys)
        try await outbox.enqueue(recipient: "a@example.com", kind: "invitation", subject: "Invite", body: "secret link")
        let pendingCount = try await outbox.count(status: "pending")
        XCTAssertEqual(pendingCount, 1)

        // Successful delivery: sent, and the encrypted body is erased.
        let collector = CollectingTransport()
        let sender = MailSender(outbox: outbox, transport: collector, logger: logger)
        await sender.drainOnce()
        let sentMails = await collector.sent
        XCTAssertEqual(sentMails.count, 1)
        XCTAssertEqual(sentMails.first?.body, "secret link")
        let sentCount = try await outbox.count(status: "sent")
        XCTAssertEqual(sentCount, 1)
        let rows = try await db.query("SELECT body_encrypted FROM email_outbox WHERE status = 'sent'")
        XCTAssertTrue(rows.first?.column("body_encrypted")?.isNull ?? false)

        // Failing delivery: stays pending with attempts incremented.
        try await outbox.enqueue(recipient: "b@example.com", kind: "other", subject: "Hi", body: "body")
        let failingSender = MailSender(outbox: outbox, transport: FailingTransport(), logger: logger)
        await failingSender.drainOnce()
        let attemptRows = try await db.query("SELECT attempts FROM email_outbox WHERE recipient = 'b@example.com'")
        XCTAssertEqual(attemptRows.first?.column("attempts")?.integer, 1)
        let stillPending = try await outbox.count(status: "pending")
        XCTAssertEqual(stillPending, 1)

        try await db.close()
    }

    func testFileDatabaseUsesWAL() async throws {
        let logger = Logger(label: "test")
        let dir = NSTemporaryDirectory() + "ota-box-wal-\(UUID().uuidString)"
        let db = try await Database.open(path: dir + "/test.sqlite", logger: logger)
        let rows = try await db.query("PRAGMA journal_mode")
        XCTAssertEqual(rows.first?.columns.first?.data.string, "wal")
        try await db.close()
    }
}

actor CollectingTransport: MailTransport {
    var sent: [OutgoingMail] = []
    func send(_ mail: OutgoingMail) async throws {
        sent.append(mail)
    }
}

struct FailingTransport: MailTransport {
    struct Failure: Error {}
    func send(_ mail: OutgoingMail) async throws {
        throw Failure()
    }
}

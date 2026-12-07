import Crypto
import Foundation
import Logging
import NIOCore
import Testing

@testable import App

@Suite struct FoundationTests {
    private func makeKeyStore(generation: Int = 1) throws -> KeyStore {
        try KeyStore(
            masterKeyBase64: Data(repeating: 3, count: 32).base64EncodedString(),
            generation: generation
        )
    }

    @Test func testKeyDerivationAndEncryptionRoundtrip() throws {
        let keys = try makeKeyStore()
        let plaintext = Data("activation link".utf8)
        let encrypted = try keys.encrypt(plaintext, for: .outboxEncryption)
        #expect((encrypted) != (plaintext))
        #expect((try keys.decrypt(encrypted, for: .outboxEncryption)) == (plaintext))
        // A different purpose derives a different key and must not decrypt.
        #expect(throws: (any Error).self) { try keys.decrypt(encrypted, for: .totpEncryption) }
        // A different generation also derives a different key.
        let otherGeneration = try makeKeyStore(generation: 2)
        #expect(throws: (any Error).self) { try otherGeneration.decrypt(encrypted, for: .outboxEncryption) }
    }

    @Test func testMissingMasterKeyThrows() {
        #expect(throws: (any Error).self) { try KeyStore(masterKeyBase64: nil, generation: 1) }
        #expect(throws: (any Error).self) { try KeyStore(masterKeyBase64: "!!!", generation: 1) }
    }

    @Test func testCiphertextCarriesGenerationAndSurvivesRotation() throws {
        let oldKey = Data(repeating: 3, count: 32).base64EncodedString()
        let newKey = Data(repeating: 4, count: 32).base64EncodedString()
        let plaintext = Data("totp secret".utf8)

        let before = try KeyStore(masterKeyBase64: oldKey, generation: 1)
        let encrypted = try before.encrypt(plaintext, for: .totpEncryption)
        #expect((try KeyStore.generation(of: encrypted)) == (1))

        // Rotation: generation 2 is current, generation 1 is still held.
        let after = try KeyStore(masterKeys: [1: oldKey, 2: newKey], currentGeneration: 2)
        #expect((after.currentGeneration) == (2))
        #expect((try after.decrypt(encrypted, for: .totpEncryption)) == (plaintext))

        // New values are written with the new generation.
        let newEncrypted = try after.encrypt(plaintext, for: .totpEncryption)
        #expect((try KeyStore.generation(of: newEncrypted)) == (2))
        #expect((try after.decrypt(newEncrypted, for: .totpEncryption)) == (plaintext))

        // Without the old generation configured, the old value is unreadable.
        let newOnly = try KeyStore(masterKeyBase64: newKey, generation: 2)
        #expect(throws: (any Error).self) { try newOnly.decrypt(encrypted, for: .totpEncryption) }
    }

    @Test func testSigningKeyIsGenerationAware() throws {
        let oldKey = Data(repeating: 3, count: 32).base64EncodedString()
        let newKey = Data(repeating: 4, count: 32).base64EncodedString()
        let message = Data("42.7.99.9999999999".utf8)

        let before = try KeyStore(masterKeyBase64: oldKey, generation: 1)
        let mac = HMAC<SHA256>.authenticationCode(for: message, using: try before.signingKey(forGeneration: 1))

        // After rotation, generation 1's signing key is unchanged, so tokens
        // issued before the rotation still verify.
        let after = try KeyStore(masterKeys: [1: oldKey, 2: newKey], currentGeneration: 2)
        #expect(HMAC<SHA256>.isValidAuthenticationCode(mac, authenticating: message, using: try after.signingKey(forGeneration: 1)))
        // A different generation derives a different key.
        #expect(!(HMAC<SHA256>.isValidAuthenticationCode(mac, authenticating: message, using: try after.signingKey(forGeneration: 2))))
        #expect(throws: (any Error).self) { try after.signingKey(forGeneration: 99) }
    }

    @Test func testConfigRejectsInvalidValues() {
        #expect(throws: (any Error).self) { try AppConfig.load(environment: ["PORT": "abc"]) }
        #expect(throws: (any Error).self) { try AppConfig.load(environment: ["PORT": "70000"]) }
        #expect(throws: (any Error).self) { try AppConfig.load(environment: ["MASTER_KEY_GENERATION": "zero"]) }
        #expect(throws: (any Error).self) { try AppConfig.load(environment: ["MASTER_KEY_GENERATION": "0"]) }
        // Generations are stored as UInt32 in ciphertext headers; a value
        // above that range must be rejected here, not trap at encryption.
        #expect(throws: (any Error).self) { try AppConfig.load(environment: ["MASTER_KEY_GENERATION": "4294967296"]) }
        #expect(throws: (any Error).self) {
            try AppConfig.load(environment: [
                "MASTER_KEY_PREVIOUS": Data(repeating: 3, count: 32).base64EncodedString(),
                "MASTER_KEY_PREVIOUS_GENERATION": "4294967296",
            ])
        }
        #expect(throws: (any Error).self) { try AppConfig.load(environment: ["TZ": "Not/AZone"]) }
        // Previous key without its generation (and vice versa) is a mistake.
        #expect(throws: (any Error).self) {
            try AppConfig.load(environment: [
                "MASTER_KEY_PREVIOUS": Data(repeating: 3, count: 32).base64EncodedString()
            ])
        }
        #expect(throws: (any Error).self) {
            try AppConfig.load(environment: [
                "MASTER_KEY_PREVIOUS_GENERATION": "1"
            ])
        }
        // Previous generation must differ from the current one.
        #expect(throws: (any Error).self) {
            try AppConfig.load(environment: [
                "MASTER_KEY_GENERATION": "2",
                "MASTER_KEY_PREVIOUS": Data(repeating: 3, count: 32).base64EncodedString(),
                "MASTER_KEY_PREVIOUS_GENERATION": "2",
            ])
        }
    }

    @Test func testConfigAcceptsGenerationAtUInt32Boundary() throws {
        let config = try AppConfig.load(environment: ["MASTER_KEY_GENERATION": "4294967295"])
        #expect((config.masterKeyGeneration) == (4_294_967_295))
    }

    @Test func testConfigTreatsEmptyValuesAsUnset() throws {
        let config = try AppConfig.load(environment: [
            "HOST": "",
            "PORT": "",
            "DATA_DIR": "",
            "MASTER_KEY": "",
            "MASTER_KEY_GENERATION": "",
            "MASTER_KEY_PREVIOUS": "",
            "MASTER_KEY_PREVIOUS_GENERATION": "",
            "PUBLIC_BASE_URL": "",
            "TZ": "",
        ])
        #expect((config.host) == ("0.0.0.0"))
        #expect((config.port) == (8080))
        #expect((config.dataDir) == ("./data"))
        #expect((config.masterKeyBase64) == nil)
        #expect((config.masterKeyGeneration) == (1))
        #expect((config.masterKeyPreviousBase64) == nil)
        #expect((config.masterKeyPreviousGeneration) == nil)
        #expect((config.publicBaseURL) == ("http://localhost:8080"))
        #expect((config.timeZoneIdentifier) == ("Asia/Tokyo"))
        // One half of the rotation pair set and the other empty (unset) is
        // still a configuration mistake.
        #expect(throws: (any Error).self) {
            try AppConfig.load(environment: [
                "MASTER_KEY_PREVIOUS": Data(repeating: 3, count: 32).base64EncodedString(),
                "MASTER_KEY_PREVIOUS_GENERATION": "",
            ])
        }
    }

    @Test func testConfigLoadsRotationPair() throws {
        let config = try AppConfig.load(environment: [
            "MASTER_KEY": Data(repeating: 4, count: 32).base64EncodedString(),
            "MASTER_KEY_GENERATION": "2",
            "MASTER_KEY_PREVIOUS": Data(repeating: 3, count: 32).base64EncodedString(),
            "MASTER_KEY_PREVIOUS_GENERATION": "1",
        ])
        #expect((config.masterKeyGeneration) == (2))
        #expect((config.masterKeyPreviousGeneration) == (1))
        #expect((config.port) == (8080))
        #expect((config.timeZoneIdentifier) == ("Asia/Tokyo"))
    }

    @Test func testCompatibilityFloorIsRecorded() async throws {
        let logger = Logger(label: "test")
        let db = try await Database.openInMemory(logger: logger)
        try await db.migrate(logger: logger)
        let floor = try await db.recordedCompatibilityFloor()
        #expect((floor) == (1))
        let rows = try await db.query("SELECT min_compatible_version FROM schema_migrations WHERE version = 1")
        #expect((rows.first?.column("min_compatible_version")?.integer) == (1))
        try await db.close()
    }

    @Test func testMigrateRefusesWhenFloorIsAboveCurrentVersion() async throws {
        let logger = Logger(label: "test")
        let db = try await Database.openInMemory(logger: logger)
        try await db.execute(
            """
            CREATE TABLE schema_migrations (
                version INTEGER PRIMARY KEY,
                applied_at TEXT NOT NULL,
                min_compatible_version INTEGER NOT NULL DEFAULT 1
            )
            """
        )
        try await db.execute(
            "INSERT INTO schema_migrations VALUES (?, ?, ?)",
            [.integer(999), .text(Timestamp.now()), .integer(currentSchemaVersion + 1)]
        )
        do {
            try await db.migrate(logger: logger)
            Issue.record("migrate should refuse a floor above the current schema version")
        } catch let error as SchemaCompatibilityError {
            guard case .floorAboveCurrentVersion(let floor, let current) = error else {
                Issue.record("unexpected error: \(error)")
                return
            }
            #expect((floor) == (currentSchemaVersion + 1))
            #expect((current) == (currentSchemaVersion))
        }
        try await db.close()
    }

    @Test func testSchemaVersionCommandSucceeds() async throws {
        let config = try AppConfig.load(environment: [:])
        let code = await runAdminCommand(arguments: ["schema-version"], config: config)
        #expect((code) == (0))
    }

    @Test func testCurrentSchemaVersionMatchesMigrations() {
        #expect((currentSchemaVersion) == (allMigrations.map(\.version).max()))
    }

    @Test func testLegacyDatabaseFileIsMovedToCanonicalName() throws {
        let dataDir = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("ota-box-legacy-db-\(UUID().uuidString)")
        let dbDir = (dataDir as NSString).appendingPathComponent("db")
        try FileManager.default.createDirectory(
            atPath: dbDir, withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(atPath: dataDir) }

        let config = AppConfig(
            host: "127.0.0.1", port: 0, dataDir: dataDir,
            masterKeyBase64: nil, masterKeyGeneration: 1,
            masterKeyPreviousBase64: nil, masterKeyPreviousGeneration: nil,
            publicBaseURL: "https://ota.example.com",
            timeZoneIdentifier: "Asia/Tokyo",
            smtpHost: nil, smtpPort: 587, smtpUsername: nil, smtpPassword: nil,
            smtpFrom: "ota-box@example.com", smtpSecurity: "none",
            uploadMaxFileBytes: 1, uploadMaxTotalBytes: 1, aapt2Path: nil
        )
        #expect(config.databasePath.hasSuffix("db/ota-box.sqlite3"))

        for suffix in ["", "-wal", "-shm"] {
            try Data("x".utf8).write(
                to: URL(fileURLWithPath: config.legacyDatabasePath + suffix)
            )
        }
        try config.prepareDatabasePath()
        for suffix in ["", "-wal", "-shm"] {
            #expect(FileManager.default.fileExists(atPath: config.databasePath + suffix), "missing moved file \(suffix)")
            #expect(!(FileManager.default.fileExists(atPath: config.legacyDatabasePath + suffix)))
        }

        // When both exist the canonical file wins and nothing moves.
        try Data("legacy".utf8).write(
            to: URL(fileURLWithPath: config.legacyDatabasePath)
        )
        try config.prepareDatabasePath()
        #expect((try String(contentsOfFile: config.databasePath, encoding: .utf8)) == ("x"))
        #expect(FileManager.default.fileExists(atPath: config.legacyDatabasePath))
    }

    @Test func testTransactionIsolatesConcurrentWrites() async throws {
        let logger = Logger(label: "test")
        let db = try await Database.openInMemory(logger: logger)
        try await db.execute("CREATE TABLE items (name TEXT)")
        let log = OrderLog()

        let transactionTask = Task {
            try await db.transaction {
                await log.append("tx-begin")
                try await db.execute("INSERT INTO items (name) VALUES ('a')")
                try await Task.sleep(for: .milliseconds(300))
                try await db.execute("INSERT INTO items (name) VALUES ('b')")
            }
        }
        // Wait until the transaction is under way, then write from outside.
        // With an unguarded connection this insert would land between 'a'
        // and 'b' (inside the transaction); it must wait for the commit.
        while await log.entries.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        try await db.execute("INSERT INTO items (name) VALUES ('outside')")
        try await transactionTask.value

        let rows = try await db.query("SELECT name FROM items ORDER BY rowid")
        #expect((rows.map { $0.column("name")?.string }) == (["a", "b", "outside"]))
        try await db.close()
    }

    @Test func testOutboxFailsUndecryptableMailAndContinues() async throws {
        let logger = Logger(label: "test")
        let db = try await Database.openInMemory(logger: logger)
        try await db.migrate(logger: logger)
        let keys = try makeKeyStore()
        let outbox = EmailOutboxRepository(db: db, keys: keys)

        // The corrupt mail comes first, so a poisoned queue head is covered.
        try await outbox.enqueue(recipient: "bad@example.com", kind: "other", subject: "Bad", body: "unreadable")
        try await outbox.enqueue(recipient: "good@example.com", kind: "other", subject: "Good", body: "readable")
        try await db.execute(
            "UPDATE email_outbox SET body_encrypted = ? WHERE recipient = 'bad@example.com'",
            [.blob(ByteBuffer(bytes: [0xFF, 0x01, 0x02]))]
        )

        let collector = CollectingTransport()
        let sender = MailSender(outbox: outbox, transport: collector, logger: logger)
        await sender.drainOnce()

        let sentMails = await collector.sent
        #expect((sentMails.map(\.recipient)) == (["good@example.com"]))
        let sentCount = try await outbox.count(status: "sent")
        #expect((sentCount) == (1))
        let failedCount = try await outbox.count(status: "failed")
        #expect((failedCount) == (1))
        let pendingCount = try await outbox.count(status: "pending")
        #expect((pendingCount) == (0))
        // The failed mail's body is erased.
        let rows = try await db.query("SELECT body_encrypted FROM email_outbox WHERE status = 'failed'")
        #expect(rows.first?.column("body_encrypted")?.isNull ?? false)

        try await db.close()
    }

    @Test func testOutboxRetriesMailWhoseKeyGenerationIsMissing() async throws {
        let logger = Logger(label: "test")
        let db = try await Database.openInMemory(logger: logger)
        try await db.migrate(logger: logger)
        let keys = try makeKeyStore()
        let outbox = EmailOutboxRepository(db: db, keys: keys)
        try await outbox.enqueue(recipient: "a@example.com", kind: "other", subject: "Hi", body: "readable later")

        // A store holding only generation 2 (the generation 1 key was left
        // out by mistake, e.g. MASTER_KEY_PREVIOUS unset during a rotation)
        // cannot decrypt the mail, but that is a configuration problem, not
        // bad data: the mail must be retried, not failed, and its body kept.
        let wrongKeys = try KeyStore(
            masterKeyBase64: Data(repeating: 9, count: 32).base64EncodedString(),
            generation: 2
        )
        let wrongOutbox = EmailOutboxRepository(db: db, keys: wrongKeys)
        let collector = CollectingTransport()
        let wrongSender = MailSender(outbox: wrongOutbox, transport: collector, logger: logger)
        await wrongSender.drainOnce()

        let afterRetry = try await db.query(
            "SELECT status, attempts, body_encrypted FROM email_outbox WHERE recipient = 'a@example.com'"
        )
        #expect((afterRetry.first?.column("status")?.string) == ("pending"))
        #expect((afterRetry.first?.column("attempts")?.integer) == (1))
        #expect(!(afterRetry.first?.column("body_encrypted")?.isNull ?? true))
        let sentWhileBroken = await collector.sent
        #expect(sentWhileBroken.isEmpty)

        // Once the configuration is fixed and the retry comes due, the same
        // mail is delivered.
        try await db.execute("UPDATE email_outbox SET next_attempt_at = '2000-01-01T00:00:00Z'")
        let sender = MailSender(outbox: outbox, transport: collector, logger: logger)
        await sender.drainOnce()
        let sentMails = await collector.sent
        #expect((sentMails.map(\.recipient)) == (["a@example.com"]))
        let sentCount = try await outbox.count(status: "sent")
        #expect((sentCount) == (1))

        try await db.close()
    }

    @Test func testOutboxFailsCorruptedCiphertextImmediately() async throws {
        let logger = Logger(label: "test")
        let db = try await Database.openInMemory(logger: logger)
        try await db.migrate(logger: logger)
        let keys = try makeKeyStore()
        let outbox = EmailOutboxRepository(db: db, keys: keys)
        try await outbox.enqueue(recipient: "a@example.com", kind: "other", subject: "Hi", body: "body")

        // Truncate the stored ciphertext: the format header stays valid,
        // but what follows is too short to hold a sealed box. The stored
        // value is malformed — no configuration change can fix it — so the
        // mail is failed at once and its body erased.
        let rows = try await db.query("SELECT body_encrypted FROM email_outbox")
        let stored = try #require(rows.first?.column("body_encrypted")?.blob.map { Data($0.readableBytesView) })
        let truncated = [UInt8](stored.prefix(KeyStore.headerByteCount + 4))
        try await db.execute(
            "UPDATE email_outbox SET body_encrypted = ?",
            [.blob(ByteBuffer(bytes: truncated))]
        )

        let collector = CollectingTransport()
        let sender = MailSender(outbox: outbox, transport: collector, logger: logger)
        await sender.drainOnce()

        let failedCount = try await outbox.count(status: "failed")
        #expect((failedCount) == (1))
        let pendingCount = try await outbox.count(status: "pending")
        #expect((pendingCount) == (0))
        let failedRows = try await db.query("SELECT body_encrypted FROM email_outbox WHERE status = 'failed'")
        #expect(failedRows.first?.column("body_encrypted")?.isNull ?? false)

        try await db.close()
    }

    @Test func testOutboxRetriesMailWhenAuthenticationFails() async throws {
        let logger = Logger(label: "test")
        let db = try await Database.openInMemory(logger: logger)
        try await db.migrate(logger: logger)
        let keys = try makeKeyStore()
        let outbox = EmailOutboxRepository(db: db, keys: keys)
        try await outbox.enqueue(recipient: "a@example.com", kind: "other", subject: "Hi", body: "body")

        // Flip a byte at the end of the stored ciphertext: the format
        // header stays valid, but the AES-GCM tag no longer matches. A
        // wrong key (a mistyped previous key, swapped generation numbers)
        // produces exactly this failure, and it cannot be told apart from
        // corrupt data, so the mail is retried — not failed — and its
        // body kept.
        let rows = try await db.query("SELECT body_encrypted FROM email_outbox")
        let original = try #require(rows.first?.column("body_encrypted")?.blob.map { Data($0.readableBytesView) })
        var tampered = original
        tampered[tampered.count - 1] ^= 0xFF
        try await db.execute(
            "UPDATE email_outbox SET body_encrypted = ?",
            [.blob(ByteBuffer(bytes: [UInt8](tampered)))]
        )

        let collector = CollectingTransport()
        let sender = MailSender(outbox: outbox, transport: collector, logger: logger)
        await sender.drainOnce()

        let afterRetry = try await db.query("SELECT status, attempts, body_encrypted FROM email_outbox")
        #expect((afterRetry.first?.column("status")?.string) == ("pending"))
        #expect((afterRetry.first?.column("attempts")?.integer) == (1))
        #expect(!(afterRetry.first?.column("body_encrypted")?.isNull ?? true))
        let sentWhileBroken = await collector.sent
        #expect(sentWhileBroken.isEmpty)

        // With intact data restored (the configuration fixed) and the
        // retry due, the same mail is delivered.
        try await db.execute(
            "UPDATE email_outbox SET body_encrypted = ?, next_attempt_at = '2000-01-01T00:00:00Z'",
            [.blob(ByteBuffer(bytes: [UInt8](original)))]
        )
        await sender.drainOnce()
        let sentMails = await collector.sent
        #expect((sentMails.map(\.recipient)) == (["a@example.com"]))
        let sentCount = try await outbox.count(status: "sent")
        #expect((sentCount) == (1))

        try await db.close()
    }

    @Test func testDailyJobRunsAt0300InConfiguredTimeZone() throws {
        // 2026-12-06 00:00 UTC is 09:00 in Asia/Tokyo; the next 03:00 there
        // is 18 hours later (2026-12-07 03:00 JST = 2026-12-06 18:00 UTC).
        let now = try #require(Timestamp.parse("2026-12-06T00:00:00Z"))
        let tokyo = try #require(TimeZone(identifier: "Asia/Tokyo"))
        let seconds = DailyJobService.secondsUntilNextRun(now: now, timeZone: tokyo)
        #expect(abs((seconds) - (18 * 3600)) <= (1))
    }

    @Test func testMigrationsAuditAndOutbox() async throws {
        let logger = Logger(label: "test")
        let db = try await Database.openInMemory(logger: logger)
        try await db.migrate(logger: logger)
        // Migrations are idempotent.
        try await db.migrate(logger: logger)

        let audit = AuditLogRepository(db: db)
        try await audit.record(actor: .system, action: "test.event")
        try await audit.record(actor: .user(42), action: "user.created", targetType: "user", targetId: 42)
        let count = try await audit.count()
        #expect((count) == (2))

        let keys = try makeKeyStore()
        let outbox = EmailOutboxRepository(db: db, keys: keys)
        try await outbox.enqueue(recipient: "a@example.com", kind: "invitation", subject: "Invite", body: "secret link")
        let pendingCount = try await outbox.count(status: "pending")
        #expect((pendingCount) == (1))

        // Successful delivery: sent, and the encrypted body is erased.
        let collector = CollectingTransport()
        let sender = MailSender(outbox: outbox, transport: collector, logger: logger)
        await sender.drainOnce()
        let sentMails = await collector.sent
        #expect((sentMails.count) == (1))
        #expect((sentMails.first?.body) == ("secret link"))
        let sentCount = try await outbox.count(status: "sent")
        #expect((sentCount) == (1))
        let rows = try await db.query("SELECT body_encrypted FROM email_outbox WHERE status = 'sent'")
        #expect(rows.first?.column("body_encrypted")?.isNull ?? false)

        // Failing delivery: stays pending with attempts incremented.
        try await outbox.enqueue(recipient: "b@example.com", kind: "other", subject: "Hi", body: "body")
        let failingSender = MailSender(outbox: outbox, transport: FailingTransport(), logger: logger)
        await failingSender.drainOnce()
        let attemptRows = try await db.query("SELECT attempts FROM email_outbox WHERE recipient = 'b@example.com'")
        #expect((attemptRows.first?.column("attempts")?.integer) == (1))
        let stillPending = try await outbox.count(status: "pending")
        #expect((stillPending) == (1))

        try await db.close()
    }

    @Test func testMigrationV5CarriesAppIconToNewestNonDeletedReleaseOnly() async throws {
        let logger = Logger(label: "test")
        let db = try await Database.openInMemory(logger: logger)

        // Recreate a database as it was before migration v5.
        try await db.execute(
            """
            CREATE TABLE schema_migrations (
                version INTEGER PRIMARY KEY,
                applied_at TEXT NOT NULL,
                min_compatible_version INTEGER NOT NULL DEFAULT 1
            )
            """
        )
        for migration in allMigrations where migration.version < 5 {
            for statement in migration.statements {
                try await db.execute(statement)
            }
            try await db.execute(
                """
                INSERT INTO schema_migrations (version, applied_at, min_compatible_version)
                VALUES (?, '2026-01-01T00:00:00Z', ?)
                """,
                [.integer(migration.version), .integer(migration.compatibleDownTo)]
            )
        }

        // App 1 has an app-level icon. Its newest release is deleted, so
        // the icon goes to the newest remaining (disabled) release only.
        // App 2 has no icon, so its release must stay without one.
        try await db.execute(
            """
            INSERT INTO apps (id, name, platform, bundle_id, icon_path, created_at, updated_at) VALUES
                (1, 'With Icon', 'ios', 'com.example.icon', '1/icon.png',
                 '2026-01-01T00:00:00Z', '2026-01-01T00:00:00Z'),
                (2, 'Without Icon', 'ios', 'com.example.noicon', NULL,
                 '2026-01-01T00:00:00Z', '2026-01-01T00:00:00Z')
            """
        )
        try await db.execute(
            """
            INSERT INTO releases
                (id, app_id, version, build_number, status, is_protected, created_at) VALUES
                (1, 1, '1.0', '1', 'active', 0, '2026-01-01T00:00:00Z'),
                (2, 1, '1.1', '2', 'disabled', 0, '2026-01-02T00:00:00Z'),
                (3, 1, '1.2', '3', 'deleted', 0, '2026-01-03T00:00:00Z'),
                (4, 2, '1.0', '1', 'active', 0, '2026-01-01T00:00:00Z')
            """
        )

        try await db.migrate(logger: logger)

        let rows = try await db.query("SELECT id, icon_path FROM releases ORDER BY id")
        #expect((rows.count) == (4))
        #expect((rows[0].column("icon_path")?.string) == nil)
        #expect((rows[1].column("icon_path")?.string) == ("1/icon.png"))
        #expect((rows[2].column("icon_path")?.string) == nil)
        #expect((rows[3].column("icon_path")?.string) == nil)

        try await db.close()
    }

    @Test func testFileDatabaseUsesWAL() async throws {
        let logger = Logger(label: "test")
        let dir = NSTemporaryDirectory() + "ota-box-wal-\(UUID().uuidString)"
        let db = try await Database.open(path: dir + "/test.sqlite", logger: logger)
        let rows = try await db.query("PRAGMA journal_mode")
        #expect((rows.first?.columns.first?.data.string) == ("wal"))
        try await db.close()
    }
}

actor OrderLog {
    var entries: [String] = []
    func append(_ entry: String) {
        entries.append(entry)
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

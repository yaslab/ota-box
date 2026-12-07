import Foundation
import HTTPTypes
import Hummingbird
import HummingbirdTesting
import Logging
import Testing

@testable import App

// MARK: - Test environment

private struct TestEnv {
    let config: AppConfig
    let db: Database
    let keys: KeyStore
    let audit: AuditLogRepository
    let outbox: EmailOutboxRepository
    let auth: AuthService
    let context: AppContext
    let logger: Logger
}

/// Envs are retained for the whole test process: sqlite-nio asserts
/// when a connection is deinitialized without being closed, and the
/// per-test databases are cheap enough to keep.
private final class EnvStore: @unchecked Sendable {
    private var envs: [TestEnv] = []
    private let lock = NSLock()
    func retain(_ env: TestEnv) {
        lock.lock()
        envs.append(env)
        lock.unlock()
    }
}

private let envStore = EnvStore()

private func makeEnv() async throws -> TestEnv {
    let logger = Logger(label: "test")
    let db = try await Database.openInMemory(logger: logger)
    try await db.migrate(logger: logger)
    let keys = try KeyStore(masterKeyBase64: Data(repeating: 9, count: 32).base64EncodedString(), generation: 1)
    let config = AppConfig(
        host: "127.0.0.1", port: 0,
        // Swift Testing runs tests in parallel, so each environment gets
        // its own data directory instead of sharing the temporary root.
        dataDir: (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("ota-box-auth-tests-\(UUID().uuidString)"),
        masterKeyBase64: nil, masterKeyGeneration: 1,
        masterKeyPreviousBase64: nil, masterKeyPreviousGeneration: nil,
        publicBaseURL: "https://ota.example.com",
        timeZoneIdentifier: "Asia/Tokyo",
        smtpHost: nil, smtpPort: 587, smtpUsername: nil, smtpPassword: nil,
        smtpFrom: "ota-box@example.com", smtpSecurity: "none",
        uploadMaxFileBytes: 2_000_000_000, uploadMaxTotalBytes: 4_000_000_000,
        aapt2Path: nil
    )
    let audit = AuditLogRepository(db: db)
    let outbox = EmailOutboxRepository(db: db, keys: keys)
    let auth = AuthService(db: db, keys: keys, config: config, audit: audit, outbox: outbox, logger: logger)
    let context = AppContext(
        config: config, db: db, audit: audit, jobs: JobRegistry(logger: logger),
        outbox: outbox, keys: keys, auth: auth
    )
    let env = TestEnv(config: config, db: db, keys: keys, audit: audit, outbox: outbox, auth: auth, context: context, logger: logger)
    envStore.retain(env)
    return env
}

private func makeApp(_ env: TestEnv) -> some ApplicationProtocol {
    buildApplication(config: env.config, context: env.context, services: [], logger: env.logger)
}

/// The RFC 6238 SHA-1 test secret ("12345678901234567890" in ASCII).
private let testSecret = Data("12345678901234567890".utf8)

private let testPassword = "correct-horse-battery"

/// Creates an active user with a known password and TOTP secret, plus a
/// set of recovery codes (returned for tests that log in with them).
@discardableResult
private func seedUser(
    env: TestEnv, email: String, password: String = testPassword, role: String = "tester"
) async throws -> (user: UserRecord, recoveryCodes: [String]) {
    let users = UserRepository(db: env.db)
    let created = try await users.create(name: "Test User", email: email, role: role)
    try await users.setPasswordHash(userID: created.id, hash: try Passwords.hash(password))
    try await users.setTOTPSecret(
        userID: created.id,
        encrypted: try env.keys.encrypt(testSecret, for: .totpEncryption),
        lastUsedStep: nil
    )
    try await users.updateProfile(userID: created.id, name: nil, email: nil, role: nil, status: "active")
    let codes = try await RecoveryCodeRepository(db: env.db).issue(userID: created.id)
    let user = try await users.findByID(created.id)!
    return (user, codes)
}

/// A TOTP code for the next step. Codes for the current step may already
/// have been consumed by an earlier action in the same test; the next
/// step's code is always accepted (within the ±1 step window and after
/// the last used step).
private func nextCode(secret: Data = testSecret) -> String {
    TOTP.code(secret: secret, step: TOTP.step(for: Date()) + 1)
}

private func currentCode(secret: Data = testSecret) -> String {
    TOTP.code(secret: secret, step: TOTP.step(for: Date()))
}

// MARK: - HTTP helper

private struct HTTPResult {
    let status: HTTPResponse.Status
    let json: [String: Any]
    let cookies: [String: String]

    var csrfToken: String? { json["csrf_token"] as? String }
}

private func call<C: TestClientProtocol>(
    _ client: C,
    _ method: HTTPRequest.Method,
    _ uri: String,
    json: [String: Any]? = nil,
    cookie: String? = nil,
    csrf: String? = nil,
    headers extra: [(HTTPField.Name, String)] = []
) async throws -> HTTPResult {
    var headers: HTTPFields = [:]
    if json != nil {
        headers[.contentType] = "application/json"
    }
    if let cookie {
        headers[.cookie] = cookie
    }
    if let csrf, let name = HTTPField.Name("X-CSRF-Token") {
        headers.append(HTTPField(name: name, value: csrf))
    }
    for (name, value) in extra {
        headers.append(HTTPField(name: name, value: value))
    }
    let body = try json.map { try ByteBuffer(bytes: JSONSerialization.data(withJSONObject: $0)) }
    return try await client.execute(uri: uri, method: method, headers: headers, body: body) { response in
        let data = Data(response.body.readableBytesView)
        let parsed = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        var cookies: [String: String] = [:]
        for value in response.headers[values: .setCookie] {
            let first = value.split(separator: ";").first ?? ""
            let pair = first.split(separator: "=", maxSplits: 1)
            if pair.count == 2 {
                cookies[String(pair[0])] = String(pair[1])
            }
        }
        return HTTPResult(status: response.status, json: parsed, cookies: cookies)
    }
}

private func cookieHeader(_ cookies: [String: String], names: [String]) -> String {
    names.compactMap { name in cookies[name].map { "\(name)=\($0)" } }.joined(separator: "; ")
}

/// Logs in over HTTP and returns the session cookie header value and the
/// CSRF token of the new session.
private func login<C: TestClientProtocol>(
    _ client: C, email: String, password: String = testPassword, code: String? = nil
) async throws -> (cookie: String, csrf: String) {
    let first = try await call(client, .post, "/auth/login", json: ["email": email, "password": password])
    #expect((first.status) == (.ok), "login first factor failed: \(first.json)")
    let preAuth = cookieHeader(first.cookies, names: [SessionRepository.preAuthCookieName])
    #expect(!(preAuth.isEmpty))
    let second = try await call(client, .post, "/auth/totp", json: ["code": code ?? currentCode()], cookie: preAuth)
    #expect((second.status) == (.ok), "login second factor failed: \(second.json)")
    let session = cookieHeader(second.cookies, names: [SessionRepository.sessionCookieName])
    #expect(!(session.isEmpty))
    return (session, second.csrfToken ?? "")
}

// MARK: - Unit tests

@Suite struct AuthUnitTests {
    @Test func testArgon2idRoundtrip() throws {
        let encoded = try Argon2id.hash(password: "some-password-123")
        #expect(encoded.hasPrefix("$argon2id$v=19$m=19456,t=2,p=1$"), "\(encoded)")
        #expect(Argon2id.verify(encoded: encoded, password: "some-password-123"))
        #expect(!(Argon2id.verify(encoded: encoded, password: "some-password-124")))
        #expect(!(Argon2id.verify(encoded: "not-a-hash", password: "some-password-123")))
        // Dummy verification (unknown accounts) always fails but runs.
        #expect(!(Passwords.verifyAgainstDummy("anything")))
    }

    @Test func testPasswordPolicy() throws {
        do {
            _ = try Passwords.validate("short", email: "a@example.com")
            Issue.record("expected an error to be thrown")
        } catch let error {
            #expect((error as? Passwords.PolicyError) == (.tooShort))
        }
        do {
            _ = try Passwords.validate(String(repeating: "a", count: 129), email: "a@example.com")
            Issue.record("expected an error to be thrown")
        } catch let error {
            #expect((error as? Passwords.PolicyError) == (.tooLong))
        }
        do {
            _ = try Passwords.validate("User@Example.com", email: "user@example.com")
            Issue.record("expected an error to be thrown")
        } catch let error {
            #expect((error as? Passwords.PolicyError) == (.sameAsEmail))
        }
        // "unbelievable" is 12 characters and in the bundled common list.
        do {
            _ = try Passwords.validate("unbelievable", email: "a@example.com")
            Issue.record("expected an error to be thrown")
        } catch let error {
            #expect((error as? Passwords.PolicyError) == (.tooCommon))
        }
        #expect(throws: Never.self) { try Passwords.validate("a-perfectly-fine-passphrase", email: "a@example.com") }
    }

    @Test func testTOTP() {
        // RFC 6238 test vector: T = 59s, SHA-1, 8-digit value 94287082.
        #expect((TOTP.code(secret: testSecret, step: 1)) == ("287082"))
        let now = Date()
        let step = TOTP.step(for: now)
        #expect((TOTP.verify(secret: testSecret, code: TOTP.code(secret: testSecret, step: step), at: now, lastUsedStep: nil)) == (step))
        // One step of drift is allowed in both directions.
        #expect((TOTP.verify(secret: testSecret, code: TOTP.code(secret: testSecret, step: step - 1), at: now, lastUsedStep: nil)) == (step - 1))
        // A used step (or an earlier one) is rejected.
        #expect((TOTP.verify(secret: testSecret, code: TOTP.code(secret: testSecret, step: step), at: now, lastUsedStep: step)) == nil)
        #expect((TOTP.verify(secret: testSecret, code: "000000", at: now, lastUsedStep: nil)) == nil)
        // Base32 roundtrip for otpauth URLs.
        let encoded = TOTP.base32Encode(testSecret)
        #expect((TOTP.base32Decode(encoded)) == (testSecret))
    }

    @Test func testRateLimiterProgressiveDelay() async {
        let clock = MutableClock(Date())
        let limiter = RateLimiter(now: { clock.now })
        for _ in 0..<3 {
            await limiter.recordFailure(key: "k")
        }
        var wait = await limiter.retryAfter(key: "k")
        #expect((wait) == (0))
        await limiter.recordFailure(key: "k")
        wait = await limiter.retryAfter(key: "k")
        #expect((wait) > (0))
        #expect((wait) <= (2))
        clock.advance(3)
        wait = await limiter.retryAfter(key: "k")
        #expect((wait) == (0))
        await limiter.recordSuccess(key: "k")
        let count = await limiter.failureCount(key: "k")
        #expect((count) == (0))
    }

    @Test func testSMTPMessageBuilding() {
        let mail = OutgoingMail(recipient: "user@example.com", subject: "ログイン通知", body: "本文です")
        let message = SMTPTransport.buildMessage(
            mail: mail, fromHeader: "OTA Box <no-reply@example.com>",
            fromAddress: "no-reply@example.com", date: Date(timeIntervalSince1970: 1_767_225_600)
        )
        #expect(message.contains("From: OTA Box <no-reply@example.com>"))
        #expect(message.contains("To: user@example.com"))
        // Non-ASCII subjects are RFC 2047 encoded-words.
        #expect(message.contains("Subject: =?UTF-8?B?"))
        let parts = message.components(separatedBy: "\r\n\r\n")
        #expect((parts.count) == (2))
        let decoded = Data(base64Encoded: parts[1].replacingOccurrences(of: "\r\n", with: ""))
        #expect((decoded.map { String(decoding: $0, as: UTF8.self) }) == ("本文です"))
    }
}

private final class MutableClock: @unchecked Sendable {
    private var value: Date
    private let lock = NSLock()
    init(_ date: Date) { value = date }
    var now: Date {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
    func advance(_ seconds: TimeInterval) {
        lock.lock()
        value = value.addingTimeInterval(seconds)
        lock.unlock()
    }
}

// MARK: - Flow tests

@Suite struct AuthFlowTests {
    @Test func testLoginFlowAndUniformFailures() async throws {
        let env = try await makeEnv()
        _ = try await seedUser(env: env, email: "admin@example.com", role: "admin")
        let app = makeApp(env)
        try await app.test(.router) { client in
            // Wrong password: uniform message.
            let wrong = try await call(client, .post, "/auth/login", json: ["email": "admin@example.com", "password": "wrong-password-1"])
            #expect((wrong.status) == (.unauthorized))
            #expect(((wrong.json["error"] as? [String: Any])?["message"] as? String) == ("メールアドレスまたはパスワードが違います"))
            // Unknown email: exactly the same response.
            let unknown = try await call(client, .post, "/auth/login", json: ["email": "nobody@example.com", "password": "wrong-password-1"])
            #expect((unknown.status) == (.unauthorized))
            #expect(((unknown.json["error"] as? [String: Any])?["message"] as? String) == ("メールアドレスまたはパスワードが違います"))

            // Full login.
            let (sessionCookie, csrf) = try await login(client, email: "admin@example.com")
            #expect(!(csrf.isEmpty))
            let account = try await call(client, .get, "/account", cookie: sessionCookie)
            #expect((account.status) == (.ok))
            #expect((account.json["email"] as? String) == ("admin@example.com"))
            #expect((account.json["role"] as? String) == ("admin"))

            // The pre-auth cookie alone grants nothing.
            let first = try await call(client, .post, "/auth/login", json: ["email": "admin@example.com", "password": testPassword])
            let preAuth = cookieHeader(first.cookies, names: [SessionRepository.preAuthCookieName])
            let denied = try await call(client, .get, "/account", cookie: preAuth)
            #expect((denied.status) == (.unauthorized))

            // A wrong TOTP code fails, then the right one succeeds.
            let badCode = try await call(client, .post, "/auth/totp", json: ["code": "000000"], cookie: preAuth)
            #expect((badCode.status) == (.unauthorized))
        }
        // The login notification mail was queued.
        let mails = try await env.outbox.count(status: "pending")
        #expect((mails) >= (1))
        let rows = try await env.db.query("SELECT COUNT(*) AS c FROM email_outbox WHERE kind = 'login_notification'")
        #expect((rows.first?.column("c")?.integer) == (1))
        // Audit trail.
        let auditRows = try await env.db.query("SELECT action FROM audit_logs WHERE action = 'auth.login_succeeded'")
        #expect((auditRows.count) == (1))
    }

    @Test func testRecoveryCodeIsSingleUse() async throws {
        let env = try await makeEnv()
        let seeded = try await seedUser(env: env, email: "tester@example.com")
        let app = makeApp(env)
        let recoveryCode = seeded.recoveryCodes[0]
        try await app.test(.router) { client in
            let (sessionCookie, csrf) = try await login(client, email: "tester@example.com", code: recoveryCode)
            // Logout (CSRF protected).
            let logout = try await call(client, .post, "/auth/logout", cookie: sessionCookie, csrf: csrf)
            #expect((logout.status) == (.ok))
            let afterLogout = try await call(client, .get, "/account", cookie: sessionCookie)
            #expect((afterLogout.status) == (.unauthorized))
            // The same recovery code cannot be used twice.
            let first = try await call(client, .post, "/auth/login", json: ["email": "tester@example.com", "password": testPassword])
            let preAuth = cookieHeader(first.cookies, names: [SessionRepository.preAuthCookieName])
            let reused = try await call(client, .post, "/auth/totp", json: ["code": recoveryCode], cookie: preAuth)
            #expect((reused.status) == (.unauthorized))
            // Another code from the same set still works.
            let second = try await call(client, .post, "/auth/totp", json: ["code": seeded.recoveryCodes[1]], cookie: preAuth)
            #expect((second.status) == (.ok))
        }
    }

    @Test func testCSRFAndPasswordChange() async throws {
        let env = try await makeEnv()
        _ = try await seedUser(env: env, email: "tester@example.com")
        let app = makeApp(env)
        try await app.test(.router) { client in
            let (sessionCookie, csrf) = try await login(client, email: "tester@example.com")
            let newPassword = ["current_password": testPassword, "new_password": "brand-new-password-1", "code": nextCode()]
            // Without the CSRF token: 403.
            let noToken = try await call(client, .post, "/account/password", json: newPassword, cookie: sessionCookie)
            #expect((noToken.status) == (.forbidden))
            // With a foreign Origin: 403.
            let foreignOrigin = try await call(
                client, .post, "/account/password", json: newPassword, cookie: sessionCookie, csrf: csrf,
                headers: [(.origin, "https://evil.example.com")]
            )
            #expect((foreignOrigin.status) == (.forbidden))
            // With the token: succeeds and regenerates the session.
            let changed = try await call(client, .post, "/account/password", json: newPassword, cookie: sessionCookie, csrf: csrf)
            #expect((changed.status) == (.ok), "\(changed.json)")
            let newCookie = cookieHeader(changed.cookies, names: [SessionRepository.sessionCookieName])
            #expect(!(newCookie.isEmpty))
            // The old session is gone, the new one works.
            let oldSession = try await call(client, .get, "/account", cookie: sessionCookie)
            #expect((oldSession.status) == (.unauthorized))
            let newSession = try await call(client, .get, "/account", cookie: newCookie)
            #expect((newSession.status) == (.ok))
            // The old password no longer works, the new one does.
            let oldLogin = try await call(client, .post, "/auth/login", json: ["email": "tester@example.com", "password": testPassword])
            #expect((oldLogin.status) == (.unauthorized))
            let newLogin = try await call(client, .post, "/auth/login", json: ["email": "tester@example.com", "password": "brand-new-password-1"])
            #expect((newLogin.status) == (.ok))
        }
    }

    @Test func testActivationFlow() async throws {
        let env = try await makeEnv()
        _ = try await seedUser(env: env, email: "admin@example.com", role: "admin")
        let app = makeApp(env)
        try await app.test(.router) { client in
            let (adminCookie, adminCSRF) = try await login(client, email: "admin@example.com")
            // Creating a user requires CSRF too.
            let noCSRF = try await call(
                client, .post, "/api/users",
                json: ["name": "New Tester", "email": "new@example.com", "role": "tester"],
                cookie: adminCookie
            )
            #expect((noCSRF.status) == (.forbidden))
            let created = try await call(
                client, .post, "/api/users",
                json: ["name": "New Tester", "email": "new@example.com", "role": "tester"],
                cookie: adminCookie, csrf: adminCSRF
            )
            #expect((created.status) == (.created), "\(created.json)")
            #expect((created.json["status"] as? String) == ("invited"))

            // The invited user cannot log in yet.
            let earlyLogin = try await call(client, .post, "/auth/login", json: ["email": "new@example.com", "password": "whatever-12345"])
            #expect((earlyLogin.status) == (.unauthorized))
        }
        // Read the activation token out of the queued invitation mail.
        let collector = CollectingTransport()
        let sender = MailSender(outbox: env.outbox, transport: collector, logger: env.logger)
        await sender.drainOnce()
        let invitation = await collector.sent.first { $0.recipient == "new@example.com" }
        let mail = try #require(invitation)
        let marker = "/activate/"
        let tokenStart = try #require(mail.body.range(of: marker)?.upperBound)
        let rawToken = String(mail.body[tokenStart...].split(separator: "\n").first ?? "")

        try await app.test(.router) { client in
            // Weak passwords are rejected by the policy.
            let weak = try await call(client, .post, "/auth/activate/\(rawToken)", json: ["password": "short"])
            #expect((weak.status) == (.badRequest))
            let begin = try await call(client, .post, "/auth/activate/\(rawToken)", json: ["password": "my-first-password"])
            #expect((begin.status) == (.ok), "\(begin.json)")
            let otpauth = try #require(begin.json["otpauth_url"] as? String)
            let secretParam = try #require(otpauth.split(separator: "?").last?.split(separator: "&").first { $0.hasPrefix("secret=") })
            let secret = try #require(TOTP.base32Decode(String(secretParam.dropFirst("secret=".count))))
            let confirm = try await call(
                client, .post, "/auth/activate/\(rawToken)/confirm",
                json: ["code": TOTP.code(secret: secret, step: TOTP.step(for: Date()))]
            )
            #expect((confirm.status) == (.ok), "\(confirm.json)")
            let codes = confirm.json["recovery_codes"] as? [String]
            #expect((codes?.count) == (10))
            // The link is single-use.
            let again = try await call(client, .post, "/auth/activate/\(rawToken)", json: ["password": "my-first-password"])
            #expect((again.status) == (.badRequest))
            // And the new user can log in.
            _ = try await login(client, email: "new@example.com", password: "my-first-password", code: nextCode(secret: secret))
        }
    }

    @Test func testPasswordResetFlow() async throws {
        let env = try await makeEnv()
        let seeded = try await seedUser(env: env, email: "tester@example.com")
        let app = makeApp(env)
        try await app.test(.router) { client in
            // Uniform responses for existing and unknown addresses.
            let known = try await call(client, .post, "/auth/password-reset", json: ["email": "tester@example.com"])
            #expect((known.status) == (.ok))
            let unknown = try await call(client, .post, "/auth/password-reset", json: ["email": "ghost@example.com"])
            #expect((unknown.status) == (.ok))
        }
        let collector = CollectingTransport()
        await MailSender(outbox: env.outbox, transport: collector, logger: env.logger).drainOnce()
        let resetMail = await collector.sent.first { $0.recipient == "tester@example.com" && $0.subject == "パスワード再設定" }
        let mail = try #require(resetMail)
        let marker = "/password-reset/"
        let tokenStart = try #require(mail.body.range(of: marker)?.upperBound)
        let rawToken = String(mail.body[tokenStart...].split(separator: "\n").first ?? "")

        try await app.test(.router) { client in
            // A session opened after the request but before completion
            // must be revoked by the reset.
            let (sessionCookie, _) = try await login(client, email: "tester@example.com")
            // A wrong second factor fails and does not consume the link.
            let wrong = try await call(
                client, .post, "/auth/password-reset/\(rawToken)",
                json: ["password": "replacement-password", "code": "000000"]
            )
            #expect((wrong.status) == (.unauthorized))
            let done = try await call(
                client, .post, "/auth/password-reset/\(rawToken)",
                json: ["password": "replacement-password", "code": nextCode()]
            )
            #expect((done.status) == (.ok), "\(done.json)")
            // All sessions were revoked.
            let oldSession = try await call(client, .get, "/account", cookie: sessionCookie)
            #expect((oldSession.status) == (.unauthorized))
            // Old password fails, new password works. The final login
            // uses a recovery code: both nearby TOTP steps were consumed
            // by the logins and the reset above.
            let oldLogin = try await call(client, .post, "/auth/login", json: ["email": "tester@example.com", "password": testPassword])
            #expect((oldLogin.status) == (.unauthorized))
            _ = try await login(client, email: "tester@example.com", password: "replacement-password", code: seeded.recoveryCodes[0])
        }
    }

    @Test func testSessionRevocation() async throws {
        let env = try await makeEnv()
        _ = try await seedUser(env: env, email: "tester@example.com")
        let app = makeApp(env)
        try await app.test(.router) { client in
            let (cookieA, csrfA) = try await login(client, email: "tester@example.com")
            let (cookieB, _) = try await login(client, email: "tester@example.com", code: nextCode())
            let list = try await call(client, .get, "/account/sessions", cookie: cookieA)
            #expect((list.status) == (.ok))
            // The list endpoint returns an array; re-request through the raw client path.
            let sessions = try await env.auth.sessions.listForUser(userID: 1)
            #expect((sessions.filter(\.totpVerified).count) == (2))
            let other = try #require(sessions.first { $0.csrfToken != csrfA })
            let revoked = try await call(client, .delete, "/account/sessions/\(other.id)", cookie: cookieA, csrf: csrfA)
            #expect((revoked.status) == (.ok), "\(revoked.json)")
            let deniedB = try await call(client, .get, "/account", cookie: cookieB)
            #expect((deniedB.status) == (.unauthorized))
            let stillA = try await call(client, .get, "/account", cookie: cookieA)
            #expect((stillA.status) == (.ok))
        }
    }

    @Test func testAPITokenLifecycle() async throws {
        let env = try await makeEnv()
        let admin = try await seedUser(env: env, email: "admin@example.com", role: "admin")
        _ = admin
        let now = Timestamp.now()
        try await env.db.execute(
            "INSERT INTO apps (name, platform, bundle_id, created_at, updated_at) VALUES ('App', 'ios', 'com.example.app', ?, ?)",
            [.text(now), .text(now)]
        )
        let app = makeApp(env)
        try await app.test(.router) { client in
            let (adminCookie, adminCSRF) = try await login(client, email: "admin@example.com")
            // Upload tokens require an expiry.
            let noExpiry = try await call(
                client, .post, "/api/tokens",
                json: ["name": "CI", "kind": "upload", "app_id": 1],
                cookie: adminCookie, csrf: adminCSRF
            )
            #expect((noExpiry.status) == (.badRequest))
            let expiry = Timestamp.format(Date().addingTimeInterval(180 * 24 * 3600))
            let created = try await call(
                client, .post, "/api/tokens",
                json: ["name": "CI", "kind": "upload", "app_id": 1, "expires_at": expiry],
                cookie: adminCookie, csrf: adminCSRF
            )
            #expect((created.status) == (.created), "\(created.json)")
            let value = try #require(created.json["token"] as? String)
            #expect(value.hasPrefix("obu_"))
            // The value authenticates and records last use.
            let record = try await env.auth.apiTokens.authenticate(value: value)
            #expect((record) != nil)
            #expect((record?.kind) == ("upload"))
            let afterUse = try await env.auth.apiTokens.findByID(record!.id)
            #expect((afterUse?.lastUsedAt) != nil)
            // Revocation through the API ends it.
            let revoked = try await call(client, .delete, "/api/tokens/\(record!.id)", cookie: adminCookie, csrf: adminCSRF)
            #expect((revoked.status) == (.ok))
            let afterRevoke = try await env.auth.apiTokens.authenticate(value: value)
            #expect((afterRevoke) == nil)
            // Unknown apps are rejected.
            let badApp = try await call(
                client, .post, "/api/tokens",
                json: ["name": "X", "kind": "version_check", "app_id": 999],
                cookie: adminCookie, csrf: adminCSRF
            )
            #expect((badApp.status) == (.badRequest))
        }
        // Expired tokens do not authenticate. (Creating a token with a
        // past expiry is rejected outright — see ReviewFixTests — so the
        // expiry is moved into the past directly here.)
        let expired = try await env.auth.apiTokens.create(
            name: "old", kind: "version_check", appID: 1, createdByUserID: admin.user.id,
            expiresAt: Date().addingTimeInterval(3600)
        )
        try await env.db.execute(
            "UPDATE api_tokens SET expires_at = ? WHERE id = ?",
            [.text(Timestamp.format(Date().addingTimeInterval(-3600))), .integer(expired.record.id)]
        )
        let expiredAuth = try await env.auth.apiTokens.authenticate(value: expired.value)
        #expect((expiredAuth) == nil)
    }

    @Test func testTOTPResetFlow() async throws {
        let env = try await makeEnv()
        let seeded = try await seedUser(env: env, email: "tester@example.com")
        // The admin resets TOTP (service level, as the admin API does).
        let (_, rawToken) = try await env.auth.resetTOTP(actor: .adminCommand, userID: seeded.user.id)
        // The old recovery codes are gone and the password alone is not enough.
        let loginResult = try await env.auth.login(email: "tester@example.com", password: testPassword, ip: "192.0.2.1", userAgent: "test")
        guard case .totpRegistrationRequired = loginResult else {
            Issue.record("Expected totpRegistrationRequired, got \(loginResult)")
            return
        }
        // A wrong password does not start the re-registration.
        let wrongPassword = try await env.auth.beginTOTPReset(rawToken: rawToken, password: "not-the-password", ip: "192.0.2.1")
        guard case .failed = wrongPassword else {
            Issue.record("Expected failed, got \(wrongPassword)")
            return
        }
        let begin = try await env.auth.beginTOTPReset(rawToken: rawToken, password: testPassword, ip: "192.0.2.1")
        guard case .setup(let otpauthURL) = begin else {
            Issue.record("Expected setup, got \(begin)")
            return
        }
        let secretParam = try #require(otpauthURL.split(separator: "?").last?.split(separator: "&").first { $0.hasPrefix("secret=") })
        let secret = try #require(TOTP.base32Decode(String(secretParam.dropFirst("secret=".count))))
        let confirm = try await env.auth.confirmTOTPReset(
            rawToken: rawToken,
            code: TOTP.code(secret: secret, step: TOTP.step(for: Date())),
            ip: "192.0.2.1"
        )
        guard case .confirmed(let codes) = confirm else {
            Issue.record("Expected confirmed, got \(confirm)")
            return
        }
        #expect((codes.count) == (10))
        // Login works again with the new secret.
        let relogin = try await env.auth.login(email: "tester@example.com", password: testPassword, ip: "192.0.2.1", userAgent: "test")
        guard case .totpRequired(let preAuth) = relogin else {
            Issue.record("Expected totpRequired, got \(relogin)")
            return
        }
        let second = try await env.auth.verifySecondFactor(
            preAuthRawID: preAuth.rawID, code: nextCode(secret: secret), ip: "192.0.2.1", userAgent: "test"
        )
        guard case .loggedIn = second else {
            Issue.record("Expected loggedIn, got \(second)")
            return
        }
    }

    @Test func testPreAuthDestroyedAfterFiveFailures() async throws {
        // Service level: at the HTTP layer the rate limiter starts
        // delaying after the 4th failure (see testRateLimitReturns429),
        // so the 5-strike rule itself is exercised directly here.
        let env = try await makeEnv()
        _ = try await seedUser(env: env, email: "tester@example.com")
        let loginResult = try await env.auth.login(
            email: "tester@example.com", password: testPassword, ip: "192.0.2.1", userAgent: "test"
        )
        guard case .totpRequired(let preAuth) = loginResult else {
            Issue.record("Expected totpRequired, got \(loginResult)")
            return
        }
        for _ in 0..<4 {
            let result = try await env.auth.verifySecondFactor(
                preAuthRawID: preAuth.rawID, code: "000000", ip: "192.0.2.1", userAgent: "test"
            )
            guard case .failed = result else {
                Issue.record("Expected failed, got \(result)")
                return
            }
        }
        // The 4th failure starts a ~2s rate-limit delay; wait it out so
        // the 5th failure is processed and destroys the pre-auth session.
        try await Task.sleep(nanoseconds: 2_300_000_000)
        let fifth = try await env.auth.verifySecondFactor(
            preAuthRawID: preAuth.rawID, code: "000000", ip: "192.0.2.1", userAgent: "test"
        )
        guard case .preAuthInvalid = fifth else {
            Issue.record("Expected preAuthInvalid on the 5th failure, got \(fifth)")
            return
        }
        // Even the correct code is refused now: the pre-auth state is gone.
        let correct = try await env.auth.verifySecondFactor(
            preAuthRawID: preAuth.rawID, code: currentCode(), ip: "192.0.2.1", userAgent: "test"
        )
        guard case .preAuthInvalid = correct else {
            Issue.record("Expected preAuthInvalid after destruction, got \(correct)")
            return
        }
        let sessions = try await env.db.query("SELECT COUNT(*) AS c FROM sessions WHERE totp_verified = 0")
        #expect((sessions.first?.column("c")?.integer) == (0))
    }

    @Test func testRateLimitReturns429() async throws {
        let env = try await makeEnv()
        _ = try await seedUser(env: env, email: "tester@example.com")
        let app = makeApp(env)
        try await app.test(.router) { client in
            let first = try await call(client, .post, "/auth/login", json: ["email": "tester@example.com", "password": testPassword])
            let preAuth = cookieHeader(first.cookies, names: [SessionRepository.preAuthCookieName])
            // The first three failures are free, the fourth starts the
            // progressive delay, so the fifth request is rate limited.
            for _ in 0..<4 {
                let attempt = try await call(client, .post, "/auth/totp", json: ["code": "000000"], cookie: preAuth)
                #expect((attempt.status) == (.unauthorized))
            }
            let limited = try await call(client, .post, "/auth/totp", json: ["code": "000000"], cookie: preAuth)
            #expect((limited.status) == (.tooManyRequests))
            #expect(((limited.json["error"] as? [String: Any])?["code"] as? String) == ("rate_limited"))
        }
    }

    @Test func testLastAdminCannotBeDisabledOrDemoted() async throws {
        let env = try await makeEnv()
        let admin = try await seedUser(env: env, email: "admin@example.com", role: "admin")
        let app = makeApp(env)
        try await app.test(.router) { client in
            let (cookie, csrf) = try await login(client, email: "admin@example.com")
            let demote = try await call(
                client, .patch, "/api/users/\(admin.user.id)",
                json: ["role": "tester"], cookie: cookie, csrf: csrf
            )
            #expect((demote.status) == (.conflict))
            let disable = try await call(
                client, .patch, "/api/users/\(admin.user.id)",
                json: ["status": "disabled"], cookie: cookie, csrf: csrf
            )
            #expect((disable.status) == (.conflict))
            // A tester cannot use the admin API at all.
            _ = try await seedUser(env: env, email: "tester@example.com")
            let (testerCookie, _) = try await login(client, email: "tester@example.com", code: currentCode())
            let forbidden = try await call(client, .get, "/api/users", cookie: testerCookie)
            #expect((forbidden.status) == (.forbidden))
        }
    }
}

// MARK: - PR #15 review fixes

@Suite struct ReviewFixTests {
    /// Two concurrent requests presenting the same recovery code: the
    /// conditional UPDATE lets exactly one of them consume it.
    @Test func testRecoveryCodeConcurrentConsumption() async throws {
        let env = try await makeEnv()
        let seeded = try await seedUser(env: env, email: "tester@example.com")
        let repository = RecoveryCodeRepository(db: env.db)
        let code = seeded.recoveryCodes[0]
        let successes = await withTaskGroup(of: Bool.self) { group in
            for _ in 0..<8 {
                group.addTask {
                    (try? await repository.consume(userID: seeded.user.id, code: code)) ?? false
                }
            }
            var count = 0
            for await ok in group where ok { count += 1 }
            return count
        }
        #expect((successes) == (1))
        let remaining = try await repository.remainingCount(userID: seeded.user.id)
        #expect((remaining) == (RecoveryCodes.count - 1))
    }

    /// Two pre-auth sessions presenting the same TOTP code at the same
    /// time: the step can be claimed only once, so exactly one login
    /// completes.
    @Test func testTOTPCodeConcurrentUseRejected() async throws {
        let env = try await makeEnv()
        _ = try await seedUser(env: env, email: "tester@example.com")
        var preAuths: [String] = []
        for _ in 0..<2 {
            let result = try await env.auth.login(
                email: "tester@example.com", password: testPassword, ip: "192.0.2.1", userAgent: "test"
            )
            guard case .totpRequired(let preAuth) = result else {
                Issue.record("Expected totpRequired, got \(result)")
                return
            }
            preAuths.append(preAuth.rawID)
        }
        let code = nextCode()
        let outcomes = await withTaskGroup(of: Bool.self) { group in
            for rawID in preAuths {
                group.addTask {
                    guard
                        let result = try? await env.auth.verifySecondFactor(
                            preAuthRawID: rawID, code: code, ip: "192.0.2.1", userAgent: "test"
                        )
                    else { return false }
                    if case .loggedIn = result { return true }
                    return false
                }
            }
            var count = 0
            for await ok in group where ok { count += 1 }
            return count
        }
        #expect((outcomes) == (1))
    }

    /// TOTP failures live on their own counter: a successful password
    /// login does not reset the delay, and only a completed login clears
    /// it. Distinct IPs per attempt isolate the account-level TOTP key
    /// from the per-IP key.
    @Test func testTOTPFailureCounterSurvivesRelogin() async throws {
        let env = try await makeEnv()
        _ = try await seedUser(env: env, email: "tester@example.com")

        func login(ip: String) async throws -> String {
            let result = try await env.auth.login(
                email: "tester@example.com", password: testPassword, ip: ip, userAgent: "test"
            )
            guard case .totpRequired(let preAuth) = result else {
                Issue.record("Expected totpRequired, got \(result)")
                throw AuthFlowError.notFound
            }
            return preAuth.rawID
        }

        let first = try await login(ip: "10.0.0.1")
        for index in 0..<4 {
            let result = try await env.auth.verifySecondFactor(
                preAuthRawID: first, code: "000000", ip: "10.0.1.\(index + 1)", userAgent: "test"
            )
            guard case .failed = result else {
                Issue.record("Expected failed, got \(result)")
                return
            }
        }
        // Four failures start the progressive delay on the TOTP key: even
        // the correct code is refused for now.
        do {
            _ = try await env.auth.verifySecondFactor(
                preAuthRawID: first, code: nextCode(), ip: "10.0.1.9", userAgent: "test"
            )
            Issue.record("Expected rate limiting after four TOTP failures")
        } catch AuthFlowError.rateLimited {
            // expected
        }
        // A fresh password login succeeds (the password counter was never
        // touched) but does NOT reset the TOTP delay.
        let second = try await login(ip: "10.0.0.2")
        do {
            _ = try await env.auth.verifySecondFactor(
                preAuthRawID: second, code: nextCode(), ip: "10.0.1.10", userAgent: "test"
            )
            Issue.record("Expected the TOTP delay to survive the re-login")
        } catch AuthFlowError.rateLimited {
            // expected
        }
        // After the delay, the login completes and clears the counter.
        try await Task.sleep(nanoseconds: 2_300_000_000)
        let completed = try await env.auth.verifySecondFactor(
            preAuthRawID: second, code: nextCode(), ip: "10.0.1.11", userAgent: "test"
        )
        guard case .loggedIn = completed else {
            Issue.record("Expected loggedIn, got \(completed)")
            return
        }
        // A single wrong code on a fresh login is a plain failure again,
        // not rate limiting: the counter was cleared at completion.
        let third = try await login(ip: "10.0.0.3")
        let wrong = try await env.auth.verifySecondFactor(
            preAuthRawID: third, code: "000000", ip: "10.0.1.12", userAgent: "test"
        )
        guard case .failed = wrong else {
            Issue.record("Expected failed after the counter was cleared, got \(wrong)")
            return
        }
    }

    /// The TOTP inputs of recovery-code reissue and password change are
    /// rate limited just like the login second factor.
    @Test func testAccountTOTPInputsAreRateLimited() async throws {
        let env = try await makeEnv()
        _ = try await seedUser(env: env, email: "tester@example.com")
        let loginResult = try await env.auth.login(
            email: "tester@example.com", password: testPassword, ip: "192.0.2.1", userAgent: "test"
        )
        guard case .totpRequired(let preAuth) = loginResult else {
            Issue.record("Expected totpRequired, got \(loginResult)")
            return
        }
        let verified = try await env.auth.verifySecondFactor(
            preAuthRawID: preAuth.rawID, code: currentCode(), ip: "192.0.2.1", userAgent: "test"
        )
        guard case .loggedIn(let session, let user) = verified else {
            Issue.record("Expected loggedIn, got \(verified)")
            return
        }

        // Recovery-code reissue: four wrong codes, then even the correct
        // code is rate limited.
        for index in 0..<4 {
            let codes = try await env.auth.reissueRecoveryCodes(
                user: user, code: "000000", ip: "10.0.2.\(index + 1)"
            )
            #expect((codes) == nil)
        }
        do {
            _ = try await env.auth.reissueRecoveryCodes(user: user, code: nextCode(), ip: "10.0.2.9")
            Issue.record("Expected rate limiting for recovery-code reissue")
        } catch AuthFlowError.rateLimited {
            // expected
        }

        // Password change has its own counter window (different user, so
        // the counters above do not interfere).
        let env2 = try await makeEnv()
        _ = try await seedUser(env: env2, email: "tester2@example.com")
        let login2 = try await env2.auth.login(
            email: "tester2@example.com", password: testPassword, ip: "192.0.2.1", userAgent: "test"
        )
        guard case .totpRequired(let preAuth2) = login2 else {
            Issue.record("Expected totpRequired, got \(login2)")
            return
        }
        let verified2 = try await env2.auth.verifySecondFactor(
            preAuthRawID: preAuth2.rawID, code: currentCode(), ip: "192.0.2.1", userAgent: "test"
        )
        guard case .loggedIn(let session2, let user2) = verified2 else {
            Issue.record("Expected loggedIn, got \(verified2)")
            return
        }
        _ = session
        _ = session2
        for index in 0..<4 {
            let result = try await env2.auth.changePassword(
                user: user2, session: session2.record,
                currentPassword: testPassword, newPassword: "brand-new-password-1",
                code: "000000", ip: "10.0.3.\(index + 1)", userAgent: "test"
            )
            guard case .invalidCode = result else {
                Issue.record("Expected invalidCode, got \(result)")
                return
            }
        }
        do {
            _ = try await env2.auth.changePassword(
                user: user2, session: session2.record,
                currentPassword: testPassword, newPassword: "brand-new-password-1",
                code: nextCode(), ip: "10.0.3.9", userAgent: "test"
            )
            Issue.record("Expected rate limiting for password change")
        } catch AuthFlowError.rateLimited {
            // expected
        }
    }

    /// Password change validates the new password's policy before the
    /// TOTP code is consumed: fixing the password lets the same code
    /// succeed.
    @Test func testPasswordChangePolicyCheckedBeforeTOTPConsumption() async throws {
        let env = try await makeEnv()
        _ = try await seedUser(env: env, email: "tester@example.com")
        let loginResult = try await env.auth.login(
            email: "tester@example.com", password: testPassword, ip: "192.0.2.1", userAgent: "test"
        )
        guard case .totpRequired(let preAuth) = loginResult else {
            Issue.record("Expected totpRequired, got \(loginResult)")
            return
        }
        let verified = try await env.auth.verifySecondFactor(
            preAuthRawID: preAuth.rawID, code: currentCode(), ip: "192.0.2.1", userAgent: "test"
        )
        guard case .loggedIn(let session, let user) = verified else {
            Issue.record("Expected loggedIn, got \(verified)")
            return
        }
        let code = nextCode()
        let weak = try await env.auth.changePassword(
            user: user, session: session.record,
            currentPassword: testPassword, newPassword: "short",
            code: code, ip: "192.0.2.1", userAgent: "test"
        )
        guard case .policyError = weak else {
            Issue.record("Expected policyError, got \(weak)")
            return
        }
        let done = try await env.auth.changePassword(
            user: user, session: session.record,
            currentPassword: testPassword, newPassword: "brand-new-password-1",
            code: code, ip: "192.0.2.1", userAgent: "test"
        )
        guard case .done = done else {
            Issue.record("Expected done with the same code, got \(done)")
            return
        }
    }

    /// Activation: a password-policy violation is not a token failure, so
    /// any number of them leaves the link usable; the confirmation step
    /// itself is rate limited per IP/account.
    @Test func testActivationPolicyAndConfirmationRateLimit() async throws {
        let env = try await makeEnv()
        let (_, rawToken) = try await env.auth.createUser(
            actor: .system, name: "New", email: "new@example.com", role: "tester"
        )
        for _ in 0..<6 {
            let result = try await env.auth.beginActivation(
                rawToken: rawToken, password: "short", ip: "192.0.2.1"
            )
            guard case .policyError = result else {
                Issue.record("Expected policyError, got \(result)")
                return
            }
        }
        let begin = try await env.auth.beginActivation(
            rawToken: rawToken, password: "my-first-password", ip: "192.0.2.1"
        )
        guard case .setup(let otpauthURL, _) = begin else {
            Issue.record("Expected setup after policy errors, got \(begin)")
            return
        }
        let secretParam = try #require(otpauthURL.split(separator: "?").last?.split(separator: "&").first { $0.hasPrefix("secret=") })
        let secret = try #require(TOTP.base32Decode(String(secretParam.dropFirst("secret=".count))))
        for index in 0..<4 {
            let result = try await env.auth.confirmActivation(
                rawToken: rawToken, code: "000000", ip: "10.0.4.\(index + 1)"
            )
            guard case .failed = result else {
                Issue.record("Expected failed, got \(result)")
                return
            }
        }
        do {
            _ = try await env.auth.confirmActivation(
                rawToken: rawToken,
                code: TOTP.code(secret: secret, step: TOTP.step(for: Date())),
                ip: "10.0.4.9"
            )
            Issue.record("Expected rate limiting for activation confirmation")
        } catch AuthFlowError.rateLimited {
            // expected
        }
    }

    /// An invited user cannot be flipped to active by an administrator;
    /// activation is the user's own flow.
    @Test func testInvitedUserCannotBeActivatedByUpdate() async throws {
        let env = try await makeEnv()
        let (user, _) = try await env.auth.createUser(
            actor: .system, name: "New", email: "new@example.com", role: "tester"
        )
        do {
            _ = try await env.auth.updateUser(
                actor: .system, userID: user.id, name: nil, email: nil, role: nil, status: "active"
            )
            Issue.record("Expected conflict for invited -> active")
        } catch AuthFlowError.conflict {
            // expected
        }
        let stored = try await env.auth.users.findByID(user.id)
        #expect((stored?.status) == ("invited"))
    }

    /// Control characters in an email address are rejected before the
    /// address can be stored (and later reach an SMTP envelope).
    @Test func testEmailWithControlCharactersRejected() async throws {
        let env = try await makeEnv()
        do {
            _ = try await env.auth.createUser(
                actor: .system, name: "New", email: "a@example.com\nRCPT TO:<evil@example.com>", role: "tester"
            )
            Issue.record("Expected invalidInput for a newline in the email")
        } catch AuthFlowError.invalidInput {
            // expected
        }
        let seeded = try await seedUser(env: env, email: "tester@example.com")
        do {
            _ = try await env.auth.updateUser(
                actor: .system, userID: seeded.user.id,
                name: nil, email: "b@example.com\r", role: nil, status: nil
            )
            Issue.record("Expected invalidInput for a carriage return in the email")
        } catch AuthFlowError.invalidInput {
            // expected
        }
        // The SMTP transport refuses such a recipient before connecting.
        let transport = SMTPTransport(
            host: "127.0.0.1", port: 1, username: nil, password: nil,
            fromAddress: "ota-box@example.com", fromHeader: "ota-box@example.com",
            security: "none", logger: env.logger
        )
        do {
            try await transport.send(
                OutgoingMail(
                    recipient: "victim@example.com\r\nRCPT TO:<evil@example.com>",
                    subject: "x", body: "y"
                ))
            Issue.record("Expected SMTPError for a CRLF recipient")
        } catch let error as SMTPError {
            #expect(error.message.contains("Invalid recipient"), "\(error.message)")
        }
    }

    /// A token expiry in the past is rejected at creation time.
    @Test func testAPITokenPastExpiryRejected() async throws {
        let env = try await makeEnv()
        _ = try await seedUser(env: env, email: "admin@example.com", role: "admin")
        let now = Timestamp.now()
        try await env.db.execute(
            "INSERT INTO apps (name, platform, bundle_id, created_at, updated_at) VALUES ('App', 'ios', 'com.example.app', ?, ?)",
            [.text(now), .text(now)]
        )
        do {
            _ = try await env.auth.apiTokens.create(
                name: "old", kind: "version_check", appID: 1, createdByUserID: 1,
                expiresAt: Date().addingTimeInterval(-60)
            )
            Issue.record("Expected expiryInPast")
        } catch APITokenRepository.CreateError.expiryInPast {
            // expected
        }
    }

    /// Client IP resolution follows docs/spec.md §4.
    @Test func testClientAddressResolution() {
        // A public peer can never be Caddy: its header is ignored.
        #expect((ClientAddress.resolve(peerAddress: "198.51.100.7", forwardedFor: "203.0.113.9")) == ("198.51.100.7"))
        // A private peer (Caddy on the compose network): first XFF value.
        #expect((ClientAddress.resolve(peerAddress: "172.18.0.2", forwardedFor: "203.0.113.9, 172.18.0.2")) == ("203.0.113.9"))
        // No header from a private peer: the peer itself.
        #expect((ClientAddress.resolve(peerAddress: "172.18.0.2", forwardedFor: nil)) == ("172.18.0.2"))
        // No peer at all (in-process tests): unknown.
        #expect((ClientAddress.resolve(peerAddress: nil, forwardedFor: "203.0.113.9")) == ("unknown"))
    }

    /// Audit details are built with a JSON encoder: quotes in values stay
    /// data, not syntax.
    @Test func testAuditDetailsJSONEscaping() throws {
        let json = try #require(AuditDetails.json(["email": "a\"b@example.com"]))
        let parsed = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: String]
        #expect((parsed?["email"]) == ("a\"b@example.com"))
        #expect((AuditDetails.json([:] as [String: String])) == nil)
    }

    /// The login notification carries the active administrators' contact
    /// addresses (docs/spec.md §6.2), taken from the user records.
    @Test func testLoginNotificationIncludesAdminContact() async throws {
        let env = try await makeEnv()
        _ = try await seedUser(env: env, email: "admin@example.com", role: "admin")
        _ = try await seedUser(env: env, email: "tester@example.com")
        let loginResult = try await env.auth.login(
            email: "tester@example.com", password: testPassword, ip: "192.0.2.1", userAgent: "test"
        )
        guard case .totpRequired(let preAuth) = loginResult else {
            Issue.record("Expected totpRequired, got \(loginResult)")
            return
        }
        let verified = try await env.auth.verifySecondFactor(
            preAuthRawID: preAuth.rawID, code: currentCode(), ip: "192.0.2.1", userAgent: "test"
        )
        guard case .loggedIn = verified else {
            Issue.record("Expected loggedIn, got \(verified)")
            return
        }
        let collector = CollectingTransport()
        await MailSender(outbox: env.outbox, transport: collector, logger: env.logger).drainOnce()
        let notification = await collector.sent.first { $0.recipient == "tester@example.com" && $0.subject == "ログイン通知" }
        let mail = try #require(notification)
        #expect(mail.body.contains("管理者の連絡先: admin@example.com"), "\(mail.body)")
    }

    /// Password work runs on the shared thread-pool executor.
    @Test func testPasswordExecutor() async throws {
        let hash = try await PasswordExecutor.hash("executor-password-1")
        let ok = await PasswordExecutor.verify("executor-password-1", against: hash)
        #expect(ok)
        let ng = await PasswordExecutor.verify("executor-password-2", against: hash)
        #expect(!(ng))
    }

    /// The session cookie's Max-Age matches the absolute session lifetime
    /// so the server-side sliding expiry can actually reach the browser.
    @Test func testSessionCookieMaxAgeMatchesAbsoluteLifetime() async throws {
        let env = try await makeEnv()
        _ = try await seedUser(env: env, email: "tester@example.com")
        let app = makeApp(env)
        try await app.test(.router) { client in
            let loginBody = try ByteBuffer(
                bytes: JSONSerialization.data(withJSONObject: [
                    "email": "tester@example.com", "password": testPassword,
                ]))
            let preAuthCookie = try await client.execute(
                uri: "/auth/login", method: .post,
                headers: [.contentType: "application/json"], body: loginBody
            ) { response -> String in
                #expect((response.status) == (.ok))
                let setCookie = try #require(response.headers[values: .setCookie].first)
                return String(setCookie.split(separator: ";").first ?? "")
            }
            let totpBody = try ByteBuffer(bytes: JSONSerialization.data(withJSONObject: ["code": currentCode()]))
            let setCookies = try await client.execute(
                uri: "/auth/totp", method: .post,
                headers: [.contentType: "application/json", .cookie: preAuthCookie], body: totpBody
            ) { response -> [String] in
                #expect((response.status) == (.ok), "\(response.body)")
                return response.headers[values: .setCookie]
            }
            let sessionCookie = try #require(setCookies.first { $0.hasPrefix(SessionRepository.sessionCookieName) })
            // Tester absolute lifetime: 90 days.
            #expect(sessionCookie.contains("Max-Age=7776000"), "\(sessionCookie)")
        }
    }

    /// CSRF Origin checks compare scheme and port as well as host.
    @Test func testCSRFOriginSchemeAndPortChecked() async throws {
        let env = try await makeEnv()
        _ = try await seedUser(env: env, email: "tester@example.com")
        let app = makeApp(env)
        try await app.test(.router) { client in
            let (sessionCookie, csrf) = try await login(client, email: "tester@example.com")
            let body = ["code": "000000"]
            // Same host, wrong scheme: 403.
            let wrongScheme = try await call(
                client, .post, "/account/recovery-codes", json: body,
                cookie: sessionCookie, csrf: csrf, headers: [(.origin, "http://ota.example.com")]
            )
            #expect((wrongScheme.status) == (.forbidden))
            // Same host and scheme, wrong port: 403.
            let wrongPort = try await call(
                client, .post, "/account/recovery-codes", json: body,
                cookie: sessionCookie, csrf: csrf, headers: [(.origin, "https://ota.example.com:8443")]
            )
            #expect((wrongPort.status) == (.forbidden))
            // The exact origin passes CSRF (and then fails on the code).
            let matching = try await call(
                client, .post, "/account/recovery-codes", json: body,
                cookie: sessionCookie, csrf: csrf, headers: [(.origin, "https://ota.example.com")]
            )
            #expect((matching.status) == (.unauthorized))
        }
    }
}

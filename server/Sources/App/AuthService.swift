import Foundation
import Logging

/// Errors with a direct HTTP meaning, thrown by the auth flows and mapped
/// to responses in the routes.
enum AuthFlowError: Error {
    case rateLimited(TimeInterval)
    case conflict(String)
    case notFound
    case mailUnavailable
    case invalidInput(String)
}

/// Validation for email addresses accepted from users and administrators.
///
/// An address is stored, used as the login ID and eventually placed in an
/// SMTP envelope and a `To:` header, so whitespace and control characters
/// (CR/LF in particular) are rejected outright rather than sanitized.
enum EmailValidation {
    static func isValid(_ email: String) -> Bool {
        guard email.count <= 254, email.contains("@") else { return false }
        return email.unicodeScalars.allSatisfy { !CharacterSet.controlCharacters.contains($0) }
            && !email.contains(where: \.isWhitespace)
    }
}

/// The authentication and user-management flows (docs/spec.md §6.1/§6.2,
/// docs/design/security.md). HTTP-independent: routes translate results
/// into responses, and the admin commands call the same methods.
///
/// Pending TOTP setups (activation and re-registration) hold their secret
/// in memory only, keyed by the one-time token hash: a setup that is never
/// confirmed simply disappears, and a restart just means the user opens
/// the link again. Nothing about an unconfirmed secret reaches the DB.
///
/// This is deliberately a plain class, not an actor: Argon2id password
/// work runs on `PasswordExecutor`'s thread pool, and making the whole
/// service an actor would serialize every authentication behind whichever
/// operation happened to be running. The repositories are structs over
/// the `Database` actor and the rate limiter is its own actor, so the only
/// mutable state of the service itself is the small lock-guarded box
/// below.
final class AuthService: Sendable {
    let db: Database
    let keys: KeyStore
    let config: AppConfig
    let audit: AuditLogRepository
    let outbox: EmailOutboxRepository?
    let logger: Logger

    let users: UserRepository
    let sessions: SessionRepository
    let oneTimeTokens: OneTimeTokenRepository
    let recoveryCodes: RecoveryCodeRepository
    let apiTokens: APITokenRepository
    let rateLimiter: RateLimiter

    private struct PendingTOTP: Sendable {
        let secret: Data
        let expiresAt: Date
    }

    private struct PreAuthFailure: Sendable {
        var count: Int
        let firstFailureAt: Date
    }

    private struct MutableState: Sendable {
        var pendingTOTPSecrets: [String: PendingTOTP] = [:]
        var preAuthFailures: [Int: PreAuthFailure] = [:]
        var lastLoginAlertAt: [Int: Date] = [:]
    }

    private final class StateBox: @unchecked Sendable {
        private let lock = NSLock()
        private var state = MutableState()

        func withLock<T>(_ body: (inout MutableState) -> T) -> T {
            lock.lock()
            defer { lock.unlock() }
            return body(&state)
        }
    }

    private let stateBox = StateBox()

    /// Drops expired in-memory state. Pending TOTP secrets carry the
    /// lifetime of the token that created them; pre-auth failure counters
    /// are useless once the pre-auth session itself (5 minutes) is long
    /// gone. Called on the setup/verification paths so the dictionaries
    /// stay bounded by live flows, not by history.
    private func purgeExpiredState(now: Date = Date()) {
        stateBox.withLock { state in
            state.pendingTOTPSecrets = state.pendingTOTPSecrets.filter { $0.value.expiresAt > now }
            state.preAuthFailures = state.preAuthFailures.filter {
                now.timeIntervalSince($0.value.firstFailureAt) < 15 * 60
            }
        }
    }

    private func pendingTOTPSecret(forKey key: String) -> Data? {
        purgeExpiredState()
        return stateBox.withLock { $0.pendingTOTPSecrets[key]?.secret }
    }

    private func setPendingTOTPSecret(_ secret: Data, forKey key: String, lifetime: TimeInterval) {
        purgeExpiredState()
        stateBox.withLock {
            $0.pendingTOTPSecrets[key] = PendingTOTP(secret: secret, expiresAt: Date().addingTimeInterval(lifetime))
        }
    }

    private func removePendingTOTPSecret(forKey key: String) {
        stateBox.withLock { $0.pendingTOTPSecrets[key] = nil }
    }

    /// Records a failed second-factor attempt against a pre-auth session
    /// and returns the running count for that session.
    private func recordPreAuthFailure(sessionID: Int) -> Int {
        purgeExpiredState()
        return stateBox.withLock { state in
            var failure = state.preAuthFailures[sessionID] ?? PreAuthFailure(count: 0, firstFailureAt: Date())
            failure.count += 1
            state.preAuthFailures[sessionID] = failure
            return failure.count
        }
    }

    private func clearPreAuthFailures(sessionID: Int) {
        stateBox.withLock { $0.preAuthFailures[sessionID] = nil }
    }

    init(
        db: Database,
        keys: KeyStore,
        config: AppConfig,
        audit: AuditLogRepository,
        outbox: EmailOutboxRepository?,
        logger: Logger,
        rateLimiter: RateLimiter = RateLimiter()
    ) {
        self.db = db
        self.keys = keys
        self.config = config
        self.audit = audit
        self.outbox = outbox
        self.logger = logger
        self.users = UserRepository(db: db)
        self.sessions = SessionRepository(db: db)
        self.oneTimeTokens = OneTimeTokenRepository(db: db)
        self.recoveryCodes = RecoveryCodeRepository(db: db)
        self.apiTokens = APITokenRepository(db: db)
        self.rateLimiter = rateLimiter
    }

    // MARK: - Rate limiting helpers

    private func ipKey(_ ip: String) -> String { "ip:\(ip)" }
    private func accountKey(_ email: String) -> String { "account:\(email.lowercased())" }

    /// Second-factor failures are counted under their own key, separate
    /// from first-factor (password) failures. A successful password check
    /// clears only the account key, so an attacker who knows the password
    /// cannot reset the TOTP delay by logging in again; the TOTP counter
    /// is cleared only when a login actually completes.
    private func totpKey(_ email: String) -> String { "totp:\(email.lowercased())" }

    private func checkRateLimit(ip: String, email: String?) async throws {
        var wait = await rateLimiter.retryAfter(key: ipKey(ip))
        if let email {
            wait = max(wait, await rateLimiter.retryAfter(key: accountKey(email)))
        }
        if wait > 0 { throw AuthFlowError.rateLimited(wait) }
    }

    private func recordFailure(ip: String, email: String?) async {
        await rateLimiter.recordFailure(key: ipKey(ip))
        if let email {
            await rateLimiter.recordFailure(key: accountKey(email))
        }
    }

    /// Rate-limit check for operations whose sensitive input is a TOTP or
    /// recovery code rather than the password (second-factor verification,
    /// recovery-code reissue, password change, setup confirmations).
    private func checkSecondFactorRateLimit(ip: String, email: String) async throws {
        let wait = max(
            await rateLimiter.retryAfter(key: ipKey(ip)),
            await rateLimiter.retryAfter(key: totpKey(email))
        )
        if wait > 0 { throw AuthFlowError.rateLimited(wait) }
    }

    private func recordSecondFactorFailure(ip: String, email: String) async {
        await rateLimiter.recordFailure(key: ipKey(ip))
        await rateLimiter.recordFailure(key: totpKey(email))
    }

    private func clearSecondFactorFailures(email: String) async {
        await rateLimiter.recordSuccess(key: totpKey(email))
    }

    // MARK: - Login (first factor)

    enum LoginResult: Sendable {
        /// Password accepted; a pre-auth session was created.
        case totpRequired(SessionRepository.CreatedSession)
        /// Password accepted but the user has no TOTP secret (only possible
        /// after a TOTP reset): re-registration via the emailed link first.
        case totpRegistrationRequired
        case failed
    }

    func login(email: String, password: String, ip: String, userAgent: String?) async throws -> LoginResult {
        try await checkRateLimit(ip: ip, email: email)
        let user = try await users.findByEmail(email)
        let passwordOK: Bool
        if let user, let hash = user.passwordHash {
            passwordOK = await PasswordExecutor.verify(password, against: hash)
        } else {
            // Spend the same Argon2id effort so the response does not
            // reveal whether the account exists.
            passwordOK = await PasswordExecutor.verifyAgainstDummy(password)
        }
        guard let user, user.isActive, passwordOK else {
            await recordFailure(ip: ip, email: email)
            try await audit.record(
                actor: user.map { AuditActor.user($0.id) } ?? .system,
                action: "auth.login_failed",
                ipAddress: ip,
                detailsJSON: user == nil ? AuditDetails.json(["email": email]) : nil
            )
            if let user { await alertOnRepeatedLoginFailures(user: user) }
            return .failed
        }
        await rateLimiter.recordSuccess(key: accountKey(email))
        guard user.totpSecretEncrypted != nil else {
            return .totpRegistrationRequired
        }
        let session = try await sessions.create(
            userID: user.id, role: user.role, totpVerified: false, ipAddress: ip, userAgent: userAgent
        )
        return .totpRequired(session)
    }

    /// Mails all active administrators when one account sees more than ten
    /// first-factor failures within an hour; at most once per hour per
    /// account (docs/design/security.md).
    private func alertOnRepeatedLoginFailures(user: UserRecord) async {
        guard let outbox else { return }
        let now = Date()
        let lastAlert = stateBox.withLock { $0.lastLoginAlertAt[user.id] }
        if let lastAlert, now.timeIntervalSince(lastAlert) < 3600 { return }
        do {
            let hourAgo = SessionRepository.format(now.addingTimeInterval(-3600))
            let rows = try await db.query(
                """
                SELECT COUNT(*) AS c FROM audit_logs
                WHERE action = 'auth.login_failed' AND actor_type = 'user' AND actor_id = ? AND created_at >= ?
                """,
                [.integer(user.id), .text(hourAgo)]
            )
            let count = Int(rows.first?.column("c")?.integer ?? 0)
            guard count > 10 else { return }
            stateBox.withLock { $0.lastLoginAlertAt[user.id] = now }
            let body = """
                アカウント \(user.email) へのログイン失敗が1時間に10回を超えました（現在 \(count) 回）。
                本人でない可能性があります。必要に応じてアカウントの確認をしてください。
                """
            for admin in try await users.activeAdmins() {
                try await outbox.enqueue(
                    recipient: admin.email, kind: "other",
                    subject: "ログイン失敗が続いています: \(user.email)", body: body
                )
            }
        } catch {
            logger.warning("Login failure alert failed for user \(user.id): \(error)")
        }
    }

    // MARK: - Login (second factor)

    enum TOTPVerification: Sendable {
        case loggedIn(SessionRepository.CreatedSession, UserRecord)
        case failed
        /// No usable pre-auth session (missing, expired, or destroyed
        /// after five failures): start over from the password.
        case preAuthInvalid
    }

    func verifySecondFactor(preAuthRawID: String, code: String, ip: String, userAgent: String?) async throws -> TOTPVerification {
        guard let peeked = try await sessions.peek(rawID: preAuthRawID), !peeked.totpVerified,
              let user = try await users.findByID(peeked.userID), user.isActive,
              let session = try await sessions.validate(rawID: preAuthRawID, role: user.role),
              !session.totpVerified
        else { return .preAuthInvalid }
        try await checkSecondFactorRateLimit(ip: ip, email: user.email)

        var usedRecoveryCode = false
        var verified = try await verifyTOTP(user: user, code: code)
        if !verified, try await recoveryCodes.consume(userID: user.id, code: code) {
            verified = true
            usedRecoveryCode = true
        }

        guard verified else {
            await recordSecondFactorFailure(ip: ip, email: user.email)
            try await audit.record(actor: .user(user.id), action: "auth.totp_failed", ipAddress: ip)
            let failures = recordPreAuthFailure(sessionID: session.id)
            if failures >= 5 {
                clearPreAuthFailures(sessionID: session.id)
                try await sessions.delete(id: session.id)
                return .preAuthInvalid
            }
            return .failed
        }

        // The login has completed: only now is the second-factor failure
        // counter cleared (a password success alone never clears it).
        await clearSecondFactorFailures(email: user.email)
        clearPreAuthFailures(sessionID: session.id)
        try await sessions.delete(id: session.id)
        let full = try await sessions.create(
            userID: user.id, role: user.role, totpVerified: true, ipAddress: ip, userAgent: userAgent
        )
        try await audit.record(actor: .user(user.id), action: "auth.login_succeeded", ipAddress: ip)
        await sendLoginNotification(user: user, ip: ip, userAgent: userAgent, usedRecoveryCode: usedRecoveryCode)
        return .loggedIn(full, user)
    }

    private func sendLoginNotification(user: UserRecord, ip: String, userAgent: String?, usedRecoveryCode: Bool) async {
        guard let outbox else { return }
        do {
            var lines = [
                "OTA Box へのログインがありました。",
                "",
                "日時: \(nowISO8601())",
                "IPアドレス: \(ip)",
                "ユーザーエージェント: \(userAgent ?? "不明")",
            ]
            if usedRecoveryCode {
                let remaining = try await recoveryCodes.remainingCount(userID: user.id)
                lines.append("リカバリーコードが使われました。残りのリカバリーコードは \(remaining) 個です。")
            }
            lines.append("")
            // The specification requires an administrator contact in the
            // login notification. The addresses are taken from the current
            // active administrator accounts in the database, so the line
            // never goes stale the way a configured constant would; it is
            // omitted only when there is no active administrator.
            let admins = try await users.activeAdmins()
            if !admins.isEmpty {
                lines.append("管理者の連絡先: \(admins.map(\.email).joined(separator: ", "))")
            }
            lines.append("心当たりがない場合は、すぐに管理者へ連絡し、パスワードを変更してください。")
            lines.append("パスワード変更: \(config.publicBaseURL)/account")
            try await outbox.enqueue(
                recipient: user.email, kind: "login_notification",
                subject: "ログイン通知", body: lines.joined(separator: "\n")
            )
        } catch {
            logger.warning("Login notification enqueue failed for user \(user.id): \(error)")
        }
    }

    func logout(rawSessionID: String) async throws {
        guard let session = try await sessions.peek(rawID: rawSessionID) else { return }
        try await sessions.delete(id: session.id)
        if session.totpVerified {
            try await audit.record(actor: .user(session.userID), action: "auth.logout")
        }
    }

    // MARK: - Session guard for routes

    /// Validates a full session cookie and returns the user and session.
    func authenticateSession(rawID: String) async throws -> (UserRecord, SessionRecord)? {
        guard let peeked = try await sessions.peek(rawID: rawID), peeked.totpVerified,
              let user = try await users.findByID(peeked.userID), user.isActive,
              let session = try await sessions.validate(rawID: rawID, role: user.role),
              session.totpVerified
        else { return nil }
        return (user, session)
    }

    // MARK: - Activation

    enum BeginSetupResult: Sendable {
        case setup(otpauthURL: String, email: String)
        case invalidToken
        case policyError(String)
    }

    /// Step 1 of activation: validates the token and the chosen password,
    /// and starts a TOTP setup. The account becomes active only when the
    /// setup is confirmed with a code.
    func beginActivation(rawToken: String, password: String, ip: String) async throws -> BeginSetupResult {
        try await checkRateLimit(ip: ip, email: nil)
        guard let token = try await oneTimeTokens.findValid(raw: rawToken, kind: "activation"),
              let user = try await users.findByID(token.userID), user.status == "invited"
        else { return .invalidToken }
        do {
            try Passwords.validate(password, email: user.email)
        } catch let error as Passwords.PolicyError {
            // A password that merely violates the policy is the user's
            // own input mistake, not a guessing attempt against the token:
            // like the password-reset flow, it does not count toward the
            // token's failure limit.
            return .policyError(error.message)
        }
        try await users.setPasswordHash(userID: user.id, hash: try await PasswordExecutor.hash(password))
        let secret = TOTP.newSecret()
        setPendingTOTPSecret(secret, forKey: CryptoHelpers.sha256Hex(rawToken), lifetime: 72 * 3600)
        return .setup(otpauthURL: TOTP.otpauthURL(secret: secret, account: user.email), email: user.email)
    }

    enum ConfirmSetupResult: Sendable {
        case confirmed(recoveryCodes: [String])
        case invalidToken
        case setupMissing
        case failed
    }

    /// Step 2 of activation: confirms the TOTP setup with a code, activates
    /// the account and issues recovery codes.
    func confirmActivation(rawToken: String, code: String, ip: String) async throws -> ConfirmSetupResult {
        guard let token = try await oneTimeTokens.findValid(raw: rawToken, kind: "activation"),
              let user = try await users.findByID(token.userID), user.status == "invited"
        else { return .invalidToken }
        // Confirming a setup is a code-guessing surface of its own: rate
        // limit it per IP and per account, separately from (and in
        // addition to) the one-time token's own failure cap.
        try await checkSecondFactorRateLimit(ip: ip, email: user.email)
        let key = CryptoHelpers.sha256Hex(rawToken)
        guard let secret = pendingTOTPSecret(forKey: key) else { return .setupMissing }
        guard let matchedStep = TOTP.verify(secret: secret, code: code, at: Date(), lastUsedStep: nil) else {
            _ = try await oneTimeTokens.recordFailure(id: token.id)
            await recordSecondFactorFailure(ip: ip, email: user.email)
            try await audit.record(actor: .user(user.id), action: "auth.totp_failed", ipAddress: ip)
            return .failed
        }
        try await users.setTOTPSecret(
            userID: user.id,
            encrypted: try keys.encrypt(secret, for: .totpEncryption),
            lastUsedStep: Int(matchedStep)
        )
        try await users.updateProfile(userID: user.id, name: nil, email: nil, role: nil, status: "active")
        try await oneTimeTokens.markUsed(id: token.id)
        removePendingTOTPSecret(forKey: key)
        let codes = try await recoveryCodes.issue(userID: user.id)
        try await audit.record(actor: .user(user.id), action: "totp.registered")
        return .confirmed(recoveryCodes: codes)
    }

    // MARK: - Password reset

    /// Always behaves the same whether or not the email is registered;
    /// only active users are actually mailed (docs/spec.md §6.2).
    func requestPasswordReset(email: String, ip: String) async throws {
        try await checkRateLimit(ip: ip, email: nil)
        guard let outbox, let user = try await users.findByEmail(email), user.isActive else { return }
        let raw = try await oneTimeTokens.issue(userID: user.id, kind: "password_reset")
        let body = """
            パスワード再設定の申請を受け付けました。次のリンクから1時間以内に新しいパスワードを設定してください。
            TOTP（またはリカバリーコード）の入力も必要です。

            \(config.publicBaseURL)/password-reset/\(raw)

            申請した覚えがない場合は、このメールを無視してください。
            """
        try await outbox.enqueue(recipient: user.email, kind: "password_reset", subject: "パスワード再設定", body: body)
        try await audit.record(actor: .user(user.id), action: "password.reset_requested", ipAddress: ip)
    }

    enum CompleteResetResult: Sendable {
        case done
        case invalidToken
        case failed
        case policyError(String)
    }

    /// Completing a reset also requires a TOTP or recovery code, so a
    /// compromised mailbox alone cannot take over the account.
    func completePasswordReset(rawToken: String, password: String, code: String, ip: String) async throws -> CompleteResetResult {
        guard let token = try await oneTimeTokens.findValid(raw: rawToken, kind: "password_reset"),
              let user = try await users.findByID(token.userID), user.isActive
        else { return .invalidToken }
        try await checkRateLimit(ip: ip, email: user.email)
        do {
            try Passwords.validate(password, email: user.email)
        } catch let error as Passwords.PolicyError {
            return .policyError(error.message)
        }
        guard try await verifySecondFactorForUser(user: user, code: code) else {
            _ = try await oneTimeTokens.recordFailure(id: token.id)
            await recordSecondFactorFailure(ip: ip, email: user.email)
            try await audit.record(actor: .user(user.id), action: "auth.totp_failed", ipAddress: ip)
            return .failed
        }
        try await users.setPasswordHash(userID: user.id, hash: try await PasswordExecutor.hash(password))
        try await oneTimeTokens.markUsed(id: token.id)
        try await sessions.deleteAll(userID: user.id)
        try await audit.record(actor: .user(user.id), action: "password.reset", ipAddress: ip)
        if let outbox {
            try? await outbox.enqueue(
                recipient: user.email, kind: "other", subject: "パスワードが再設定されました",
                body: "パスワードが再設定され、すべてのセッションがログアウトされました。心当たりがない場合は、すぐに管理者へ連絡してください。"
            )
        }
        return .done
    }

    /// Verifies a TOTP code against a user's registered secret and claims
    /// the matched step atomically. Verification alone is not enough: two
    /// concurrent requests can both present the currently valid code, so
    /// the step is recorded with a conditional update and only the request
    /// whose update lands counts as verified.
    private func verifyTOTP(user: UserRecord, code: String) async throws -> Bool {
        guard let encrypted = user.totpSecretEncrypted else { return false }
        let secret = try keys.decrypt(encrypted, for: .totpEncryption)
        guard let matchedStep = TOTP.verify(
            secret: secret, code: code, at: Date(), lastUsedStep: user.totpLastUsedStep.map(Int64.init)
        ) else { return false }
        return try await users.consumeTOTPStep(userID: user.id, step: Int(matchedStep))
    }

    /// Verifies a TOTP or recovery code against a user's registered
    /// credentials, updating the last used TOTP step on success.
    private func verifySecondFactorForUser(user: UserRecord, code: String) async throws -> Bool {
        if try await verifyTOTP(user: user, code: code) {
            return true
        }
        return try await recoveryCodes.consume(userID: user.id, code: code)
    }

    // MARK: - TOTP re-registration (after an admin reset)

    enum BeginTOTPResetResult: Sendable {
        case setup(otpauthURL: String)
        case invalidToken
        case failed
    }

    /// The re-registration form requires the current password, so a
    /// compromised mailbox alone cannot register a new TOTP device.
    func beginTOTPReset(rawToken: String, password: String, ip: String) async throws -> BeginTOTPResetResult {
        guard let token = try await oneTimeTokens.findValid(raw: rawToken, kind: "totp_reset"),
              let user = try await users.findByID(token.userID), user.isActive,
              let hash = user.passwordHash
        else { return .invalidToken }
        try await checkRateLimit(ip: ip, email: user.email)
        guard await PasswordExecutor.verify(password, against: hash) else {
            _ = try await oneTimeTokens.recordFailure(id: token.id)
            await recordFailure(ip: ip, email: user.email)
            try await audit.record(actor: .user(user.id), action: "auth.totp_failed", ipAddress: ip)
            return .failed
        }
        let secret = TOTP.newSecret()
        setPendingTOTPSecret(secret, forKey: CryptoHelpers.sha256Hex(rawToken), lifetime: 24 * 3600)
        return .setup(otpauthURL: TOTP.otpauthURL(secret: secret, account: user.email))
    }

    func confirmTOTPReset(rawToken: String, code: String, ip: String) async throws -> ConfirmSetupResult {
        guard let token = try await oneTimeTokens.findValid(raw: rawToken, kind: "totp_reset"),
              let user = try await users.findByID(token.userID), user.isActive
        else { return .invalidToken }
        try await checkSecondFactorRateLimit(ip: ip, email: user.email)
        let key = CryptoHelpers.sha256Hex(rawToken)
        guard let secret = pendingTOTPSecret(forKey: key) else { return .setupMissing }
        guard let matchedStep = TOTP.verify(secret: secret, code: code, at: Date(), lastUsedStep: nil) else {
            _ = try await oneTimeTokens.recordFailure(id: token.id)
            await recordSecondFactorFailure(ip: ip, email: user.email)
            try await audit.record(actor: .user(user.id), action: "auth.totp_failed", ipAddress: ip)
            return .failed
        }
        try await users.setTOTPSecret(
            userID: user.id,
            encrypted: try keys.encrypt(secret, for: .totpEncryption),
            lastUsedStep: Int(matchedStep)
        )
        try await oneTimeTokens.markUsed(id: token.id)
        removePendingTOTPSecret(forKey: key)
        try await sessions.deleteAll(userID: user.id)
        let codes = try await recoveryCodes.issue(userID: user.id)
        try await audit.record(actor: .user(user.id), action: "totp.registered", ipAddress: ip)
        return .confirmed(recoveryCodes: codes)
    }

    // MARK: - User management (admin)

    /// Creates an invited user and mails the activation link. Returns the
    /// user and the raw activation token (the admin command prints the URL
    /// when mail is not configured).
    func createUser(actor: AuditActor, name: String, email: String, role: String) async throws -> (UserRecord, String) {
        guard EmailValidation.isValid(email) else {
            throw AuthFlowError.invalidInput("メールアドレスが正しくありません")
        }
        if try await users.findByEmail(email) != nil {
            throw AuthFlowError.conflict("そのメールアドレスは既に登録されています")
        }
        let user = try await users.create(name: name, email: email, role: role)
        let raw = try await oneTimeTokens.issue(userID: user.id, kind: "activation")
        try await audit.record(actor: actor, action: "user.created", targetType: "user", targetId: user.id)
        if let outbox {
            let body = """
                OTA Box への招待です。次のリンクからパスワードとTOTPを設定して、アカウントを有効化してください。
                リンクの有効期限は72時間です。

                \(config.publicBaseURL)/activate/\(raw)
                """
            try await outbox.enqueue(recipient: user.email, kind: "invitation", subject: "OTA Box への招待", body: body)
        }
        return (user, raw)
    }

    func resendInvitation(actor: AuditActor, userID: Int) async throws -> (UserRecord, String) {
        guard let user = try await users.findByID(userID) else { throw AuthFlowError.notFound }
        guard user.status == "invited" else {
            throw AuthFlowError.conflict("有効化済みのユーザーには招待を再送できません")
        }
        let raw = try await oneTimeTokens.issue(userID: user.id, kind: "activation")
        try await audit.record(actor: actor, action: "invitation.resent", targetType: "user", targetId: user.id)
        if let outbox {
            let body = """
                OTA Box への招待（再送）です。次のリンクからパスワードとTOTPを設定して、アカウントを有効化してください。
                以前のリンクは無効になりました。リンクの有効期限は72時間です。

                \(config.publicBaseURL)/activate/\(raw)
                """
            try await outbox.enqueue(recipient: user.email, kind: "invitation", subject: "OTA Box への招待", body: body)
        }
        return (user, raw)
    }

    /// Applies profile changes. Role changes and disabling revoke all of
    /// the user's sessions immediately; the last active administrator
    /// cannot be disabled or demoted.
    func updateUser(
        actor: AuditActor,
        userID: Int,
        name: String?,
        email: String?,
        role: String?,
        status: String?
    ) async throws -> UserRecord {
        guard let user = try await users.findByID(userID) else { throw AuthFlowError.notFound }
        if let email, !EmailValidation.isValid(email) {
            throw AuthFlowError.invalidInput("メールアドレスが正しくありません")
        }
        // An invited user becomes active only by completing the
        // activation flow (password + TOTP set by the user themselves);
        // an administrator must not be able to flip the status directly,
        // which would create an active account with no credentials.
        if user.status == "invited", status == "active" {
            throw AuthFlowError.conflict("招待中のユーザーは有効化できません（本人のアクティベーションが必要です）")
        }
        let disabling = status == "disabled" && user.status != "disabled"
        let demoting = role != nil && role != "admin" && user.role == "admin"
        if (disabling || demoting), user.isActive, user.isAdmin {
            let admins = try await users.activeAdmins()
            if admins.count <= 1 {
                throw AuthFlowError.conflict("最後の有効な管理者は無効化・降格できません")
            }
        }
        if let email, email.lowercased() != user.email.lowercased() {
            if let other = try await users.findByEmail(email), other.id != user.id {
                throw AuthFlowError.conflict("そのメールアドレスは既に登録されています")
            }
        }
        try await users.updateProfile(userID: userID, name: name, email: email, role: role, status: status)
        if disabling || role != nil && role != user.role {
            try await sessions.deleteAll(userID: userID)
        }
        if let email, email.lowercased() != user.email.lowercased(), let outbox {
            let body = "メールアドレスが \(email) に変更されました。心当たりがない場合は、すぐに管理者へ連絡してください。"
            try? await outbox.enqueue(recipient: user.email, kind: "other", subject: "メールアドレス変更の通知", body: body)
            try? await outbox.enqueue(recipient: email, kind: "other", subject: "メールアドレス変更の通知", body: body)
        }
        try await audit.record(
            actor: actor,
            action: disabling ? "user.disabled" : "user.updated",
            targetType: "user", targetId: userID
        )
        guard let updated = try await users.findByID(userID) else { throw AuthFlowError.notFound }
        return updated
    }

    /// TOTP reset (lost device): clears the secret and recovery codes,
    /// revokes all sessions and mails a re-registration link that also
    /// requires the current password. Returns the user and the raw token.
    func resetTOTP(actor: AuditActor, userID: Int) async throws -> (UserRecord, String) {
        guard let user = try await users.findByID(userID) else { throw AuthFlowError.notFound }
        try await users.setTOTPSecret(userID: userID, encrypted: nil, lastUsedStep: nil)
        try await recoveryCodes.deleteAll(userID: userID)
        try await sessions.deleteAll(userID: userID)
        let raw = try await oneTimeTokens.issue(userID: userID, kind: "totp_reset")
        try await audit.record(actor: actor, action: "totp.reset_requested", targetType: "user", targetId: userID)
        if let outbox {
            let body = """
                TOTP のリセットが行われました。次のリンクから24時間以内にTOTPを再登録してください。
                再登録には現在のパスワードが必要です。再登録が済むまでログインできません。

                \(config.publicBaseURL)/totp-reset/\(raw)
                """
            try await outbox.enqueue(recipient: user.email, kind: "totp_reset", subject: "TOTP 再登録のご案内", body: body)
        }
        return (user, raw)
    }

    // MARK: - Account operations (logged-in user)

    enum ChangePasswordResult: Sendable {
        case done(SessionRepository.CreatedSession)
        case invalidCurrentPassword
        case invalidCode
        case policyError(String)
    }

    /// Password change requires the current password and a TOTP code.
    /// All other sessions are revoked and the current session is
    /// regenerated (docs/spec.md §6.2).
    func changePassword(
        user: UserRecord,
        session: SessionRecord,
        currentPassword: String,
        newPassword: String,
        code: String,
        ip: String,
        userAgent: String?
    ) async throws -> ChangePasswordResult {
        try await checkSecondFactorRateLimit(ip: ip, email: user.email)
        guard let hash = user.passwordHash, await PasswordExecutor.verify(currentPassword, against: hash) else {
            await recordFailure(ip: ip, email: user.email)
            return .invalidCurrentPassword
        }
        // The new password's policy is checked before the TOTP code is
        // consumed, so fixing a rejected password does not burn the code.
        do {
            try Passwords.validate(newPassword, email: user.email)
        } catch let error as Passwords.PolicyError {
            return .policyError(error.message)
        }
        guard try await verifyTOTP(user: user, code: code) else {
            await recordSecondFactorFailure(ip: ip, email: user.email)
            try await audit.record(actor: .user(user.id), action: "auth.totp_failed", ipAddress: ip)
            return .invalidCode
        }
        try await users.setPasswordHash(userID: user.id, hash: try await PasswordExecutor.hash(newPassword))
        try await sessions.deleteAllExcept(userID: user.id, keepID: session.id)
        try await sessions.delete(id: session.id)
        let fresh = try await sessions.create(
            userID: user.id, role: user.role, totpVerified: true, ipAddress: ip, userAgent: userAgent
        )
        try await audit.record(actor: .user(user.id), action: "password.changed", ipAddress: ip)
        if let outbox {
            try? await outbox.enqueue(
                recipient: user.email, kind: "other", subject: "パスワードが変更されました",
                body: "パスワードが変更され、この端末以外のセッションはすべてログアウトされました。心当たりがない場合は、すぐに管理者へ連絡してください。"
            )
        }
        return .done(fresh)
    }

    /// Reissues recovery codes (requires a TOTP code). Old codes all stop
    /// working; the new set is returned once.
    func reissueRecoveryCodes(user: UserRecord, code: String, ip: String) async throws -> [String]? {
        try await checkSecondFactorRateLimit(ip: ip, email: user.email)
        guard try await verifyTOTP(user: user, code: code) else {
            await recordSecondFactorFailure(ip: ip, email: user.email)
            try await audit.record(actor: .user(user.id), action: "auth.totp_failed", ipAddress: ip)
            return nil
        }
        let codes = try await recoveryCodes.issue(userID: user.id)
        try await audit.record(actor: .user(user.id), action: "recovery_codes.reissued", ipAddress: ip)
        return codes
    }
}

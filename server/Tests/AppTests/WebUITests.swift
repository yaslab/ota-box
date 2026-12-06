import Foundation
import HTTPTypes
import Hummingbird
import HummingbirdTesting
import XCTest

@testable import App

/// IDs created inside a `@Sendable` test-client closure and read after
/// it returns.
final class TestIDBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _pageID = 0
    private var _newUserID = 0
    var pageID: Int {
        get { lock.lock(); defer { lock.unlock() }; return _pageID }
        set { lock.lock(); _pageID = newValue; lock.unlock() }
    }
    var newUserID: Int {
        get { lock.lock(); defer { lock.unlock() }; return _newUserID }
        set { lock.lock(); _newUserID = newValue; lock.unlock() }
    }
}

final class WebUITests: XCTestCase {
    private func insertRelease(
        env: AppTestEnv, appID: Int, version: String,
        kind: String = "android-apk", fileName: String = "app.apk",
        contentType: String = "application/vnd.android.package-archive",
        profileExpiresAt: String? = nil
    ) async throws -> (release: ReleaseRecord, artifact: ArtifactRecord) {
        let storagePath = "\(appID)/webui-\(version)-\(UUID().uuidString)/\(fileName)"
        let filePath = (env.config.buildsDir as NSString).appendingPathComponent(storagePath)
        try FileManager.default.createDirectory(
            at: URL(fileURLWithPath: filePath).deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data("fixture-\(version)".utf8).write(to: URL(fileURLWithPath: filePath))
        let (release, artifacts) = try await ReleaseRepository(db: env.db).create(
            appID: appID, version: version, buildNumber: "1", releaseNotes: "notes \(version)",
            uploadedByUserID: nil, uploadedByTokenID: nil,
            artifacts: [NewArtifact(
                kind: kind, abi: nil, fileName: fileName, storagePath: storagePath,
                size: 7, sha256: "00", contentType: contentType,
                profileType: kind == "ios-ipa" ? "adhoc" : nil,
                profileExpiresAt: profileExpiresAt,
                signingCertExpiresAt: nil, provisionedDevices: []
            )]
        )
        return (release, artifacts[0])
    }

    func testWebUIShellAndHeaders() async throws {
        let env = try await makeAppTestEnv()
        let app = makeTestApp(env)
        try await app.test(.router) { client in
            for path in ["/", "/login", "/totp", "/password-reset", "/account/settings",
                         "/device-registration", "/admin", "/admin/apps", "/admin/pages",
                         "/admin/users", "/admin/tokens", "/admin/devices",
                         "/admin/audit-logs", "/admin/failed-mail", "/admin/profile-expiry",
                         "/d/some-token", "/distribution/1", "/activate/token",
                         "/totp-reset/token", "/password-reset/token"] {
                let result = try await testCall(client, .get, path)
                XCTAssertEqual(result.status, .ok, path)
                XCTAssertEqual(result.header("content-type"), "text/html; charset=utf-8", path)
                XCTAssertEqual(result.header("referrer-policy"), "no-referrer", path)
                XCTAssertEqual(result.header("cache-control"), "no-store", path)
                XCTAssertNotNil(result.header("content-security-policy"), path)
                let html = String(decoding: result.data, as: UTF8.self)
                XCTAssertTrue(html.contains("OTA Box"), path)
                // The shell carries no release data of its own.
                XCTAssertFalse(html.contains("fixture-"), path)
            }
        }
    }

    func testHomeAndDistributionByID() async throws {
        let env = try await makeAppTestEnv()
        let app = makeTestApp(env)
        _ = try await seedTestUser(env: env, email: "admin@example.com", role: "admin")
        let tester = try await seedTestUser(env: env, email: "tester@example.com")
        _ = try await seedTestUser(env: env, email: "other@example.com")
        let androidApp = try await AppRepository(db: env.db)
            .create(name: "Android App", platform: "android", bundleID: "com.example.androidapp")
        let old = try await insertRelease(env: env, appID: androidApp.id, version: "1.0")
        let new = try await insertRelease(env: env, appID: androidApp.id, version: "2.0")

        try await app.test(.router) { client in
            let admin = try await testLogin(client, email: "admin@example.com")
            let created = try await testCall(
                client, .post, "/api/pages",
                json: ["app_id": androidApp.id, "name": "社内用", "user_ids": [tester.id]],
                cookie: admin.cookie, csrf: admin.csrf
            )
            XCTAssertEqual(created.status, .created, "\(created.json)")
            let pageID = created.json["id"] as! Int

            // Unauthenticated home data is refused.
            let anonymous = try await testCall(client, .get, "/api/home")
            XCTAssertEqual(anonymous.status, .unauthorized)

            let testerAuth = try await testLogin(client, email: "tester@example.com")
            let home = try await testCall(client, .get, "/api/home", cookie: testerAuth.cookie)
            XCTAssertEqual(home.status, .ok, "\(home.json)")
            let pages = home.json["pages"] as? [[String: Any]]
            XCTAssertEqual(pages?.count, 1)
            XCTAssertEqual(pages?.first?["distribution_url"] as? String, "/distribution/\(pageID)")
            XCTAssertEqual(pages?.first?["icon_url"] as? String, "/distribution/\(pageID)/icon.png")
            let homeRelease = pages?.first?["release"] as? [String: Any]
            XCTAssertEqual(homeRelease?["version"] as? String, "2.0")

            // A user who is not allowed sees no pages and cannot open it.
            let otherAuth = try await testLogin(client, email: "other@example.com")
            let otherHome = try await testCall(client, .get, "/api/home", cookie: otherAuth.cookie)
            XCTAssertEqual((otherHome.json["pages"] as? [[String: Any]])?.count, 0)
            let denied = try await testCall(
                client, .get, "/api/distribution/\(pageID)", cookie: otherAuth.cookie
            )
            XCTAssertEqual(denied.status, .forbidden)

            // Distribution by ID carries the version history with links.
            let distribution = try await testCall(
                client, .get, "/api/distribution/\(pageID)", cookie: testerAuth.cookie
            )
            XCTAssertEqual(distribution.status, .ok, "\(distribution.json)")
            let history = distribution.json["history"] as? [[String: Any]]
            XCTAssertEqual(history?.compactMap { $0["version"] as? String }, ["2.0", "1.0"])
            let oldArtifacts = history?.last?["artifacts"] as? [[String: Any]]
            XCTAssertEqual(
                oldArtifacts?.first?["download_url"] as? String,
                "/distribution/\(pageID)/releases/\(old.release.id)/artifacts/\(old.artifact.id)"
            )

            // The by-ID download and icon endpoints enforce the session.
            let download = try await testCall(
                client, .get,
                "/distribution/\(pageID)/releases/\(new.release.id)/artifacts/\(new.artifact.id)",
                cookie: testerAuth.cookie
            )
            XCTAssertEqual(download.status, .ok)
            XCTAssertNotNil(download.header("x-accel-redirect"))
            let anonymousDownload = try await testCall(
                client, .get,
                "/distribution/\(pageID)/releases/\(new.release.id)/artifacts/\(new.artifact.id)"
            )
            XCTAssertEqual(anonymousDownload.status, .unauthorized)
            let icon = try await testCall(
                client, .get, "/distribution/\(pageID)/icon.png", cookie: testerAuth.cookie
            )
            XCTAssertEqual(icon.status, .ok)
            XCTAssertEqual(icon.header("content-type"), "image/png")
        }
    }

    func testAdminReadEndpoints() async throws {
        let env = try await makeAppTestEnv()
        let app = makeTestApp(env)
        _ = try await seedTestUser(env: env, email: "admin@example.com", role: "admin")
        let tester = try await seedTestUser(env: env, email: "tester@example.com")
        let iosApp = try await AppRepository(db: env.db)
            .create(name: "iOS App", platform: "ios", bundleID: "com.example.testapp")
        let soon = Timestamp.format(Date().addingTimeInterval(10 * 24 * 3600))
        _ = try await insertRelease(
            env: env, appID: iosApp.id, version: "1.0",
            kind: "ios-ipa", fileName: "app.ipa",
            contentType: "application/octet-stream", profileExpiresAt: soon
        )
        _ = try await DeviceRepository(db: env.db).register(
            userID: tester.id, udid: "00008110-000A1B2C3D4E5F60",
            product: "iPhone16,1", osVersion: "18.0"
        )
        try await env.db.execute(
            """
            INSERT INTO email_outbox
                (recipient, kind, subject, body_encrypted, status, attempts, last_error, created_at)
            VALUES (?, 'other', ?, NULL, 'failed', 8, ?, ?)
            """,
            [.text("tester@example.com"), .text("招待"), .text("SMTP error"), .text(Timestamp.now())]
        )
        try await env.audit.record(actor: .system, action: "test.action")

        try await app.test(.router) { client in
            let testerAuth = try await testLogin(client, email: "tester@example.com")
            for path in ["/api/audit-logs", "/api/failed-mail", "/api/profile-expiry",
                         "/api/devices/export.csv"] {
                let forbidden = try await testCall(client, .get, path, cookie: testerAuth.cookie)
                XCTAssertEqual(forbidden.status, .forbidden, path)
            }

            let admin = try await testLogin(client, email: "admin@example.com")
            let audit = try await testCall(
                client, .get, "/api/audit-logs?action=test.action", cookie: admin.cookie
            )
            XCTAssertEqual(audit.status, .ok, "\(audit.json)")
            let items = audit.json["items"] as? [[String: Any]]
            XCTAssertEqual(items?.count, 1)
            XCTAssertEqual(items?.first?["actor_type"] as? String, "system")
            let badAudit = try await testCall(
                client, .get, "/api/audit-logs?actor_type=nope", cookie: admin.cookie
            )
            XCTAssertEqual(badAudit.status, .badRequest)

            let failed = try await testCall(client, .get, "/api/failed-mail", cookie: admin.cookie)
            XCTAssertEqual(failed.status, .ok)
            XCTAssertEqual(failed.jsonArray.count, 1)
            XCTAssertEqual(failed.jsonArray.first?["recipient"] as? String, "tester@example.com")
            XCTAssertNil(failed.jsonArray.first?["body"])
            XCTAssertNil(failed.jsonArray.first?["body_encrypted"])

            let expiry = try await testCall(client, .get, "/api/profile-expiry", cookie: admin.cookie)
            XCTAssertEqual(expiry.status, .ok)
            XCTAssertEqual(expiry.jsonArray.count, 1)
            XCTAssertEqual(expiry.jsonArray.first?["kind"] as? String, "profile")
            XCTAssertEqual(expiry.jsonArray.first?["app_name"] as? String, "iOS App")

            let csv = try await testCall(client, .get, "/api/devices/export.csv", cookie: admin.cookie)
            XCTAssertEqual(csv.status, .ok)
            XCTAssertEqual(csv.header("content-type"), "text/csv; charset=utf-8")
            let text = String(decoding: csv.data, as: UTF8.self)
            XCTAssertTrue(text.hasPrefix("udid,user_id,product,os_version,apple_registration_status"))
            XCTAssertTrue(text.contains("00008110-000A1B2C3D4E5F60,\(tester.id),iPhone16,1,18.0,unregistered")
                || text.contains("00008110-000A1B2C3D4E5F60"))
        }
    }

    func testAdminSessionUpload() async throws {
        let env = try await makeAppTestEnv()
        let app = makeTestApp(env)
        let admin = try await seedTestUser(env: env, email: "admin@example.com", role: "admin")
        _ = try await seedTestUser(env: env, email: "tester@example.com")
        let desktopApp = try await AppRepository(db: env.db)
            .create(name: "Desktop", platform: "desktop", bundleID: nil)
        let (body, contentType) = multipartBody(parts: [
            (name: "version", filename: nil, contentType: nil, data: Data("3.1".utf8)),
            (name: "build_number", filename: nil, contentType: nil, data: Data("9".utf8)),
            (name: "file_macos", filename: "app.zip", contentType: "application/zip", data: Data("payload".utf8)),
        ])

        try await app.test(.router) { client in
            // Neither token nor session: 401.
            let anonymous = try await testCall(
                client, .post, "/api/apps/\(desktopApp.id)/releases",
                rawBody: body, contentType: contentType
            )
            XCTAssertEqual(anonymous.status, .unauthorized)

            // Tester session: 403.
            let testerAuth = try await testLogin(client, email: "tester@example.com")
            let testerUpload = try await testCall(
                client, .post, "/api/apps/\(desktopApp.id)/releases",
                rawBody: body, contentType: contentType,
                cookie: testerAuth.cookie, csrf: testerAuth.csrf
            )
            XCTAssertEqual(testerUpload.status, .forbidden)

            // Admin session without CSRF: 403.
            let adminAuth = try await testLogin(client, email: "admin@example.com")
            let noCSRF = try await testCall(
                client, .post, "/api/apps/\(desktopApp.id)/releases",
                rawBody: body, contentType: contentType, cookie: adminAuth.cookie
            )
            XCTAssertEqual(noCSRF.status, .forbidden)

            let uploaded = try await testCall(
                client, .post, "/api/apps/\(desktopApp.id)/releases",
                rawBody: body, contentType: contentType,
                cookie: adminAuth.cookie, csrf: adminAuth.csrf
            )
            XCTAssertEqual(uploaded.status, .created, "\(uploaded.json)")
            XCTAssertEqual(uploaded.json["version"] as? String, "3.1")
        }

        let releases = try await ReleaseRepository(db: env.db).list(appID: desktopApp.id)
        XCTAssertEqual(releases.count, 1)
        XCTAssertEqual(releases.first?.uploadedByUserID, admin.id)
        XCTAssertNil(releases.first?.uploadedByTokenID)
        let auditRows = try await env.db.query(
            "SELECT actor_type, actor_id FROM audit_logs WHERE action = 'release.uploaded'"
        )
        XCTAssertEqual(auditRows.first?.column("actor_type")?.string, "user")
        XCTAssertEqual(auditRows.first?.column("actor_id")?.integer, admin.id)
    }

    /// Invitation -> activation -> login -> install, through the same
    /// APIs the Web UI uses.
    func testInvitationToInstallFlow() async throws {
        let env = try await makeAppTestEnv()
        let app = makeTestApp(env)
        _ = try await seedTestUser(env: env, email: "admin@example.com", role: "admin")
        let androidApp = try await AppRepository(db: env.db)
            .create(name: "Android App", platform: "android", bundleID: "com.example.androidapp")
        let release = try await insertRelease(env: env, appID: androidApp.id, version: "1.0")

        let ids = TestIDBox()
        try await app.test(.router) { client in
            let admin = try await testLogin(client, email: "admin@example.com")
            let createdUser = try await testCall(
                client, .post, "/api/users",
                json: ["name": "New Tester", "email": "new@example.com", "role": "tester"],
                cookie: admin.cookie, csrf: admin.csrf
            )
            XCTAssertEqual(createdUser.status, .created, "\(createdUser.json)")
            ids.newUserID = createdUser.json["id"] as! Int
            let createdPage = try await testCall(
                client, .post, "/api/pages",
                json: ["app_id": androidApp.id, "name": "社内用", "user_ids": [ids.newUserID]],
                cookie: admin.cookie, csrf: admin.csrf
            )
            XCTAssertEqual(createdPage.status, .created, "\(createdPage.json)")
            ids.pageID = createdPage.json["id"] as! Int
        }

        // Activation link from the queued invitation mail.
        let collector = CollectingTransport()
        await MailSender(outbox: env.outbox, transport: collector, logger: env.logger).drainOnce()
        let invitation = await collector.sent.first { $0.recipient == "new@example.com" }
        let mail = try XCTUnwrap(invitation)
        let tokenStart = try XCTUnwrap(mail.body.range(of: "/activate/")?.upperBound)
        let rawToken = String(mail.body[tokenStart...].split(separator: "\n").first ?? "")

        try await app.test(.router) { client in
            let shell = try await testCall(client, .get, "/activate/\(rawToken)")
            XCTAssertEqual(shell.status, .ok)
            let begin = try await testCall(
                client, .post, "/auth/activate/\(rawToken)",
                json: ["password": "my-first-password"]
            )
            XCTAssertEqual(begin.status, .ok, "\(begin.json)")
            let otpauth = try XCTUnwrap(begin.json["otpauth_url"] as? String)
            let secretParam = try XCTUnwrap(
                otpauth.split(separator: "?").last?.split(separator: "&")
                    .first { $0.hasPrefix("secret=") }
            )
            let secret = try XCTUnwrap(
                TOTP.base32Decode(String(secretParam.dropFirst("secret=".count)))
            )
            let confirm = try await testCall(
                client, .post, "/auth/activate/\(rawToken)/confirm",
                json: ["code": TOTP.code(secret: secret, step: TOTP.step(for: Date()))]
            )
            XCTAssertEqual(confirm.status, .ok, "\(confirm.json)")
            XCTAssertEqual((confirm.json["recovery_codes"] as? [String])?.count, 10)

            // Login with the new password and the next TOTP step.
            let first = try await testCall(
                client, .post, "/auth/login",
                json: ["email": "new@example.com", "password": "my-first-password"]
            )
            XCTAssertEqual(first.status, .ok, "\(first.json)")
            let preAuth = testCookieHeader(
                first.cookies, names: [SessionRepository.preAuthCookieName]
            )
            let second = try await testCall(
                client, .post, "/auth/totp",
                json: ["code": TOTP.code(secret: secret, step: TOTP.step(for: Date()) + 1)],
                cookie: preAuth
            )
            XCTAssertEqual(second.status, .ok, "\(second.json)")
            let session = testCookieHeader(
                second.cookies, names: [SessionRepository.sessionCookieName]
            )

            // Home -> distribution page -> download (install).
            let home = try await testCall(client, .get, "/api/home", cookie: session)
            XCTAssertEqual((home.json["pages"] as? [[String: Any]])?.count, 1)
            let distribution = try await testCall(
                client, .get, "/api/distribution/\(ids.pageID)", cookie: session
            )
            XCTAssertEqual(distribution.status, .ok, "\(distribution.json)")
            let artifacts = (distribution.json["release"] as? [String: Any])?["artifacts"]
                as? [[String: Any]]
            let downloadURL = try XCTUnwrap(artifacts?.first?["download_url"] as? String)
            XCTAssertEqual(
                downloadURL,
                "/distribution/\(ids.pageID)/releases/\(release.release.id)/artifacts/\(release.artifact.id)"
            )
            let download = try await testCall(client, .get, downloadURL, cookie: session)
            XCTAssertEqual(download.status, .ok)
            XCTAssertNotNil(download.header("x-accel-redirect"))
        }

        let events = try await env.db.query(
            "SELECT COUNT(*) AS c FROM install_events WHERE user_id = ? AND kind = 'file'",
            [.integer(ids.newUserID)]
        )
        XCTAssertEqual(Int(events.first?.column("c")?.integer ?? 0), 1)
    }
}

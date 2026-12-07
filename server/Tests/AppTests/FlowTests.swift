import Foundation
import HTTPTypes
import Hummingbird
import HummingbirdTesting
import Testing

@testable import App

/// End-to-end flows through the same APIs the Web UI uses, moved
/// from WebUITests.
@Suite struct FlowTests {
    private func insertRelease(
        env: AppTestEnv, appID: Int, version: String,
        kind: String = "android-apk", fileName: String = "app.apk",
        contentType: String = "application/vnd.android.package-archive",
        profileExpiresAt: String? = nil
    ) async throws -> (release: ReleaseRecord, artifact: ArtifactRecord) {
        try await insertTestRelease(
            env: env, appID: appID, version: version, kind: kind,
            fileName: fileName, contentType: contentType,
            profileType: kind == "ios-ipa" ? "adhoc" : nil,
            profileExpiresAt: profileExpiresAt,
            releaseNotes: "notes \(version)", storagePrefix: "webui"
        )
    }
    /// Invitation -> activation -> login -> install, through the same
    /// APIs the Web UI uses.
    @Test func testInvitationToInstallFlow() async throws {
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
            #expect((createdUser.status) == (.created), "\(createdUser.json)")
            ids.newUserID = createdUser.json["id"] as! Int
            let createdPage = try await testCall(
                client, .post, "/api/pages",
                json: ["app_id": androidApp.id, "name": "社内用", "user_ids": [ids.newUserID]],
                cookie: admin.cookie, csrf: admin.csrf
            )
            #expect((createdPage.status) == (.created), "\(createdPage.json)")
            ids.pageID = createdPage.json["id"] as! Int
        }

        // Activation link from the queued invitation mail.
        let collector = CollectingTransport()
        await MailSender(outbox: env.outbox, transport: collector, logger: env.logger).drainOnce()
        let invitation = await collector.sent.first { $0.recipient == "new@example.com" }
        let mail = try #require(invitation)
        let tokenStart = try #require(mail.body.range(of: "/activate/")?.upperBound)
        let rawToken = String(mail.body[tokenStart...].split(separator: "\n").first ?? "")

        try await app.test(.router) { client in
            let shell = try await testCall(client, .get, "/activate/\(rawToken)")
            #expect((shell.status) == (.ok))
            let begin = try await testCall(
                client, .post, "/auth/activate/\(rawToken)",
                json: ["password": "my-first-password"]
            )
            #expect((begin.status) == (.ok), "\(begin.json)")
            let otpauth = try #require(begin.json["otpauth_url"] as? String)
            let secretParam = try #require(
                otpauth.split(separator: "?").last?.split(separator: "&")
                    .first { $0.hasPrefix("secret=") })
            let secret = try #require(TOTP.base32Decode(String(secretParam.dropFirst("secret=".count))))
            let confirm = try await testCall(
                client, .post, "/auth/activate/\(rawToken)/confirm",
                json: ["code": TOTP.code(secret: secret, step: TOTP.step(for: Date()))]
            )
            #expect((confirm.status) == (.ok), "\(confirm.json)")
            #expect(((confirm.json["recovery_codes"] as? [String])?.count) == (10))

            // Login with the new password and the next TOTP step.
            let first = try await testCall(
                client, .post, "/auth/login",
                json: ["email": "new@example.com", "password": "my-first-password"]
            )
            #expect((first.status) == (.ok), "\(first.json)")
            let preAuth = testCookieHeader(
                first.cookies, names: [SessionRepository.preAuthCookieName]
            )
            let second = try await testCall(
                client, .post, "/auth/totp",
                json: ["code": TOTP.code(secret: secret, step: TOTP.step(for: Date()) + 1)],
                cookie: preAuth
            )
            #expect((second.status) == (.ok), "\(second.json)")
            let session = testCookieHeader(
                second.cookies, names: [SessionRepository.sessionCookieName]
            )

            // Home -> distribution page -> download (install).
            let home = try await testCall(client, .get, "/api/home", cookie: session)
            #expect(((home.json["pages"] as? [[String: Any]])?.count) == (1))
            let distribution = try await testCall(
                client, .get, "/api/distribution/\(ids.pageID)", cookie: session
            )
            #expect((distribution.status) == (.ok), "\(distribution.json)")
            let artifacts =
                (distribution.json["release"] as? [String: Any])?["artifacts"]
                as? [[String: Any]]
            let downloadURL = try #require(artifacts?.first?["download_url"] as? String)
            #expect((downloadURL) == ("/distribution/\(ids.pageID)/releases/\(release.release.id)/artifacts/\(release.artifact.id)"))
            let download = try await testCall(client, .get, downloadURL, cookie: session)
            #expect((download.status) == (.ok))
            #expect((download.header("x-accel-redirect")) != nil)
        }

        let events = try await env.db.query(
            "SELECT COUNT(*) AS c FROM install_events WHERE user_id = ? AND kind = 'file'",
            [.integer(ids.newUserID)]
        )
        #expect((Int(events.first?.column("c")?.integer ?? 0)) == (1))
    }
}

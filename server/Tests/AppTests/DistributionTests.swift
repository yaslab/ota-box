import Foundation
import HTTPTypes
import Hummingbird
import HummingbirdTesting
import SQLiteNIO
import Testing

@testable import App

@Suite struct DistributionTests {
    private func insertRelease(
        env: AppTestEnv, appID: Int, version: String,
        kind: String = "ios-ipa", fileName: String = "app.ipa",
        contentType: String = "application/octet-stream",
        profileType: String? = "adhoc",
        provisionedDevices: [String] = [],
        iconPath: String? = nil,
        status: String = "active",
        createdAt: String? = nil
    ) async throws -> (release: ReleaseRecord, artifact: ArtifactRecord) {
        try await insertTestRelease(
            env: env, appID: appID, version: version, kind: kind,
            fileName: fileName, contentType: contentType,
            profileType: profileType, provisionedDevices: provisionedDevices,
            iconPath: iconPath, status: status, createdAt: createdAt
        )
    }

    private func auditCount(env: AppTestEnv, action: String) async throws -> Int {
        let rows = try await env.db.query(
            "SELECT COUNT(*) AS c FROM audit_logs WHERE action = ?", [.text(action)]
        )
        return Int(rows.first?.column("c")?.integer ?? 0)
    }

    private func installEventCount(env: AppTestEnv, kind: String) async throws -> Int {
        let rows = try await env.db.query(
            "SELECT COUNT(*) AS c FROM install_events WHERE kind = ?", [.text(kind)]
        )
        return Int(rows.first?.column("c")?.integer ?? 0)
    }

    @Test func testPageCreationRequiresAdminAndValidReferences() async throws {
        let env = try await makeAppTestEnv()
        let app = makeTestApp(env)
        _ = try await seedTestUser(env: env, email: "admin@example.com", role: "admin")
        let tester = try await seedTestUser(env: env, email: "tester@example.com")
        let iosApp = try await AppRepository(db: env.db)
            .create(name: "My App", platform: "ios", bundleID: "com.example.testapp")
        let release = try await insertRelease(env: env, appID: iosApp.id, version: "1.0")

        try await app.test(.router) { client in
            let testerAuth = try await testLogin(client, email: "tester@example.com")
            let forbidden = try await testCall(
                client, .post, "/api/pages",
                json: ["app_id": iosApp.id, "name": "社内用"],
                cookie: testerAuth.cookie, csrf: testerAuth.csrf
            )
            #expect((forbidden.status) == (.forbidden))

            let admin = try await testLogin(client, email: "admin@example.com")
            let invalid = try await testCall(
                client, .post, "/api/pages",
                json: ["app_id": iosApp.id, "name": "社内用", "user_ids": [999_999]],
                cookie: admin.cookie, csrf: admin.csrf
            )
            #expect((invalid.status) == (.badRequest))

            let created = try await testCall(
                client, .post, "/api/pages",
                json: [
                    "app_id": iosApp.id, "name": "社内用",
                    "release_mode": "pinned", "pinned_release_id": release.release.id,
                    "user_ids": [tester.id, tester.id],
                ],
                cookie: admin.cookie, csrf: admin.csrf
            )
            #expect((created.status) == (.created), "\(created.json)")
            let pageID = created.json["id"] as? Int
            let pageToken = created.json["page_token"] as? String
            #expect((pageID) != nil)
            #expect((pageToken) != nil)
            #expect((created.json["page_url"] as? String) == ("https://ota.example.com/d/\(pageToken!)"))
            #expect((created.json["user_ids"] as? [Int]) == ([tester.id]))

        }
    }

    @Test func testPageTokenOnlyReturnedAtIssuanceAndAccessControl() async throws {
        let fixture = try await makeDistributionFixture()
        let env = fixture.env
        let app = makeTestApp(env)
        let tester = fixture.tester
        let iosApp = fixture.app
        let release = (release: fixture.release, artifact: fixture.artifact)

        try await app.test(.router) { client in
            let testerAuth = try await testLogin(client, email: "tester@example.com")
            let admin = try await testLogin(client, email: "admin@example.com")
            let created = try await testCall(
                client, .post, "/api/pages",
                json: [
                    "app_id": iosApp.id, "name": "社内用",
                    "release_mode": "pinned", "pinned_release_id": release.release.id,
                    "user_ids": [tester.id, tester.id],
                ],
                cookie: admin.cookie, csrf: admin.csrf
            )
            #expect((created.status) == (.created), "\(created.json)")
            let pageID = created.json["id"] as? Int
            let pageToken = created.json["page_token"] as? String
            #expect((pageID) != nil)
            #expect((pageToken) != nil)
            #expect((created.json["page_url"] as? String) == ("https://ota.example.com/d/\(pageToken!)"))
            #expect((created.json["user_ids"] as? [Int]) == ([tester.id]))

            // The token itself is only returned at issuance.
            let list = try await testCall(
                client, .get, "/api/pages?app_id=\(iosApp.id)", cookie: admin.cookie
            )
            #expect((list.jsonArray.count) == (1))
            #expect((list.jsonArray[0]["page_token"]) == nil)
            let detail = try await testCall(
                client, .get, "/api/pages/\(pageID!)", cookie: admin.cookie
            )
            #expect((detail.json["page_token"]) == nil)

            // The allowed tester can read the distribution data; after
            // removing the tester from the page they cannot.
            let distribution = try await testCall(
                client, .get, "/api/distribution-pages/\(pageToken!)",
                cookie: testerAuth.cookie
            )
            #expect((distribution.status) == (.ok), "\(distribution.json)")
            let updated = try await testCall(
                client, .patch, "/api/pages/\(pageID!)",
                json: ["name": "顧客確認用", "user_ids": [Int]()],
                cookie: admin.cookie, csrf: admin.csrf
            )
            #expect((updated.status) == (.ok), "\(updated.json)")
            #expect((updated.json["name"] as? String) == ("顧客確認用"))
            let denied = try await testCall(
                client, .get, "/api/distribution-pages/\(pageToken!)",
                cookie: testerAuth.cookie
            )
            #expect((denied.status) == (.forbidden))

            // Admins may view every page even when not listed.
            let adminView = try await testCall(
                client, .get, "/api/distribution-pages/\(pageToken!)",
                cookie: admin.cookie
            )
            #expect((adminView.status) == (.ok))

        }
        // The PATCH above is recorded in the audit log.
        let updatedCount = try await auditCount(env: env, action: "distribution_page.updated")
        #expect((updatedCount) == (1))
    }

    @Test func testPageTokenRotationAndRevocation() async throws {
        let fixture = try await makeDistributionFixture()
        let env = fixture.env
        let app = makeTestApp(env)
        let tester = fixture.tester
        let iosApp = fixture.app
        let release = (release: fixture.release, artifact: fixture.artifact)

        try await app.test(.router) { client in
            let admin = try await testLogin(client, email: "admin@example.com")
            let created = try await testCall(
                client, .post, "/api/pages",
                json: [
                    "app_id": iosApp.id, "name": "社内用",
                    "release_mode": "pinned", "pinned_release_id": release.release.id,
                    "user_ids": [tester.id],
                ],
                cookie: admin.cookie, csrf: admin.csrf
            )
            #expect((created.status) == (.created), "\(created.json)")
            let pageID = created.json["id"] as? Int
            let pageToken = created.json["page_token"] as? String

            // Rotation: the old token stops working, the new one works.
            let rotated = try await testCall(
                client, .post, "/api/pages/\(pageID!)/rotate-token",
                cookie: admin.cookie, csrf: admin.csrf
            )
            #expect((rotated.status) == (.ok), "\(rotated.json)")
            let newToken = rotated.json["page_token"] as? String
            #expect((newToken) != nil)
            #expect((newToken) != (pageToken))
            let oldView = try await testCall(
                client, .get, "/api/distribution-pages/\(pageToken!)",
                cookie: admin.cookie
            )
            #expect((oldView.status) == (.notFound))
            let newView = try await testCall(
                client, .get, "/api/distribution-pages/\(newToken!)",
                cookie: admin.cookie
            )
            #expect((newView.status) == (.ok))

            // Revocation is idempotent and blocks further changes.
            let revoked = try await testCall(
                client, .post, "/api/pages/\(pageID!)/revoke",
                cookie: admin.cookie, csrf: admin.csrf
            )
            #expect((revoked.json["status"] as? String) == ("revoked"))
            let revokedAgain = try await testCall(
                client, .post, "/api/pages/\(pageID!)/revoke",
                cookie: admin.cookie, csrf: admin.csrf
            )
            #expect((revokedAgain.status) == (.ok))
            let gone = try await testCall(
                client, .get, "/api/distribution-pages/\(newToken!)",
                cookie: admin.cookie
            )
            #expect((gone.status) == (.gone))
            let patchRevoked = try await testCall(
                client, .patch, "/api/pages/\(pageID!)",
                json: ["name": "x"], cookie: admin.cookie, csrf: admin.csrf
            )
            #expect((patchRevoked.status) == (.conflict))
            let rotateRevoked = try await testCall(
                client, .post, "/api/pages/\(pageID!)/rotate-token",
                cookie: admin.cookie, csrf: admin.csrf
            )
            #expect((rotateRevoked.status) == (.conflict))
        }
        let createdCount = try await auditCount(env: env, action: "distribution_page.created")
        let updatedCount = try await auditCount(env: env, action: "distribution_page.updated")
        let rotatedCount = try await auditCount(env: env, action: "distribution_page.token_rotated")
        let revokedCount = try await auditCount(env: env, action: "distribution_page.revoked")
        #expect((createdCount) == (1))
        #expect((updatedCount) == (0))
        #expect((rotatedCount) == (1))
        #expect((revokedCount) == (1))
    }

    @Test func testIOSDistributionDataAndManifest() async throws {
        // No extracted icon: icon.png must still answer 200 with the
        // fallback image, and the manifest must still list the images.
        let fixture = try await makeDistributionFixture(
            appName: "My & App", version: "2.0",
            provisionedDevices: ["00008110-000A1B2C3D4E5F60"]
        )
        let env = fixture.env
        let app = makeTestApp(env)
        let tester = fixture.tester
        let iosApp = fixture.app
        let release = (release: fixture.release, artifact: fixture.artifact)
        _ = try await DeviceRepository(db: env.db).register(
            userID: tester.id, udid: "00008110-000a1b2c3d4e5f60",
            product: "iPhone16,1", osVersion: "18.0"
        )

        try await app.test(.router) { client in
            let admin = try await testLogin(client, email: "admin@example.com")
            let created = try await testCall(
                client, .post, "/api/pages",
                json: ["app_id": iosApp.id, "name": "社内用", "user_ids": [tester.id]],
                cookie: admin.cookie, csrf: admin.csrf
            )
            let pageToken = created.json["page_token"] as! String

            let testerAuth = try await testLogin(client, email: "tester@example.com")
            let distribution = try await testCall(
                client, .get, "/api/distribution-pages/\(pageToken)",
                cookie: testerAuth.cookie
            )
            #expect((distribution.status) == (.ok), "\(distribution.json)")
            let releaseJSON = distribution.json["release"] as? [String: Any]
            #expect((releaseJSON?["id"] as? Int) == (release.release.id))
            #expect((releaseJSON?["version"] as? String) == ("2.0"))
            #expect((releaseJSON?["download_available"] as? Bool) == (true))
            #expect((distribution.json["icon_url"] as? String) == ("/d/\(pageToken)/releases/\(release.release.id)/icon.png"))
            let compatibility = distribution.json["device_compatibility"] as? [String: Any]
            #expect((compatibility?["status"] as? String) == ("included"))
            let devices = compatibility?["devices"] as? [[String: Any]]
            #expect((devices?.first?["included"] as? Bool) == (true))
            #expect((devices?.first?["udid"]) == nil)

            let artifacts = releaseJSON?["artifacts"] as? [[String: Any]]
            let manifestURL = artifacts?.first?["manifest_url"] as? String
            let installURL = artifacts?.first?["install_url"] as? String
            #expect((manifestURL) != nil)
            #expect(installURL?.hasPrefix("itms-services://?action=download-manifest&url=") ?? false)
            #expect((artifacts?.first?["download_url"]) == nil)

            // The manifest is fetched without a session, as iOS does.
            let manifestPath = String(manifestURL!.dropFirst("https://ota.example.com".count))
            let manifest = try await testCall(client, .get, manifestPath)
            #expect((manifest.status) == (.ok))
            #expect((manifest.header("Content-Type")) == ("text/xml; charset=utf-8"))
            let plist = String(decoding: manifest.data, as: UTF8.self)
            #expect(plist.contains("<string>com.example.testapp</string>"), "\(plist)")
            #expect(plist.contains("<string>2.0</string>"), "\(plist)")
            #expect(plist.contains("<string>My &amp; App</string>"), "\(plist)")
            #expect(plist.contains("/app.ipa</string>"), "\(plist)")
            #expect((plist.components(separatedBy: "/icon.png</string>").count - 1) == (2), "\(plist)")
            #expect(plist.contains("display-image"), "\(plist)")
            #expect(plist.contains("full-size-image"), "\(plist)")

        }
    }

    @Test func testIOSDownloadTokenIconIPAAndRevocation() async throws {
        // No extracted icon: icon.png must still answer 200 with the
        // fallback image.
        let fixture = try await makeDistributionFixture(
            appName: "My & App", version: "2.0"
        )
        let env = fixture.env
        let app = makeTestApp(env)
        let tester = fixture.tester
        let iosApp = fixture.app
        let release = (release: fixture.release, artifact: fixture.artifact)

        try await app.test(.router) { client in
            let admin = try await testLogin(client, email: "admin@example.com")
            let created = try await testCall(
                client, .post, "/api/pages",
                json: ["app_id": iosApp.id, "name": "社内用", "user_ids": [tester.id]],
                cookie: admin.cookie, csrf: admin.csrf
            )
            let pageToken = created.json["page_token"] as! String
            let pageID = created.json["id"] as! Int

            let testerAuth = try await testLogin(client, email: "tester@example.com")
            // Only the manifest URL is needed here; the distribution
            // data and manifest contents are checked in
            // testIOSDistributionDataAndManifest.
            let distribution = try await testCall(
                client, .get, "/api/distribution-pages/\(pageToken)",
                cookie: testerAuth.cookie
            )
            let artifacts =
                (distribution.json["release"] as? [String: Any])?["artifacts"]
                as? [[String: Any]]
            let manifestURL = artifacts?.first?["manifest_url"] as? String
            #expect((manifestURL) != nil)
            let manifestPath = String(manifestURL!.dropFirst("https://ota.example.com".count))
            let manifest = try await testCall(client, .get, manifestPath)
            #expect((manifest.status) == (.ok))

            let downloadToken =
                manifestPath
                .split(separator: "/")[1]
            let icon = try await testCall(client, .get, "/i/\(downloadToken)/icon.png")
            #expect((icon.status) == (.ok))
            #expect((icon.header("Content-Type")) == ("image/png"))
            #expect((Array(icon.data.prefix(8))) == ([137, 80, 78, 71, 13, 10, 26, 10]))
            let ihdr = pngChunks(icon.data).first { $0.type == "IHDR" }
            #expect((ihdr) != nil)
            let width = ihdr!.data.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).bigEndian }
            #expect((width) == (512))

            // The session icon endpoint also falls back instead of 404.
            let sessionIcon = try await testCall(
                client, .get,
                "/d/\(pageToken)/releases/\(release.release.id)/icon.png",
                cookie: testerAuth.cookie
            )
            #expect((sessionIcon.status) == (.ok))
            #expect((sessionIcon.data) == (icon.data))

            // IPA delivery is handed to Caddy with the accel header.
            let ipa = try await testCall(client, .get, "/i/\(downloadToken)/app.ipa")
            #expect((ipa.status) == (.ok))
            #expect((ipa.header("Content-Type")) == ("application/octet-stream"))
            #expect((ipa.header("X-Accel-Redirect")) == ("/" + release.artifact.storagePath))
            #expect(ipa.header("Content-Disposition")?.contains("app.ipa") ?? false)

            // A tampered token is rejected.
            let tampered = try await testCall(
                client, .get, "/i/\(downloadToken)x/manifest.plist"
            )
            #expect((tampered.status) == (.unauthorized))

            // Revoking the page rejects already-issued download tokens.
            _ = try await testCall(
                client, .post, "/api/pages/\(pageID)/revoke",
                cookie: admin.cookie, csrf: admin.csrf
            )
            let afterRevoke = try await testCall(client, .get, manifestPath)
            #expect((afterRevoke.status) == (.gone))
            let iconAfterRevoke = try await testCall(
                client, .get, "/i/\(downloadToken)/icon.png"
            )
            #expect((iconAfterRevoke.status) == (.gone))
        }
        let manifestEvents = try await installEventCount(env: env, kind: "manifest")
        let fileEvents = try await installEventCount(env: env, kind: "file")
        #expect((manifestEvents) == (1))
        #expect((fileEvents) == (1))
        let rows = try await env.db.query("SELECT user_id FROM install_events ORDER BY id")
        #expect((rows.map { Int($0.column("user_id")?.integer ?? 0) }) == ([tester.id, tester.id]))
    }

    @Test func testLatestAndPinnedReleaseResolution() async throws {
        let env = try await makeAppTestEnv()
        let app = makeTestApp(env)
        _ = try await seedTestUser(env: env, email: "admin@example.com", role: "admin")
        let tester = try await seedTestUser(env: env, email: "tester@example.com")
        let iosApp = try await AppRepository(db: env.db)
            .create(name: "App", platform: "ios", bundleID: "com.example.testapp")
        let old = try await insertRelease(
            env: env, appID: iosApp.id, version: "1.0",
            createdAt: "2026-01-01T00:00:00Z"
        )
        let newest = try await insertRelease(
            env: env, appID: iosApp.id, version: "2.0",
            createdAt: "2026-02-01T00:00:00Z"
        )

        try await app.test(.router) { client in
            let admin = try await testLogin(client, email: "admin@example.com")
            let latestPage = try await testCall(
                client, .post, "/api/pages",
                json: ["app_id": iosApp.id, "name": "latest", "user_ids": [tester.id]],
                cookie: admin.cookie, csrf: admin.csrf
            )
            let pinnedPage = try await testCall(
                client, .post, "/api/pages",
                json: [
                    "app_id": iosApp.id, "name": "pinned",
                    "pinned_release_id": old.release.id, "user_ids": [tester.id],
                ],
                cookie: admin.cookie, csrf: admin.csrf
            )
            let testerAuth = try await testLogin(client, email: "tester@example.com")
            let latest = try await testCall(
                client, .get,
                "/api/distribution-pages/\(latestPage.json["page_token"] as! String)",
                cookie: testerAuth.cookie
            )
            #expect(((latest.json["release"] as? [String: Any])?["id"] as? Int) == (newest.release.id))
            let pinned = try await testCall(
                client, .get,
                "/api/distribution-pages/\(pinnedPage.json["page_token"] as! String)",
                cookie: testerAuth.cookie
            )
            #expect(((pinned.json["release"] as? [String: Any])?["id"] as? Int) == (old.release.id))
        }
    }

    @Test func testAndroidSessionDownloadAndFallbackAsset() async throws {
        let env = try await makeAppTestEnv()
        let app = makeTestApp(env)
        _ = try await seedTestUser(env: env, email: "admin@example.com", role: "admin")
        let tester = try await seedTestUser(env: env, email: "tester@example.com")
        let androidApp = try await AppRepository(db: env.db)
            .create(name: "Android App", platform: "android", bundleID: "com.example.androidapp")
        let release = try await insertRelease(
            env: env, appID: androidApp.id, version: "1.2.3",
            kind: "android-apk", fileName: "app.apk",
            contentType: "application/vnd.android.package-archive",
            profileType: nil
        )

        try await app.test(.router) { client in
            let admin = try await testLogin(client, email: "admin@example.com")
            let created = try await testCall(
                client, .post, "/api/pages",
                json: ["app_id": androidApp.id, "name": "社内用", "user_ids": [tester.id]],
                cookie: admin.cookie, csrf: admin.csrf
            )
            let pageToken = created.json["page_token"] as! String
            let testerAuth = try await testLogin(client, email: "tester@example.com")
            let distribution = try await testCall(
                client, .get, "/api/distribution-pages/\(pageToken)",
                cookie: testerAuth.cookie
            )
            let artifacts =
                (distribution.json["release"] as? [String: Any])?["artifacts"]
                as? [[String: Any]]
            let downloadURL = artifacts?.first?["download_url"] as? String
            #expect((downloadURL) == ("/d/\(pageToken)/releases/\(release.release.id)/artifacts/\(release.artifact.id)"))
            #expect(((distribution.json["device_compatibility"] as? [String: Any])?["status"] as? String) == ("not_applicable"))

            let anonymous = try await testCall(client, .get, downloadURL!)
            #expect((anonymous.status) == (.unauthorized))

            let download = try await testCall(
                client, .get, downloadURL!, cookie: testerAuth.cookie
            )
            #expect((download.status) == (.ok))
            #expect((download.header("Content-Type")) == ("application/vnd.android.package-archive"))
            #expect((download.header("X-Accel-Redirect")) == ("/" + release.artifact.storagePath))

            // A Range continuation is part of the same download and is
            // not recorded as another install event.
            var rangeHeaders: HTTPFields = [:]
            rangeHeaders.append(HTTPField(name: .range, value: "bytes=100-"))
            _ = try await testCall(
                client, .get, downloadURL!, cookie: testerAuth.cookie,
                extraHeaders: rangeHeaders
            )

            // Desktop-style fallback: no extracted icon, still 200.
            let icon = try await testCall(
                client, .get,
                "/d/\(pageToken)/releases/\(release.release.id)/icon.png",
                cookie: testerAuth.cookie
            )
            #expect((icon.status) == (.ok))
            #expect((icon.header("Content-Type")) == ("image/png"))

            let fallback = try await testCall(client, .get, "/assets/fallback-icon.png")
            #expect((fallback.status) == (.ok))
            #expect((fallback.data) == (icon.data))
        }

        let fileEvents = try await installEventCount(env: env, kind: "file")
        #expect((fileEvents) == (1))
    }

    @Test func testDownloadTokenStateChecks() async throws {
        let env = try await makeAppTestEnv()
        let tester = try await seedTestUser(env: env, email: "tester@example.com")
        let iosApp = try await AppRepository(db: env.db)
            .create(name: "App", platform: "ios", bundleID: "com.example.testapp")
        let release = try await insertRelease(env: env, appID: iosApp.id, version: "1.0")
        let page = try await DistributionPageRepository(db: env.db).create(
            appID: iosApp.id, name: "社内用",
            accessTokenHash: CryptoHelpers.sha256Hex("page-token"),
            expiresAt: nil, releaseMode: "latest", pinnedReleaseID: nil,
            userIDs: [tester.id]
        )

        // Round trip, expiry, and tampering at the token level.
        let token = try DownloadToken.issue(
            userID: tester.id, pageID: page.id, releaseID: release.release.id,
            keys: env.keys
        )
        let verified = DownloadToken.verify(token, keys: env.keys)
        #expect((verified?.userID) == (tester.id))
        #expect((verified?.pageID) == (page.id))
        #expect((verified?.releaseID) == (release.release.id))
        #expect(
            (DownloadToken.verify(
                token, keys: env.keys, now: Date().addingTimeInterval(25 * 3600)
            )) == nil)
        #expect((DownloadToken.verify(token + "x", keys: env.keys)) == nil)
        #expect((DownloadToken.verify("not-a-token", keys: env.keys)) == nil)

        // Removing the user's page access rejects the issued token.
        let app = makeTestApp(env)
        try await app.test(.router) { client in
            let ok = try await testCall(client, .get, "/i/\(token)/manifest.plist")
            #expect((ok.status) == (.ok))
            try await env.db.execute(
                "DELETE FROM distribution_page_users WHERE page_id = ?",
                [.integer(page.id)]
            )
            let denied = try await testCall(client, .get, "/i/\(token)/manifest.plist")
            #expect((denied.status) == (.forbidden))

            // Disabling the user also rejects it.
            try await env.db.execute(
                "INSERT INTO distribution_page_users (page_id, user_id) VALUES (?, ?)",
                [.integer(page.id), .integer(tester.id)]
            )
            try await UserRepository(db: env.db).updateProfile(
                userID: tester.id, name: nil, email: nil, role: nil, status: "disabled"
            )
            let disabled = try await testCall(client, .get, "/i/\(token)/manifest.plist")
            #expect((disabled.status) == (.forbidden))
        }
    }

    @Test func testExpiredPageAndDeviceCompatibilityStates() async throws {
        let env = try await makeAppTestEnv()
        let tester = try await seedTestUser(env: env, email: "tester@example.com")
        let iosApp = try await AppRepository(db: env.db)
            .create(name: "App", platform: "ios", bundleID: "com.example.testapp")
        let adhoc = try await insertRelease(
            env: env, appID: iosApp.id, version: "1.0",
            provisionedDevices: ["00008110-000A1B2C3D4E5F60"]
        )
        let inhouse = try await insertRelease(
            env: env, appID: iosApp.id, version: "2.0", profileType: "inhouse"
        )

        // No registered devices yet.
        var compatibility = try await DeviceCompatibilityChecker.check(
            db: env.db, userID: tester.id, app: iosApp, artifact: adhoc.artifact
        )
        #expect((compatibility.status) == ("no_devices"))

        _ = try await DeviceRepository(db: env.db).register(
            userID: tester.id, udid: "00008110-1111111111111111",
            product: nil, osVersion: nil
        )
        compatibility = try await DeviceCompatibilityChecker.check(
            db: env.db, userID: tester.id, app: iosApp, artifact: adhoc.artifact
        )
        #expect((compatibility.status) == ("not_included"))
        #expect((compatibility.devices.first?.included) == (false))

        compatibility = try await DeviceCompatibilityChecker.check(
            db: env.db, userID: tester.id, app: iosApp, artifact: inhouse.artifact
        )
        #expect((compatibility.status) == ("unlimited"))
        #expect((compatibility.devices.first?.included) == (true))

        // An expired page answers 410 and rejects download tokens.
        let expired = Timestamp.format(Date().addingTimeInterval(-3600))
        let page = try await DistributionPageRepository(db: env.db).create(
            appID: iosApp.id, name: "期限切れ",
            accessTokenHash: CryptoHelpers.sha256Hex("expired-page-token"),
            expiresAt: expired, releaseMode: "latest", pinnedReleaseID: nil,
            userIDs: [tester.id]
        )
        let token = try DownloadToken.issue(
            userID: tester.id, pageID: page.id, releaseID: adhoc.release.id,
            keys: env.keys
        )
        let app = makeTestApp(env)
        try await app.test(.router) { client in
            let auth = try await testLogin(client, email: "tester@example.com")
            let distribution = try await testCall(
                client, .get, "/api/distribution-pages/expired-page-token",
                cookie: auth.cookie
            )
            #expect((distribution.status) == (.gone))
            let manifest = try await testCall(client, .get, "/i/\(token)/manifest.plist")
            #expect((manifest.status) == (.gone))
        }
    }

    /// The "releases this page may hand out" rule (docs/spec.md §6.2):
    /// a pinned page only its pinned release, a latest page any active
    /// release of the app. Applies to session downloads and icons;
    /// icons answer the fallback image instead of 404.
    @Test func testPinnedPageRejectsOtherReleaseAndIconRules() async throws {
        let env = try await makeAppTestEnv()
        let app = makeTestApp(env)
        _ = try await seedTestUser(env: env, email: "admin@example.com", role: "admin")
        let tester = try await seedTestUser(env: env, email: "tester@example.com")
        _ = try await seedTestUser(env: env, email: "other@example.com")
        let androidApp = try await AppRepository(db: env.db)
            .create(name: "Android App", platform: "android", bundleID: "com.example.androidapp")
        let otherApp = try await AppRepository(db: env.db)
            .create(name: "Other App", platform: "android", bundleID: "com.example.otherapp")
        let v1 = try await insertRelease(
            env: env, appID: androidApp.id, version: "1.0",
            kind: "android-apk", fileName: "app.apk", profileType: nil,
            iconPath: "\(androidApp.id)/icon-v1/icon.png",
            createdAt: "2026-01-01T00:00:00Z"
        )
        let v2 = try await insertRelease(
            env: env, appID: androidApp.id, version: "2.0",
            kind: "android-apk", fileName: "app.apk", profileType: nil,
            iconPath: "\(androidApp.id)/icon-v2/icon.png",
            createdAt: "2026-02-01T00:00:00Z"
        )
        let other = try await insertRelease(
            env: env, appID: otherApp.id, version: "1.0",
            kind: "android-apk", fileName: "app.apk", profileType: nil,
            iconPath: "\(otherApp.id)/icon-other/icon.png"
        )

        try await app.test(.router) { client in
            let admin = try await testLogin(client, email: "admin@example.com")
            let pinnedPage = try await testCall(
                client, .post, "/api/pages",
                json: [
                    "app_id": androidApp.id, "name": "pinned",
                    "pinned_release_id": v1.release.id, "user_ids": [tester.id],
                ],
                cookie: admin.cookie, csrf: admin.csrf
            )
            let pinnedToken = pinnedPage.json["page_token"] as! String
            let latestPage = try await testCall(
                client, .post, "/api/pages",
                json: ["app_id": androidApp.id, "name": "latest", "user_ids": [tester.id]],
                cookie: admin.cookie, csrf: admin.csrf
            )
            let latestToken = latestPage.json["page_token"] as! String
            let testerAuth = try await testLogin(client, email: "tester@example.com")

            func download(_ pageToken: String, _ release: ReleaseRecord, _ artifact: ArtifactRecord) async throws -> TestHTTPResult {
                try await testCall(
                    client, .get,
                    "/d/\(pageToken)/releases/\(release.id)/artifacts/\(artifact.id)",
                    cookie: testerAuth.cookie
                )
            }

            // Pinned page: only the pinned release, even though v2 is
            // an active release of the same app.
            let pinnedOwn = try await download(pinnedToken, v1.release, v1.artifact)
            #expect((pinnedOwn.status) == (.ok))
            let pinnedOther = try await download(pinnedToken, v2.release, v2.artifact)
            #expect((pinnedOther.status) == (.notFound))

            // Latest page: any active release of the app, including
            // one that is no longer the newest.
            let latestOld = try await download(latestToken, v1.release, v1.artifact)
            #expect((latestOld.status) == (.ok))
            let latestNew = try await download(latestToken, v2.release, v2.artifact)
            #expect((latestNew.status) == (.ok))

            // Another app's release is never handed out.
            let otherAppDownload = try await download(latestToken, other.release, other.artifact)
            #expect((otherAppDownload.status) == (.notFound))

            let fallback = try await testCall(client, .get, "/assets/fallback-icon.png")
            func icon(_ pageToken: String, _ releaseID: Int) async throws -> TestHTTPResult {
                try await testCall(
                    client, .get, "/d/\(pageToken)/releases/\(releaseID)/icon.png",
                    cookie: testerAuth.cookie
                )
            }

            // Pinned page icon: the pinned release's icon; another
            // release gets the fallback image, not a 404.
            let pinnedIcon = try await icon(pinnedToken, v1.release.id)
            #expect((pinnedIcon.status) == (.ok))
            #expect((pinnedIcon.header("X-Accel-Redirect")) == ("/\(androidApp.id)/icon-v1/icon.png"))
            let pinnedOtherIcon = try await icon(pinnedToken, v2.release.id)
            #expect((pinnedOtherIcon.status) == (.ok))
            #expect((pinnedOtherIcon.data) == (fallback.data))

            // Latest page icon: an older active release's icon URL
            // keeps working after a newer release was uploaded.
            let latestOldIcon = try await icon(latestToken, v1.release.id)
            #expect((latestOldIcon.status) == (.ok))
            #expect((latestOldIcon.header("X-Accel-Redirect")) == ("/\(androidApp.id)/icon-v1/icon.png"))
            let otherAppIcon = try await icon(latestToken, other.release.id)
            #expect((otherAppIcon.status) == (.ok))
            #expect((otherAppIcon.data) == (fallback.data))
            let missingIcon = try await icon(latestToken, 999_999)
            #expect((missingIcon.status) == (.ok))
            #expect((missingIcon.data) == (fallback.data))

            // A user without view permission gets 403 on the
            // download and icon routes too, not only on the data.
            let otherAuth = try await testLogin(client, email: "other@example.com")
            let deniedDownload = try await testCall(
                client, .get,
                "/d/\(pinnedToken)/releases/\(v1.release.id)/artifacts/\(v1.artifact.id)",
                cookie: otherAuth.cookie
            )
            #expect((deniedDownload.status) == (.forbidden))
            let deniedIcon = try await testCall(
                client, .get,
                "/d/\(pinnedToken)/releases/\(v1.release.id)/icon.png",
                cookie: otherAuth.cookie
            )
            #expect((deniedIcon.status) == (.forbidden))

            // After revocation the download and icon routes answer
            // 410 as well.
            _ = try await testCall(
                client, .post, "/api/pages/\(pinnedPage.json["id"] as! Int)/revoke",
                cookie: admin.cookie, csrf: admin.csrf
            )
            let goneDownload = try await download(pinnedToken, v1.release, v1.artifact)
            #expect((goneDownload.status) == (.gone))
            let goneIcon = try await icon(pinnedToken, v1.release.id)
            #expect((goneIcon.status) == (.gone))
        }
    }

    @Test func testSessionDownloadRejectsIOSInactiveAndOtherApp() async throws {
        let env = try await makeAppTestEnv()
        let app = makeTestApp(env)
        _ = try await seedTestUser(env: env, email: "admin@example.com", role: "admin")
        let tester = try await seedTestUser(env: env, email: "tester@example.com")
        let iosApp = try await AppRepository(db: env.db)
            .create(name: "iOS App", platform: "ios", bundleID: "com.example.testapp")
        let iosRelease = try await insertRelease(env: env, appID: iosApp.id, version: "1.0")
        let androidApp = try await AppRepository(db: env.db)
            .create(name: "Android App", platform: "android", bundleID: "com.example.androidapp")
        let disabled = try await insertRelease(
            env: env, appID: androidApp.id, version: "1.0",
            kind: "android-apk", fileName: "app.apk", profileType: nil,
            status: "disabled"
        )

        try await app.test(.router) { client in
            let admin = try await testLogin(client, email: "admin@example.com")
            let iosPage = try await testCall(
                client, .post, "/api/pages",
                json: ["app_id": iosApp.id, "name": "ios", "user_ids": [tester.id]],
                cookie: admin.cookie, csrf: admin.csrf
            )
            let androidPage = try await testCall(
                client, .post, "/api/pages",
                json: ["app_id": androidApp.id, "name": "android", "user_ids": [tester.id]],
                cookie: admin.cookie, csrf: admin.csrf
            )
            let testerAuth = try await testLogin(client, email: "tester@example.com")

            // iOS files are not served on the session path.
            let iosDownload = try await testCall(
                client, .get,
                "/d/\(iosPage.json["page_token"] as! String)/releases/\(iosRelease.release.id)/artifacts/\(iosRelease.artifact.id)",
                cookie: testerAuth.cookie
            )
            #expect((iosDownload.status) == (.notFound))

            // An inactive release of the page's app is a 409.
            let inactive = try await testCall(
                client, .get,
                "/d/\(androidPage.json["page_token"] as! String)/releases/\(disabled.release.id)/artifacts/\(disabled.artifact.id)",
                cookie: testerAuth.cookie
            )
            #expect((inactive.status) == (.conflict))

            // Another app's release ID on this page is a 404.
            let otherApp = try await testCall(
                client, .get,
                "/d/\(androidPage.json["page_token"] as! String)/releases/\(iosRelease.release.id)/artifacts/\(iosRelease.artifact.id)",
                cookie: testerAuth.cookie
            )
            #expect((otherApp.status) == (.notFound))
        }
    }

    /// A disabled pinned release: download-unavailable with no token
    /// issued, issued tokens rejected. Also covers that re-pinning
    /// does not invalidate an issued token.
    @Test func testDisabledPinnedReleaseIsDownloadUnavailable() async throws {
        let env = try await makeAppTestEnv()
        let app = makeTestApp(env)
        _ = try await seedTestUser(env: env, email: "admin@example.com", role: "admin")
        let tester = try await seedTestUser(env: env, email: "tester@example.com")
        let iosApp = try await AppRepository(db: env.db)
            .create(name: "App", platform: "ios", bundleID: "com.example.testapp")
        let v1 = try await insertRelease(
            env: env, appID: iosApp.id, version: "1.0",
            createdAt: "2026-01-01T00:00:00Z"
        )
        let v2 = try await insertRelease(
            env: env, appID: iosApp.id, version: "2.0",
            createdAt: "2026-02-01T00:00:00Z"
        )

        try await app.test(.router) { client in
            let admin = try await testLogin(client, email: "admin@example.com")
            let created = try await testCall(
                client, .post, "/api/pages",
                json: [
                    "app_id": iosApp.id, "name": "pinned",
                    "pinned_release_id": v1.release.id, "user_ids": [tester.id],
                ],
                cookie: admin.cookie, csrf: admin.csrf
            )
            let pageID = created.json["id"] as! Int
            let pageToken = created.json["page_token"] as! String
            let testerAuth = try await testLogin(client, email: "tester@example.com")

            let distribution = try await testCall(
                client, .get, "/api/distribution-pages/\(pageToken)",
                cookie: testerAuth.cookie
            )
            let artifacts =
                (distribution.json["release"] as? [String: Any])?["artifacts"]
                as? [[String: Any]]
            let manifestURL = artifacts?.first?["manifest_url"] as? String
            #expect((manifestURL) != nil)
            let manifestPath = String(manifestURL!.dropFirst("https://ota.example.com".count))

            // Re-pinning does not invalidate the issued token: it
            // stays valid for the old release until it expires.
            let repinned = try await testCall(
                client, .patch, "/api/pages/\(pageID)",
                json: ["pinned_release_id": v2.release.id],
                cookie: admin.cookie, csrf: admin.csrf
            )
            #expect((repinned.status) == (.ok), "\(repinned.json)")
            let oldTokenManifest = try await testCall(client, .get, manifestPath)
            #expect((oldTokenManifest.status) == (.ok))

            // Pin back to v1, then disable v1.
            _ = try await testCall(
                client, .patch, "/api/pages/\(pageID)",
                json: ["pinned_release_id": v1.release.id],
                cookie: admin.cookie, csrf: admin.csrf
            )
            try await env.db.execute(
                "UPDATE releases SET status = 'disabled' WHERE id = ?",
                [.integer(v1.release.id)]
            )

            // Download-unavailable, and no download token is issued.
            let unavailable = try await testCall(
                client, .get, "/api/distribution-pages/\(pageToken)",
                cookie: testerAuth.cookie
            )
            #expect((unavailable.status) == (.ok), "\(unavailable.json)")
            let releaseJSON = unavailable.json["release"] as? [String: Any]
            #expect((releaseJSON?["id"] as? Int) == (v1.release.id))
            #expect((releaseJSON?["download_available"] as? Bool) == (false))
            let unavailableArtifacts = releaseJSON?["artifacts"] as? [[String: Any]]
            #expect((unavailableArtifacts?.first?["manifest_url"]) == nil)
            #expect((unavailableArtifacts?.first?["install_url"]) == nil)
            #expect((unavailableArtifacts?.first?["download_url"]) == nil)

            // The previously issued token is now rejected.
            let afterDisable = try await testCall(client, .get, manifestPath)
            #expect((afterDisable.status) == (.forbidden))

        }
    }

    @Test func testPagePatchValidationWithDisabledPinnedRelease() async throws {
        let env = try await makeAppTestEnv()
        let app = makeTestApp(env)
        _ = try await seedTestUser(env: env, email: "admin@example.com", role: "admin")
        let tester = try await seedTestUser(env: env, email: "tester@example.com")
        let iosApp = try await AppRepository(db: env.db)
            .create(name: "App", platform: "ios", bundleID: "com.example.testapp")
        let otherApp = try await AppRepository(db: env.db)
            .create(name: "Other", platform: "ios", bundleID: "com.example.otherapp")
        let v1 = try await insertRelease(
            env: env, appID: iosApp.id, version: "1.0",
            createdAt: "2026-01-01T00:00:00Z"
        )
        let v2 = try await insertRelease(
            env: env, appID: iosApp.id, version: "2.0",
            createdAt: "2026-02-01T00:00:00Z"
        )
        let other = try await insertRelease(env: env, appID: otherApp.id, version: "1.0")

        try await app.test(.router) { client in
            let admin = try await testLogin(client, email: "admin@example.com")
            let created = try await testCall(
                client, .post, "/api/pages",
                json: [
                    "app_id": iosApp.id, "name": "pinned",
                    "pinned_release_id": v1.release.id, "user_ids": [tester.id],
                ],
                cookie: admin.cookie, csrf: admin.csrf
            )
            let pageID = created.json["id"] as! Int
            let pageToken = created.json["page_token"] as! String
            let testerAuth = try await testLogin(client, email: "tester@example.com")

            // Disable the pinned release; PATCH validation below is
            // about editing the page in that state. (Re-pinning and
            // issued-token behaviour are checked in
            // testDisabledPinnedReleaseIsDownloadUnavailable.)
            try await env.db.execute(
                "UPDATE releases SET status = 'disabled' WHERE id = ?",
                [.integer(v1.release.id)]
            )

            // Name / viewers only: still editable even though the
            // pinned release is disabled.
            let renamed = try await testCall(
                client, .patch, "/api/pages/\(pageID)",
                json: ["name": "顧客確認用", "user_ids": [tester.id]],
                cookie: admin.cookie, csrf: admin.csrf
            )
            #expect((renamed.status) == (.ok), "\(renamed.json)")
            #expect((renamed.json["name"] as? String) == ("顧客確認用"))
            #expect((renamed.json["pinned_release_id"] as? Int) == (v1.release.id))

            // PATCH validation.
            let contradictory = try await testCall(
                client, .patch, "/api/pages/\(pageID)",
                json: ["release_mode": "latest", "pinned_release_id": v2.release.id],
                cookie: admin.cookie, csrf: admin.csrf
            )
            #expect((contradictory.status) == (.badRequest))
            let pastExpiry = try await testCall(
                client, .patch, "/api/pages/\(pageID)",
                json: ["expires_at": "2020-01-01T00:00:00Z"],
                cookie: admin.cookie, csrf: admin.csrf
            )
            #expect((pastExpiry.status) == (.badRequest))
            let otherAppPin = try await testCall(
                client, .patch, "/api/pages/\(pageID)",
                json: ["pinned_release_id": other.release.id],
                cookie: admin.cookie, csrf: admin.csrf
            )
            #expect((otherAppPin.status) == (.badRequest))

            // pinned_release_id: null returns the page to latest.
            let backToLatest = try await testCall(
                client, .patch, "/api/pages/\(pageID)",
                json: ["pinned_release_id": NSNull()],
                cookie: admin.cookie, csrf: admin.csrf
            )
            #expect((backToLatest.status) == (.ok), "\(backToLatest.json)")
            #expect((backToLatest.json["release_mode"] as? String) == ("latest"))
            #expect((backToLatest.json["pinned_release_id"]) == nil)
            let latestView = try await testCall(
                client, .get, "/api/distribution-pages/\(pageToken)",
                cookie: testerAuth.cookie
            )
            #expect(((latestView.json["release"] as? [String: Any])?["id"] as? Int) == (v2.release.id))
            #expect(((latestView.json["release"] as? [String: Any])?["download_available"] as? Bool) == (true))
        }
    }

    @Test func testAccelRedirectPathAndContentDisposition() {
        let buildsDir = "/srv/builds"
        #expect((accelRedirectPath(buildsDir: buildsDir, storagePath: "")) == nil)
        #expect((accelRedirectPath(buildsDir: buildsDir, storagePath: "/etc/passwd")) == nil)
        #expect((accelRedirectPath(buildsDir: buildsDir, storagePath: "../secret")) == nil)
        #expect((accelRedirectPath(buildsDir: buildsDir, storagePath: "1/../secret")) == nil)
        #expect((accelRedirectPath(buildsDir: buildsDir, storagePath: "1//app.apk")) == nil)
        #expect((accelRedirectPath(buildsDir: buildsDir, storagePath: "1/./app.apk")) == nil)
        #expect((accelRedirectPath(buildsDir: buildsDir, storagePath: "1/uuid/app.apk")) == ("/1/uuid/app.apk"))
        // Spaces, # and % are percent-encoded per segment.
        #expect((accelRedirectPath(buildsDir: buildsDir, storagePath: "1/dir name/file #1%.apk")) == ("/1/dir%20name/file%20%231%25.apk"))
        #expect((accelRedirectPath(buildsDir: buildsDir, storagePath: "1/アプリ.apk")) == ("/1/%E3%82%A2%E3%83%97%E3%83%AA.apk"))

        // Non-ASCII file names: ASCII fallback plus RFC 5987 form.
        #expect(
            (contentDisposition(fileName: "アプリ.apk"))
                == ("attachment; filename=\"___.apk\"; "
                    + "filename*=UTF-8''%E3%82%A2%E3%83%97%E3%83%AA.apk"))
        #expect((contentDisposition(fileName: "app.apk")) == ("attachment; filename=\"app.apk\"; filename*=UTF-8''app.apk"))
    }

    @Test func testDownloadTokenVerifiesAcrossKeyGenerations() throws {
        // Issued under generation 1 (the test env's key).
        let oldKeys = try KeyStore(
            masterKeyBase64: Data(repeating: 9, count: 32).base64EncodedString(),
            generation: 1
        )
        let oldToken = try DownloadToken.issue(
            userID: 1, pageID: 2, releaseID: 3, keys: oldKeys
        )
        #expect(oldToken.hasPrefix("v1.1."), "\(oldToken)")

        // After rotation the store holds both generations: the old
        // token still verifies, new tokens use the new generation.
        let rotatedKeys = try KeyStore(
            masterKeys: [
                1: Data(repeating: 9, count: 32).base64EncodedString(),
                2: Data(repeating: 7, count: 32).base64EncodedString(),
            ],
            currentGeneration: 2
        )
        #expect((DownloadToken.verify(oldToken, keys: rotatedKeys)?.releaseID) == (3))
        let newToken = try DownloadToken.issue(
            userID: 1, pageID: 2, releaseID: 3, keys: rotatedKeys
        )
        #expect(newToken.hasPrefix("v1.2."), "\(newToken)")
        #expect((DownloadToken.verify(newToken, keys: rotatedKeys)) != nil)
        // A store without the token's generation cannot verify it.
        #expect((DownloadToken.verify(newToken, keys: oldKeys)) == nil)
    }

    @Test func testHeadRequestsHaveEmptyBodyAndAreNotRecordedAsInstallEvents() async throws {
        let env = try await makeAppTestEnv()
        let app = makeTestApp(env)
        _ = try await seedTestUser(env: env, email: "admin@example.com", role: "admin")
        let tester = try await seedTestUser(env: env, email: "tester@example.com")
        let iosApp = try await AppRepository(db: env.db)
            .create(name: "iOS App", platform: "ios", bundleID: "com.example.testapp")
        _ = try await insertRelease(env: env, appID: iosApp.id, version: "1.0")
        let androidApp = try await AppRepository(db: env.db)
            .create(name: "Android App", platform: "android", bundleID: "com.example.androidapp")
        let androidRelease = try await insertRelease(
            env: env, appID: androidApp.id, version: "1.0",
            kind: "android-apk", fileName: "app.apk", profileType: nil
        )

        try await app.test(.router) { client in
            let admin = try await testLogin(client, email: "admin@example.com")
            let iosPage = try await testCall(
                client, .post, "/api/pages",
                json: ["app_id": iosApp.id, "name": "ios", "user_ids": [tester.id]],
                cookie: admin.cookie, csrf: admin.csrf
            )
            let androidPage = try await testCall(
                client, .post, "/api/pages",
                json: ["app_id": androidApp.id, "name": "android", "user_ids": [tester.id]],
                cookie: admin.cookie, csrf: admin.csrf
            )
            let testerAuth = try await testLogin(client, email: "tester@example.com")
            let distribution = try await testCall(
                client, .get,
                "/api/distribution-pages/\(iosPage.json["page_token"] as! String)",
                cookie: testerAuth.cookie
            )
            let artifacts =
                (distribution.json["release"] as? [String: Any])?["artifacts"]
                as? [[String: Any]]
            let manifestPath = String(
                (artifacts?.first?["manifest_url"] as! String)
                    .dropFirst("https://ota.example.com".count)
            )
            // HEAD responses carry no body (writing one fails in
            // SwiftNIO), but keep the GET response's Content-Length.
            let manifestHead = try await testCall(client, .head, manifestPath)
            #expect((manifestHead.status) == (.ok))
            #expect(manifestHead.data.isEmpty)
            #expect((Int(manifestHead.header("Content-Length") ?? "") ?? 0) > (0))
            let ipaHead = try await testCall(
                client, .head,
                manifestPath.replacingOccurrences(
                    of: "manifest.plist", with: "app.ipa"
                )
            )
            #expect((ipaHead.status) == (.ok))
            #expect(ipaHead.data.isEmpty)
            // Error responses to HEAD requests are bodyless too.
            let manifestErrorHead = try await testCall(
                client, .head, "/i/invalid-token/manifest.plist"
            )
            #expect((manifestErrorHead.status) == (.unauthorized))
            #expect(manifestErrorHead.data.isEmpty)
            let downloadHead = try await testCall(
                client, .head,
                "/d/\(androidPage.json["page_token"] as! String)/releases/\(androidRelease.release.id)/artifacts/\(androidRelease.artifact.id)",
                cookie: testerAuth.cookie
            )
            #expect((downloadHead.status) == (.ok))
            #expect(downloadHead.data.isEmpty)
        }

        let manifestEvents = try await installEventCount(env: env, kind: "manifest")
        let fileEvents = try await installEventCount(env: env, kind: "file")
        #expect((manifestEvents) == (0))
        #expect((fileEvents) == (0))
    }

    @Test func testHomeAndDistributionByID() async throws {
        let env = try await makeAppTestEnv()
        let app = makeTestApp(env)
        _ = try await seedTestUser(env: env, email: "admin@example.com", role: "admin")
        let tester = try await seedTestUser(env: env, email: "tester@example.com")
        _ = try await seedTestUser(env: env, email: "other@example.com")
        let androidApp = try await AppRepository(db: env.db)
            .create(name: "Android App", platform: "android", bundleID: "com.example.androidapp")
        let old = try await insertRelease(env: env, appID: androidApp.id, version: "1.0", kind: "android-apk", fileName: "app.apk", contentType: "application/vnd.android.package-archive", profileType: nil)
        let new = try await insertRelease(env: env, appID: androidApp.id, version: "2.0", kind: "android-apk", fileName: "app.apk", contentType: "application/vnd.android.package-archive", profileType: nil)

        try await app.test(.router) { client in
            let admin = try await testLogin(client, email: "admin@example.com")
            let created = try await testCall(
                client, .post, "/api/pages",
                json: ["app_id": androidApp.id, "name": "社内用", "user_ids": [tester.id]],
                cookie: admin.cookie, csrf: admin.csrf
            )
            #expect((created.status) == (.created), "\(created.json)")
            let pageID = created.json["id"] as! Int

            // Unauthenticated home data is refused.
            let anonymous = try await testCall(client, .get, "/api/home")
            #expect((anonymous.status) == (.unauthorized))

            let testerAuth = try await testLogin(client, email: "tester@example.com")
            let home = try await testCall(client, .get, "/api/home", cookie: testerAuth.cookie)
            #expect((home.status) == (.ok), "\(home.json)")
            let pages = home.json["pages"] as? [[String: Any]]
            #expect((pages?.count) == (1))
            #expect((pages?.first?["distribution_url"] as? String) == ("/distribution/\(pageID)"))
            #expect((pages?.first?["icon_url"] as? String) == ("/distribution/\(pageID)/releases/\(new.release.id)/icon.png"))
            let homeRelease = pages?.first?["release"] as? [String: Any]
            #expect((homeRelease?["version"] as? String) == ("2.0"))

            // A user who is not allowed sees no pages and cannot open it.
            let otherAuth = try await testLogin(client, email: "other@example.com")
            let otherHome = try await testCall(client, .get, "/api/home", cookie: otherAuth.cookie)
            #expect(((otherHome.json["pages"] as? [[String: Any]])?.count) == (0))
            let denied = try await testCall(
                client, .get, "/api/distribution/\(pageID)", cookie: otherAuth.cookie
            )
            #expect((denied.status) == (.forbidden))

            // Distribution by ID carries the version history with links.
            let distribution = try await testCall(
                client, .get, "/api/distribution/\(pageID)", cookie: testerAuth.cookie
            )
            #expect((distribution.status) == (.ok), "\(distribution.json)")
            let history = distribution.json["history"] as? [[String: Any]]
            #expect((history?.compactMap { $0["version"] as? String }) == (["2.0", "1.0"]))
            let oldArtifacts = history?.last?["artifacts"] as? [[String: Any]]
            #expect((oldArtifacts?.first?["download_url"] as? String) == ("/distribution/\(pageID)/releases/\(old.release.id)/artifacts/\(old.artifact.id)"))

            // The by-ID download and icon endpoints enforce the session.
            let download = try await testCall(
                client, .get,
                "/distribution/\(pageID)/releases/\(new.release.id)/artifacts/\(new.artifact.id)",
                cookie: testerAuth.cookie
            )
            #expect((download.status) == (.ok))
            #expect((download.header("x-accel-redirect")) != nil)
            let anonymousDownload = try await testCall(
                client, .get,
                "/distribution/\(pageID)/releases/\(new.release.id)/artifacts/\(new.artifact.id)"
            )
            #expect((anonymousDownload.status) == (.unauthorized))
            let icon = try await testCall(
                client, .get, "/distribution/\(pageID)/icon.png", cookie: testerAuth.cookie
            )
            #expect((icon.status) == (.ok))
            #expect((icon.header("content-type")) == ("image/png"))
        }
    }

    /// The ID path is connected to the same pinned-page rules as
    /// the token path (checked in full in DistributionTests):
    /// history, downloads, icons and download-token issuance, plus
    /// 403 without view permission and 410 for revoked/expired
    /// pages on the download and icon routes as well as the data.
    @Test func testPinnedPageIDPathRules() async throws {
        let env = try await makeAppTestEnv()
        let app = makeTestApp(env)
        _ = try await seedTestUser(env: env, email: "admin@example.com", role: "admin")
        let tester = try await seedTestUser(env: env, email: "tester@example.com")
        _ = try await seedTestUser(env: env, email: "other@example.com")
        let androidApp = try await AppRepository(db: env.db)
            .create(name: "Android App", platform: "android", bundleID: "com.example.androidapp")
        let old = try await insertRelease(env: env, appID: androidApp.id, version: "1.0", kind: "android-apk", fileName: "app.apk", contentType: "application/vnd.android.package-archive", profileType: nil)
        let new = try await insertRelease(env: env, appID: androidApp.id, version: "2.0", kind: "android-apk", fileName: "app.apk", contentType: "application/vnd.android.package-archive", profileType: nil)
        // Distinct extracted icons, so a fallback answer is visible.
        for release in [old.release, new.release] {
            let iconPath = "\(androidApp.id)/icon-\(release.id)/icon.png"
            let iconFile = (env.config.buildsDir as NSString).appendingPathComponent(iconPath)
            try FileManager.default.createDirectory(
                at: URL(fileURLWithPath: iconFile).deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try Data("icon-\(release.id)".utf8).write(to: URL(fileURLWithPath: iconFile))
            try await env.db.execute(
                "UPDATE releases SET icon_path = ? WHERE id = ?",
                [.text(iconPath), .integer(release.id)]
            )
        }
        let iosApp = try await AppRepository(db: env.db)
            .create(name: "iOS App", platform: "ios", bundleID: "com.example.testapp")
        let iosOld = try await insertRelease(
            env: env, appID: iosApp.id, version: "1.0",
            kind: "ios-ipa", fileName: "app.ipa", contentType: "application/octet-stream"
        )
        _ = try await insertRelease(
            env: env, appID: iosApp.id, version: "2.0",
            kind: "ios-ipa", fileName: "app.ipa", contentType: "application/octet-stream"
        )

        try await app.test(.router) { client in
            let admin = try await testLogin(client, email: "admin@example.com")
            let created = try await testCall(
                client, .post, "/api/pages",
                json: [
                    "app_id": androidApp.id, "name": "顧客確認用",
                    "release_mode": "pinned", "pinned_release_id": old.release.id,
                    "user_ids": [tester.id],
                ],
                cookie: admin.cookie, csrf: admin.csrf
            )
            #expect((created.status) == (.created), "\(created.json)")
            let pageID = created.json["id"] as! Int
            let iosCreated = try await testCall(
                client, .post, "/api/pages",
                json: [
                    "app_id": iosApp.id, "name": "iOS固定",
                    "release_mode": "pinned", "pinned_release_id": iosOld.release.id,
                    "user_ids": [tester.id],
                ],
                cookie: admin.cookie, csrf: admin.csrf
            )
            #expect((iosCreated.status) == (.created), "\(iosCreated.json)")
            let iosPageID = iosCreated.json["id"] as! Int

            let testerAuth = try await testLogin(client, email: "tester@example.com")

            // History lists only the pinned release on the ID path.
            // The full pinned-page rules are checked on the token path
            // in DistributionTests; here only that the ID path is
            // connected to the same implementation.
            let distribution = try await testCall(
                client, .get, "/api/distribution/\(pageID)", cookie: testerAuth.cookie
            )
            #expect((distribution.status) == (.ok), "\(distribution.json)")
            let history = distribution.json["history"] as? [[String: Any]]
            #expect((history?.compactMap { $0["version"] as? String }) == (["1.0"]))
            // iOS: no download token is issued for the newer release.
            let iosDistribution = try await testCall(
                client, .get, "/api/distribution/\(iosPageID)", cookie: testerAuth.cookie
            )
            let iosHistory = iosDistribution.json["history"] as? [[String: Any]]
            #expect((iosHistory?.compactMap { $0["version"] as? String }) == (["1.0"]))
            let iosArtifacts = iosHistory?.first?["artifacts"] as? [[String: Any]]
            #expect((iosArtifacts?.first?["manifest_url"] as? String) != nil)

            // Downloads on the ID path: the pinned release works,
            // the newer one is 404.
            let pinnedDownload = try await testCall(
                client, .get,
                "/distribution/\(pageID)/releases/\(old.release.id)/artifacts/\(old.artifact.id)",
                cookie: testerAuth.cookie
            )
            #expect((pinnedDownload.status) == (.ok))
            let deniedDownload = try await testCall(
                client, .get,
                "/distribution/\(pageID)/releases/\(new.release.id)/artifacts/\(new.artifact.id)",
                cookie: testerAuth.cookie
            )
            #expect((deniedDownload.status) == (.notFound))

            // Icons on the ID path: the pinned release's icon, the
            // fallback image for the newer release.
            let fallback = try await testCall(client, .get, "/assets/fallback-icon.png")
            let icon = try await testCall(
                client, .get,
                "/distribution/\(pageID)/releases/\(old.release.id)/icon.png",
                cookie: testerAuth.cookie
            )
            #expect((icon.status) == (.ok))
            #expect((icon.header("x-accel-redirect")) != nil)
            let otherIcon = try await testCall(
                client, .get,
                "/distribution/\(pageID)/releases/\(new.release.id)/icon.png",
                cookie: testerAuth.cookie
            )
            #expect((otherIcon.status) == (.ok))
            #expect((otherIcon.header("x-accel-redirect")) == nil)
            #expect((otherIcon.data) == (fallback.data))

            // A user without view permission gets 403 on the ID
            // path: data, download, icon and the page icon.
            let otherAuth = try await testLogin(client, email: "other@example.com")
            let denied = try await testCall(
                client, .get, "/api/distribution/\(pageID)", cookie: otherAuth.cookie
            )
            #expect((denied.status) == (.forbidden))
            let deniedDownload403 = try await testCall(
                client, .get,
                "/distribution/\(pageID)/releases/\(old.release.id)/artifacts/\(old.artifact.id)",
                cookie: otherAuth.cookie
            )
            #expect((deniedDownload403.status) == (.forbidden))
            let deniedIcon = try await testCall(
                client, .get,
                "/distribution/\(pageID)/releases/\(old.release.id)/icon.png",
                cookie: otherAuth.cookie
            )
            #expect((deniedIcon.status) == (.forbidden))
            let deniedPageIcon = try await testCall(
                client, .get, "/distribution/\(pageID)/icon.png",
                cookie: otherAuth.cookie
            )
            #expect((deniedPageIcon.status) == (.forbidden))

            // Revoked page: 410 on the ID path.
            let revoked = try await testCall(
                client, .post, "/api/pages/\(pageID)/revoke",
                cookie: admin.cookie, csrf: admin.csrf
            )
            #expect((revoked.status) == (.ok), "\(revoked.json)")
            let gone = try await testCall(
                client, .get, "/api/distribution/\(pageID)", cookie: testerAuth.cookie
            )
            #expect((gone.status) == (.gone))
            let goneDownload = try await testCall(
                client, .get,
                "/distribution/\(pageID)/releases/\(old.release.id)/artifacts/\(old.artifact.id)",
                cookie: testerAuth.cookie
            )
            #expect((goneDownload.status) == (.gone))
            let goneIcon = try await testCall(
                client, .get,
                "/distribution/\(pageID)/releases/\(old.release.id)/icon.png",
                cookie: testerAuth.cookie
            )
            #expect((goneIcon.status) == (.gone))
            let gonePageIcon = try await testCall(
                client, .get, "/distribution/\(pageID)/icon.png",
                cookie: testerAuth.cookie
            )
            #expect((gonePageIcon.status) == (.gone))

            // Expired page: 410 on the ID path too.
            let expiring = try await testCall(
                client, .post, "/api/pages",
                json: ["app_id": androidApp.id, "name": "期限付き", "user_ids": [tester.id]],
                cookie: admin.cookie, csrf: admin.csrf
            )
            let expiringID = expiring.json["id"] as! Int
            try await env.db.execute(
                "UPDATE distribution_pages SET expires_at = ? WHERE id = ?",
                [.text("2020-01-01T00:00:00Z"), .integer(expiringID)]
            )
            let expiredGone = try await testCall(
                client, .get, "/api/distribution/\(expiringID)", cookie: testerAuth.cookie
            )
            #expect((expiredGone.status) == (.gone))
            let expiredDownload = try await testCall(
                client, .get,
                "/distribution/\(expiringID)/releases/\(old.release.id)/artifacts/\(old.artifact.id)",
                cookie: testerAuth.cookie
            )
            #expect((expiredDownload.status) == (.gone))
            let expiredIcon = try await testCall(
                client, .get,
                "/distribution/\(expiringID)/releases/\(old.release.id)/icon.png",
                cookie: testerAuth.cookie
            )
            #expect((expiredIcon.status) == (.gone))
        }
    }

    @Test func testPinnedPageIconFallsBackWhenPinnedReleaseDisabled() async throws {
        let env = try await makeAppTestEnv()
        let app = makeTestApp(env)
        _ = try await seedTestUser(env: env, email: "admin@example.com", role: "admin")
        let tester = try await seedTestUser(env: env, email: "tester@example.com")
        let androidApp = try await AppRepository(db: env.db)
            .create(name: "Android App", platform: "android", bundleID: "com.example.androidapp")
        let v1 = try await insertRelease(
            env: env, appID: androidApp.id, version: "1.0",
            kind: "android-apk", fileName: "app.apk", profileType: nil,
            iconPath: "\(androidApp.id)/icon-v1/icon.png"
        )

        try await app.test(.router) { client in
            let admin = try await testLogin(client, email: "admin@example.com")
            let pinnedPage = try await testCall(
                client, .post, "/api/pages",
                json: [
                    "app_id": androidApp.id, "name": "pinned",
                    "pinned_release_id": v1.release.id, "user_ids": [tester.id],
                ],
                cookie: admin.cookie, csrf: admin.csrf
            )
            let pinnedToken = pinnedPage.json["page_token"] as! String
            let testerAuth = try await testLogin(client, email: "tester@example.com")
            let fallback = try await testCall(client, .get, "/assets/fallback-icon.png")

            let activeIcon = try await testCall(
                client, .get,
                "/d/\(pinnedToken)/releases/\(v1.release.id)/icon.png",
                cookie: testerAuth.cookie
            )
            #expect((activeIcon.status) == (.ok))
            #expect((activeIcon.header("X-Accel-Redirect")) == ("/\(androidApp.id)/icon-v1/icon.png"))

            // Disabling the pinned release makes its icon fall back
            // instead of serving the extracted icon.
            try await env.db.execute(
                "UPDATE releases SET status = 'disabled' WHERE id = ?",
                [.integer(v1.release.id)]
            )
            let disabledIcon = try await testCall(
                client, .get,
                "/d/\(pinnedToken)/releases/\(v1.release.id)/icon.png",
                cookie: testerAuth.cookie
            )
            #expect((disabledIcon.status) == (.ok))
            #expect((disabledIcon.data) == (fallback.data))
            #expect((disabledIcon.header("X-Accel-Redirect")) == nil)

            // The page-ID path shares the same handling.
            let pageID = pinnedPage.json["id"] as! Int
            let disabledIconByID = try await testCall(
                client, .get,
                "/distribution/\(pageID)/releases/\(v1.release.id)/icon.png",
                cookie: testerAuth.cookie
            )
            #expect((disabledIconByID.status) == (.ok))
            #expect((disabledIconByID.data) == (fallback.data))
            #expect((disabledIconByID.header("X-Accel-Redirect")) == nil)
        }
    }

}

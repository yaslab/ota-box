import Foundation
import HTTPTypes
import Hummingbird
import HummingbirdTesting
import SQLiteNIO
import XCTest

@testable import App

final class DistributionTests: XCTestCase {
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

    func testPageCreationRequiresAdminAndValidReferences() async throws {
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
            XCTAssertEqual(forbidden.status, .forbidden)

            let admin = try await testLogin(client, email: "admin@example.com")
            let invalid = try await testCall(
                client, .post, "/api/pages",
                json: ["app_id": iosApp.id, "name": "社内用", "user_ids": [999_999]],
                cookie: admin.cookie, csrf: admin.csrf
            )
            XCTAssertEqual(invalid.status, .badRequest)

            let created = try await testCall(
                client, .post, "/api/pages",
                json: [
                    "app_id": iosApp.id, "name": "社内用",
                    "release_mode": "pinned", "pinned_release_id": release.release.id,
                    "user_ids": [tester.id, tester.id],
                ],
                cookie: admin.cookie, csrf: admin.csrf
            )
            XCTAssertEqual(created.status, .created, "\(created.json)")
            let pageID = created.json["id"] as? Int
            let pageToken = created.json["page_token"] as? String
            XCTAssertNotNil(pageID)
            XCTAssertNotNil(pageToken)
            XCTAssertEqual(
                created.json["page_url"] as? String,
                "https://ota.example.com/d/\(pageToken!)"
            )
            XCTAssertEqual(created.json["user_ids"] as? [Int], [tester.id])

        }
    }

    func testPageTokenOnlyReturnedAtIssuanceAndAccessControl() async throws {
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
            XCTAssertEqual(created.status, .created, "\(created.json)")
            let pageID = created.json["id"] as? Int
            let pageToken = created.json["page_token"] as? String
            XCTAssertNotNil(pageID)
            XCTAssertNotNil(pageToken)
            XCTAssertEqual(
                created.json["page_url"] as? String,
                "https://ota.example.com/d/\(pageToken!)"
            )
            XCTAssertEqual(created.json["user_ids"] as? [Int], [tester.id])

            // The token itself is only returned at issuance.
            let list = try await testCall(
                client, .get, "/api/pages?app_id=\(iosApp.id)", cookie: admin.cookie
            )
            XCTAssertEqual(list.jsonArray.count, 1)
            XCTAssertNil(list.jsonArray[0]["page_token"])
            let detail = try await testCall(
                client, .get, "/api/pages/\(pageID!)", cookie: admin.cookie
            )
            XCTAssertNil(detail.json["page_token"])

            // The allowed tester can read the distribution data; after
            // removing the tester from the page they cannot.
            let distribution = try await testCall(
                client, .get, "/api/distribution-pages/\(pageToken!)",
                cookie: testerAuth.cookie
            )
            XCTAssertEqual(distribution.status, .ok, "\(distribution.json)")
            let updated = try await testCall(
                client, .patch, "/api/pages/\(pageID!)",
                json: ["name": "顧客確認用", "user_ids": [Int]()],
                cookie: admin.cookie, csrf: admin.csrf
            )
            XCTAssertEqual(updated.status, .ok, "\(updated.json)")
            XCTAssertEqual(updated.json["name"] as? String, "顧客確認用")
            let denied = try await testCall(
                client, .get, "/api/distribution-pages/\(pageToken!)",
                cookie: testerAuth.cookie
            )
            XCTAssertEqual(denied.status, .forbidden)

            // Admins may view every page even when not listed.
            let adminView = try await testCall(
                client, .get, "/api/distribution-pages/\(pageToken!)",
                cookie: admin.cookie
            )
            XCTAssertEqual(adminView.status, .ok)

        }
        // The PATCH above is recorded in the audit log.
        let updatedCount = try await auditCount(env: env, action: "distribution_page.updated")
        XCTAssertEqual(updatedCount, 1)
    }

    func testPageTokenRotationAndRevocation() async throws {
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
            XCTAssertEqual(created.status, .created, "\(created.json)")
            let pageID = created.json["id"] as? Int
            let pageToken = created.json["page_token"] as? String

            // Rotation: the old token stops working, the new one works.
            let rotated = try await testCall(
                client, .post, "/api/pages/\(pageID!)/rotate-token",
                cookie: admin.cookie, csrf: admin.csrf
            )
            XCTAssertEqual(rotated.status, .ok, "\(rotated.json)")
            let newToken = rotated.json["page_token"] as? String
            XCTAssertNotNil(newToken)
            XCTAssertNotEqual(newToken, pageToken)
            let oldView = try await testCall(
                client, .get, "/api/distribution-pages/\(pageToken!)",
                cookie: admin.cookie
            )
            XCTAssertEqual(oldView.status, .notFound)
            let newView = try await testCall(
                client, .get, "/api/distribution-pages/\(newToken!)",
                cookie: admin.cookie
            )
            XCTAssertEqual(newView.status, .ok)

            // Revocation is idempotent and blocks further changes.
            let revoked = try await testCall(
                client, .post, "/api/pages/\(pageID!)/revoke",
                cookie: admin.cookie, csrf: admin.csrf
            )
            XCTAssertEqual(revoked.json["status"] as? String, "revoked")
            let revokedAgain = try await testCall(
                client, .post, "/api/pages/\(pageID!)/revoke",
                cookie: admin.cookie, csrf: admin.csrf
            )
            XCTAssertEqual(revokedAgain.status, .ok)
            let gone = try await testCall(
                client, .get, "/api/distribution-pages/\(newToken!)",
                cookie: admin.cookie
            )
            XCTAssertEqual(gone.status, .gone)
            let patchRevoked = try await testCall(
                client, .patch, "/api/pages/\(pageID!)",
                json: ["name": "x"], cookie: admin.cookie, csrf: admin.csrf
            )
            XCTAssertEqual(patchRevoked.status, .conflict)
            let rotateRevoked = try await testCall(
                client, .post, "/api/pages/\(pageID!)/rotate-token",
                cookie: admin.cookie, csrf: admin.csrf
            )
            XCTAssertEqual(rotateRevoked.status, .conflict)
        }
        let createdCount = try await auditCount(env: env, action: "distribution_page.created")
        let updatedCount = try await auditCount(env: env, action: "distribution_page.updated")
        let rotatedCount = try await auditCount(env: env, action: "distribution_page.token_rotated")
        let revokedCount = try await auditCount(env: env, action: "distribution_page.revoked")
        XCTAssertEqual(createdCount, 1)
        XCTAssertEqual(updatedCount, 0)
        XCTAssertEqual(rotatedCount, 1)
        XCTAssertEqual(revokedCount, 1)
    }

    func testIOSDistributionDataAndManifest() async throws {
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
            XCTAssertEqual(distribution.status, .ok, "\(distribution.json)")
            let releaseJSON = distribution.json["release"] as? [String: Any]
            XCTAssertEqual(releaseJSON?["id"] as? Int, release.release.id)
            XCTAssertEqual(releaseJSON?["version"] as? String, "2.0")
            XCTAssertEqual(releaseJSON?["download_available"] as? Bool, true)
            XCTAssertEqual(
                distribution.json["icon_url"] as? String,
                "/d/\(pageToken)/releases/\(release.release.id)/icon.png"
            )
            let compatibility = distribution.json["device_compatibility"] as? [String: Any]
            XCTAssertEqual(compatibility?["status"] as? String, "included")
            let devices = compatibility?["devices"] as? [[String: Any]]
            XCTAssertEqual(devices?.first?["included"] as? Bool, true)
            XCTAssertNil(devices?.first?["udid"])

            let artifacts = releaseJSON?["artifacts"] as? [[String: Any]]
            let manifestURL = artifacts?.first?["manifest_url"] as? String
            let installURL = artifacts?.first?["install_url"] as? String
            XCTAssertNotNil(manifestURL)
            XCTAssertTrue(installURL?.hasPrefix("itms-services://?action=download-manifest&url=") ?? false)
            XCTAssertNil(artifacts?.first?["download_url"])

            // The manifest is fetched without a session, as iOS does.
            let manifestPath = String(manifestURL!.dropFirst("https://ota.example.com".count))
            let manifest = try await testCall(client, .get, manifestPath)
            XCTAssertEqual(manifest.status, .ok)
            XCTAssertEqual(manifest.header("Content-Type"), "text/xml; charset=utf-8")
            let plist = String(decoding: manifest.data, as: UTF8.self)
            XCTAssertTrue(plist.contains("<string>com.example.testapp</string>"), plist)
            XCTAssertTrue(plist.contains("<string>2.0</string>"), plist)
            XCTAssertTrue(plist.contains("<string>My &amp; App</string>"), plist)
            XCTAssertTrue(plist.contains("/app.ipa</string>"), plist)
            XCTAssertEqual(plist.components(separatedBy: "/icon.png</string>").count - 1, 2, plist)
            XCTAssertTrue(plist.contains("display-image"), plist)
            XCTAssertTrue(plist.contains("full-size-image"), plist)

        }
    }

    func testIOSDownloadTokenIconIPAAndRevocation() async throws {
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
            XCTAssertNotNil(manifestURL)
            let manifestPath = String(manifestURL!.dropFirst("https://ota.example.com".count))
            let manifest = try await testCall(client, .get, manifestPath)
            XCTAssertEqual(manifest.status, .ok)

            let downloadToken =
                manifestPath
                .split(separator: "/")[1]
            let icon = try await testCall(client, .get, "/i/\(downloadToken)/icon.png")
            XCTAssertEqual(icon.status, .ok)
            XCTAssertEqual(icon.header("Content-Type"), "image/png")
            XCTAssertEqual(Array(icon.data.prefix(8)), [137, 80, 78, 71, 13, 10, 26, 10])
            let ihdr = pngChunks(icon.data).first { $0.type == "IHDR" }
            XCTAssertNotNil(ihdr)
            let width = ihdr!.data.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).bigEndian }
            XCTAssertEqual(width, 512)

            // The session icon endpoint also falls back instead of 404.
            let sessionIcon = try await testCall(
                client, .get,
                "/d/\(pageToken)/releases/\(release.release.id)/icon.png",
                cookie: testerAuth.cookie
            )
            XCTAssertEqual(sessionIcon.status, .ok)
            XCTAssertEqual(sessionIcon.data, icon.data)

            // IPA delivery is handed to Caddy with the accel header.
            let ipa = try await testCall(client, .get, "/i/\(downloadToken)/app.ipa")
            XCTAssertEqual(ipa.status, .ok)
            XCTAssertEqual(ipa.header("Content-Type"), "application/octet-stream")
            XCTAssertEqual(
                ipa.header("X-Accel-Redirect"), "/" + release.artifact.storagePath
            )
            XCTAssertTrue(ipa.header("Content-Disposition")?.contains("app.ipa") ?? false)

            // A tampered token is rejected.
            let tampered = try await testCall(
                client, .get, "/i/\(downloadToken)x/manifest.plist"
            )
            XCTAssertEqual(tampered.status, .unauthorized)

            // Revoking the page rejects already-issued download tokens.
            _ = try await testCall(
                client, .post, "/api/pages/\(pageID)/revoke",
                cookie: admin.cookie, csrf: admin.csrf
            )
            let afterRevoke = try await testCall(client, .get, manifestPath)
            XCTAssertEqual(afterRevoke.status, .gone)
            let iconAfterRevoke = try await testCall(
                client, .get, "/i/\(downloadToken)/icon.png"
            )
            XCTAssertEqual(iconAfterRevoke.status, .gone)
        }
        let manifestEvents = try await installEventCount(env: env, kind: "manifest")
        let fileEvents = try await installEventCount(env: env, kind: "file")
        XCTAssertEqual(manifestEvents, 1)
        XCTAssertEqual(fileEvents, 1)
        let rows = try await env.db.query("SELECT user_id FROM install_events ORDER BY id")
        XCTAssertEqual(rows.map { Int($0.column("user_id")?.integer ?? 0) }, [tester.id, tester.id])
    }

    func testLatestAndPinnedReleaseResolution() async throws {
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
            XCTAssertEqual(
                (latest.json["release"] as? [String: Any])?["id"] as? Int,
                newest.release.id
            )
            let pinned = try await testCall(
                client, .get,
                "/api/distribution-pages/\(pinnedPage.json["page_token"] as! String)",
                cookie: testerAuth.cookie
            )
            XCTAssertEqual(
                (pinned.json["release"] as? [String: Any])?["id"] as? Int,
                old.release.id
            )
        }
    }

    func testAndroidSessionDownloadAndFallbackAsset() async throws {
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
            XCTAssertEqual(
                downloadURL,
                "/d/\(pageToken)/releases/\(release.release.id)/artifacts/\(release.artifact.id)"
            )
            XCTAssertEqual(
                (distribution.json["device_compatibility"] as? [String: Any])?["status"] as? String,
                "not_applicable"
            )

            let anonymous = try await testCall(client, .get, downloadURL!)
            XCTAssertEqual(anonymous.status, .unauthorized)

            let download = try await testCall(
                client, .get, downloadURL!, cookie: testerAuth.cookie
            )
            XCTAssertEqual(download.status, .ok)
            XCTAssertEqual(
                download.header("Content-Type"),
                "application/vnd.android.package-archive"
            )
            XCTAssertEqual(
                download.header("X-Accel-Redirect"), "/" + release.artifact.storagePath
            )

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
            XCTAssertEqual(icon.status, .ok)
            XCTAssertEqual(icon.header("Content-Type"), "image/png")

            let fallback = try await testCall(client, .get, "/assets/fallback-icon.png")
            XCTAssertEqual(fallback.status, .ok)
            XCTAssertEqual(fallback.data, icon.data)
        }

        let fileEvents = try await installEventCount(env: env, kind: "file")
        XCTAssertEqual(fileEvents, 1)
    }

    func testDownloadTokenStateChecks() async throws {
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
        XCTAssertEqual(verified?.userID, tester.id)
        XCTAssertEqual(verified?.pageID, page.id)
        XCTAssertEqual(verified?.releaseID, release.release.id)
        XCTAssertNil(
            DownloadToken.verify(
                token, keys: env.keys, now: Date().addingTimeInterval(25 * 3600)
            ))
        XCTAssertNil(DownloadToken.verify(token + "x", keys: env.keys))
        XCTAssertNil(DownloadToken.verify("not-a-token", keys: env.keys))

        // Removing the user's page access rejects the issued token.
        let app = makeTestApp(env)
        try await app.test(.router) { client in
            let ok = try await testCall(client, .get, "/i/\(token)/manifest.plist")
            XCTAssertEqual(ok.status, .ok)
            try await env.db.execute(
                "DELETE FROM distribution_page_users WHERE page_id = ?",
                [.integer(page.id)]
            )
            let denied = try await testCall(client, .get, "/i/\(token)/manifest.plist")
            XCTAssertEqual(denied.status, .forbidden)

            // Disabling the user also rejects it.
            try await env.db.execute(
                "INSERT INTO distribution_page_users (page_id, user_id) VALUES (?, ?)",
                [.integer(page.id), .integer(tester.id)]
            )
            try await UserRepository(db: env.db).updateProfile(
                userID: tester.id, name: nil, email: nil, role: nil, status: "disabled"
            )
            let disabled = try await testCall(client, .get, "/i/\(token)/manifest.plist")
            XCTAssertEqual(disabled.status, .forbidden)
        }
    }

    func testExpiredPageAndDeviceCompatibilityStates() async throws {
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
        XCTAssertEqual(compatibility.status, "no_devices")

        _ = try await DeviceRepository(db: env.db).register(
            userID: tester.id, udid: "00008110-1111111111111111",
            product: nil, osVersion: nil
        )
        compatibility = try await DeviceCompatibilityChecker.check(
            db: env.db, userID: tester.id, app: iosApp, artifact: adhoc.artifact
        )
        XCTAssertEqual(compatibility.status, "not_included")
        XCTAssertEqual(compatibility.devices.first?.included, false)

        compatibility = try await DeviceCompatibilityChecker.check(
            db: env.db, userID: tester.id, app: iosApp, artifact: inhouse.artifact
        )
        XCTAssertEqual(compatibility.status, "unlimited")
        XCTAssertEqual(compatibility.devices.first?.included, true)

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
            XCTAssertEqual(distribution.status, .gone)
            let manifest = try await testCall(client, .get, "/i/\(token)/manifest.plist")
            XCTAssertEqual(manifest.status, .gone)
        }
    }

    /// The "releases this page may hand out" rule (docs/spec.md §6.2):
    /// a pinned page only its pinned release, a latest page any active
    /// release of the app. Applies to session downloads and icons;
    /// icons answer the fallback image instead of 404.
    func testPinnedPageRejectsOtherReleaseAndIconRules() async throws {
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
            XCTAssertEqual(pinnedOwn.status, .ok)
            let pinnedOther = try await download(pinnedToken, v2.release, v2.artifact)
            XCTAssertEqual(pinnedOther.status, .notFound)

            // Latest page: any active release of the app, including
            // one that is no longer the newest.
            let latestOld = try await download(latestToken, v1.release, v1.artifact)
            XCTAssertEqual(latestOld.status, .ok)
            let latestNew = try await download(latestToken, v2.release, v2.artifact)
            XCTAssertEqual(latestNew.status, .ok)

            // Another app's release is never handed out.
            let otherAppDownload = try await download(latestToken, other.release, other.artifact)
            XCTAssertEqual(otherAppDownload.status, .notFound)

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
            XCTAssertEqual(pinnedIcon.status, .ok)
            XCTAssertEqual(
                pinnedIcon.header("X-Accel-Redirect"),
                "/\(androidApp.id)/icon-v1/icon.png"
            )
            let pinnedOtherIcon = try await icon(pinnedToken, v2.release.id)
            XCTAssertEqual(pinnedOtherIcon.status, .ok)
            XCTAssertEqual(pinnedOtherIcon.data, fallback.data)

            // Latest page icon: an older active release's icon URL
            // keeps working after a newer release was uploaded.
            let latestOldIcon = try await icon(latestToken, v1.release.id)
            XCTAssertEqual(latestOldIcon.status, .ok)
            XCTAssertEqual(
                latestOldIcon.header("X-Accel-Redirect"),
                "/\(androidApp.id)/icon-v1/icon.png"
            )
            let otherAppIcon = try await icon(latestToken, other.release.id)
            XCTAssertEqual(otherAppIcon.status, .ok)
            XCTAssertEqual(otherAppIcon.data, fallback.data)
            let missingIcon = try await icon(latestToken, 999_999)
            XCTAssertEqual(missingIcon.status, .ok)
            XCTAssertEqual(missingIcon.data, fallback.data)

            // A user without view permission gets 403 on the
            // download and icon routes too, not only on the data.
            let otherAuth = try await testLogin(client, email: "other@example.com")
            let deniedDownload = try await testCall(
                client, .get,
                "/d/\(pinnedToken)/releases/\(v1.release.id)/artifacts/\(v1.artifact.id)",
                cookie: otherAuth.cookie
            )
            XCTAssertEqual(deniedDownload.status, .forbidden)
            let deniedIcon = try await testCall(
                client, .get,
                "/d/\(pinnedToken)/releases/\(v1.release.id)/icon.png",
                cookie: otherAuth.cookie
            )
            XCTAssertEqual(deniedIcon.status, .forbidden)

            // After revocation the download and icon routes answer
            // 410 as well.
            _ = try await testCall(
                client, .post, "/api/pages/\(pinnedPage.json["id"] as! Int)/revoke",
                cookie: admin.cookie, csrf: admin.csrf
            )
            let goneDownload = try await download(pinnedToken, v1.release, v1.artifact)
            XCTAssertEqual(goneDownload.status, .gone)
            let goneIcon = try await icon(pinnedToken, v1.release.id)
            XCTAssertEqual(goneIcon.status, .gone)
        }
    }

    func testSessionDownloadRejectsIOSInactiveAndOtherApp() async throws {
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
            XCTAssertEqual(iosDownload.status, .notFound)

            // An inactive release of the page's app is a 409.
            let inactive = try await testCall(
                client, .get,
                "/d/\(androidPage.json["page_token"] as! String)/releases/\(disabled.release.id)/artifacts/\(disabled.artifact.id)",
                cookie: testerAuth.cookie
            )
            XCTAssertEqual(inactive.status, .conflict)

            // Another app's release ID on this page is a 404.
            let otherApp = try await testCall(
                client, .get,
                "/d/\(androidPage.json["page_token"] as! String)/releases/\(iosRelease.release.id)/artifacts/\(iosRelease.artifact.id)",
                cookie: testerAuth.cookie
            )
            XCTAssertEqual(otherApp.status, .notFound)
        }
    }

    /// A disabled pinned release: download-unavailable with no token
    /// issued, issued tokens rejected. Also covers that re-pinning
    /// does not invalidate an issued token.
    func testDisabledPinnedReleaseIsDownloadUnavailable() async throws {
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
            XCTAssertNotNil(manifestURL)
            let manifestPath = String(manifestURL!.dropFirst("https://ota.example.com".count))

            // Re-pinning does not invalidate the issued token: it
            // stays valid for the old release until it expires.
            let repinned = try await testCall(
                client, .patch, "/api/pages/\(pageID)",
                json: ["pinned_release_id": v2.release.id],
                cookie: admin.cookie, csrf: admin.csrf
            )
            XCTAssertEqual(repinned.status, .ok, "\(repinned.json)")
            let oldTokenManifest = try await testCall(client, .get, manifestPath)
            XCTAssertEqual(oldTokenManifest.status, .ok)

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
            XCTAssertEqual(unavailable.status, .ok, "\(unavailable.json)")
            let releaseJSON = unavailable.json["release"] as? [String: Any]
            XCTAssertEqual(releaseJSON?["id"] as? Int, v1.release.id)
            XCTAssertEqual(releaseJSON?["download_available"] as? Bool, false)
            let unavailableArtifacts = releaseJSON?["artifacts"] as? [[String: Any]]
            XCTAssertNil(unavailableArtifacts?.first?["manifest_url"])
            XCTAssertNil(unavailableArtifacts?.first?["install_url"])
            XCTAssertNil(unavailableArtifacts?.first?["download_url"])

            // The previously issued token is now rejected.
            let afterDisable = try await testCall(client, .get, manifestPath)
            XCTAssertEqual(afterDisable.status, .forbidden)

        }
    }

    func testPagePatchValidationWithDisabledPinnedRelease() async throws {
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
            XCTAssertEqual(renamed.status, .ok, "\(renamed.json)")
            XCTAssertEqual(renamed.json["name"] as? String, "顧客確認用")
            XCTAssertEqual(renamed.json["pinned_release_id"] as? Int, v1.release.id)

            // PATCH validation.
            let contradictory = try await testCall(
                client, .patch, "/api/pages/\(pageID)",
                json: ["release_mode": "latest", "pinned_release_id": v2.release.id],
                cookie: admin.cookie, csrf: admin.csrf
            )
            XCTAssertEqual(contradictory.status, .badRequest)
            let pastExpiry = try await testCall(
                client, .patch, "/api/pages/\(pageID)",
                json: ["expires_at": "2020-01-01T00:00:00Z"],
                cookie: admin.cookie, csrf: admin.csrf
            )
            XCTAssertEqual(pastExpiry.status, .badRequest)
            let otherAppPin = try await testCall(
                client, .patch, "/api/pages/\(pageID)",
                json: ["pinned_release_id": other.release.id],
                cookie: admin.cookie, csrf: admin.csrf
            )
            XCTAssertEqual(otherAppPin.status, .badRequest)

            // pinned_release_id: null returns the page to latest.
            let backToLatest = try await testCall(
                client, .patch, "/api/pages/\(pageID)",
                json: ["pinned_release_id": NSNull()],
                cookie: admin.cookie, csrf: admin.csrf
            )
            XCTAssertEqual(backToLatest.status, .ok, "\(backToLatest.json)")
            XCTAssertEqual(backToLatest.json["release_mode"] as? String, "latest")
            XCTAssertNil(backToLatest.json["pinned_release_id"])
            let latestView = try await testCall(
                client, .get, "/api/distribution-pages/\(pageToken)",
                cookie: testerAuth.cookie
            )
            XCTAssertEqual(
                (latestView.json["release"] as? [String: Any])?["id"] as? Int,
                v2.release.id
            )
            XCTAssertEqual(
                (latestView.json["release"] as? [String: Any])?["download_available"] as? Bool,
                true
            )
        }
    }

    func testAccelRedirectPathAndContentDisposition() {
        let buildsDir = "/srv/builds"
        XCTAssertNil(accelRedirectPath(buildsDir: buildsDir, storagePath: ""))
        XCTAssertNil(accelRedirectPath(buildsDir: buildsDir, storagePath: "/etc/passwd"))
        XCTAssertNil(accelRedirectPath(buildsDir: buildsDir, storagePath: "../secret"))
        XCTAssertNil(accelRedirectPath(buildsDir: buildsDir, storagePath: "1/../secret"))
        XCTAssertNil(accelRedirectPath(buildsDir: buildsDir, storagePath: "1//app.apk"))
        XCTAssertNil(accelRedirectPath(buildsDir: buildsDir, storagePath: "1/./app.apk"))
        XCTAssertEqual(
            accelRedirectPath(buildsDir: buildsDir, storagePath: "1/uuid/app.apk"),
            "/1/uuid/app.apk"
        )
        // Spaces, # and % are percent-encoded per segment.
        XCTAssertEqual(
            accelRedirectPath(buildsDir: buildsDir, storagePath: "1/dir name/file #1%.apk"),
            "/1/dir%20name/file%20%231%25.apk"
        )
        XCTAssertEqual(
            accelRedirectPath(buildsDir: buildsDir, storagePath: "1/アプリ.apk"),
            "/1/%E3%82%A2%E3%83%97%E3%83%AA.apk"
        )

        // Non-ASCII file names: ASCII fallback plus RFC 5987 form.
        XCTAssertEqual(
            contentDisposition(fileName: "アプリ.apk"),
            "attachment; filename=\"___.apk\"; "
                + "filename*=UTF-8''%E3%82%A2%E3%83%97%E3%83%AA.apk"
        )
        XCTAssertEqual(
            contentDisposition(fileName: "app.apk"),
            "attachment; filename=\"app.apk\"; filename*=UTF-8''app.apk"
        )
    }

    func testDownloadTokenVerifiesAcrossKeyGenerations() throws {
        // Issued under generation 1 (the test env's key).
        let oldKeys = try KeyStore(
            masterKeyBase64: Data(repeating: 9, count: 32).base64EncodedString(),
            generation: 1
        )
        let oldToken = try DownloadToken.issue(
            userID: 1, pageID: 2, releaseID: 3, keys: oldKeys
        )
        XCTAssertTrue(oldToken.hasPrefix("v1.1."), oldToken)

        // After rotation the store holds both generations: the old
        // token still verifies, new tokens use the new generation.
        let rotatedKeys = try KeyStore(
            masterKeys: [
                1: Data(repeating: 9, count: 32).base64EncodedString(),
                2: Data(repeating: 7, count: 32).base64EncodedString(),
            ],
            currentGeneration: 2
        )
        XCTAssertEqual(DownloadToken.verify(oldToken, keys: rotatedKeys)?.releaseID, 3)
        let newToken = try DownloadToken.issue(
            userID: 1, pageID: 2, releaseID: 3, keys: rotatedKeys
        )
        XCTAssertTrue(newToken.hasPrefix("v1.2."), newToken)
        XCTAssertNotNil(DownloadToken.verify(newToken, keys: rotatedKeys))
        // A store without the token's generation cannot verify it.
        XCTAssertNil(DownloadToken.verify(newToken, keys: oldKeys))
    }

    func testHeadRequestsHaveEmptyBodyAndAreNotRecordedAsInstallEvents() async throws {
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
            XCTAssertEqual(manifestHead.status, .ok)
            XCTAssertTrue(manifestHead.data.isEmpty)
            XCTAssertGreaterThan(
                Int(manifestHead.header("Content-Length") ?? "") ?? 0, 0
            )
            let ipaHead = try await testCall(
                client, .head,
                manifestPath.replacingOccurrences(
                    of: "manifest.plist", with: "app.ipa"
                )
            )
            XCTAssertEqual(ipaHead.status, .ok)
            XCTAssertTrue(ipaHead.data.isEmpty)
            // Error responses to HEAD requests are bodyless too.
            let manifestErrorHead = try await testCall(
                client, .head, "/i/invalid-token/manifest.plist"
            )
            XCTAssertEqual(manifestErrorHead.status, .unauthorized)
            XCTAssertTrue(manifestErrorHead.data.isEmpty)
            let downloadHead = try await testCall(
                client, .head,
                "/d/\(androidPage.json["page_token"] as! String)/releases/\(androidRelease.release.id)/artifacts/\(androidRelease.artifact.id)",
                cookie: testerAuth.cookie
            )
            XCTAssertEqual(downloadHead.status, .ok)
            XCTAssertTrue(downloadHead.data.isEmpty)
        }

        let manifestEvents = try await installEventCount(env: env, kind: "manifest")
        let fileEvents = try await installEventCount(env: env, kind: "file")
        XCTAssertEqual(manifestEvents, 0)
        XCTAssertEqual(fileEvents, 0)
    }

    func testHomeAndDistributionByID() async throws {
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
            XCTAssertEqual(
                pages?.first?["icon_url"] as? String,
                "/distribution/\(pageID)/releases/\(new.release.id)/icon.png"
            )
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

    /// The ID path is connected to the same pinned-page rules as
    /// the token path (checked in full in DistributionTests):
    /// history, downloads, icons and download-token issuance, plus
    /// 403 without view permission and 410 for revoked/expired
    /// pages on the download and icon routes as well as the data.
    func testPinnedPageIDPathRules() async throws {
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
            XCTAssertEqual(created.status, .created, "\(created.json)")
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
            XCTAssertEqual(iosCreated.status, .created, "\(iosCreated.json)")
            let iosPageID = iosCreated.json["id"] as! Int

            let testerAuth = try await testLogin(client, email: "tester@example.com")

            // History lists only the pinned release on the ID path.
            // The full pinned-page rules are checked on the token path
            // in DistributionTests; here only that the ID path is
            // connected to the same implementation.
            let distribution = try await testCall(
                client, .get, "/api/distribution/\(pageID)", cookie: testerAuth.cookie
            )
            XCTAssertEqual(distribution.status, .ok, "\(distribution.json)")
            let history = distribution.json["history"] as? [[String: Any]]
            XCTAssertEqual(history?.compactMap { $0["version"] as? String }, ["1.0"])
            // iOS: no download token is issued for the newer release.
            let iosDistribution = try await testCall(
                client, .get, "/api/distribution/\(iosPageID)", cookie: testerAuth.cookie
            )
            let iosHistory = iosDistribution.json["history"] as? [[String: Any]]
            XCTAssertEqual(iosHistory?.compactMap { $0["version"] as? String }, ["1.0"])
            let iosArtifacts = iosHistory?.first?["artifacts"] as? [[String: Any]]
            XCTAssertNotNil(iosArtifacts?.first?["manifest_url"] as? String)

            // Downloads on the ID path: the pinned release works,
            // the newer one is 404.
            let pinnedDownload = try await testCall(
                client, .get,
                "/distribution/\(pageID)/releases/\(old.release.id)/artifacts/\(old.artifact.id)",
                cookie: testerAuth.cookie
            )
            XCTAssertEqual(pinnedDownload.status, .ok)
            let deniedDownload = try await testCall(
                client, .get,
                "/distribution/\(pageID)/releases/\(new.release.id)/artifacts/\(new.artifact.id)",
                cookie: testerAuth.cookie
            )
            XCTAssertEqual(deniedDownload.status, .notFound)

            // Icons on the ID path: the pinned release's icon, the
            // fallback image for the newer release.
            let fallback = try await testCall(client, .get, "/assets/fallback-icon.png")
            let icon = try await testCall(
                client, .get,
                "/distribution/\(pageID)/releases/\(old.release.id)/icon.png",
                cookie: testerAuth.cookie
            )
            XCTAssertEqual(icon.status, .ok)
            XCTAssertNotNil(icon.header("x-accel-redirect"))
            let otherIcon = try await testCall(
                client, .get,
                "/distribution/\(pageID)/releases/\(new.release.id)/icon.png",
                cookie: testerAuth.cookie
            )
            XCTAssertEqual(otherIcon.status, .ok)
            XCTAssertNil(otherIcon.header("x-accel-redirect"))
            XCTAssertEqual(otherIcon.data, fallback.data)

            // A user without view permission gets 403 on the ID
            // path: data, download, icon and the page icon.
            let otherAuth = try await testLogin(client, email: "other@example.com")
            let denied = try await testCall(
                client, .get, "/api/distribution/\(pageID)", cookie: otherAuth.cookie
            )
            XCTAssertEqual(denied.status, .forbidden)
            let deniedDownload403 = try await testCall(
                client, .get,
                "/distribution/\(pageID)/releases/\(old.release.id)/artifacts/\(old.artifact.id)",
                cookie: otherAuth.cookie
            )
            XCTAssertEqual(deniedDownload403.status, .forbidden)
            let deniedIcon = try await testCall(
                client, .get,
                "/distribution/\(pageID)/releases/\(old.release.id)/icon.png",
                cookie: otherAuth.cookie
            )
            XCTAssertEqual(deniedIcon.status, .forbidden)
            let deniedPageIcon = try await testCall(
                client, .get, "/distribution/\(pageID)/icon.png",
                cookie: otherAuth.cookie
            )
            XCTAssertEqual(deniedPageIcon.status, .forbidden)

            // Revoked page: 410 on the ID path.
            let revoked = try await testCall(
                client, .post, "/api/pages/\(pageID)/revoke",
                cookie: admin.cookie, csrf: admin.csrf
            )
            XCTAssertEqual(revoked.status, .ok, "\(revoked.json)")
            let gone = try await testCall(
                client, .get, "/api/distribution/\(pageID)", cookie: testerAuth.cookie
            )
            XCTAssertEqual(gone.status, .gone)
            let goneDownload = try await testCall(
                client, .get,
                "/distribution/\(pageID)/releases/\(old.release.id)/artifacts/\(old.artifact.id)",
                cookie: testerAuth.cookie
            )
            XCTAssertEqual(goneDownload.status, .gone)
            let goneIcon = try await testCall(
                client, .get,
                "/distribution/\(pageID)/releases/\(old.release.id)/icon.png",
                cookie: testerAuth.cookie
            )
            XCTAssertEqual(goneIcon.status, .gone)
            let gonePageIcon = try await testCall(
                client, .get, "/distribution/\(pageID)/icon.png",
                cookie: testerAuth.cookie
            )
            XCTAssertEqual(gonePageIcon.status, .gone)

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
            XCTAssertEqual(expiredGone.status, .gone)
            let expiredDownload = try await testCall(
                client, .get,
                "/distribution/\(expiringID)/releases/\(old.release.id)/artifacts/\(old.artifact.id)",
                cookie: testerAuth.cookie
            )
            XCTAssertEqual(expiredDownload.status, .gone)
            let expiredIcon = try await testCall(
                client, .get,
                "/distribution/\(expiringID)/releases/\(old.release.id)/icon.png",
                cookie: testerAuth.cookie
            )
            XCTAssertEqual(expiredIcon.status, .gone)
        }
    }

    func testPinnedPageIconFallsBackWhenPinnedReleaseDisabled() async throws {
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
            XCTAssertEqual(activeIcon.status, .ok)
            XCTAssertEqual(
                activeIcon.header("X-Accel-Redirect"),
                "/\(androidApp.id)/icon-v1/icon.png"
            )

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
            XCTAssertEqual(disabledIcon.status, .ok)
            XCTAssertEqual(disabledIcon.data, fallback.data)
            XCTAssertNil(disabledIcon.header("X-Accel-Redirect"))

            // The page-ID path shares the same handling.
            let pageID = pinnedPage.json["id"] as! Int
            let disabledIconByID = try await testCall(
                client, .get,
                "/distribution/\(pageID)/releases/\(v1.release.id)/icon.png",
                cookie: testerAuth.cookie
            )
            XCTAssertEqual(disabledIconByID.status, .ok)
            XCTAssertEqual(disabledIconByID.data, fallback.data)
            XCTAssertNil(disabledIconByID.header("X-Accel-Redirect"))
        }
    }

}

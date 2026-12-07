import Foundation
import HTTPTypes
import Hummingbird
import HummingbirdTesting
import Logging
import NIOCore
import Testing

@testable import App

@Suite struct ReleaseTests {
    private func insertRelease(
        env: AppTestEnv, appID: Int, version: String, createdAt: String,
        isProtected: Bool = false, status: String = "active",
        profileExpiresAt: String? = nil
    ) async throws -> (release: ReleaseRecord, artifact: ArtifactRecord) {
        try await insertTestRelease(
            env: env, appID: appID, version: version,
            profileType: profileExpiresAt == nil ? nil : "adhoc",
            profileExpiresAt: profileExpiresAt, status: status,
            createdAt: createdAt, isProtected: isProtected,
            fixtureContent: "fixture"
        )
    }

    @Test func testAppManagementRequiresAdmin() async throws {
        let env = try await makeAppTestEnv()
        let app = makeTestApp(env)
        _ = try await seedTestUser(env: env, email: "admin@example.com", role: "admin")
        _ = try await seedTestUser(env: env, email: "tester@example.com", role: "tester")
        try await app.test(.router) { client in
            // Unauthenticated.
            let anon = try await testCall(client, .get, "/api/apps")
            #expect((anon.status) == (.unauthorized))

            // A tester session is not enough.
            let tester = try await testLogin(client, email: "tester@example.com")
            let forbidden = try await testCall(
                client, .post, "/api/apps",
                json: ["name": "App", "platform": "ios"], cookie: tester.cookie, csrf: tester.csrf
            )
            #expect((forbidden.status) == (.forbidden))

            // Admin can create, list and update.
            let admin = try await testLogin(client, email: "admin@example.com")
            let created = try await testCall(
                client, .post, "/api/apps",
                json: ["name": "My App", "platform": "ios", "bundle_id": "com.example.testapp"],
                cookie: admin.cookie, csrf: admin.csrf
            )
            #expect((created.status) == (.created), "create failed: \(created.json)")
            #expect((created.json["name"] as? String) == ("My App"))
            let appID = created.json["id"] as? Int
            #expect((appID) != nil)

            let list = try await testCall(client, .get, "/api/apps", cookie: admin.cookie)
            #expect((list.jsonArray.count) == (1))

            let updated = try await testCall(
                client, .patch, "/api/apps/\(appID!)",
                json: ["name": "Renamed"], cookie: admin.cookie, csrf: admin.csrf
            )
            #expect((updated.json["name"] as? String) == ("Renamed"))
        }
    }

    @Test func testPatchNullVersusOmitted() async throws {
        let env = try await makeAppTestEnv()
        let app = makeTestApp(env)
        _ = try await seedTestUser(env: env, email: "admin@example.com", role: "admin")
        // A desktop app: its bundle_id may be cleared (iOS/Android apps
        // require one; see testIOSAndAndroidAppsRequireBundleID).
        let appRecord = try await AppRepository(db: env.db)
            .create(name: "App", platform: "desktop", bundleID: "com.example.testapp")
        let (release, _) = try await ReleaseRepository(db: env.db).create(
            appID: appRecord.id, version: "1.0", buildNumber: "1", releaseNotes: "initial",
            uploadedByUserID: nil, uploadedByTokenID: nil, artifacts: []
        )
        try await app.test(.router) { client in
            let admin = try await testLogin(client, email: "admin@example.com")
            // Omitted keys keep their values.
            let keptApp = try await testCall(
                client, .patch, "/api/apps/\(appRecord.id)",
                json: ["name": "App"], cookie: admin.cookie, csrf: admin.csrf
            )
            #expect((keptApp.json["bundle_id"] as? String) == ("com.example.testapp"))
            // Explicit null clears.
            let clearedApp = try await testCall(
                client, .patch, "/api/apps/\(appRecord.id)",
                json: ["bundle_id": NSNull()], cookie: admin.cookie, csrf: admin.csrf
            )
            #expect((clearedApp.status) == (.ok), "patch failed: \(clearedApp.json)")
            #expect((clearedApp.json["bundle_id"] as? String) == nil)

            let keptRelease = try await testCall(
                client, .patch, "/api/releases/\(release.id)",
                json: ["status": "active"], cookie: admin.cookie, csrf: admin.csrf
            )
            #expect((keptRelease.json["release_notes"] as? String) == ("initial"))
            let clearedRelease = try await testCall(
                client, .patch, "/api/releases/\(release.id)",
                json: ["release_notes": NSNull()], cookie: admin.cookie, csrf: admin.csrf
            )
            #expect((clearedRelease.status) == (.ok), "patch failed: \(clearedRelease.json)")
            #expect((clearedRelease.json["release_notes"] as? String) == nil)
        }
    }

    @Test func testIOSAndAndroidAppsRequireBundleID() async throws {
        let env = try await makeAppTestEnv()
        let app = makeTestApp(env)
        let admin = try await seedTestUser(env: env, email: "admin@example.com", role: "admin")
        let apps = AppRepository(db: env.db)
        let desktopApp = try await apps.create(name: "Desktop", platform: "desktop", bundleID: nil)
        let iosApp = try await apps.create(name: "iOS", platform: "ios", bundleID: "com.example.testapp")
        try await app.test(.router) { client in
            let session = try await testLogin(client, email: "admin@example.com")
            // Creating an iOS / Android app without a bundle ID (absent,
            // null or blank) is rejected; a desktop app needs none.
            for platform in ["ios", "android"] {
                for json: [String: Any] in [
                    ["name": "X", "platform": platform],
                    ["name": "X", "platform": platform, "bundle_id": NSNull()],
                    ["name": "X", "platform": platform, "bundle_id": "  "],
                ] {
                    let result = try await testCall(
                        client, .post, "/api/apps", json: json, cookie: session.cookie, csrf: session.csrf
                    )
                    #expect((result.status) == (.badRequest), "\(json): \(result.json)")
                }
            }
            let desktop = try await testCall(
                client, .post, "/api/apps",
                json: ["name": "D", "platform": "desktop"], cookie: session.cookie, csrf: session.csrf
            )
            #expect((desktop.status) == (.created), "desktop create failed: \(desktop.json)")

            // Clearing the bundle ID of an iOS app is rejected.
            let cleared = try await testCall(
                client, .patch, "/api/apps/\(iosApp.id)",
                json: ["bundle_id": NSNull()], cookie: session.cookie, csrf: session.csrf
            )
            #expect((cleared.status) == (.badRequest))
            // So is switching a desktop app without one to Android...
            let switched = try await testCall(
                client, .patch, "/api/apps/\(desktopApp.id)",
                json: ["platform": "android"], cookie: session.cookie, csrf: session.csrf
            )
            #expect((switched.status) == (.badRequest))
            // ...unless the bundle ID comes with the change.
            let switchedWithID = try await testCall(
                client, .patch, "/api/apps/\(desktopApp.id)",
                json: ["platform": "android", "bundle_id": "com.example.androidapp"],
                cookie: session.cookie, csrf: session.csrf
            )
            #expect((switchedWithID.status) == (.ok), "switch failed: \(switchedWithID.json)")
        }
        let unchanged = try await apps.findByID(iosApp.id)
        #expect((unchanged?.bundleID) == ("com.example.testapp"))

        // An iOS app row that still lacks a bundle ID (written before the
        // check existed) cannot take uploads: the IPA would go unchecked.
        try await env.db.execute("UPDATE apps SET bundle_id = NULL WHERE id = ?", [.integer(iosApp.id)])
        let token = try await APITokenRepository(db: env.db).create(
            name: "CI", kind: "upload", appID: iosApp.id, createdByUserID: admin.id,
            expiresAt: Date().addingTimeInterval(3600)
        )
        try await app.test(.router) { client in
            let (body, contentType) = multipartBody(parts: [
                (name: "file", filename: "app.ipa", contentType: "application/octet-stream", data: try Fixtures.ipa())
            ])
            let result = try await testCall(
                client, .post, "/api/apps/\(iosApp.id)/releases",
                rawBody: body, contentType: contentType, authorization: "Bearer \(token.value)"
            )
            #expect((result.status) == (.badRequest), "expected 400, got \(result.status): \(result.json)")
        }
        let releases = try await ReleaseRepository(db: env.db).list(appID: iosApp.id)
        #expect((releases.count) == (0))
    }

    @Test func testPlatformCannotChangeAfterReleaseExists() async throws {
        let env = try await makeAppTestEnv()
        let app = makeTestApp(env)
        _ = try await seedTestUser(env: env, email: "admin@example.com", role: "admin")
        let apps = AppRepository(db: env.db)
        let appRecord = try await apps.create(name: "App", platform: "ios", bundleID: "com.example.testapp")
        _ = try await ReleaseRepository(db: env.db).create(
            appID: appRecord.id, version: "1.0", buildNumber: "1", releaseNotes: nil,
            uploadedByUserID: nil, uploadedByTokenID: nil, artifacts: []
        )
        try await app.test(.router) { client in
            let admin = try await testLogin(client, email: "admin@example.com")
            // Changing the platform is a conflict once a release exists,
            // even when the rest of the request is valid.
            let changed = try await testCall(
                client, .patch, "/api/apps/\(appRecord.id)",
                json: ["name": "Renamed", "platform": "android", "bundle_id": "com.example.androidapp"],
                cookie: admin.cookie, csrf: admin.csrf
            )
            #expect((changed.status) == (.conflict), "patch failed: \(changed.json)")
            // Naming the current platform and editing other fields is fine.
            let samePlatform = try await testCall(
                client, .patch, "/api/apps/\(appRecord.id)",
                json: ["name": "Renamed", "platform": "ios"],
                cookie: admin.cookie, csrf: admin.csrf
            )
            #expect((samePlatform.status) == (.ok), "patch failed: \(samePlatform.json)")
            #expect((samePlatform.json["name"] as? String) == ("Renamed"))
            #expect((samePlatform.json["platform"] as? String) == ("ios"))
        }
        // The repository refuses too, so a release registered between the
        // route's check and the UPDATE is not left under another platform.
        let refused = try await apps.update(
            id: appRecord.id, name: nil, platform: "desktop", bundleID: .some(nil)
        )
        #expect((refused?.platform) == ("ios"))
        #expect((refused?.bundleID) == ("com.example.testapp"))
    }

    @Test func testReleaseRegistrationRefusesPlatformChangedDuringUpload() async throws {
        let env = try await makeAppTestEnv()
        let apps = AppRepository(db: env.db)
        let appRecord = try await apps.create(
            name: "App", platform: "ios", bundleID: "com.example.testapp"
        )
        // The upload started while the app was iOS; before registration,
        // the still release-less app was switched to Android.
        _ = try await apps.update(
            id: appRecord.id, name: nil, platform: "android",
            bundleID: .some("com.example.androidapp")
        )

        do {
            _ = try await ReleaseRepository(db: env.db).create(
                appID: appRecord.id, expectedPlatform: "ios",
                version: "1.0", buildNumber: "1", releaseNotes: nil,
                uploadedByUserID: nil, uploadedByTokenID: nil, artifacts: []
            )
            Issue.record("expected platformChanged")
        } catch let error as ReleaseRepositoryError {
            #expect((error) == (.platformChanged))
        }
        let refusedReleases = try await ReleaseRepository(db: env.db).list(appID: appRecord.id)
        #expect((refusedReleases.count) == (0))

        // Registering against the current platform still works.
        _ = try await ReleaseRepository(db: env.db).create(
            appID: appRecord.id, expectedPlatform: "android",
            version: "1.0", buildNumber: "1", releaseNotes: nil,
            uploadedByUserID: nil, uploadedByTokenID: nil, artifacts: []
        )
        let releases = try await ReleaseRepository(db: env.db).list(appID: appRecord.id)
        #expect((releases.count) == (1))
    }

    @Test func testDeletedReleaseStatusCannotChange() async throws {
        let env = try await makeAppTestEnv()
        let app = makeTestApp(env)
        _ = try await seedTestUser(env: env, email: "admin@example.com", role: "admin")
        let appRecord = try await AppRepository(db: env.db)
            .create(name: "App", platform: "ios", bundleID: "com.example.testapp")
        let (release, _) = try await ReleaseRepository(db: env.db).create(
            appID: appRecord.id, version: "1.0", buildNumber: "1", releaseNotes: "initial",
            uploadedByUserID: nil, uploadedByTokenID: nil, artifacts: []
        )
        try await env.db.execute("UPDATE releases SET status = 'deleted' WHERE id = ?", [.integer(release.id)])
        try await app.test(.router) { client in
            let admin = try await testLogin(client, email: "admin@example.com")
            for status in ["active", "disabled"] {
                let result = try await testCall(
                    client, .patch, "/api/releases/\(release.id)",
                    json: ["status": status], cookie: admin.cookie, csrf: admin.csrf
                )
                #expect((result.status) == (.conflict), "\(status): \(result.json)")
            }
            // Editing the notes of a deleted release is still allowed.
            let notes = try await testCall(
                client, .patch, "/api/releases/\(release.id)",
                json: ["release_notes": "kept for the record"], cookie: admin.cookie, csrf: admin.csrf
            )
            #expect((notes.status) == (.ok), "notes edit failed: \(notes.json)")
            #expect((notes.json["status"] as? String) == ("deleted"))
        }
        // The repository refuses too, so a release deleted by the retention
        // job between the route's check and the UPDATE stays deleted.
        let revived = try await ReleaseRepository(db: env.db)
            .update(id: release.id, releaseNotes: nil, status: "active", isProtected: nil)
        #expect((revived?.status) == ("deleted"))
    }

    @Test func testAppUpdatedAuditLogRecordsChanges() async throws {
        let env = try await makeAppTestEnv()
        let app = makeTestApp(env)
        _ = try await seedTestUser(env: env, email: "admin@example.com", role: "admin")
        let appRecord = try await AppRepository(db: env.db)
            .create(name: "App", platform: "ios", bundleID: "com.example.old")
        try await app.test(.router) { client in
            let admin = try await testLogin(client, email: "admin@example.com")
            let updated = try await testCall(
                client, .patch, "/api/apps/\(appRecord.id)",
                json: [
                    "name": "Renamed",
                    "platform": "android",
                    "bundle_id": "com.example.new",
                ],
                cookie: admin.cookie, csrf: admin.csrf
            )
            #expect((updated.status) == (.ok), "patch failed: \(updated.json)")

            let cleared = try await testCall(
                client, .patch, "/api/apps/\(appRecord.id)",
                // iOS / Android apps need a bundle ID, so it is cleared
                // together with a switch to desktop.
                json: ["platform": "desktop", "bundle_id": NSNull()], cookie: admin.cookie, csrf: admin.csrf
            )
            #expect((cleared.status) == (.ok), "patch failed: \(cleared.json)")
        }

        let rows = try await env.db.query(
            """
            SELECT details FROM audit_logs
            WHERE action = 'app.updated' AND target_id = ?
            ORDER BY id
            """,
            [.integer(appRecord.id)]
        )
        #expect((rows.count) == (2))
        let details = try rows.map { row in
            let json = try #require(row.column("details")?.string)
            return try JSONDecoder().decode([String: String].self, from: Data(json.utf8))
        }
        #expect(
            (details[0])
                == ([
                    "name": "Renamed",
                    "platform": "android",
                    "bundle_id": "com.example.new",
                ]))
        #expect((details[1]) == (["platform": "desktop", "bundle_id": "(cleared)"]))
    }

    @Test func testProfileExpiryNotification() async throws {
        let env = try await makeAppTestEnv()
        _ = try await seedTestUser(env: env, email: "admin@example.com", role: "admin")
        let app = try await AppRepository(db: env.db)
            .create(name: "App", platform: "ios", bundleID: "com.example.testapp")
        let soon = Timestamp.format(Date().addingTimeInterval(10 * 24 * 3600))
        _ = try await insertRelease(
            env: env, appID: app.id, version: "1.0",
            createdAt: Timestamp.format(Date()), profileExpiresAt: soon
        )
        let sent = try await ReleaseMaintenance.notifyExpiringProfiles(db: env.db, outbox: env.outbox)
        #expect((sent) == (1))
        let due = try await env.outbox.due()
        #expect((due.count) == (1))
        #expect((due.first?.mail?.recipient) == ("admin@example.com"))
    }

    @Test func testProfileExpiryNotificationNotRepeated() async throws {
        let env = try await makeAppTestEnv()
        _ = try await seedTestUser(env: env, email: "admin@example.com", role: "admin")
        let app = try await AppRepository(db: env.db)
            .create(name: "App", platform: "ios", bundleID: "com.example.testapp")
        let soon = Timestamp.format(Date().addingTimeInterval(10 * 24 * 3600))
        _ = try await insertRelease(
            env: env, appID: app.id, version: "1.0",
            createdAt: Timestamp.format(Date()), profileExpiresAt: soon
        )
        let first = try await ReleaseMaintenance.notifyExpiringProfiles(db: env.db, outbox: env.outbox)
        #expect((first) == (1))
        // The daily job runs again the next day: the same expiry must not
        // be mailed about again.
        let second = try await ReleaseMaintenance.notifyExpiringProfiles(db: env.db, outbox: env.outbox)
        #expect((second) == (0))
        let due = try await env.outbox.due()
        #expect((due.count) == (1))
    }

    @Test func testProfileExpiryNotificationRollsBackMailWhenRecordingFails() async throws {
        let env = try await makeAppTestEnv()
        _ = try await seedTestUser(env: env, email: "admin@example.com", role: "admin")
        let app = try await AppRepository(db: env.db)
            .create(name: "App", platform: "ios", bundleID: "com.example.testapp")
        let soon = Timestamp.format(Date().addingTimeInterval(10 * 24 * 3600))
        _ = try await insertRelease(
            env: env, appID: app.id, version: "1.0",
            createdAt: Timestamp.format(Date()), profileExpiresAt: soon
        )
        // Force the recording step to fail after the mail has been queued.
        // The queued mail must roll back with it, or the next daily job
        // would send the same notification again.
        try await env.db.execute(
            """
            CREATE TRIGGER fail_expiry_notification
            BEFORE INSERT ON expiry_notifications
            BEGIN
                SELECT RAISE(ABORT, 'forced failure');
            END
            """
        )

        do {
            _ = try await ReleaseMaintenance.notifyExpiringProfiles(db: env.db, outbox: env.outbox)
            Issue.record("expected notifyExpiringProfiles to throw")
        } catch {
            // Expected: the forced recording failure propagates.
        }

        let queued = try await env.outbox.count(status: "pending")
        #expect((queued) == (0))
        let recorded = try await env.db.query("SELECT COUNT(*) AS c FROM expiry_notifications")
        #expect((recorded.first?.column("c")?.integer) == (0))
    }
}

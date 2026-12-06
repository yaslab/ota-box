import Foundation
import HTTPTypes
import Hummingbird
import HummingbirdTesting
import Logging
import NIOCore
import XCTest

@testable import App


final class ReleaseTests: XCTestCase {
    private func insertRelease(
        env: AppTestEnv, appID: Int, version: String, createdAt: String,
        isProtected: Bool = false, status: String = "active",
        profileExpiresAt: String? = nil
    ) async throws -> (release: ReleaseRecord, artifact: ArtifactRecord) {
        let repo = ReleaseRepository(db: env.db)
        let storagePath = "\(appID)/fixture-\(version).ipa"
        let filePath = (env.config.buildsDir as NSString).appendingPathComponent(storagePath)
        try FileManager.default.createDirectory(
            at: URL(fileURLWithPath: filePath).deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data("fixture".utf8).write(to: URL(fileURLWithPath: filePath))
        let (release, artifacts) = try await repo.create(
            appID: appID, version: version, buildNumber: "1", releaseNotes: nil,
            uploadedByUserID: nil, uploadedByTokenID: nil,
            artifacts: [NewArtifact(
                kind: "ios-ipa", abi: nil, fileName: "app.ipa", storagePath: storagePath,
                size: 7, sha256: "00", contentType: "application/octet-stream",
                profileType: profileExpiresAt == nil ? nil : "adhoc",
                profileExpiresAt: profileExpiresAt, signingCertExpiresAt: nil,
                provisionedDevices: []
            )]
        )
        try await env.db.execute(
            "UPDATE releases SET created_at = ?, is_protected = ?, status = ? WHERE id = ?",
            [.text(createdAt), .integer(isProtected ? 1 : 0), .text(status), .integer(release.id)]
        )
        return (release, artifacts[0])
    }

    func testAppManagementRequiresAdmin() async throws {
        let env = try await makeAppTestEnv()
        let app = makeTestApp(env)
        _ = try await seedTestUser(env: env, email: "admin@example.com", role: "admin")
        _ = try await seedTestUser(env: env, email: "tester@example.com", role: "tester")
        try await app.test(.router) { client in
            // Unauthenticated.
            let anon = try await testCall(client, .get, "/api/apps")
            XCTAssertEqual(anon.status, .unauthorized)

            // A tester session is not enough.
            let tester = try await testLogin(client, email: "tester@example.com")
            let forbidden = try await testCall(
                client, .post, "/api/apps",
                json: ["name": "App", "platform": "ios"], cookie: tester.cookie, csrf: tester.csrf
            )
            XCTAssertEqual(forbidden.status, .forbidden)

            // Admin can create, list and update.
            let admin = try await testLogin(client, email: "admin@example.com")
            let created = try await testCall(
                client, .post, "/api/apps",
                json: ["name": "My App", "platform": "ios", "bundle_id": "com.example.testapp"],
                cookie: admin.cookie, csrf: admin.csrf
            )
            XCTAssertEqual(created.status, .created, "create failed: \(created.json)")
            XCTAssertEqual(created.json["name"] as? String, "My App")
            let appID = created.json["id"] as? Int
            XCTAssertNotNil(appID)

            let list = try await testCall(client, .get, "/api/apps", cookie: admin.cookie)
            XCTAssertEqual(list.jsonArray.count, 1)

            let updated = try await testCall(
                client, .patch, "/api/apps/\(appID!)",
                json: ["name": "Renamed"], cookie: admin.cookie, csrf: admin.csrf
            )
            XCTAssertEqual(updated.json["name"] as? String, "Renamed")
        }
    }

    func testPatchNullVersusOmitted() async throws {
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
            XCTAssertEqual(keptApp.json["bundle_id"] as? String, "com.example.testapp")
            // Explicit null clears.
            let clearedApp = try await testCall(
                client, .patch, "/api/apps/\(appRecord.id)",
                json: ["bundle_id": NSNull()], cookie: admin.cookie, csrf: admin.csrf
            )
            XCTAssertEqual(clearedApp.status, .ok, "patch failed: \(clearedApp.json)")
            XCTAssertNil(clearedApp.json["bundle_id"] as? String)

            let keptRelease = try await testCall(
                client, .patch, "/api/releases/\(release.id)",
                json: ["status": "active"], cookie: admin.cookie, csrf: admin.csrf
            )
            XCTAssertEqual(keptRelease.json["release_notes"] as? String, "initial")
            let clearedRelease = try await testCall(
                client, .patch, "/api/releases/\(release.id)",
                json: ["release_notes": NSNull()], cookie: admin.cookie, csrf: admin.csrf
            )
            XCTAssertEqual(clearedRelease.status, .ok, "patch failed: \(clearedRelease.json)")
            XCTAssertNil(clearedRelease.json["release_notes"] as? String)
        }
    }

    func testIOSAndAndroidAppsRequireBundleID() async throws {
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
                    XCTAssertEqual(result.status, .badRequest, "\(json): \(result.json)")
                }
            }
            let desktop = try await testCall(
                client, .post, "/api/apps",
                json: ["name": "D", "platform": "desktop"], cookie: session.cookie, csrf: session.csrf
            )
            XCTAssertEqual(desktop.status, .created, "desktop create failed: \(desktop.json)")

            // Clearing the bundle ID of an iOS app is rejected.
            let cleared = try await testCall(
                client, .patch, "/api/apps/\(iosApp.id)",
                json: ["bundle_id": NSNull()], cookie: session.cookie, csrf: session.csrf
            )
            XCTAssertEqual(cleared.status, .badRequest)
            // So is switching a desktop app without one to Android...
            let switched = try await testCall(
                client, .patch, "/api/apps/\(desktopApp.id)",
                json: ["platform": "android"], cookie: session.cookie, csrf: session.csrf
            )
            XCTAssertEqual(switched.status, .badRequest)
            // ...unless the bundle ID comes with the change.
            let switchedWithID = try await testCall(
                client, .patch, "/api/apps/\(desktopApp.id)",
                json: ["platform": "android", "bundle_id": "com.example.androidapp"],
                cookie: session.cookie, csrf: session.csrf
            )
            XCTAssertEqual(switchedWithID.status, .ok, "switch failed: \(switchedWithID.json)")
        }
        let unchanged = try await apps.findByID(iosApp.id)
        XCTAssertEqual(unchanged?.bundleID, "com.example.testapp")

        // An iOS app row that still lacks a bundle ID (written before the
        // check existed) cannot take uploads: the IPA would go unchecked.
        try await env.db.execute("UPDATE apps SET bundle_id = NULL WHERE id = ?", [.integer(iosApp.id)])
        let token = try await APITokenRepository(db: env.db).create(
            name: "CI", kind: "upload", appID: iosApp.id, createdByUserID: admin.id,
            expiresAt: Date().addingTimeInterval(3600)
        )
        try await app.test(.router) { client in
            let (body, contentType) = multipartBody(parts: [
                (name: "file", filename: "app.ipa", contentType: "application/octet-stream", data: try Fixtures.ipa()),
            ])
            let result = try await testCall(
                client, .post, "/api/apps/\(iosApp.id)/releases",
                rawBody: body, contentType: contentType, authorization: "Bearer \(token.value)"
            )
            XCTAssertEqual(result.status, .badRequest, "expected 400, got \(result.status): \(result.json)")
        }
        let releases = try await ReleaseRepository(db: env.db).list(appID: iosApp.id)
        XCTAssertEqual(releases.count, 0)
    }


    func testPlatformCannotChangeAfterReleaseExists() async throws {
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
            XCTAssertEqual(changed.status, .conflict, "patch failed: \(changed.json)")
            // Naming the current platform and editing other fields is fine.
            let samePlatform = try await testCall(
                client, .patch, "/api/apps/\(appRecord.id)",
                json: ["name": "Renamed", "platform": "ios"],
                cookie: admin.cookie, csrf: admin.csrf
            )
            XCTAssertEqual(samePlatform.status, .ok, "patch failed: \(samePlatform.json)")
            XCTAssertEqual(samePlatform.json["name"] as? String, "Renamed")
            XCTAssertEqual(samePlatform.json["platform"] as? String, "ios")
        }
        // The repository refuses too, so a release registered between the
        // route's check and the UPDATE is not left under another platform.
        let refused = try await apps.update(
            id: appRecord.id, name: nil, platform: "desktop", bundleID: .some(nil)
        )
        XCTAssertEqual(refused?.platform, "ios")
        XCTAssertEqual(refused?.bundleID, "com.example.testapp")
    }


    func testReleaseRegistrationRefusesPlatformChangedDuringUpload() async throws {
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
            XCTFail("expected platformChanged")
        } catch let error as ReleaseRepositoryError {
            XCTAssertEqual(error, .platformChanged)
        }
        let refusedReleases = try await ReleaseRepository(db: env.db).list(appID: appRecord.id)
        XCTAssertEqual(refusedReleases.count, 0)

        // Registering against the current platform still works.
        _ = try await ReleaseRepository(db: env.db).create(
            appID: appRecord.id, expectedPlatform: "android",
            version: "1.0", buildNumber: "1", releaseNotes: nil,
            uploadedByUserID: nil, uploadedByTokenID: nil, artifacts: []
        )
        let releases = try await ReleaseRepository(db: env.db).list(appID: appRecord.id)
        XCTAssertEqual(releases.count, 1)
    }

    func testDeletedReleaseStatusCannotChange() async throws {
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
                XCTAssertEqual(result.status, .conflict, "\(status): \(result.json)")
            }
            // Editing the notes of a deleted release is still allowed.
            let notes = try await testCall(
                client, .patch, "/api/releases/\(release.id)",
                json: ["release_notes": "kept for the record"], cookie: admin.cookie, csrf: admin.csrf
            )
            XCTAssertEqual(notes.status, .ok, "notes edit failed: \(notes.json)")
            XCTAssertEqual(notes.json["status"] as? String, "deleted")
        }
        // The repository refuses too, so a release deleted by the retention
        // job between the route's check and the UPDATE stays deleted.
        let revived = try await ReleaseRepository(db: env.db)
            .update(id: release.id, releaseNotes: nil, status: "active", isProtected: nil)
        XCTAssertEqual(revived?.status, "deleted")
    }


    func testAppUpdatedAuditLogRecordsChanges() async throws {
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
            XCTAssertEqual(updated.status, .ok, "patch failed: \(updated.json)")

            let cleared = try await testCall(
                client, .patch, "/api/apps/\(appRecord.id)",
                // iOS / Android apps need a bundle ID, so it is cleared
                // together with a switch to desktop.
                json: ["platform": "desktop", "bundle_id": NSNull()], cookie: admin.cookie, csrf: admin.csrf
            )
            XCTAssertEqual(cleared.status, .ok, "patch failed: \(cleared.json)")
        }

        let rows = try await env.db.query(
            """
            SELECT details FROM audit_logs
            WHERE action = 'app.updated' AND target_id = ?
            ORDER BY id
            """,
            [.integer(appRecord.id)]
        )
        XCTAssertEqual(rows.count, 2)
        let details = try rows.map { row in
            let json = try XCTUnwrap(row.column("details")?.string)
            return try JSONDecoder().decode([String: String].self, from: Data(json.utf8))
        }
        XCTAssertEqual(details[0], [
            "name": "Renamed",
            "platform": "android",
            "bundle_id": "com.example.new",
        ])
        XCTAssertEqual(details[1], ["platform": "desktop", "bundle_id": "(cleared)"])
    }

    func testRetentionPolicy() async throws {
        let env = try await makeAppTestEnv()
        _ = try await seedTestUser(env: env, email: "admin@example.com", role: "admin")
        let app = try await AppRepository(db: env.db)
            .create(name: "App", platform: "ios", bundleID: "com.example.testapp")
        let buildsDir = env.config.buildsDir
        let old = "2026-01-01T00:00:00Z"
        let recent = Timestamp.format(Date())

        // 4 releases, newest first r4, r3, r2, r1. With keepLatest = 2
        // only r2 and r1 are deletion candidates; r2 is protected, so
        // only r1 (old, unprotected) is deleted.
        let r1 = try await insertRelease(env: env, appID: app.id, version: "1.0", createdAt: old)
        let r2 = try await insertRelease(env: env, appID: app.id, version: "1.1", createdAt: old, isProtected: true)
        let r3 = try await insertRelease(env: env, appID: app.id, version: "1.2", createdAt: old)
        let r4 = try await insertRelease(env: env, appID: app.id, version: "1.3", createdAt: recent)

        let policy = RetentionPolicy(keepLatest: 2, maxAgeDays: 90, extraExcludedReleaseIDs: [])
        let result = try await ReleaseMaintenance.applyRetention(
            db: env.db, buildsDir: buildsDir, policy: policy,
            audit: env.audit, now: Date(), logger: env.logger
        )
        XCTAssertEqual(result.deletedIDs, [r1.release.id])
        XCTAssertEqual(result.freedBytes, 7)

        let repo = ReleaseRepository(db: env.db)
        let after = try await repo.list(appID: app.id)
        let byID = Dictionary(uniqueKeysWithValues: after.map { ($0.id, $0.status) })
        XCTAssertEqual(byID[r1.release.id], "deleted")
        XCTAssertEqual(byID[r2.release.id], "active")
        XCTAssertEqual(byID[r3.release.id], "active")
        XCTAssertEqual(byID[r4.release.id], "active")
        // Files of deleted releases are gone; protected file remains.
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: (buildsDir as NSString).appendingPathComponent(r1.artifact.storagePath)))
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: (buildsDir as NSString).appendingPathComponent(r2.artifact.storagePath)))
        let auditRows = try await env.db.query(
            "SELECT COUNT(*) AS c FROM audit_logs WHERE action = 'release.auto_deleted'"
        )
        XCTAssertEqual(auditRows.first?.column("c")?.integer, 1)
    }

    func testRetentionDeletesReleaseIconAndDirectory() async throws {
        let env = try await makeAppTestEnv()
        let app = try await AppRepository(db: env.db)
            .create(name: "App", platform: "ios", bundleID: "com.example.testapp")
        let buildsDir = env.config.buildsDir
        let old = try await insertRelease(
            env: env, appID: app.id, version: "1.0", createdAt: "2026-01-01T00:00:00Z"
        )
        _ = try await insertRelease(
            env: env, appID: app.id, version: "1.1", createdAt: Timestamp.format(Date())
        )

        // Put the old release's artifact and extracted icon in the same
        // release directory, as the upload flow does.
        let releaseDir = "\(app.id)/release-fixture"
        let artifactPath = "\(releaseDir)/app.ipa"
        let iconPath = "\(releaseDir)/icon.png"
        let absoluteReleaseDir = (buildsDir as NSString).appendingPathComponent(releaseDir)
        try FileManager.default.createDirectory(
            atPath: absoluteReleaseDir, withIntermediateDirectories: true
        )
        try Data("fixture".utf8).write(
            to: URL(fileURLWithPath: (buildsDir as NSString).appendingPathComponent(artifactPath))
        )
        try Data("icon".utf8).write(
            to: URL(fileURLWithPath: (buildsDir as NSString).appendingPathComponent(iconPath))
        )
        try await env.db.execute(
            "UPDATE release_artifacts SET storage_path = ? WHERE id = ?",
            [.text(artifactPath), .integer(old.artifact.id)]
        )
        try await env.db.execute(
            "UPDATE releases SET icon_path = ? WHERE id = ?",
            [.text(iconPath), .integer(old.release.id)]
        )

        let result = try await ReleaseMaintenance.applyRetention(
            db: env.db, buildsDir: buildsDir,
            policy: RetentionPolicy(keepLatest: 1, maxAgeDays: 90, extraExcludedReleaseIDs: []),
            audit: env.audit, now: Date(), logger: env.logger
        )

        XCTAssertEqual(result.deletedIDs, [old.release.id])
        XCTAssertEqual(result.freedBytes, 11)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: (buildsDir as NSString).appendingPathComponent(artifactPath)))
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: (buildsDir as NSString).appendingPathComponent(iconPath)))
        XCTAssertFalse(FileManager.default.fileExists(atPath: absoluteReleaseDir))
    }

    func testRetentionExtraExclusionHook() async throws {
        // Step 5 will pass pinned distribution-page releases through
        // extraExcludedReleaseIDs; the hook must already work.
        let env = try await makeAppTestEnv()
        let app = try await AppRepository(db: env.db)
            .create(name: "App", platform: "ios", bundleID: "com.example.testapp")
        let buildsDir = env.config.buildsDir
        let old = "2026-01-01T00:00:00Z"
        let r1 = try await insertRelease(env: env, appID: app.id, version: "1.0", createdAt: old)
        _ = try await insertRelease(env: env, appID: app.id, version: "1.1", createdAt: Timestamp.format(Date()))
        let policy = RetentionPolicy(keepLatest: 0, maxAgeDays: 90, extraExcludedReleaseIDs: [r1.release.id])
        let result = try await ReleaseMaintenance.applyRetention(
            db: env.db, buildsDir: buildsDir, policy: policy,
            audit: env.audit, now: Date(), logger: env.logger
        )
        XCTAssertTrue(result.deletedIDs.isEmpty)
    }

    func testProfileExpiryNotification() async throws {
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
        XCTAssertEqual(sent, 1)
        let due = try await env.outbox.due()
        XCTAssertEqual(due.count, 1)
        XCTAssertEqual(due.first?.mail?.recipient, "admin@example.com")
    }

    func testProfileExpiryNotificationNotRepeated() async throws {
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
        XCTAssertEqual(first, 1)
        // The daily job runs again the next day: the same expiry must not
        // be mailed about again.
        let second = try await ReleaseMaintenance.notifyExpiringProfiles(db: env.db, outbox: env.outbox)
        XCTAssertEqual(second, 0)
        let due = try await env.outbox.due()
        XCTAssertEqual(due.count, 1)
    }

    func testProfileExpiryNotificationRollsBackMailWhenRecordingFails() async throws {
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
            XCTFail("expected notifyExpiringProfiles to throw")
        } catch {
            // Expected: the forced recording failure propagates.
        }

        let queued = try await env.outbox.count(status: "pending")
        XCTAssertEqual(queued, 0)
        let recorded = try await env.db.query("SELECT COUNT(*) AS c FROM expiry_notifications")
        XCTAssertEqual(recorded.first?.column("c")?.integer, 0)
    }
}

import Foundation
import Logging
import XCTest

@testable import App

/// Retention policy tests (docs/spec.md §10), gathered from
/// ReleaseTests and DistributionTests.
final class RetentionTests: XCTestCase {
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

    func testRetentionExcludesPinnedRelease() async throws {
        let env = try await makeAppTestEnv()
        let iosApp = try await AppRepository(db: env.db)
            .create(name: "App", platform: "ios", bundleID: "com.example.testapp")
        let old = "2026-01-01T00:00:00Z"
        let pinned = try await insertRelease(
            env: env, appID: iosApp.id, version: "1.0", createdAt: old
        )
        let unpinned = try await insertRelease(
            env: env, appID: iosApp.id, version: "1.1", createdAt: old
        )
        _ = try await insertRelease(
            env: env, appID: iosApp.id, version: "2.0",
            createdAt: Timestamp.format(Date())
        )
        let pages = DistributionPageRepository(db: env.db)
        let page = try await pages.create(
            appID: iosApp.id, name: "固定",
            accessTokenHash: CryptoHelpers.sha256Hex("pinned-page-token"),
            expiresAt: nil, releaseMode: "pinned",
            pinnedReleaseID: pinned.release.id, userIDs: []
        )

        let result = try await ReleaseMaintenance.applyRetention(
            db: env.db, buildsDir: env.config.buildsDir,
            policy: RetentionPolicy(keepLatest: 1, maxAgeDays: 90, extraExcludedReleaseIDs: []),
            audit: env.audit, now: Date(), logger: env.logger
        )
        XCTAssertEqual(result.deletedIDs, [unpinned.release.id])
        let after = try await ReleaseRepository(db: env.db).list(appID: iosApp.id)
        let byID = Dictionary(uniqueKeysWithValues: after.map { ($0.id, $0.status) })
        XCTAssertEqual(byID[pinned.release.id], "active")
        XCTAssertEqual(byID[unpinned.release.id], "deleted")

        // Once the page is revoked it no longer protects the release.
        _ = try await pages.revoke(id: page.id)
        let second = try await ReleaseMaintenance.applyRetention(
            db: env.db, buildsDir: env.config.buildsDir,
            policy: RetentionPolicy(keepLatest: 1, maxAgeDays: 90, extraExcludedReleaseIDs: []),
            audit: env.audit, now: Date(), logger: env.logger
        )
        XCTAssertEqual(second.deletedIDs, [pinned.release.id])
    }

    func testInstallEventRetention() async throws {
        let env = try await makeAppTestEnv()
        let tester = try await seedTestUser(env: env, email: "tester@example.com")
        let iosApp = try await AppRepository(db: env.db)
            .create(name: "My App", platform: "ios", bundleID: "com.example.testapp")
        let release = try await insertRelease(env: env, appID: iosApp.id, version: "1.0", createdAt: Timestamp.format(Date()))
        let page = try await DistributionPageRepository(db: env.db).create(
            appID: iosApp.id, name: "社内用", accessTokenHash: "hash",
            expiresAt: nil, releaseMode: "latest", pinnedReleaseID: nil,
            userIDs: [tester.id]
        )
        let events = InstallEventRepository(db: env.db)
        try await events.record(
            pageID: page.id, releaseID: release.release.id, artifactID: nil, userID: tester.id,
            userAgent: "test", ipAddress: "192.0.2.1", kind: "file"
        )
        try await env.db.execute(
            "UPDATE install_events SET created_at = ?",
            [.text(Timestamp.format(Date().addingTimeInterval(-400 * 24 * 3600)))]
        )
        try await events.record(
            pageID: page.id, releaseID: release.release.id, artifactID: nil, userID: tester.id,
            userAgent: "test", ipAddress: nil, kind: "manifest"
        )
        try await events.deleteOlderThanOneYear()
        let rows = try await env.db.query("SELECT kind FROM install_events")
        XCTAssertEqual(rows.map { $0.column("kind")?.string }, ["manifest"])
    }

    func testRetentionDoesNotProtectExpiredPagePinnedRelease() async throws {
        let env = try await makeAppTestEnv()
        let iosApp = try await AppRepository(db: env.db)
            .create(name: "App", platform: "ios", bundleID: "com.example.testapp")
        let pinned = try await insertRelease(
            env: env, appID: iosApp.id, version: "1.0",
            createdAt: "2026-01-01T00:00:00Z"
        )
        _ = try await insertRelease(
            env: env, appID: iosApp.id, version: "2.0",
            createdAt: Timestamp.format(Date())
        )
        // The page expired an hour ago, so it no longer protects its
        // pinned release from the retention policy.
        _ = try await DistributionPageRepository(db: env.db).create(
            appID: iosApp.id, name: "期限切れ固定",
            accessTokenHash: CryptoHelpers.sha256Hex("expired-pinned-page-token"),
            expiresAt: Timestamp.format(Date().addingTimeInterval(-3600)),
            releaseMode: "pinned", pinnedReleaseID: pinned.release.id, userIDs: []
        )

        let result = try await ReleaseMaintenance.applyRetention(
            db: env.db, buildsDir: env.config.buildsDir,
            policy: RetentionPolicy(keepLatest: 1, maxAgeDays: 90, extraExcludedReleaseIDs: []),
            audit: env.audit, now: Date(), logger: env.logger
        )
        XCTAssertEqual(result.deletedIDs, [pinned.release.id])
    }
}

import XCTest

@testable import App

/// Unit tests for DistributionService's display-target and history
/// rules (docs/spec.md §6.2), without going through HTTP routes.
final class DistributionServiceTests: XCTestCase {
    private func makeRelease(
        env: AppTestEnv, appID: Int, version: String
    ) async throws -> ReleaseRecord {
        let created = try await ReleaseRepository(db: env.db).create(
            appID: appID, version: version, buildNumber: "1",
            releaseNotes: nil, uploadedByUserID: nil, uploadedByTokenID: nil,
            artifacts: [
                NewArtifact(
                    kind: "android-apk", abi: nil, fileName: "app.apk",
                    storagePath: "\(appID)/fixture-\(version)/app.apk",
                    size: 3, sha256: String(repeating: "0", count: 64),
                    contentType: "application/octet-stream",
                    profileType: nil, profileExpiresAt: nil,
                    signingCertExpiresAt: nil, provisionedDevices: []
                )
            ]
        )
        return created.release
    }

    func testDisplayTargetAndHistoryRules() async throws {
        let env = try await makeAppTestEnv()
        let user = try await seedTestUser(env: env, email: "tester@example.com")
        let app = try await AppRepository(db: env.db)
            .create(name: "Android App", platform: "android", bundleID: "com.example.androidapp")
        let v1 = try await makeRelease(env: env, appID: app.id, version: "1.0")
        let v2 = try await makeRelease(env: env, appID: app.id, version: "2.0")
        let service = DistributionService(context: env.context)
        let pages = DistributionPageRepository(db: env.db)

        // Latest page: the display target is the newest release and
        // the history lists every active release, newest first.
        let latestPage = try await pages.create(
            appID: app.id, name: "latest", accessTokenHash: "hash-latest",
            expiresAt: nil, releaseMode: "latest", pinnedReleaseID: nil,
            userIDs: [user.id]
        )
        let latest = try await service.makeDistributionResponse(
            page: latestPage, app: app, user: user, pageToken: nil
        )
        XCTAssertEqual(latest.release?.id, v2.id)
        XCTAssertEqual(latest.history.map(\.id), [v2.id, v1.id])

        // Pinned page: only the pinned release is the display target
        // and the only history entry, even though a newer release
        // exists.
        let pinnedPage = try await pages.create(
            appID: app.id, name: "pinned", accessTokenHash: "hash-pinned",
            expiresAt: nil, releaseMode: "pinned", pinnedReleaseID: v1.id,
            userIDs: [user.id]
        )
        let pinned = try await service.makeDistributionResponse(
            page: pinnedPage, app: app, user: user, pageToken: nil
        )
        XCTAssertEqual(pinned.release?.id, v1.id)
        XCTAssertEqual(pinned.history.map(\.id), [v1.id])
    }

    func testLinklessReleaseResponseHasNoArtifacts() async throws {
        let env = try await makeAppTestEnv()
        let user = try await seedTestUser(env: env, email: "tester@example.com")
        let app = try await AppRepository(db: env.db)
            .create(name: "Android App", platform: "android", bundleID: "com.example.androidapp")
        let v1 = try await makeRelease(env: env, appID: app.id, version: "1.0")
        let service = DistributionService(context: env.context)
        let page = try await DistributionPageRepository(db: env.db).create(
            appID: app.id, name: "latest", accessTokenHash: "hash-latest",
            expiresAt: nil, releaseMode: "latest", pinnedReleaseID: nil,
            userIDs: [user.id]
        )
        let artifacts = try await ReleaseRepository(db: env.db).artifacts(releaseID: v1.id)
        XCTAssertFalse(artifacts.isEmpty)

        // The link-less (home) form never lists artifacts, even when
        // the caller passes them in.
        let linkless = try await service.makeReleaseResponse(
            page: page, app: app, release: v1, user: user, pageToken: nil,
            artifacts: artifacts, includeLinks: false
        )
        XCTAssertTrue(linkless.artifacts.isEmpty)
        XCTAssertTrue(linkless.download_available)

        let linked = try await service.makeReleaseResponse(
            page: page, app: app, release: v1, user: user, pageToken: nil,
            artifacts: artifacts, includeLinks: true
        )
        XCTAssertEqual(linked.artifacts.count, artifacts.count)
        XCTAssertNotNil(linked.artifacts.first?.download_url)
    }
}

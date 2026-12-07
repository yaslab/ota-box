import Foundation
import HTTPTypes
import Hummingbird
import HummingbirdTesting
import Logging
import NIOCore
import XCTest

@testable import App


final class UploadTests: XCTestCase {
    func testUploadIPAHappyPath() async throws {
        let env = try await makeAppTestEnv()
        let app = makeTestApp(env)
        let admin = try await seedTestUser(env: env, email: "admin@example.com", role: "admin")
        let appRecord = try await AppRepository(db: env.db)
            .create(name: "Test App", platform: "ios", bundleID: "com.example.testapp")
        let token = try await APITokenRepository(db: env.db).create(
            name: "CI", kind: "upload", appID: appRecord.id, createdByUserID: admin.id,
            expiresAt: Date().addingTimeInterval(3600)
        )
        let ipa = try Fixtures.ipa()
        try await app.test(.router) { client in
            let (body, contentType) = multipartBody(parts: [
                (name: "file", filename: "app.ipa", contentType: "application/octet-stream", data: ipa),
                (name: "release_notes", filename: nil, contentType: nil, data: Data("first build".utf8)),
            ])
            let result = try await testCall(
                client, .post, "/api/apps/\(appRecord.id)/releases",
                rawBody: body, contentType: contentType, authorization: "Bearer \(token.value)"
            )
            XCTAssertEqual(result.status, .created, "upload failed: \(result.json)")
            XCTAssertEqual(result.json["version"] as? String, "2.0")
            XCTAssertEqual(result.json["build_number"] as? String, "77")
            let artifacts = result.json["artifacts"] as? [[String: Any]]
            XCTAssertEqual(artifacts?.count, 1)
            XCTAssertEqual(artifacts?.first?["kind"] as? String, "ios-ipa")
            XCTAssertEqual(artifacts?.first?["profile_type"] as? String, "adhoc")
            XCTAssertEqual(artifacts?.first?["profile_expires_at"] as? String, "2027-05-01T12:00:00Z")
            XCTAssertNil(artifacts?.first?["signing_cert_expires_at"] as? String)
        }
        // The file landed under the data dir and the release icon was set.
        let releases = try await ReleaseRepository(db: env.db).list(appID: appRecord.id)
        XCTAssertEqual(releases.count, 1)
        let artifacts = try await ReleaseRepository(db: env.db).artifacts(releaseID: releases[0].id)
        let storedPath = (env.config.buildsDir as NSString)
            .appendingPathComponent(artifacts[0].storagePath)
        XCTAssertTrue(FileManager.default.fileExists(atPath: storedPath))
        let stored = try Data(contentsOf: URL(fileURLWithPath: storedPath))
        XCTAssertEqual(stored, ipa)
        let iconPath = try XCTUnwrap(releases[0].iconPath)
        XCTAssertTrue(iconPath.hasPrefix("\(appRecord.id)/"), iconPath)
        XCTAssertTrue(iconPath.hasSuffix("/icon.png"), iconPath)
        XCTAssertNotEqual(iconPath, "\(appRecord.id)/icon.png")
        let storedIconPath = (env.config.buildsDir as NSString).appendingPathComponent(iconPath)
        XCTAssertTrue(FileManager.default.fileExists(atPath: storedIconPath))
        // Provisioned devices were registered with the release.
        let deviceRows = try await env.db.query(
            "SELECT udid FROM release_provisioned_devices WHERE release_artifact_id = ? ORDER BY udid",
            [.integer(artifacts[0].id)]
        )
        XCTAssertEqual(deviceRows.count, 2)
        // Audit trail.
        let auditRows = try await env.db.query(
            "SELECT ip_address FROM audit_logs WHERE action = 'release.uploaded'"
        )
        XCTAssertEqual(auditRows.count, 1)
        // In-process test requests have no peer address, so the client IP
        // resolution records "unknown" rather than leaving the column null.
        XCTAssertEqual(auditRows.first?.column("ip_address")?.string, "unknown")
    }

    func testUploadRejectsOversizeAndOutOfScope() async throws {
        let env = try await makeAppTestEnv(uploadMaxFileBytes: 1024, uploadMaxTotalBytes: 2048)
        let app = makeTestApp(env)
        let admin = try await seedTestUser(env: env, email: "admin@example.com", role: "admin")
        let apps = AppRepository(db: env.db)
        let appA = try await apps.create(name: "A", platform: "ios", bundleID: "com.example.testapp")
        let appB = try await apps.create(name: "B", platform: "ios", bundleID: "com.example.other")
        let tokens = APITokenRepository(db: env.db)
        let tokenA = try await tokens.create(
            name: "CI A", kind: "upload", appID: appA.id, createdByUserID: admin.id,
            expiresAt: Date().addingTimeInterval(3600)
        )
        let versionToken = try await tokens.create(
            name: "VC", kind: "version_check", appID: appA.id, createdByUserID: admin.id,
            expiresAt: nil
        )
        let ipa = try Fixtures.ipa()
        try await app.test(.router) { client in
            let (body, contentType) = multipartBody(parts: [
                (name: "file", filename: "app.ipa", contentType: "application/octet-stream", data: ipa),
            ])
            // No token at all.
            let noToken = try await testCall(
                client, .post, "/api/apps/\(appA.id)/releases",
                rawBody: body, contentType: contentType
            )
            XCTAssertEqual(noToken.status, .unauthorized)
            // Token scoped to app A used against app B.
            let wrongApp = try await testCall(
                client, .post, "/api/apps/\(appB.id)/releases",
                rawBody: body, contentType: contentType, authorization: "Bearer \(tokenA.value)"
            )
            XCTAssertEqual(wrongApp.status, .forbidden)
            // A version-check token cannot upload.
            let wrongKind = try await testCall(
                client, .post, "/api/apps/\(appA.id)/releases",
                rawBody: body, contentType: contentType, authorization: "Bearer \(versionToken.value)"
            )
            XCTAssertEqual(wrongKind.status, .forbidden)
            // Correct scope but the file exceeds the per-file limit.
            let oversize = try await testCall(
                client, .post, "/api/apps/\(appA.id)/releases",
                rawBody: body, contentType: contentType, authorization: "Bearer \(tokenA.value)"
            )
            XCTAssertEqual(oversize.status, .contentTooLarge, "expected 413, got \(oversize.status): \(oversize.json)")
        }
        let releases = try await ReleaseRepository(db: env.db).list(appID: appA.id)
        XCTAssertEqual(releases.count, 0)
    }

    func testUploadBundleIDMismatch() async throws {
        let env = try await makeAppTestEnv()
        let app = makeTestApp(env)
        let admin = try await seedTestUser(env: env, email: "admin@example.com", role: "admin")
        let appRecord = try await AppRepository(db: env.db)
            .create(name: "Test App", platform: "ios", bundleID: "com.example.different")
        let token = try await APITokenRepository(db: env.db).create(
            name: "CI", kind: "upload", appID: appRecord.id, createdByUserID: admin.id,
            expiresAt: Date().addingTimeInterval(3600)
        )
        try await app.test(.router) { client in
            let (body, contentType) = multipartBody(parts: [
                (name: "file", filename: "app.ipa", contentType: "application/octet-stream", data: try Fixtures.ipa()),
            ])
            let result = try await testCall(
                client, .post, "/api/apps/\(appRecord.id)/releases",
                rawBody: body, contentType: contentType, authorization: "Bearer \(token.value)"
            )
            XCTAssertEqual(result.status, .badRequest, "expected 400, got \(result.status): \(result.json)")
        }
    }

    func testAndroidAndDesktopUploadFlows() async throws {
        let env = try await makeAppTestEnv()
        let app = makeTestApp(env)
        let admin = try await seedTestUser(env: env, email: "admin@example.com", role: "admin")
        let apps = AppRepository(db: env.db)
        let androidApp = try await apps.create(name: "Android", platform: "android", bundleID: "com.example.androidapp")
        let desktopApp = try await apps.create(name: "Desktop", platform: "desktop", bundleID: nil)
        let tokens = APITokenRepository(db: env.db)
        let androidToken = try await tokens.create(
            name: "CI", kind: "upload", appID: androidApp.id, createdByUserID: admin.id,
            expiresAt: Date().addingTimeInterval(3600)
        )
        let desktopToken = try await tokens.create(
            name: "CI", kind: "upload", appID: desktopApp.id, createdByUserID: admin.id,
            expiresAt: Date().addingTimeInterval(3600)
        )
        try await app.test(.router) { client in
            let (apkBody, apkCT) = multipartBody(parts: [
                (name: "file", filename: "app.apk", contentType: "application/vnd.android.package-archive", data: Fixtures.apk),
            ])
            let apkResult = try await testCall(
                client, .post, "/api/apps/\(androidApp.id)/releases",
                rawBody: apkBody, contentType: apkCT, authorization: "Bearer \(androidToken.value)"
            )
            XCTAssertEqual(apkResult.status, .created, "android upload failed: \(apkResult.json)")
            XCTAssertEqual(apkResult.json["version"] as? String, "1.2.3")
            XCTAssertEqual(apkResult.json["build_number"] as? String, "42")
            let apkArtifacts = apkResult.json["artifacts"] as? [[String: Any]]
            XCTAssertEqual(apkArtifacts?.count, 1)
            XCTAssertEqual(apkArtifacts?.first?["kind"] as? String, "android-apk")

            let (deskBody, deskCT) = multipartBody(parts: [
                (name: "version", filename: nil, contentType: nil, data: Data("3.1".utf8)),
                (name: "build_number", filename: nil, contentType: nil, data: Data("9".utf8)),
                (name: "file_macos", filename: "app.zip", contentType: "application/zip", data: Data("payload".utf8)),
            ])
            let deskResult = try await testCall(
                client, .post, "/api/apps/\(desktopApp.id)/releases",
                rawBody: deskBody, contentType: deskCT, authorization: "Bearer \(desktopToken.value)"
            )
            XCTAssertEqual(deskResult.status, .created, "desktop upload failed: \(deskResult.json)")
            XCTAssertEqual(deskResult.json["version"] as? String, "3.1")
            XCTAssertEqual((deskResult.json["artifacts"] as? [[String: Any]])?.first?["kind"] as? String, "macos")
        }
    }

    func testSplitAPKAndPartValidation() async throws {
        let env = try await makeAppTestEnv()
        let app = makeTestApp(env)
        let admin = try await seedTestUser(env: env, email: "admin@example.com", role: "admin")
        let androidApp = try await AppRepository(db: env.db).create(name: "Android", platform: "android", bundleID: "com.example.androidapp")
        let token = try await APITokenRepository(db: env.db).create(
            name: "CI", kind: "upload", appID: androidApp.id, createdByUserID: admin.id,
            expiresAt: Date().addingTimeInterval(3600)
        )
        try await app.test(.router) { client in
            // Split APK: two ABI parts that share the same original file
            // name — the storage names must not collide.
            let (splitBody, splitCT) = multipartBody(parts: [
                (name: "file_arm64-v8a", filename: "app.apk", contentType: "application/vnd.android.package-archive", data: Fixtures.apk),
                (name: "file_armeabi-v7a", filename: "app.apk", contentType: "application/vnd.android.package-archive", data: Fixtures.apk),
            ])
            let split = try await testCall(
                client, .post, "/api/apps/\(androidApp.id)/releases",
                rawBody: splitBody, contentType: splitCT, authorization: "Bearer \(token.value)"
            )
            XCTAssertEqual(split.status, .created, "split upload failed: \(split.json)")
            let artifacts = split.json["artifacts"] as? [[String: Any]]
            XCTAssertEqual(artifacts?.count, 2)
            XCTAssertEqual(Set(artifacts?.compactMap { $0["abi"] as? String } ?? []), ["arm64-v8a", "armeabi-v7a"])
            // file_name keeps the original name (it becomes the download
            // name); only the storage paths are made unique.
            XCTAssertEqual(artifacts?.compactMap { $0["file_name"] as? String }, ["app.apk", "app.apk"])
            let releaseID = split.json["id"] as? Int ?? 0
            let stored = try await ReleaseRepository(db: env.db).artifacts(releaseID: releaseID)
            XCTAssertEqual(Set(stored.map(\.storagePath)).count, 2)
            XCTAssertTrue(stored.allSatisfy { $0.fileName == "app.apk" })

            // file and file_<abi> must not be mixed.
            let (mixBody, mixCT) = multipartBody(parts: [
                (name: "file", filename: "app.apk", contentType: nil, data: Fixtures.apk),
                (name: "file_arm64-v8a", filename: "app.apk", contentType: nil, data: Fixtures.apk),
            ])
            let mixed = try await testCall(
                client, .post, "/api/apps/\(androidApp.id)/releases",
                rawBody: mixBody, contentType: mixCT, authorization: "Bearer \(token.value)"
            )
            XCTAssertEqual(mixed.status, .badRequest)

            // The same part name twice is ambiguous.
            let (dupBody, dupCT) = multipartBody(parts: [
                (name: "file", filename: "a.apk", contentType: nil, data: Fixtures.apk),
                (name: "file", filename: "b.apk", contentType: nil, data: Fixtures.apk),
            ])
            let duplicate = try await testCall(
                client, .post, "/api/apps/\(androidApp.id)/releases",
                rawBody: dupBody, contentType: dupCT, authorization: "Bearer \(token.value)"
            )
            XCTAssertEqual(duplicate.status, .badRequest)

            // Empty and unknown ABIs in split-APK part names are rejected.
            for partName in ["file_", "file_mips64"] {
                let (invalidBody, invalidCT) = multipartBody(parts: [
                    (name: partName, filename: "app.apk", contentType: nil, data: Fixtures.apk),
                ])
                let invalid = try await testCall(
                    client, .post, "/api/apps/\(androidApp.id)/releases",
                    rawBody: invalidBody, contentType: invalidCT, authorization: "Bearer \(token.value)"
                )
                XCTAssertEqual(invalid.status, .badRequest, "\(partName): \(invalid.json)")
            }

            // No token against a nonexistent app: authentication comes
            // first, so this is 401, not 404.
            let probe = try await testCall(
                client, .post, "/api/apps/999999/releases",
                rawBody: splitBody, contentType: splitCT
            )
            XCTAssertEqual(probe.status, .unauthorized)
        }
    }

    func testAndroidPartABIMustMatchNativeCode() async throws {
        // A fake aapt2 reporting an arm64-v8a APK. Uploading it under a
        // different split-APK part name must be rejected; the matching
        // part name is accepted.
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("ota-box-aapt2-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = directory.appendingPathComponent("aapt2")
        try Data(
            """
            #!/bin/sh
            printf "package: name='com.example.androidapp' versionCode='42' versionName='1.2.3'\\n"
            printf "native-code: 'arm64-v8a'\\n"
            """.utf8
        ).write(to: script)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: script.path
        )

        let env = try await makeAppTestEnv(aapt2Path: script.path)
        let app = makeTestApp(env)
        let admin = try await seedTestUser(env: env, email: "admin@example.com", role: "admin")
        let androidApp = try await AppRepository(db: env.db).create(name: "Android", platform: "android", bundleID: "com.example.androidapp")
        let token = try await APITokenRepository(db: env.db).create(
            name: "CI", kind: "upload", appID: androidApp.id, createdByUserID: admin.id,
            expiresAt: Date().addingTimeInterval(3600)
        )
        try await app.test(.router) { client in
            let (mismatchBody, mismatchCT) = multipartBody(parts: [
                (name: "file_armeabi-v7a", filename: "app.apk", contentType: nil, data: Fixtures.apk),
            ])
            let mismatch = try await testCall(
                client, .post, "/api/apps/\(androidApp.id)/releases",
                rawBody: mismatchBody, contentType: mismatchCT, authorization: "Bearer \(token.value)"
            )
            XCTAssertEqual(mismatch.status, .badRequest, "mismatched ABI: \(mismatch.json)")

            let (matchBody, matchCT) = multipartBody(parts: [
                (name: "file_arm64-v8a", filename: "app.apk", contentType: nil, data: Fixtures.apk),
            ])
            let match = try await testCall(
                client, .post, "/api/apps/\(androidApp.id)/releases",
                rawBody: matchBody, contentType: matchCT, authorization: "Bearer \(token.value)"
            )
            XCTAssertEqual(match.status, .created, "matching ABI: \(match.json)")
            let artifacts = match.json["artifacts"] as? [[String: Any]]
            XCTAssertEqual(artifacts?.first?["abi"] as? String, "arm64-v8a")
        }
    }

    func testBrokenUploadsReturn400() async throws {
        let env = try await makeAppTestEnv()
        let app = makeTestApp(env)
        let admin = try await seedTestUser(env: env, email: "admin@example.com", role: "admin")
        let apps = AppRepository(db: env.db)
        let iosApp = try await apps.create(name: "iOS", platform: "ios", bundleID: "com.example.testapp")
        let androidApp = try await apps.create(name: "Android", platform: "android", bundleID: "com.example.androidapp")
        let tokens = APITokenRepository(db: env.db)
        let iosToken = try await tokens.create(
            name: "CI", kind: "upload", appID: iosApp.id, createdByUserID: admin.id,
            expiresAt: Date().addingTimeInterval(3600)
        )
        let androidToken = try await tokens.create(
            name: "CI", kind: "upload", appID: androidApp.id, createdByUserID: admin.id,
            expiresAt: Date().addingTimeInterval(3600)
        )
        // An IPA whose profile expired in 2020.
        let expiredProfileDict: [String: Any] = [
            "Name": "Expired",
            "ExpirationDate": Date(timeIntervalSince1970: 1_577_836_800), // 2020-01-01
            "ProvisionedDevices": ["00008110-000A1B2C3D4E501E"],
            "ProvisionsAllDevices": false,
        ]
        let expiredProfile = try PropertyListSerialization.data(fromPropertyList: expiredProfileDict, format: .xml, options: 0)
        let infoDict: [String: Any] = [
            "CFBundleIdentifier": "com.example.testapp",
            "CFBundleShortVersionString": "2.0",
            "CFBundleVersion": "77",
            "CFBundleExecutable": "TestApp",
        ]
        let infoPlist = try PropertyListSerialization.data(fromPropertyList: infoDict, format: .binary, options: 0)
        let expiredIPA = TestZip.build([
            ("Payload/TestApp.app/Info.plist", infoPlist),
            ("Payload/TestApp.app/embedded.mobileprovision", expiredProfile),
            ("Payload/TestApp.app/TestApp", Data([0xCF, 0xFA, 0xED, 0xFE])),
        ])
        try await app.test(.router) { client in
            let (garbageIPA, garbageIPACT) = multipartBody(parts: [
                (name: "file", filename: "app.ipa", contentType: nil, data: Data("this is not a zip".utf8)),
            ])
            let badIPA = try await testCall(
                client, .post, "/api/apps/\(iosApp.id)/releases",
                rawBody: garbageIPA, contentType: garbageIPACT, authorization: "Bearer \(iosToken.value)"
            )
            XCTAssertEqual(badIPA.status, .badRequest, "broken IPA: \(badIPA.json)")

            let (expiredBody, expiredCT) = multipartBody(parts: [
                (name: "file", filename: "app.ipa", contentType: nil, data: expiredIPA),
            ])
            let expired = try await testCall(
                client, .post, "/api/apps/\(iosApp.id)/releases",
                rawBody: expiredBody, contentType: expiredCT, authorization: "Bearer \(iosToken.value)"
            )
            XCTAssertEqual(expired.status, .badRequest, "expired profile: \(expired.json)")

            let (garbageAPK, garbageAPKCT) = multipartBody(parts: [
                (name: "file", filename: "app.apk", contentType: nil, data: Data("this is not a zip".utf8)),
            ])
            let badAPK = try await testCall(
                client, .post, "/api/apps/\(androidApp.id)/releases",
                rawBody: garbageAPK, contentType: garbageAPKCT, authorization: "Bearer \(androidToken.value)"
            )
            XCTAssertEqual(badAPK.status, .badRequest, "broken APK: \(badAPK.json)")
        }
        let iosReleases = try await ReleaseRepository(db: env.db).list(appID: iosApp.id)
        let androidReleases = try await ReleaseRepository(db: env.db).list(appID: androidApp.id)
        XCTAssertEqual(iosReleases.count, 0)
        XCTAssertEqual(androidReleases.count, 0)
    }

    func testUploadTempCleanup() async throws {
        let env = try await makeAppTestEnv()
        let tempDir = (env.config.uploadTempDir as NSString).appendingPathComponent("stale")
        try FileManager.default.createDirectory(atPath: tempDir, withIntermediateDirectories: true)
        let file = (tempDir as NSString).appendingPathComponent("leftover.bin")
        try Data("x".utf8).write(to: URL(fileURLWithPath: file))
        let removed = ReleaseMaintenance.cleanupUploadTemp(
            uploadTempDir: env.config.uploadTempDir, olderThan: 0, logger: env.logger
        )
        XCTAssertEqual(removed, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file))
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
}

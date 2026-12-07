import Foundation
import HTTPTypes
import Hummingbird
import HummingbirdTesting
import XCTest

@testable import App

/// Admin read endpoints (audit logs, failed mail, profile expiry,
/// device export), moved from WebUITests.
final class AdminTests: XCTestCase {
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
    func testAdminReadEndpointsRequireAdminAndAuditLogFilters() async throws {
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
        for (createdAt, actorType, actorID, action) in [
            ("2026-01-01T00:00:00Z", "system", nil as Int?, "test.old"),
            ("2026-06-01T00:00:00Z", "user", tester.id as Int?, "test.mid"),
            ("2026-12-01T00:00:00Z", "api_token", 7 as Int?, "test.new"),
        ] {
            try await env.db.execute(
                "INSERT INTO audit_logs (created_at, actor_type, actor_id, action) VALUES (?, ?, ?, ?)",
                [
                    .text(createdAt), .text(actorType),
                    actorID.map { .integer($0) } ?? .null, .text(action),
                ]
            )
        }

        try await app.test(.router) { client in
            let testerAuth = try await testLogin(client, email: "tester@example.com")
            for path in [
                "/api/audit-logs", "/api/failed-mail", "/api/profile-expiry",
                "/api/devices/export.txt",
            ] {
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

            // actor_type / from / to filters and limit/offset paging.
            let byActor = try await testCall(
                client, .get, "/api/audit-logs?actor_type=api_token", cookie: admin.cookie
            )
            XCTAssertEqual(
                (byActor.json["items"] as? [[String: Any]])?.map { $0["action"] as? String },
                ["test.new"]
            )
            let ranged = try await testCall(
                client, .get,
                "/api/audit-logs?from=2026-03-01T00:00:00Z&to=2026-09-01T00:00:00Z",
                cookie: admin.cookie
            )
            XCTAssertEqual(
                (ranged.json["items"] as? [[String: Any]])?.map { $0["action"] as? String },
                ["test.mid"]
            )
            let badRange = try await testCall(
                client, .get, "/api/audit-logs?from=not-a-date", cookie: admin.cookie
            )
            XCTAssertEqual(badRange.status, .badRequest)
            let capped = try await testCall(
                client, .get, "/api/audit-logs?limit=100000&offset=-5", cookie: admin.cookie
            )
            XCTAssertEqual(capped.json["limit"] as? Int, 500)
            XCTAssertEqual(capped.json["offset"] as? Int, 0)
            let page = try await testCall(
                client, .get, "/api/audit-logs?limit=1&offset=1", cookie: admin.cookie
            )
            XCTAssertEqual((page.json["items"] as? [[String: Any]])?.count, 1)
            XCTAssertEqual(page.json["limit"] as? Int, 1)
            XCTAssertEqual(page.json["offset"] as? Int, 1)

        }
    }

    func testAdminReadEndpointsFailedMailExpiryAndDeviceExport() async throws {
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
        for (createdAt, actorType, actorID, action) in [
            ("2026-01-01T00:00:00Z", "system", nil as Int?, "test.old"),
            ("2026-06-01T00:00:00Z", "user", tester.id as Int?, "test.mid"),
            ("2026-12-01T00:00:00Z", "api_token", 7 as Int?, "test.new"),
        ] {
            try await env.db.execute(
                "INSERT INTO audit_logs (created_at, actor_type, actor_id, action) VALUES (?, ?, ?, ?)",
                [
                    .text(createdAt), .text(actorType),
                    actorID.map { .integer($0) } ?? .null, .text(action),
                ]
            )
        }

        try await app.test(.router) { client in
            let admin = try await testLogin(client, email: "admin@example.com")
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

            // Apple bulk-registration format: tab-delimited, header row
            // first, device name from the owner and product. The comma
            // in the product name needs no quoting in this format.
            let export = try await testCall(
                client, .get, "/api/devices/export.txt", cookie: admin.cookie
            )
            XCTAssertEqual(export.status, .ok)
            XCTAssertEqual(export.header("content-type"), "text/plain; charset=utf-8")
            let text = String(decoding: export.data, as: UTF8.self)
            XCTAssertEqual(
                text,
                "Device ID\tDevice Name\tDevice Platform\r\n"
                    + "00008110-000A1B2C3D4E5F60\tTest User (iPhone16,1)\tios\r\n"
            )
        }
    }
}

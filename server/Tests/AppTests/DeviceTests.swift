import Foundation
import HTTPTypes
import Hummingbird
import HummingbirdTesting
import Logging
import NIOCore
import XCTest

@testable import App

final class DeviceTests: XCTestCase {
    func testDeviceDuplicateHoldApproveReject() async throws {
        let env = try await makeAppTestEnv()
        let app = makeTestApp(env)
        _ = try await seedTestUser(env: env, email: "admin@example.com", role: "admin")
        let userA = try await seedTestUser(env: env, email: "a@example.com")
        let userB = try await seedTestUser(env: env, email: "b@example.com")
        let udid = "00008101-001234567890001E"
        try await app.test(.router) { client in
            let admin = try await testLogin(client, email: "admin@example.com")

            let first = try await testCall(
                client, .post, "/api/devices",
                json: ["udid": udid, "user_id": userA.id, "product": "iPhone16,1"],
                cookie: admin.cookie, csrf: admin.csrf
            )
            XCTAssertEqual(first.status, .created, "register failed: \(first.json)")
            XCTAssertEqual(first.json["status"] as? String, "active")

            // Registering the same device for the same user again returns
            // the existing row with 200, not a new registration.
            let repeated = try await testCall(
                client, .post, "/api/devices",
                json: ["udid": udid, "user_id": userA.id],
                cookie: admin.cookie, csrf: admin.csrf
            )
            XCTAssertEqual(repeated.status, .ok)
            XCTAssertEqual(repeated.json["id"] as? Int, first.json["id"] as? Int)

            // Same UDID for another user goes to pending, not overwritten.
            let second = try await testCall(
                client, .post, "/api/devices",
                json: ["udid": udid.lowercased(), "user_id": userB.id],
                cookie: admin.cookie, csrf: admin.csrf
            )
            XCTAssertEqual(second.status, .created)
            XCTAssertEqual(second.json["status"] as? String, "pending")
            let pendingID = second.json["id"] as? Int
            XCTAssertNotNil(pendingID)

            // Repeating the same pending registration also returns the
            // existing row with 200.
            let repeatedPending = try await testCall(
                client, .post, "/api/devices",
                json: ["udid": udid, "user_id": userB.id],
                cookie: admin.cookie, csrf: admin.csrf
            )
            XCTAssertEqual(repeatedPending.status, .ok)
            XCTAssertEqual(repeatedPending.json["id"] as? Int, pendingID)

            let pendingList = try await testCall(
                client, .get, "/api/devices?status=pending", cookie: admin.cookie
            )
            XCTAssertEqual(pendingList.jsonArray.count, 1)

            // Reject path: a second pending registration is rejected.
            let third = try await testCall(
                client, .post, "/api/devices",
                json: ["udid": "00008101-00ABCDEF12345678", "user_id": userA.id],
                cookie: admin.cookie, csrf: admin.csrf
            )
            XCTAssertEqual(third.json["status"] as? String, "active")
            let fourth = try await testCall(
                client, .post, "/api/devices",
                json: ["udid": "00008101-00ABCDEF12345678", "user_id": userB.id],
                cookie: admin.cookie, csrf: admin.csrf
            )
            let rejectID = fourth.json["id"] as? Int
            let rejected = try await testCall(
                client, .patch, "/api/devices/\(rejectID!)",
                json: ["action": "reject"], cookie: admin.cookie, csrf: admin.csrf
            )
            XCTAssertEqual(rejected.json["status"] as? String, "rejected")

            // Approve path: ownership moves to user B.
            let approved = try await testCall(
                client, .patch, "/api/devices/\(pendingID!)",
                json: ["action": "approve"], cookie: admin.cookie, csrf: admin.csrf
            )
            XCTAssertEqual(approved.json["status"] as? String, "active")
            XCTAssertEqual(approved.json["user_id"] as? Int, userB.id)
        }
        let devices = try await DeviceRepository(db: env.db).list(status: "active")
        let moved = devices.filter { $0.udid == udid }
        XCTAssertEqual(moved.count, 1)
        XCTAssertEqual(moved.first?.userID, userB.id)
        // The repeated registrations above created no audit entries: two
        // active registrations and two pending registrations were new.
        let registeredAudits = try await env.db.query(
            "SELECT COUNT(*) AS c FROM audit_logs WHERE action = 'device.registered'"
        )
        XCTAssertEqual(registeredAudits.first?.column("c")?.integer, 2)
        let pendingAudits = try await env.db.query(
            "SELECT COUNT(*) AS c FROM audit_logs WHERE action = 'device.registration_pending'"
        )
        XCTAssertEqual(pendingAudits.first?.column("c")?.integer, 2)
    }

    func testDeviceRegistrationRequiresUserID() async throws {
        let env = try await makeAppTestEnv()
        let app = makeTestApp(env)
        _ = try await seedTestUser(env: env, email: "admin@example.com", role: "admin")
        try await app.test(.router) { client in
            let admin = try await testLogin(client, email: "admin@example.com")
            for json: [String: Any] in [
                ["udid": "00008101-0000000000000001"],
                ["udid": "00008101-0000000000000001", "user_id": NSNull()],
            ] {
                let result = try await testCall(
                    client, .post, "/api/devices",
                    json: json, cookie: admin.cookie, csrf: admin.csrf
                )
                XCTAssertEqual(result.status, .badRequest, "\(json): \(result.json)")
            }
        }
        let devices = try await DeviceRepository(db: env.db).list(status: nil)
        XCTAssertEqual(devices.count, 0)
    }

    func testDeviceCSVQuotedFields() {
        // A doubled quote inside a quoted field is a literal quote, and
        // commas inside quotes do not split the field.
        let csv = "00008101-0000000000000001,1,\"iPhone \"\"Pro\"\", Max\",26.0"
        let rows = DeviceCSV.parse(csv)
        XCTAssertEqual(rows.count, 1)
        XCTAssertNil(rows.first?.error)
        XCTAssertEqual(rows.first?.userID, 1)
        XCTAssertEqual(rows.first?.product, "iPhone \"Pro\", Max")
        XCTAssertEqual(rows.first?.osVersion, "26.0")
    }

    func testDeviceConcurrentRegistration() async throws {
        let env = try await makeAppTestEnv()
        let userA = try await seedTestUser(env: env, email: "a@example.com")
        let userB = try await seedTestUser(env: env, email: "b@example.com")
        let devices = DeviceRepository(db: env.db)
        let udid = "00008101-001234567890001E"
        async let first = devices.register(userID: userA.id, udid: udid, product: nil, osVersion: nil)
        async let second = devices.register(userID: userB.id, udid: udid, product: nil, osVersion: nil)
        let outcomes = try await [first, second]
        var registered = 0
        var pending = 0
        for outcome in outcomes {
            switch outcome {
            case .registered: registered += 1
            case .pending: pending += 1
            case .existing, .existingPending: XCTFail("unexpected existing outcome")
            }
        }
        XCTAssertEqual(registered, 1)
        XCTAssertEqual(pending, 1)
        let rows = try await devices.list(status: nil)
        XCTAssertEqual(rows.count, 2)
    }

    func testDeviceCSVImport() async throws {
        let env = try await makeAppTestEnv()
        let app = makeTestApp(env)
        _ = try await seedTestUser(env: env, email: "admin@example.com", role: "admin")
        let user = try await seedTestUser(env: env, email: "a@example.com")
        try await app.test(.router) { client in
            let admin = try await testLogin(client, email: "admin@example.com")
            let csv = """
                udid,user_id,product,os_version
                00008101-0000000000000001,\(user.id),"iPhone16,1",18.0
                00008101-0000000000000002,,,
                """
            let result = try await testCall(
                client, .post, "/api/devices",
                rawBody: Data(csv.utf8), contentType: "text/csv",
                cookie: admin.cookie, csrf: admin.csrf
            )
            XCTAssertEqual(result.status, .ok, "csv import failed: \(result.json)")
            let lines = result.json["results"] as? [[String: Any]]
            XCTAssertEqual(lines?.count, 2)
            XCTAssertEqual(lines?.first?["outcome"] as? String, "registered")
            // The owner is required: the row without user_id is an error.
            XCTAssertEqual(lines?.last?["outcome"] as? String, "error")

            // Importing the same rows again creates nothing new: the
            // registered row is reported as existing, and the ownerless
            // row is an error again.
            let repeated = try await testCall(
                client, .post, "/api/devices",
                rawBody: Data(csv.utf8), contentType: "text/csv",
                cookie: admin.cookie, csrf: admin.csrf
            )
            XCTAssertEqual(repeated.status, .ok, "csv re-import failed: \(repeated.json)")
            let repeatedLines = repeated.json["results"] as? [[String: Any]]
            XCTAssertEqual(repeatedLines?.count, 2)
            XCTAssertEqual(repeatedLines?.map { $0["outcome"] as? String }, ["existing", "error"])
        }
        let devices = try await DeviceRepository(db: env.db).list(status: nil)
        XCTAssertEqual(devices.count, 1)
        let importAudits = try await env.db.query(
            "SELECT details FROM audit_logs WHERE action = 'device.csv_imported' ORDER BY id"
        )
        XCTAssertEqual(importAudits.count, 2)
        let latestDetails = try XCTUnwrap(importAudits.last?.column("details")?.string)
        let details = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(latestDetails.utf8)) as? [String: Any]
        )
        XCTAssertEqual(details["registered"] as? Int, 0)
        XCTAssertEqual(details["pending"] as? Int, 0)
        XCTAssertEqual(details["existing"] as? Int, 1)
    }

    // MARK: - PR #17 review fixes

    func testCSVImportRowErrorsAndCRLFLineNumbers() async throws {
        let env = try await makeAppTestEnv()
        let app = makeTestApp(env)
        _ = try await seedTestUser(env: env, email: "admin@example.com", role: "admin")
        let user = try await seedTestUser(env: env, email: "a@example.com")
        try await app.test(.router) { client in
            let admin = try await testLogin(client, email: "admin@example.com")
            let csv =
                "udid,user_id,product,os_version\r\n"
                + "00008101-0000000000000001,abc,,\r\n"
                + "NOT-A-UDID,,,\r\n"
                + "00008101-0000000000000002,\(user.id),,\r\n"
            let result = try await testCall(
                client, .post, "/api/devices",
                rawBody: Data(csv.utf8), contentType: "text/csv",
                cookie: admin.cookie, csrf: admin.csrf
            )
            XCTAssertEqual(result.status, .ok, "csv import failed: \(result.json)")
            let lines = result.json["results"] as? [[String: Any]]
            XCTAssertEqual(lines?.count, 3)
            XCTAssertEqual(lines?[0]["line"] as? Int, 2)
            XCTAssertEqual(lines?[0]["outcome"] as? String, "error")
            XCTAssertEqual(lines?[1]["line"] as? Int, 3)
            XCTAssertEqual(lines?[1]["outcome"] as? String, "error")
            XCTAssertEqual(lines?[2]["line"] as? Int, 4)
            XCTAssertEqual(lines?[2]["outcome"] as? String, "registered")
        }
        let devices = try await DeviceRepository(db: env.db).list(status: nil)
        XCTAssertEqual(devices.count, 1)
    }
}

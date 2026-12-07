import Foundation
import HTTPTypes
import Hummingbird
import HummingbirdTesting
import Logging
import NIOCore
import Testing

@testable import App

@Suite struct DeviceTests {
    @Test func testDeviceDuplicateHoldApproveReject() async throws {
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
            #expect((first.status) == (.created), "register failed: \(first.json)")
            #expect((first.json["status"] as? String) == ("active"))

            // Registering the same device for the same user again returns
            // the existing row with 200, not a new registration.
            let repeated = try await testCall(
                client, .post, "/api/devices",
                json: ["udid": udid, "user_id": userA.id],
                cookie: admin.cookie, csrf: admin.csrf
            )
            #expect((repeated.status) == (.ok))
            #expect((repeated.json["id"] as? Int) == (first.json["id"] as? Int))

            // Same UDID for another user goes to pending, not overwritten.
            let second = try await testCall(
                client, .post, "/api/devices",
                json: ["udid": udid.lowercased(), "user_id": userB.id],
                cookie: admin.cookie, csrf: admin.csrf
            )
            #expect((second.status) == (.created))
            #expect((second.json["status"] as? String) == ("pending"))
            let pendingID = second.json["id"] as? Int
            #expect((pendingID) != nil)

            // Repeating the same pending registration also returns the
            // existing row with 200.
            let repeatedPending = try await testCall(
                client, .post, "/api/devices",
                json: ["udid": udid, "user_id": userB.id],
                cookie: admin.cookie, csrf: admin.csrf
            )
            #expect((repeatedPending.status) == (.ok))
            #expect((repeatedPending.json["id"] as? Int) == (pendingID))

            let pendingList = try await testCall(
                client, .get, "/api/devices?status=pending", cookie: admin.cookie
            )
            #expect((pendingList.jsonArray.count) == (1))

            // Reject path: a second pending registration is rejected.
            let third = try await testCall(
                client, .post, "/api/devices",
                json: ["udid": "00008101-00ABCDEF12345678", "user_id": userA.id],
                cookie: admin.cookie, csrf: admin.csrf
            )
            #expect((third.json["status"] as? String) == ("active"))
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
            #expect((rejected.json["status"] as? String) == ("rejected"))

            // Approve path: ownership moves to user B.
            let approved = try await testCall(
                client, .patch, "/api/devices/\(pendingID!)",
                json: ["action": "approve"], cookie: admin.cookie, csrf: admin.csrf
            )
            #expect((approved.json["status"] as? String) == ("active"))
            #expect((approved.json["user_id"] as? Int) == (userB.id))
        }
        let devices = try await DeviceRepository(db: env.db).list(status: "active")
        let moved = devices.filter { $0.udid == udid }
        #expect((moved.count) == (1))
        #expect((moved.first?.userID) == (userB.id))
        // The repeated registrations above created no audit entries: two
        // active registrations and two pending registrations were new.
        let registeredAudits = try await env.db.query(
            "SELECT COUNT(*) AS c FROM audit_logs WHERE action = 'device.registered'"
        )
        #expect((registeredAudits.first?.column("c")?.integer) == (2))
        let pendingAudits = try await env.db.query(
            "SELECT COUNT(*) AS c FROM audit_logs WHERE action = 'device.registration_pending'"
        )
        #expect((pendingAudits.first?.column("c")?.integer) == (2))
    }

    @Test func testDeviceRegistrationRequiresUserID() async throws {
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
                #expect((result.status) == (.badRequest), "\(json): \(result.json)")
            }
        }
        let devices = try await DeviceRepository(db: env.db).list(status: nil)
        #expect((devices.count) == (0))
    }

    @Test func testDeviceCSVQuotedFields() {
        // A doubled quote inside a quoted field is a literal quote, and
        // commas inside quotes do not split the field.
        let csv = "00008101-0000000000000001,1,\"iPhone \"\"Pro\"\", Max\",26.0"
        let rows = DeviceCSV.parse(csv)
        #expect((rows.count) == (1))
        #expect((rows.first?.error) == nil)
        #expect((rows.first?.userID) == (1))
        #expect((rows.first?.product) == ("iPhone \"Pro\", Max"))
        #expect((rows.first?.osVersion) == ("26.0"))
    }

    @Test func testDeviceConcurrentRegistration() async throws {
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
            case .existing, .existingPending: Issue.record("unexpected existing outcome")
            }
        }
        #expect((registered) == (1))
        #expect((pending) == (1))
        let rows = try await devices.list(status: nil)
        #expect((rows.count) == (2))
    }

    @Test func testDeviceCSVImport() async throws {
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
            #expect((result.status) == (.ok), "csv import failed: \(result.json)")
            let lines = result.json["results"] as? [[String: Any]]
            #expect((lines?.count) == (2))
            #expect((lines?.first?["outcome"] as? String) == ("registered"))
            // The owner is required: the row without user_id is an error.
            #expect((lines?.last?["outcome"] as? String) == ("error"))

            // Importing the same rows again creates nothing new: the
            // registered row is reported as existing, and the ownerless
            // row is an error again.
            let repeated = try await testCall(
                client, .post, "/api/devices",
                rawBody: Data(csv.utf8), contentType: "text/csv",
                cookie: admin.cookie, csrf: admin.csrf
            )
            #expect((repeated.status) == (.ok), "csv re-import failed: \(repeated.json)")
            let repeatedLines = repeated.json["results"] as? [[String: Any]]
            #expect((repeatedLines?.count) == (2))
            #expect((repeatedLines?.map { $0["outcome"] as? String }) == (["existing", "error"]))
        }
        let devices = try await DeviceRepository(db: env.db).list(status: nil)
        #expect((devices.count) == (1))
        let importAudits = try await env.db.query(
            "SELECT details FROM audit_logs WHERE action = 'device.csv_imported' ORDER BY id"
        )
        #expect((importAudits.count) == (2))
        let latestDetails = try #require(importAudits.last?.column("details")?.string)
        let details = try #require(JSONSerialization.jsonObject(with: Data(latestDetails.utf8)) as? [String: Any])
        #expect((details["registered"] as? Int) == (0))
        #expect((details["pending"] as? Int) == (0))
        #expect((details["existing"] as? Int) == (1))
    }

    // MARK: - PR #17 review fixes

    @Test func testCSVImportRowErrorsAndCRLFLineNumbers() async throws {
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
            #expect((result.status) == (.ok), "csv import failed: \(result.json)")
            let lines = result.json["results"] as? [[String: Any]]
            #expect((lines?.count) == (3))
            #expect((lines?[0]["line"] as? Int) == (2))
            #expect((lines?[0]["outcome"] as? String) == ("error"))
            #expect((lines?[1]["line"] as? Int) == (3))
            #expect((lines?[1]["outcome"] as? String) == ("error"))
            #expect((lines?[2]["line"] as? Int) == (4))
            #expect((lines?[2]["outcome"] as? String) == ("registered"))
        }
        let devices = try await DeviceRepository(db: env.db).list(status: nil)
        #expect((devices.count) == (1))
    }
}

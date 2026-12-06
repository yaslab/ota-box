import Foundation
import Hummingbird
import HummingbirdTesting
import Logging
import XCTest

@testable import App

final class AppTests: XCTestCase {
    func testHealthzReturnsOK() async throws {
        let config = AppConfig(
            host: "127.0.0.1",
            port: 0,
            dataDir: NSTemporaryDirectory() + "ota-box-test-\(UUID().uuidString)",
            masterKeyBase64: Data(repeating: 7, count: 32).base64EncodedString(),
            masterKeyGeneration: 1,
            masterKeyPreviousBase64: nil,
            masterKeyPreviousGeneration: nil,
            publicBaseURL: "http://localhost",
            timeZoneIdentifier: "Asia/Tokyo",
            smtpHost: nil,
            smtpPort: 587,
            smtpUsername: nil,
            smtpPassword: nil,
            smtpFrom: "ota-box@localhost",
            smtpSecurity: "none",
            uploadMaxFileBytes: 2_000_000_000, uploadMaxTotalBytes: 4_000_000_000,
            aapt2Path: nil
        )
        let app = try await buildApplication(config: config)
        try await app.test(.router) { client in
            try await client.execute(uri: "/healthz", method: .get) { response in
                XCTAssertEqual(response.status, .ok)
                // docs/spec.md §6.5: a fixed short string, no internal state.
                let body = String(buffer: response.body)
                XCTAssertEqual(body, "ok")
            }
            try await client.execute(uri: "/no-such-route", method: .get) { response in
                XCTAssertEqual(response.status, .notFound)
                let body = String(buffer: response.body)
                XCTAssertTrue(body.contains("\"error\""), "Errors should be JSON: \(body)")
            }
        }
    }

    /// Headers set on an HTTPError (e.g. Retry-After from rate limiting)
    /// must survive the conversion to the JSON error format.
    func testErrorMiddlewareCarriesHeaders() async throws {
        let router = Router()
        router.addMiddleware {
            JSONErrorMiddleware()
        }
        router.get("limited") { _, _ -> String in
            throw HTTPError(.tooManyRequests, headers: [.retryAfter: "30"], message: "slow down")
        }
        let app = Application(
            router: router,
            configuration: .init(address: .hostname("127.0.0.1", port: 0)),
            logger: Logger(label: "test")
        )
        try await app.test(.router) { client in
            try await client.execute(uri: "/limited", method: .get) { response in
                XCTAssertEqual(response.status, .tooManyRequests)
                XCTAssertEqual(response.headers[.retryAfter], "30")
                let body = String(buffer: response.body)
                XCTAssertTrue(body.contains("\"error\""), "Errors should be JSON: \(body)")
            }
        }
    }
}

import Foundation
import Hummingbird
import HummingbirdTesting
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
            publicBaseURL: "http://localhost"
        )
        let app = try await buildApplication(config: config)
        try await app.test(.router) { client in
            try await client.execute(uri: "/healthz", method: .get) { response in
                XCTAssertEqual(response.status, .ok)
                let body = String(buffer: response.body)
                XCTAssertTrue(body.contains("\"ok\""), "Unexpected body: \(body)")
            }
            try await client.execute(uri: "/no-such-route", method: .get) { response in
                XCTAssertEqual(response.status, .notFound)
                let body = String(buffer: response.body)
                XCTAssertTrue(body.contains("\"error\""), "Errors should be JSON: \(body)")
            }
        }
    }
}

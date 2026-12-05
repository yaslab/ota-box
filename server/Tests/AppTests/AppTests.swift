import Foundation
import Hummingbird
import HummingbirdTesting
import XCTest

@testable import App

final class AppTests: XCTestCase {
    func testHealthzReturnsOK() async throws {
        let app = buildApplication()
        try await app.test(.router) { client in
            try await client.execute(uri: "/healthz", method: .get) { response in
                XCTAssertEqual(response.status, .ok)
                let health = try JSONDecoder().decode(
                    HealthResponse.self,
                    from: Data(response.body.readableBytesView)
                )
                XCTAssertEqual(health.status, "ok")
            }
        }
    }
}

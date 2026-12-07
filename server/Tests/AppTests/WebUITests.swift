import Foundation
import HTTPTypes
import Hummingbird
import HummingbirdTesting
import XCTest

@testable import App

final class WebUITests: XCTestCase {
    func testWebUIShellAndHeaders() async throws {
        let env = try await makeAppTestEnv()
        let app = makeTestApp(env)
        try await app.test(.router) { client in
            for path in ["/", "/login", "/totp", "/password-reset", "/account/settings",
                         "/device-registration", "/admin", "/admin/apps", "/admin/pages",
                         "/admin/users", "/admin/tokens", "/admin/devices",
                         "/admin/audit-logs", "/admin/failed-mail", "/admin/profile-expiry",
                         "/d/some-token", "/distribution/1", "/activate/token",
                         "/totp-reset/token", "/password-reset/token"] {
                let result = try await testCall(client, .get, path)
                XCTAssertEqual(result.status, .ok, path)
                XCTAssertEqual(result.header("content-type"), "text/html; charset=utf-8", path)
                XCTAssertEqual(result.header("referrer-policy"), "no-referrer", path)
                XCTAssertEqual(result.header("cache-control"), "no-store", path)
                let csp = result.header("content-security-policy") ?? ""
                XCTAssertTrue(csp.contains("script-src 'self'"), path)
                XCTAssertTrue(csp.contains("style-src 'self'"), path)
                XCTAssertFalse(csp.contains("unsafe-inline"), path)
                let html = String(decoding: result.data, as: UTF8.self)
                XCTAssertTrue(html.contains("OTA Box"), path)
                XCTAssertTrue(html.contains("/assets/web-ui.js"), path)
                XCTAssertTrue(html.contains("/assets/web-ui.css"), path)
                XCTAssertFalse(html.contains("<script>"), path)
                XCTAssertFalse(html.contains("<style>"), path)
                // The shell carries no release data of its own.
                XCTAssertFalse(html.contains("fixture-"), path)
            }
            // Script and style are separate same-origin assets, and the
            // script registers events without inline handlers.
            for (path, contentType) in [
                ("/assets/web-ui.css", "text/css; charset=utf-8"),
                ("/assets/web-ui.js", "text/javascript; charset=utf-8"),
                ("/assets/web-ui-qr.js", "text/javascript; charset=utf-8"),
            ] {
                let asset = try await testCall(client, .get, path)
                XCTAssertEqual(asset.status, .ok, path)
                XCTAssertEqual(asset.header("content-type"), contentType, path)
                XCTAssertEqual(asset.header("cache-control"), "no-store", path)
            }
            let script = try await testCall(client, .get, "/assets/web-ui.js")
            let js = String(decoding: script.data, as: UTF8.self)
            XCTAssertTrue(js.contains("addEventListener"))
            // The post-login return path can carry a distribution page
            // token, so it travels in sessionStorage, never in a
            // ?next= query that the Caddy access log would record.
            XCTAssertTrue(js.contains("sessionStorage"))
            XCTAssertFalse(js.contains("?next="))
            XCTAssertFalse(js.contains("onclick="))
            XCTAssertFalse(js.contains("onsubmit="))
            XCTAssertFalse(js.contains("onchange="))
        }
    }

}

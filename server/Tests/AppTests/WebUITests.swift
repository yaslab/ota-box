import Foundation
import HTTPTypes
import Hummingbird
import HummingbirdTesting
import Testing

@testable import App

@Suite struct WebUITests {
    @Test func testWebUIShellAndHeaders() async throws {
        let env = try await makeAppTestEnv()
        let app = makeTestApp(env)
        try await app.test(.router) { client in
            for path in [
                "/", "/login", "/totp", "/password-reset", "/account/settings",
                "/device-registration", "/admin", "/admin/apps", "/admin/pages",
                "/admin/users", "/admin/tokens", "/admin/devices",
                "/admin/audit-logs", "/admin/failed-mail", "/admin/profile-expiry",
                "/d/some-token", "/distribution/1", "/activate/token",
                "/totp-reset/token", "/password-reset/token",
            ] {
                let result = try await testCall(client, .get, path)
                #expect((result.status) == (.ok), "\(path)")
                #expect((result.header("content-type")) == ("text/html; charset=utf-8"), "\(path)")
                #expect((result.header("referrer-policy")) == ("no-referrer"), "\(path)")
                #expect((result.header("cache-control")) == ("no-store"), "\(path)")
                let csp = result.header("content-security-policy") ?? ""
                #expect(csp.contains("script-src 'self'"), "\(path)")
                #expect(csp.contains("style-src 'self'"), "\(path)")
                #expect(!(csp.contains("unsafe-inline")), "\(path)")
                let html = String(decoding: result.data, as: UTF8.self)
                #expect(html.contains("OTA Box"), "\(path)")
                #expect(html.contains("/assets/web-ui.js"), "\(path)")
                #expect(html.contains("/assets/web-ui.css"), "\(path)")
                #expect(!(html.contains("<script>")), "\(path)")
                #expect(!(html.contains("<style>")), "\(path)")
                // The shell carries no release data of its own.
                #expect(!(html.contains("fixture-")), "\(path)")
            }
            // Script and style are separate same-origin assets, and the
            // script registers events without inline handlers.
            for (path, contentType) in [
                ("/assets/web-ui.css", "text/css; charset=utf-8"),
                ("/assets/web-ui.js", "text/javascript; charset=utf-8"),
                ("/assets/web-ui-qr.js", "text/javascript; charset=utf-8"),
            ] {
                let asset = try await testCall(client, .get, path)
                #expect((asset.status) == (.ok), "\(path)")
                #expect((asset.header("content-type")) == (contentType), "\(path)")
                #expect((asset.header("cache-control")) == ("no-store"), "\(path)")
            }
            let script = try await testCall(client, .get, "/assets/web-ui.js")
            let js = String(decoding: script.data, as: UTF8.self)
            #expect(js.contains("addEventListener"))
            // The post-login return path can carry a distribution page
            // token, so it travels in sessionStorage, never in a
            // ?next= query that the Caddy access log would record.
            #expect(js.contains("sessionStorage"))
            #expect(!(js.contains("?next=")))
            #expect(!(js.contains("onclick=")))
            #expect(!(js.contains("onsubmit=")))
            #expect(!(js.contains("onchange=")))
        }
    }

}

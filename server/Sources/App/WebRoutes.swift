import Foundation
import HTTPTypes
import Hummingbird
import NIOCore

// Web UI shell (step 6, docs/spec.md §7). Static HTML/CSS/JS
// resources render every screen in the browser from the JSON APIs;
// the shell itself contains no release or user data, so serving it
// without a session leaks nothing. The data endpoints keep their own
// session and access checks, and an unauthenticated distribution
// page shows only the login guidance. Script and style live in
// separate same-origin files and events are registered with
// addEventListener, so the CSP needs no 'unsafe-inline'
// (docs/design/security.md).
//
// The page token appears in /d/{page_token} URLs, so responses carry
// Referrer-Policy: no-referrer and are never cached.

private func webUIResponse() -> Response {
    guard let url = Bundle.module.url(forResource: "web-ui", withExtension: "html"),
          let data = try? Data(contentsOf: url)
    else {
        return jsonError(.internalServerError, "internal_error", "画面を読み込めません")
    }
    var headers: HTTPFields = [.contentType: "text/html; charset=utf-8"]
    headers.append(HTTPField(name: HTTPField.Name("Cache-Control")!, value: "no-store"))
    headers.append(HTTPField(name: HTTPField.Name("Referrer-Policy")!, value: "no-referrer"))
    headers.append(HTTPField(name: HTTPField.Name("X-Content-Type-Options")!, value: "nosniff"))
    headers.append(HTTPField(
        name: HTTPField.Name("Content-Security-Policy")!,
        value: "default-src 'self'; script-src 'self'; style-src 'self'; "
            + "img-src 'self' data:; connect-src 'self'; "
            + "frame-ancestors 'none'; base-uri 'none'; form-action 'self'"
    ))
    return Response(status: .ok, headers: headers, body: .init(byteBuffer: ByteBuffer(bytes: data)))
}

/// One static Web UI asset (CSS/JS). No user or release data, so no
/// session is required; never cached, so a deploy cannot pair a new
/// shell with stale script.
private func webUIAssetResponse(resource: String, contentType: String) -> Response {
    guard let url = Bundle.module.url(forResource: resource, withExtension: nil),
          let data = try? Data(contentsOf: url)
    else {
        return jsonError(.internalServerError, "internal_error", "画面を読み込めません")
    }
    var headers: HTTPFields = [.contentType: contentType]
    headers.append(HTTPField(name: HTTPField.Name("Cache-Control")!, value: "no-store"))
    headers.append(HTTPField(name: HTTPField.Name("X-Content-Type-Options")!, value: "nosniff"))
    return Response(status: .ok, headers: headers, body: .init(byteBuffer: ByteBuffer(bytes: data)))
}

func registerWebRoutes(router: Router<AppRequestContext>) {
    let paths = [
        "", // home: GET /
        "login",
        "totp",
        "password-reset",
        "password-reset/:token",
        "activate/:token",
        "totp-reset/:token",
        "account/settings",
        "device-registration",
        "d/:pageToken",
        "distribution/:pageID",
        "admin",
        "admin/apps",
        "admin/pages",
        "admin/users",
        "admin/tokens",
        "admin/audit-logs",
        "admin/failed-mail",
        "admin/devices",
        "admin/profile-expiry",
    ]
    for path in paths {
        router.get(RouterPath(path)) { _, _ -> Response in
            webUIResponse()
        }
    }
    router.get("assets/web-ui.css") { _, _ -> Response in
        webUIAssetResponse(resource: "web-ui.css", contentType: "text/css; charset=utf-8")
    }
    router.get("assets/web-ui.js") { _, _ -> Response in
        webUIAssetResponse(
            resource: "web-ui.js", contentType: "text/javascript; charset=utf-8"
        )
    }
    router.get("assets/web-ui-qr.js") { _, _ -> Response in
        webUIAssetResponse(
            resource: "web-ui-qr.js", contentType: "text/javascript; charset=utf-8"
        )
    }
}

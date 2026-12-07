import Foundation
import HTTPTypes
import Hummingbird
import NIOCore

// File delivery helpers shared by the distribution routes: the
// X-Accel-Redirect response that hands the body to Caddy, the
// fallback icon, manifest headers, and install-event recording
// rules (docs/spec.md §6.2, docs/design/infrastructure.md).

/// Percent-encodes one path segment for the X-Accel-Redirect header.
/// Storage names come from uploaded file names and may contain spaces,
/// `#`, `%` or non-ASCII characters; Caddy decodes the rewritten URI
/// path before opening the file.
private func encodedPathSegment(_ segment: String) -> String {
    var allowed = CharacterSet.alphanumerics
    allowed.insert(charactersIn: "-._~")
    return segment.addingPercentEncoding(withAllowedCharacters: allowed) ?? segment
}

/// The X-Accel-Redirect value for a file inside the builds directory,
/// or nil when the stored path would escape it. Stored paths are
/// written by the upload flow, but they are checked again here so a
/// corrupt row cannot make Caddy serve files outside the builds
/// directory.
func accelRedirectPath(buildsDir: String, storagePath: String) -> String? {
    guard !storagePath.isEmpty, !storagePath.hasPrefix("/") else { return nil }
    let components = storagePath.split(separator: "/", omittingEmptySubsequences: false)
    guard components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { return nil }
    let absolute = (buildsDir as NSString).appendingPathComponent(storagePath)
    let standardizedBuilds = (buildsDir as NSString).standardizingPath
    let standardized = (absolute as NSString).standardizingPath
    guard standardized.hasPrefix(standardizedBuilds + "/") else { return nil }
    return "/" + components.map { encodedPathSegment(String($0)) }.joined(separator: "/")
}

func fileExists(buildsDir: String, storagePath: String) -> Bool {
    guard accelRedirectPath(buildsDir: buildsDir, storagePath: storagePath) != nil else {
        return false
    }
    let absolute = (buildsDir as NSString).appendingPathComponent(storagePath)
    var isDirectory: ObjCBool = false
    return FileManager.default.fileExists(atPath: absolute, isDirectory: &isDirectory)
        && !isDirectory.boolValue
}

/// Content-Disposition with an ASCII fallback name plus the RFC 5987
/// UTF-8 form, so non-ASCII file names survive.
func contentDisposition(fileName: String) -> String {
    let fallback = fileName.unicodeScalars.map { scalar -> Character in
        if scalar.isASCII, scalar.value >= 0x20, scalar.value != 0x7F,
            scalar != "\"", scalar != "\\"
        {
            return Character(scalar)
        }
        return "_"
    }
    var allowed = CharacterSet.alphanumerics
    allowed.insert(charactersIn: "!#$&+-.^_`|~")
    let encoded = fileName.addingPercentEncoding(withAllowedCharacters: allowed) ?? "file"
    return "attachment; filename=\"\(String(fallback))\"; filename*=UTF-8''\(encoded)"
}

/// The response that hands file delivery to Caddy: no body, just the
/// headers Caddy needs (docs/design/infrastructure.md). Without Caddy
/// in front (local development) this returns an empty body; production
/// always runs behind Caddy.
func accelResponse(
    buildsDir: String, storagePath: String,
    contentType: String, fileName: String
) -> Response? {
    guard let redirect = accelRedirectPath(buildsDir: buildsDir, storagePath: storagePath) else {
        return nil
    }
    var headers: HTTPFields = [.contentType: contentType]
    headers.append(
        HTTPField(
            name: .cacheControl, value: "private, no-store"
        ))
    headers.append(
        HTTPField(
            name: RouteHeaders.xAccelRedirect, value: redirect
        ))
    headers.append(
        HTTPField(
            name: .contentDisposition,
            value: contentDisposition(fileName: fileName)
        ))
    return Response(status: .ok, headers: headers, body: .init(byteBuffer: ByteBuffer()))
}

func fallbackIconResponse(cacheControl: String) -> Response {
    guard let data = FallbackIcon.data() else {
        return jsonError(.internalServerError, "internal_error", "代替画像を読み込めません")
    }
    var headers: HTTPFields = [.contentType: "image/png"]
    headers.append(
        HTTPField(
            name: .cacheControl, value: cacheControl
        ))
    headers.append(
        HTTPField(
            name: .contentDisposition,
            value: contentDisposition(fileName: "icon.png")
        ))
    return Response(
        status: .ok, headers: headers,
        body: .init(byteBuffer: ByteBuffer(bytes: data))
    )
}

func manifestHeaders() -> HTTPFields {
    var headers: HTTPFields = [.contentType: "text/xml; charset=utf-8"]
    headers.append(
        HTTPField(
            name: .cacheControl, value: "private, no-store"
        ))
    return headers
}

/// Whether this request should be recorded as a file fetch. Range
/// requests after the first byte and HEAD requests are part of the
/// same download, not new install attempts.
func shouldRecordFileFetch(_ request: Request) -> Bool {
    if request.method == .head { return false }
    guard let range = request.headers[.range] else { return true }
    let value = range.trimmingCharacters(in: .whitespaces).lowercased()
    return value.hasPrefix("bytes=0-") || value.hasPrefix("bytes=-")
}

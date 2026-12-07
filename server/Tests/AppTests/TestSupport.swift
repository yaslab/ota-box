// Shared test fixtures and helpers for the AppTests module.

import Foundation
import HTTPTypes
import Hummingbird
import HummingbirdTesting
import Logging
import NIOCore
import SQLiteNIO
import XCTest

@testable import App

// MARK: - Fixtures
//
// The binary fixtures below were generated once and embedded as base64:
// - mobileprovision: a CMS/PKCS#7 signed plist produced with
//   `openssl cms -sign -nodetach` over a plist whose ExpirationDate is
//   2027-05-01 and ProvisionedDevices holds two UDIDs. The plist has no
//   DeveloperCertificates; the CMS signer certificate (self-signed,
//   generated for the fixture) expires 2028-01-10 and must not be used
//   as the developer signing-certificate expiry.
// - developerCertificate: a self-signed EC certificate expiring
//   2031-01-14T06:57:33Z, deliberately different from the CMS signer
//   certificate above. It is inserted as a DeveloperCertificates entry
//   to verify that the expiry is read from the plist.
// - apk: a minimal APK assembled by a script — a hand-built binary
//   AndroidManifest.xml (package com.example.androidapp, versionCode 42,
//   versionName 1.2.3, label/icon as resource references) and a
//   resources.arsc resolving the label to "Android Test App" and the
//   icon to res/mipmap-xxxhdpi/ic_launcher.png. The same file was
//   verified with `aapt2 dump badging`.
// - cgbiPNG: a 4x2 CgBI PNG (BGRA premultiplied, raw deflate).

enum Fixtures {
    static let mobileprovision = Data(
        base64Encoded:
            "MIIHfQYJKoZIhvcNAQcCoIIHbjCCB2oCAQExDTALBglghkgBZQMEAgEwggH0BgkqhkiG9w0BBwGgggHlBIIB4Tw/eG1sIHZlcnNpb249IjEuMCIgZW5jb2Rpbmc9IlVURi04Ij8+CjwhRE9DVFlQRSBwbGlzdCBQVUJMSUMgIi0vL0FwcGxlLy9EVEQgUExJU1QgMS4wLy9FTiIgImh0dHA6Ly93d3cuYXBwbGUuY29tL0RURHMvUHJvcGVydHlMaXN0LTEuMC5kdGQiPgo8cGxpc3QgdmVyc2lvbj0iMS4wIj4KPGRpY3Q+Cgk8a2V5PkV4cGlyYXRpb25EYXRlPC9rZXk+Cgk8ZGF0ZT4yMDI3LTA1LTAxVDEyOjAwOjAwWjwvZGF0ZT4KCTxrZXk+TmFtZTwva2V5PgoJPHN0cmluZz5UZXN0IFByb2ZpbGU8L3N0cmluZz4KCTxrZXk+UHJvdmlzaW9uZWREZXZpY2VzPC9rZXk+Cgk8YXJyYXk+CgkJPHN0cmluZz4wMDAwODExMC0wMDBBMUIyQzNENEU1MDFFPC9zdHJpbmc+CgkJPHN0cmluZz4wMDAwODAzMC0wMDEyMzQ1Njc4OTBBQkNEPC9zdHJpbmc+Cgk8L2FycmF5PgoJPGtleT5Qcm92aXNpb25zQWxsRGV2aWNlczwva2V5PgoJPGZhbHNlLz4KPC9kaWN0Pgo8L3BsaXN0PgqgggMXMIIDEzCCAfugAwIBAgIUSbPbN9cLl3bFIOhsoebhDYjrAoQwDQYJKoZIhvcNAQELBQAwGTEXMBUGA1UEAwwOVGVzdCBEZXZlbG9wZXIwHhcNMjYxMjA2MDA0ODE4WhcNMjgwMTEwMDA0ODE4WjAZMRcwFQYDVQQDDA5UZXN0IERldmVsb3BlcjCCASIwDQYJKoZIhvcNAQEBBQADggEPADCCAQoCggEBALLEZQqnDGsqbTqXQgrLPjiifVkaQr7AEFhu8C/L3NVeoW+vbYKXttbVo8KIAVYTpgT9FRYUV3BWWHakdHdteJd9gC3cx6+3fI7bgog57qD6I2ZRd92/+/ql8jJTvhs/jrUC5pBXG1q7fVCtjvRjIhOoaXaCmn4Xvnil4bP0nbLoitUtG2lGnlrD0Ihsjn+yrEgVpYK4J1W1l5KRlEYWVSo/08p9o5M0r4jM7U7E0CnB51Rb/LT+Lg8NV0KKTmmM7K0+4O023aBRoxMcUKvoqKcNDkAtac/DZ0KaBMEYLJbPbombytqUHZxeG69JbGEb9KpqLL1+WCLuG2898Ck6n9UCAwEAAaNTMFEwHQYDVR0OBBYEFL1ZX3/ylN07upO4C4A7i+60T2kHMB8GA1UdIwQYMBaAFL1ZX3/ylN07upO4C4A7i+60T2kHMA8GA1UdEwEB/wQFMAMBAf8wDQYJKoZIhvcNAQELBQADggEBAImNUjdKfuqkwwmacvvpw+B6P26F0rRUcrk1FTPWPGLGrTJebCxrimehDX4s6bInUatfUDkrn8lQbOhccnzOgIpOnkN6JYHvhBekuq5BVWc8/ENQxECbLp6OEey5AP7OSl2Z/2z3zTfTqAbQs/w+4UJxz6dKWW0fBZrzHgANa4q1VBIC6n2m2g3tm3jiB8935r8z1y1WgdSe6uzzr9ieATuFdcl1QSliFpbZjUApW2+5MdhmrkxTmfkkosJwKToEkwnCOIW9YUR38p+R5+SyOCS731wxOOGU+GUQicVhnMp1I5PeZMRsbX4IIaIa4JsQI5yJW2jfwkotk7H83pHu6rMxggJBMIICPQIBATAxMBkxFzAVBgNVBAMMDlRlc3QgRGV2ZWxvcGVyAhRJs9s31wuXdsUg6Gyh5uENiOsChDALBglghkgBZQMEAgGggeQwGAYJKoZIhvcNAQkDMQsGCSqGSIb3DQEHATAcBgkqhkiG9w0BCQUxDxcNMjYxMjA2MDA1MjUwWjAvBgkqhkiG9w0BCQQxIgQgXEp2E0SkXjAs4IXv1bwuyFvitigFZViSCSnRFr6bgUUweQYJKoZIhvcNAQkPMWwwajALBglghkgBZQMEASowCwYJYIZIAWUDBAEWMAsGCWCGSAFlAwQBAjAKBggqhkiG9w0DBzAOBggqhkiG9w0DAgICAIAwDQYIKoZIhvcNAwICAUAwBwYFKw4DAgcwDQYIKoZIhvcNAwICASgwDQYJKoZIhvcNAQEBBQAEggEAHOQSJBDwcsDZk2wqipgtfZKxYm43t+QKLb+cHe9M4gRKypbL88LoQ5uuTVCJ2u92ikF/17tBKVM7kRSL0Tk4AxMpcTlg1T/REca3G/TVWVUISiDfP7XFF73pXuZXH1xki+tqvas2tK7rFMXte6pz0mMDwanOJIN/WLGirYavFtKW5gw6+XqMpvq0X3jIun1kZh0it8bUupZ9Hg1v/O2Es82o+AMKJp5r6H5tXCgmr3yzJvBrpO21heMr5wjwybPci0zpRqUzkSsG+SMO1BG3ZpQsvWSx+H/HjdEcZNTQHmUht2BeRjGU5oKvn62oF50hXKOlaQywX9UxzdKZrDgQVA=="
    )!
    static let developerCertificate = Data(
        base64Encoded:
            "MIIBnjCCAUWgAwIBAgIUXu4wtPbqYpD1F0TQ3OOgxMFOQ08wCgYIKoZIzj0EAwIwJTEjMCEGA1UEAwwaVGVzdCBEZXZlbG9wZXIgQ2VydGlmaWNhdGUwHhcNMjYxMjA2MDY1NzMzWhcNMzEwMTE0MDY1NzMzWjAlMSMwIQYDVQQDDBpUZXN0IERldmVsb3BlciBDZXJ0aWZpY2F0ZTBZMBMGByqGSM49AgEGCCqGSM49AwEHA0IABI78NoqpHNQd5qArtOXGJa2pTPupORWzRfz5Zr4nli0Ffl7M9RuYw2g6Iz5IMzhB6bZDZywRHCVn/1Cv4fxG/gmjUzBRMB0GA1UdDgQWBBQITCuGh4yb3Mu1VIFRJ/gDfHysNDAfBgNVHSMEGDAWgBQITCuGh4yb3Mu1VIFRJ/gDfHysNDAPBgNVHRMBAf8EBTADAQH/MAoGCCqGSM49BAMCA0cAMEQCIHL6ZHPxzQ/bbftDiIMYruX2h720cyiC0xQlCYdfYMo1AiBXsg96GRvyMZ7SE2JuDRgJ/xE9AZey+cddoHzsS7DdTQ=="
    )!
    static let apk = Data(
        base64Encoded:
            "UEsDBBQAAAAIAJkLhl1yPz8IIwEAAEgCAAATAAAAQW5kcm9pZE1hbmlmZXN0LnhtbHWQPU/DMBCGz/kgqbJ0QFUk+gsikYiPATGWpQNCTIwIk7jUqpNYiUFIDOVHMPJf6Rvq0rQqZz3R3evLne9cCmnqEDEadx+KyBr8KW3tFFyBCbgHj0ABAz7AF/gGSTI3Rl9nWZvPRcnblFdFU8sizesy43qRNaLNrEZhWPJKzkRrKAg0zxf8RVAUvYmmlXV1Uxe96I6XXcS1VjLnBgr5vuLPQpHnyRzhaIQeqXjnpVZi0xf5yDtLz9MLimOtuJnVTTl5lap46LWhTxbSJe3aicPYGKzXwZhDa//P2JBi6/7ANrID/WlP7348xnF7OtaO7f/ihlZ37R3iYWI1Dwxs3sDWv92r79v6Tu95R9taaM+WnRbsaM7SPTBDV+uQ3s3A/pl5BVBLAwQUAAAACACZC4Zd/sRMsMwAAADoAgAADgAAAHJlc291cmNlcy5hcnNjY2LgYXjBxMDAyADCMgwxQBrIhQCgoAoDAggDsYCAY15KUX5mikJIanGJgmNBAYOSUlFqsX5uZkFuYoFuRUVFRkpBpn5mcnxOYmleckZqkV5BXjrQUAXGBqDB9UAzEhkKgHDkAgVGSBhHMCLCGhT2Fgy4w54TiNnYikuKMoGBycGRUpRYnpiUkwrW54BHHzcQc3AkFhTE5yXmpjJwcyNFDEieiUmAQYQBFv9QI5h8GBKQxAKA2IIC/3IgaGZkO5mw2AkTo4adjFA7QTQAUEsDBBQAAAAIAJkLhl1bxBc9YAAAAGcAAAAiAAAAcmVzL21pcG1hcC14eHhoZHBpL2ljX2xhdW5jaGVyLnBuZ+sM8HPn5ZLiYmBgYHFOd/IE0gyzg34GAyleTw+XIJA4EDNxsAHJ+hW1yUBKztPFMSQ5IeHH//kLGxcebGxk7Gh4cGTLlP8KDCn/zK+H2zMysDwyfgwyytPVz2WdU0ITAFBLAQIUAxQAAAAIAJkLhl1yPz8IIwEAAEgCAAATAAAAAAAAAAAAAACAAQAAAABBbmRyb2lkTWFuaWZlc3QueG1sUEsBAhQDFAAAAAgAmQuGXf7ETLDMAAAA6AIAAA4AAAAAAAAAAAAAAIABVAEAAHJlc291cmNlcy5hcnNjUEsBAhQDFAAAAAgAmQuGXVvEFz1gAAAAZwAAACIAAAAAAAAAAAAAAIABTAIAAHJlcy9taXBtYXAteHh4aGRwaS9pY19sYXVuY2hlci5wbmdQSwUGAAAAAAMAAwDNAAAA7AIAAAAA"
    )!
    static let cgbiPNG = Data(base64Encoded: "iVBORw0KGgoAAAAEQ2dCSQAAAACbUvlTAAAADUlIRFIAAAAEAAAAAggGAAAAf6h9YwAAAB5JREFUY2Bg+P+foYGhwYGBAYiA4MS0lP8gAGT+N9dXPwEABOIz4wAAAABJRU5ErkJggg==")!

    /// Builds an IPA in code: binary Info.plist, the fixture profile and
    /// the CgBI icon, stored (uncompressed) in a zip.
    static func ipa(bundleID: String = "com.example.testapp") throws -> Data {
        let info: [String: Any] = [
            "CFBundleIdentifier": bundleID,
            "CFBundleShortVersionString": "2.0",
            "CFBundleVersion": "77",
            "CFBundleDisplayName": "Test App",
            "CFBundleName": "TestApp",
            "CFBundleExecutable": "TestApp",
            "MinimumOSVersion": "16.0",
            "CFBundleIconFiles": ["AppIcon60x60"],
        ]
        let plist = try PropertyListSerialization.data(fromPropertyList: info, format: .binary, options: 0)
        return TestZip.build([
            ("Payload/TestApp.app/Info.plist", plist),
            ("Payload/TestApp.app/embedded.mobileprovision", mobileprovision),
            ("Payload/TestApp.app/AppIcon60x60@2x.png", cgbiPNG),
            ("Payload/TestApp.app/TestApp", Data([0xCF, 0xFA, 0xED, 0xFE])),
        ])
    }
}

/// Minimal stored-entry zip writer for fixtures.
enum TestZip {
    static func build(_ entries: [(name: String, data: Data)]) -> Data {
        var out = Data()
        var central = Data()
        for (name, data) in entries {
            let nameBytes = [UInt8](name.utf8)
            let crc = crc32([UInt8](data))
            let offset = out.count
            out.append(contentsOf: le32(0x0403_4B50))
            out.append(contentsOf: le16(20)) // version needed
            out.append(contentsOf: le16(0)) // flags
            out.append(contentsOf: le16(0)) // method: stored
            out.append(contentsOf: le16(0)) // time
            out.append(contentsOf: le16(0)) // date
            out.append(contentsOf: le32(crc))
            out.append(contentsOf: le32(UInt32(data.count)))
            out.append(contentsOf: le32(UInt32(data.count)))
            out.append(contentsOf: le16(UInt16(nameBytes.count)))
            out.append(contentsOf: le16(0)) // extra length
            out.append(contentsOf: nameBytes)
            out.append(data)

            central.append(contentsOf: le32(0x0201_4B50))
            central.append(contentsOf: le16(20)) // version made by
            central.append(contentsOf: le16(20)) // version needed
            central.append(contentsOf: le16(0))
            central.append(contentsOf: le16(0))
            central.append(contentsOf: le16(0))
            central.append(contentsOf: le16(0))
            central.append(contentsOf: le32(crc))
            central.append(contentsOf: le32(UInt32(data.count)))
            central.append(contentsOf: le32(UInt32(data.count)))
            central.append(contentsOf: le16(UInt16(nameBytes.count)))
            central.append(contentsOf: le16(0)) // extra
            central.append(contentsOf: le16(0)) // comment
            central.append(contentsOf: le16(0)) // disk
            central.append(contentsOf: le16(0)) // internal attrs
            central.append(contentsOf: le32(0)) // external attrs
            central.append(contentsOf: le32(UInt32(offset)))
            central.append(contentsOf: nameBytes)
        }
        let centralOffset = out.count
        out.append(central)
        out.append(contentsOf: le32(0x0605_4B50))
        out.append(contentsOf: le16(0))
        out.append(contentsOf: le16(0))
        out.append(contentsOf: le16(UInt16(entries.count)))
        out.append(contentsOf: le16(UInt16(entries.count)))
        out.append(contentsOf: le32(UInt32(central.count)))
        out.append(contentsOf: le32(UInt32(centralOffset)))
        out.append(contentsOf: le16(0))
        return out
    }

    private static func le16(_ v: UInt16) -> [UInt8] {
        [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF)]
    }

    private static func le32(_ v: UInt32) -> [UInt8] {
        [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 24) & 0xFF)]
    }

    private static let crcTable: [UInt32] = (0..<256).map { i in
        var c = UInt32(i)
        for _ in 0..<8 {
            c = (c & 1) != 0 ? (0xEDB8_8320 ^ (c >> 1)) : (c >> 1)
        }
        return c
    }

    static func crc32(_ bytes: [UInt8]) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for b in bytes {
            crc = crcTable[Int((crc ^ UInt32(b)) & 0xFF)] ^ (crc >> 8)
        }
        return crc ^ 0xFFFF_FFFF
    }
}

/// Writes fixture bytes to a temporary file so archive tests use the
/// same file-based path as production uploads. The file is removed when
/// the body returns; a `ZipArchive` returned from the body keeps its
/// already-open `FileHandle`, which remains readable after unlink on
/// Linux and macOS.
func withTemporaryFile<T>(_ data: Data, _ body: (URL) throws -> T) throws -> T {
    let url = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("ota-box-archive-test-\(UUID().uuidString)")
    try data.write(to: url)
    defer { try? FileManager.default.removeItem(at: url) }
    return try body(url)
}

func withTemporaryFile<T>(_ data: Data, _ body: (URL) async throws -> T) async throws -> T {
    let url = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("ota-box-archive-test-\(UUID().uuidString)")
    try data.write(to: url)
    defer { try? FileManager.default.removeItem(at: url) }
    return try await body(url)
}

// MARK: - Test environment

struct AppTestEnv {
    let config: AppConfig
    let db: Database
    let keys: KeyStore
    let audit: AuditLogRepository
    let outbox: EmailOutboxRepository
    let auth: AuthService
    let context: AppContext
    let logger: Logger
    let dataDir: String
}

final class AppTestEnvStore: @unchecked Sendable {
    private var envs: [AppTestEnv] = []
    private let lock = NSLock()
    func retain(_ env: AppTestEnv) {
        lock.lock()
        envs.append(env)
        lock.unlock()
    }
}

let appTestEnvStore = AppTestEnvStore()

func makeAppTestEnv(
    uploadMaxFileBytes: Int = 2_000_000_000,
    uploadMaxTotalBytes: Int = 4_000_000_000,
    aapt2Path: String? = nil
) async throws -> AppTestEnv {
    let logger = Logger(label: "test")
    let db = try await Database.openInMemory(logger: logger)
    try await db.migrate(logger: logger)
    let keys = try KeyStore(masterKeyBase64: Data(repeating: 9, count: 32).base64EncodedString(), generation: 1)
    let dataDir = (NSTemporaryDirectory() as NSString)
        .appendingPathComponent("ota-box-tests-\(UUID().uuidString)")
    let config = AppConfig(
        host: "127.0.0.1", port: 0, dataDir: dataDir,
        masterKeyBase64: nil, masterKeyGeneration: 1,
        masterKeyPreviousBase64: nil, masterKeyPreviousGeneration: nil,
        publicBaseURL: "https://ota.example.com",
        timeZoneIdentifier: "Asia/Tokyo",
        smtpHost: nil, smtpPort: 587, smtpUsername: nil, smtpPassword: nil,
        smtpFrom: "ota-box@example.com", smtpSecurity: "none",
        uploadMaxFileBytes: uploadMaxFileBytes, uploadMaxTotalBytes: uploadMaxTotalBytes,
        aapt2Path: aapt2Path
    )
    let audit = AuditLogRepository(db: db)
    let outbox = EmailOutboxRepository(db: db, keys: keys)
    let auth = AuthService(db: db, keys: keys, config: config, audit: audit, outbox: outbox, logger: logger)
    let context = AppContext(
        config: config, db: db, audit: audit, jobs: JobRegistry(logger: logger),
        outbox: outbox, keys: keys, auth: auth
    )
    let env = AppTestEnv(
        config: config, db: db, keys: keys, audit: audit, outbox: outbox,
        auth: auth, context: context, logger: logger, dataDir: dataDir
    )
    appTestEnvStore.retain(env)
    return env
}

func makeTestApp(_ env: AppTestEnv) -> some ApplicationProtocol {
    buildApplication(config: env.config, context: env.context, services: [], logger: env.logger)
}

let testTOTPSecret = Data("12345678901234567890".utf8)
let appTestPassword = "correct-horse-battery"

@discardableResult
func seedTestUser(
    env: AppTestEnv, email: String, role: String = "tester"
) async throws -> UserRecord {
    let users = UserRepository(db: env.db)
    let created = try await users.create(name: "Test User", email: email, role: role)
    try await users.setPasswordHash(userID: created.id, hash: try Passwords.hash(appTestPassword))
    try await users.setTOTPSecret(
        userID: created.id,
        encrypted: try env.keys.encrypt(testTOTPSecret, for: .totpEncryption),
        lastUsedStep: nil
    )
    try await users.updateProfile(userID: created.id, name: nil, email: nil, role: nil, status: "active")
    return try await users.findByID(created.id)!
}

// MARK: - HTTP helpers

struct TestHTTPResult {
    let status: HTTPResponse.Status
    let data: Data
    let cookies: [String: String]
    let headers: HTTPFields

    func header(_ name: String) -> String? {
        HTTPField.Name(name).flatMap { headers[$0] }
    }

    var json: [String: Any] {
        (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
    }
    var jsonArray: [[String: Any]] {
        (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] ?? []
    }
    var csrfToken: String? { json["csrf_token"] as? String }
}

func testCall<C: TestClientProtocol>(
    _ client: C,
    _ method: HTTPRequest.Method,
    _ uri: String,
    json: [String: Any]? = nil,
    rawBody: Data? = nil,
    contentType: String? = nil,
    cookie: String? = nil,
    csrf: String? = nil,
    authorization: String? = nil,
    extraHeaders: HTTPFields = [:]
) async throws -> TestHTTPResult {
    var headers: HTTPFields = [:]
    if json != nil {
        headers[.contentType] = "application/json"
    }
    if let contentType {
        headers[.contentType] = contentType
    }
    if let cookie {
        headers[.cookie] = cookie
    }
    if let csrf, let name = HTTPField.Name("X-CSRF-Token") {
        headers.append(HTTPField(name: name, value: csrf))
    }
    if let authorization {
        headers[.authorization] = authorization
    }
    for field in extraHeaders {
        headers.append(field)
    }
    let bodyData = try json.map { try JSONSerialization.data(withJSONObject: $0) } ?? rawBody
    let body = bodyData.map { ByteBuffer(bytes: $0) }
    return try await client.execute(uri: uri, method: method, headers: headers, body: body) { response in
        let data = Data(response.body.readableBytesView)
        var cookies: [String: String] = [:]
        for value in response.headers[values: .setCookie] {
            let first = value.split(separator: ";").first ?? ""
            let pair = first.split(separator: "=", maxSplits: 1)
            if pair.count == 2 {
                cookies[String(pair[0])] = String(pair[1])
            }
        }
        return TestHTTPResult(
            status: response.status, data: data, cookies: cookies, headers: response.headers
        )
    }
}

func testCookieHeader(_ cookies: [String: String], names: [String]) -> String {
    names.compactMap { name in cookies[name].map { "\(name)=\($0)" } }.joined(separator: "; ")
}

func testLogin<C: TestClientProtocol>(
    _ client: C, email: String
) async throws -> (cookie: String, csrf: String) {
    let first = try await testCall(client, .post, "/auth/login", json: ["email": email, "password": appTestPassword])
    XCTAssertEqual(first.status, .ok, "login first factor failed: \(first.json)")
    let preAuth = testCookieHeader(first.cookies, names: [SessionRepository.preAuthCookieName])
    let code = TOTP.code(secret: testTOTPSecret, step: TOTP.step(for: Date()) + 1)
    let second = try await testCall(client, .post, "/auth/totp", json: ["code": code], cookie: preAuth)
    XCTAssertEqual(second.status, .ok, "login second factor failed: \(second.json)")
    let session = testCookieHeader(second.cookies, names: [SessionRepository.sessionCookieName])
    XCTAssertFalse(session.isEmpty)
    return (session, second.csrfToken ?? "")
}

func multipartBody(parts: [(name: String, filename: String?, contentType: String?, data: Data)]) -> (Data, String) {
    let boundary = "----OTABoxTestBoundary7MA4YWxkTrZu0gW"
    var body = Data()
    for part in parts {
        body.append(contentsOf: [UInt8]("--\(boundary)\r\n".utf8))
        var disposition = "Content-Disposition: form-data; name=\"\(part.name)\""
        if let filename = part.filename {
            disposition += "; filename=\"\(filename)\""
        }
        body.append(contentsOf: [UInt8]((disposition + "\r\n").utf8))
        if let contentType = part.contentType {
            body.append(contentsOf: [UInt8]("Content-Type: \(contentType)\r\n".utf8))
        }
        body.append(contentsOf: [UInt8]("\r\n".utf8))
        body.append(part.data)
        body.append(contentsOf: [UInt8]("\r\n".utf8))
    }
    body.append(contentsOf: [UInt8]("--\(boundary)--\r\n".utf8))
    return (body, "multipart/form-data; boundary=\(boundary)")
}

// MARK: - PNG helper

/// Splits PNG data into (type, data) chunks for assertions.
func pngChunks(_ data: Data) -> [(type: String, data: Data)] {
    let bytes = [UInt8](data)
    var result: [(String, Data)] = []
    var offset = 8
    while offset + 12 <= bytes.count {
        let length = Int(bytes[offset]) << 24 | Int(bytes[offset + 1]) << 16 | Int(bytes[offset + 2]) << 8 | Int(bytes[offset + 3])
        let type = String(decoding: bytes[(offset + 4)..<(offset + 8)], as: UTF8.self)
        result.append((type, Data(bytes[(offset + 8)..<(offset + 8 + length)])))
        offset += 12 + length
    }
    return result
}

// MARK: - Distribution fixtures

/// Inserts one release with one artifact (and its file) directly,
/// bypassing the upload flow. Shared by the distribution tests so
/// each test only sets up what its own case needs.
func insertTestRelease(
    env: AppTestEnv, appID: Int, version: String,
    kind: String = "ios-ipa", fileName: String = "app.ipa",
    contentType: String = "application/octet-stream",
    profileType: String? = "adhoc",
    profileExpiresAt: String? = nil,
    provisionedDevices: [String] = [],
    iconPath: String? = nil,
    status: String = "active",
    createdAt: String? = nil,
    isProtected: Bool = false,
    releaseNotes: String? = nil,
    storagePrefix: String = "fixture",
    fixtureContent: String? = nil
) async throws -> (release: ReleaseRecord, artifact: ArtifactRecord) {
    let storagePath = "\(appID)/\(storagePrefix)-\(version)-\(UUID().uuidString)/\(fileName)"
    let filePath = (env.config.buildsDir as NSString).appendingPathComponent(storagePath)
    try FileManager.default.createDirectory(
        at: URL(fileURLWithPath: filePath).deletingLastPathComponent(),
        withIntermediateDirectories: true
    )
    try Data((fixtureContent ?? "fixture-\(version)").utf8).write(to: URL(fileURLWithPath: filePath))
    if let iconPath {
        let iconFilePath = (env.config.buildsDir as NSString).appendingPathComponent(iconPath)
        try FileManager.default.createDirectory(
            at: URL(fileURLWithPath: iconFilePath).deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data("extracted-icon".utf8).write(to: URL(fileURLWithPath: iconFilePath))
    }
    let (release, artifacts) = try await ReleaseRepository(db: env.db).create(
        appID: appID, version: version, buildNumber: "1", releaseNotes: releaseNotes,
        uploadedByUserID: nil, uploadedByTokenID: nil,
        artifacts: [
            NewArtifact(
                kind: kind, abi: nil, fileName: fileName, storagePath: storagePath,
                size: 7, sha256: "00", contentType: contentType,
                profileType: profileType, profileExpiresAt: profileExpiresAt,
                signingCertExpiresAt: nil, provisionedDevices: provisionedDevices
            )
        ]
    )
    if iconPath != nil || status != "active" || createdAt != nil || isProtected {
        try await env.db.execute(
            """
            UPDATE releases
            SET icon_path = ?, status = ?, created_at = COALESCE(?, created_at),
                is_protected = ?
            WHERE id = ?
            """,
            [
                iconPath.map(SQLiteData.text) ?? .null,
                .text(status),
                createdAt.map(SQLiteData.text) ?? .null,
                .integer(isProtected ? 1 : 0),
                .integer(release.id),
            ]
        )
    }
    let updated = try await ReleaseRepository(db: env.db).findByID(release.id)!
    return (updated, artifacts[0])
}

/// One admin, one tester, one app and one release: the common
/// starting point of the distribution tests.
struct DistributionFixture {
    let env: AppTestEnv
    let tester: UserRecord
    let app: AppRecord
    let release: ReleaseRecord
    let artifact: ArtifactRecord
}

func makeDistributionFixture(
    platform: String = "ios", appName: String = "My App",
    bundleID: String = "com.example.testapp", version: String = "1.0",
    provisionedDevices: [String] = []
) async throws -> DistributionFixture {
    let env = try await makeAppTestEnv()
    _ = try await seedTestUser(env: env, email: "admin@example.com", role: "admin")
    let tester = try await seedTestUser(env: env, email: "tester@example.com")
    let app = try await AppRepository(db: env.db)
        .create(name: appName, platform: platform, bundleID: bundleID)
    let inserted = try await insertTestRelease(
        env: env, appID: app.id, version: version,
        provisionedDevices: provisionedDevices
    )
    return DistributionFixture(
        env: env, tester: tester, app: app,
        release: inserted.release, artifact: inserted.artifact
    )
}

/// IDs created inside a `@Sendable` test-client closure and read after
/// it returns.
final class TestIDBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _pageID = 0
    private var _newUserID = 0
    var pageID: Int {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _pageID
        }
        set {
            lock.lock()
            _pageID = newValue
            lock.unlock()
        }
    }
    var newUserID: Int {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _newUserID
        }
        set {
            lock.lock()
            _newUserID = newValue
            lock.unlock()
        }
    }
}

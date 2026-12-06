import Foundation
import HTTPTypes
import Hummingbird
import HummingbirdTesting
import Logging
import NIOCore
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

private enum Fixtures {
    static let mobileprovision = Data(base64Encoded: "MIIHfQYJKoZIhvcNAQcCoIIHbjCCB2oCAQExDTALBglghkgBZQMEAgEwggH0BgkqhkiG9w0BBwGgggHlBIIB4Tw/eG1sIHZlcnNpb249IjEuMCIgZW5jb2Rpbmc9IlVURi04Ij8+CjwhRE9DVFlQRSBwbGlzdCBQVUJMSUMgIi0vL0FwcGxlLy9EVEQgUExJU1QgMS4wLy9FTiIgImh0dHA6Ly93d3cuYXBwbGUuY29tL0RURHMvUHJvcGVydHlMaXN0LTEuMC5kdGQiPgo8cGxpc3QgdmVyc2lvbj0iMS4wIj4KPGRpY3Q+Cgk8a2V5PkV4cGlyYXRpb25EYXRlPC9rZXk+Cgk8ZGF0ZT4yMDI3LTA1LTAxVDEyOjAwOjAwWjwvZGF0ZT4KCTxrZXk+TmFtZTwva2V5PgoJPHN0cmluZz5UZXN0IFByb2ZpbGU8L3N0cmluZz4KCTxrZXk+UHJvdmlzaW9uZWREZXZpY2VzPC9rZXk+Cgk8YXJyYXk+CgkJPHN0cmluZz4wMDAwODExMC0wMDBBMUIyQzNENEU1MDFFPC9zdHJpbmc+CgkJPHN0cmluZz4wMDAwODAzMC0wMDEyMzQ1Njc4OTBBQkNEPC9zdHJpbmc+Cgk8L2FycmF5PgoJPGtleT5Qcm92aXNpb25zQWxsRGV2aWNlczwva2V5PgoJPGZhbHNlLz4KPC9kaWN0Pgo8L3BsaXN0PgqgggMXMIIDEzCCAfugAwIBAgIUSbPbN9cLl3bFIOhsoebhDYjrAoQwDQYJKoZIhvcNAQELBQAwGTEXMBUGA1UEAwwOVGVzdCBEZXZlbG9wZXIwHhcNMjYxMjA2MDA0ODE4WhcNMjgwMTEwMDA0ODE4WjAZMRcwFQYDVQQDDA5UZXN0IERldmVsb3BlcjCCASIwDQYJKoZIhvcNAQEBBQADggEPADCCAQoCggEBALLEZQqnDGsqbTqXQgrLPjiifVkaQr7AEFhu8C/L3NVeoW+vbYKXttbVo8KIAVYTpgT9FRYUV3BWWHakdHdteJd9gC3cx6+3fI7bgog57qD6I2ZRd92/+/ql8jJTvhs/jrUC5pBXG1q7fVCtjvRjIhOoaXaCmn4Xvnil4bP0nbLoitUtG2lGnlrD0Ihsjn+yrEgVpYK4J1W1l5KRlEYWVSo/08p9o5M0r4jM7U7E0CnB51Rb/LT+Lg8NV0KKTmmM7K0+4O023aBRoxMcUKvoqKcNDkAtac/DZ0KaBMEYLJbPbombytqUHZxeG69JbGEb9KpqLL1+WCLuG2898Ck6n9UCAwEAAaNTMFEwHQYDVR0OBBYEFL1ZX3/ylN07upO4C4A7i+60T2kHMB8GA1UdIwQYMBaAFL1ZX3/ylN07upO4C4A7i+60T2kHMA8GA1UdEwEB/wQFMAMBAf8wDQYJKoZIhvcNAQELBQADggEBAImNUjdKfuqkwwmacvvpw+B6P26F0rRUcrk1FTPWPGLGrTJebCxrimehDX4s6bInUatfUDkrn8lQbOhccnzOgIpOnkN6JYHvhBekuq5BVWc8/ENQxECbLp6OEey5AP7OSl2Z/2z3zTfTqAbQs/w+4UJxz6dKWW0fBZrzHgANa4q1VBIC6n2m2g3tm3jiB8935r8z1y1WgdSe6uzzr9ieATuFdcl1QSliFpbZjUApW2+5MdhmrkxTmfkkosJwKToEkwnCOIW9YUR38p+R5+SyOCS731wxOOGU+GUQicVhnMp1I5PeZMRsbX4IIaIa4JsQI5yJW2jfwkotk7H83pHu6rMxggJBMIICPQIBATAxMBkxFzAVBgNVBAMMDlRlc3QgRGV2ZWxvcGVyAhRJs9s31wuXdsUg6Gyh5uENiOsChDALBglghkgBZQMEAgGggeQwGAYJKoZIhvcNAQkDMQsGCSqGSIb3DQEHATAcBgkqhkiG9w0BCQUxDxcNMjYxMjA2MDA1MjUwWjAvBgkqhkiG9w0BCQQxIgQgXEp2E0SkXjAs4IXv1bwuyFvitigFZViSCSnRFr6bgUUweQYJKoZIhvcNAQkPMWwwajALBglghkgBZQMEASowCwYJYIZIAWUDBAEWMAsGCWCGSAFlAwQBAjAKBggqhkiG9w0DBzAOBggqhkiG9w0DAgICAIAwDQYIKoZIhvcNAwICAUAwBwYFKw4DAgcwDQYIKoZIhvcNAwICASgwDQYJKoZIhvcNAQEBBQAEggEAHOQSJBDwcsDZk2wqipgtfZKxYm43t+QKLb+cHe9M4gRKypbL88LoQ5uuTVCJ2u92ikF/17tBKVM7kRSL0Tk4AxMpcTlg1T/REca3G/TVWVUISiDfP7XFF73pXuZXH1xki+tqvas2tK7rFMXte6pz0mMDwanOJIN/WLGirYavFtKW5gw6+XqMpvq0X3jIun1kZh0it8bUupZ9Hg1v/O2Es82o+AMKJp5r6H5tXCgmr3yzJvBrpO21heMr5wjwybPci0zpRqUzkSsG+SMO1BG3ZpQsvWSx+H/HjdEcZNTQHmUht2BeRjGU5oKvn62oF50hXKOlaQywX9UxzdKZrDgQVA==")!
    static let developerCertificate = Data(base64Encoded: "MIIBnjCCAUWgAwIBAgIUXu4wtPbqYpD1F0TQ3OOgxMFOQ08wCgYIKoZIzj0EAwIwJTEjMCEGA1UEAwwaVGVzdCBEZXZlbG9wZXIgQ2VydGlmaWNhdGUwHhcNMjYxMjA2MDY1NzMzWhcNMzEwMTE0MDY1NzMzWjAlMSMwIQYDVQQDDBpUZXN0IERldmVsb3BlciBDZXJ0aWZpY2F0ZTBZMBMGByqGSM49AgEGCCqGSM49AwEHA0IABI78NoqpHNQd5qArtOXGJa2pTPupORWzRfz5Zr4nli0Ffl7M9RuYw2g6Iz5IMzhB6bZDZywRHCVn/1Cv4fxG/gmjUzBRMB0GA1UdDgQWBBQITCuGh4yb3Mu1VIFRJ/gDfHysNDAfBgNVHSMEGDAWgBQITCuGh4yb3Mu1VIFRJ/gDfHysNDAPBgNVHRMBAf8EBTADAQH/MAoGCCqGSM49BAMCA0cAMEQCIHL6ZHPxzQ/bbftDiIMYruX2h720cyiC0xQlCYdfYMo1AiBXsg96GRvyMZ7SE2JuDRgJ/xE9AZey+cddoHzsS7DdTQ==")!
    static let apk = Data(base64Encoded: "UEsDBBQAAAAIAJkLhl1yPz8IIwEAAEgCAAATAAAAQW5kcm9pZE1hbmlmZXN0LnhtbHWQPU/DMBCGz/kgqbJ0QFUk+gsikYiPATGWpQNCTIwIk7jUqpNYiUFIDOVHMPJf6Rvq0rQqZz3R3evLne9cCmnqEDEadx+KyBr8KW3tFFyBCbgHj0ABAz7AF/gGSTI3Rl9nWZvPRcnblFdFU8sizesy43qRNaLNrEZhWPJKzkRrKAg0zxf8RVAUvYmmlXV1Uxe96I6XXcS1VjLnBgr5vuLPQpHnyRzhaIQeqXjnpVZi0xf5yDtLz9MLimOtuJnVTTl5lap46LWhTxbSJe3aicPYGKzXwZhDa//P2JBi6/7ANrID/WlP7348xnF7OtaO7f/ihlZ37R3iYWI1Dwxs3sDWv92r79v6Tu95R9taaM+WnRbsaM7SPTBDV+uQ3s3A/pl5BVBLAwQUAAAACACZC4Zd/sRMsMwAAADoAgAADgAAAHJlc291cmNlcy5hcnNjY2LgYXjBxMDAyADCMgwxQBrIhQCgoAoDAggDsYCAY15KUX5mikJIanGJgmNBAYOSUlFqsX5uZkFuYoFuRUVFRkpBpn5mcnxOYmleckZqkV5BXjrQUAXGBqDB9UAzEhkKgHDkAgVGSBhHMCLCGhT2Fgy4w54TiNnYikuKMoGBycGRUpRYnpiUkwrW54BHHzcQc3AkFhTE5yXmpjJwcyNFDEieiUmAQYQBFv9QI5h8GBKQxAKA2IIC/3IgaGZkO5mw2AkTo4adjFA7QTQAUEsDBBQAAAAIAJkLhl1bxBc9YAAAAGcAAAAiAAAAcmVzL21pcG1hcC14eHhoZHBpL2ljX2xhdW5jaGVyLnBuZ+sM8HPn5ZLiYmBgYHFOd/IE0gyzg34GAyleTw+XIJA4EDNxsAHJ+hW1yUBKztPFMSQ5IeHH//kLGxcebGxk7Gh4cGTLlP8KDCn/zK+H2zMysDwyfgwyytPVz2WdU0ITAFBLAQIUAxQAAAAIAJkLhl1yPz8IIwEAAEgCAAATAAAAAAAAAAAAAACAAQAAAABBbmRyb2lkTWFuaWZlc3QueG1sUEsBAhQDFAAAAAgAmQuGXf7ETLDMAAAA6AIAAA4AAAAAAAAAAAAAAIABVAEAAHJlc291cmNlcy5hcnNjUEsBAhQDFAAAAAgAmQuGXVvEFz1gAAAAZwAAACIAAAAAAAAAAAAAAIABTAIAAHJlcy9taXBtYXAteHh4aGRwaS9pY19sYXVuY2hlci5wbmdQSwUGAAAAAAMAAwDNAAAA7AIAAAAA")!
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
private enum TestZip {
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
private func withTemporaryFile<T>(_ data: Data, _ body: (URL) throws -> T) throws -> T {
    let url = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("ota-box-archive-test-\(UUID().uuidString)")
    try data.write(to: url)
    defer { try? FileManager.default.removeItem(at: url) }
    return try body(url)
}

private func withTemporaryFile<T>(_ data: Data, _ body: (URL) async throws -> T) async throws -> T {
    let url = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("ota-box-archive-test-\(UUID().uuidString)")
    try data.write(to: url)
    defer { try? FileManager.default.removeItem(at: url) }
    return try await body(url)
}

// MARK: - Test environment

private struct Step4Env {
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

private final class Step4EnvStore: @unchecked Sendable {
    private var envs: [Step4Env] = []
    private let lock = NSLock()
    func retain(_ env: Step4Env) {
        lock.lock()
        envs.append(env)
        lock.unlock()
    }
}

private let step4EnvStore = Step4EnvStore()

private func makeStep4Env(
    uploadMaxFileBytes: Int = 2_000_000_000,
    uploadMaxTotalBytes: Int = 4_000_000_000,
    aapt2Path: String? = nil
) async throws -> Step4Env {
    let logger = Logger(label: "test-step4")
    let db = try await Database.openInMemory(logger: logger)
    try await db.migrate(logger: logger)
    let keys = try KeyStore(masterKeyBase64: Data(repeating: 9, count: 32).base64EncodedString(), generation: 1)
    let dataDir = (NSTemporaryDirectory() as NSString)
        .appendingPathComponent("ota-box-step4-tests-\(UUID().uuidString)")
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
    let env = Step4Env(
        config: config, db: db, keys: keys, audit: audit, outbox: outbox,
        auth: auth, context: context, logger: logger, dataDir: dataDir
    )
    step4EnvStore.retain(env)
    return env
}

private func makeStep4App(_ env: Step4Env) -> some ApplicationProtocol {
    buildApplication(config: env.config, context: env.context, services: [], logger: env.logger)
}

private let step4TOTPSecret = Data("12345678901234567890".utf8)
private let step4Password = "correct-horse-battery"

@discardableResult
private func seedStep4User(
    env: Step4Env, email: String, role: String = "tester"
) async throws -> UserRecord {
    let users = UserRepository(db: env.db)
    let created = try await users.create(name: "Test User", email: email, role: role)
    try await users.setPasswordHash(userID: created.id, hash: try Passwords.hash(step4Password))
    try await users.setTOTPSecret(
        userID: created.id,
        encrypted: try env.keys.encrypt(step4TOTPSecret, for: .totpEncryption),
        lastUsedStep: nil
    )
    try await users.updateProfile(userID: created.id, name: nil, email: nil, role: nil, status: "active")
    return try await users.findByID(created.id)!
}

// MARK: - HTTP helpers

private struct Step4HTTPResult {
    let status: HTTPResponse.Status
    let data: Data
    let cookies: [String: String]

    var json: [String: Any] {
        (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
    }
    var jsonArray: [[String: Any]] {
        (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] ?? []
    }
    var csrfToken: String? { json["csrf_token"] as? String }
}

private func step4Call<C: TestClientProtocol>(
    _ client: C,
    _ method: HTTPRequest.Method,
    _ uri: String,
    json: [String: Any]? = nil,
    rawBody: Data? = nil,
    contentType: String? = nil,
    cookie: String? = nil,
    csrf: String? = nil,
    authorization: String? = nil
) async throws -> Step4HTTPResult {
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
        return Step4HTTPResult(status: response.status, data: data, cookies: cookies)
    }
}

private func step4CookieHeader(_ cookies: [String: String], names: [String]) -> String {
    names.compactMap { name in cookies[name].map { "\(name)=\($0)" } }.joined(separator: "; ")
}

private func step4Login<C: TestClientProtocol>(
    _ client: C, email: String
) async throws -> (cookie: String, csrf: String) {
    let first = try await step4Call(client, .post, "/auth/login", json: ["email": email, "password": step4Password])
    XCTAssertEqual(first.status, .ok, "login first factor failed: \(first.json)")
    let preAuth = step4CookieHeader(first.cookies, names: [SessionRepository.preAuthCookieName])
    let code = TOTP.code(secret: step4TOTPSecret, step: TOTP.step(for: Date()) + 1)
    let second = try await step4Call(client, .post, "/auth/totp", json: ["code": code], cookie: preAuth)
    XCTAssertEqual(second.status, .ok, "login second factor failed: \(second.json)")
    let session = step4CookieHeader(second.cookies, names: [SessionRepository.sessionCookieName])
    XCTAssertFalse(session.isEmpty)
    return (session, second.csrfToken ?? "")
}

private func multipartBody(parts: [(name: String, filename: String?, contentType: String?, data: Data)]) -> (Data, String) {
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

// MARK: - Metadata unit tests

/// Splits PNG data into (type, data) chunks for assertions.
private func pngChunks(_ data: Data) -> [(type: String, data: Data)] {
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

final class Step4MetadataTests: XCTestCase {
    func testUniqueStorageName() {
        XCTAssertEqual(UploadService.uniqueStorageName(for: "app.apk", avoiding: []), "app.apk")
        XCTAssertEqual(UploadService.uniqueStorageName(for: "app.apk", avoiding: ["app.apk"]), "app-2.apk")
        // A suffixed name that is itself taken by another part is skipped.
        XCTAssertEqual(
            UploadService.uniqueStorageName(for: "app.apk", avoiding: ["app.apk", "app-2.apk"]),
            "app-3.apk"
        )
        XCTAssertEqual(UploadService.uniqueStorageName(for: "build", avoiding: ["build"]), "build-2")
    }

    func testMobileProvisionParsing() throws {
        let profile = try MobileProvisionParser.parse(Fixtures.mobileprovision)
        XCTAssertEqual(profile.type, "adhoc")
        XCTAssertEqual(Timestamp.format(profile.expiresAt), "2027-05-01T12:00:00Z")
        XCTAssertEqual(profile.provisionedDevices.count, 2)
        XCTAssertTrue(profile.provisionedDevices.contains("00008110-000A1B2C3D4E501E"))
        // The fixture plist has no DeveloperCertificates. The CMS signer
        // certificate must not be substituted for the developer's, so the
        // signing-certificate expiry stays nil.
        XCTAssertNil(profile.signingCertExpiresAt)
    }

    func testCgBIPNGConversion() throws {
        let converted = try XCTUnwrap(PNGConverter.convertCgBIToStandard(Fixtures.cgbiPNG))
        let chunks = pngChunks(converted)
        XCTAssertFalse(chunks.contains { $0.type == "CgBI" })
        let ihdr = try XCTUnwrap(chunks.first { $0.type == "IHDR" })
        XCTAssertEqual([UInt8](ihdr.data)[0..<4], [0, 0, 0, 4]) // width 4
        XCTAssertEqual([UInt8](ihdr.data)[4..<8], [0, 0, 0, 2]) // height 2
        // The IDAT is a zlib stream of stored blocks: strip the 2-byte
        // header and the 4-byte Adler-32 trailer to get the raw deflate
        // stream, then inflate and check un-premultiplied RGBA pixels.
        let idat = Data(chunks.filter { $0.type == "IDAT" }.flatMap { [UInt8]($0.data) })
        let raw = [UInt8](try Inflate.inflate(Data(idat.dropFirst(2).dropLast(4)), maxOutput: 1024))
        let stride = 1 + 4 * 4
        XCTAssertEqual(raw.count, stride * 2)
        func pixel(_ x: Int, _ y: Int) -> [UInt8] {
            let base = y * stride + 1 + x * 4
            return [raw[base], raw[base + 1], raw[base + 2], raw[base + 3]]
        }
        XCTAssertEqual(pixel(0, 0), [255, 0, 0, 255])
        XCTAssertEqual(pixel(1, 0), [0, 255, 0, 128])
        XCTAssertEqual(pixel(2, 0), [0, 0, 255, 64])
        XCTAssertEqual(pixel(3, 0), [0, 0, 0, 0])
        XCTAssertEqual(pixel(0, 1), [100, 150, 200, 255])
        XCTAssertEqual(pixel(3, 1), [50, 60, 70, 200])
    }

    func testAPKFallbackParser() async throws {
        let metadata = try await withTemporaryFile(Fixtures.apk) { url in
            try await APKMetadataExtractor.extract(
                from: ZipArchive(fileURL: url), apkFileURL: url, aapt2Path: nil
            )
        }
        XCTAssertEqual(metadata.packageName, "com.example.androidapp")
        XCTAssertEqual(metadata.versionCode, 42)
        XCTAssertEqual(metadata.versionName, "1.2.3")
        XCTAssertNotNil(metadata.iconPNG)
    }

    func testAPKViaAapt2() async throws {
        let aapt2 = ProcessInfo.processInfo.environment["AAPT2_TEST_PATH"] ?? "/tmp/aapt2"
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: aapt2), "aapt2 not available")
        let metadata = try await withTemporaryFile(Fixtures.apk) { url in
            try await APKMetadataExtractor.extract(
                from: ZipArchive(fileURL: url), apkFileURL: url, aapt2Path: aapt2
            )
        }
        XCTAssertEqual(metadata.packageName, "com.example.androidapp")
        XCTAssertEqual(metadata.versionCode, 42)
        XCTAssertEqual(metadata.versionName, "1.2.3")
    }

    func testAapt2StderrIsDiscarded() async throws {
        // A fake aapt2 that emits far more than a pipe buffer of stderr
        // before its badging output. If stderr were connected to an
        // undrained pipe, the process would block and hit the timeout.
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("ota-box-aapt2-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = directory.appendingPathComponent("aapt2")
        try Data(
            """
            #!/bin/sh
            head -c 200000 /dev/zero | tr '\\0' x >&2
            printf "package: name='com.example.androidapp' versionCode='42' versionName='1.2.3'\\n"
            """.utf8
        ).write(to: script)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: script.path
        )

        let badging = try await AAPT2.dumpBadging(
            fileURL: directory.appendingPathComponent("app.apk"),
            aapt2Path: script.path,
            timeout: 5
        )
        XCTAssertEqual(badging.packageName, "com.example.androidapp")
        XCTAssertEqual(badging.versionCode, 42)
        XCTAssertEqual(badging.versionName, "1.2.3")
    }

    func testIPAExtraction() throws {
        let metadata = try withTemporaryFile(Fixtures.ipa()) { try IPAMetadataExtractor.extract(from: ZipArchive(fileURL: $0)) }
        XCTAssertEqual(metadata.bundleID, "com.example.testapp")
        XCTAssertEqual(metadata.version, "2.0")
        XCTAssertEqual(metadata.buildNumber, "77")
        XCTAssertEqual(metadata.profile.type, "adhoc")
        XCTAssertEqual(Timestamp.format(metadata.profile.expiresAt), "2027-05-01T12:00:00Z")
        XCTAssertEqual(metadata.profile.provisionedDevices.count, 2)
        let icon = try XCTUnwrap(metadata.iconPNG)
        XCTAssertFalse(pngChunks(icon).contains { $0.type == "CgBI" })
    }

    func testIPAWithoutProfileIsRejected() throws {
        let info: [String: Any] = [
            "CFBundleIdentifier": "com.example.testapp",
            "CFBundleShortVersionString": "2.0",
            "CFBundleVersion": "77",
        ]
        let plist = try PropertyListSerialization.data(fromPropertyList: info, format: .binary, options: 0)
        let ipa = TestZip.build([("Payload/TestApp.app/Info.plist", plist)])
        XCTAssertThrowsError(try withTemporaryFile(ipa) { try IPAMetadataExtractor.extract(from: ZipArchive(fileURL: $0)) }) { error in
            guard case IPAMetadataExtractor.ExtractError.profileNotFound = error else {
                return XCTFail("expected profileNotFound, got \(error)")
            }
        }
    }
}

// MARK: - HTTP tests

final class Step4HTTPTests: XCTestCase {
    func testAppManagementRequiresAdmin() async throws {
        let env = try await makeStep4Env()
        let app = makeStep4App(env)
        _ = try await seedStep4User(env: env, email: "admin@example.com", role: "admin")
        _ = try await seedStep4User(env: env, email: "tester@example.com", role: "tester")
        try await app.test(.router) { client in
            // Unauthenticated.
            let anon = try await step4Call(client, .get, "/api/apps")
            XCTAssertEqual(anon.status, .unauthorized)

            // A tester session is not enough.
            let tester = try await step4Login(client, email: "tester@example.com")
            let forbidden = try await step4Call(
                client, .post, "/api/apps",
                json: ["name": "App", "platform": "ios"], cookie: tester.cookie, csrf: tester.csrf
            )
            XCTAssertEqual(forbidden.status, .forbidden)

            // Admin can create, list and update.
            let admin = try await step4Login(client, email: "admin@example.com")
            let created = try await step4Call(
                client, .post, "/api/apps",
                json: ["name": "My App", "platform": "ios", "bundle_id": "com.example.testapp"],
                cookie: admin.cookie, csrf: admin.csrf
            )
            XCTAssertEqual(created.status, .created, "create failed: \(created.json)")
            XCTAssertEqual(created.json["name"] as? String, "My App")
            let appID = created.json["id"] as? Int
            XCTAssertNotNil(appID)

            let list = try await step4Call(client, .get, "/api/apps", cookie: admin.cookie)
            XCTAssertEqual(list.jsonArray.count, 1)

            let updated = try await step4Call(
                client, .patch, "/api/apps/\(appID!)",
                json: ["name": "Renamed"], cookie: admin.cookie, csrf: admin.csrf
            )
            XCTAssertEqual(updated.json["name"] as? String, "Renamed")
        }
    }

    func testUploadIPAHappyPath() async throws {
        let env = try await makeStep4Env()
        let app = makeStep4App(env)
        let admin = try await seedStep4User(env: env, email: "admin@example.com", role: "admin")
        let appRecord = try await AppRepository(db: env.db)
            .create(name: "Test App", platform: "ios", bundleID: "com.example.testapp")
        let token = try await APITokenRepository(db: env.db).create(
            name: "CI", kind: "upload", appID: appRecord.id, createdByUserID: admin.id,
            expiresAt: Date().addingTimeInterval(3600)
        )
        let ipa = try Fixtures.ipa()
        try await app.test(.router) { client in
            let (body, contentType) = multipartBody(parts: [
                (name: "file", filename: "app.ipa", contentType: "application/octet-stream", data: ipa),
                (name: "release_notes", filename: nil, contentType: nil, data: Data("first build".utf8)),
            ])
            let result = try await step4Call(
                client, .post, "/api/apps/\(appRecord.id)/releases",
                rawBody: body, contentType: contentType, authorization: "Bearer \(token.value)"
            )
            XCTAssertEqual(result.status, .created, "upload failed: \(result.json)")
            XCTAssertEqual(result.json["version"] as? String, "2.0")
            XCTAssertEqual(result.json["build_number"] as? String, "77")
            let artifacts = result.json["artifacts"] as? [[String: Any]]
            XCTAssertEqual(artifacts?.count, 1)
            XCTAssertEqual(artifacts?.first?["kind"] as? String, "ios-ipa")
            XCTAssertEqual(artifacts?.first?["profile_type"] as? String, "adhoc")
            XCTAssertEqual(artifacts?.first?["profile_expires_at"] as? String, "2027-05-01T12:00:00Z")
            XCTAssertNil(artifacts?.first?["signing_cert_expires_at"] as? String)
        }
        // The file landed under the data dir and the app icon was set.
        let releases = try await ReleaseRepository(db: env.db).list(appID: appRecord.id)
        XCTAssertEqual(releases.count, 1)
        let artifacts = try await ReleaseRepository(db: env.db).artifacts(releaseID: releases[0].id)
        let storedPath = (env.config.buildsDir as NSString)
            .appendingPathComponent(artifacts[0].storagePath)
        XCTAssertTrue(FileManager.default.fileExists(atPath: storedPath))
        let stored = try Data(contentsOf: URL(fileURLWithPath: storedPath))
        XCTAssertEqual(stored, ipa)
        let updatedApp = try await AppRepository(db: env.db).findByID(appRecord.id)
        XCTAssertEqual(updatedApp?.iconPath, "\(appRecord.id)/icon.png")
        // Provisioned devices were registered with the release.
        let deviceRows = try await env.db.query(
            "SELECT udid FROM release_provisioned_devices WHERE release_artifact_id = ? ORDER BY udid",
            [.integer(artifacts[0].id)]
        )
        XCTAssertEqual(deviceRows.count, 2)
        // Audit trail.
        let auditRows = try await env.db.query(
            "SELECT ip_address FROM audit_logs WHERE action = 'release.uploaded'"
        )
        XCTAssertEqual(auditRows.count, 1)
        // In-process test requests have no peer address, so the client IP
        // resolution records "unknown" rather than leaving the column null.
        XCTAssertEqual(auditRows.first?.column("ip_address")?.string, "unknown")
    }

    func testUploadRejectsOversizeAndOutOfScope() async throws {
        let env = try await makeStep4Env(uploadMaxFileBytes: 1024, uploadMaxTotalBytes: 2048)
        let app = makeStep4App(env)
        let admin = try await seedStep4User(env: env, email: "admin@example.com", role: "admin")
        let apps = AppRepository(db: env.db)
        let appA = try await apps.create(name: "A", platform: "ios", bundleID: "com.example.testapp")
        let appB = try await apps.create(name: "B", platform: "ios", bundleID: "com.example.other")
        let tokens = APITokenRepository(db: env.db)
        let tokenA = try await tokens.create(
            name: "CI A", kind: "upload", appID: appA.id, createdByUserID: admin.id,
            expiresAt: Date().addingTimeInterval(3600)
        )
        let versionToken = try await tokens.create(
            name: "VC", kind: "version_check", appID: appA.id, createdByUserID: admin.id,
            expiresAt: nil
        )
        let ipa = try Fixtures.ipa()
        try await app.test(.router) { client in
            let (body, contentType) = multipartBody(parts: [
                (name: "file", filename: "app.ipa", contentType: "application/octet-stream", data: ipa),
            ])
            // No token at all.
            let noToken = try await step4Call(
                client, .post, "/api/apps/\(appA.id)/releases",
                rawBody: body, contentType: contentType
            )
            XCTAssertEqual(noToken.status, .unauthorized)
            // Token scoped to app A used against app B.
            let wrongApp = try await step4Call(
                client, .post, "/api/apps/\(appB.id)/releases",
                rawBody: body, contentType: contentType, authorization: "Bearer \(tokenA.value)"
            )
            XCTAssertEqual(wrongApp.status, .forbidden)
            // A version-check token cannot upload.
            let wrongKind = try await step4Call(
                client, .post, "/api/apps/\(appA.id)/releases",
                rawBody: body, contentType: contentType, authorization: "Bearer \(versionToken.value)"
            )
            XCTAssertEqual(wrongKind.status, .forbidden)
            // Correct scope but the file exceeds the per-file limit.
            let oversize = try await step4Call(
                client, .post, "/api/apps/\(appA.id)/releases",
                rawBody: body, contentType: contentType, authorization: "Bearer \(tokenA.value)"
            )
            XCTAssertEqual(oversize.status, .contentTooLarge, "expected 413, got \(oversize.status): \(oversize.json)")
        }
        let releases = try await ReleaseRepository(db: env.db).list(appID: appA.id)
        XCTAssertEqual(releases.count, 0)
    }

    func testUploadBundleIDMismatch() async throws {
        let env = try await makeStep4Env()
        let app = makeStep4App(env)
        let admin = try await seedStep4User(env: env, email: "admin@example.com", role: "admin")
        let appRecord = try await AppRepository(db: env.db)
            .create(name: "Test App", platform: "ios", bundleID: "com.example.different")
        let token = try await APITokenRepository(db: env.db).create(
            name: "CI", kind: "upload", appID: appRecord.id, createdByUserID: admin.id,
            expiresAt: Date().addingTimeInterval(3600)
        )
        try await app.test(.router) { client in
            let (body, contentType) = multipartBody(parts: [
                (name: "file", filename: "app.ipa", contentType: "application/octet-stream", data: try Fixtures.ipa()),
            ])
            let result = try await step4Call(
                client, .post, "/api/apps/\(appRecord.id)/releases",
                rawBody: body, contentType: contentType, authorization: "Bearer \(token.value)"
            )
            XCTAssertEqual(result.status, .badRequest, "expected 400, got \(result.status): \(result.json)")
        }
    }

    func testDeviceDuplicateHoldApproveReject() async throws {
        let env = try await makeStep4Env()
        let app = makeStep4App(env)
        _ = try await seedStep4User(env: env, email: "admin@example.com", role: "admin")
        let userA = try await seedStep4User(env: env, email: "a@example.com")
        let userB = try await seedStep4User(env: env, email: "b@example.com")
        let udid = "00008101-001234567890001E"
        try await app.test(.router) { client in
            let admin = try await step4Login(client, email: "admin@example.com")

            let first = try await step4Call(
                client, .post, "/api/devices",
                json: ["udid": udid, "user_id": userA.id, "product": "iPhone16,1"],
                cookie: admin.cookie, csrf: admin.csrf
            )
            XCTAssertEqual(first.status, .created, "register failed: \(first.json)")
            XCTAssertEqual(first.json["status"] as? String, "active")

            // Registering the same device for the same user again returns
            // the existing row with 200, not a new registration.
            let repeated = try await step4Call(
                client, .post, "/api/devices",
                json: ["udid": udid, "user_id": userA.id],
                cookie: admin.cookie, csrf: admin.csrf
            )
            XCTAssertEqual(repeated.status, .ok)
            XCTAssertEqual(repeated.json["id"] as? Int, first.json["id"] as? Int)

            // Same UDID for another user goes to pending, not overwritten.
            let second = try await step4Call(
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
            let repeatedPending = try await step4Call(
                client, .post, "/api/devices",
                json: ["udid": udid, "user_id": userB.id],
                cookie: admin.cookie, csrf: admin.csrf
            )
            XCTAssertEqual(repeatedPending.status, .ok)
            XCTAssertEqual(repeatedPending.json["id"] as? Int, pendingID)

            let pendingList = try await step4Call(
                client, .get, "/api/devices?status=pending", cookie: admin.cookie
            )
            XCTAssertEqual(pendingList.jsonArray.count, 1)

            // Reject path: a second pending registration is rejected.
            let third = try await step4Call(
                client, .post, "/api/devices",
                json: ["udid": "00008101-00ABCDEF12345678", "user_id": userA.id],
                cookie: admin.cookie, csrf: admin.csrf
            )
            XCTAssertEqual(third.json["status"] as? String, "active")
            let fourth = try await step4Call(
                client, .post, "/api/devices",
                json: ["udid": "00008101-00ABCDEF12345678", "user_id": userB.id],
                cookie: admin.cookie, csrf: admin.csrf
            )
            let rejectID = fourth.json["id"] as? Int
            let rejected = try await step4Call(
                client, .patch, "/api/devices/\(rejectID!)",
                json: ["action": "reject"], cookie: admin.cookie, csrf: admin.csrf
            )
            XCTAssertEqual(rejected.json["status"] as? String, "rejected")

            // Approve path: ownership moves to user B.
            let approved = try await step4Call(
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

    func testDeviceCSVQuotedFields() {
        // A doubled quote inside a quoted field is a literal quote, and
        // commas inside quotes do not split the field.
        let csv = "00008101-0000000000000001,,\"iPhone \"\"Pro\"\", Max\",26.0"
        let rows = DeviceCSV.parse(csv)
        XCTAssertEqual(rows.count, 1)
        XCTAssertNil(rows.first?.error)
        XCTAssertEqual(rows.first?.product, "iPhone \"Pro\", Max")
        XCTAssertEqual(rows.first?.osVersion, "26.0")
    }

    func testDeviceConcurrentRegistration() async throws {
        let env = try await makeStep4Env()
        let userA = try await seedStep4User(env: env, email: "a@example.com")
        let userB = try await seedStep4User(env: env, email: "b@example.com")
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
        let env = try await makeStep4Env()
        let app = makeStep4App(env)
        _ = try await seedStep4User(env: env, email: "admin@example.com", role: "admin")
        let user = try await seedStep4User(env: env, email: "a@example.com")
        try await app.test(.router) { client in
            let admin = try await step4Login(client, email: "admin@example.com")
            let csv = """
            udid,user_id,product,os_version
            00008101-0000000000000001,\(user.id),"iPhone16,1",18.0
            00008101-0000000000000002,,,
            """
            let result = try await step4Call(
                client, .post, "/api/devices",
                rawBody: Data(csv.utf8), contentType: "text/csv",
                cookie: admin.cookie, csrf: admin.csrf
            )
            XCTAssertEqual(result.status, .ok, "csv import failed: \(result.json)")
            let lines = result.json["results"] as? [[String: Any]]
            XCTAssertEqual(lines?.count, 2)
            XCTAssertEqual(lines?.first?["outcome"] as? String, "registered")

            // Importing the same rows again creates nothing: both rows are
            // reported as existing, not as new registrations.
            let repeated = try await step4Call(
                client, .post, "/api/devices",
                rawBody: Data(csv.utf8), contentType: "text/csv",
                cookie: admin.cookie, csrf: admin.csrf
            )
            XCTAssertEqual(repeated.status, .ok, "csv re-import failed: \(repeated.json)")
            let repeatedLines = repeated.json["results"] as? [[String: Any]]
            XCTAssertEqual(repeatedLines?.count, 2)
            XCTAssertEqual(repeatedLines?.map { $0["outcome"] as? String }, ["existing", "existing"])
        }
        let devices = try await DeviceRepository(db: env.db).list(status: nil)
        XCTAssertEqual(devices.count, 2)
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
        XCTAssertEqual(details["existing"] as? Int, 2)
    }

    // MARK: - PR #17 review fixes

    func testMalformedZip64ExtraThrows() {
        // A central entry whose sizes stay saturated (0xFFFFFFFF) because
        // its ZIP64 extra field ends early must throw, not crash or read
        // out of bounds.
        var data = Data()
        func a32(_ v: UInt32) { data.append(contentsOf: [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 24) & 0xFF)]) }
        func a16(_ v: UInt16) { data.append(contentsOf: [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF)]) }
        let name = [UInt8]("a.bin".utf8)
        a32(0x0403_4B50); a16(20); a16(0); a16(0); a16(0); a16(0)
        a32(0); a32(4); a32(4); a16(UInt16(name.count)); a16(0)
        data.append(contentsOf: name)
        data.append(contentsOf: [1, 2, 3, 4])
        let centralOffset = data.count
        a32(0x0201_4B50); a16(20); a16(20); a16(0); a16(0); a16(0); a16(0)
        a32(0); a32(0xFFFF_FFFF); a32(0xFFFF_FFFF)
        a16(UInt16(name.count)); a16(6); a16(0); a16(0); a16(0); a32(0); a32(0)
        data.append(contentsOf: name)
        a16(0x0001); a16(4); a16(0x002A) // ZIP64 field promises 4 bytes, carries 2
        let centralSize = data.count - centralOffset
        a32(0x0605_4B50); a16(0); a16(0); a16(1); a16(1)
        a32(UInt32(centralSize)); a32(UInt32(centralOffset)); a16(0)
        XCTAssertThrowsError(try withTemporaryFile(data) { try ZipArchive(fileURL: $0) })
    }

    func testZip64HugeLocalHeaderOffsetThrowsOnRead() throws {
        // A ZIP64 entry whose local header offset is Int.max passes the
        // central-directory checks (the value fits an Int) but must not
        // overflow when read() adds the local header length to it: the
        // read must throw a ZipError, not stop the process.
        var data = Data()
        func a32(_ v: UInt32) { data.append(contentsOf: [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 24) & 0xFF)]) }
        func a16(_ v: UInt16) { data.append(contentsOf: [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF)]) }
        func a64(_ v: UInt64) { for i in 0..<8 { data.append(UInt8((v >> (8 * UInt64(i))) & 0xFF)) } }
        let name = [UInt8]("a.bin".utf8)
        let centralOffset = data.count
        a32(0x0201_4B50); a16(20); a16(20); a16(0); a16(0); a16(0); a16(0)
        a32(0); a32(4); a32(4) // crc, compressed, uncompressed (not saturated)
        a16(UInt16(name.count)); a16(12); a16(0); a16(0); a16(0); a32(0)
        a32(0xFFFF_FFFF) // local header offset: saturated, value in ZIP64 extra
        data.append(contentsOf: name)
        a16(0x0001); a16(8); a64(UInt64(Int.max))
        let centralSize = data.count - centralOffset
        a32(0x0605_4B50); a16(0); a16(0); a16(1); a16(1)
        a32(UInt32(centralSize)); a32(UInt32(centralOffset)); a16(0)
        let zip = try withTemporaryFile(data) { try ZipArchive(fileURL: $0) }
        let entry = try XCTUnwrap(zip.entries.first)
        XCTAssertEqual(entry.localHeaderOffset, Int.max)
        XCTAssertThrowsError(try zip.read(entry, maxSize: 1 << 20)) { error in
            guard case ZipArchive.ZipError.corrupt = error else {
                return XCTFail("unexpected error: \(error)")
            }
        }
    }

    func testDeflateEntryWithZeroCompressedSizeThrowsOnRead() throws {
        // A deflate entry claiming a compressed size of zero hands an
        // empty input to the inflater. That must throw, not stop the
        // process on a nil base address.
        var data = Data()
        func a32(_ v: UInt32) { data.append(contentsOf: [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 24) & 0xFF)]) }
        func a16(_ v: UInt16) { data.append(contentsOf: [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF)]) }
        let name = [UInt8]("a.bin".utf8)
        a32(0x0403_4B50); a16(20); a16(0); a16(8); a16(0); a16(0)
        a32(0); a32(0); a32(4); a16(UInt16(name.count)); a16(0)
        data.append(contentsOf: name)
        let centralOffset = data.count
        a32(0x0201_4B50); a16(20); a16(20); a16(0); a16(8); a16(0); a16(0)
        a32(0); a32(0); a32(4)
        a16(UInt16(name.count)); a16(0); a16(0); a16(0); a16(0); a32(0); a32(0)
        data.append(contentsOf: name)
        let centralSize = data.count - centralOffset
        a32(0x0605_4B50); a16(0); a16(0); a16(1); a16(1)
        a32(UInt32(centralSize)); a32(UInt32(centralOffset)); a16(0)
        let zip = try withTemporaryFile(data) { try ZipArchive(fileURL: $0) }
        let entry = try XCTUnwrap(zip.entries.first)
        XCTAssertEqual(entry.method, 8)
        XCTAssertEqual(entry.compressedSize, 0)
        XCTAssertThrowsError(try zip.read(entry, maxSize: 1 << 20)) { error in
            guard case Inflate.InflateError.invalidData = error else {
                return XCTFail("unexpected error: \(error)")
            }
        }
    }

    func testOversizedPNGDimensionsRejected() {
        func chunk(_ type: String, _ payload: [UInt8]) -> Data {
            var out = Data()
            let body = [UInt8](type.utf8) + payload
            let len = UInt32(payload.count)
            out.append(contentsOf: [UInt8((len >> 24) & 0xFF), UInt8((len >> 16) & 0xFF), UInt8((len >> 8) & 0xFF), UInt8(len & 0xFF)])
            out.append(contentsOf: body)
            let crc = TestZip.crc32(body)
            out.append(contentsOf: [UInt8((crc >> 24) & 0xFF), UInt8((crc >> 16) & 0xFF), UInt8((crc >> 8) & 0xFF), UInt8(crc & 0xFF)])
            return out
        }
        var png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        png.append(chunk("CgBI", []))
        var ihdr: [UInt8] = []
        for v: UInt32 in [5000, 5000] {
            ihdr.append(contentsOf: [UInt8((v >> 24) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)])
        }
        ihdr.append(contentsOf: [8, 6, 0, 0, 0])
        png.append(chunk("IHDR", ihdr))
        png.append(chunk("IDAT", [0x78, 0x9C, 0x63, 0x60, 0x00, 0x00, 0x00, 0x04, 0x00, 0x01]))
        png.append(chunk("IEND", []))
        XCTAssertNil(PNGConverter.convertCgBIToStandard(png))
    }

    func testStringPoolCountBombIsClamped() throws {
        let zip = try withTemporaryFile(Fixtures.apk) { try ZipArchive(fileURL: $0) }
        let manifestEntry = try XCTUnwrap(zip.entries.first { $0.name == "AndroidManifest.xml" })
        var manifest = [UInt8](try zip.read(manifestEntry, maxSize: 1 << 20))
        // The chunk right after the XML header is the string pool; make
        // its stringCount claim ~2 billion strings in a tiny file. The
        // parser must clamp the count to what the offset table could
        // actually hold instead of reserving gigabytes.
        let poolStart = 8
        XCTAssertEqual(Int(manifest[poolStart]) | Int(manifest[poolStart + 1]) << 8, 0x0001)
        manifest[poolStart + 8] = 0xFF
        manifest[poolStart + 9] = 0xFF
        manifest[poolStart + 10] = 0xFF
        manifest[poolStart + 11] = 0x7F
        let strings = StringPool.parse(manifest, chunkOffset: poolStart)
        XCTAssertLessThanOrEqual(strings.count, (manifest.count - (poolStart + 28)) / 4)
        // The full manifest parse also survives the doctored header.
        _ = try BinaryManifestParser.parse(Data(manifest), resources: nil)
    }

    func testTruncatedResourcesResolveToNil() {
        XCTAssertNil(BinaryResources.resolveString(id: 0x7F01_0000, in: Data([0x02, 0x00, 0x0C, 0x00])))
    }

    func testTruncatedTypeChunkHeaderResolvesToNil() {
        // A resources.arsc whose type chunk is cut off after 12 bytes:
        // the caller can see the chunk starts inside the package, but
        // the entry count and entries start sit at +12/+16, past the
        // end of the data. Resolution must return nil, not read out of
        // bounds.
        var bytes = [UInt8](repeating: 0, count: 312)
        func w16(_ off: Int, _ v: Int) {
            bytes[off] = UInt8(v & 0xFF)
            bytes[off + 1] = UInt8((v >> 8) & 0xFF)
        }
        func w32(_ off: Int, _ v: Int) {
            for i in 0..<4 { bytes[off + i] = UInt8((v >> (8 * i)) & 0xFF) }
        }
        // Resource table header (12 bytes), one package.
        w16(0, 0x0002); w16(2, 12); w32(4, bytes.count); w32(8, 1)
        // Package chunk at 12: header is 288 bytes, id 0x7F; the type-ID
        // offset at +284 stays 0.
        w16(12, 0x0200); w16(14, 288); w32(16, 300); w32(20, 0x7F)
        // Type chunk at 300, truncated after 12 bytes (the data ends at
        // 312). Its size claims exactly the remaining bytes so the scan
        // reaches the entry reader.
        w16(300, 0x0201); w16(302, 20); w32(304, 12)
        bytes[308] = 1 // type ID 0x01 (with the zero type-ID offset)
        XCTAssertNil(BinaryResources.resolveString(id: 0x7F01_0000, in: Data(bytes)))
    }

    func testProfileTypesAndPlainPlistFallback() throws {
        func profilePlist(
            devices: [String]?,
            getTaskAllow: Bool?,
            developerCertificates: [Data]? = nil
        ) -> Data {
            var dict: [String: Any] = [
                "Name": "Test",
                "ExpirationDate": Date(timeIntervalSince1970: 1_893_456_000), // 2030-01-01
                "ProvisionsAllDevices": false,
            ]
            if let devices { dict["ProvisionedDevices"] = devices }
            if let getTaskAllow { dict["Entitlements"] = ["get-task-allow": getTaskAllow] }
            if let developerCertificates { dict["DeveloperCertificates"] = developerCertificates }
            return try! PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0)
        }
        let udid = "00008110-000A1B2C3D4E501E"
        // A plain plist (no CMS wrapper) parses via the fallback path.
        let adhoc = try MobileProvisionParser.parse(profilePlist(devices: [udid], getTaskAllow: nil))
        XCTAssertEqual(adhoc.type, "adhoc")
        // The signing-certificate expiry comes from the first
        // DeveloperCertificates entry in the plist. This certificate's
        // expiry differs from the CMS signer certificate in the fixture
        // above, so the expected date also shows that the CMS certificate
        // set is not being used as a fallback.
        let withDeveloperCertificate = try MobileProvisionParser.parse(profilePlist(
            devices: [udid],
            getTaskAllow: nil,
            developerCertificates: [Fixtures.developerCertificate]
        ))
        XCTAssertEqual(
            Timestamp.format(try XCTUnwrap(withDeveloperCertificate.signingCertExpiresAt)),
            "2031-01-14T06:57:33Z"
        )
        // BER-style bytes around the plist defeat DER parsing; the
        // plaintext span extraction must still find the plist.
        var berish = Data([0x30, 0x82, 0xFF, 0xFF, 0x30, 0x0A, 0x06, 0x08])
        berish.append(profilePlist(devices: [udid], getTaskAllow: nil))
        berish.append(Data([0x00, 0x00]))
        XCTAssertEqual(try MobileProvisionParser.parse(berish).type, "adhoc")
        // App Store and Development profiles cannot be distributed.
        XCTAssertThrowsError(try MobileProvisionParser.parse(profilePlist(devices: nil, getTaskAllow: nil))) { error in
            guard case MobileProvisionParser.ParseError.unsupportedType("appstore") = error else {
                return XCTFail("unexpected error: \(error)")
            }
        }
        XCTAssertThrowsError(try MobileProvisionParser.parse(profilePlist(devices: [udid], getTaskAllow: true))) { error in
            guard case MobileProvisionParser.ParseError.unsupportedType("development") = error else {
                return XCTFail("unexpected error: \(error)")
            }
        }
    }

    func testAndroidAndDesktopUploadFlows() async throws {
        let env = try await makeStep4Env()
        let app = makeStep4App(env)
        let admin = try await seedStep4User(env: env, email: "admin@example.com", role: "admin")
        let apps = AppRepository(db: env.db)
        let androidApp = try await apps.create(name: "Android", platform: "android", bundleID: "com.example.androidapp")
        let desktopApp = try await apps.create(name: "Desktop", platform: "desktop", bundleID: nil)
        let tokens = APITokenRepository(db: env.db)
        let androidToken = try await tokens.create(
            name: "CI", kind: "upload", appID: androidApp.id, createdByUserID: admin.id,
            expiresAt: Date().addingTimeInterval(3600)
        )
        let desktopToken = try await tokens.create(
            name: "CI", kind: "upload", appID: desktopApp.id, createdByUserID: admin.id,
            expiresAt: Date().addingTimeInterval(3600)
        )
        try await app.test(.router) { client in
            let (apkBody, apkCT) = multipartBody(parts: [
                (name: "file", filename: "app.apk", contentType: "application/vnd.android.package-archive", data: Fixtures.apk),
            ])
            let apkResult = try await step4Call(
                client, .post, "/api/apps/\(androidApp.id)/releases",
                rawBody: apkBody, contentType: apkCT, authorization: "Bearer \(androidToken.value)"
            )
            XCTAssertEqual(apkResult.status, .created, "android upload failed: \(apkResult.json)")
            XCTAssertEqual(apkResult.json["version"] as? String, "1.2.3")
            XCTAssertEqual(apkResult.json["build_number"] as? String, "42")
            let apkArtifacts = apkResult.json["artifacts"] as? [[String: Any]]
            XCTAssertEqual(apkArtifacts?.count, 1)
            XCTAssertEqual(apkArtifacts?.first?["kind"] as? String, "android-apk")

            let (deskBody, deskCT) = multipartBody(parts: [
                (name: "version", filename: nil, contentType: nil, data: Data("3.1".utf8)),
                (name: "build_number", filename: nil, contentType: nil, data: Data("9".utf8)),
                (name: "file_macos", filename: "app.zip", contentType: "application/zip", data: Data("payload".utf8)),
            ])
            let deskResult = try await step4Call(
                client, .post, "/api/apps/\(desktopApp.id)/releases",
                rawBody: deskBody, contentType: deskCT, authorization: "Bearer \(desktopToken.value)"
            )
            XCTAssertEqual(deskResult.status, .created, "desktop upload failed: \(deskResult.json)")
            XCTAssertEqual(deskResult.json["version"] as? String, "3.1")
            XCTAssertEqual((deskResult.json["artifacts"] as? [[String: Any]])?.first?["kind"] as? String, "macos")
        }
    }

    func testSplitAPKAndPartValidation() async throws {
        let env = try await makeStep4Env()
        let app = makeStep4App(env)
        let admin = try await seedStep4User(env: env, email: "admin@example.com", role: "admin")
        let androidApp = try await AppRepository(db: env.db).create(name: "Android", platform: "android", bundleID: "com.example.androidapp")
        let token = try await APITokenRepository(db: env.db).create(
            name: "CI", kind: "upload", appID: androidApp.id, createdByUserID: admin.id,
            expiresAt: Date().addingTimeInterval(3600)
        )
        try await app.test(.router) { client in
            // Split APK: two ABI parts that share the same original file
            // name — the storage names must not collide.
            let (splitBody, splitCT) = multipartBody(parts: [
                (name: "file_arm64-v8a", filename: "app.apk", contentType: "application/vnd.android.package-archive", data: Fixtures.apk),
                (name: "file_armeabi-v7a", filename: "app.apk", contentType: "application/vnd.android.package-archive", data: Fixtures.apk),
            ])
            let split = try await step4Call(
                client, .post, "/api/apps/\(androidApp.id)/releases",
                rawBody: splitBody, contentType: splitCT, authorization: "Bearer \(token.value)"
            )
            XCTAssertEqual(split.status, .created, "split upload failed: \(split.json)")
            let artifacts = split.json["artifacts"] as? [[String: Any]]
            XCTAssertEqual(artifacts?.count, 2)
            XCTAssertEqual(Set(artifacts?.compactMap { $0["abi"] as? String } ?? []), ["arm64-v8a", "armeabi-v7a"])
            // file_name keeps the original name (it becomes the download
            // name); only the storage paths are made unique.
            XCTAssertEqual(artifacts?.compactMap { $0["file_name"] as? String }, ["app.apk", "app.apk"])
            let releaseID = split.json["id"] as? Int ?? 0
            let stored = try await ReleaseRepository(db: env.db).artifacts(releaseID: releaseID)
            XCTAssertEqual(Set(stored.map(\.storagePath)).count, 2)
            XCTAssertTrue(stored.allSatisfy { $0.fileName == "app.apk" })

            // file and file_<abi> must not be mixed.
            let (mixBody, mixCT) = multipartBody(parts: [
                (name: "file", filename: "app.apk", contentType: nil, data: Fixtures.apk),
                (name: "file_arm64-v8a", filename: "app.apk", contentType: nil, data: Fixtures.apk),
            ])
            let mixed = try await step4Call(
                client, .post, "/api/apps/\(androidApp.id)/releases",
                rawBody: mixBody, contentType: mixCT, authorization: "Bearer \(token.value)"
            )
            XCTAssertEqual(mixed.status, .badRequest)

            // The same part name twice is ambiguous.
            let (dupBody, dupCT) = multipartBody(parts: [
                (name: "file", filename: "a.apk", contentType: nil, data: Fixtures.apk),
                (name: "file", filename: "b.apk", contentType: nil, data: Fixtures.apk),
            ])
            let duplicate = try await step4Call(
                client, .post, "/api/apps/\(androidApp.id)/releases",
                rawBody: dupBody, contentType: dupCT, authorization: "Bearer \(token.value)"
            )
            XCTAssertEqual(duplicate.status, .badRequest)

            // Empty and unknown ABIs in split-APK part names are rejected.
            for partName in ["file_", "file_mips64"] {
                let (invalidBody, invalidCT) = multipartBody(parts: [
                    (name: partName, filename: "app.apk", contentType: nil, data: Fixtures.apk),
                ])
                let invalid = try await step4Call(
                    client, .post, "/api/apps/\(androidApp.id)/releases",
                    rawBody: invalidBody, contentType: invalidCT, authorization: "Bearer \(token.value)"
                )
                XCTAssertEqual(invalid.status, .badRequest, "\(partName): \(invalid.json)")
            }

            // No token against a nonexistent app: authentication comes
            // first, so this is 401, not 404.
            let probe = try await step4Call(
                client, .post, "/api/apps/999999/releases",
                rawBody: splitBody, contentType: splitCT
            )
            XCTAssertEqual(probe.status, .unauthorized)
        }
    }

    func testAndroidPartABIMustMatchNativeCode() async throws {
        // A fake aapt2 reporting an arm64-v8a APK. Uploading it under a
        // different split-APK part name must be rejected; the matching
        // part name is accepted.
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("ota-box-aapt2-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = directory.appendingPathComponent("aapt2")
        try Data(
            """
            #!/bin/sh
            printf "package: name='com.example.androidapp' versionCode='42' versionName='1.2.3'\\n"
            printf "native-code: 'arm64-v8a'\\n"
            """.utf8
        ).write(to: script)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: script.path
        )

        let env = try await makeStep4Env(aapt2Path: script.path)
        let app = makeStep4App(env)
        let admin = try await seedStep4User(env: env, email: "admin@example.com", role: "admin")
        let androidApp = try await AppRepository(db: env.db).create(name: "Android", platform: "android", bundleID: "com.example.androidapp")
        let token = try await APITokenRepository(db: env.db).create(
            name: "CI", kind: "upload", appID: androidApp.id, createdByUserID: admin.id,
            expiresAt: Date().addingTimeInterval(3600)
        )
        try await app.test(.router) { client in
            let (mismatchBody, mismatchCT) = multipartBody(parts: [
                (name: "file_armeabi-v7a", filename: "app.apk", contentType: nil, data: Fixtures.apk),
            ])
            let mismatch = try await step4Call(
                client, .post, "/api/apps/\(androidApp.id)/releases",
                rawBody: mismatchBody, contentType: mismatchCT, authorization: "Bearer \(token.value)"
            )
            XCTAssertEqual(mismatch.status, .badRequest, "mismatched ABI: \(mismatch.json)")

            let (matchBody, matchCT) = multipartBody(parts: [
                (name: "file_arm64-v8a", filename: "app.apk", contentType: nil, data: Fixtures.apk),
            ])
            let match = try await step4Call(
                client, .post, "/api/apps/\(androidApp.id)/releases",
                rawBody: matchBody, contentType: matchCT, authorization: "Bearer \(token.value)"
            )
            XCTAssertEqual(match.status, .created, "matching ABI: \(match.json)")
            let artifacts = match.json["artifacts"] as? [[String: Any]]
            XCTAssertEqual(artifacts?.first?["abi"] as? String, "arm64-v8a")
        }
    }

    func testBrokenUploadsReturn400() async throws {
        let env = try await makeStep4Env()
        let app = makeStep4App(env)
        let admin = try await seedStep4User(env: env, email: "admin@example.com", role: "admin")
        let apps = AppRepository(db: env.db)
        let iosApp = try await apps.create(name: "iOS", platform: "ios", bundleID: "com.example.testapp")
        let androidApp = try await apps.create(name: "Android", platform: "android", bundleID: "com.example.androidapp")
        let tokens = APITokenRepository(db: env.db)
        let iosToken = try await tokens.create(
            name: "CI", kind: "upload", appID: iosApp.id, createdByUserID: admin.id,
            expiresAt: Date().addingTimeInterval(3600)
        )
        let androidToken = try await tokens.create(
            name: "CI", kind: "upload", appID: androidApp.id, createdByUserID: admin.id,
            expiresAt: Date().addingTimeInterval(3600)
        )
        // An IPA whose profile expired in 2020.
        let expiredProfileDict: [String: Any] = [
            "Name": "Expired",
            "ExpirationDate": Date(timeIntervalSince1970: 1_577_836_800), // 2020-01-01
            "ProvisionedDevices": ["00008110-000A1B2C3D4E501E"],
            "ProvisionsAllDevices": false,
        ]
        let expiredProfile = try PropertyListSerialization.data(fromPropertyList: expiredProfileDict, format: .xml, options: 0)
        let infoDict: [String: Any] = [
            "CFBundleIdentifier": "com.example.testapp",
            "CFBundleShortVersionString": "2.0",
            "CFBundleVersion": "77",
            "CFBundleExecutable": "TestApp",
        ]
        let infoPlist = try PropertyListSerialization.data(fromPropertyList: infoDict, format: .binary, options: 0)
        let expiredIPA = TestZip.build([
            ("Payload/TestApp.app/Info.plist", infoPlist),
            ("Payload/TestApp.app/embedded.mobileprovision", expiredProfile),
            ("Payload/TestApp.app/TestApp", Data([0xCF, 0xFA, 0xED, 0xFE])),
        ])
        try await app.test(.router) { client in
            let (garbageIPA, garbageIPACT) = multipartBody(parts: [
                (name: "file", filename: "app.ipa", contentType: nil, data: Data("this is not a zip".utf8)),
            ])
            let badIPA = try await step4Call(
                client, .post, "/api/apps/\(iosApp.id)/releases",
                rawBody: garbageIPA, contentType: garbageIPACT, authorization: "Bearer \(iosToken.value)"
            )
            XCTAssertEqual(badIPA.status, .badRequest, "broken IPA: \(badIPA.json)")

            let (expiredBody, expiredCT) = multipartBody(parts: [
                (name: "file", filename: "app.ipa", contentType: nil, data: expiredIPA),
            ])
            let expired = try await step4Call(
                client, .post, "/api/apps/\(iosApp.id)/releases",
                rawBody: expiredBody, contentType: expiredCT, authorization: "Bearer \(iosToken.value)"
            )
            XCTAssertEqual(expired.status, .badRequest, "expired profile: \(expired.json)")

            let (garbageAPK, garbageAPKCT) = multipartBody(parts: [
                (name: "file", filename: "app.apk", contentType: nil, data: Data("this is not a zip".utf8)),
            ])
            let badAPK = try await step4Call(
                client, .post, "/api/apps/\(androidApp.id)/releases",
                rawBody: garbageAPK, contentType: garbageAPKCT, authorization: "Bearer \(androidToken.value)"
            )
            XCTAssertEqual(badAPK.status, .badRequest, "broken APK: \(badAPK.json)")
        }
        let iosReleases = try await ReleaseRepository(db: env.db).list(appID: iosApp.id)
        let androidReleases = try await ReleaseRepository(db: env.db).list(appID: androidApp.id)
        XCTAssertEqual(iosReleases.count, 0)
        XCTAssertEqual(androidReleases.count, 0)
    }

    func testPatchNullVersusOmitted() async throws {
        let env = try await makeStep4Env()
        let app = makeStep4App(env)
        _ = try await seedStep4User(env: env, email: "admin@example.com", role: "admin")
        // A desktop app: its bundle_id may be cleared (iOS/Android apps
        // require one; see testIOSAndAndroidAppsRequireBundleID).
        let appRecord = try await AppRepository(db: env.db)
            .create(name: "App", platform: "desktop", bundleID: "com.example.testapp")
        let (release, _) = try await ReleaseRepository(db: env.db).create(
            appID: appRecord.id, version: "1.0", buildNumber: "1", releaseNotes: "initial",
            uploadedByUserID: nil, uploadedByTokenID: nil, artifacts: []
        )
        try await app.test(.router) { client in
            let admin = try await step4Login(client, email: "admin@example.com")
            // Omitted keys keep their values.
            let keptApp = try await step4Call(
                client, .patch, "/api/apps/\(appRecord.id)",
                json: ["name": "App"], cookie: admin.cookie, csrf: admin.csrf
            )
            XCTAssertEqual(keptApp.json["bundle_id"] as? String, "com.example.testapp")
            // Explicit null clears.
            let clearedApp = try await step4Call(
                client, .patch, "/api/apps/\(appRecord.id)",
                json: ["bundle_id": NSNull()], cookie: admin.cookie, csrf: admin.csrf
            )
            XCTAssertEqual(clearedApp.status, .ok, "patch failed: \(clearedApp.json)")
            XCTAssertNil(clearedApp.json["bundle_id"] as? String)

            let keptRelease = try await step4Call(
                client, .patch, "/api/releases/\(release.id)",
                json: ["status": "active"], cookie: admin.cookie, csrf: admin.csrf
            )
            XCTAssertEqual(keptRelease.json["release_notes"] as? String, "initial")
            let clearedRelease = try await step4Call(
                client, .patch, "/api/releases/\(release.id)",
                json: ["release_notes": NSNull()], cookie: admin.cookie, csrf: admin.csrf
            )
            XCTAssertEqual(clearedRelease.status, .ok, "patch failed: \(clearedRelease.json)")
            XCTAssertNil(clearedRelease.json["release_notes"] as? String)
        }
    }

    func testIOSAndAndroidAppsRequireBundleID() async throws {
        let env = try await makeStep4Env()
        let app = makeStep4App(env)
        let admin = try await seedStep4User(env: env, email: "admin@example.com", role: "admin")
        let apps = AppRepository(db: env.db)
        let desktopApp = try await apps.create(name: "Desktop", platform: "desktop", bundleID: nil)
        let iosApp = try await apps.create(name: "iOS", platform: "ios", bundleID: "com.example.testapp")
        try await app.test(.router) { client in
            let session = try await step4Login(client, email: "admin@example.com")
            // Creating an iOS / Android app without a bundle ID (absent,
            // null or blank) is rejected; a desktop app needs none.
            for platform in ["ios", "android"] {
                for json: [String: Any] in [
                    ["name": "X", "platform": platform],
                    ["name": "X", "platform": platform, "bundle_id": NSNull()],
                    ["name": "X", "platform": platform, "bundle_id": "  "],
                ] {
                    let result = try await step4Call(
                        client, .post, "/api/apps", json: json, cookie: session.cookie, csrf: session.csrf
                    )
                    XCTAssertEqual(result.status, .badRequest, "\(json): \(result.json)")
                }
            }
            let desktop = try await step4Call(
                client, .post, "/api/apps",
                json: ["name": "D", "platform": "desktop"], cookie: session.cookie, csrf: session.csrf
            )
            XCTAssertEqual(desktop.status, .created, "desktop create failed: \(desktop.json)")

            // Clearing the bundle ID of an iOS app is rejected.
            let cleared = try await step4Call(
                client, .patch, "/api/apps/\(iosApp.id)",
                json: ["bundle_id": NSNull()], cookie: session.cookie, csrf: session.csrf
            )
            XCTAssertEqual(cleared.status, .badRequest)
            // So is switching a desktop app without one to Android...
            let switched = try await step4Call(
                client, .patch, "/api/apps/\(desktopApp.id)",
                json: ["platform": "android"], cookie: session.cookie, csrf: session.csrf
            )
            XCTAssertEqual(switched.status, .badRequest)
            // ...unless the bundle ID comes with the change.
            let switchedWithID = try await step4Call(
                client, .patch, "/api/apps/\(desktopApp.id)",
                json: ["platform": "android", "bundle_id": "com.example.androidapp"],
                cookie: session.cookie, csrf: session.csrf
            )
            XCTAssertEqual(switchedWithID.status, .ok, "switch failed: \(switchedWithID.json)")
        }
        let unchanged = try await apps.findByID(iosApp.id)
        XCTAssertEqual(unchanged?.bundleID, "com.example.testapp")

        // An iOS app row that still lacks a bundle ID (written before the
        // check existed) cannot take uploads: the IPA would go unchecked.
        try await env.db.execute("UPDATE apps SET bundle_id = NULL WHERE id = ?", [.integer(iosApp.id)])
        let token = try await APITokenRepository(db: env.db).create(
            name: "CI", kind: "upload", appID: iosApp.id, createdByUserID: admin.id,
            expiresAt: Date().addingTimeInterval(3600)
        )
        try await app.test(.router) { client in
            let (body, contentType) = multipartBody(parts: [
                (name: "file", filename: "app.ipa", contentType: "application/octet-stream", data: try Fixtures.ipa()),
            ])
            let result = try await step4Call(
                client, .post, "/api/apps/\(iosApp.id)/releases",
                rawBody: body, contentType: contentType, authorization: "Bearer \(token.value)"
            )
            XCTAssertEqual(result.status, .badRequest, "expected 400, got \(result.status): \(result.json)")
        }
        let releases = try await ReleaseRepository(db: env.db).list(appID: iosApp.id)
        XCTAssertEqual(releases.count, 0)
    }

    func testDeletedReleaseStatusCannotChange() async throws {
        let env = try await makeStep4Env()
        let app = makeStep4App(env)
        _ = try await seedStep4User(env: env, email: "admin@example.com", role: "admin")
        let appRecord = try await AppRepository(db: env.db)
            .create(name: "App", platform: "ios", bundleID: "com.example.testapp")
        let (release, _) = try await ReleaseRepository(db: env.db).create(
            appID: appRecord.id, version: "1.0", buildNumber: "1", releaseNotes: "initial",
            uploadedByUserID: nil, uploadedByTokenID: nil, artifacts: []
        )
        try await env.db.execute("UPDATE releases SET status = 'deleted' WHERE id = ?", [.integer(release.id)])
        try await app.test(.router) { client in
            let admin = try await step4Login(client, email: "admin@example.com")
            for status in ["active", "disabled"] {
                let result = try await step4Call(
                    client, .patch, "/api/releases/\(release.id)",
                    json: ["status": status], cookie: admin.cookie, csrf: admin.csrf
                )
                XCTAssertEqual(result.status, .conflict, "\(status): \(result.json)")
            }
            // Editing the notes of a deleted release is still allowed.
            let notes = try await step4Call(
                client, .patch, "/api/releases/\(release.id)",
                json: ["release_notes": "kept for the record"], cookie: admin.cookie, csrf: admin.csrf
            )
            XCTAssertEqual(notes.status, .ok, "notes edit failed: \(notes.json)")
            XCTAssertEqual(notes.json["status"] as? String, "deleted")
        }
        // The repository refuses too, so a release deleted by the retention
        // job between the route's check and the UPDATE stays deleted.
        let revived = try await ReleaseRepository(db: env.db)
            .update(id: release.id, releaseNotes: nil, status: "active", isProtected: nil)
        XCTAssertEqual(revived?.status, "deleted")
    }

    func testAppUpdatedAuditLogRecordsChanges() async throws {
        let env = try await makeStep4Env()
        let app = makeStep4App(env)
        _ = try await seedStep4User(env: env, email: "admin@example.com", role: "admin")
        let appRecord = try await AppRepository(db: env.db)
            .create(name: "App", platform: "ios", bundleID: "com.example.old")
        try await app.test(.router) { client in
            let admin = try await step4Login(client, email: "admin@example.com")
            let updated = try await step4Call(
                client, .patch, "/api/apps/\(appRecord.id)",
                json: [
                    "name": "Renamed",
                    "platform": "android",
                    "bundle_id": "com.example.new",
                ],
                cookie: admin.cookie, csrf: admin.csrf
            )
            XCTAssertEqual(updated.status, .ok, "patch failed: \(updated.json)")

            let cleared = try await step4Call(
                client, .patch, "/api/apps/\(appRecord.id)",
                // iOS / Android apps need a bundle ID, so it is cleared
                // together with a switch to desktop.
                json: ["platform": "desktop", "bundle_id": NSNull()], cookie: admin.cookie, csrf: admin.csrf
            )
            XCTAssertEqual(cleared.status, .ok, "patch failed: \(cleared.json)")
        }

        let rows = try await env.db.query(
            """
            SELECT details FROM audit_logs
            WHERE action = 'app.updated' AND target_id = ?
            ORDER BY id
            """,
            [.integer(appRecord.id)]
        )
        XCTAssertEqual(rows.count, 2)
        let details = try rows.map { row in
            let json = try XCTUnwrap(row.column("details")?.string)
            return try JSONDecoder().decode([String: String].self, from: Data(json.utf8))
        }
        XCTAssertEqual(details[0], [
            "name": "Renamed",
            "platform": "android",
            "bundle_id": "com.example.new",
        ])
        XCTAssertEqual(details[1], ["platform": "desktop", "bundle_id": "(cleared)"])
    }

    func testCSVImportRowErrorsAndCRLFLineNumbers() async throws {
        let env = try await makeStep4Env()
        let app = makeStep4App(env)
        _ = try await seedStep4User(env: env, email: "admin@example.com", role: "admin")
        let user = try await seedStep4User(env: env, email: "a@example.com")
        try await app.test(.router) { client in
            let admin = try await step4Login(client, email: "admin@example.com")
            let csv = "udid,user_id,product,os_version\r\n"
                + "00008101-0000000000000001,abc,,\r\n"
                + "NOT-A-UDID,,,\r\n"
                + "00008101-0000000000000002,\(user.id),,\r\n"
            let result = try await step4Call(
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

// MARK: - Maintenance tests

final class Step4MaintenanceTests: XCTestCase {
    private func insertRelease(
        env: Step4Env, appID: Int, version: String, createdAt: String,
        isProtected: Bool = false, status: String = "active",
        profileExpiresAt: String? = nil
    ) async throws -> (release: ReleaseRecord, artifact: ArtifactRecord) {
        let repo = ReleaseRepository(db: env.db)
        let storagePath = "\(appID)/fixture-\(version).ipa"
        let filePath = (env.config.buildsDir as NSString).appendingPathComponent(storagePath)
        try FileManager.default.createDirectory(
            at: URL(fileURLWithPath: filePath).deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data("fixture".utf8).write(to: URL(fileURLWithPath: filePath))
        let (release, artifacts) = try await repo.create(
            appID: appID, version: version, buildNumber: "1", releaseNotes: nil,
            uploadedByUserID: nil, uploadedByTokenID: nil,
            artifacts: [NewArtifact(
                kind: "ios-ipa", abi: nil, fileName: "app.ipa", storagePath: storagePath,
                size: 7, sha256: "00", contentType: "application/octet-stream",
                profileType: profileExpiresAt == nil ? nil : "adhoc",
                profileExpiresAt: profileExpiresAt, signingCertExpiresAt: nil,
                provisionedDevices: []
            )]
        )
        try await env.db.execute(
            "UPDATE releases SET created_at = ?, is_protected = ?, status = ? WHERE id = ?",
            [.text(createdAt), .integer(isProtected ? 1 : 0), .text(status), .integer(release.id)]
        )
        return (release, artifacts[0])
    }

    func testRetentionPolicy() async throws {
        let env = try await makeStep4Env()
        _ = try await seedStep4User(env: env, email: "admin@example.com", role: "admin")
        let app = try await AppRepository(db: env.db)
            .create(name: "App", platform: "ios", bundleID: "com.example.testapp")
        let buildsDir = env.config.buildsDir
        let old = "2026-01-01T00:00:00Z"
        let recent = Timestamp.format(Date())

        // 4 releases, newest first r4, r3, r2, r1. With keepLatest = 2
        // only r2 and r1 are deletion candidates; r2 is protected, so
        // only r1 (old, unprotected) is deleted.
        let r1 = try await insertRelease(env: env, appID: app.id, version: "1.0", createdAt: old)
        let r2 = try await insertRelease(env: env, appID: app.id, version: "1.1", createdAt: old, isProtected: true)
        let r3 = try await insertRelease(env: env, appID: app.id, version: "1.2", createdAt: old)
        let r4 = try await insertRelease(env: env, appID: app.id, version: "1.3", createdAt: recent)

        let policy = RetentionPolicy(keepLatest: 2, maxAgeDays: 90, extraExcludedReleaseIDs: [])
        let result = try await ReleaseMaintenance.applyRetention(
            db: env.db, buildsDir: buildsDir, policy: policy,
            audit: env.audit, now: Date(), logger: env.logger
        )
        XCTAssertEqual(result.deletedIDs, [r1.release.id])
        XCTAssertEqual(result.freedBytes, 7)

        let repo = ReleaseRepository(db: env.db)
        let after = try await repo.list(appID: app.id)
        let byID = Dictionary(uniqueKeysWithValues: after.map { ($0.id, $0.status) })
        XCTAssertEqual(byID[r1.release.id], "deleted")
        XCTAssertEqual(byID[r2.release.id], "active")
        XCTAssertEqual(byID[r3.release.id], "active")
        XCTAssertEqual(byID[r4.release.id], "active")
        // Files of deleted releases are gone; protected file remains.
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: (buildsDir as NSString).appendingPathComponent(r1.artifact.storagePath)))
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: (buildsDir as NSString).appendingPathComponent(r2.artifact.storagePath)))
        let auditRows = try await env.db.query(
            "SELECT COUNT(*) AS c FROM audit_logs WHERE action = 'release.auto_deleted'"
        )
        XCTAssertEqual(auditRows.first?.column("c")?.integer, 1)
    }

    func testRetentionExtraExclusionHook() async throws {
        // Step 5 will pass pinned distribution-page releases through
        // extraExcludedReleaseIDs; the hook must already work.
        let env = try await makeStep4Env()
        let app = try await AppRepository(db: env.db)
            .create(name: "App", platform: "ios", bundleID: "com.example.testapp")
        let buildsDir = env.config.buildsDir
        let old = "2026-01-01T00:00:00Z"
        let r1 = try await insertRelease(env: env, appID: app.id, version: "1.0", createdAt: old)
        _ = try await insertRelease(env: env, appID: app.id, version: "1.1", createdAt: Timestamp.format(Date()))
        let policy = RetentionPolicy(keepLatest: 0, maxAgeDays: 90, extraExcludedReleaseIDs: [r1.release.id])
        let result = try await ReleaseMaintenance.applyRetention(
            db: env.db, buildsDir: buildsDir, policy: policy,
            audit: env.audit, now: Date(), logger: env.logger
        )
        XCTAssertTrue(result.deletedIDs.isEmpty)
    }

    func testProfileExpiryNotification() async throws {
        let env = try await makeStep4Env()
        _ = try await seedStep4User(env: env, email: "admin@example.com", role: "admin")
        let app = try await AppRepository(db: env.db)
            .create(name: "App", platform: "ios", bundleID: "com.example.testapp")
        let soon = Timestamp.format(Date().addingTimeInterval(10 * 24 * 3600))
        _ = try await insertRelease(
            env: env, appID: app.id, version: "1.0",
            createdAt: Timestamp.format(Date()), profileExpiresAt: soon
        )
        let sent = try await ReleaseMaintenance.notifyExpiringProfiles(db: env.db, outbox: env.outbox)
        XCTAssertEqual(sent, 1)
        let due = try await env.outbox.due()
        XCTAssertEqual(due.count, 1)
        XCTAssertEqual(due.first?.mail?.recipient, "admin@example.com")
    }

    func testUploadTempCleanup() async throws {
        let env = try await makeStep4Env()
        let tempDir = (env.config.uploadTempDir as NSString).appendingPathComponent("stale")
        try FileManager.default.createDirectory(atPath: tempDir, withIntermediateDirectories: true)
        let file = (tempDir as NSString).appendingPathComponent("leftover.bin")
        try Data("x".utf8).write(to: URL(fileURLWithPath: file))
        let removed = ReleaseMaintenance.cleanupUploadTemp(
            uploadTempDir: env.config.uploadTempDir, olderThan: 0, logger: env.logger
        )
        XCTAssertEqual(removed, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file))
    }

    func testProfileExpiryNotificationNotRepeated() async throws {
        let env = try await makeStep4Env()
        _ = try await seedStep4User(env: env, email: "admin@example.com", role: "admin")
        let app = try await AppRepository(db: env.db)
            .create(name: "App", platform: "ios", bundleID: "com.example.testapp")
        let soon = Timestamp.format(Date().addingTimeInterval(10 * 24 * 3600))
        _ = try await insertRelease(
            env: env, appID: app.id, version: "1.0",
            createdAt: Timestamp.format(Date()), profileExpiresAt: soon
        )
        let first = try await ReleaseMaintenance.notifyExpiringProfiles(db: env.db, outbox: env.outbox)
        XCTAssertEqual(first, 1)
        // The daily job runs again the next day: the same expiry must not
        // be mailed about again.
        let second = try await ReleaseMaintenance.notifyExpiringProfiles(db: env.db, outbox: env.outbox)
        XCTAssertEqual(second, 0)
        let due = try await env.outbox.due()
        XCTAssertEqual(due.count, 1)
    }

    func testProfileExpiryNotificationRollsBackMailWhenRecordingFails() async throws {
        let env = try await makeStep4Env()
        _ = try await seedStep4User(env: env, email: "admin@example.com", role: "admin")
        let app = try await AppRepository(db: env.db)
            .create(name: "App", platform: "ios", bundleID: "com.example.testapp")
        let soon = Timestamp.format(Date().addingTimeInterval(10 * 24 * 3600))
        _ = try await insertRelease(
            env: env, appID: app.id, version: "1.0",
            createdAt: Timestamp.format(Date()), profileExpiresAt: soon
        )
        // Force the recording step to fail after the mail has been queued.
        // The queued mail must roll back with it, or the next daily job
        // would send the same notification again.
        try await env.db.execute(
            """
            CREATE TRIGGER fail_expiry_notification
            BEFORE INSERT ON expiry_notifications
            BEGIN
                SELECT RAISE(ABORT, 'forced failure');
            END
            """
        )

        do {
            _ = try await ReleaseMaintenance.notifyExpiringProfiles(db: env.db, outbox: env.outbox)
            XCTFail("expected notifyExpiringProfiles to throw")
        } catch {
            // Expected: the forced recording failure propagates.
        }

        let queued = try await env.outbox.count(status: "pending")
        XCTAssertEqual(queued, 0)
        let recorded = try await env.db.query("SELECT COUNT(*) AS c FROM expiry_notifications")
        XCTAssertEqual(recorded.first?.column("c")?.integer, 0)
    }
}

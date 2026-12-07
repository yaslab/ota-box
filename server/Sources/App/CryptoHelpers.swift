import Crypto
import Foundation

/// Small helpers shared by the authentication code: secure random values,
/// SHA-256 hashing for high-entropy secrets, and base64url encoding.
/// High-entropy random secrets (session IDs, tokens, recovery codes) are
/// stored as SHA-256 hashes only (docs/design/security.md).
enum CryptoHelpers {
    static func randomBytes(count: Int) -> Data {
        var rng = SystemRandomNumberGenerator()
        var data = Data(count: count)
        for i in 0..<count {
            data[i] = UInt8.random(in: UInt8.min...UInt8.max, using: &rng)
        }
        return data
    }

    /// A random token value: base64url of `byteCount` random bytes.
    static func randomToken(byteCount: Int = 32) -> String {
        base64URLEncode(randomBytes(count: byteCount))
    }

    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func sha256Hex(_ string: String) -> String {
        sha256Hex(Data(string.utf8))
    }

    static func base64URLEncode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func base64URLDecode(_ string: String) -> Data? {
        var s =
            string
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while s.count % 4 != 0 { s.append("=") }
        return Data(base64Encoded: s)
    }

    /// Constant-time equality for hashes and tokens.
    static func constantTimeEqual(_ a: String, _ b: String) -> Bool {
        let aBytes = [UInt8](a.utf8)
        let bBytes = [UInt8](b.utf8)
        guard aBytes.count == bBytes.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<aBytes.count {
            diff |= aBytes[i] ^ bBytes[i]
        }
        return diff == 0
    }
}

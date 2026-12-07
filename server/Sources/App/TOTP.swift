import Crypto
import Foundation

/// TOTP per RFC 6238: HMAC-SHA-1, 6 digits, 30-second steps
/// (docs/design/security.md). Secrets are 20 random bytes, stored encrypted
/// with the KeyStore; the otpauth URL carries them base32-encoded.
enum TOTP {
    static let stepSeconds: Int64 = 30
    static let digits = 6
    static let secretLength = 20

    static func newSecret() -> Data {
        CryptoHelpers.randomBytes(count: secretLength)
    }

    static func step(for date: Date) -> Int64 {
        Int64(date.timeIntervalSince1970) / stepSeconds
    }

    /// The code for one step.
    static func code(secret: Data, step: Int64) -> String {
        var counter = UInt64(bitPattern: step).bigEndian
        let counterData = withUnsafeBytes(of: &counter) { Data($0) }
        let mac = HMAC<Insecure.SHA1>.authenticationCode(for: counterData, using: SymmetricKey(data: secret))
        let hash = [UInt8](mac)
        let offset = Int(hash[hash.count - 1] & 0x0f)
        let binary =
            (UInt32(hash[offset] & 0x7f) << 24)
            | (UInt32(hash[offset + 1]) << 16)
            | (UInt32(hash[offset + 2]) << 8)
            | UInt32(hash[offset + 3])
        let value = binary % 1_000_000
        return String(format: "%06d", value)
    }

    /// Verifies a code allowing one step of clock drift in either direction.
    /// A step that was already used successfully (or an earlier one) is
    /// rejected via `lastUsedStep`. Returns the matched step on success.
    static func verify(secret: Data, code candidate: String, at date: Date, lastUsedStep: Int64?) -> Int64? {
        let trimmed = candidate.trimmingCharacters(in: .whitespaces)
        guard trimmed.count == digits, trimmed.allSatisfy({ $0.isNumber }) else { return nil }
        let current = step(for: date)
        for candidateStep in [current, current - 1, current + 1] {
            if let lastUsedStep, candidateStep <= lastUsedStep { continue }
            if CryptoHelpers.constantTimeEqual(code(secret: secret, step: candidateStep), trimmed) {
                return candidateStep
            }
        }
        return nil
    }

    // MARK: - Base32 (RFC 4648, no padding) for otpauth URLs

    private static let base32Alphabet = [UInt8]("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567".utf8)

    static func base32Encode(_ data: Data) -> String {
        var result = [UInt8]()
        result.reserveCapacity((data.count * 8 + 4) / 5)
        var buffer: UInt32 = 0
        var bits = 0
        for byte in data {
            buffer = (buffer << 8) | UInt32(byte)
            bits += 8
            while bits >= 5 {
                bits -= 5
                result.append(base32Alphabet[Int((buffer >> UInt32(bits)) & 0x1f)])
            }
        }
        if bits > 0 {
            result.append(base32Alphabet[Int((buffer << UInt32(5 - bits)) & 0x1f)])
        }
        return String(decoding: result, as: UTF8.self)
    }

    static func base32Decode(_ string: String) -> Data? {
        var values: [Character: UInt8] = [:]
        for (index, char) in "ABCDEFGHIJKLMNOPQRSTUVWXYZ234567".enumerated() {
            values[char] = UInt8(index)
        }
        var result = Data()
        var buffer: UInt32 = 0
        var bits = 0
        for char in string.uppercased() where char != "=" {
            guard let value = values[char] else { return nil }
            buffer = (buffer << 5) | UInt32(value)
            bits += 5
            if bits >= 8 {
                bits -= 8
                result.append(UInt8((buffer >> UInt32(bits)) & 0xff))
            }
        }
        return result
    }

    static func otpauthURL(secret: Data, account: String, issuer: String = "OTA Box") -> String {
        let encodedSecret = base32Encode(secret)
        let encodedIssuer = issuer.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? issuer
        let encodedAccount = account.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? account
        return "otpauth://totp/\(encodedIssuer):\(encodedAccount)?secret=\(encodedSecret)&issuer=\(encodedIssuer)&algorithm=SHA1&digits=6&period=30"
    }
}

/// Recovery codes (docs/design/security.md): ten codes, each shown once and
/// stored as a SHA-256 hash, single use. Format `XXXXX-XXXXX` over an
/// alphabet without visually ambiguous characters.
enum RecoveryCodes {
    private static let alphabet = [Character]("0123456789ABCDEFGHJKMNPQRSTVWXYZ")
    static let count = 10
    static let codeLength = 10

    static func generate() -> [String] {
        (0..<count).map { _ in
            let chars = (0..<codeLength).map { _ in alphabet.randomElement()! }
            return String(chars[0..<5]) + "-" + String(chars[5..<10])
        }
    }

    /// Normalizes user input for hashing: uppercase, separators removed.
    static func normalize(_ code: String) -> String {
        code.uppercased().filter { $0 != "-" && $0 != " " }
    }

    static func hash(_ code: String) -> String {
        CryptoHelpers.sha256Hex(normalize(code))
    }
}

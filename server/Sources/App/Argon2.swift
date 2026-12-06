import CArgon2
import Foundation
import NIOPosix

/// Argon2id password hashing over the vendored PHC reference implementation
/// (target `CArgon2`). Parameters follow the OWASP recommendation used as
/// the floor in docs/design/security.md: 19 MiB memory, 2 iterations,
/// parallelism 1. The encoded string carries the parameters, so stored
/// hashes stay verifiable if the parameters are raised later.
enum Argon2id {
    static let memoryKiB: UInt32 = 19 * 1024
    static let iterations: UInt32 = 2
    static let parallelism: UInt32 = 1
    static let saltLength = 16
    static let hashLength: UInt32 = 32

    enum Argon2Error: Error {
        case hashingFailed(Int32)
    }

    /// ARGON2_OK in argon2.h.
    private static let ok: Int32 = 0

    /// Hashes a password and returns the PHC encoded string
    /// (`$argon2id$v=19$m=...,t=...,p=...$...$...`).
    static func hash(password: String) throws -> String {
        let salt = CryptoHelpers.randomBytes(count: saltLength)
        return try hash(password: password, salt: salt)
    }

    static func hash(password: String, salt: Data) throws -> String {
        let passwordBytes = [UInt8](password.utf8)
        let saltBytes = [UInt8](salt)
        var encodedBuffer = [CChar](repeating: 0, count: 512)
        let result = passwordBytes.withUnsafeBufferPointer { pwd in
            saltBytes.withUnsafeBufferPointer { saltPtr in
                encodedBuffer.withUnsafeMutableBufferPointer { encoded in
                    argon2id_hash_encoded(
                        iterations,
                        memoryKiB,
                        parallelism,
                        pwd.baseAddress,
                        pwd.count,
                        saltPtr.baseAddress,
                        saltPtr.count,
                        Int(hashLength),
                        encoded.baseAddress,
                        encoded.count
                    )
                }
            }
        }
        guard result == ok else {
            throw Argon2Error.hashingFailed(result)
        }
        let end = encodedBuffer.firstIndex(of: 0) ?? encodedBuffer.count
        return String(decoding: encodedBuffer[..<end].map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    /// Verifies a password against an encoded hash. Returns false for a
    /// mismatch and for malformed input alike.
    static func verify(encoded: String, password: String) -> Bool {
        let passwordBytes = [UInt8](password.utf8)
        let result = encoded.withCString { encodedPtr in
            passwordBytes.withUnsafeBufferPointer { pwd in
                argon2id_verify(encodedPtr, pwd.baseAddress, pwd.count)
            }
        }
        return result == ok
    }
}

/// Runs Argon2id on a shared NIO thread pool.
///
/// A single hash or verification intentionally spends a few hundred
/// milliseconds of CPU time. Doing that work on an actor (in particular the
/// authentication service) would serialize unrelated authentication work
/// behind each password operation, so all application password work goes
/// through this executor instead.
enum PasswordExecutor {
    private static let pool: NIOThreadPool = {
        let pool = NIOThreadPool(numberOfThreads: 2)
        pool.start()
        return pool
    }()

    static func hash(_ password: String) async throws -> String {
        try await pool.runIfActive {
            try Passwords.hash(password)
        }
    }

    static func verify(_ password: String, against encoded: String) async -> Bool {
        (try? await pool.runIfActive {
            Passwords.verify(password, against: encoded)
        }) ?? false
    }

    static func verifyAgainstDummy(_ password: String) async -> Bool {
        (try? await pool.runIfActive {
            Passwords.verifyAgainstDummy(password)
        }) ?? false
    }
}

/// Password policy and hashing (docs/design/security.md).
enum Passwords {
    static let minLength = 12
    static let maxLength = 128

    enum PolicyError: Error, Equatable {
        case tooShort
        case tooLong
        case sameAsEmail
        case tooCommon

        var message: String {
            switch self {
            case .tooShort: return "パスワードは12文字以上にしてください"
            case .tooLong: return "パスワードは128文字以下にしてください"
            case .sameAsEmail: return "メールアドレスと同じパスワードは使えません"
            case .tooCommon: return "よく使われるパスワードは使えません"
            }
        }
    }

    /// Validates a candidate password for the account with the given email.
    static func validate(_ password: String, email: String) throws {
        if password.count < minLength { throw PolicyError.tooShort }
        if password.count > maxLength { throw PolicyError.tooLong }
        if password.lowercased() == email.lowercased() { throw PolicyError.sameAsEmail }
        if CommonPasswords.contains(password) { throw PolicyError.tooCommon }
    }

    static func hash(_ password: String) throws -> String {
        try Argon2id.hash(password: password)
    }

    static func verify(_ password: String, against encoded: String) -> Bool {
        Argon2id.verify(encoded: encoded, password: password)
    }

    /// A valid encoded hash of a random password, used to spend the same
    /// Argon2id effort when an account does not exist, so login responses
    /// do not reveal whether an email is registered (docs/spec.md §6.2).
    /// Computed once; the plaintext is random and unknown.
    static let dummyHash: String = {
        // Force-try is acceptable here: hashing with fixed parameters only
        // fails on allocation errors, which are unrecoverable anyway.
        // swiftlint:disable:next force_try
        try! Argon2id.hash(password: CryptoHelpers.randomToken(), salt: Data(repeating: 0, count: Argon2id.saltLength))
    }()

    /// Runs one verification against the dummy hash and always returns false.
    static func verifyAgainstDummy(_ password: String) -> Bool {
        _ = Argon2id.verify(encoded: dummyHash, password: password)
        return false
    }
}

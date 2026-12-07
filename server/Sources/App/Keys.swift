import Crypto
import Foundation

/// Errors thrown when the master key is missing or malformed, or when a
/// ciphertext cannot be attributed to a known master key generation.
enum KeyError: Error {
    case missingMasterKey
    case invalidMasterKey
    case unknownGeneration(Int)
    case malformedCiphertext
    /// The ciphertext is well-formed but AES-GCM authentication failed.
    /// A wrong key (a mistyped previous master key, generation numbers
    /// swapped between the old and new keys) causes this just as well as
    /// corrupt data does; the two cannot be told apart.
    case authenticationFailed
}

/// Derives per-purpose keys from master keys with HKDF (docs/spec.md §6.2).
/// The HKDF `info` contains the purpose name and the master key generation,
/// so purposes never share a key and rotation happens per master key.
///
/// The store can hold several generations at once (the current one plus the
/// previous one while rotation is in flight). New ciphertexts are made with
/// the current generation; decryption uses the generation recorded in the
/// ciphertext itself, so values written before a rotation stay readable
/// until the old master key is removed.
struct KeyStore: Sendable {
    enum Purpose: String, Sendable {
        case totpEncryption = "totp-encryption"
        case outboxEncryption = "outbox-encryption"
        case downloadTokenSigning = "download-token-signing"
    }

    /// Ciphertext format version 1:
    ///   byte 0     : format version (0x01)
    ///   bytes 1...4: master key generation, UInt32 big-endian
    ///   bytes 5... : AES-GCM combined form (nonce ‖ ciphertext ‖ tag)
    /// The layout is part of the storage format in docs/design/data-model.md;
    /// bump the version byte if it ever changes.
    static let formatVersion: UInt8 = 1
    static let headerByteCount = 5

    /// Stored as raw data because SymmetricKey is not Sendable in swift-crypto;
    /// the key object is rebuilt on demand in deriveKey.
    private let masterKeys: [Int: Data]
    let currentGeneration: Int

    /// Single-generation store (no rotation in progress).
    init(masterKeyBase64: String?, generation: Int) throws {
        guard let masterKeyBase64, !masterKeyBase64.isEmpty else {
            throw KeyError.missingMasterKey
        }
        try self.init(masterKeys: [generation: masterKeyBase64], currentGeneration: generation)
    }

    /// Multi-generation store: `masterKeys` maps generation numbers to
    /// base64-encoded master keys and must contain `currentGeneration`.
    init(masterKeys: [Int: String], currentGeneration: Int) throws {
        guard masterKeys[currentGeneration] != nil else {
            throw KeyError.missingMasterKey
        }
        var decoded: [Int: Data] = [:]
        for (generation, base64) in masterKeys {
            guard generation >= 1, let data = Data(base64Encoded: base64), data.count >= 16 else {
                throw KeyError.invalidMasterKey
            }
            decoded[generation] = data
        }
        self.masterKeys = decoded
        self.currentGeneration = currentGeneration
    }

    /// Builds a store from the application configuration: the current master
    /// key plus the previous one when both MASTER_KEY_PREVIOUS and
    /// MASTER_KEY_PREVIOUS_GENERATION are configured.
    init(config: AppConfig) throws {
        var keys: [Int: String] = [:]
        if let current = config.masterKeyBase64, !current.isEmpty {
            keys[config.masterKeyGeneration] = current
        }
        if let previous = config.masterKeyPreviousBase64,
            let previousGeneration = config.masterKeyPreviousGeneration
        {
            keys[previousGeneration] = previous
        }
        try self.init(masterKeys: keys, currentGeneration: config.masterKeyGeneration)
    }

    /// The generations this store can still decrypt / verify for.
    var generations: [Int] { masterKeys.keys.sorted() }

    func deriveKey(for purpose: Purpose) -> SymmetricKey {
        // The current generation is validated at init, so this cannot fail.
        try! deriveKey(for: purpose, generation: currentGeneration)
    }

    func deriveKey(for purpose: Purpose, generation: Int) throws -> SymmetricKey {
        guard let masterKeyData = masterKeys[generation] else {
            throw KeyError.unknownGeneration(generation)
        }
        let info = Data("\(purpose.rawValue)/\(generation)".utf8)
        return HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: masterKeyData),
            info: info,
            outputByteCount: 32
        )
    }

    /// The HMAC key for download tokens (docs/spec.md §6.2). Tokens carry the
    /// generation they were signed with; verification derives the key for
    /// that generation, so tokens stay verifiable across a rotation until
    /// they expire.
    func signingKey(forGeneration generation: Int) throws -> SymmetricKey {
        try deriveKey(for: .downloadTokenSigning, generation: generation)
    }

    /// Encrypts with AES-GCM under the current generation. The result is the
    /// format header (version ‖ generation) followed by the AES-GCM combined
    /// form (nonce ‖ ciphertext ‖ tag), matching docs/design/data-model.md.
    func encrypt(_ plaintext: Data, for purpose: Purpose) throws -> Data {
        let sealed = try AES.GCM.seal(plaintext, using: deriveKey(for: purpose))
        guard let combined = sealed.combined else {
            throw KeyError.invalidMasterKey
        }
        var result = Data()
        result.append(Self.formatVersion)
        var generationBE = UInt32(currentGeneration).bigEndian
        withUnsafeBytes(of: &generationBE) { result.append(contentsOf: $0) }
        result.append(combined)
        return result
    }

    /// Decrypts a value produced by `encrypt`, using the generation recorded
    /// in its header. The failure cases stay distinguishable for callers:
    /// `malformedCiphertext` when the stored value cannot even be read as
    /// a ciphertext (bad header, or too short to hold a sealed box),
    /// `unknownGeneration` when no key for its generation is configured,
    /// and `authenticationFailed` when the key does not open it.
    func decrypt(_ stored: Data, for purpose: Purpose) throws -> Data {
        let generation = try Self.generation(of: stored)
        let combined = stored.dropFirst(Self.headerByteCount)
        let box: AES.GCM.SealedBox
        do {
            box = try AES.GCM.SealedBox(combined: Data(combined))
        } catch {
            throw KeyError.malformedCiphertext
        }
        let key = try deriveKey(for: purpose, generation: generation)
        do {
            return try AES.GCM.open(box, using: key)
        } catch {
            throw KeyError.authenticationFailed
        }
    }

    /// The master key generation a stored ciphertext was created with.
    static func generation(of stored: Data) throws -> Int {
        guard stored.count > headerByteCount, stored[stored.startIndex] == formatVersion else {
            throw KeyError.malformedCiphertext
        }
        let bytes = [UInt8](stored.dropFirst().prefix(4))
        guard bytes.count == 4 else {
            throw KeyError.malformedCiphertext
        }
        let generation = UInt32(bytes[0]) << 24 | UInt32(bytes[1]) << 16 | UInt32(bytes[2]) << 8 | UInt32(bytes[3])
        return Int(generation)
    }
}

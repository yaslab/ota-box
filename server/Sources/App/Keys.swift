import Crypto
import Foundation

/// Errors thrown when the master key is missing or malformed.
enum KeyError: Error {
    case missingMasterKey
    case invalidMasterKey
}

/// Derives per-purpose keys from a single master key with HKDF (docs/spec.md §6.2).
/// The HKDF `info` contains the purpose name and the master key generation,
/// so purposes never share a key and rotation happens per master key.
struct KeyStore: Sendable {
    enum Purpose: String, Sendable {
        case totpEncryption = "totp-encryption"
        case outboxEncryption = "outbox-encryption"
        case downloadTokenSigning = "download-token-signing"
    }

    /// Stored as raw data because SymmetricKey is not Sendable in swift-crypto;
    /// the key object is rebuilt on demand in deriveKey.
    private let masterKeyData: Data
    private let generation: Int

    init(masterKeyBase64: String?, generation: Int) throws {
        guard let masterKeyBase64, !masterKeyBase64.isEmpty else {
            throw KeyError.missingMasterKey
        }
        guard let data = Data(base64Encoded: masterKeyBase64), data.count >= 16 else {
            throw KeyError.invalidMasterKey
        }
        self.masterKeyData = data
        self.generation = generation
    }

    func deriveKey(for purpose: Purpose) -> SymmetricKey {
        let info = Data("\(purpose.rawValue)/\(generation)".utf8)
        return HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: masterKeyData),
            info: info,
            outputByteCount: 32
        )
    }

    /// Encrypts with AES-GCM. The result is nonce ‖ ciphertext ‖ tag in one blob,
    /// matching the storage format in docs/design/data-model.md.
    func encrypt(_ plaintext: Data, for purpose: Purpose) throws -> Data {
        let sealed = try AES.GCM.seal(plaintext, using: deriveKey(for: purpose))
        guard let combined = sealed.combined else {
            throw KeyError.invalidMasterKey
        }
        return combined
    }

    func decrypt(_ combined: Data, for purpose: Purpose) throws -> Data {
        let box = try AES.GCM.SealedBox(combined: combined)
        return try AES.GCM.open(box, using: deriveKey(for: purpose))
    }
}

import Foundation
import CryptoSwift
import CryptoKit
import CommonCrypto
import Security

enum MRNGCryptoError: Error, LocalizedError {
    case invalidBase64
    case dataTooShort
    case decryptionFailed
    case wrongPassword
    case unsupportedEngine(String)

    var errorDescription: String? {
        switch self {
        case .invalidBase64: return String(localized: "Invalid Base64 data")
        case .dataTooShort: return String(localized: "Encrypted data is too short")
        case .decryptionFailed: return String(localized: "Decryption failed")
        case .wrongPassword: return String(localized: "Wrong password")
        case .unsupportedEngine(let e): return String(localized: "Unsupported encryption engine: \(e)")
        }
    }
}

struct MRNGEncryptionParams {
    var engine: String = "AES"
    var blockCipherMode: String = "GCM"
    var kdfIterations: Int = 1000
}

struct MRNGCrypto {

    /// mRemoteNG's built-in key, used when the user never set a master password.
    static let defaultPassword = "mR3m"

    private static func effectivePassword(_ password: String) -> String {
        password.isEmpty ? defaultPassword : password
    }

    // MARK: - Public API

    static func decrypt(
        _ base64String: String,
        password: String,
        params: MRNGEncryptionParams
    ) throws -> String {
        guard !base64String.isEmpty else { return "" }

        // Detect legacy format (pre-2.6): short fixed-key XOR or MD5+CBC
        // Modern format: PBKDF2+AEAD (2.6+)
        let data = try decodeBase64(base64String)
        let password = effectivePassword(password)

        // Modern AEAD: 16 salt + 16 nonce + ciphertext + 16 tag (≥ 48 bytes, even for "")
        guard data.count >= 48 else {
            return try decryptLegacyCBC(data: data, password: password)
        }

        do {
            return try decryptAEAD(data: data, password: password, params: params)
        } catch {
            // Legacy CBC values are IV + whole blocks; fall back only if the shape fits
            guard (data.count - 16) % 16 == 0 else { throw error }
            return try decryptLegacyCBC(data: data, password: password)
        }
    }

    static func isAuthentic(
        protectedString: String,
        password: String,
        params: MRNGEncryptionParams
    ) -> Bool {
        guard !protectedString.isEmpty else { return true }
        do {
            let decrypted = try decrypt(protectedString, password: password, params: params)
            return decrypted == "ThisIsProtected" || decrypted == "ThisIsNotProtected"
        } catch {
            return false
        }
    }

    static func needsPassword(
        protectedString: String,
        params: MRNGEncryptionParams
    ) -> Bool {
        // Try with empty password first
        guard !protectedString.isEmpty else { return false }
        do {
            let decrypted = try decrypt(protectedString, password: "", params: params)
            return decrypted == "ThisIsProtected"
        } catch {
            // If empty password fails entirely, we need one
            return true
        }
    }

    // MARK: - Modern AEAD (v2.6+): PBKDF2/SHA1 + AES-GCM

    private static func decryptAEAD(
        data: Data,
        password: String,
        params: MRNGEncryptionParams
    ) throws -> String {
        let bytes = Array(data)

        // Layout: [Salt: 16][Nonce: 16][Ciphertext+Tag: rest]
        let saltBytes    = Array(bytes[0..<16])
        let nonceBytes   = Array(bytes[16..<32])
        let cipherWithTag = Array(bytes[32...])

        // cipherWithTag includes the 16-byte AEAD auth tag appended at the end
        guard cipherWithTag.count >= 16 else { throw MRNGCryptoError.dataTooShort }

        // PBKDF2 with SHA1 — matches BouncyCastle Pkcs5S2ParametersGenerator
        let key = try deriveKey(password: password, salt: saltBytes, iterations: params.kdfIterations)

        guard params.engine == "AES" else {
            throw MRNGCryptoError.unsupportedEngine(params.engine)
        }

        // AES-GCM, ciphertext || 16-byte tag. mRemoteNG passes the salt as
        // associated data, so it's covered by the tag.
        let tagStart = cipherWithTag.count - 16
        let box = try AES.GCM.SealedBox(
            nonce: AES.GCM.Nonce(data: nonceBytes),
            ciphertext: cipherWithTag[..<tagStart],
            tag: cipherWithTag[tagStart...]
        )
        let plainBytes = try AES.GCM.open(box, using: SymmetricKey(data: key), authenticating: saltBytes)

        guard let result = String(bytes: plainBytes, encoding: .utf8) else {
            throw MRNGCryptoError.decryptionFailed
        }
        return result
    }

    // MARK: - Legacy CBC (pre-2.6): MD5 key + AES-CBC

    private static func decryptLegacyCBC(data: Data, password: String) throws -> String {
        guard data.count > 16 else { throw MRNGCryptoError.dataTooShort }

        let bytes = Array(data)
        let iv          = Array(bytes[0..<16])
        let ciphertext  = Array(bytes[16...])

        // Key = MD5(password UTF-8 bytes) → 16 bytes (128-bit)
        let passwordBytes = Array(password.utf8)
        let md5Key = passwordBytes.md5()  // CryptoSwift extension

        let aes = try AES(key: md5Key, blockMode: CBC(iv: iv), padding: .pkcs7)
        let plainBytes = try aes.decrypt(ciphertext)

        guard let result = String(bytes: plainBytes, encoding: .utf8) else {
            throw MRNGCryptoError.decryptionFailed
        }
        return result
    }

    // MARK: - Helpers

    private static func decodeBase64(_ base64: String) throws -> Data {
        // Normalize: standard Base64 (mRemoteNG uses standard, not URL-safe)
        guard let data = Data(base64Encoded: base64, options: .ignoreUnknownCharacters) else {
            throw MRNGCryptoError.invalidBase64
        }
        return data
    }

    /// PBKDF2/HMAC-SHA1, 256-bit key. CommonCrypto rather than CryptoSwift: the
    /// connection store is rewritten on every change and derives one key per secret.
    private static func deriveKey(password: String, salt: [UInt8], iterations: Int) throws -> [UInt8] {
        let passwordBytes = latin1Bytes(from: password).map { Int8(bitPattern: $0) }
        var key = [UInt8](repeating: 0, count: 32)
        let status = CCKeyDerivationPBKDF(
            CCPBKDFAlgorithm(kCCPBKDF2),
            passwordBytes, passwordBytes.count,
            salt, salt.count,
            CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA1),
            UInt32(max(iterations, 1)),
            &key, key.count
        )
        guard status == kCCSuccess else { throw MRNGCryptoError.decryptionFailed }
        return key
    }

    // BouncyCastle Pkcs5PasswordToBytes: takes low byte of each char (Latin-1)
    private static func latin1Bytes(from string: String) -> [UInt8] {
        string.unicodeScalars.map { UInt8($0.value & 0xFF) }
    }

    // MARK: - Encryption

    static func encrypt(
        _ plaintext: String,
        password: String,
        params: MRNGEncryptionParams
    ) throws -> String {
        var saltBytes = [UInt8](repeating: 0, count: 16)
        var nonceBytes = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, saltBytes.count, &saltBytes)
        _ = SecRandomCopyBytes(kSecRandomDefault, nonceBytes.count, &nonceBytes)

        let key = try deriveKey(
            password: effectivePassword(password), salt: saltBytes, iterations: params.kdfIterations)

        let box = try AES.GCM.seal(
            Data(plaintext.utf8),
            using: SymmetricKey(data: key),
            nonce: AES.GCM.Nonce(data: nonceBytes),
            authenticating: saltBytes
        )
        let ciphertextWithTag = Array(box.ciphertext) + Array(box.tag)

        let output = Data(saltBytes + nonceBytes + ciphertextWithTag)
        return output.base64EncodedString()
    }

    static func generateProtected(password: String, params: MRNGEncryptionParams) throws -> String {
        let isDefault = password.isEmpty || password == defaultPassword
        let sentinel = isDefault ? "ThisIsNotProtected" : "ThisIsProtected"
        return try encrypt(sentinel, password: password, params: params)
    }
}

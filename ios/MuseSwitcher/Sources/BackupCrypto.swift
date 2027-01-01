import CommonCrypto
import CryptoKit
import Foundation

/// Wire-compatible with the desktop and Android `.musebackup` format:
/// PBKDF2-HMAC-SHA256 key derivation + AES-256-GCM, base64 fields in a JSON envelope.
enum BackupCrypto {
    static let backupFormat = "muse-switcher-backup-v1"
    static let pbkdf2Iterations = 150_000
    static let minIterations = 10_000
    static let maxIterations = 1_000_000

    enum CryptoError: LocalizedError {
        case shortPassphrase
        case invalidFormat
        case unsupportedFormat(String)
        case iterationsOutOfRange
        case badHeader
        case wrongPassphrase
        case parseFailed(String)
        case keyDerivationFailed

        var errorDescription: String? {
            switch self {
            case .shortPassphrase: return String(localized: "密碼至少需要 4 個字元")
            case .invalidFormat: return String(localized: "這不是 Muse Switcher 加密備份檔（.musebackup），或檔案已損毀")
            case .unsupportedFormat(let f): return String(localized: "不支援的備份檔格式：\(f)")
            case .iterationsOutOfRange: return String(localized: "備份加密迭代次數超出安全範圍（10,000～1,000,000）")
            case .badHeader: return String(localized: "備份檔加密標頭無效")
            case .wrongPassphrase: return String(localized: "密碼錯誤，或備份檔已損毀。請確認是匯出這份備份時設定的密碼（區分大小寫）。")
            case .parseFailed(let m): return String(localized: "解密後的內容無法解析：\(m)")
            case .keyDerivationFailed: return String(localized: "金鑰產生失敗")
            }
        }
    }

    static func deriveKey(password: String, salt: Data, iterations: Int) throws -> SymmetricKey {
        var derived = [UInt8](repeating: 0, count: 32)
        let pwBytes = Array(password.utf8)
        let status: Int32 = salt.withUnsafeBytes { saltPtr -> Int32 in
            pwBytes.withUnsafeBufferPointer { pwPtr -> Int32 in
                pwPtr.baseAddress!.withMemoryRebound(to: Int8.self, capacity: pwBytes.count) { pw in
                    CCKeyDerivationPBKDF(
                        CCPBKDFAlgorithm(kCCPBKDF2),
                        pw, pwBytes.count,
                        saltPtr.bindMemory(to: UInt8.self).baseAddress, salt.count,
                        CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
                        UInt32(iterations),
                        &derived, derived.count
                    )
                }
            }
        }
        guard status == Int32(kCCSuccess) else { throw CryptoError.keyDerivationFailed }
        return SymmetricKey(data: Data(derived))
    }

    static func encrypt(_ payload: BackupPayload, passphrase: String) throws -> Data {
        let pass = passphrase.trimmingCharacters(in: .whitespacesAndNewlines)
        guard pass.count >= 4 else { throw CryptoError.shortPassphrase }
        let plain = try JSONEncoder().encode(payload)
        var salt = Data(count: 16)
        let rc = salt.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 16, $0.baseAddress!) }
        guard rc == errSecSuccess else { throw CryptoError.keyDerivationFailed }
        let key = try deriveKey(password: pass, salt: salt, iterations: pbkdf2Iterations)
        let nonce = AES.GCM.Nonce()
        let sealed = try AES.GCM.seal(plain, using: key, nonce: nonce)
        let env = BackupEnvelope(
            salt: salt.base64EncodedString(),
            iv: Data(nonce).base64EncodedString(),
            tag: sealed.tag.base64EncodedString(),
            ciphertext: sealed.ciphertext.base64EncodedString(),
            exportedAtMs: payload.exportedAtMs,
            summary: BackupSummary(
                accountCount: payload.accounts.count,
                cookieAccountCount: payload.accountCookies.values.filter { !$0.isEmpty }.count
            )
        )
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try enc.encode(env)
    }

    static func decrypt(_ raw: Data, passphrase: String) throws -> BackupPayload {
        let pass = passphrase.trimmingCharacters(in: .whitespacesAndNewlines)
        guard pass.count >= 4 else { throw CryptoError.shortPassphrase }
        var bytes = raw
        if bytes.starts(with: [0xEF, 0xBB, 0xBF]) { bytes = bytes.dropFirst(3) }
        guard let env = try? JSONDecoder().decode(BackupEnvelope.self, from: Data(bytes)) else {
            throw CryptoError.invalidFormat
        }
        guard env.format == backupFormat else { throw CryptoError.unsupportedFormat(env.format) }
        guard (minIterations...maxIterations).contains(env.iterations) else { throw CryptoError.iterationsOutOfRange }
        guard let salt = Data(base64Encoded: env.salt),
              let iv = Data(base64Encoded: env.iv),
              let tag = Data(base64Encoded: env.tag),
              let ct = Data(base64Encoded: env.ciphertext),
              iv.count == 12, tag.count == 16 else { throw CryptoError.badHeader }

        func attempt(_ pw: String) -> Data? {
            guard let key = try? deriveKey(password: pw, salt: salt, iterations: env.iterations),
                  let nonce = try? AES.GCM.Nonce(data: iv),
                  let box = try? AES.GCM.SealedBox(nonce: nonce, ciphertext: ct, tag: tag) else { return nil }
            return try? AES.GCM.open(box, using: key)
        }
        guard let plain = attempt(pass) ?? (pass != passphrase ? attempt(passphrase) : nil) else {
            throw CryptoError.wrongPassphrase
        }
        do {
            return try JSONDecoder().decode(BackupPayload.self, from: plain)
        } catch {
            throw CryptoError.parseFailed(error.localizedDescription)
        }
    }
}
